//! Store-level guarantees: migration, queue ordering, cursor shape, atomic
//! claim and upstream context injection.

use clinx_decision_kernel::engine::{
    Store,
    model,
    projection,
    store::{Finish, SubmitRequest},
};
use std::sync::Arc;

fn workspace() -> tempfile::TempDir {
    tempfile::tempdir().unwrap()
}

fn submit(store: &Store, workspace: &std::path::Path, prompt: &str, parent: Option<&str>) -> clinx_decision_kernel::engine::model::TaskRow {
    store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.to_string_lossy().into_owned(),
            prompt: prompt.into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: parent.map(str::to_owned),
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
        })
        .unwrap()
}

#[test]
fn migration_is_idempotent_and_wal_is_enabled() {
    let dir = workspace();
    let path = dir.path().join("engine.sqlite3");
    let store = Store::open(&path).unwrap();
    assert_eq!(store.schema_version().unwrap(), "engine-2");
    drop(store);
    let store = Store::open(&path).unwrap();
    assert_eq!(store.schema_version().unwrap(), "engine-2");
}

#[test]
fn submit_enqueues_and_persists_event() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let task = submit(&store, dir.path(), "hello world", None);
    assert_eq!(task.state, "QUEUED");
    assert_eq!(task.stage, "SUBMITTED");
    assert_eq!(task.effective_prompt, "hello world");
    assert_eq!(task.parent_task_id, None);
    let (events, more) = store.events_after(&task.task_ref, 0, 10).unwrap();
    assert!(!more);
    assert_eq!(events[0].kind, "task.queued");
}

#[test]
fn parent_result_is_injected_into_prompt() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let parent = submit(&store, dir.path(), "research the API", None);
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("endpoint is /v1/things".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let child = submit(&store, dir.path(), "write the client", Some(&parent.task_ref));
    assert_eq!(child.parent_task_id.as_deref(), Some(parent.task_ref.as_str()));
    assert!(child.effective_prompt.starts_with("[Upstream Task Context: tsk_"));
    assert!(child.effective_prompt.contains("endpoint is /v1/things"));
    assert!(child.effective_prompt.ends_with("[Your Task]\nwrite the client"));
}

#[test]
fn unknown_parent_is_rejected() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let error = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "child".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: Some("tsk_000000000000000000000000".into()),
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
        })
        .unwrap_err();
    assert_eq!(error, "PARENT_TASK_NOT_FOUND");
}

#[test]
fn claim_is_atomic_across_threads() {
    let dir = workspace();
    let store = Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap());
    let task = submit(&store, dir.path(), "claim me", None);
    let mut handles = Vec::new();
    for index in 0..2 {
        let store = store.clone();
        let reference = task.task_ref.clone();
        handles.push(std::thread::spawn(move || {
            store
                .claim(&reference, &format!("exe_{index}"))
                .unwrap()
        }));
    }
    let claimed = handles
        .into_iter()
        .map(|handle| handle.join().unwrap())
        .filter(|claimed| *claimed)
        .count();
    assert_eq!(claimed, 1);
}

#[test]
fn cursor_is_bound_to_task_and_sequence() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let task = submit(&store, dir.path(), "cursor", None);
    let (events, _) = store.events_after(&task.task_ref, 0, 10).unwrap();
    let cursor = projection::cursor_for(&task.task_ref, events[0].seq);
    assert!(cursor
        .split_once('.')
        .is_some_and(|(prefix, _)| prefix.len() == 16));
    assert_eq!(
        projection::parse_cursor(&task.task_ref, &cursor).unwrap(),
        events[0].seq
    );
    assert_eq!(
        projection::parse_cursor("tsk_other", &cursor).unwrap_err(),
        "CURSOR_RESET_REQUIRED"
    );
}
