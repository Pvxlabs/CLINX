//! External storage: read merge/fallback, read-only boundary, retention and
//! completion semantics. Managed tables are never written by external calls.

use loop_decision_kernel::engine::{
    Store, model, projection,
    store::{
        EXTERNAL_EVENT_PER_SESSION, ExternalEventWrite, ExternalSessionWrite, Finish, SubmitRequest,
    },
};
use serde_json::json;

const ID: &str = "389a204d-9d59-476c-bce5-5c52c4a7ff8f";

fn external(
    store: &Store,
    identity: &str,
    started_at: &str,
) -> loop_decision_kernel::engine::store::ExternalSessionRow {
    store
        .upsert_external_session(&ExternalSessionWrite {
            provider: "claude".into(),
            session_identity: identity.into(),
            project: "loop".into(),
            workspace: "/work/dev/loop".into(),
            title: format!("loop「{identity} · Claude」"),
            tmux_session: Some("dev".into()),
            tty: Some("/dev/pts/10".into()),
            pid: Some(4242),
            pid_start_ticks: Some(10),
            boot_id: Some("boot".into()),
            transcript_path: Some(format!("/tmp/{identity}.jsonl")),
            started_at: started_at.into(),
        })
        .unwrap()
}

fn managed(store: &Store, workspace: &std::path::Path, prompt: &str) -> model::TaskRow {
    store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.to_string_lossy().into_owned(),
            prompt: prompt.into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
        })
        .unwrap()
}

fn event(kind: &str, text: &str, key: &str) -> ExternalEventWrite {
    ExternalEventWrite {
        kind: kind.into(),
        correlation: "exact".into(),
        occurred_at: None,
        payload: json!({"source": "external", "text": text}),
        event_key: key.into(),
    }
}

#[test]
fn external_rows_lead_the_first_page_without_touching_engine_accounting() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let newer = external(&store, ID, "2026-12-06T11:00:00.000Z");
    let older = external(
        &store,
        "bd413080-82aa-409e-a66e-753ad50810ef",
        "2026-12-06T10:00:00.000Z",
    );
    let first = managed(&store, dir.path(), "managed one");
    let _second = managed(&store, dir.path(), "managed two");

    let page = store.list_tasks("active", 10, 0).unwrap();
    assert_eq!(page.len(), 4);
    assert_eq!(page[0].task_ref, newer.task_ref);
    assert_eq!(page[1].task_ref, older.task_ref);
    assert!(
        page[2..]
            .iter()
            .all(|task| !model::external_task_ref(&task.task_ref))
    );
    assert!(page[2..].iter().any(|task| task.task_ref == first.task_ref));
    assert!(page[0].task_ref.starts_with(model::EXT_TASK_PREFIX));
    assert_eq!(page[0].execution_mode, "external");

    // Offset pagination stays managed-only.
    let second_page = store.list_tasks("active", 10, 1).unwrap();
    assert!(
        second_page
            .iter()
            .all(|task| !model::external_task_ref(&task.task_ref))
    );

    // External RUNNING rows never consume a slot, workspace or queue row.
    assert_eq!(store.count_running().unwrap(), 0);
    assert!(store.running_workspaces().unwrap().is_empty());
    assert_eq!(store.list_queued(10).unwrap().len(), 2);

    // A restart only recovers managed executions.
    assert_eq!(store.recover_interrupted().unwrap(), 0);
    assert_eq!(
        store.get_task(&newer.task_ref).unwrap().unwrap().state,
        model::TASK_RUNNING
    );
}

#[test]
fn read_fallbacks_project_external_state_and_only_result_on_exit() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let session = external(&store, ID, "2026-12-06T10:00:00.000Z");
    store
        .record_external_poll(
            &session.task_ref,
            &session.execution_ref,
            &[event("provider.assistant.message", "hello", "k1")],
            64,
            "IDLE",
            Some("hello"),
            true,
        )
        .unwrap();

    let task = store.get_task(&session.task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, "IDLE");
    assert_eq!(task.execution_mode, "external");
    assert_eq!(task.title, format!("loop「{ID} · Claude」"));

    let execution = store.latest_execution(&session.task_ref).unwrap().unwrap();
    assert_eq!(execution.execution_ref, session.execution_ref);
    assert_eq!(execution.execution_mode, "external");
    assert!(
        store
            .execution_for_task(&session.task_ref, &session.execution_ref)
            .unwrap()
            .is_some()
    );
    assert_eq!(store.recent_events(&session.task_ref, 5).unwrap().len(), 1);
    let (events, more) = store.events_after(&session.task_ref, 0, 10).unwrap();
    assert_eq!(events.len(), 1);
    assert!(!more);
    let (latest, _) = store
        .activity_latest(&session.task_ref, &session.execution_ref, 10)
        .unwrap();
    assert_eq!(latest.len(), 1);
    let (after, _) = store
        .activity_after(&session.task_ref, &session.execution_ref, 0, 10)
        .unwrap();
    assert_eq!(after.len(), 1);
    let (before, _) = store
        .activity_before(&session.task_ref, &session.execution_ref, i64::MAX, 10)
        .unwrap();
    assert_eq!(before.len(), 1);

    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert_eq!(detail["current_activity"]["label"], "Idle");
    assert_eq!(detail["state"], "RUNNING");
    assert_eq!(detail["execution_mode"], "external");
    assert!(detail["final_result"].is_null());
    assert!(
        store
            .recent_events(&session.task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );

    // Process exit: exactly one COMPLETED result, never PASS.
    assert!(
        store
            .complete_external_session(&session.task_ref, Some("done"))
            .unwrap()
    );
    assert!(
        !store
            .complete_external_session(&session.task_ref, Some("again"))
            .unwrap()
    );
    let task = store.get_task(&session.task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_COMPLETED);
    assert_eq!(task.stage, model::TASK_COMPLETED);
    assert_eq!(task.result_status.as_deref(), Some("COMPLETED"));
    assert_eq!(task.result_text.as_deref(), Some("done"));
    let results = store
        .recent_events(&session.task_ref, 50)
        .unwrap()
        .into_iter()
        .filter(|event| event.kind == "provider.result")
        .collect::<Vec<_>>();
    assert_eq!(results.len(), 1);
    let payload: serde_json::Value = serde_json::from_str(&results[0].payload).unwrap();
    assert_eq!(payload["result_status"], "COMPLETED");

    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert_eq!(detail["final_result"]["status"], "COMPLETED");
}

#[test]
fn idle_external_sessions_move_to_recent_and_reactivate_without_a_result() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let session = external(&store, ID, "2026-12-06T10:00:00.000Z");
    store
        .record_external_poll(
            &session.task_ref,
            &session.execution_ref,
            &[event("provider.assistant.message", "done", "k1")],
            64,
            "IDLE",
            Some("done"),
            true,
        )
        .unwrap();

    // Alive but idle: excluded from Active, projected into Recent as
    // COMPLETED with the IDLE stage preserved.
    let active = store.list_tasks("active", 10, 0).unwrap();
    assert!(active.iter().all(|task| task.task_ref != session.task_ref));
    let recent = store.list_tasks("recent", 10, 0).unwrap();
    let idle = recent
        .iter()
        .find(|task| task.task_ref == session.task_ref)
        .expect("idle external session is listed in Recent");
    assert_eq!(idle.state, model::TASK_COMPLETED);
    assert_eq!(idle.stage, "IDLE");
    assert!(idle.completed_at.is_none());
    assert!(idle.result_status.is_none());
    // No provider result is written while the process is alive.
    assert!(
        store
            .recent_events(&session.task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );

    // New activity reactivates the same row on the next poll.
    store
        .record_external_poll(
            &session.task_ref,
            &session.execution_ref,
            &[event("provider.user.message", "again", "k2")],
            128,
            "RUNNING",
            None,
            true,
        )
        .unwrap();
    let active = store.list_tasks("active", 10, 0).unwrap();
    let running = active
        .iter()
        .find(|task| task.task_ref == session.task_ref)
        .expect("reactivated session is back in Active");
    assert_eq!(running.state, model::TASK_RUNNING);
    assert_eq!(running.stage, model::TASK_RUNNING);
    assert!(running.completed_at.is_none());
    assert!(
        store
            .list_tasks("recent", 10, 0)
            .unwrap()
            .iter()
            .all(|task| task.task_ref != session.task_ref)
    );

    // Real exit writes exactly one terminal result and leaves Active.
    assert!(
        store
            .complete_external_session(&session.task_ref, Some("done"))
            .unwrap()
    );
    let completed = store
        .list_tasks("recent", 10, 0)
        .unwrap()
        .into_iter()
        .find(|task| task.task_ref == session.task_ref)
        .unwrap();
    assert_eq!(completed.state, model::TASK_COMPLETED);
    assert_eq!(completed.result_status.as_deref(), Some("COMPLETED"));
    assert!(
        store
            .list_tasks("active", 10, 0)
            .unwrap()
            .iter()
            .all(|task| task.task_ref != session.task_ref)
    );
    assert_eq!(
        store
            .recent_events(&session.task_ref, 50)
            .unwrap()
            .iter()
            .filter(|event| event.kind == "provider.result")
            .count(),
        1
    );
}

#[test]
fn event_retention_keeps_the_newest_per_session_bound() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let session = external(&store, ID, "2026-12-06T10:00:00.000Z");
    let total = EXTERNAL_EVENT_PER_SESSION + 50;
    let events = (0..total)
        .map(|index| event("provider.user.message", "x", &format!("k{index}")))
        .collect::<Vec<_>>();
    store
        .record_external_poll(
            &session.task_ref,
            &session.execution_ref,
            &events,
            total as u64,
            "RUNNING",
            None,
            true,
        )
        .unwrap();

    let mut cursor = 0i64;
    let mut kept = 0usize;
    loop {
        let (page, more) = store.events_after(&session.task_ref, cursor, 500).unwrap();
        if page.is_empty() {
            break;
        }
        kept += page.len();
        cursor = page.last().unwrap().seq;
        if !more {
            break;
        }
    }
    assert_eq!(kept, EXTERNAL_EVENT_PER_SESSION);
}

#[test]
fn managed_completion_is_unchanged_by_external_rows() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let task = managed(&store, dir.path(), "managed");
    let execution = "exe_managed";
    assert!(store.claim(&task.task_ref, execution).unwrap());
    store
        .finish(
            &task.task_ref,
            execution,
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("ok".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let task = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(task.result_status.as_deref(), Some("PASS"));
    // queued + started + completed
    assert_eq!(store.recent_events(&task.task_ref, 5).unwrap().len(), 3);
}
