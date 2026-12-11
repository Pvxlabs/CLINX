//! Parallel and serial scheduling against the scripted provider fixtures.

use loop_decision_kernel::engine::{
    EngineConfig, Store, scheduler::Scheduler, store::SubmitRequest,
};
use std::{
    path::Path,
    sync::Arc,
    time::{Duration, Instant},
};

const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

fn config(dir: &Path) -> EngineConfig {
    let mut config = EngineConfig::for_tests(
        dir.join("engine.sqlite3"),
        TOKEN,
        env!("CARGO_BIN_EXE_loop_claude_stream_fixture").into(),
        env!("CARGO_BIN_EXE_loop_stream_fixture").into(),
    );
    config.claude_env = vec![("FIXTURE_STREAM_MODE".into(), "slow".into())];
    config.agy_env = vec![("FIXTURE_STREAM_MODE".into(), "slow".into())];
    config
}

fn workspace(dir: &Path, name: &str) -> std::path::PathBuf {
    let path = dir.join(name);
    std::fs::create_dir_all(&path).unwrap();
    path
}

fn submit(store: &Store, workspace: &Path, provider: &str, prompt: &str) -> String {
    store
        .submit(SubmitRequest {
            provider: provider.into(),
            workspace: workspace.to_string_lossy().into_owned(),
            prompt: prompt.into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: Some("none".into()),
        })
        .unwrap()
        .task_ref
}

fn state(store: &Store, task_ref: &str) -> String {
    store.get_task(task_ref).unwrap().unwrap().state
}

fn wait_until<F: FnMut() -> bool>(mut predicate: F, timeout: Duration, label: &str) {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if predicate() {
            return;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    panic!("timeout waiting for {label}");
}

#[test]
fn different_workspaces_run_in_parallel_and_persist_events() {
    let dir = tempfile::tempdir().unwrap();
    let config = Arc::new(config(dir.path()));
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let scheduler = Scheduler::new(store.clone(), config);
    let runner = scheduler.start();

    let first = submit(
        &store,
        &workspace(dir.path(), "claude-ws"),
        "claude",
        "write code",
    );
    let second = submit(
        &store,
        &workspace(dir.path(), "agy-ws"),
        "agy",
        "research api",
    );

    let mut overlapped = false;
    wait_until(
        || {
            let left = state(&store, &first);
            let right = state(&store, &second);
            if left == "RUNNING" && right == "RUNNING" {
                overlapped = true;
            }
            left == "COMPLETED" && right == "COMPLETED"
        },
        Duration::from_secs(40),
        "both tasks to complete",
    );
    assert!(overlapped, "claude and agy tasks should run concurrently");

    for task_ref in [&first, &second] {
        let (events, _) = store.events_after(task_ref, 0, 100).unwrap();
        let kinds = events
            .iter()
            .map(|event| event.kind.as_str())
            .collect::<Vec<_>>();
        assert!(kinds.contains(&"task.queued"), "{kinds:?}");
        assert!(kinds.contains(&"execution.started"), "{kinds:?}");
        assert!(kinds.contains(&"provider.result"), "{kinds:?}");
        assert!(kinds.contains(&"task.completed"), "{kinds:?}");
        let task = store.get_task(task_ref).unwrap().unwrap();
        assert_eq!(task.result_status.as_deref(), Some("PASS"));
        assert!(
            task.result_text
                .unwrap_or_default()
                .contains("FIXTURE_ECHO")
        );
    }

    scheduler.stop();
    runner.join().unwrap();
}

#[test]
fn same_workspace_serializes_without_overlap() {
    let dir = tempfile::tempdir().unwrap();
    let config = Arc::new(config(dir.path()));
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let scheduler = Scheduler::new(store.clone(), config);
    let runner = scheduler.start();
    let workspace = workspace(dir.path(), "shared");

    let first = submit(&store, &workspace, "claude", "first");
    std::thread::sleep(Duration::from_millis(30));
    let second = submit(&store, &workspace, "claude", "second");

    let mut both_running = false;
    let mut queued_reason = None;
    wait_until(
        || {
            let left = state(&store, &first);
            let right = state(&store, &second);
            if left == "RUNNING" && right == "RUNNING" {
                both_running = true;
            }
            if left == "RUNNING" && right == "QUEUED" {
                queued_reason = store.get_task(&second).unwrap().unwrap().queue_reason;
            }
            left == "COMPLETED" && right == "COMPLETED"
        },
        Duration::from_secs(40),
        "serial tasks to complete",
    );
    assert!(!both_running, "same-workspace tasks must not overlap");
    assert_eq!(queued_reason.as_deref(), Some("WORKSPACE_BUSY"));

    scheduler.stop();
    runner.join().unwrap();
}
