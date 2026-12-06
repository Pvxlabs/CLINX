//! Claude Code Agent SDK stream-json adapter.
//!
//! Speaks the wire protocol verified on P620 2026-11-25
//! (`claude -p --input-format stream-json --output-format stream-json
//! --verbose`). The binary may be the native `claude` CLI or a wrapper
//! (`claude-deepseek`/`claude-go`) that injects
//! `ANTHROPIC_BASE_URL`/`ANTHROPIC_AUTH_TOKEN`. Headless turns of the native
//! binary require `--permission-mode bypassPermissions` in `extra_args`;
//! wrappers already supply it and must not receive it twice:
//!
//! - handshake: declares protocol capabilities and probes `<bin> --version`.
//!   It does NOT spawn a session: measured on P620, `system/init` is only
//!   emitted once the session actually starts, so session spawn happens in
//!   `create_session`/`resume_session`.
//! - create: spawn with `--session-id <client-chosen uuid>` (measured: init
//!   and every event then report exactly that id) + `control_request
//!   {initialize}` → `control_response` proves the wire is live. The
//!   `system/init` message itself arrives lazily during the first turn and
//!   is surfaced as a `system.init` observation.
//! - turn: a `{"type":"user", ...}` line on stdin; stdout streams
//!   `assistant`/`user`/`system/*` messages and ends the turn with `result`.
//! - resume: spawn flag `--resume <session_id>` (an `initialize.resume`
//!   field was measured NOT to work); the resumed init must report the same
//!   session id, verified from the `system.init` observation.
//! - interrupt: `control_request{subtype:"interrupt"}`; confirmation still
//!   requires the observed terminal `result` event.
//!
//! Evidence only: this adapter never writes Task/Execution/lease state.
use super::random_uuid;
use super::{
    Capabilities, Capability, CapabilityState, Correlation, NormalizedEvent, OperationContext,
    Outcome, PermissionPolicy, ProviderAdapter, ProviderSessionRef, Result,
    ndjson::{NdjsonChild, Poll},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};

/// Spawn-time profile for one Claude Code stream-json session.
#[derive(Debug, Clone)]
pub struct ClaudeStreamProfile {
    /// Executable, e.g. `claude`, `claude-deepseek`, `claude-go`.
    pub bin: String,
    /// Working directory the agent operates in.
    pub cwd: PathBuf,
    /// Extra CLI args appended after the stream-json flags (e.g.
    /// `--permission-mode`, `bypassPermissions`).
    pub extra_args: Vec<String>,
    /// Extra environment for the child (e.g. provider endpoint overrides).
    /// Values are never logged.
    pub env: Vec<(String, String)>,
    /// Optional exact model selection passed as `--model` when `create_session`
    /// does not supply one.
    pub model: Option<String>,
    pub permission_policy: PermissionPolicy,
}

pub struct ClaudeStreamAdapter {
    profile: ClaudeStreamProfile,
    child: Option<NdjsonChild>,
    session: Option<ProviderSessionRef>,
    generation: u64,
    pending_events: VecDeque<NormalizedEvent>,
    last_result: Option<Value>,
    interrupt_pending: bool,
    receipts: u64,
    closed_flag: bool,
}

// `control_response` to initialize was measured at <90s on a cold P620 start
// (SessionStart hooks, MCP connects); keep a generous bound.
const READY_DEADLINE: Duration = Duration::from_secs(180);
const TURN_POLL: Duration = Duration::from_millis(50);
const MAX_OBSERVE_LINES: usize = 4096;

impl ClaudeStreamAdapter {
    pub fn new(profile: ClaudeStreamProfile) -> Self {
        Self {
            profile,
            child: None,
            session: None,
            generation: 0,
            pending_events: VecDeque::new(),
            last_result: None,
            interrupt_pending: false,
            receipts: 0,
            closed_flag: false,
        }
    }

    fn argv(
        &self,
        resume: Option<&str>,
        session_id: Option<&str>,
        model: Option<&str>,
    ) -> Vec<String> {
        let mut argv = vec![
            self.profile.bin.clone(),
            "-p".into(),
            "--input-format".into(),
            "stream-json".into(),
            "--output-format".into(),
            "stream-json".into(),
            "--verbose".into(),
        ];
        argv.extend(self.profile.extra_args.iter().cloned());
        let model = model.or(self.profile.model.as_deref());
        if let Some(model) = model {
            argv.push("--model".into());
            argv.push(model.to_owned());
        }
        if let Some(sid) = resume {
            argv.push("--resume".into());
            argv.push(sid.to_owned());
        } else if let Some(sid) = session_id {
            argv.push("--session-id".into());
            argv.push(sid.to_owned());
        }
        argv
    }

    /// Spawn a session process and prove the wire with `initialize`.
    /// Returns the client-chosen session id used as provider handle.
    fn spawn_session(
        &mut self,
        resume: Option<&str>,
        session_id: Option<&str>,
        model: Option<&str>,
    ) -> Result<String> {
        if let Some(child) = self.child.as_mut() {
            child.kill();
        }
        let argv = self.argv(resume, session_id, model);
        let mut child = NdjsonChild::spawn_with_env(&argv, &self.profile.cwd, &self.profile.env)?;
        child.send_line(
            &json!({"type":"control_request","request_id":"clinx-init",
                    "request":{"subtype":"initialize"}})
            .to_string(),
        )?;
        self.wait_ready(&mut child)?;
        self.child = Some(child);
        Ok(session_id
            .map(str::to_owned)
            .or_else(|| resume.map(str::to_owned))
            .unwrap_or_default())
    }

    /// Wait for the `control_response` to initialize. Non-control messages
    /// (e.g. hook events, an early `system/init`) are buffered as evidence.
    fn wait_ready(&mut self, child: &mut NdjsonChild) -> Result<()> {
        let deadline = std::time::Instant::now() + READY_DEADLINE;
        loop {
            let remain = deadline.saturating_duration_since(std::time::Instant::now());
            if remain.is_zero() {
                return Err("PROVIDER_INIT_TIMEOUT".into());
            }
            match child.poll(remain.min(TURN_POLL)) {
                Poll::Timeout => continue,
                Poll::Eof => return Err("TRANSPORT_LOSS".into()),
                Poll::Line(line) => {
                    let msg: Value =
                        serde_json::from_str(&line).map_err(|_| "PROVIDER_PROTOCOL_INVALID")?;
                    if msg["type"] == "control_response" {
                        return if msg["response"]["subtype"] == "success" {
                            Ok(())
                        } else {
                            Err("PROVIDER_INIT_REJECTED".into())
                        };
                    }
                    self.push_event(&msg, Correlation::Unknown);
                }
            }
        }
    }

    fn push_event(&mut self, msg: &Value, correlation: Correlation) {
        self.receipts += 1;
        let is_result = msg["type"] == "result";
        let generation = self
            .session
            .as_ref()
            .map(|s| s.connection_generation)
            .unwrap_or(0);
        self.pending_events.push_back(NormalizedEvent {
            receipt_id: format!("claude-receipt-{}", self.receipts),
            provider_id: "claude-code".into(),
            connection_generation: generation,
            kind: event_kind(msg).to_owned(),
            correlation,
            cursor: msg["uuid"].as_str().map(str::to_owned),
            terminal_observed: is_result,
            cancel_observed: self.interrupt_pending && is_result,
            error: if msg["is_error"] == true {
                Some(json!({"result": msg["result"], "subtype": msg["subtype"]}))
            } else {
                msg.get("error").cloned()
            },
            duplicate: false,
            payload: msg.clone(),
        });
        if is_result {
            self.last_result = Some(msg.clone());
            self.interrupt_pending = false;
        }
    }

    fn event_correlation(&self, msg: &Value) -> Correlation {
        let Some(session) = &self.session else {
            return Correlation::Unknown;
        };
        match msg["session_id"].as_str() {
            Some(id) if id == session.provider_handle => Correlation::Exact,
            Some(_) => Correlation::Mismatch,
            None => Correlation::Unknown,
        }
    }

    /// Answer an agent→client `control_request` (e.g. `can_use_tool`) per the
    /// configured permission policy. Unknown subtypes get an explicit error
    /// response rather than silence.
    fn answer_control_request(
        policy: PermissionPolicy,
        child: &mut NdjsonChild,
        msg: &Value,
    ) -> Result<()> {
        let request_id = msg["request_id"]
            .as_str()
            .ok_or("CONTROL_REQUEST_INVALID")?;
        let response = match msg["request"]["subtype"].as_str().unwrap_or("") {
            "can_use_tool" => match policy {
                PermissionPolicy::Allow => json!({"behavior":"allow"}),
                PermissionPolicy::Deny => json!({
                    "behavior":"deny",
                    "message":"CLINX provider adapter denies tool use by policy"
                }),
            },
            _ => {
                return child.send_line(
                    &json!({"type":"control_response","response":{
                        "subtype":"error","request_id":request_id,
                        "error":"UNSUPPORTED_CONTROL_REQUEST"}})
                    .to_string(),
                );
            }
        };
        child.send_line(
            &json!({"type":"control_response","response":{
                "subtype":"success","request_id":request_id,
                "response":response}})
            .to_string(),
        )
    }
}

fn event_kind(msg: &Value) -> &'static str {
    match msg["type"].as_str() {
        Some("assistant") => "assistant.message",
        Some("user") => "user.message",
        Some("result") => "result",
        Some("control_request") => "control.request",
        Some("control_response") => "control.response",
        Some("stream_event") => "stream.event",
        Some("system") => match msg["subtype"].as_str() {
            Some("init") => "system.init",
            Some("thinking_tokens") => "system.thinking_tokens",
            _ => "system.other",
        },
        _ => "unknown",
    }
}

impl ProviderAdapter for ClaudeStreamAdapter {
    fn provider_id(&self) -> &str {
        "claude-code"
    }

    /// Declared capabilities plus a `<bin> --version` probe. This adapter
    /// family has no cheap connect: a Claude session process is spawned per
    /// session in `create_session`/`resume_session`, and `system/init`
    /// (tools, model, MCP state) only arrives with the first turn.
    fn handshake(&mut self) -> Result<Capabilities> {
        if self.closed_flag {
            return Err("ADAPTER_CLOSED".into());
        }
        let version = Command::new(&self.profile.bin)
            .arg("--version")
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
            .filter(|s| !s.is_empty());
        let version = version.ok_or("PROVIDER_BINARY_UNAVAILABLE")?;
        let mut items = BTreeMap::new();
        for (name, state) in [
            ("session.prompt", CapabilityState::Supported),
            ("session.resume", CapabilityState::Supported),
            ("session.interrupt", CapabilityState::Supported),
            ("turn.exact_read", CapabilityState::Unsupported),
            ("model.list", CapabilityState::Unsupported),
            ("permission.callbacks", CapabilityState::Supported),
            ("tool.use", CapabilityState::Unknown),
            ("session.init_details", CapabilityState::Unknown),
        ] {
            items.insert(
                name.to_owned(),
                Capability {
                    name: name.to_owned(),
                    state,
                    evidence: Some("claude-agent-sdk-stream-json".into()),
                    provider_version: Some(version.clone()),
                    detail: None,
                },
            );
        }
        Ok(Capabilities {
            provider_id: "claude-code".into(),
            provider_version: Some(version),
            items,
        })
    }

    fn create_session(
        &mut self,
        clinx_session_id: &str,
        cwd: &str,
        model: Option<&str>,
    ) -> Result<ProviderSessionRef> {
        if self.session.is_some() {
            return Err("ADAPTER_SESSION_ACTIVE".into());
        }
        if Path::new(cwd) != self.profile.cwd {
            return Err("SESSION_CWD_CONFLICT".into());
        }
        let handle = random_uuid()?;
        self.spawn_session(None, Some(&handle), model)?;
        self.generation += 1;
        let session = ProviderSessionRef {
            clinx_session_id: clinx_session_id.to_owned(),
            provider_id: "claude-code".into(),
            provider_handle: handle,
            connection_generation: self.generation,
        };
        self.session = Some(session.clone());
        Ok(session)
    }

    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef> {
        if session.provider_id != "claude-code" {
            return Err("SESSION_PROVIDER_CONFLICT".into());
        }
        self.spawn_session(Some(&session.provider_handle), None, None)?;
        self.generation += 1;
        let resumed = ProviderSessionRef {
            clinx_session_id: session.clinx_session_id.clone(),
            provider_id: session.provider_id.clone(),
            provider_handle: session.provider_handle.clone(),
            connection_generation: self.generation,
        };
        self.session = Some(resumed.clone());
        Ok(resumed)
    }

    /// `input` must be the Anthropic `content` value for the user message:
    /// either a string or an array of content blocks. Turn/operation ids are
    /// not carried by this wire protocol; correlation is by session id only.
    fn start_turn(
        &mut self,
        session: &ProviderSessionRef,
        ctx: &OperationContext,
        input: &Value,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        if ctx.session_id != session.clinx_session_id
            || ctx.connection_generation != session.connection_generation
        {
            return Err("OPERATION_CONTEXT_CONFLICT".into());
        }
        self.last_result = None;
        let message = json!({
            "type":"user",
            "message":{"role":"user","content":input},
            "parent_tool_use_id":Value::Null,
            "session_id":session.provider_handle,
        });
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(&message.to_string())?;
        Ok(Outcome::Accepted)
    }

    fn observe(
        &mut self,
        session: &ProviderSessionRef,
        _ctx: &OperationContext,
        deadline_ms: u64,
    ) -> Result<Vec<NormalizedEvent>> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        let deadline = std::time::Instant::now() + Duration::from_millis(deadline_ms);
        let mut events = Vec::new();
        let mut lines = 0usize;
        loop {
            while let Some(ev) = self.pending_events.pop_front() {
                events.push(ev);
            }
            if events.iter().any(|e| e.terminal_observed) {
                break;
            }
            let remain = deadline.saturating_duration_since(std::time::Instant::now());
            if remain.is_zero() {
                break;
            }
            let poll = {
                let Some(child) = self.child.as_mut() else {
                    return Err("TRANSPORT_LOSS".into());
                };
                child.poll(remain.min(TURN_POLL))
            };
            match poll {
                Poll::Timeout => continue,
                Poll::Eof => {
                    while let Some(ev) = self.pending_events.pop_front() {
                        events.push(ev);
                    }
                    return Err("TRANSPORT_LOSS".into());
                }
                Poll::Line(line) => {
                    lines += 1;
                    if lines > MAX_OBSERVE_LINES {
                        return Err("OBSERVE_BUDGET_EXCEEDED".into());
                    }
                    let msg: Value =
                        serde_json::from_str(&line).map_err(|_| "PROVIDER_PROTOCOL_INVALID")?;
                    let correlation = self.event_correlation(&msg);
                    self.push_event(&msg, correlation);
                    if msg["type"] == "control_request" {
                        let policy = self.profile.permission_policy;
                        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
                        Self::answer_control_request(policy, child, &msg)?;
                    }
                }
            }
        }
        Ok(events)
    }

    fn exact_turn(&mut self, _session: &ProviderSessionRef, _turn: &str) -> Result<Value> {
        // The stream-json wire exposes no turn-index read API; the terminal
        // `result` message of the active turn is the strongest exact evidence
        // available. Anything else must be reported unavailable.
        self.last_result
            .clone()
            .ok_or("EXACT_NATIVE_TURN_UNAVAILABLE".into())
    }

    fn interrupt(
        &mut self,
        session: &ProviderSessionRef,
        _ctx: &OperationContext,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        let request_id = format!("clinx-interrupt-{}", self.receipts + 1);
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(
            &json!({"type":"control_request","request_id":request_id,
                    "request":{"subtype":"interrupt"}})
            .to_string(),
        )?;
        self.interrupt_pending = true;
        Ok(Outcome::CancelRequested)
    }

    fn close(&mut self) -> Result<()> {
        self.closed_flag = true;
        if let Some(mut child) = self.child.take() {
            child.kill();
        }
        self.session = None;
        Ok(())
    }
}
