//! Headless stream-json CLI adapter (Gemini CLI family).
//!
//! Speaks the NDJSON stream-json wire verified on P620 2026-11-29 for
//! `agy --input-format stream-json --output-format stream-json` (agy 1.5.19):
//!
//! - spawn emits `{"event":"init","conversation_id":...,"init":{...}}`;
//!   `conversation_id` becomes the opaque provider handle.
//! - a turn is one stdin line `{"event":"user","message":{"role":"user",
//!   "content":...}}`; the provider streams `step_update` notifications and
//!   ends the turn with `{"event":"result","result":{...,"status":...}}`.
//! - resume across processes uses the profile's `resume_arg`
//!   (`--conversation <id>` for agy); the resumed `init` must report the
//!   same `conversation_id` or the session is rejected.
//! - interrupt terminates the child process; the observed stdout EOF is
//!   surfaced as terminal cancel evidence. The conversation remains
//!   resumable server-side via `resume_arg`.
//! - `--output-format json` one-shot mode is intentionally not used: the
//!   stream-json process carries multi-turn sessions natively.
//!
//! `gemini` CLI uses the same flag names but its stream-json schema is NOT
//! yet verified; treat `provider_id = "gemini"` as unqualified until a live
//! run produces `init`/`result` events. Evidence only: this adapter never
//! writes Task/Execution/lease state.
use super::{
    Capabilities, Capability, CapabilityState, Correlation, NormalizedEvent, OperationContext,
    Outcome, ProviderAdapter, ProviderSessionRef, Result,
    ndjson::{NdjsonChild, Poll},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    path::PathBuf,
    time::Duration,
};

/// Spawn-time profile for one stream-json CLI provider process.
#[derive(Debug, Clone)]
pub struct GeminiCliProfile {
    /// Stable provider id reported in capabilities and events, e.g. `agy`,
    /// `gemini`.
    pub provider_id: String,
    /// Executable, e.g. `agy`, `gemini`.
    pub bin: String,
    /// Extra CLI args appended after the stream-json flags (e.g.
    /// `--dangerously-skip-permissions`, `--mode`).
    pub extra_args: Vec<String>,
    /// Extra environment for the child (e.g. `GEMINI_API_KEY`, proxy
    /// overrides). Parent environment is inherited; values are never logged.
    pub env: Vec<(String, String)>,
    /// Process working directory; `create_session` requires an exact match.
    pub cwd: PathBuf,
    /// Flag that resumes a provider conversation by id, e.g.
    /// `Some("--conversation")` for agy. `None` marks session resume
    /// unsupported.
    pub resume_arg: Option<String>,
    /// Flag that selects a model, e.g. `Some("--model")`.
    pub model_arg: Option<String>,
}

pub struct GeminiCliAdapter {
    profile: GeminiCliProfile,
    child: Option<NdjsonChild>,
    session: Option<ProviderSessionRef>,
    /// Model selected at session create; reapplied on resume.
    session_model: Option<String>,
    generation: u64,
    next_receipt: u64,
    pending_events: VecDeque<NormalizedEvent>,
    /// Terminal `result.result` object of the latest completed turn.
    last_result: Option<Value>,
    /// A turn was accepted and no terminal result has been observed yet.
    turn_active: bool,
    /// `interrupt` killed the child; the next EOF becomes cancel evidence.
    interrupt_kill: bool,
    closed_flag: bool,
}

const READY_DEADLINE: Duration = Duration::from_secs(120);
const TURN_POLL: Duration = Duration::from_millis(50);
const MAX_OBSERVE_LINES: usize = 8192;

impl GeminiCliAdapter {
    pub fn new(profile: GeminiCliProfile) -> Self {
        Self {
            profile,
            child: None,
            session: None,
            session_model: None,
            generation: 0,
            next_receipt: 0,
            pending_events: VecDeque::new(),
            last_result: None,
            turn_active: false,
            interrupt_kill: false,
            closed_flag: false,
        }
    }

    fn argv(&self, resume: Option<&str>, model: Option<&str>) -> Vec<String> {
        let mut argv = vec![
            self.profile.bin.clone(),
            "--input-format".into(),
            "stream-json".into(),
            "--output-format".into(),
            "stream-json".into(),
        ];
        argv.extend(self.profile.extra_args.iter().cloned());
        if let (Some(flag), Some(id)) = (&self.profile.resume_arg, resume) {
            argv.push(flag.clone());
            argv.push(id.to_owned());
        }
        let model = model.or(self.session_model.as_deref());
        if let (Some(flag), Some(m)) = (&self.profile.model_arg, model) {
            argv.push(flag.clone());
            argv.push(m.to_owned());
        }
        argv
    }

    /// Spawn the CLI process and wait for the `init` event. Returns the
    /// provider conversation id reported by `init`.
    fn spawn_session(&mut self, resume: Option<&str>, model: Option<&str>) -> Result<String> {
        if let Some(child) = self.child.as_mut() {
            child.kill();
        }
        let argv = self.argv(resume, model);
        let mut child = NdjsonChild::spawn_with_env(&argv, &self.profile.cwd, &self.profile.env)?;
        let conversation = self.wait_init(&mut child)?;
        self.child = Some(child);
        Ok(conversation)
    }

    /// Poll until the `init` event arrives. `init` is buffered as evidence;
    /// any other early event is buffered the same way.
    fn wait_init(&mut self, child: &mut NdjsonChild) -> Result<String> {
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
                    if msg["event"] == "init" {
                        let id = msg["conversation_id"]
                            .as_str()
                            .or_else(|| msg["init"]["conversation_id"].as_str())
                            .ok_or("PROVIDER_INIT_MISSING_CONVERSATION")?
                            .to_owned();
                        self.push_event("session.init", Correlation::Unknown, msg);
                        return Ok(id);
                    }
                    self.push_raw_event(&msg);
                }
            }
        }
    }

    fn push_event(&mut self, kind: &str, correlation: Correlation, payload: Value) {
        self.next_receipt += 1;
        let generation = self
            .session
            .as_ref()
            .map(|s| s.connection_generation)
            .unwrap_or(0);
        self.pending_events.push_back(NormalizedEvent {
            receipt_id: format!("{}-receipt-{}", self.profile.provider_id, self.next_receipt),
            provider_id: self.profile.provider_id.clone(),
            connection_generation: generation,
            kind: kind.to_owned(),
            correlation,
            cursor: None,
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        });
    }

    /// Classify one stream-json event line into a normalized event.
    fn push_raw_event(&mut self, msg: &Value) {
        let kind = match msg["event"].as_str().unwrap_or("") {
            "init" => "session.init",
            "step_update" => match msg["step_update"]["step_type"].as_str().unwrap_or("") {
                "agent_response" => "assistant.message",
                "user_input" => "user.message",
                other => {
                    self.push_event(
                        &format!("step.{other}"),
                        self.event_correlation(msg),
                        msg.clone(),
                    );
                    return;
                }
            },
            "result" => "turn.result",
            other => {
                self.push_event(
                    &format!("event.{other}"),
                    self.event_correlation(msg),
                    msg.clone(),
                );
                return;
            }
        };
        let terminal = msg["event"] == "result";
        if terminal {
            self.next_receipt += 1;
            let generation = self
                .session
                .as_ref()
                .map(|s| s.connection_generation)
                .unwrap_or(0);
            let cancel = self.interrupt_kill;
            self.pending_events.push_back(NormalizedEvent {
                receipt_id: format!("{}-receipt-{}", self.profile.provider_id, self.next_receipt),
                provider_id: self.profile.provider_id.clone(),
                connection_generation: generation,
                kind: "turn.result".into(),
                correlation: self.event_correlation(msg),
                cursor: None,
                terminal_observed: true,
                cancel_observed: cancel,
                error: msg["result"].get("error").cloned().or_else(|| {
                    (msg["result"]["status"] != "SUCCESS").then(|| msg["result"].clone())
                }),
                duplicate: false,
                payload: msg.clone(),
            });
            self.last_result = Some(msg["result"].clone());
            self.turn_active = false;
            self.interrupt_kill = false;
        } else {
            self.push_event(kind, self.event_correlation(msg), msg.clone());
        }
    }

    /// Conversation id carried by `init`/`result`/`step_update` payloads.
    fn event_correlation(&self, msg: &Value) -> Correlation {
        let Some(session) = &self.session else {
            return Correlation::Unknown;
        };
        let id = msg["conversation_id"]
            .as_str()
            .or_else(|| msg["result"]["conversation_id"].as_str())
            .or_else(|| msg["step_update"]["conversation_id"].as_str())
            .or_else(|| msg["init"]["conversation_id"].as_str());
        match id {
            Some(id) if id == session.provider_handle => Correlation::Exact,
            Some(_) => Correlation::Mismatch,
            None => Correlation::Unknown,
        }
    }
}

impl ProviderAdapter for GeminiCliAdapter {
    fn provider_id(&self) -> &str {
        &self.profile.provider_id
    }

    /// `<bin> --version` probe plus declared stream-json capabilities. The
    /// probe proves the binary exists; schema parity for non-agy binaries is
    /// only established by a live `init`/`result` exchange.
    fn handshake(&mut self) -> Result<Capabilities> {
        if self.closed_flag {
            return Err("ADAPTER_CLOSED".into());
        }
        let version = std::process::Command::new(&self.profile.bin)
            .arg("--version")
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
            .filter(|s| !s.is_empty());
        let version = version.ok_or("PROVIDER_BINARY_UNAVAILABLE")?;
        let mut items = BTreeMap::new();
        let mut insert = |name: &str, state: CapabilityState| {
            items.insert(
                name.to_owned(),
                Capability {
                    name: name.to_owned(),
                    state,
                    evidence: Some("cli-stream-json".into()),
                    provider_version: Some(version.clone()),
                    detail: None,
                },
            );
        };
        insert("session.prompt", CapabilityState::Supported);
        insert(
            "session.resume",
            if self.profile.resume_arg.is_some() {
                CapabilityState::Supported
            } else {
                CapabilityState::Unsupported
            },
        );
        insert("session.interrupt", CapabilityState::Supported);
        insert("turn.exact_read", CapabilityState::Unsupported);
        insert(
            "model.select",
            if self.profile.model_arg.is_some() {
                CapabilityState::Supported
            } else {
                CapabilityState::Unsupported
            },
        );
        insert("model.list", CapabilityState::Unsupported);
        insert("turn.stream", CapabilityState::Supported);
        insert("permission.callbacks", CapabilityState::Unknown);
        insert("tool.use", CapabilityState::Unknown);
        Ok(Capabilities {
            provider_id: self.profile.provider_id.clone(),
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
        if std::path::Path::new(cwd) != self.profile.cwd {
            return Err("SESSION_CWD_CONFLICT".into());
        }
        if model.is_some() && self.profile.model_arg.is_none() {
            return Err("MODEL_SELECTION_REQUIRES_PROFILE".into());
        }
        let handle = self.spawn_session(None, model)?;
        self.generation += 1;
        let session = ProviderSessionRef {
            clinx_session_id: clinx_session_id.to_owned(),
            provider_id: self.profile.provider_id.clone(),
            provider_handle: handle,
            connection_generation: self.generation,
        };
        self.session = Some(session.clone());
        self.session_model = model.map(str::to_owned);
        Ok(session)
    }

    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef> {
        if session.provider_id != self.profile.provider_id {
            return Err("SESSION_PROVIDER_CONFLICT".into());
        }
        if self.profile.resume_arg.is_none() {
            return Err("SESSION_RESUME_UNSUPPORTED".into());
        }
        let handle = self.spawn_session(Some(&session.provider_handle), None)?;
        if handle != session.provider_handle {
            return Err("SESSION_RESUME_MISMATCH".into());
        }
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

    /// `input` is the user-message `content` value: a string or an array of
    /// content blocks, passed through verbatim.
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
        if self.turn_active {
            return Err("OPERATION_IN_FLIGHT".into());
        }
        let prompt = match input {
            Value::String(_) | Value::Array(_) => input.clone(),
            _ => return Err("CLI_PRINT_PROMPT_CONTENT_INVALID".into()),
        };
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(
            &json!({"event":"user","message":{"role":"user","content":prompt}}).to_string(),
        )?;
        self.turn_active = true;
        self.interrupt_kill = false;
        self.last_result = None;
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
                    if self.turn_active && self.interrupt_kill {
                        // Killed by interrupt(): EOF is the terminal cancel
                        // evidence for the in-flight turn.
                        self.next_receipt += 1;
                        let generation = session.connection_generation;
                        events.push(NormalizedEvent {
                            receipt_id: format!(
                                "{}-receipt-{}",
                                self.profile.provider_id, self.next_receipt
                            ),
                            provider_id: self.profile.provider_id.clone(),
                            connection_generation: generation,
                            kind: "turn.result".into(),
                            correlation: Correlation::Exact,
                            cursor: None,
                            terminal_observed: true,
                            cancel_observed: true,
                            error: None,
                            duplicate: false,
                            payload: json!({"event":"result","cancelled_by":"adapter.kill"}),
                        });
                        self.turn_active = false;
                        self.interrupt_kill = false;
                        return Ok(events);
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
                    self.push_raw_event(&msg);
                }
            }
        }
        Ok(events)
    }

    fn exact_turn(&mut self, _session: &ProviderSessionRef, _turn: &str) -> Result<Value> {
        // The stream-json wire exposes no turn-index read API; the terminal
        // `result` object of the active turn is the strongest exact evidence.
        self.last_result
            .clone()
            .ok_or("EXACT_NATIVE_TURN_UNAVAILABLE".into())
    }

    /// No protocol-level cancel exists in stream-json print mode; the child
    /// process is terminated and the observed EOF becomes cancel evidence.
    /// The provider conversation stays resumable via `resume_arg`.
    fn interrupt(
        &mut self,
        session: &ProviderSessionRef,
        _ctx: &OperationContext,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        if let Some(child) = self.child.as_mut() {
            child.kill();
        }
        self.interrupt_kill = true;
        Ok(Outcome::CancelRequested)
    }

    fn close(&mut self) -> Result<()> {
        self.closed_flag = true;
        if let Some(mut child) = self.child.take() {
            child.kill();
        }
        self.session = None;
        self.session_model = None;
        Ok(())
    }
}
