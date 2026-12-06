//! Read-only Observer HTTP projection for the macOS client.
//!
//! Reuses the hardened `observer_http` loopback server (bearer auth,
//! GET-only, bounded responses) and supplies the engine store as the read
//! source. Routes are unchanged from the existing MonitorApp contract.

use crate::engine::{Result, Store, model, projection};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};

const PAGE: usize = 100;

pub fn callback(
    store: Arc<Store>,
    token: String,
    heartbeat: Arc<AtomicU64>,
) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
    move |operation: &str, arguments: Value| match operation {
        "observer_http.context" => Ok(json!({
            "value": {"credential": token, "network_configured": true}
        })),
        "observer_http.credential" => Ok(json!({"value": token})),
        "observer_http.audit" => Ok(json!({"value": Value::Null})),
        "observer_http.read" => Ok(read(&store, &heartbeat, &arguments)),
        _ => Err("OBSERVER_HTTP_OPERATION_UNKNOWN".into()),
    }
}

fn read(store: &Store, heartbeat: &AtomicU64, args: &Value) -> Value {
    let target = args["target"].as_str().unwrap_or("");
    let method = args["method"].as_str().unwrap_or("");
    let arguments = &args["arguments"];
    let now = model::now();
    let live = model::unix_now().saturating_sub(heartbeat.load(Ordering::Acquire)) < 10;
    let outcome: std::result::Result<Value, (u16, &'static str)> = match (target, method) {
        ("store", "health") => Ok(projection::health(&now, live)),
        ("store", "list_tasks") => list_tasks(store, arguments, &now),
        ("store", "task") => task(store, arguments, &now),
        ("store", "task_events") => events(store, arguments, &now),
        ("store", "task_activity") => activity(store, arguments, &now),
        ("network", "list") => Ok(projection::observation_page()),
        ("network", _) => Err((404, "OBSERVATION_NOT_FOUND")),
        _ => Err((503, "PROJECTION_UNAVAILABLE")),
    };
    match outcome {
        Ok(value) => json!({"value": value}),
        Err((status, code)) => json!({"fault": {"kind": "api", "code": code, "status": status}}),
    }
}

fn list_tasks(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let state = match arguments["state"].as_str() {
        Some("active") => "active",
        Some("recent") => "recent",
        _ => return Err((400, "INVALID_QUERY")),
    };
    let offset = arguments["offset"]
        .as_u64()
        .and_then(|value| usize::try_from(value).ok())
        .unwrap_or(0);
    let mut tasks = store
        .list_tasks(state, PAGE + 1, offset)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    let has_more = tasks.len() > PAGE;
    tasks.truncate(PAGE);
    let next_offset = has_more.then_some(offset + PAGE);
    projection::task_page(store, &tasks, now, next_offset, has_more)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn task(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = task_ref(arguments)?;
    let task = store
        .get_task(&task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
        .ok_or((404, "TASK_NOT_FOUND"))?;
    projection::task_detail(store, &task, now).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn events(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = task_ref(arguments)?;
    let after = match arguments["after"].as_str().filter(|value| !value.is_empty()) {
        Some(cursor) => projection::parse_cursor(&task_ref, cursor).map_err(|code| {
            if code == "CURSOR_RESET_REQUIRED" {
                (409, "CURSOR_RESET_REQUIRED")
            } else {
                (400, "INVALID_QUERY")
            }
        })?,
        None => 0,
    };
    let (rows, has_more) = store
        .events_after(&task_ref, after, PAGE)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    Ok(projection::event_page(&task_ref, &rows, has_more, now, true))
}

fn activity(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = task_ref(arguments)?;
    let task = store
        .get_task(&task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
        .ok_or((404, "TASK_NOT_FOUND"))?;
    let execution_ref = arguments["execution_ref"]
        .as_str()
        .filter(|value| !value.is_empty())
        .ok_or((400, "INVALID_QUERY"))?;
    let execution = store
        .execution_for_task(&task_ref, execution_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    let after = activity_cursor_argument(&task_ref, arguments, "after")?;
    let before = activity_cursor_argument(&task_ref, arguments, "before")?;
    if after.is_some() && before.is_some() {
        return Err((400, "INVALID_QUERY"));
    }
    let limit = arguments["limit"]
        .as_u64()
        .and_then(|value| usize::try_from(value).ok())
        .unwrap_or(projection::ACTIVITY_PAGE)
        .clamp(1, projection::ACTIVITY_PAGE);
    let started = execution.is_some() || task.started_at.is_some();
    if execution.is_none() {
        return Ok(projection::activity_page(
            &task, execution_ref, started, &[], now, None, None, false,
        ));
    }
    let (events, next_cursor, older_cursor, has_more) = if let Some(after) = after {
        let (rows, has_more) = store
            .activity_after(&task_ref, execution_ref, after, limit)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq))
            .unwrap_or_else(|| projection::activity_cursor(&task_ref, after));
        (rows, Some(next), None, has_more)
    } else if let Some(before) = before {
        let (rows, has_more) = store
            .activity_before(&task_ref, execution_ref, before, limit)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq));
        let older = (has_more)
            .then(|| rows.first())
            .flatten()
            .map(|event| projection::activity_cursor(&task_ref, event.seq));
        (rows, next, older, has_more)
    } else {
        let (rows, has_more) = store
            .activity_latest(&task_ref, execution_ref, limit)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq))
            .unwrap_or_else(|| projection::activity_cursor(&task_ref, 0));
        let older = (has_more)
            .then(|| rows.first())
            .flatten()
            .map(|event| projection::activity_cursor(&task_ref, event.seq));
        (rows, Some(next), older, has_more)
    };
    Ok(projection::activity_page(
        &task,
        execution_ref,
        started,
        &events,
        now,
        next_cursor,
        older_cursor,
        has_more,
    ))
}

fn activity_cursor_argument(
    task_ref: &str,
    arguments: &Value,
    key: &str,
) -> std::result::Result<Option<i64>, (u16, &'static str)> {
    let Some(cursor) = arguments[key].as_str().filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    projection::parse_activity_cursor(task_ref, cursor)
        .map(Some)
        .map_err(|code| {
            if code == "CURSOR_RESET_REQUIRED" {
                (409, "CURSOR_RESET_REQUIRED")
            } else {
                (400, "INVALID_QUERY")
            }
        })
}

fn task_ref(arguments: &Value) -> std::result::Result<String, (u16, &'static str)> {
    let value = arguments["task_ref"].as_str().unwrap_or("");
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
    {
        return Err((400, "INVALID_QUERY"));
    }
    Ok(value.to_owned())
}
