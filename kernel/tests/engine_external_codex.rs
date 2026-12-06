//! Codex external observation: rollout discovery, bounded incremental parsing,
//! the task_started/task_complete state machine and result-on-exit semantics.
//! Every fixture lives in a temporary directory; no live codex is touched.

use clinx_decision_kernel::engine::{
    EngineConfig, Store,
    external::{
        self,
        codex::{self, Tailer},
        process,
        registry::CandidateSource,
    },
    model, projection,
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Write,
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

const ID: &str = "01a1911f-c3dd-7151-a9bc-f6dcd0d4f0ad";
const OTHER: &str = "01a19180-32d3-7963-b68c-b4edb4965ecb";
const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

fn write_lines(path: &Path, records: &[Value]) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .unwrap();
    for record in records {
        writeln!(file, "{record}").unwrap();
    }
}

fn meta(id: &str, cwd: &str) -> Value {
    json!({
        "timestamp": "2026-12-06T00:00:00Z",
        "ordinal": 0,
        "type": "session_meta",
        "payload": {
            "id": id,
            "session_id": id,
            "cwd": cwd,
            "originator": "codex_cli_rs",
            "cli_version": "0.164.0",
            "model_provider": "openai",
        },
    })
}

fn rollout(home: &Path, id: &str) -> PathBuf {
    home.join("sessions")
        .join("2026/12/06")
        .join(format!("rollout-2026-12-06T00-00-00-{id}.jsonl"))
}

fn proc(
    pid: i32,
    cmdline: &[&str],
    cwd: &str,
    fds: Vec<PathBuf>,
    started_unix: u64,
) -> process::ProcInfo {
    process::ProcInfo {
        pid,
        ppid: 1,
        uid: process::current_uid(),
        start_ticks: 10,
        started_unix,
        boot_id: "boot".into(),
        cmdline: cmdline.iter().map(|value| (*value).to_owned()).collect(),
        cwd: PathBuf::from(cwd),
        tty: None,
        fds,
        environ: Vec::new(),
    }
}

fn current_proc(cmdline: &[&str], cwd: &str, fds: Vec<PathBuf>) -> process::ProcInfo {
    let pid = std::process::id() as i32;
    let mut info = process::read_process(pid).expect("current process is readable");
    info.cmdline = cmdline.iter().map(|value| (*value).to_owned()).collect();
    info.cwd = PathBuf::from(cwd);
    info.tty = None;
    info.fds = fds;
    // The test runner itself may live inside an engine-owned clx-* pane.
    info.environ.clear();
    info
}

fn pane(session: &str, pane_pid: i32) -> external::tmux::Pane {
    external::tmux::Pane {
        session: session.into(),
        pane_id: "%0".into(),
        pane_pid,
        tty: "/dev/pts/20".into(),
        command: "codex".into(),
    }
}

#[test]
fn rollout_reader_streams_turns_and_state_transitions() {
    let dir = tempfile::tempdir().unwrap();
    let path = rollout(dir.path(), ID);
    write_lines(
        &path,
        &[
            meta(ID, "/work/dev/clinx"),
            json!({"type": "event_msg", "payload": {"type": "user_message", "message": "build it"}}),
            json!({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1"}}),
            json!({
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "role": "assistant",
                    "content": [{"type": "text", "text": "working"}],
                },
            }),
            json!({
                "type": "response_item",
                "payload": {"type": "reasoning", "summary": [{"type": "summary_text", "text": "plan"}]},
            }),
            json!({
                "type": "response_item",
                "payload": {"type": "custom_tool_call", "name": "exec", "input": "ls", "call_id": "c1"},
            }),
            json!({
                "type": "response_item",
                "payload": {"type": "custom_tool_call_output", "call_id": "c1", "output": "ok"},
            }),
            json!({
                "type": "event_msg",
                "payload": {"type": "task_complete", "turn_id": "t1", "last_agent_message": "done"},
            }),
        ],
    );
    let mut tailer = Tailer::open(&path, 0);
    let batch = tailer.poll();
    assert!(batch.grew);
    assert_eq!(batch.stage, "IDLE");
    assert_eq!(batch.last_text.as_deref(), Some("done"));
    let kinds = batch
        .events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    for expected in [
        "session.init",
        "user.message",
        "step",
        "assistant.message",
        "assistant.thinking",
        "assistant.tool_use",
        "user.tool_result",
    ] {
        assert!(kinds.contains(&expected), "missing {expected}: {kinds:?}");
    }
    assert!(tailer.poll().grew == false);

    write_lines(
        &path,
        &[json!({
            "type": "event_msg",
            "payload": {"type": "turn_aborted", "reason": "interrupted"},
        })],
    );
    assert_eq!(tailer.poll().stage, "CANCELLED");
    write_lines(
        &path,
        &[json!({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t2"}})],
    );
    assert_eq!(tailer.poll().stage, "RUNNING");
}

#[test]
fn discovery_prefers_open_rollout_and_never_guesses() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let path = rollout(home, ID);
    write_lines(&path, &[meta(ID, "/work/dev/clinx")]);
    let panes = vec![pane("dev", 100)];
    let parents = HashMap::from([(4242, 100), (100, 1)]);

    let interactive = proc(4242, &["codex"], "/work/dev/clinx", Vec::new(), 0);
    let daemon = proc(
        4243,
        &["codex", "app-server", "--listen", "unix://"],
        "/work/dev/clinx",
        Vec::new(),
        0,
    );
    let mut owned = proc(4244, &["codex"], "/work/dev/clinx", Vec::new(), 0);
    owned.environ = vec![("CLINX_TASK_REF".into(), "tsk_managed".into())];
    let found = codex::discover(
        &[interactive.clone(), daemon, owned],
        &panes,
        &parents,
        home,
    );
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].session_identity, ID);
    assert_eq!(found[0].source, CandidateSource::Cwd);
    assert_eq!(found[0].project, "clinx");
    assert_eq!(found[0].tmux_session.as_deref(), Some("dev"));

    // An open descriptor is exact even when cwd does not match.
    let by_fd = proc(4245, &["codex"], "/tmp/elsewhere", vec![path.clone()], 0);
    let found = codex::discover(&[by_fd], &panes, &parents, home);
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].source, CandidateSource::Fd);

    // Two equally plausible rollouts: never guess.
    let second = rollout(home, OTHER);
    write_lines(&second, &[meta(OTHER, "/work/dev/clinx")]);
    let ambiguous = proc(4246, &["codex"], "/work/dev/clinx", Vec::new(), 0);
    assert!(codex::discover(&[ambiguous.clone()], &panes, &parents, home).is_empty());

    // session_index.jsonl disambiguates exactly one of them.
    write_lines(
        &home.join("session_index.jsonl"),
        &[json!({"id": OTHER, "thread_name": "picked", "updated_at": "2026-12-06T00:00:00Z"})],
    );
    let found = codex::discover(&[ambiguous], &panes, &parents, home);
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].session_identity, OTHER);
}

#[test]
fn stale_rollouts_and_zst_archives_are_ignored() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let stale = rollout(home, ID);
    write_lines(&stale, &[meta(ID, "/work/dev/clinx")]);
    let file = std::fs::File::options().write(true).open(&stale).unwrap();
    file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(1))
        .unwrap();
    drop(file);

    let archived = home
        .join("sessions/2026/12/06")
        .join(format!("rollout-2026-12-06T00-00-00-{OTHER}.jsonl.zst"));
    write_lines(&archived, &[meta(OTHER, "/work/dev/clinx")]);

    let process = proc(
        4247,
        &["codex"],
        "/work/dev/clinx",
        Vec::new(),
        model::unix_now(),
    );
    assert!(codex::discover(&[process], &[], &HashMap::new(), home).is_empty());
}

#[test]
fn observer_streams_codex_activity_and_writes_result_only_after_exit() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("codex");
    let path = rollout(&home, ID);
    write_lines(
        &path,
        &[
            meta(ID, "/work/dev/clinx"),
            json!({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1"}}),
            json!({
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "role": "assistant",
                    "content": [{"type": "text", "text": "working"}],
                },
            }),
        ],
    );
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_codex_home(&home)
    .with_transcript_root(dir.path().join("claude-projects"));
    let store = Store::open(&config.db_path).unwrap();
    let pid = std::process::id() as i32;
    let panes = vec![pane("dev", 100)];
    let parents = HashMap::from([(pid, 100), (100, 1)]);
    let process = current_proc(&["codex"], "/work/dev/clinx", Vec::new());
    let candidate = codex::discover(&[process], &panes, &parents, &home)
        .into_iter()
        .next()
        .expect("codex candidate");
    let (task_ref, _) = model::external_refs("codex", ID);
    let mut tailers = external::Tailers::new();

    external::observe_candidates(&store, &config, vec![candidate.clone()], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, model::TASK_RUNNING);
    assert_eq!(task.title, "clinx「dev · Codex」");
    assert!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .any(|event| event.kind == "provider.assistant.message")
    );

    write_lines(
        &path,
        &[json!({
            "type": "event_msg",
            "payload": {"type": "task_complete", "turn_id": "t1", "last_agent_message": "done"},
        })],
    );
    external::observe_candidates(&store, &config, vec![candidate], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, "IDLE");
    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert_eq!(detail["current_activity"]["label"], "Idle");
    assert!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );

    // A restarted observer resumes the persisted offset without duplicates.
    let count = store.recent_events(&task_ref, 50).unwrap().len();
    let mut restarted = external::Tailers::new();
    external::observe_candidates(
        &store,
        &config,
        vec![
            codex::discover(
                &[current_proc(&["codex"], "/work/dev/clinx", Vec::new())],
                &panes,
                &parents,
                &home,
            )
            .into_iter()
            .next()
            .unwrap(),
        ],
        &mut restarted,
    )
    .unwrap();
    assert_eq!(store.recent_events(&task_ref, 50).unwrap().len(), count);
}

#[test]
fn observer_completes_codex_only_after_the_process_is_gone() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("codex");
    let path = rollout(&home, ID);
    write_lines(
        &path,
        &[
            meta(ID, "/work/dev/clinx"),
            json!({"type": "event_msg", "payload": {"type": "task_complete", "last_agent_message": "done"}}),
        ],
    );
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_codex_home(&home)
    .with_transcript_root(dir.path().join("claude-projects"));
    let store = Store::open(&config.db_path).unwrap();
    let (task_ref, _) = model::external_refs("codex", ID);
    let mut tailers = external::Tailers::new();

    let mut process = proc(999_999, &["codex"], "/work/dev/clinx", Vec::new(), 0);
    process.boot_id = "another-boot".into();
    let candidate = codex::discover(&[process], &[], &HashMap::new(), &home)
        .into_iter()
        .next()
        .expect("codex candidate");
    external::observe_candidates(&store, &config, vec![candidate], &mut tailers).unwrap();
    assert_eq!(
        store.get_task(&task_ref).unwrap().unwrap().state,
        model::TASK_RUNNING
    );
    assert!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );

    external::observe_candidates(&store, &config, Vec::new(), &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_COMPLETED);
    assert_eq!(task.result_status.as_deref(), Some("COMPLETED"));
    let results = store
        .recent_events(&task_ref, 50)
        .unwrap()
        .into_iter()
        .filter(|event| event.kind == "provider.result")
        .collect::<Vec<_>>();
    assert_eq!(results.len(), 1);
    let payload: Value = serde_json::from_str(&results[0].payload).unwrap();
    assert_eq!(payload["result_status"], "COMPLETED");
    assert!(payload["result_status"] != "PASS");
}
