//! Observer HTTP contract: the JSON decoded by MonitorApp must satisfy its
//! schema checks (bearer auth, read-only boundary, cursor shape).

use loop_decision_kernel::{
    engine::{
        http, model,
        store::{Finish, SubmitRequest},
        EngineConfig, Store,
    },
    observer_http,
};
use serde_json::{json, Value};
use std::{
    io::{Read, Write},
    net::TcpStream,
    sync::{atomic::AtomicU64, Arc},
    time::Duration,
};

const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

fn request(port: u16, method: &str, path: &str, token: Option<&str>) -> (u16, String) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let authorization = token
        .map(|value| format!("Authorization: Bearer {value}\r\n"))
        .unwrap_or_default();
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n{authorization}Connection: close\r\n\r\n"
    );
    stream.write_all(request.as_bytes()).unwrap();
    let mut buffer = String::new();
    stream.read_to_string(&mut buffer).unwrap();
    let (head, body) = buffer.split_once("\r\n\r\n").unwrap();
    let status = head
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    (status, body.to_owned())
}

fn body_json(body: &str) -> Value {
    serde_json::from_str(body).unwrap_or_else(|error| panic!("invalid JSON: {error}: {body}"))
}

#[test]
fn observer_http_matches_monitor_contract() {
    let dir = tempfile::tempdir().unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    );
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let task = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "contract check".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
        })
        .unwrap();

    let runtime = observer_http::Runtime::default();
    let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
    let make = || http::callback(store.clone(), TOKEN.into(), heartbeat.clone());
    let bound = runtime
        .invoke(
            "observer_http.bind",
            &serde_json::json!({"port": 0, "audit_methods": false}),
            make(),
        )
        .unwrap();
    runtime
        .invoke("observer_http.start", &bound, make())
        .unwrap();
    let port = bound["address"][1].as_u64().unwrap() as u16;

    let (status, body) = request(port, "GET", "/v1/health", None);
    assert_eq!(status, 401, "{body}");

    let (status, body) = request(port, "POST", "/v1/health", Some(TOKEN));
    assert_eq!(status, 405, "{body}");

    let (status, body) = request(port, "GET", "/v1/health", Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let health = body_json(&body);
    assert_eq!(health["schema_version"], "1");
    assert_eq!(health["read_only"], true);
    assert_eq!(health["status"], "OK");
    assert_eq!(health["authority_liveness"], "LIVE");

    let (status, body) = request(port, "GET", "/v1/tasks?state=active&offset=0", Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let page = body_json(&body);
    assert_eq!(page["schema_version"], "1");
    assert!(page["observed_at"].is_string());
    assert_eq!(page["items"].as_array().unwrap().len(), 1);
    let row = &page["items"][0];
    assert_eq!(row["task_ref"], task.task_ref);
    assert_eq!(row["schema_version"], "1");
    assert_eq!(row["state"], "DISPATCHING");
    assert_eq!(row["stage"], "SUBMITTED");
    assert_eq!(row["mutation_boundary"]["observer_read_only"], true);
    assert!(row["mutation_boundary"]["allowed_actions"]
        .as_array()
        .unwrap()
        .is_empty());
    assert!(row["recent_events"]["next_cursor"].is_string());

    let path = format!("/v1/tasks/{}", task.task_ref);
    let (status, body) = request(port, "GET", &path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let detail = body_json(&body);
    assert_eq!(detail["task_ref"], task.task_ref);
    assert_eq!(
        detail["project"].as_str().unwrap(),
        dir.path().file_name().unwrap().to_string_lossy()
    );

    let path = format!("/v1/tasks/{}/events", task.task_ref);
    let (status, body) = request(port, "GET", &path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let events = body_json(&body);
    assert_eq!(events["schema_version"], "1");
    assert_eq!(events["task_ref"], task.task_ref);
    let cursor = events["next_cursor"].as_str().unwrap();
    let (prefix, seq) = cursor.split_once('.').unwrap();
    assert_eq!(prefix.len(), 16);
    assert!(prefix.bytes().all(|byte| byte.is_ascii_hexdigit()));
    assert!(seq.parse::<u64>().is_ok());
    assert_eq!(events["items"][0]["kind"], "task.queued");

    let (status, body) = request(port, "GET", "/v1/tasks?state=recent", Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    assert!(body_json(&body)["items"].as_array().unwrap().is_empty());

    let (status, body) = request(port, "GET", "/v2/observations", Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    assert_eq!(body_json(&body)["schema_version"], "loop-observation-v1");

    runtime
        .invoke("observer_http.close", &bound, make())
        .unwrap();
}

#[test]
fn activity_projects_running_events_and_paginates() {
    let dir = tempfile::tempdir().unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    );
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let task = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "activity contract".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("tmux".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
        })
        .unwrap();
    let execution_ref = model::new_execution_ref().unwrap();
    assert!(store.claim(&task.task_ref, &execution_ref).unwrap());
    store
        .mark_execution_running(&task.task_ref, &execution_ref, "handle", 1)
        .unwrap();
    let _thinking = store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.thinking",
            "exact",
            None,
            &json!({"thinking": "inspect the API surface"}),
        )
        .unwrap();
    let tool_use = store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.tool_use",
            "exact",
            None,
            &json!({"name": "Read", "input": {"file_path": "/work/dev/loop/README.md"}}),
        )
        .unwrap();
    let _tool_result = store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.user.tool_result",
            "exact",
            None,
            &json!({"content": "read ok", "is_error": false}),
        )
        .unwrap();
    let message = store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.message",
            "exact",
            None,
            &json!({"text": "Implemented the fix."}),
        )
        .unwrap();
    let _result = store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.result",
            "exact",
            None,
            &json!({"source": "transcript", "result_status": "PASS", "text": "Done."}),
        )
        .unwrap();

    let runtime = observer_http::Runtime::default();
    let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
    let make = || http::callback(store.clone(), TOKEN.into(), heartbeat.clone());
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
    let base = format!("/v1/tasks/{}/activity", task.task_ref);

    let path = format!("{base}?execution_ref={execution_ref}");
    let (status, body) = request(port, "GET", &path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let page = body_json(&body);
    assert_eq!(page["schema_version"], "1");
    assert_eq!(page["task_ref"], task.task_ref);
    assert_eq!(page["execution_ref"], execution_ref);
    assert_eq!(page["source"], "CODEX_NATIVE_HISTORY");
    assert_eq!(page["availability"], "AVAILABLE");
    assert_eq!(page["reason"], Value::Null);
    let items = page["items"].as_array().unwrap();
    // task.started + execution.started + thinking + tool_use + tool_result
    // + assistant message + result.
    assert_eq!(items.len(), 7);
    assert!(items
        .iter()
        .all(|item| matches!(item["kind"].as_str(), Some("feedback" | "result"))));
    assert!(items
        .iter()
        .all(|item| item["text"].as_str().unwrap().len() <= 16_384));
    let texts = items
        .iter()
        .map(|item| item["text"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert!(texts.iter().any(|text| text.contains("Thinking")));
    assert!(texts.iter().any(|text| text.contains("Read")));
    assert!(texts.iter().any(|text| text.contains("Tool result")));
    assert!(texts
        .iter()
        .any(|text| text.contains("Implemented the fix.")));
    assert_eq!(items.last().unwrap()["kind"], "result");
    assert_eq!(items.last().unwrap()["text"], "Done.");
    // Phase 1 structured contract fields are emitted alongside legacy v1 fields.
    assert_eq!(items.last().unwrap()["role"], "assistant");
    assert_eq!(items.last().unwrap()["item_type"], "result");
    assert_eq!(items.last().unwrap()["event_kind"], "provider.result");
    assert_eq!(items.last().unwrap()["ephemeral"], false);
    assert!(items
        .iter()
        .any(|item| item["item_type"] == "tool_call" && item["tool_name"] == "Read"));
    assert!(items
        .iter()
        .any(|item| item["item_type"] == "reasoning" && item["ephemeral"] == true));
    assert!(items.iter().any(|item| item["item_type"] == "message"
        && item["role"] == "assistant"
        && item["ephemeral"] == false));

    // Activity cursors are opaque and match MonitorApp's URL-safe shape.
    let next = page["next_cursor"].as_str().unwrap();
    assert!(next
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-'));
    let after_path = format!("{base}?execution_ref={execution_ref}&after={next}");
    let (status, body) = request(port, "GET", &after_path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let after_page = body_json(&body);
    assert!(after_page["items"].as_array().unwrap().is_empty());
    assert_eq!(after_page["next_cursor"], next);
    assert_eq!(after_page["has_more"], false);

    // Initial pages are the newest window; `before` walks older events.
    let paged_path = format!("{base}?execution_ref={execution_ref}&limit=2");
    let (status, body) = request(port, "GET", &paged_path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let paged = body_json(&body);
    let paged_items = paged["items"].as_array().unwrap();
    assert_eq!(paged_items.len(), 2);
    assert_eq!(paged_items[0]["ordinal"], message);
    assert_eq!(paged["has_more"], true);
    let older = paged["older_cursor"].as_str().unwrap();
    let older_path = format!("{base}?execution_ref={execution_ref}&before={older}&limit=2");
    let (status, body) = request(port, "GET", &older_path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let older_page = body_json(&body);
    let older_items = older_page["items"].as_array().unwrap();
    assert_eq!(older_items.len(), 2);
    assert_eq!(older_items[0]["ordinal"], tool_use);
    assert_eq!(older_page["has_more"], true);

    // Explicit `limit=600` returns the entire execution in one page with `has_more == false`.
    let full_path = format!("{base}?execution_ref={execution_ref}&limit=600");
    let (status, body) = request(port, "GET", &full_path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let full_page = body_json(&body);
    assert_eq!(full_page["items"].as_array().unwrap().len(), 7);
    assert_eq!(full_page["has_more"], false);
    assert!(full_page["older_cursor"].is_null());

    // `compact=1` through `observer_http` drops superseded thinking/tool steps while keeping prose & result.
    let compact_path = format!("{base}?execution_ref={execution_ref}&limit=600&compact=1");
    let (status, body) = request(port, "GET", &compact_path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let compact_page = body_json(&body);
    let compact_items = compact_page["items"].as_array().unwrap();
    assert_eq!(compact_items.len(), 4, "{compact_items:?}");
    let compact_texts = compact_items
        .iter()
        .map(|item| item["text"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert!(!compact_texts.iter().any(|t| t.contains("Thinking")));
    assert!(!compact_texts.iter().any(|t| t.contains("Read")));
    assert!(!compact_texts.iter().any(|t| t.contains("Tool result")));
    assert!(compact_texts
        .iter()
        .any(|t| t.contains("Implemented the fix.")));
    assert_eq!(compact_items.last().unwrap()["text"], "Done.");

    store
        .finish(
            &task.task_ref,
            &execution_ref,
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("Done.".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let (status, body) = request(
        port,
        "GET",
        &format!("{base}?execution_ref={execution_ref}"),
        Some(TOKEN),
    );
    assert_eq!(status, 200, "{body}");
    let completed = body_json(&body);
    assert_eq!(completed["availability"], "AVAILABLE");
    let completed_items = completed["items"].as_array().unwrap();
    assert_eq!(completed_items.last().unwrap()["kind"], "result");
    assert_eq!(completed_items.last().unwrap()["text"], "Done.");

    runtime
        .invoke("observer_http.close", &bound, make())
        .unwrap();
}

#[test]
fn activity_trims_large_tool_outputs_but_keeps_agent_prose() {
    let dir = tempfile::tempdir().unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    );
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let task = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "structured activity".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("tmux".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
        })
        .unwrap();
    let execution_ref = model::new_execution_ref().unwrap();
    assert!(store.claim(&task.task_ref, &execution_ref).unwrap());
    store
        .mark_execution_running(&task.task_ref, &execution_ref, "handle", 1)
        .unwrap();

    let source = (1..=500)
        .map(|line| format!("fn source_line_{line}() {{ /* secret source body */ }}"))
        .collect::<Vec<_>>()
        .join("\n");
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.tool_use",
            "exact",
            None,
            &json!({
                "id": "tu_read",
                "name": "Read",
                "input": {"file_path": format!("{}/big.rs", dir.path().display())},
            }),
        )
        .unwrap();
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.user.tool_result",
            "exact",
            None,
            &json!({"tool_use_id": "tu_read", "content": source, "is_error": false}),
        )
        .unwrap();
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.user.tool_result",
            "exact",
            None,
            &json!({
                "tool_use_id": "tu_fail",
                "is_error": true,
                "content": "first error line\nsecond error line\nthird error line",
            }),
        )
        .unwrap();
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.thinking",
            "exact",
            None,
            &json!({"thinking": format!("Plan the work. Then verify it. {}", "x".repeat(600))}),
        )
        .unwrap();
    let prose = "Agent-facing explanation that must stay complete. ".repeat(40);
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.message",
            "exact",
            None,
            &json!({"text": prose}),
        )
        .unwrap();
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.result",
            "exact",
            None,
            &json!({"result_status": "PASS", "text": prose}),
        )
        .unwrap();

    let runtime = observer_http::Runtime::default();
    let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
    let make = || http::callback(store.clone(), TOKEN.into(), heartbeat.clone());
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
    let path = format!(
        "/v1/tasks/{}/activity?execution_ref={execution_ref}",
        task.task_ref
    );
    let (status, body) = request(port, "GET", &path, Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let page = body_json(&body);
    assert_eq!(page["schema_version"], "1");
    assert_eq!(page["source"], "CODEX_NATIVE_HISTORY");
    assert_eq!(page["availability"], "AVAILABLE");
    let items = page["items"].as_array().unwrap();
    let texts = items
        .iter()
        .map(|item| item["text"].as_str().unwrap())
        .collect::<Vec<_>>();

    let read = texts
        .iter()
        .find(|text| text.starts_with("**Read**"))
        .expect("Read tool call stays structured");
    assert!(read.contains("big.rs"));
    assert!(!read.contains("secret source body"));

    let result = texts
        .iter()
        .find(|text| text.starts_with("**Tool result** · 500 lines"))
        .expect("large Read result is reduced to a line/byte summary");
    assert!(result.contains("KB"));
    assert!(!result.contains("secret source body"));
    assert!(result.chars().count() <= 320);

    let error = texts
        .iter()
        .find(|text| text.starts_with("**Tool error**"))
        .expect("tool errors keep a bounded key-line summary");
    assert!(error.contains("first error line"));
    assert!(error.chars().count() <= 800);

    let thinking = texts
        .iter()
        .find(|text| text.starts_with("**Thinking**"))
        .expect("thinking stays a short summary");
    assert!(thinking.contains("Plan the work. Then verify it."));
    assert!(thinking.ends_with('…'));
    assert!(thinking.chars().count() <= "**Thinking**\n\n".chars().count() + 240);

    assert!(texts.contains(&prose.trim()));
    assert_eq!(items.last().unwrap()["kind"], "result");
    assert_eq!(items.last().unwrap()["text"], prose.trim());

    runtime
        .invoke("observer_http.close", &bound, make())
        .unwrap();
}

#[test]
fn activity_stream_pushes_initial_and_incremental_sse_pages() {
    use std::io::{BufRead, BufReader};

    let dir = tempfile::tempdir().unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    );
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let task = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "stream test prompt".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
        })
        .unwrap();
    let execution_ref = model::new_execution_ref().unwrap();
    assert!(store.claim(&task.task_ref, &execution_ref).unwrap());
    store
        .mark_execution_running(&task.task_ref, &execution_ref, "handle", 1)
        .unwrap();
    store
        .append_event(
            &task.task_ref,
            Some(&execution_ref),
            "provider.assistant.message",
            "exact",
            None,
            &json!({"text": "initial streaming chunk"}),
        )
        .unwrap();

    let runtime = observer_http::Runtime::default();
    let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
    let make = || http::callback(store.clone(), TOKEN.into(), heartbeat.clone());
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
    let stream_path = format!(
        "/v1/tasks/{}/activity/stream?execution_ref={execution_ref}&limit=600&compact=1",
        task.task_ref
    );

    // 1. Unauthorized must be rejected before SSE headers.
    let (status, _) = request(port, "GET", &stream_path, None);
    assert_eq!(status, 401);

    // 2. Reject `before` on forward-only stream endpoint.
    let (status, _) = request(
        port,
        "GET",
        &format!("{stream_path}&before=abc"),
        Some(TOKEN),
    );
    assert_eq!(status, 400);

    // 3. Open SSE stream and spawn background writer that appends a second event + result.
    let store_bg = store.clone();
    let task_ref = task.task_ref.clone();
    let exec_ref = execution_ref.clone();
    let writer = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(300));
        store_bg
            .append_event(
                &task_ref,
                Some(&exec_ref),
                "provider.assistant.message",
                "exact",
                None,
                &json!({"text": "second live chunk"}),
            )
            .unwrap();
        std::thread::sleep(Duration::from_millis(250));
        store_bg
            .append_event(
                &task_ref,
                Some(&exec_ref),
                "provider.result",
                "exact",
                None,
                &json!({"result_status": "PASS", "text": "final streamed answer"}),
            )
            .unwrap();
    });

    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let req = format!(
        "GET {stream_path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {TOKEN}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).unwrap();

    let mut reader = BufReader::new(stream);
    let mut status_line = String::new();
    reader.read_line(&mut status_line).unwrap();
    assert!(
        status_line.starts_with("HTTP/1.1 200 OK"),
        "unexpected status: {status_line}"
    );
    let mut content_type = String::new();
    loop {
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        if line == "\r\n" || line == "\n" || line.is_empty() {
            break;
        }
        if line.to_ascii_lowercase().starts_with("content-type:") {
            content_type = line;
        }
    }
    assert!(
        content_type.contains("text/event-stream"),
        "expected text/event-stream, got: {content_type}"
    );

    let mut events: Vec<(String, Value)> = Vec::new();
    let mut current_event = String::new();
    let mut current_data = String::new();
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line).unwrap();
        if n == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            if !current_data.is_empty() {
                let parsed: Value = serde_json::from_str(&current_data).unwrap();
                let ev = if current_event.is_empty() {
                    "message".to_owned()
                } else {
                    std::mem::take(&mut current_event)
                };
                current_data.clear();
                let is_done = ev == "done";
                events.push((ev, parsed));
                if is_done {
                    break;
                }
            }
            continue;
        }
        if trimmed.starts_with(':') {
            continue;
        }
        if let Some(ev) = trimmed.strip_prefix("event:") {
            current_event = ev.trim().to_owned();
        } else if let Some(data) = trimmed.strip_prefix("data:") {
            if !current_data.is_empty() {
                current_data.push('\n');
            }
            current_data.push_str(data.trim_start());
        }
    }
    writer.join().unwrap();

    let pages: Vec<&Value> = events
        .iter()
        .filter(|(ev, _)| ev == "page")
        .map(|(_, v)| v)
        .collect();
    assert!(
        pages.len() >= 2,
        "expected initial + incremental SSE pages, got {} events: {events:?}",
        events.len()
    );
    let all_texts: Vec<&str> = pages
        .iter()
        .flat_map(|p| p["items"].as_array().unwrap().iter())
        .filter_map(|item| item["text"].as_str())
        .collect();
    assert!(all_texts
        .iter()
        .any(|t| t.contains("initial streaming chunk")));
    assert!(all_texts.iter().any(|t| t.contains("second live chunk")));
    assert!(all_texts
        .iter()
        .any(|t| t.contains("final streamed answer")));
    assert!(events.iter().any(|(ev, _)| ev == "done"));

    runtime
        .invoke("observer_http.close", &bound, make())
        .unwrap();
}

#[test]
fn get_v1_capsules_and_task_capsule_metadata_projection() {
    let dir = tempfile::tempdir().unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    );
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let task = store
        .submit(SubmitRequest {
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

    let runtime = observer_http::Runtime::default();
    let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
    let make = || http::callback(store.clone(), TOKEN.into(), heartbeat.clone());
    let bound = runtime
        .invoke(
            "observer_http.bind",
            &serde_json::json!({"port": 0, "audit_methods": false}),
            make(),
        )
        .unwrap();
    runtime
        .invoke("observer_http.start", &bound, make())
        .unwrap();
    let port = bound["address"][1].as_u64().unwrap() as u16;

    let (status, body) = request(port, "GET", "/v1/capsules", None);
    assert_eq!(status, 401, "{body}");

    let (status, body) = request(port, "PUT", "/v1/capsules", Some(TOKEN));
    assert_eq!(status, 405, "{body}");

    let (status, body) = request(port, "POST", "/v1/capsules", Some(TOKEN));
    assert_eq!(status, 400, "{body}");

    let (status, body) = request(port, "GET", "/v1/capsules", Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let page = body_json(&body);
    assert_eq!(page["schema_version"], "1");
    let items = page["items"].as_array().unwrap();
    assert_eq!(items.len(), 3);
    assert_eq!(items[0]["id"], "strategy-dev");
    assert_eq!(items[0]["name"], "策略研发");
    assert_eq!(items[0]["use_count"], 1);
    assert_eq!(items[1]["id"], "loop-dev");
    assert_eq!(items[2]["id"], "infra-ops");

    let (status, body) = request(port, "GET", &format!("/v1/tasks/{}", task.task_ref), Some(TOKEN));
    assert_eq!(status, 200, "{body}");
    let detail = body_json(&body);
    assert_eq!(detail["capsule_id"], "strategy-dev");
    assert_eq!(detail["capsule_name"], "策略研发");

    runtime
        .invoke("observer_http.close", &bound, make())
        .unwrap();
}
