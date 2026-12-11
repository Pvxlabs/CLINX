//! Managed long-running jobs: store lifecycle, detached supervisor, cancel,
//! false-completion guard, watcher auto-resume and JSON projection.

use loop_decision_kernel::engine::{
    EngineConfig, Store, job_watcher, jobs,
    mcp_surface::Surface,
    model, projection,
    scheduler::Scheduler,
    store::{JobRegistration, SubmitRequest},
};
use serde_json::{Value, json};
use std::{
    fs,
    path::Path,
    process::Command,
    sync::Arc,
    time::{Duration, Instant},
};

const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

fn submit(store: &Store, workspace: &Path, prompt: &str) -> model::TaskRow {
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

fn loop_job(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_loop-job"))
        .args(args)
        .output()
        .unwrap()
}

fn detach_job(db: &Path, task_ref: &str, log: &Path, flags: &[&str], script: &[&str]) -> Value {
    let mut args = vec![
        "run".to_owned(),
        "--detach".to_owned(),
        "--task".to_owned(),
        task_ref.to_owned(),
        "--db".to_owned(),
        db.to_string_lossy().into_owned(),
        "--name".to_owned(),
        "supervised".to_owned(),
        "--log".to_owned(),
        log.to_string_lossy().into_owned(),
    ];
    args.extend(flags.iter().map(|value| value.to_string()));
    args.push("--".to_owned());
    args.extend(script.iter().map(|value| value.to_string()));
    let refs = args.iter().map(String::as_str).collect::<Vec<_>>();
    let output = loop_job(&refs);
    assert!(
        output.status.success(),
        "loop-job failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("handshake JSON")
}

#[test]
fn store_lifecycle_waiting_jobs_and_both_projections() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap());
    let task = submit(&store, dir.path(), "launch training");
    assert!(store.claim(&task.task_ref, "exe_1").unwrap());
    let log = dir.path().join("job.log");
    fs::write(&log, "epoch 1\nepoch 2\n").unwrap();
    store
        .register_job(&JobRegistration {
            job_ref: "job_proj".into(),
            task_ref: task.task_ref.clone(),
            execution_ref: Some("exe_1".into()),
            name: "train".into(),
            command: "python train.py".into(),
            cwd: dir.path().to_string_lossy().into_owned(),
            pid: None,
            pgid: None,
            state: "RUNNING".into(),
            log_path: Some(log.to_string_lossy().into_owned()),
            params_json: Some(json!({"lr": 0.1}).to_string()),
            progress_file: None,
            metrics_file: None,
            expected_artifacts_json: Some(json!([log.to_string_lossy()]).to_string()),
            on_complete_prompt: None,
            started_at: model::now(),
        })
        .unwrap();
    store
        .update_job_telemetry(
            "job_proj",
            None,
            None,
            None,
            Some(12.5),
            Some(1024),
            Some(r#"{"current":20,"total":60}"#),
            Some(r#"{"loss":0.2}"#),
        )
        .unwrap();
    assert!(store.has_active_jobs(&task.task_ref).unwrap());
    assert!(store.set_waiting_jobs(&task.task_ref, "exe_1").unwrap());

    let parked = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(parked.state, "RUNNING");
    assert_eq!(parked.stage, model::STAGE_WAITING_JOBS);
    assert_eq!(
        store
            .latest_execution(&task.task_ref)
            .unwrap()
            .unwrap()
            .state,
        "COMPLETED"
    );

    let detail = projection::task_detail(&store, &parked, &model::now()).unwrap();
    let job = &detail["jobs"][0];
    assert_eq!(job["job_ref"], "job_proj");
    assert_eq!(job["name"], "train");
    assert_eq!(job["state"], "RUNNING");
    assert_eq!(job["cpu_pct"], 12.5);
    assert_eq!(job["rss_bytes"], 1024);
    assert_eq!(job["params"]["lr"], 0.1);
    assert_eq!(job["progress"]["current"], 20);
    assert_eq!(job["metrics"]["loss"], 0.2);
    assert_eq!(job["log_tail"], "epoch 1\nepoch 2");
    assert_eq!(job["expected_artifacts"][0]["ok"], true);
    assert_eq!(
        detail["current_activity"]["label"],
        "Running job train (20/60)"
    );

    let surface = Surface::new(store.clone());
    let view = surface
        .invoke("loop_get_task", &json!({"task_ref": task.task_ref}))
        .unwrap();
    assert_eq!(view["jobs"][0]["job_ref"], "job_proj");
    assert_eq!(view["jobs"][0]["log_tail"], "epoch 1\nepoch 2");
    assert_eq!(view["current_activity"], "Running job train (20/60)");

    // Terminal job + watcher tick re-queues the same task with a summary.
    store
        .finish_job("job_proj", model::JOB_COMPLETED, Some(0))
        .unwrap();
    let mut state = job_watcher::WatchState::default();
    job_watcher::tick(&store, &mut state).unwrap();
    let resumed = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(resumed.state, "QUEUED");
    assert!(resumed.effective_prompt.contains("[Managed Jobs Summary]"));
    assert!(resumed.effective_prompt.contains("COMPLETED exit=0"));
    assert!(resumed.effective_prompt.contains("artifacts: ok="));
    let (events, has_more) = store.events_after(&task.task_ref, 0, 200).unwrap();
    assert!(!has_more);
    assert!(
        events
            .iter()
            .any(|event| event.kind == "task.jobs_finished")
    );
    assert!(
        events
            .iter()
            .any(|event| event.kind == "task.resumed_from_jobs")
    );
}

#[test]
fn cancelling_a_waiting_task_terminates_its_job_groups() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("engine.sqlite3");
    let store = Store::open(&db).unwrap();
    let task = submit(&store, dir.path(), "long job under the agent");
    assert!(store.claim(&task.task_ref, "exe_1").unwrap());
    let log = dir.path().join("job.log");
    let handshake = detach_job(&db, &task.task_ref, &log, &[], &["sleep", "30"]);
    let job_ref = handshake["job_ref"].as_str().unwrap().to_owned();
    let pid = handshake["pid"].as_i64().unwrap();
    wait_until(
        || {
            store
                .get_job(&job_ref)
                .unwrap()
                .is_some_and(|job| job.state == model::JOB_RUNNING)
        },
        Duration::from_secs(5),
        "job running",
    );
    assert!(store.set_waiting_jobs(&task.task_ref, "exe_1").unwrap());

    let outcome = store.request_cancel(&task.task_ref).unwrap();
    assert!(matches!(
        outcome,
        loop_decision_kernel::engine::store::CancelOutcome::Cancelled
    ));
    let cancelled = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(cancelled.state, "CANCELLED");
    assert_eq!(
        store.get_job(&job_ref).unwrap().unwrap().state,
        model::JOB_CANCELLED
    );
    wait_until(
        || !jobs::process_alive(pid),
        Duration::from_secs(5),
        "job process to exit",
    );
}

#[test]
fn engine_restart_preserves_only_live_waiting_jobs() {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();

    let live_task = submit(&store, dir.path(), "live job");
    assert!(store.claim(&live_task.task_ref, "exe_live").unwrap());
    store
        .register_job(&JobRegistration {
            job_ref: "job_live".into(),
            task_ref: live_task.task_ref.clone(),
            execution_ref: None,
            name: "live".into(),
            command: "sleep 30".into(),
            cwd: "/tmp".into(),
            pid: Some(std::process::id() as i64),
            pgid: None,
            state: "RUNNING".into(),
            log_path: None,
            params_json: None,
            progress_file: None,
            metrics_file: None,
            expected_artifacts_json: None,
            on_complete_prompt: None,
            started_at: model::now(),
        })
        .unwrap();
    assert!(
        store
            .set_waiting_jobs(&live_task.task_ref, "exe_live")
            .unwrap()
    );

    let dead_task = submit(&store, dir.path(), "dead job");
    assert!(store.claim(&dead_task.task_ref, "exe_dead").unwrap());
    store
        .register_job(&JobRegistration {
            job_ref: "job_dead".into(),
            task_ref: dead_task.task_ref.clone(),
            execution_ref: None,
            name: "dead".into(),
            command: "sleep 30".into(),
            cwd: "/tmp".into(),
            pid: Some(2_147_483_647),
            pgid: None,
            state: "RUNNING".into(),
            log_path: None,
            params_json: None,
            progress_file: None,
            metrics_file: None,
            expected_artifacts_json: None,
            on_complete_prompt: None,
            started_at: model::now(),
        })
        .unwrap();
    assert!(
        store
            .set_waiting_jobs(&dead_task.task_ref, "exe_dead")
            .unwrap()
    );

    store.recover_interrupted().unwrap();

    let live = store.get_task(&live_task.task_ref).unwrap().unwrap();
    assert_eq!(live.state, "RUNNING");
    assert_eq!(live.stage, model::STAGE_WAITING_JOBS);
    assert_eq!(
        store.get_job("job_live").unwrap().unwrap().state,
        model::JOB_RUNNING
    );

    let dead = store.get_task(&dead_task.task_ref).unwrap().unwrap();
    assert_eq!(dead.state, "FAILED");
    assert_eq!(dead.error_code.as_deref(), Some("ENGINE_RESTARTED"));
    let dead_job = store.get_job("job_dead").unwrap().unwrap();
    assert_eq!(dead_job.state, model::JOB_FAILED);
    assert_eq!(dead_job.exit_code, Some(-1));
}

#[test]
fn detached_supervisor_streams_logs_progress_and_exact_exit_code() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("engine.sqlite3");
    let store = Store::open(&db).unwrap();
    let task = submit(&store, dir.path(), "run a job");
    let log = dir.path().join("job.log");
    let progress = dir.path().join("progress.json");
    let metrics = dir.path().join("metrics.json");
    fs::write(&progress, r#"{"current":2,"total":2}"#).unwrap();
    fs::write(&metrics, r#"{"loss":0.1}"#).unwrap();

    let script = format!(
        "echo hello-from-job; printf '{{\"current\":2,\"total\":2}}' > '{}'; \
         printf '{{\"loss\":0.1}}' > '{}'; sleep 1.2",
        progress.display(),
        metrics.display()
    );
    let progress_str = progress.to_string_lossy().into_owned();
    let metrics_str = metrics.to_string_lossy().into_owned();
    let handshake = detach_job(
        &db,
        &task.task_ref,
        &log,
        &[
            "--progress-file",
            progress_str.as_str(),
            "--metrics-file",
            metrics_str.as_str(),
        ],
        &["sh", "-c", script.as_str()],
    );
    assert!(handshake["job_ref"].as_str().unwrap().starts_with("job_"));
    assert_eq!(handshake["task_ref"], task.task_ref);
    assert!(handshake["pid"].as_i64().is_some());
    assert_eq!(handshake["pid"], handshake["pgid"]);

    let job_ref = handshake["job_ref"].as_str().unwrap().to_owned();
    wait_until(
        || {
            store
                .get_job(&job_ref)
                .unwrap()
                .is_some_and(|job| job.state == model::JOB_COMPLETED)
        },
        Duration::from_secs(15),
        "job completion",
    );
    let job = store.get_job(&job_ref).unwrap().unwrap();
    assert_eq!(job.exit_code, Some(0));
    assert!(job.completed_at.is_some());
    let log_text = fs::read_to_string(&log).unwrap();
    assert!(log_text.contains("hello-from-job"));

    // The supervisor ingests telemetry files while it waits.
    wait_until(
        || {
            store
                .get_job(&job_ref)
                .unwrap()
                .is_some_and(|job| job.progress_json.is_some())
        },
        Duration::from_secs(5),
        "progress ingestion",
    );
    let job = store.get_job(&job_ref).unwrap().unwrap();
    let progress_json: Value = serde_json::from_str(&job.progress_json.unwrap()).unwrap();
    assert_eq!(progress_json["current"], 2);
    let metrics_json: Value = serde_json::from_str(&job.metrics_json.unwrap()).unwrap();
    assert_eq!(metrics_json["loss"], 0.1);

    // `status` renders the same jobs array.
    let status = loop_job(&[
        "status",
        "--task",
        &task.task_ref,
        "--db",
        &db.to_string_lossy(),
    ]);
    assert!(status.status.success());
    let view: Value = serde_json::from_slice(&status.stdout).unwrap();
    assert_eq!(view["jobs"][0]["state"], "COMPLETED");
    assert_eq!(view["jobs"][0]["exit_code"], 0);

    // `update` writes machine-readable telemetry.
    let update = loop_job(&[
        "update",
        "--job",
        &job_ref,
        "--db",
        &db.to_string_lossy(),
        "--progress",
        r#"{"current":3,"total":3}"#,
    ]);
    assert!(update.status.success());
    let updated: Value = serde_json::from_str(
        &store
            .get_job(&job_ref)
            .unwrap()
            .unwrap()
            .progress_json
            .unwrap(),
    )
    .unwrap();
    assert_eq!(updated["current"], 3);
}

#[test]
fn cancel_terminates_the_process_group() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("engine.sqlite3");
    let store = Store::open(&db).unwrap();
    let task = submit(&store, dir.path(), "long job");
    let log = dir.path().join("job.log");
    let handshake = detach_job(&db, &task.task_ref, &log, &[], &["sleep", "30"]);
    let job_ref = handshake["job_ref"].as_str().unwrap().to_owned();
    let pid = handshake["pid"].as_i64().unwrap();
    wait_until(
        || {
            store
                .get_job(&job_ref)
                .unwrap()
                .is_some_and(|job| job.pid == Some(pid) && job.state == model::JOB_RUNNING)
        },
        Duration::from_secs(5),
        "job running",
    );

    let cancelled = loop_job(&["cancel", "--job", &job_ref, "--db", &db.to_string_lossy()]);
    assert!(
        cancelled.status.success(),
        "{}",
        String::from_utf8_lossy(&cancelled.stderr)
    );
    let job = store.get_job(&job_ref).unwrap().unwrap();
    assert_eq!(job.state, model::JOB_CANCELLED);
    wait_until(
        || !jobs::process_alive(pid),
        Duration::from_secs(5),
        "process group to exit",
    );
}

#[test]
fn false_completion_guard_parks_then_watcher_resumes_the_same_task() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        env!("CARGO_BIN_EXE_loop_claude_stream_fixture").into(),
        env!("CARGO_BIN_EXE_loop_stream_fixture").into(),
    );
    config.claude_env = vec![("FIXTURE_STREAM_MODE".into(), "slow".into())];
    let config = Arc::new(config);
    let store = Arc::new(Store::open(&config.db_path).unwrap());
    let workspace = dir.path().join("ws");
    fs::create_dir_all(&workspace).unwrap();
    let task = submit(&store, &workspace, "train then report");

    // Register the job before the scheduler claims the task, so the guard has
    // an active job by the time the provider turn ends.
    let log = dir.path().join("job.log");
    let handshake = detach_job(&config.db_path, &task.task_ref, &log, &[], &["sleep", "3"]);
    let job_ref = handshake["job_ref"].as_str().unwrap().to_owned();
    wait_until(
        || {
            store
                .get_job(&job_ref)
                .unwrap()
                .is_some_and(|job| job.state == model::JOB_RUNNING)
        },
        Duration::from_secs(5),
        "job running",
    );

    let scheduler = Scheduler::new(store.clone(), config.clone());
    let scheduler_thread = scheduler.start();
    wait_until(
        || {
            store
                .get_task(&task.task_ref)
                .unwrap()
                .is_some_and(|task| task.stage == model::STAGE_WAITING_JOBS)
        },
        Duration::from_secs(30),
        "task to park on jobs",
    );
    let parked = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(parked.state, "RUNNING");
    assert_ne!(parked.result_status.as_deref(), Some("PASS"));

    // The watcher resumes once the supervisor records the job's exit.
    let mut watcher = job_watcher::WatchState::default();
    wait_until(
        || {
            job_watcher::tick(&store, &mut watcher).unwrap();
            store
                .get_job(&job_ref)
                .unwrap()
                .is_some_and(|job| model::job_terminal(&job.state))
        },
        Duration::from_secs(30),
        "job terminal",
    );
    wait_until(
        || {
            job_watcher::tick(&store, &mut watcher).unwrap();
            store
                .get_task(&task.task_ref)
                .unwrap()
                .is_some_and(|task| task.state == "COMPLETED")
        },
        Duration::from_secs(40),
        "resumed task completion",
    );
    let execution = store.latest_execution(&task.task_ref).unwrap().unwrap();
    assert_eq!(execution.attempt, 2);
    assert_eq!(execution.state, "COMPLETED");
    let final_task = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(final_task.result_status.as_deref(), Some("PASS"));
    scheduler.stop();
    scheduler_thread.join().unwrap();
}

#[test]
fn loop_job_resolves_inherited_terminal_parent_env_to_active_running_turn() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("engine.sqlite3");
    let store = Store::open(&db).unwrap();

    // Turn 1 finished in a tmux session.
    let turn1 = store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "turn 1".into(),
            title: Some("Turn 1".into()),
            project: Some("orion-hft".into()),
            model: None,
            parent_task_id: None,
            execution_mode: Some("tmux".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
        })
        .unwrap();
    assert!(store.claim(&turn1.task_ref, "exe_turn1").unwrap());
    store
        .finish(
            &turn1.task_ref,
            "exe_turn1",
            loop_decision_kernel::engine::store::Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("turn 1 done".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();

    // Turn 2 continues the session and is currently RUNNING.
    let turn2 = store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "turn 2 launch arena".into(),
            title: Some("Turn 2".into()),
            project: Some("orion-hft".into()),
            model: None,
            parent_task_id: Some(turn1.task_ref.clone()),
            execution_mode: Some("tmux".into()),
            tmux_tag: None,
            continue_session: true,
            capsule_id: None,
        })
        .unwrap();
    assert!(store.claim(&turn2.task_ref, "exe_turn2").unwrap());

    // Invoke `loop-job run` WITHOUT `--task`, passing Turn 1's inherited env vars.
    let output = Command::new(env!("CARGO_BIN_EXE_loop-job"))
        .args(["run", "--name", "04_golden_and_arena", "--", "true"])
        .env("LOOP_ENGINE_DB", &db)
        .env("LOOP_TASK_REF", &turn1.task_ref)
        .env("LOOP_EXECUTION_REF", "exe_turn1")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "loop-job failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );

    // Job and passive experiment must attach to Turn 2 (`exe_turn2`), not Turn 1.
    assert!(store.list_jobs_for_task(&turn1.task_ref).unwrap().is_empty());
    let turn2_jobs = store.list_jobs_for_task(&turn2.task_ref).unwrap();
    assert_eq!(turn2_jobs.len(), 1);
    assert_eq!(turn2_jobs[0].name, "04_golden_and_arena");
    assert_eq!(turn2_jobs[0].execution_ref.as_deref(), Some("exe_turn2"));
    assert_eq!(turn2_jobs[0].state, model::JOB_COMPLETED);
    let exp = store.get_experiment(&turn2_jobs[0].job_ref).unwrap().unwrap();
    assert_eq!(exp.task_ref, turn2.task_ref);
}
