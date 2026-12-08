//! Engine MCP tool surface: six tools, validation, parent context,
//! cancellation and blocking waits.

use clinx_decision_kernel::engine::{
    Store,
    mcp_surface::Surface,
    model,
    store::{Finish, SubmitRequest},
};
use serde_json::json;
use std::{sync::Arc, time::Duration};

fn setup() -> (tempfile::TempDir, Arc<Store>, Surface) {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap());
    let surface = Surface::new(store.clone());
    (dir, store, surface)
}

#[test]
fn registry_exposes_exactly_six_tools() {
    let registry = clinx_decision_kernel::engine::mcp_surface::registry();
    let names = registry["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(
        names,
        vec![
            "clinx_submit_task",
            "clinx_list_tasks",
            "clinx_get_task",
            "clinx_get_events",
            "clinx_wait_task",
            "clinx_cancel_task"
        ]
    );
    let submit = registry["tools"]
        .as_array()
        .unwrap()
        .iter()
        .find(|tool| tool["name"] == "clinx_submit_task")
        .unwrap();
    assert_eq!(
        submit["inputSchema"]["properties"]["continue_session"]["type"],
        "boolean"
    );
    assert_eq!(
        submit["inputSchema"]["properties"]["continue_session"]["default"],
        false
    );
    let wait = registry["tools"]
        .as_array()
        .unwrap()
        .iter()
        .find(|tool| tool["name"] == "clinx_wait_task")
        .unwrap();
    assert_eq!(wait["inputSchema"]["additionalProperties"], false);
    assert_eq!(
        wait["inputSchema"]["properties"]["timeout_s"]["default"],
        300
    );
    assert_eq!(wait["inputSchema"]["properties"]["timeout_s"]["minimum"], 1);
    assert_eq!(
        wait["inputSchema"]["properties"]["timeout_s"]["maximum"],
        600
    );
    assert_eq!(
        wait["inputSchema"]["properties"]["poll_ms"]["default"],
        1500
    );
    assert_eq!(wait["inputSchema"]["properties"]["poll_ms"]["minimum"], 250);
    assert_eq!(
        wait["inputSchema"]["properties"]["poll_ms"]["maximum"],
        5000
    );
    assert_eq!(wait["annotations"]["readOnlyHint"], true);
    assert_eq!(wait["annotations"]["destructiveHint"], false);
}

#[test]
fn submit_list_get_events_cancel_roundtrip() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let submitted = surface
        .invoke(
            "clinx_submit_task",
            &json!({"provider": "agy", "workspace": workspace, "prompt": "map the api"}),
        )
        .unwrap();
    let task_ref = submitted["task_ref"].as_str().unwrap().to_owned();
    assert_eq!(submitted["state"], "QUEUED");
    assert_eq!(submitted["parent_task_id"], serde_json::Value::Null);
    assert_eq!(submitted["upstream_context_injected"], false);

    let listed = surface
        .invoke("clinx_list_tasks", &json!({"state": "active"}))
        .unwrap();
    assert_eq!(listed["items"].as_array().unwrap().len(), 1);
    assert_eq!(listed["items"][0]["task_ref"], task_ref);

    let detail = surface
        .invoke("clinx_get_task", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(detail["parent_task_id"], serde_json::Value::Null);
    assert_eq!(detail["result_text"], serde_json::Value::Null);
    assert_eq!(detail["execution"], serde_json::Value::Null);

    let events = surface
        .invoke("clinx_get_events", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(events["items"][0]["kind"], "task.queued");
    assert!(events["items"][0]["cursor"].is_string());

    let cancelled = surface
        .invoke(
            "clinx_cancel_task",
            &json!({"task_ref": task_ref, "approved": true}),
        )
        .unwrap();
    assert_eq!(cancelled["state"], "CANCELLED");
    assert_eq!(cancelled["cancel_requested"], true);
    assert_eq!(
        store.get_task(&task_ref).unwrap().unwrap().state,
        "CANCELLED"
    );
}

#[test]
fn parent_task_context_and_full_result_are_returned() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let parent = store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: workspace.clone(),
            prompt: "research".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
        })
        .unwrap();
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("API uses bearer auth".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();

    let child = surface
        .invoke(
            "clinx_submit_task",
            &json!({
                "provider": "claude",
                "workspace": workspace,
                "prompt": "implement the client",
                "parent_task_id": parent.task_ref,
            }),
        )
        .unwrap();
    assert_eq!(child["parent_task_id"], parent.task_ref);
    assert_eq!(child["upstream_context_injected"], true);

    let detail = surface
        .invoke("clinx_get_task", &json!({"task_ref": child["task_ref"]}))
        .unwrap();
    assert_eq!(detail["parent_task_id"], parent.task_ref);
    let stored = store
        .get_task(child["task_ref"].as_str().unwrap())
        .unwrap()
        .unwrap();
    assert!(stored.effective_prompt.contains("API uses bearer auth"));
}

#[test]
fn invalid_arguments_are_rejected() {
    let (dir, _store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({"provider": "gpt", "workspace": workspace, "prompt": "x"}),
            )
            .unwrap_err(),
        "PROVIDER_UNSUPPORTED"
    );
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({"provider": "claude", "workspace": "relative/path", "prompt": "x"}),
            )
            .unwrap_err(),
        "WORKSPACE_REQUIRES_ABSOLUTE_PATH"
    );
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({"provider": "claude", "workspace": workspace, "prompt": "   "}),
            )
            .unwrap_err(),
        "PROMPT_REQUIRED"
    );
    assert_eq!(
        surface
            .invoke("clinx_cancel_task", &json!({"task_ref": "tsk_x"}))
            .unwrap_err(),
        "APPROVAL_REQUIRED"
    );
    assert_eq!(
        surface
            .invoke("clinx_get_task", &json!({"task_ref": "tsk_missing"}))
            .unwrap_err(),
        "TASK_NOT_FOUND"
    );
}

#[test]
fn continue_session_validates_parent_and_provider() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "continue_session": true,
                }),
            )
            .unwrap_err(),
        "CONTINUE_SESSION_REQUIRES_PARENT"
    );
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "continue_session": "yes",
                }),
            )
            .unwrap_err(),
        "CONTINUE_SESSION_INVALID"
    );
    let parent = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.clone(),
            prompt: "parent".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
        })
        .unwrap();
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "parent_task_id": parent.task_ref,
                    "continue_session": true,
                }),
            )
            .unwrap_err(),
        "PARENT_TASK_NOT_TERMINAL"
    );
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("answered".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    assert_eq!(
        surface
            .invoke(
                "clinx_submit_task",
                &json!({
                    "provider": "agy",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "parent_task_id": parent.task_ref,
                    "continue_session": true,
                }),
            )
            .unwrap_err(),
        "PROVIDER_MISMATCH"
    );
}

#[test]
fn continue_session_submits_without_upstream_header() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let parent = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.clone(),
            prompt: "parent".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
        })
        .unwrap();
    assert!(store.claim(&parent.task_ref, "exe_parent").unwrap());
    store
        .mark_execution_running(
            &parent.task_ref,
            "exe_parent",
            "11111111-2222-4333-8444-555555555555",
            1,
        )
        .unwrap();
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("answered".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let child = surface
        .invoke(
            "clinx_submit_task",
            &json!({
                "provider": "claude",
                "workspace": workspace,
                "prompt": "and then?",
                "parent_task_id": parent.task_ref,
                "continue_session": true,
            }),
        )
        .unwrap();
    assert_eq!(child["continue_session"], true);
    assert_eq!(child["upstream_context_injected"], false);
    assert_eq!(child["session_reused"], false);
    let stored = store
        .get_task(child["task_ref"].as_str().unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(stored.effective_prompt, "and then?");
    assert_eq!(
        stored.parent_session_id.as_deref(),
        Some("11111111-2222-4333-8444-555555555555")
    );
    let detail = surface
        .invoke("clinx_get_task", &json!({"task_ref": child["task_ref"]}))
        .unwrap();
    assert_eq!(detail["continue_session"], true);
}

fn submit_queued(store: &Store, workspace: &str) -> String {
    store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: workspace.into(),
            prompt: "wait for me".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
        })
        .unwrap()
        .task_ref
}

#[test]
fn wait_task_returns_terminal_task_immediately() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);
    store
        .finish(
            &task_ref,
            "exe_done",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("already finished".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();

    let waited = surface
        .invoke("clinx_wait_task", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(waited["state"], "COMPLETED");
    assert_eq!(waited["result_text"], "already finished");
    assert_eq!(waited["timed_out"], false);
    assert!(waited["waited_ms"].as_u64().unwrap() < 1000);
}

#[test]
fn wait_task_wakes_when_background_thread_finishes() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);

    let worker = {
        let store = store.clone();
        let task_ref = task_ref.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            store
                .finish(
                    &task_ref,
                    "exe_background",
                    Finish {
                        state: model::TASK_COMPLETED,
                        result_status: Some("PASS".into()),
                        result_text: Some("background result".into()),
                        error_code: None,
                        error_message: None,
                    },
                )
                .unwrap();
        })
    };

    let waited = surface
        .invoke(
            "clinx_wait_task",
            &json!({"task_ref": task_ref, "timeout_s": 5, "poll_ms": 250}),
        )
        .unwrap();
    worker.join().unwrap();

    assert_eq!(waited["state"], "COMPLETED");
    assert_eq!(waited["result_text"], "background result");
    assert_eq!(waited["timed_out"], false);
    assert!(waited["waited_ms"].as_u64().unwrap() >= 200);
}

#[test]
fn wait_task_times_out_with_current_state() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);

    let waited = surface
        .invoke(
            "clinx_wait_task",
            &json!({"task_ref": task_ref, "timeout_s": 1, "poll_ms": 250}),
        )
        .unwrap();
    assert_eq!(waited["state"], "QUEUED");
    assert_eq!(waited["result_text"], serde_json::Value::Null);
    assert_eq!(waited["timed_out"], true);
    assert!(waited["waited_ms"].as_u64().unwrap() >= 900);
}

#[test]
fn wait_task_rejects_missing_task_and_out_of_range_options() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    assert_eq!(
        surface
            .invoke("clinx_wait_task", &json!({"task_ref": "tsk_missing"}))
            .unwrap_err(),
        "TASK_NOT_FOUND"
    );
    let task_ref = submit_queued(&store, &workspace);
    assert_eq!(
        surface
            .invoke(
                "clinx_wait_task",
                &json!({"task_ref": task_ref, "timeout_s": 0}),
            )
            .unwrap_err(),
        "TIMEOUT_S_INVALID"
    );
    assert_eq!(
        surface
            .invoke(
                "clinx_wait_task",
                &json!({"task_ref": task_ref, "poll_ms": 100}),
            )
            .unwrap_err(),
        "POLL_MS_INVALID"
    );
}
