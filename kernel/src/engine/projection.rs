//! Wire projection compatible with the existing MonitorApp `/v1` contract.
//!
//! The macOS client decodes snake_case keys and enforces a small number of
//! invariants (schema version, read-only mutation boundary, cursor shape).
//! Everything here is presentation only: no state is written.

use crate::engine::{
    Result, Store,
    model::{EventRow, ExecutionRow, TaskRow, seconds_between, terminal},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

pub fn cursor_for(task_ref: &str, seq: i64) -> String {
    format!("{}.{}", hash_prefix(task_ref), seq)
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

pub fn activity_page(task: &TaskRow, execution: Option<&ExecutionRow>, observed_at: &str) -> Value {
    json!({
        "schema_version": "1",
        "task_ref": task.task_ref,
        "execution_ref": execution
            .map(|value| value.execution_ref.clone())
            .unwrap_or_default(),
        "observed_at": observed_at,
        "execution_mode": task.execution_mode,
        "tmux_session": task.tmux_session,
        "source": "CODEX_NATIVE_HISTORY",
        "availability": "UNAVAILABLE",
        "reason": "ENGINE_ACTIVITY_NOT_CAPTURED",
        "items": [],
        "next_cursor": Value::Null,
        "older_cursor": Value::Null,
        "has_more": false,
    })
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
}
