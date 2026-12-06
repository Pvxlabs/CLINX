//! Wire projection compatible with the existing MonitorApp `/v1` contract.
//!
//! The macOS client decodes snake_case keys and enforces a small number of
//! invariants (schema version, read-only mutation boundary, cursor shape).
//! Everything here is presentation only: no state is written.

use crate::engine::{
    Result, Store,
    model::{EventRow, ExecutionRow, TaskRow, seconds_between, terminal},
};
use regex::Regex;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::sync::LazyLock;

/// MonitorApp's `ActivityPage.items` cap; keep the projection inside it.
pub const ACTIVITY_PAGE: usize = 40;
/// `ActivityMessage.text` must stay below the client's 16 KiB inspection cap.
const ACTIVITY_TEXT_BYTES: usize = 16_000;
/// Tool inputs are summarized, never returned in full.
const TOOL_DETAIL_CHARS: usize = 2_000;

static BEARER_SECRET: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}").expect("bearer pattern")
});
static SK_SECRET: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\bsk-[A-Za-z0-9_-]{12,}").expect("sk pattern"));
static ASSIGNED_SECRET: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)\b(api[_-]?key|authorization|access[_-]?token|token|secret|password)\s*([=:])\s*[^\s"',;]+"#)
        .expect("assigned secret pattern")
});

pub fn cursor_for(task_ref: &str, seq: i64) -> String {
    format!("{}.{}", hash_prefix(task_ref), seq)
}

/// Activity cursors use `_` rather than `.`: MonitorApp validates them with
/// `^[A-Za-z0-9_-]+$` before issuing the request.
pub fn activity_cursor(task_ref: &str, seq: i64) -> String {
    format!("{}_{}", hash_prefix(task_ref), seq)
}

pub fn parse_activity_cursor(task_ref: &str, cursor: &str) -> Result<i64> {
    let (prefix, seq) = cursor
        .split_once('_')
        .ok_or_else(|| "INVALID_CURSOR".to_string())?;
    if prefix != hash_prefix(task_ref) {
        return Err("CURSOR_RESET_REQUIRED".into());
    }
    if seq.is_empty() || seq.len() > 20 || !seq.bytes().all(|b| b.is_ascii_digit()) {
        return Err("INVALID_CURSOR".into());
    }
    seq.parse::<i64>().map_err(|_| "INVALID_CURSOR".into())
}

fn hash_prefix(task_ref: &str) -> String {
    let digest = Sha256::digest(task_ref.as_bytes());
    digest[..8].iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn parse_cursor(task_ref: &str, cursor: &str) -> Result<i64> {
    let (prefix, seq) = cursor
        .split_once('.')
        .ok_or_else(|| "INVALID_CURSOR".to_string())?;
    if prefix != hash_prefix(task_ref) {
        return Err("CURSOR_RESET_REQUIRED".into());
    }
    if seq.is_empty() || seq.len() > 20 || !seq.bytes().all(|b| b.is_ascii_digit()) {
        return Err("INVALID_CURSOR".into());
    }
    seq.parse::<i64>().map_err(|_| "INVALID_CURSOR".into())
}

pub fn health(now: &str, live: bool) -> Value {
    json!({
        "schema_version": "1",
        "status": "OK",
        "read_only": true,
        "observed_at": now,
        "authority_liveness": if live { "LIVE" } else { "STALE" },
        "auth_mode": "BEARER",
        "events_transport": "POLL",
        "authority": "UNIFIED_ENGINE",
        "observation_source": "ENGINE",
    })
}

pub fn task_page(
    store: &Store,
    tasks: &[TaskRow],
    observed_at: &str,
    next_offset: Option<usize>,
    has_more: bool,
) -> Result<Value> {
    let mut items = Vec::with_capacity(tasks.len());
    for task in tasks {
        let execution = store.latest_execution(&task.task_ref)?;
        let events = store.recent_events(&task.task_ref, 5)?;
        items.push(task_json(task, execution.as_ref(), &events, observed_at));
    }
    Ok(json!({
        "schema_version": "1",
        "observed_at": observed_at,
        "items": items,
        "next_offset": next_offset,
        "has_more": has_more,
    }))
}

pub fn task_detail(store: &Store, task: &TaskRow, observed_at: &str) -> Result<Value> {
    let execution = store.latest_execution(&task.task_ref)?;
    let events = store.recent_events(&task.task_ref, 20)?;
    Ok(task_json(task, execution.as_ref(), &events, observed_at))
}

pub fn task_json(
    task: &TaskRow,
    execution: Option<&ExecutionRow>,
    events: &[EventRow],
    observed_at: &str,
) -> Value {
    // The client's Active view only matches Running/Blocked. QUEUED is exposed
    // as DISPATCHING (a claimsRunning state) while `stage` keeps the real fact.
    let state = if task.state == "QUEUED" {
        "DISPATCHING"
    } else {
        task.state.as_str()
    };
    let execution_ref = execution.map(|value| value.execution_ref.clone());
    let execution_state = execution
        .map(|value| value.state.clone())
        .unwrap_or_else(|| "UNKNOWN".into());
    let elapsed = task
        .started_at
        .as_deref()
        .and_then(|start| seconds_between(start, task.completed_at.as_deref().unwrap_or(observed_at)));
    let finished = terminal(&task.state);
    let activity = activity_label(task, events);
    let observed = if task.last_progress_at.is_some() {
        task.last_progress_at.clone().unwrap_or_else(|| observed_at.into())
    } else {
        observed_at.to_owned()
    };
    let final_result = finished.then(|| final_result_json(task, execution_ref.as_deref()));
    let recent = event_page(
        &task.task_ref,
        events,
        false,
        observed_at,
        false,
    );
    json!({
        "schema_version": "1",
        "task_ref": task.task_ref,
        "execution_ref": execution_ref,
        "project": task.project,
        "title": task.title,
        "host": task.host,
        "state": state,
        "stage": task.stage,
        "execution_state": execution_state,
        "execution_stage": task.stage,
        "execution_mode": task.execution_mode,
        "tmux_session": task.tmux_session,
        "attach_command": task.tmux_session.as_deref().map(attach_command),
        "attach_new_command": task.tmux_session.as_deref().map(attach_new_command),
        "model": {
            "logical": task.provider,
            "resolved": task.model.clone().unwrap_or_else(|| task.provider.clone()),
        },
        "reasoning": Value::Null,
        "current_activity": {
            "kind": "ENGINE_STAGE",
            "label": activity,
            "observed_at": observed,
        },
        "blocker": if task.state == "FAILED" {
            json!({
                "code": task.error_code.clone().unwrap_or_else(|| "PROVIDER_FAILED".into()),
                "message": task.error_message.clone().unwrap_or_else(|| "Provider reported a failure.".into()),
            })
        } else {
            Value::Null
        },
        "timestamps": {
            "created_at": task.created_at,
            "updated_at": task.updated_at,
            "last_progress_at": task.last_progress_at,
            "started_at": task.started_at,
            "completed_at": task.completed_at,
            "observed_at": observed_at,
        },
        "elapsed_seconds": elapsed,
        "codex_running": task.state == "RUNNING",
        "retry_required": task.retry_required,
        "mutation_boundary": {
            "observer_read_only": true,
            "allowed_actions": [],
            "execution_operation_classes": [],
            "execution_surface": "UNIFIED_ENGINE",
            "authority_status": "UNIFIED_ENGINE",
        },
        "routing": {
            "host": {"identifier": task.host, "status": "READY"},
            "surface": {"identifier": task.provider, "status": "READY"},
            "provider": {"identifier": task.provider, "status": "READY"},
            "transport": {"identifier": "local", "status": "READY"},
        },
        "phases": [],
        "progress_percent": Value::Null,
        "progress_basis": "NO_PERSISTED_DENOMINATOR",
        "recent_events": recent,
        "host_operations": [],
        "host_operations_has_more": false,
        "final_result": final_result,
        "artifacts": [],
        "artifacts_status": "UNAVAILABLE",
        "menu_state": "READ_ONLY",
    })
}

fn activity_label(task: &TaskRow, events: &[EventRow]) -> String {
    // External CLI sessions are alive but waiting for the next prompt when the
    // last transcript turn ended. The JSON contract is unchanged; only the
    // human label translates the IDLE stage.
    if task.stage == "IDLE" {
        return "Idle".into();
    }
    if task.stage == "CANCELLED" {
        return "Cancelled".into();
    }
    if task.state == "QUEUED" {
        return match task.queue_reason.as_deref() {
            Some("WORKSPACE_BUSY") => "Waiting for workspace".into(),
            Some("CONCURRENCY_LIMIT") => "Waiting for a free slot".into(),
            _ => "Queued".into(),
        };
    }
    if task.state == "FAILED" {
        return task
            .error_code
            .clone()
            .unwrap_or_else(|| "Failed".into());
    }
    if task.state == "CANCELLED" {
        return "Cancelled".into();
    }
    if task.state == "COMPLETED" {
        return "Completed".into();
    }
    events
        .last()
        .map(|event| event_label(&event.kind))
        .unwrap_or_else(|| task.stage.clone())
}

fn event_label(kind: &str) -> String {
    match kind {
        "task.queued" => "Queued",
        "task.started" => "Starting",
        "execution.started" => "Execution started",
        "provider.session.init" => "Session ready",
        "provider.assistant.message" => "Assistant message",
        "provider.assistant.thinking" => "Thinking",
        "provider.assistant.tool_use" => "Tool use",
        "provider.assistant.content" => "Assistant content",
        "provider.user.message" => "User message",
        "provider.user.tool_result" => "Tool result",
        "provider.system.event" => "Session event",
        "provider.step" => "Working",
        "provider.result" => "Result received",
        "provider.error" => "Provider error",
        "provider.interrupted" => "Interrupted",
        "provider.stalled" => "Provider stalled",
        "provider.tmux.started" => "tmux session started",
        "provider.tmux.launch" => "Provider launched in tmux",
        "provider.tmux.resume" => "Provider session resumed",
        "provider.resume.fallback" => "Fresh session with upstream context",
        "provider.tmux.prompt_injected" => "Prompt injected",
        "provider.tmux.cancel_requested" => "Cancel sent to tmux",
        "provider.tmux.pane_dead" => "Pane exited",
        "provider.tmux.unavailable" => "tmux unavailable",
        "provider.hook.session_start" => "Session started",
        "provider.hook.stop" => "Session stopped",
        "engine.cancel.requested" => "Cancel requested",
        _ => "Running",
    }
    .into()
}

fn attach_command(session: &str) -> String {
    format!("tmux attach -t {session}")
}

fn attach_new_command(session: &str) -> String {
    format!("tmux new -As {session}")
}

fn final_result_json(task: &TaskRow, execution_ref: Option<&str>) -> Value {
    let text = task.result_text.clone().unwrap_or_default();
    let mut summary = text.clone();
    let mut truncated = false;
    if summary.len() > 4_000 {
        let mut end = 4_000;
        while !summary.is_char_boundary(end) {
            end -= 1;
        }
        summary.truncate(end);
        truncated = true;
    }
    json!({
        "execution_ref": execution_ref,
        "status": task.result_status.clone().unwrap_or_else(|| task.state.clone()),
        "summary": if summary.is_empty() { Value::Null } else { json!(summary) },
        "validation": Value::Null,
        "blockers": task.error_code,
        "next_state": Value::Null,
        "received_at": task.completed_at,
        "changed_files": Value::Null,
        "text_truncated": truncated,
        "redaction": "NONE",
    })
}

pub fn event_page(
    task_ref: &str,
    events: &[EventRow],
    has_more: bool,
    observed_at: &str,
    with_schema: bool,
) -> Value {
    let items = events
        .iter()
        .map(|event| {
            json!({
                "cursor": cursor_for(task_ref, event.seq),
                "event_ref": format!("evt_{}", event.seq),
                "kind": event.kind,
                "execution_ref": event.execution_ref,
                "occurred_at": event.occurred_at,
                "recorded_at": event.recorded_at,
            })
        })
        .collect::<Vec<_>>();
    let next = events
        .last()
        .map(|event| cursor_for(task_ref, event.seq))
        .unwrap_or_else(|| cursor_for(task_ref, 0));
    let mut page = json!({
        "observed_at": observed_at,
        "items": items,
        "next_cursor": next,
        "has_more": has_more,
        "coverage": "PARTIAL",
    });
    if with_schema {
        page["schema_version"] = json!("1");
        page["task_ref"] = json!(task_ref);
    }
    page
}

/// Project persisted provider events into the MonitorApp activity feed.
///
/// `execution_ref` is echoed exactly as requested: the client rejects a page
/// whose execution differs from the execution it is watching.
#[allow(clippy::too_many_arguments)]
pub fn activity_page(
    task: &TaskRow,
    execution_ref: &str,
    execution_started: bool,
    events: &[EventRow],
    observed_at: &str,
    next_cursor: Option<String>,
    older_cursor: Option<String>,
    has_more: bool,
) -> Value {
    let available = execution_started || !events.is_empty();
    let items = if available {
        events
            .iter()
            .filter_map(activity_item)
            .take(ACTIVITY_PAGE)
            .collect::<Vec<_>>()
    } else {
        Vec::new()
    };
    let (next_cursor, older_cursor, has_more) = if available {
        (next_cursor, older_cursor, has_more)
    } else {
        (None, None, false)
    };
    json!({
        "schema_version": "1",
        "task_ref": task.task_ref,
        "execution_ref": execution_ref,
        "observed_at": observed_at,
        "execution_mode": task.execution_mode,
        "tmux_session": task.tmux_session,
        "source": "CODEX_NATIVE_HISTORY",
        "availability": if available { "AVAILABLE" } else { "UNAVAILABLE" },
        "reason": if available { Value::Null } else { json!("EXACT_TURN_UNAVAILABLE") },
        "items": items,
        "next_cursor": next_cursor,
        "older_cursor": older_cursor,
        "has_more": has_more,
    })
}

fn activity_item(event: &EventRow) -> Option<Value> {
    let payload = serde_json::from_str::<Value>(&event.payload).unwrap_or(Value::Null);
    let (kind, body) = match event.kind.as_str() {
        "provider.assistant.thinking" => ("feedback", thinking_text(&payload)),
        "provider.assistant.message" | "provider.assistant.content" => {
            ("feedback", assistant_text(&payload))
        }
        "provider.assistant.tool_use" => ("feedback", tool_use_text(&payload)),
        "provider.user.tool_result" => ("feedback", tool_result_text(&payload)),
        "provider.user.message" => ("feedback", user_text(&payload)),
        "provider.result" => ("result", result_text(&payload)),
        "provider.error" => ("feedback", error_text(&payload)),
        "provider.interrupted" => ("feedback", detail_line("interrupted", &payload, &[])),
        "provider.stalled" => ("feedback", detail_line("stalled", &payload, &["idle_seconds"])),
        "provider.session.init" => ("feedback", detail_line("session ready", &payload, &["model"])),
        "provider.turn.accepted" => ("feedback", "prompt accepted".into()),
        "task.started" => ("feedback", detail_line("task started", &payload, &[])),
        "execution.started" => ("feedback", detail_line("execution started", &payload, &[])),
        "provider.tmux.started" => (
            "feedback",
            detail_line("tmux session started", &payload, &["tmux_session"]),
        ),
        "provider.tmux.launch" => (
            "feedback",
            detail_line("provider launched in tmux", &payload, &["tmux_session"]),
        ),
        "provider.tmux.resume" => {
            let label = if payload["mode"].as_str() == Some("fast_path") {
                "follow-up in the live pane"
            } else {
                "provider session resumed"
            };
            ("feedback", detail_line(label, &payload, &["tmux_session"]))
        }
        "provider.resume.fallback" => (
            "feedback",
            detail_line(
                "fresh session with upstream context",
                &payload,
                &["provider", "reason"],
            ),
        ),
        "provider.tmux.trust_accepted" => (
            "feedback",
            detail_line("workspace trust accepted", &payload, &["tmux_session"]),
        ),
        "provider.tmux.prompt_injected" => (
            "feedback",
            detail_line("prompt injected", &payload, &["tmux_session", "bytes"]),
        ),
        "provider.tmux.cancel_requested" => (
            "feedback",
            detail_line("cancel sent to tmux", &payload, &["tmux_session"]),
        ),
        "provider.tmux.pane_dead" => (
            "feedback",
            detail_line("tmux pane exited", &payload, &["pane_dead_status", "pane_dead_signal"]),
        ),
        "provider.tmux.unavailable" => ("feedback", "tmux unavailable".into()),
        "provider.hook.session_start" => {
            ("feedback", detail_line("session started", &payload, &["model"]))
        }
        "provider.hook.stop" => (
            "feedback",
            detail_line("session stopped", &payload, &["termination_reason"]),
        ),
        "engine.cancel.requested" => ("feedback", "cancel requested".into()),
        _ => return None,
    };
    let body = redact(&body);
    let (text, truncated) = bounded(&body, ACTIVITY_TEXT_BYTES);
    if text.is_empty() && kind != "result" {
        return None;
    }
    let text = if text.is_empty() {
        "Result received".to_owned()
    } else {
        text
    };
    Some(json!({
        "id": format!("evt_{}", event.seq),
        "ordinal": event.seq,
        "revision": event.seq,
        "timestamp_ms": timestamp_ms(event),
        "kind": kind,
        "text": text,
        "truncated": truncated,
    }))
}

fn thinking_text(payload: &Value) -> String {
    let body = payload
        .get("thinking")
        .and_then(Value::as_str)
        .or_else(|| payload.get("text").and_then(Value::as_str))
        .or_else(|| payload.pointer("/block/thinking").and_then(Value::as_str))
        .unwrap_or("");
    if body.trim().is_empty() {
        String::new()
    } else {
        format!("**Thinking**\n\n{body}")
    }
}

fn assistant_text(payload: &Value) -> String {
    if let Some(text) = payload.get("text").and_then(Value::as_str) {
        return text.to_owned();
    }
    for pointer in ["/message/content", "/content", "/block"] {
        if let Some(value) = payload.pointer(pointer) {
            let text = render_blocks(value);
            if !text.trim().is_empty() {
                return text;
            }
        }
    }
    if let Some(step) = payload.get("step_update") {
        for key in ["text", "text_delta", "content", "response"] {
            if let Some(text) = step.get(key).and_then(Value::as_str) {
                return text.to_owned();
            }
        }
    }
    String::new()
}

fn user_text(payload: &Value) -> String {
    if let Some(content) = payload
        .pointer("/message/content")
        .or_else(|| payload.get("content"))
    {
        let rendered = render_blocks(content);
        if !rendered.trim().is_empty() {
            return rendered;
        }
    }
    payload
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned()
}

fn render_blocks(value: &Value) -> String {
    match value {
        Value::Array(blocks) => blocks.iter().filter_map(render_block).collect::<Vec<_>>().join("\n\n"),
        Value::Object(_) => render_block(value).unwrap_or_default(),
        Value::String(text) => text.clone(),
        _ => String::new(),
    }
}

fn render_block(block: &Value) -> Option<String> {
    match block.get("type").and_then(Value::as_str).unwrap_or("") {
        "text" => block.get("text").and_then(Value::as_str).map(str::to_owned),
        "thinking" => block
            .get("thinking")
            .and_then(Value::as_str)
            .map(|text| format!("**Thinking**\n\n{text}")),
        "tool_use" => Some(tool_use_text(block)),
        "tool_result" => Some(tool_result_text(block)),
        _ => None,
    }
}

fn tool_use_text(payload: &Value) -> String {
    let block = payload.get("block").unwrap_or(payload);
    let name = block
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| payload.get("name").and_then(Value::as_str))
        .unwrap_or("tool");
    let input = block
        .get("input")
        .or_else(|| payload.get("input"))
        .unwrap_or(&Value::Null);
    let detail = bounded_chars(
        &serde_json::to_string(input).unwrap_or_default(),
        TOOL_DETAIL_CHARS,
    );
    format!("**Tool · {name}**\n\n{}", quote(&detail))
}

fn tool_result_text(payload: &Value) -> String {
    let block = payload.get("block").unwrap_or(payload);
    let is_error = block
        .get("is_error")
        .and_then(Value::as_bool)
        .or_else(|| payload.get("is_error").and_then(Value::as_bool))
        .unwrap_or(false);
    let content = block
        .get("content")
        .or_else(|| payload.get("content"))
        .unwrap_or(&Value::Null);
    let body = content_text(content);
    let label = if is_error {
        "**Tool error**"
    } else {
        "**Tool result**"
    };
    if body.trim().is_empty() {
        label.to_owned()
    } else {
        format!("{label}\n\n{}", quote(&body))
    }
}

fn content_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(items) => items
            .iter()
            .map(|item| {
                if let Some(text) = item.as_str() {
                    text.to_owned()
                } else if item.get("type").and_then(Value::as_str) == Some("text") {
                    item.get("text")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_owned()
                } else {
                    serde_json::to_string(item).unwrap_or_default()
                }
            })
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Object(object) if object.get("type").and_then(Value::as_str) == Some("text") => {
            object
                .get("text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned()
        }
        Value::Null => String::new(),
        other => serde_json::to_string(other).unwrap_or_default(),
    }
}

fn result_text(payload: &Value) -> String {
    let status = payload
        .get("result_status")
        .and_then(Value::as_str)
        .or_else(|| payload.pointer("/result/status").and_then(Value::as_str))
        .unwrap_or("");
    let mut text = payload
        .get("text")
        .and_then(Value::as_str)
        .or_else(|| payload.get("result").and_then(Value::as_str))
        .or_else(|| payload.pointer("/result/response").and_then(Value::as_str))
        .or_else(|| payload.get("response").and_then(Value::as_str))
        .unwrap_or("")
        .to_owned();
    let failed = payload.get("is_error").and_then(Value::as_bool).unwrap_or(false)
        || payload.get("error").is_some_and(|value| !value.is_null())
        || (!status.is_empty()
            && !matches!(status.to_ascii_uppercase().as_str(), "SUCCESS" | "PASS"));
    if failed {
        if text.trim().is_empty() {
            text = payload
                .pointer("/result/error")
                .and_then(Value::as_str)
                .or_else(|| payload.get("error").and_then(Value::as_str))
                .unwrap_or("")
                .to_owned();
        }
        let label = if status.is_empty() { "FAILED" } else { status };
        if text.trim().is_empty() {
            format!("**Result · {label}**")
        } else {
            format!("**Result · {label}**\n\n{text}")
        }
    } else if text.trim().is_empty() {
        "Result received".to_owned()
    } else {
        text
    }
}

fn error_text(payload: &Value) -> String {
    let code = payload
        .get("error_code")
        .and_then(Value::as_str)
        .unwrap_or("PROVIDER_ERROR");
    let message = payload
        .get("message")
        .and_then(Value::as_str)
        .or_else(|| payload.get("error").and_then(Value::as_str))
        .or_else(|| payload.get("pane_tail").and_then(Value::as_str))
        .unwrap_or("");
    if message.trim().is_empty() {
        format!("**Provider error · {code}**")
    } else {
        format!("**Provider error · {code}**\n\n{message}")
    }
}

fn detail_line(label: &str, payload: &Value, keys: &[&str]) -> String {
    let details = keys
        .iter()
        .filter_map(|key| payload.get(*key))
        .filter_map(|value| match value {
            Value::String(text) => Some(text.clone()),
            Value::Number(number) => Some(number.to_string()),
            _ => None,
        })
        .filter(|value| !value.is_empty())
        .collect::<Vec<_>>();
    if details.is_empty() {
        format!("_{label}_")
    } else {
        format!("_{label}_ · {}", details.join(" · "))
    }
}

fn quote(text: &str) -> String {
    text.lines()
        .map(|line| format!("> {line}"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn timestamp_ms(event: &EventRow) -> Option<i64> {
    let raw = event.occurred_at.as_deref().unwrap_or(&event.recorded_at);
    chrono::DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|value| value.timestamp_millis())
}

fn bounded(text: &str, max_bytes: usize) -> (String, bool) {
    let text = text.trim();
    if text.len() <= max_bytes {
        return (text.to_owned(), false);
    }
    let suffix = "\n\n…[truncated]";
    let mut end = max_bytes.saturating_sub(suffix.len());
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}{}", &text[..end], suffix), true)
}

fn bounded_chars(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_owned();
    }
    let mut out = text.chars().take(max_chars).collect::<String>();
    out.push('…');
    out
}

fn redact(text: &str) -> String {
    let text = BEARER_SECRET.replace_all(text, "Bearer [REDACTED]");
    let text = SK_SECRET.replace_all(&text, "sk-[REDACTED]");
    ASSIGNED_SECRET
        .replace_all(&text, "${1}${2}[REDACTED]")
        .into_owned()
}

pub fn observation_page() -> Value {
    json!({
        "schema_version": "clinx-observation-v1",
        "items": [],
        "next_cursor": Value::Null,
        "has_more": false,
        "coverage": {},
        "retention_evicted": 0,
        "sources": [],
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_roundtrip_and_reset() {
        let cursor = cursor_for("tsk_abc", 42);
        assert_eq!(parse_cursor("tsk_abc", &cursor).unwrap(), 42);
        let other = cursor_for("tsk_other", 42);
        assert_eq!(parse_cursor("tsk_abc", &other).unwrap_err(), "CURSOR_RESET_REQUIRED");
        assert_eq!(parse_cursor("tsk_abc", "bad").unwrap_err(), "INVALID_CURSOR");
    }

    #[test]
    fn activity_cursor_matches_monitorapp_shape() {
        let cursor = activity_cursor("tsk_abc", 42);
        assert_eq!(cursor, format!("{}_42", hash_prefix("tsk_abc")));
        assert!(
            cursor
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        );
        assert_eq!(parse_activity_cursor("tsk_abc", &cursor).unwrap(), 42);
        assert_eq!(
            parse_activity_cursor("tsk_abc", "bad.cursor").unwrap_err(),
            "INVALID_CURSOR"
        );
        let other = activity_cursor("tsk_other", 7);
        assert_eq!(
            parse_activity_cursor("tsk_abc", &other).unwrap_err(),
            "CURSOR_RESET_REQUIRED"
        );
    }

    fn task_row() -> TaskRow {
        TaskRow {
            task_ref: "tsk_abcdef".into(),
            workspace: "/tmp".into(),
            project: "tmp".into(),
            title: "activity".into(),
            host: "p620".into(),
            provider: "claude".into(),
            model: None,
            prompt: "do work".into(),
            effective_prompt: "do work".into(),
            state: "RUNNING".into(),
            stage: "RUNNING".into(),
            queue_reason: None,
            priority: 0,
            retry_required: false,
            created_at: crate::engine::model::now(),
            updated_at: crate::engine::model::now(),
            started_at: Some(crate::engine::model::now()),
            last_progress_at: None,
            completed_at: None,
            cancel_requested_at: None,
            error_code: None,
            error_message: None,
            result_status: None,
            result_text: None,
            parent_task_id: None,
            tmux_session: Some("clx-activity".into()),
            tmux_tag: None,
            execution_mode: "tmux".into(),
            continue_session: false,
            parent_session_id: None,
        }
    }

    fn event(seq: i64, kind: &str, payload: Value) -> EventRow {
        EventRow {
            seq,
            task_ref: "tsk_abcdef".into(),
            execution_ref: Some("exe_abcdef".into()),
            kind: kind.into(),
            correlation: "exact".into(),
            occurred_at: Some(crate::engine::model::now()),
            recorded_at: crate::engine::model::now(),
            payload: payload.to_string(),
            payload_bytes: 0,
        }
    }

    #[test]
    fn activity_projection_maps_provider_events_without_leaking_secrets() {
        let events = vec![
            event(7, "provider.assistant.thinking", json!({"thinking": "inspect"})),
            event(
                8,
                "provider.assistant.tool_use",
                json!({"name": "Read", "input": {"file_path": "/tmp/x"}}),
            ),
            event(
                9,
                "provider.user.tool_result",
                json!({"content": "body", "is_error": true}),
            ),
            event(
                10,
                "provider.assistant.message",
                json!({"text": "Done with sk-abcdefghijklmnop and Bearer abcdefghijklmnop"}),
            ),
            event(
                11,
                "provider.result",
                json!({"result_status": "PASS", "text": "final answer"}),
            ),
        ];
        let page = activity_page(
            &task_row(),
            "exe_abcdef",
            true,
            &events,
            &crate::engine::model::now(),
            Some(activity_cursor("tsk_abcdef", 11)),
            Some(activity_cursor("tsk_abcdef", 7)),
            true,
        );
        assert_eq!(page["schema_version"], "1");
        assert_eq!(page["task_ref"], "tsk_abcdef");
        assert_eq!(page["execution_ref"], "exe_abcdef");
        assert_eq!(page["source"], "CODEX_NATIVE_HISTORY");
        assert_eq!(page["availability"], "AVAILABLE");
        assert_eq!(page["has_more"], true);
        let items = page["items"].as_array().unwrap();
        assert_eq!(items.len(), 5);
        assert_eq!(
            items.iter().map(|item| item["kind"].as_str().unwrap()).collect::<Vec<_>>(),
            vec!["feedback", "feedback", "feedback", "feedback", "result"]
        );
        assert_eq!(items[0]["ordinal"], 7);
        assert_eq!(items[0]["revision"], 7);
        assert!(items[0]["timestamp_ms"].is_i64());
        assert!(items[0]["text"].as_str().unwrap().contains("Thinking"));
        assert!(items[1]["text"].as_str().unwrap().contains("Read"));
        assert!(items[1]["text"].as_str().unwrap().contains("/tmp/x"));
        assert!(items[2]["text"].as_str().unwrap().contains("Tool error"));
        let assistant = items[3]["text"].as_str().unwrap();
        assert!(assistant.contains("[REDACTED]"));
        assert!(!assistant.contains("sk-abcdefghijklmnop"));
        assert!(!assistant.contains("Bearer abcdefghijklmnop"));
        assert_eq!(items[4]["text"], "final answer");
        assert!(
            items
                .iter()
                .all(|item| item["text"].as_str().unwrap().len() <= ACTIVITY_TEXT_BYTES)
        );
    }

    #[test]
    fn activity_projection_is_unavailable_before_execution_and_bounded_after() {
        let task = task_row();
        let page = activity_page(
            &task,
            "exe_abcdef",
            false,
            &[],
            &crate::engine::model::now(),
            Some(activity_cursor("tsk_abcdef", 0)),
            None,
            false,
        );
        assert_eq!(page["availability"], "UNAVAILABLE");
        assert_eq!(page["reason"], "EXACT_TURN_UNAVAILABLE");
        assert!(page["next_cursor"].is_null());
        assert!(page["older_cursor"].is_null());
        assert_eq!(page["has_more"], false);

        let huge = event(
            12,
            "provider.assistant.message",
            json!({"text": "x".repeat(40_000)}),
        );
        let page = activity_page(
            &task,
            "exe_abcdef",
            true,
            &[huge],
            &crate::engine::model::now(),
            None,
            None,
            false,
        );
        let item = &page["items"][0];
        assert_eq!(item["truncated"], true);
        assert!(
            item["text"].as_str().unwrap().len() <= ACTIVITY_TEXT_BYTES,
            "activity text must fit the client cap"
        );
    }
}
