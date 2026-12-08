//! MCP stdio surface for the unified engine.
//!
//! The framing is the same newline-delimited JSON-RPC loop used by the legacy
//! `clinx-mcp`, but the tool surface is the six engine tools. No authority
//! socket or provider credential crosses this boundary.

use crate::engine::{
    Result, Store, model, projection,
    store::{CancelOutcome, SubmitRequest},
    tmux,
};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    sync::Arc,
    time::{Duration, Instant},
};

pub fn registry() -> Value {
    serde_json::from_str(include_str!("../../../clinx/mcp/engine-registry.json"))
        .expect("compiled engine MCP registry")
}

/// Wrap a tool payload in the MCP `tools/call` result envelope.
pub fn tool_result(v: Value, error: bool) -> Value {
    json!({"resultType":"complete","content":[{"type":"text","text":serde_json::to_string(&v).unwrap()}],"structuredContent":v,"isError":error})
}

pub struct Surface {
    store: Arc<Store>,
    tmux: tmux::Runtime,
}

impl Surface {
    /// tmux-disabled surface for embedded/unit use. Production callers use
    /// `with_tmux` so placeholder sessions are created at submit time.
    pub fn new(store: Arc<Store>) -> Self {
        Self {
            store,
            tmux: tmux::Runtime::disabled(),
        }
    }

    pub fn with_tmux(store: Arc<Store>, tmux: tmux::Runtime) -> Self {
        Self { store, tmux }
    }

    pub fn invoke(&self, name: &str, arguments: &Value) -> Result<Value> {
        if !arguments.is_object() {
            return Err("INVALID_ARGUMENTS".into());
        }
        match name {
            "clinx_submit_task" => self.submit(arguments),
            "clinx_list_tasks" => self.list(arguments),
            "clinx_get_task" => self.get(arguments),
            "clinx_get_events" => self.events(arguments),
            "clinx_wait_task" => self.wait(arguments),
            "clinx_cancel_task" => self.cancel(arguments),
            _ => Err("TOOL_NOT_FOUND".into()),
        }
    }

    fn submit(&self, arguments: &Value) -> Result<Value> {
        let provider = required_str(arguments, "provider")?;
        if !model::provider_supported(provider) {
            return Err("PROVIDER_UNSUPPORTED".into());
        }
        let workspace = required_str(arguments, "workspace")?;
        let prompt = required_str(arguments, "prompt")?;
        let parent_task_id = optional_str(arguments, "parent_task_id")?;
        let execution_mode = optional_str(arguments, "execution_mode")?;
        let tmux_tag = optional_str(arguments, "tmux_tag")?;
        let continue_session = optional_bool(arguments, "continue_session")?.unwrap_or(false);
        let task = self.store.submit(SubmitRequest {
            provider: provider.to_owned(),
            workspace: workspace.to_owned(),
            prompt: prompt.to_owned(),
            title: optional_str(arguments, "title")?,
            project: optional_str(arguments, "project")?,
            model: optional_str(arguments, "model")?,
            parent_task_id,
            execution_mode,
            tmux_tag,
            continue_session,
        })?;
        let parent = match task.parent_task_id.as_deref() {
            Some(reference) => self.store.get_task(reference)?,
            None => None,
        };
        let mut session = task.tmux_session.clone();
        let mut attach_ready = false;
        let mut session_reused = false;
        let mut ensure_session = true;
        if let Some(current) = session.clone() {
            let reuse_candidate = task.continue_session
                && parent
                    .as_ref()
                    .and_then(|parent| parent.tmux_session.as_deref())
                    == Some(current.as_str());
            if reuse_candidate {
                let inspection = self.tmux.inspect(&current);
                let alive = inspection["alive"] == true && inspection["pane_dead"] == false;
                if alive {
                    // The parent pane is still in its TUI: paste into it.
                    session_reused = true;
                    attach_ready = true;
                } else {
                    // The parent session died; keep the follow-up on a fresh
                    // session and resume the native conversation from the
                    // recorded provider handle.
                    let replacement = tmux::session_name(&task.task_ref, task.tmux_tag.as_deref())?;
                    match self
                        .store
                        .retarget_tmux_session(&task.task_ref, &replacement)
                    {
                        Ok(true) => session = Some(replacement),
                        Ok(false) => {
                            // The scheduler claimed the task first; the runner
                            // owns the pane now. Follow the row's session and
                            // do not create a placeholder it will not use.
                            session = self
                                .store
                                .get_task(&task.task_ref)?
                                .and_then(|current| current.tmux_session);
                            attach_ready = session
                                .as_deref()
                                .is_some_and(|session| self.tmux.inspect(session)["alive"] == true);
                            ensure_session = false;
                        }
                        Err(error) => {
                            let _ = self.store.fail_queued(&task.task_ref, &error);
                            return Err(error);
                        }
                    }
                }
            }
            if ensure_session
                && !session_reused
                && let Some(session) = session.as_deref()
            {
                match self.tmux.ensure(&task.task_ref, session) {
                    Ok(ready) => attach_ready = ready,
                    Err(error) if error == "TMUX_SESSION_CONFLICT" => {
                        let _ = self.store.fail_queued(&task.task_ref, &error);
                        return Err(error);
                    }
                    Err(error) => {
                        // tmux unavailable is not fatal for enqueue: the task
                        // is still visible and can be cancelled or retried.
                        let _ = self.store.append_event(
                            &task.task_ref,
                            None,
                            "provider.tmux.unavailable",
                            "unknown",
                            None,
                            &json!({"error_code": error}),
                        );
                    }
                }
            }
        }
        Ok(json!({
            "task_ref": task.task_ref,
            "parent_task_id": task.parent_task_id,
            "provider": task.provider,
            "workspace": task.workspace,
            "project": task.project,
            "title": task.title,
            "state": task.state,
            "queue_reason": task.queue_reason,
            "created_at": task.created_at,
            "upstream_context_injected": task.effective_prompt != task.prompt,
            "execution_mode": task.execution_mode,
            "continue_session": task.continue_session,
            "session_reused": session_reused,
            "tmux_session": session,
            "attach_command": session.as_deref().map(attach_command),
            "attach_new_command": session.as_deref().map(attach_new_command),
            "attach_ready": attach_ready,
        }))
    }

    fn list(&self, arguments: &Value) -> Result<Value> {
        let kind = optional_str(arguments, "state")?.unwrap_or_else(|| "all".into());
        if !matches!(kind.as_str(), "active" | "recent" | "all") {
            return Err("STATE_INVALID".into());
        }
        let limit = optional_usize(arguments, "limit")?
            .unwrap_or(50)
            .clamp(1, 100);
        let offset = optional_usize(arguments, "offset")?.unwrap_or(0);
        let mut tasks = self.store.list_tasks(&kind, limit + 1, offset)?;
        let has_more = tasks.len() > limit;
        tasks.truncate(limit);
        let observed_at = model::now();
        let items = tasks
            .iter()
            .map(|task| {
                json!({
                    "task_ref": task.task_ref,
                    "parent_task_id": task.parent_task_id,
                    "provider": task.provider,
                    "workspace": task.workspace,
                    "project": task.project,
                    "title": task.title,
                    "state": task.state,
                    "stage": task.stage,
                    "queue_reason": task.queue_reason,
                    "execution_mode": task.execution_mode,
                    "tmux_session": task.tmux_session,
                    "created_at": task.created_at,
                    "started_at": task.started_at,
                    "completed_at": task.completed_at,
                    "last_progress_at": task.last_progress_at,
                    "result_status": task.result_status,
                })
            })
            .collect::<Vec<_>>();
        Ok(json!({
            "observed_at": observed_at,
            "items": items,
            "next_offset": has_more.then_some(offset + limit),
            "has_more": has_more,
        }))
    }

    fn get(&self, arguments: &Value) -> Result<Value> {
        self.task_view(required_str(arguments, "task_ref")?)
    }

    /// Block until the task reaches a terminal state or the timeout expires.
    /// Polling is a read-only `store.get_task`; the response is `clinx_get_task`
    /// plus `timed_out` and `waited_ms`.
    fn wait(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        // Existence is validated before anything else, so an unknown reference
        // fails immediately even when the timeout options are malformed.
        if self.store.get_task(task_ref)?.is_none() {
            return Err("TASK_NOT_FOUND".into());
        }
        let timeout_s = optional_usize(arguments, "timeout_s")?.unwrap_or(300);
        if !(1..=600).contains(&timeout_s) {
            return Err("TIMEOUT_S_INVALID".into());
        }
        let poll_ms = optional_usize(arguments, "poll_ms")?.unwrap_or(1500);
        if !(250..=5000).contains(&poll_ms) {
            return Err("POLL_MS_INVALID".into());
        }
        let started = Instant::now();
        let deadline = started + Duration::from_secs(timeout_s as u64);
        let mut view = self.task_view(task_ref)?;
        loop {
            let terminal = view["state"].as_str().is_some_and(model::terminal);
            if terminal || Instant::now() >= deadline {
                break;
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            std::thread::sleep(remaining.min(Duration::from_millis(poll_ms as u64)));
            view = self.task_view(task_ref)?;
        }
        let timed_out = !view["state"].as_str().is_some_and(model::terminal);
        if let Some(object) = view.as_object_mut() {
            object.insert("timed_out".into(), json!(timed_out));
            object.insert(
                "waited_ms".into(),
                json!(started.elapsed().as_millis() as u64),
            );
        }
        Ok(view)
    }

    fn task_view(&self, task_ref: &str) -> Result<Value> {
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let execution = self.store.latest_execution(&task.task_ref)?;
        let execution = execution.map(|execution| {
            json!({
                "execution_ref": execution.execution_ref,
                "attempt": execution.attempt,
                "provider": execution.provider,
                "provider_handle": execution.provider_handle,
                "connection_generation": execution.connection_generation,
                "state": execution.state,
                "started_at": execution.started_at,
                "completed_at": execution.completed_at,
                "error_code": execution.error_code,
                "execution_mode": execution.execution_mode,
                "tmux_session": execution.tmux_session,
                "tmux_pane": execution.tmux_pane,
            })
        });
        let result = task.result_status.as_ref().map(|status| {
            json!({
                "status": status,
                "text": task.result_text,
            })
        });
        let tmux = task
            .tmux_session
            .as_deref()
            .map(|session| self.tmux.inspect(session));
        Ok(json!({
            "task_ref": task.task_ref,
            "parent_task_id": task.parent_task_id,
            "provider": task.provider,
            "model": task.model,
            "workspace": task.workspace,
            "project": task.project,
            "title": task.title,
            "state": task.state,
            "stage": task.stage,
            "queue_reason": task.queue_reason,
            "retry_required": task.retry_required,
            "created_at": task.created_at,
            "updated_at": task.updated_at,
            "started_at": task.started_at,
            "last_progress_at": task.last_progress_at,
            "completed_at": task.completed_at,
            "error_code": task.error_code,
            "error_message": task.error_message,
            "result_status": task.result_status,
            "result_text": task.result_text,
            "execution_mode": task.execution_mode,
            "continue_session": task.continue_session,
            "tmux_session": task.tmux_session,
            "attach_command": task.tmux_session.as_deref().map(attach_command),
            "attach_new_command": task.tmux_session.as_deref().map(attach_new_command),
            "tmux": tmux,
            "execution": execution,
            "result": result,
        }))
    }

    fn events(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let after = match optional_str(arguments, "after")? {
            Some(cursor) => projection::parse_cursor(&task.task_ref, &cursor)?,
            None => 0,
        };
        let limit = optional_usize(arguments, "limit")?
            .unwrap_or(100)
            .clamp(1, 200);
        let (rows, has_more) = self.store.events_after(&task.task_ref, after, limit)?;
        let items = rows
            .iter()
            .map(|event| {
                json!({
                    "seq": event.seq,
                    "cursor": projection::cursor_for(&task.task_ref, event.seq),
                    "kind": event.kind,
                    "correlation": event.correlation,
                    "execution_ref": event.execution_ref,
                    "occurred_at": event.occurred_at,
                    "recorded_at": event.recorded_at,
                    "payload_bytes": event.payload_bytes,
                    "payload": serde_json::from_str::<Value>(&event.payload).unwrap_or(Value::Null),
                })
            })
            .collect::<Vec<_>>();
        let next_cursor = rows
            .last()
            .map(|event| projection::cursor_for(&task.task_ref, event.seq))
            .unwrap_or_else(|| projection::cursor_for(&task.task_ref, 0));
        Ok(json!({
            "task_ref": task.task_ref,
            "items": items,
            "next_cursor": next_cursor,
            "has_more": has_more,
            "coverage": "PARTIAL",
        }))
    }

    fn cancel(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        if arguments["approved"] != true {
            return Err("APPROVAL_REQUIRED".into());
        }
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let outcome = self.store.request_cancel(&task.task_ref)?;
        let execution = self.store.latest_execution(&task.task_ref)?;
        let (cancel_requested, state) = match outcome {
            CancelOutcome::Cancelled => {
                if let Some(session) = task.tmux_session.as_deref() {
                    self.tmux.kill(session);
                }
                (true, model::TASK_CANCELLED)
            }
            CancelOutcome::Requested => (true, model::TASK_RUNNING),
            CancelOutcome::Terminal => (false, task.state.as_str()),
        };
        Ok(json!({
            "task_ref": task.task_ref,
            "state": state,
            "cancel_requested": cancel_requested,
            "execution_ref": execution.map(|value| value.execution_ref),
            "tmux_session": task.tmux_session,
            "attach_command": task.tmux_session.as_deref().map(attach_command),
            "attach_new_command": task.tmux_session.as_deref().map(attach_new_command),
        }))
    }
}

fn attach_command(session: &str) -> String {
    format!("tmux attach -t {session}")
}

fn attach_new_command(session: &str) -> String {
    format!("tmux new -As {session}")
}

fn required_str<'a>(arguments: &'a Value, key: &str) -> Result<&'a str> {
    arguments[key]
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("{key}_REQUIRED").to_ascii_uppercase())
}

fn optional_str(arguments: &Value, key: &str) -> Result<Option<String>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => {
            let value = value.trim();
            Ok((!value.is_empty()).then(|| value.to_owned()))
        }
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_bool(arguments: &Value, key: &str) -> Result<Option<bool>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(value)) => Ok(Some(*value)),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_usize(arguments: &Value, key: &str) -> Result<Option<usize>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(number)) => number
            .as_u64()
            .and_then(|value| usize::try_from(value).ok())
            .map(Some)
            .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase()),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

pub fn serve_stdio(store: Arc<Store>) -> Result<()> {
    serve_stdio_with(store, tmux::Runtime::disabled())
}

pub fn serve_stdio_with(store: Arc<Store>, tmux: tmux::Runtime) -> Result<()> {
    let surface = Surface::with_tmux(store, tmux);
    let registry = registry();
    let stdin = std::io::stdin();
    let mut input = BufReader::new(stdin.lock());
    let mut output = std::io::stdout().lock();
    loop {
        let mut frame = Vec::new();
        let read = (&mut input)
            .take((super::MAX_FRAME_BYTES + 1) as u64)
            .read_until(b'\n', &mut frame)
            .map_err(|_| "MCP_INPUT_UNAVAILABLE")?;
        if read == 0 {
            return Ok(());
        }
        if frame.len() > super::MAX_FRAME_BYTES {
            return Err("REQUEST_TOO_LARGE".into());
        }
        if frame.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        let request: Value = match serde_json::from_slice(&frame) {
            Ok(value) => value,
            Err(_) => {
                write_line(
                    &mut output,
                    &json!({"jsonrpc":"2.0","id":Value::Null,"error":{"code":-32700,"message":"invalid JSON"}}),
                )?;
                continue;
            }
        };
        if let Some(response) = handle(&surface, &registry, request) {
            write_line(&mut output, &response)?;
        }
    }
}

fn handle(surface: &Surface, registry: &Value, request: Value) -> Option<Value> {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let method = request["method"].as_str().unwrap_or("");
    let params = request.get("params").cloned().unwrap_or(json!({}));
    match method {
        "initialize" => {
            let protocol = params["protocolVersion"]
                .as_str()
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| registry["protocol"].as_str().unwrap_or("2025-06-18").into());
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": protocol,
                    "capabilities": {"tools": {"listChanged": false}},
                    "serverInfo": {
                        "name": registry["server_name"],
                        "version": registry["server_version"],
                    },
                    "instructions": registry["instructions"],
                }
            }))
        }
        "notifications/initialized" | "notifications/cancelled" => None,
        "ping" => Some(json!({"jsonrpc":"2.0","id":id,"result":{}})),
        "tools/list" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {"tools": registry["tools"]},
        })),
        "tools/call" => {
            let name = params["name"].as_str().unwrap_or("");
            let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
            Some(match surface.invoke(name, &arguments) {
                Ok(value) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": tool_result(value, false),
                }),
                Err(code) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": tool_result(
                        json!({"error_code": code, "read_only": true, "retry_required": false}),
                        true,
                    ),
                }),
            })
        }
        other => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {"code": -32601, "message": format!("method not found: {other}")},
        })),
    }
}

fn write_line(output: &mut impl Write, value: &Value) -> Result<()> {
    serde_json::to_writer(&mut *output, value).map_err(|_| "MCP_OUTPUT_UNAVAILABLE")?;
    output
        .write_all(b"\n")
        .and_then(|_| output.flush())
        .map_err(|_| "MCP_OUTPUT_UNAVAILABLE".to_string())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tool_result_wraps_structured_content_and_text() {
        let value = json!({"task_ref": "tsk_1", "state": "QUEUED"});
        let result = tool_result(value.clone(), false);
        assert_eq!(result["resultType"], "complete");
        assert_eq!(result["isError"], false);
        assert_eq!(result["structuredContent"], value);
        assert_eq!(result["content"][0]["type"], "text");
        assert_eq!(
            result["content"][0]["text"],
            serde_json::to_string(&value).unwrap()
        );
        assert_eq!(
            tool_result(json!({"error_code": "X"}), true)["isError"],
            true
        );
    }
}
