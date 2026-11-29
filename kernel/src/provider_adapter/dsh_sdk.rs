//! DeepSeek Harness SDK JSON-RPC stdio adapter.
//!
//! Speaks the `dsh-sdk-protocol` wire verified on P620 2026-11-25
//! (`dsh --profile sdk`, newline-delimited JSON-RPC 2.0 on stdio; protocol
//! source: `@deepseek-ai/dsh-sdk-protocol` + `dsh-sdk-jsonrpc-server`):
//!
//! - handshake: spawn + `initialize {cwd, provider, model}` →
//!   `serverInfo` (`deepseek-harness-sdk-runtime`).
//! - create: the SDK lazily creates an agent+session pair on first
//!   `session/prompt`; the client chooses the `sessionId`, which becomes the
//!   opaque provider handle. `session/working-directory/get` is used as the
//!   creation probe (creates the Session without starting a model turn).
//! - turn: `session/prompt {sessionId, contentBlocks}` returns a durable
//!   `messageId` receipt immediately; progress arrives as `session.event`
//!   notifications and the turn closes with a `turn/end` session event —
//!   that event is the terminal evidence (`exact_turn` returns it).
//! - resume: `session/resume {sessionId}` on a fresh runtime restores the
//!   persisted session under a new connection generation; historical events
//!   stay in the log and are NOT re-streamed.
//! - interrupt: the SDK protocol has NO cancel method — the sanctioned path
//!   is abandoning the turn by closing the runtime process. `interrupt`
//!   therefore kills the child and returns `CancelRequested`; confirmed
//!   cancellation evidence is unavailable until a later `session/resume`
//!   repairs the interrupted turn server-side.
//! - approvals: with `approvalRequests: true` the runtime sends
//!   `approval/request` server requests, answered per `PermissionPolicy`;
//!   `user-question/ask` is answered `cancelled` (fail-closed).
//!
//! Evidence only: this adapter never writes Task/Execution/lease state.
use super::{
    Capabilities, Capability, CapabilityState, Correlation, NormalizedEvent, OperationContext,
    Outcome, PermissionPolicy, ProviderAdapter, ProviderSessionRef, Result,
    ndjson::{NdjsonChild, Poll},
    random_uuid,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    path::PathBuf,
    time::Duration,
};

/// Spawn-time profile for the `dsh --profile sdk` JSON-RPC runtime.
#[derive(Debug, Clone)]
pub struct DshSdkProfile {
    /// Executable, normally `dsh`.
    pub bin: String,
    /// Profile arguments, normally `["--profile", "sdk"]`.
    pub args: Vec<String>,
    /// Process working directory and `initialize.cwd`.
    pub cwd: PathBuf,
    /// Provider route for `initialize`, e.g. `deepseek-official`.
    pub provider: String,
    /// Model name for `initialize`, e.g. `deepseek-flash`.
    pub model: String,
    /// Optional adapter-owned reasoning effort.
    pub reasoning_effort: Option<String>,
    /// Extra environment for the child (e.g. `DEEPSEEK_API_KEY`). Values are
    /// never logged.
    pub env: Vec<(String, String)>,
    pub permission_policy: PermissionPolicy,
}

pub struct DshSdkAdapter {
    profile: DshSdkProfile,
    child: Option<NdjsonChild>,
    caps: Option<Capabilities>,
    session: Option<ProviderSessionRef>,
    generation: u64,
    next_id: u64,
    pending_events: VecDeque<NormalizedEvent>,
    /// Last observed `turn/end` session event (exact turn evidence).
    last_turn_end: Option<Value>,
    interrupt_pending: bool,
    receipts: u64,
    closed_flag: bool,
}

const READY_DEADLINE: Duration = Duration::from_secs(120);
const ROUNDTRIP_DEADLINE: Duration = Duration::from_secs(120);
const TURN_POLL: Duration = Duration::from_millis(50);
const MAX_OBSERVE_LINES: usize = 8192;

impl DshSdkAdapter {
    pub fn new(profile: DshSdkProfile) -> Self {
        Self {
            profile,
            child: None,
            caps: None,
            session: None,
            generation: 0,
            next_id: 1,
            pending_events: VecDeque::new(),
            last_turn_end: None,
            interrupt_pending: false,
            receipts: 0,
            closed_flag: false,
        }
    }

    fn send_request(&mut self, method: &str, params: Value) -> Result<u64> {
        let id = self.next_id;
        self.next_id += 1;
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(
            &json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}).to_string(),
        )?;
        Ok(id)
    }

    fn respond(&mut self, id: &Value, result: Value) -> Result<()> {
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(&json!({"jsonrpc":"2.0","id":id,"result":result}).to_string())
    }

    fn respond_error(&mut self, id: &Value, code: i64, message: &str) -> Result<()> {
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(
            &json!({"jsonrpc":"2.0","id":id,
                    "error":{"code":code,"message":message}})
            .to_string(),
        )
    }

    /// Answer a server→client request (`approval/request`, `user-question/ask`).
    fn answer_server_request(&mut self, msg: &Value) -> Result<()> {
        let id = msg["id"].clone();
        match msg["method"].as_str().unwrap_or("") {
            "approval/request" => {
                let result = match self.profile.permission_policy {
                    PermissionPolicy::Allow => {
                        json!({"outcome":"allowed-once"})
                    }
                    PermissionPolicy::Deny => json!({"outcome":"rejected"}),
                };
                self.respond(&id, result)
            }
            "user-question/ask" => self.respond(&id, json!({"cancelled": true})),
            _ => self.respond_error(&id, -32601, "CLINX_ADAPTER_METHOD_NOT_ADVERTISED"),
        }
    }

    /// Classify one inbound JSON-RPC message. Returns `Some(result)` when the
    /// message is the awaited response for `want_id`.
    fn dispatch(
        &mut self,
        msg: &Value,
        want_id: Option<u64>,
    ) -> std::result::Result<Option<Value>, String> {
        let has_method = msg.get("method").is_some();
        let has_id = msg.get("id").is_some();
        if has_method && has_id {
            self.answer_server_request(msg)?;
            return Ok(None);
        }
        if has_method {
            match msg["method"].as_str().unwrap_or("") {
                "session.event" => self.push_session_event(&msg["params"]),
                "session.status" => self.push_status_event(&msg["params"]),
                "session.query.completed" => {
                    self.push_event(
                        "query.completed",
                        self.event_correlation(&msg["params"]),
                        msg["params"].clone(),
                    );
                }
                "subagent.started" | "subagent.finished" => {
                    let kind = msg["method"].as_str().unwrap().replace('/', ".");
                    self.push_event(&kind, Correlation::Unknown, msg["params"].clone());
                }
                _ => {}
            }
            return Ok(None);
        }
        if has_id {
            if let Some(want) = want_id {
                if msg["id"].as_u64() == Some(want) {
                    if let Some(err) = msg.get("error") {
                        return Err(format!(
                            "DSH_RPC_ERROR:{}",
                            err["message"].as_str().unwrap_or("unknown")
                        ));
                    }
                    return Ok(Some(msg["result"].clone()));
                }
            }
            return Ok(None);
        }
        Ok(None)
    }

    /// Send a request and wait for its response, buffering notifications and
    /// answering server requests meanwhile.
    fn roundtrip(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.send_request(method, params)?;
        let deadline = std::time::Instant::now() + ROUNDTRIP_DEADLINE;
        let mut lines = 0usize;
        loop {
            let remain = deadline.saturating_duration_since(std::time::Instant::now());
            if remain.is_zero() {
                return Err("DSH_ROUNDTRIP_TIMEOUT".into());
            }
            let poll = {
                let Some(child) = self.child.as_mut() else {
                    return Err("TRANSPORT_LOSS".into());
                };
                child.poll(remain.min(TURN_POLL))
            };
            match poll {
                Poll::Timeout => continue,
                Poll::Eof => return Err("TRANSPORT_LOSS".into()),
                Poll::Line(line) => {
                    lines += 1;
                    if lines > MAX_OBSERVE_LINES {
                        return Err("OBSERVE_BUDGET_EXCEEDED".into());
                    }
                    let msg: Value =
                        serde_json::from_str(&line).map_err(|_| "DSH_PROTOCOL_INVALID")?;
                    if let Some(result) = self.dispatch(&msg, Some(id))? {
                        return Ok(result);
                    }
                }
            }
        }
    }

    fn push_event(&mut self, kind: &str, correlation: Correlation, payload: Value) {
        self.receipts += 1;
        let generation = self
            .session
            .as_ref()
            .map(|s| s.connection_generation)
            .unwrap_or(0);
        self.pending_events.push_back(NormalizedEvent {
            receipt_id: format!("dsh-receipt-{}", self.receipts),
            provider_id: "deepseek-harness".into(),
            connection_generation: generation,
            kind: kind.to_owned(),
            correlation,
            cursor: payload["seq"].as_u64().map(|s| s.to_string()),
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        });
    }

    fn event_correlation(&self, params: &Value) -> Correlation {
        let Some(session) = &self.session else {
            return Correlation::Unknown;
        };
        match params["sessionId"].as_str() {
            Some(id) if id == session.provider_handle => Correlation::Exact,
            Some(_) => Correlation::Mismatch,
            None => Correlation::Unknown,
        }
    }

    /// Buffer one `session.event` notification. `turn/end` is terminal
    /// evidence; other session-log events map their type verbatim.
    fn push_session_event(&mut self, params: &Value) {
        let correlation = self.event_correlation(params);
        let event = &params["event"];
        let etype = event["type"].as_str().unwrap_or("unknown");
        let is_terminal = etype == "turn/end";
        self.receipts += 1;
        let generation = self
            .session
            .as_ref()
            .map(|s| s.connection_generation)
            .unwrap_or(0);
        let reason_kind = event["data"]["reason"]["kind"].as_str().unwrap_or("");
        let cancel = self.interrupt_pending && matches!(reason_kind, "aborted" | "interrupted");
        self.pending_events.push_back(NormalizedEvent {
            receipt_id: format!("dsh-receipt-{}", self.receipts),
            provider_id: "deepseek-harness".into(),
            connection_generation: generation,
            kind: etype.replace('/', "."),
            correlation,
            cursor: event["seq"].as_u64().map(|s| s.to_string()),
            terminal_observed: is_terminal,
            cancel_observed: cancel,
            error: if etype == "turn/end" && reason_kind == "error" {
                Some(event["data"]["reason"]["error"].clone())
            } else {
                None
            },
            duplicate: false,
            payload: event.clone(),
        });
        if is_terminal {
            self.last_turn_end = Some(event.clone());
            self.interrupt_pending = false;
        }
    }

    fn push_status_event(&mut self, params: &Value) {
        let kind = format!(
            "session.status.{}",
            params["status"].as_str().unwrap_or("unknown")
        );
        self.push_event(&kind, self.event_correlation(params), params.clone());
    }

    /// Spawn the SDK runtime and run `initialize`.
    fn ensure_spawned(&mut self) -> Result<()> {
        if self.child.is_some() {
            return Ok(());
        }
        let mut argv = vec![self.profile.bin.clone()];
        argv.extend(self.profile.args.iter().cloned());
        let mut child = NdjsonChild::spawn_with_env(&argv, &self.profile.cwd, &self.profile.env)?;
        let mut params = json!({
            "cwd": self.profile.cwd.to_string_lossy(),
            "provider": self.profile.provider,
            "model": self.profile.model,
            "approvalRequests": true,
        });
        if let Some(effort) = &self.profile.reasoning_effort {
            params["reasoningEffort"] = json!(effort);
        }
        let init_id = self.next_id;
        self.next_id += 1;
        child.send_line(
            &json!({"jsonrpc":"2.0","id":init_id,"method":"initialize","params":params})
                .to_string(),
        )?;
        let result = self.wait_response(&mut child, init_id, READY_DEADLINE)?;
        self.child = Some(child);
        let version = result["serverInfo"]["version"].as_str().map(str::to_owned);
        let mut items = BTreeMap::new();
        for (name, state) in [
            ("session.prompt", CapabilityState::Supported),
            ("session.resume", CapabilityState::Supported),
            ("session.interrupt", CapabilityState::Unsupported),
            ("session.exact_turn", CapabilityState::Supported),
            ("turn.exact_read", CapabilityState::Unsupported),
            ("model.list", CapabilityState::Unsupported),
            ("permission.callbacks", CapabilityState::Supported),
            ("tool.use", CapabilityState::Unknown),
        ] {
            items.insert(
                name.to_owned(),
                Capability {
                    name: name.to_owned(),
                    state,
                    evidence: Some("deepseek-harness-sdk-jsonrpc".into()),
                    provider_version: version.clone(),
                    detail: None,
                },
            );
        }
        self.caps = Some(Capabilities {
            provider_id: "deepseek-harness".into(),
            provider_version: version,
            items,
        });
        Ok(())
    }

    /// Poll-driven wait used during spawn, before `self.child` is set.
    /// Notifications arriving during initialize are buffered.
    fn wait_response(
        &mut self,
        child: &mut NdjsonChild,
        want_id: u64,
        deadline_dur: Duration,
    ) -> Result<Value> {
        let deadline = std::time::Instant::now() + deadline_dur;
        let mut lines = 0usize;
        loop {
            let remain = deadline.saturating_duration_since(std::time::Instant::now());
            if remain.is_zero() {
                return Err("DSH_INIT_TIMEOUT".into());
            }
            match child.poll(remain.min(TURN_POLL)) {
                Poll::Timeout => continue,
                Poll::Eof => return Err("TRANSPORT_LOSS".into()),
                Poll::Line(line) => {
                    lines += 1;
                    if lines > MAX_OBSERVE_LINES {
                        return Err("OBSERVE_BUDGET_EXCEEDED".into());
                    }
                    let msg: Value =
                        serde_json::from_str(&line).map_err(|_| "DSH_PROTOCOL_INVALID")?;
                    if msg.get("method").is_some() && msg.get("id").is_some() {
                        // Server request during handshake: answer via a
                        // temporary dispatch on the local child.
                        self.answer_with(child, &msg)?;
                        continue;
                    }
                    if msg.get("method").is_some() {
                        if msg["method"] == "session.event" {
                            self.push_session_event(&msg["params"]);
                        } else if msg["method"] == "session.status" {
                            self.push_status_event(&msg["params"]);
                        }
                        continue;
                    }
                    if msg.get("id").is_some() && msg["id"].as_u64() == Some(want_id) {
                        if let Some(err) = msg.get("error") {
                            return Err(format!(
                                "DSH_RPC_ERROR:{}",
                                err["message"].as_str().unwrap_or("unknown")
                            ));
                        }
                        return Ok(msg["result"].clone());
                    }
                }
            }
        }
    }

    /// Answer a server→client request while `self.child` is not yet set.
    fn answer_with(&mut self, child: &mut NdjsonChild, msg: &Value) -> Result<()> {
        let id = msg["id"].clone();
        let result = match msg["method"].as_str().unwrap_or("") {
            "approval/request" => match self.profile.permission_policy {
                PermissionPolicy::Allow => json!({"outcome":"allowed-once"}),
                PermissionPolicy::Deny => json!({"outcome":"rejected"}),
            },
            "user-question/ask" => json!({"cancelled": true}),
            _ => {
                return child.send_line(
                    &json!({"jsonrpc":"2.0","id":id,
                            "error":{"code":-32601,"message":"CLINX_ADAPTER_METHOD_NOT_ADVERTISED"}})
                    .to_string(),
                )
            }
        };
        child.send_line(&json!({"jsonrpc":"2.0","id":id,"result":result}).to_string())
    }
}

impl ProviderAdapter for DshSdkAdapter {
    fn provider_id(&self) -> &str {
        "deepseek-harness"
    }

    fn handshake(&mut self) -> Result<Capabilities> {
        if self.closed_flag {
            return Err("ADAPTER_CLOSED".into());
        }
        self.ensure_spawned()?;
        self.caps.clone().ok_or("DSH_CAPS_UNAVAILABLE".into())
    }

    fn create_session(
        &mut self,
        clinx_session_id: &str,
        _cwd: &str,
        _model: Option<&str>,
    ) -> Result<ProviderSessionRef> {
        if self.session.is_some() {
            return Err("ADAPTER_SESSION_ACTIVE".into());
        }
        self.ensure_spawned()?;
        // Client-chosen session id; the SDK creates the agent+session pair
        // lazily on first prompt. Probe with working-directory/get so an
        // invalid runtime fails here rather than mid-turn.
        let handle = format!("clinx-dsh-{}", random_uuid()?);
        self.roundtrip(
            "session/working-directory/get",
            json!({"sessionId": handle}),
        )?;
        self.generation += 1;
        let session = ProviderSessionRef {
            clinx_session_id: clinx_session_id.to_owned(),
            provider_id: "deepseek-harness".into(),
            provider_handle: handle,
            connection_generation: self.generation,
        };
        self.session = Some(session.clone());
        Ok(session)
    }

    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef> {
        if session.provider_id != "deepseek-harness" {
            return Err("SESSION_PROVIDER_CONFLICT".into());
        }
        // Resume requires a fresh runtime generation: kill the current child,
        // respawn, initialize, then session/resume the persisted id.
        if let Some(mut child) = self.child.take() {
            child.kill();
        }
        self.session = None;
        self.ensure_spawned()?;
        self.roundtrip(
            "session/resume",
            json!({"sessionId": session.provider_handle}),
        )?;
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

    /// `input` must be the SDK prompt content: either a string (sent as one
    /// text block) or an array of content blocks passed through verbatim.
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
        let content_blocks = match input {
            Value::String(text) => json!([{"type":"text","text":text}]),
            Value::Array(_) => input.clone(),
            _ => return Err("DSH_PROMPT_CONTENT_INVALID".into()),
        };
        self.roundtrip(
            "session/prompt",
            json!({"sessionId":session.provider_handle,"contentBlocks":content_blocks}),
        )?;
        self.last_turn_end = None;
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
                let terminal = ev.terminal_observed;
                events.push(ev);
                if terminal {
                    return Ok(events);
                }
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
                        serde_json::from_str(&line).map_err(|_| "DSH_PROTOCOL_INVALID")?;
                    self.dispatch(&msg, None)?;
                }
            }
        }
        Ok(events)
    }

    fn exact_turn(&mut self, _session: &ProviderSessionRef, _turn: &str) -> Result<Value> {
        // The `turn/end` session event is exact provider-side evidence for the
        // most recent turn; nothing else is available over this wire.
        self.last_turn_end
            .clone()
            .ok_or("EXACT_NATIVE_TURN_UNAVAILABLE".into())
    }

    /// The SDK wire has no cancel method; the protocol-sanctioned abandon is
    /// closing the runtime process. The persisted session survives and
    /// `session/resume` later repairs the interrupted turn.
    fn interrupt(
        &mut self,
        session: &ProviderSessionRef,
        _ctx: &OperationContext,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        if let Some(mut child) = self.child.take() {
            child.kill();
        }
        self.interrupt_pending = true;
        Ok(Outcome::CancelRequested)
    }

    fn close(&mut self) -> Result<()> {
        self.closed_flag = true;
        if let Some(mut child) = self.child.take() {
            // Best-effort protocol shutdown on the live child, then hard kill.
            let id = self.next_id;
            self.next_id += 1;
            let _ = child.send_line(
                &json!({"jsonrpc":"2.0","id":id,"method":"shutdown","params":{}}).to_string(),
            );
            let _ = child.poll(Duration::from_millis(500));
            child.kill();
        }
        self.session = None;
        self.caps = None;
        Ok(())
    }
}
