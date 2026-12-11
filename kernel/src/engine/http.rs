//! Observer HTTP projection for the macOS client.
//!
//! Reuses the hardened `observer_http` loopback server (bearer auth, bounded
//! responses) and supplies the engine store as the source. Task/health reads
//! stay GET-only; `/v1/archives` is the single writable surface so every client
//! shares one server-side archive preference.

use crate::engine::{
    Result, Store, capsules, model, projection,
    store::{ArchiveWrite, ArchivedTaskRow},
};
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
        // Server-owned release root for `/v1/app/latest` and `/v1/app/download`.
        // The client never supplies a path; routes join fixed filenames to it.
        "observer_http.app_root" => Ok(json!({
            "value": crate::observer_http::releases_dir()
                .map(|path| path.to_string_lossy().into_owned())
        })),
        "observer_http.read" => Ok(read(&store, &heartbeat, &arguments)),
        // The unified engine is the only server that accepts archive writes;
        // every other target stays on the read-only projection below.
        "observer_http.write" => Ok(write(&store, &arguments)),
        _ => Err("OBSERVER_HTTP_OPERATION_UNKNOWN".into()),
    }
}

fn write(store: &Store, args: &Value) -> Value {
    let target = args["target"].as_str().unwrap_or("");
    let method = args["method"].as_str().unwrap_or("");
    let arguments = &args["arguments"];
    let outcome: std::result::Result<Value, (u16, &'static str)> = match (target, method) {
        ("store", "list_archives") => list_archives(store),
        ("store", "archive_tasks") => archive_tasks(store, arguments),
        ("store", "unarchive_task") => unarchive_task(store, arguments),
        _ => Err((404, "NOT_FOUND")),
    };
    match outcome {
        Ok(value) => json!({"value": value}),
        Err((status, code)) => json!({"fault": {"kind": "api", "code": code, "status": status}}),
    }
}

fn archive_page(rows: &[ArchivedTaskRow]) -> Value {
    json!({
        "schema_version": "1",
        "items": rows.iter().map(|row| json!({
            "task_ref": row.task_ref,
            "execution_ref": row.execution_ref,
            "title": row.title,
            "archived_at": row.archived_at,
        })).collect::<Vec<_>>()
    })
}

fn list_capsules(store: &Store) -> std::result::Result<Value, (u16, &'static str)> {
    let dir = capsules::capsules_root_for_db(store.path());
    capsules::list_capsules_page(&dir).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn list_archives(store: &Store) -> std::result::Result<Value, (u16, &'static str)> {
    let rows = store
        .list_archived_tasks()
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    Ok(archive_page(&rows))
}

fn archive_tasks(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let items = arguments["items"]
        .as_array()
        .ok_or((400, "INVALID_QUERY"))?;
    if items.len() > 500 {
        return Err((400, "INVALID_QUERY"));
    }
    let mut writes = Vec::with_capacity(items.len());
    for item in items {
        writes.push(ArchiveWrite {
            task_ref: archive_task_ref(&item["task_ref"])?.to_owned(),
            execution_ref: archive_identifier(&item["execution_ref"])?,
            title: archive_title(&item["title"])?.to_owned(),
            archived_at: archive_timestamp(&item["archived_at"])?,
        });
    }
    store
        .archive_tasks(&writes)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    list_archives(store)
}

fn unarchive_task(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = archive_task_ref(&arguments["task_ref"])?;
    store
        .unarchive_task(task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    list_archives(store)
}

fn archive_task_ref(value: &Value) -> std::result::Result<&str, (u16, &'static str)> {
    let value = value.as_str().unwrap_or("");
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
    {
        return Err((400, "INVALID_QUERY"));
    }
    Ok(value)
}

fn archive_identifier(value: &Value) -> std::result::Result<Option<String>, (u16, &'static str)> {
    match value {
        Value::Null => Ok(None),
        Value::String(value) if !value.is_empty() && value.len() <= 128 => {
            if value
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
            {
                Ok(Some(value.clone()))
            } else {
                Err((400, "INVALID_QUERY"))
            }
        }
        _ => Err((400, "INVALID_QUERY")),
    }
}

fn archive_title(value: &Value) -> std::result::Result<&str, (u16, &'static str)> {
    let value = value.as_str().unwrap_or("");
    if value.is_empty() || value.len() > 512 || value.chars().any(char::is_control) {
        return Err((400, "INVALID_QUERY"));
    }
    Ok(value)
}

fn archive_timestamp(value: &Value) -> std::result::Result<Option<String>, (u16, &'static str)> {
    match value {
        Value::Null => Ok(None),
        Value::String(value) if !value.is_empty() && value.len() <= 64 => {
            if value.chars().any(char::is_control) {
                Err((400, "INVALID_QUERY"))
            } else {
                Ok(Some(value.clone()))
            }
        }
        _ => Err((400, "INVALID_QUERY")),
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
        ("store", "list_archives") => list_archives(store),
        ("store", "list_capsules") => list_capsules(store),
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
    let after = match arguments["after"]
        .as_str()
        .filter(|value| !value.is_empty())
    {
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
    Ok(projection::event_page(
        &task_ref, &rows, has_more, now, true,
    ))
}

fn activity(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let query = projection::ActivityQueryArgs::from_arguments(arguments)?;
    let task_ref = query.task_ref;
    let execution_ref = query.execution_ref.as_str();
    let task = store
        .get_task(&task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
        .ok_or((404, "TASK_NOT_FOUND"))?;
    let execution = store
        .execution_for_task(&task_ref, execution_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    let after = activity_cursor_argument(&task_ref, arguments, "after")?;
    let before = activity_cursor_argument(&task_ref, arguments, "before")?;
    let limit = query.limit;
    let compact = query.compact;
    let started = execution.is_some() || task.started_at.is_some();
    if execution.is_none() {
        return Ok(projection::activity_page_opts(
            &task,
            execution_ref,
            started,
            &[],
            now,
            None,
            None,
            false,
            compact,
        ));
    }
    let (events, next_cursor, older_cursor, has_more) = if let Some(after) = after {
        let (rows, has_more) = store
            .activity_after_opts(&task_ref, execution_ref, after, limit, compact)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq))
            .unwrap_or_else(|| projection::activity_cursor(&task_ref, after));
        (rows, Some(next), None, has_more)
    } else if let Some(before) = before {
        let (rows, has_more) = store
            .activity_before_opts(&task_ref, execution_ref, before, limit, compact)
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
            .activity_latest_opts(&task_ref, execution_ref, limit, compact)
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
    Ok(projection::activity_page_opts(
        &task,
        execution_ref,
        started,
        &events,
        now,
        next_cursor,
        older_cursor,
        has_more,
        compact,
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        path::Path,
        sync::{Arc, atomic::AtomicU64},
    };

    fn engine_callback(
        dir: &Path,
    ) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
        let store = Arc::new(Store::open(&dir.join("archive.sqlite3")).unwrap());
        engine_callback_with(store)
    }

    fn engine_callback_with(
        store: Arc<Store>,
    ) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
        callback(
            store,
            "archive_token_xxxxxxxxxxxxxxxx".into(),
            Arc::new(AtomicU64::new(1)),
        )
    }

    fn write_call(
        call: &impl Fn(&str, Value) -> Result<Value>,
        method: &str,
        args: Value,
    ) -> Value {
        call(
            "observer_http.write",
            json!({"target":"store","method":method,"arguments":args}),
        )
        .unwrap()
    }

    fn read_call(call: &impl Fn(&str, Value) -> Result<Value>, method: &str) -> Value {
        call(
            "observer_http.read",
            json!({"target":"store","method":method,"arguments":{}}),
        )
        .unwrap()
    }

    #[test]
    fn archive_routes_write_read_and_restore_through_sqlite() {
        let dir = tempfile::tempdir().unwrap();
        let call = engine_callback(dir.path());

        let page = write_call(
            &call,
            "archive_tasks",
            json!({"items":[
                {"task_ref":"tsk_a","execution_ref":"exe_a","title":"Alpha","archived_at":"2026-01-02T00:00:00Z"},
                {"task_ref":"tsk_b","title":"Beta","archived_at":"2026-01-01T00:00:00Z"}
            ]}),
        );
        let page = &page["value"];
        assert_eq!(page["schema_version"], "1");
        assert_eq!(page["items"].as_array().unwrap().len(), 2);
        assert_eq!(page["items"][0]["task_ref"], "tsk_a");
        assert_eq!(page["items"][0]["execution_ref"], "exe_a");

        // Re-archiving is idempotent and updates the display title.
        let page = write_call(
            &call,
            "archive_tasks",
            json!({"items":[{"task_ref":"tsk_a","title":"Alpha revised"}]}),
        );
        let page = &page["value"];
        assert_eq!(page["items"].as_array().unwrap().len(), 2);
        let revised = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["task_ref"] == "tsk_a")
            .unwrap();
        assert_eq!(revised["title"], "Alpha revised");

        let listed = &read_call(&call, "list_archives")["value"];
        assert_eq!(listed, page);

        let restored = &write_call(&call, "unarchive_task", json!({"task_ref":"tsk_a"}))["value"];
        assert_eq!(restored["items"].as_array().unwrap().len(), 1);
        assert_eq!(restored["items"][0]["task_ref"], "tsk_b");

        // Invalid refs are rejected before touching SQLite.
        let fault = write_call(&call, "unarchive_task", json!({"task_ref":"bad/ref"}));
        assert_eq!(fault["fault"]["status"], 400);
        assert_eq!(fault["fault"]["code"], "INVALID_QUERY");
    }

    #[test]
    fn list_capsules_returns_three_builtin_presets() {
        let dir = tempfile::tempdir().unwrap();
        let call = engine_callback(dir.path());
        let resp = &read_call(&call, "list_capsules")["value"];
        assert_eq!(resp["schema_version"], "1");
        let items = resp["items"].as_array().unwrap();
        assert_eq!(items.len(), 3);
        let ids: Vec<&str> = items
            .iter()
            .filter_map(|item| item["id"].as_str())
            .collect();
        assert_eq!(ids, vec!["strategy-dev", "loop-dev", "infra-ops"]);
    }

    #[test]
    fn http_get_v1_capsules_and_task_capsule_metadata_over_loopback() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("capsules_http.sqlite3")).unwrap());
        let task = store
            .submit(crate::engine::store::SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "回测 leadmm 滑点".into(),
                title: Some("LeadMM".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("strategy-dev".into()),
            })
            .unwrap();
        assert_eq!(task.capsule_id.as_deref(), Some("strategy-dev"));
        assert_eq!(task.capsule_name.as_deref(), Some("策略研发"));

        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || callback(store.clone(), token.into(), heartbeat.clone());
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_get = |path: &str| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = format!(
                "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(body).unwrap())
        };

        let (status, cap_page) = http_get("/v1/capsules");
        assert_eq!(status, 200);
        assert_eq!(cap_page["schema_version"], "1");
        assert_eq!(cap_page["items"][0]["id"], "strategy-dev");
        assert_eq!(cap_page["items"][0]["use_count"], 1);

        let (status, detail) = http_get(&format!("/v1/tasks/{}", task.task_ref));
        assert_eq!(status, 200);
        assert_eq!(detail["capsule_id"], "strategy-dev");
        assert_eq!(detail["capsule_name"], "策略研发");

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }
}
