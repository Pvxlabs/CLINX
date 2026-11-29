//! Agent Client Protocol (ACP) stdio adapter.
//!
//! Speaks ACP v1: newline-delimited JSON-RPC 2.0 over stdio, verified on P620
//! 2026-11-25 for `devin acp`, `agy acp`, and `gemini --acp`
//! (`initialize` returns `agentCapabilities.loadSession: true` for devin/agy).
//!
//! - handshake: spawn `<bin> acp`-style argv + `initialize` roundtrip;
//!   capabilities come from the agent's advertised `agentCapabilities`.
//! - create: `session/new {cwd, mcpServers:[]}` → server-assigned `sessionId`
//!   becomes the opaque provider handle.
//! - resume: `session/load {sessionId, cwd, mcpServers:[]}` replays
//!   `session/update` history, then responds; replayed updates are buffered
//!   as evidence under the new connection generation.
//! - turn: `session/prompt` is a long-lived request — its JSON-RPC response
//!   (`stopReason`) is the terminal evidence, observed via `observe` while
//!   `session/update` notifications stream progress.
//! - interrupt: `session/cancel` notification; confirmation still requires
//!   the observed prompt response with `stopReason == "cancelled"`.
//! - permissions: agent→client `session/request_permission` requests are
//!   answered per `PermissionPolicy`; `fs/*`/`terminal/*` are not advertised
//!   in `clientCapabilities` and any stray request gets a JSON-RPC error.
//!
//! Evidence only: this adapter never writes Task/Execution/lease state.
use super::{
    Capabilities, Capability, CapabilityState, Correlation, NormalizedEvent, OperationContext,
    Outcome, PermissionPolicy, ProviderAdapter, ProviderSessionRef, Result,
    ndjson::{NdjsonChild, Poll},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    path::PathBuf,
    time::Duration,
};

/// Credentials for the ACP `authenticate` method, used when the agent
/// advertises `authMethods`. `meta` is sent verbatim as the `_meta` extension
/// field (e.g. Devin's `api_key`); it may contain secrets and is never logged.
#[derive(Debug, Clone)]
pub struct AcpAuth {
    pub method_id: String,
    pub meta: Value,
}

/// Spawn-time profile for one ACP agent process. One adapter instance owns
/// one agent process and at most one active session; concurrent sessions
/// require separate adapter instances.
#[derive(Debug, Clone)]
pub struct AcpProfile {
    /// Stable provider id reported in capabilities and events, e.g. `devin`,
    /// `agy`, `gemini`.
    pub provider_id: String,
    /// Executable, e.g. `devin`, `agy`, `gemini`.
    pub bin: String,
    /// Extra CLI args appended after the ACP transport flag (e.g.
    /// `--model`, agent selection flags).
    pub extra_args: Vec<String>,
    /// Extra environment for the child. Values are never logged.
    pub env: Vec<(String, String)>,
    /// Process working directory.
    pub cwd: PathBuf,
    pub permission_policy: PermissionPolicy,
    /// Optional `authenticate` credentials, attempted after `initialize` when
    /// the agent advertises `authMethods`. Agents that don't need it ignore
    /// this field.
    pub auth: Option<AcpAuth>,
}

pub struct AcpAdapter {
    profile: AcpProfile,
    child: Option<NdjsonChild>,
    caps: Option<Capabilities>,
    session: Option<ProviderSessionRef>,
    /// Working directory the active session was created/loaded with; ACP
    /// `session/load` requires it and `ProviderSessionRef` does not carry it.
    session_cwd: Option<String>,
    generation: u64,
    next_id: u64,
    /// JSON-RPC id of the in-flight `session/prompt` request, if any.
    pending_prompt: Option<u64>,
    pending_events: VecDeque<NormalizedEvent>,
    last_turn_result: Option<Value>,
    interrupt_pending: bool,
    receipts: u64,
    closed_flag: bool,
}

const READY_DEADLINE: Duration = Duration::from_secs(120);
const ROUNDTRIP_DEADLINE: Duration = Duration::from_secs(120);
const TURN_POLL: Duration = Duration::from_millis(50);
const MAX_OBSERVE_LINES: usize = 8192;
const ACP_PROTOCOL_VERSION: u64 = 1;

impl AcpAdapter {
    pub fn new(profile: AcpProfile) -> Self {
        Self {
            profile,
            child: None,
            caps: None,
            session: None,
            session_cwd: None,
            generation: 0,
            next_id: 1,
            pending_prompt: None,
            pending_events: VecDeque::new(),
            last_turn_result: None,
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

    fn send_notification(&mut self, method: &str, params: Value) -> Result<()> {
        let child = self.child.as_mut().ok_or("TRANSPORT_LOSS")?;
        child.send_line(&json!({"jsonrpc":"2.0","method":method,"params":params}).to_string())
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

    /// Answer an agent→client JSON-RPC request. Permission requests follow
    /// the configured policy; everything else is refused explicitly.
    fn answer_agent_request(&mut self, msg: &Value) -> Result<()> {
        let id = msg["id"].clone();
        match msg["method"].as_str().unwrap_or("") {
            "session/request_permission" => {
                let result = match self.profile.permission_policy {
                    PermissionPolicy::Allow => {
                        let options = msg["params"]["options"].as_array();
                        let preferred = options.and_then(|opts| {
                            opts.iter()
                                .find(|o| o["kind"] == "allow_once")
                                .or_else(|| opts.first())
                        });
                        match preferred.and_then(|o| o["optionId"].as_str()) {
                            Some(option_id) => json!({"outcome":{
                                "outcome":"selected","optionId":option_id}}),
                            None => json!({"outcome":{"outcome":"cancelled"}}),
                        }
                    }
                    PermissionPolicy::Deny => {
                        json!({"outcome":{"outcome":"cancelled"}})
                    }
                };
                self.respond(&id, result)
            }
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
            // Agent→client request.
            self.answer_agent_request(msg)?;
            return Ok(None);
        }
        if has_method {
            // Notification.
            if msg["method"] == "session/update" {
                self.push_update_event(&msg["params"]);
            }
            return Ok(None);
        }
        if has_id {
            // Response.
            if let Some(want) = want_id {
                if msg["id"].as_u64() == Some(want) {
                    if let Some(err) = msg.get("error") {
                        return Err(format!(
                            "ACP_RPC_ERROR:{}",
                            err["message"].as_str().unwrap_or("unknown")
                        ));
                    }
                    return Ok(Some(msg["result"].clone()));
                }
            }
            // Unsolicited or stale response: the in-flight `session/prompt`
            // response is terminal turn evidence; anything else is ignored.
            if let Some(pid) = self.pending_prompt {
                if msg["id"].as_u64() == Some(pid) {
                    self.pending_prompt = None;
                    self.push_turn_result(msg);
                }
            }
            return Ok(None);
        }
        Ok(None)
    }

    /// Send a request and wait for its response, buffering notifications and
    /// answering agent requests meanwhile.
    fn roundtrip(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.send_request(method, params)?;
        let deadline = std::time::Instant::now() + ROUNDTRIP_DEADLINE;
        let mut lines = 0usize;
        loop {
            let remain = deadline.saturating_duration_since(std::time::Instant::now());
            if remain.is_zero() {
                return Err("ACP_ROUNDTRIP_TIMEOUT".into());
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
                        serde_json::from_str(&line).map_err(|_| "ACP_PROTOCOL_INVALID")?;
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
            receipt_id: format!("acp-receipt-{}", self.receipts),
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

    /// Buffer one `session/update` notification as a normalized event.
    fn push_update_event(&mut self, params: &Value) {
        let update = &params["update"];
        let kind = match update["sessionUpdate"].as_str().unwrap_or("") {
            "user_message_chunk" => "user.message",
            "agent_message_chunk" => "assistant.message",
            "agent_thought_chunk" => "assistant.thought",
            "tool_call" => "tool.call",
            "tool_call_update" => "tool.call_update",
            "plan" => "plan",
            "available_commands_update" => "commands.update",
            "current_mode_update" => "mode.update",
            "config_option_update" => "config.update",
            "session_info_update" => "session.info",
            "usage_update" => "usage.update",
            other => {
                self.push_event(
                    &format!("update.{other}"),
                    self.event_correlation(params),
                    params.clone(),
                );
                return;
            }
        };
        self.push_event(kind, self.event_correlation(params), params.clone());
    }

    /// The `session/prompt` response is the terminal turn evidence.
    fn push_turn_result(&mut self, msg: &Value) {
        self.receipts += 1;
        let generation = self
            .session
            .as_ref()
            .map(|s| s.connection_generation)
            .unwrap_or(0);
        let stop_reason = msg["result"]["stopReason"].as_str().unwrap_or("");
        let is_error = msg.get("error").is_some();
        let cancel = self.interrupt_pending && stop_reason == "cancelled";
        self.pending_events.push_back(NormalizedEvent {
            receipt_id: format!("acp-receipt-{}", self.receipts),
            provider_id: self.profile.provider_id.clone(),
            connection_generation: generation,
            kind: "turn.result".into(),
            correlation: Correlation::Exact,
            cursor: None,
            terminal_observed: true,
            cancel_observed: cancel,
            error: msg.get("error").cloned(),
            duplicate: false,
            payload: msg.clone(),
        });
        self.last_turn_result = Some(if is_error {
            msg["error"].clone()
        } else {
            msg["result"].clone()
        });
        self.interrupt_pending = false;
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

    /// Spawn the agent process and run `initialize`.
    fn ensure_spawned(&mut self) -> Result<()> {
        if self.child.is_some() {
            return Ok(());
        }
        let mut argv = vec![self.profile.bin.clone()];
        argv.extend(self.profile.extra_args.iter().cloned());
        let mut child = NdjsonChild::spawn_with_env(&argv, &self.profile.cwd, &self.profile.env)?;
        child.send_line(
            &json!({"jsonrpc":"2.0","id":self.next_id,"method":"initialize","params":{
                "protocolVersion":ACP_PROTOCOL_VERSION,
                "clientCapabilities":{
                    "fs":{"readTextFile":false,"writeTextFile":false},
                    "terminal":false},
                "clientInfo":{"name":"clinx","version":"0.1.0"}}})
            .to_string(),
        )?;
        let init_id = self.next_id;
        self.next_id += 1;
        let result = self.wait_response(&mut child, init_id, READY_DEADLINE)?;
        self.child = Some(child);
        self.caps = Some(self.capabilities_from(&result));
        // Authenticate only when the agent advertises auth methods and the
        // profile carries credentials; otherwise session/new surfaces the
        // provider's own auth error.
        let needs_auth = result["authMethods"]
            .as_array()
            .map(|m| !m.is_empty())
            .unwrap_or(false);
        if needs_auth {
            if let Some(auth) = self.profile.auth.clone() {
                self.roundtrip(
                    "authenticate",
                    json!({"methodId":auth.method_id,"_meta":auth.meta}),
                )?;
            }
        }
        Ok(())
    }

    /// Poll-driven wait used during spawn, before `self.child` is set.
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
                return Err("ACP_INIT_TIMEOUT".into());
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
                        serde_json::from_str(&line).map_err(|_| "ACP_PROTOCOL_INVALID")?;
                    // During initialize no session exists yet; answer stray
                    // agent requests and buffer session/update notifications.
                    if msg.get("method").is_some() && msg.get("id").is_some() {
                        // Reuse dispatch logic with a temporary child swap is
                        // not possible; answer inline.
                        self.answer_with(child, &msg)?;
                        continue;
                    }
                    if msg.get("method").is_some() {
                        if msg["method"] == "session/update" {
                            self.push_update_event(&msg["params"]);
                        }
                        continue;
                    }
                    if msg.get("id").is_some() && msg["id"].as_u64() == Some(want_id) {
                        if let Some(err) = msg.get("error") {
                            return Err(format!(
                                "ACP_RPC_ERROR:{}",
                                err["message"].as_str().unwrap_or("unknown")
                            ));
                        }
                        return Ok(msg["result"].clone());
                    }
                }
            }
        }
    }

    /// Answer an agent→client request while `self.child` is not yet the live
    /// transport (spawn handshake path).
    fn answer_with(&mut self, child: &mut NdjsonChild, msg: &Value) -> Result<()> {
        let id = msg["id"].clone();
        match msg["method"].as_str().unwrap_or("") {
            "session/request_permission" => {
                let result = match self.profile.permission_policy {
                    PermissionPolicy::Allow => json!({"outcome":{"outcome":"cancelled"}}),
                    PermissionPolicy::Deny => json!({"outcome":{"outcome":"cancelled"}}),
                };
                child.send_line(&json!({"jsonrpc":"2.0","id":id,"result":result}).to_string())
            }
            _ => child.send_line(
                &json!({"jsonrpc":"2.0","id":id,
                        "error":{"code":-32601,"message":"CLINX_ADAPTER_METHOD_NOT_ADVERTISED"}})
                .to_string(),
            ),
        }
    }

    fn capabilities_from(&self, init: &Value) -> Capabilities {
        let agent = &init["agentCapabilities"];
        let load_session = agent["loadSession"].as_bool().unwrap_or(false);
        let has_prompt_caps = agent.get("promptCapabilities").is_some();
        let version = init["agentInfo"]["version"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| init["agentInfo"]["name"].as_str().map(str::to_owned));
        let mut items = BTreeMap::new();
        let mut insert = |name: &str, state: CapabilityState| {
            items.insert(
                name.to_owned(),
                Capability {
                    name: name.to_owned(),
                    state,
                    evidence: Some("agent-client-protocol".into()),
                    provider_version: version.clone(),
                    detail: None,
                },
            );
        };
        insert(
            "session.prompt",
            if has_prompt_caps {
                CapabilityState::Supported
            } else {
                CapabilityState::Unknown
            },
        );
        insert(
            "session.resume",
            if load_session {
                CapabilityState::Supported
            } else {
                CapabilityState::Unsupported
            },
        );
        insert("session.interrupt", CapabilityState::Supported);
        insert("permission.callbacks", CapabilityState::Supported);
        insert("turn.exact_read", CapabilityState::Unsupported);
        insert("model.select", CapabilityState::Unknown);
        insert("model.list", CapabilityState::Unsupported);
        insert("tool.use", CapabilityState::Unknown);
        Capabilities {
            provider_id: self.profile.provider_id.clone(),
            provider_version: version,
            items,
        }
    }
}

fn session_params(cwd: &str) -> Value {
    json!({"cwd":cwd,"mcpServers":[]})
}

impl ProviderAdapter for AcpAdapter {
    fn provider_id(&self) -> &str {
        &self.profile.provider_id
    }

    fn handshake(&mut self) -> Result<Capabilities> {
        if self.closed_flag {
            return Err("ADAPTER_CLOSED".into());
        }
        self.ensure_spawned()?;
        self.caps.clone().ok_or("ACP_CAPS_UNAVAILABLE".into())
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
        if model.is_some() {
            // ACP v1 has no stable per-session model selection; model choice is
            // a spawn-time profile concern (`--model` etc. in extra_args).
            return Err("MODEL_SELECTION_REQUIRES_PROFILE".into());
        }
        self.ensure_spawned()?;
        let result = self.roundtrip("session/new", session_params(cwd))?;
        let handle = result["sessionId"]
            .as_str()
            .ok_or("ACP_SESSION_ID_MISSING")?
            .to_owned();
        self.generation += 1;
        let session = ProviderSessionRef {
            clinx_session_id: clinx_session_id.to_owned(),
            provider_id: self.profile.provider_id.clone(),
            provider_handle: handle,
            connection_generation: self.generation,
        };
        self.session = Some(session.clone());
        self.session_cwd = Some(cwd.to_owned());
        Ok(session)
    }

    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef> {
        if session.provider_id != self.profile.provider_id {
            return Err("SESSION_PROVIDER_CONFLICT".into());
        }
        self.ensure_spawned()?;
        self.generation += 1;
        let resumed = ProviderSessionRef {
            clinx_session_id: session.clinx_session_id.clone(),
            provider_id: session.provider_id.clone(),
            provider_handle: session.provider_handle.clone(),
            connection_generation: self.generation,
        };
        // Bind the session before session/load so replayed updates carry the
        // new generation and Exact correlation. ACP requires the original
        // session cwd; fall back to the process cwd when unknown.
        self.session = Some(resumed.clone());
        let cwd = self
            .session_cwd
            .clone()
            .unwrap_or_else(|| self.profile.cwd.to_string_lossy().into_owned());
        let mut params = session_params(&cwd);
        params["sessionId"] = json!(session.provider_handle);
        if let Err(e) = self.roundtrip("session/load", params) {
            self.session = None;
            return Err(e);
        }
        Ok(resumed)
    }

    /// `input` must be the ACP prompt content: either a string (sent as one
    /// text block) or an array of ACP content blocks passed through verbatim.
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
        if self.pending_prompt.is_some() {
            return Err("OPERATION_IN_FLIGHT".into());
        }
        let prompt = match input {
            Value::String(text) => json!([{"type":"text","text":text}]),
            Value::Array(_) => input.clone(),
            _ => return Err("ACP_PROMPT_CONTENT_INVALID".into()),
        };
        let id = self.send_request(
            "session/prompt",
            json!({"sessionId":session.provider_handle,"prompt":prompt}),
        )?;
        self.pending_prompt = Some(id);
        self.last_turn_result = None;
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
                        serde_json::from_str(&line).map_err(|_| "ACP_PROTOCOL_INVALID")?;
                    self.dispatch(&msg, None)?;
                }
            }
        }
        Ok(events)
    }

    fn exact_turn(&mut self, _session: &ProviderSessionRef, _turn: &str) -> Result<Value> {
        // ACP v1 has no turn-index read API; the `session/prompt` response
        // (`stopReason`) is the strongest exact evidence available.
        self.last_turn_result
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
        self.send_notification(
            "session/cancel",
            json!({"sessionId":session.provider_handle}),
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
        self.session_cwd = None;
        self.caps = None;
        Ok(())
    }
}
