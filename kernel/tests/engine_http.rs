//! Observer HTTP contract: the JSON decoded by MonitorApp must satisfy its
//! schema checks (bearer auth, read-only boundary, cursor shape).

use clinx_decision_kernel::{
    engine::{
        EngineConfig, Store, http, model,
        store::SubmitRequest,
    },
    observer_http,
};
use serde_json::Value;
use std::{
    io::{Read, Write},
    net::TcpStream,
    sync::{
        Arc,
        atomic::AtomicU64,
    },
    time::Duration,
};

const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

fn request(port: u16, method: &str, path: &str, token: Option<&str>) -> (u16, String) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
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
    runtime.invoke("observer_http.start", &bound, make()).unwrap();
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
    assert_eq!(body_json(&body)["schema_version"], "clinx-observation-v1");

    runtime.invoke("observer_http.close", &bound, make()).unwrap();
}
