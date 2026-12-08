//! Claude external observation: fd/cmdline/cwd discovery, bounded from-start
//! transcript tailing, live activity projection and result-on-exit semantics.

use clinx_decision_kernel::engine::{
    EngineConfig, Store,
    external::{
        self, claude, process,
        registry::{Candidate, CandidateSource},
        tmux::Pane,
    },
    model, projection, transcript,
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Write,
    path::{Path, PathBuf},
    time::{Duration, UNIX_EPOCH},
};

const ID: &str = "389a204d-9d59-476c-bce5-5c52c4a7ff8f";
const SLUG: &str = "-work-dev-clinx";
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

fn assistant(text: &str, stop_reason: &str) -> Value {
    json!({
        "type": "assistant",
        "sessionId": ID,
        "message": {
            "content": [{"type": "text", "text": text}],
            "stop_reason": stop_reason,
        },
    })
}

fn proc(cmdline: &[&str], cwd: &str, fds: Vec<PathBuf>, started_unix: u64) -> process::ProcInfo {
    process::ProcInfo {
        pid: 4242,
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

fn candidate(root: &Path) -> Candidate {
    Candidate {
        provider: "claude".into(),
        session_identity: ID.into(),
        transcript_path: Some(root.join(SLUG).join(format!("{ID}.jsonl"))),
        pid: std::process::id() as i32,
        start_ticks: process::read_process(std::process::id() as i32)
            .map(|info| info.start_ticks)
            .unwrap_or(10),
        boot_id: process::boot_id().unwrap_or_else(|| "boot".into()),
        started_unix: model::unix_now(),
        workspace: PathBuf::from("/work/dev/clinx"),
        project: "clinx".into(),
        tmux_session: Some("dev".into()),
        tty: Some("/dev/pts/10".into()),
        cmdline: vec!["claude".into()],
        source: CandidateSource::Cmdline,
    }
}

#[test]
fn from_start_reads_whole_transcript_and_skips_metadata_and_sidechains() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join(SLUG).join(format!("{ID}.jsonl"));
    write_lines(
        &path,
        &[
            json!({"type": "user", "sessionId": ID, "isMeta": true,
                   "message": {"content": "hidden"}}),
            json!({"type": "cost-state", "sessionId": ID}),
            json!({"type": "assistant", "sessionId": ID, "isSidechain": true,
                   "message": {"content": [{"type": "text", "text": "side"}]}}),
            assistant("hello", "end_turn"),
        ],
    );
    let mut tailer = transcript::Tailer::from_start(ID);
    let batch = tailer.poll(root.path()).unwrap();
    assert!(batch.grew);
    assert!(batch.end_turn);
    assert_eq!(batch.end_turn_text, "hello");
    assert_eq!(batch.events.len(), 1);
    assert_eq!(batch.events[0].kind, "assistant.message");
    assert_eq!(tailer.offset(), std::fs::metadata(&path).unwrap().len());
    assert!(!tailer.poll(root.path()).unwrap().grew);
}

#[test]
fn idle_tracks_the_newest_record_not_a_historical_end_turn() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join(SLUG).join(format!("{ID}.jsonl"));
    write_lines(&path, &[assistant("done", "end_turn")]);
    let mut tailer = transcript::Tailer::from_start(ID);
    let batch = tailer.poll(root.path()).unwrap();
    assert!(batch.end_turn);
    assert!(batch.last_end_turn);

    write_lines(
        &path,
        &[json!({"type": "user", "sessionId": ID,
                 "message": {"content": "next question"}})],
    );
    let batch = tailer.poll(root.path()).unwrap();
    assert!(!batch.end_turn);
    assert!(!batch.last_end_turn);
}

#[test]
fn discovery_prefers_cmdline_then_fd_then_unique_cwd_transcript() {
    let root = tempfile::tempdir().unwrap();
    let panes = vec![Pane {
        session: "dev".into(),
        pane_id: "%0".into(),
        pane_pid: 100,
        tty: "/dev/pts/10".into(),
        command: "claude".into(),
    }];
    let parents = HashMap::from([(4242, 100), (100, 1)]);

    let cmdline = proc(
        &["claude", "--session-id", ID],
        "/work/dev/clinx",
        Vec::new(),
        model::unix_now(),
    );
    let found = claude::discover(&[cmdline], &panes, &parents, root.path());
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].source, CandidateSource::Cmdline);
    assert_eq!(found[0].session_identity, ID);
    assert_eq!(found[0].tmux_session.as_deref(), Some("dev"));
    assert_eq!(found[0].project, "clinx");

    let fd = proc(
        &["claude"],
        "/work/dev/clinx",
        vec![PathBuf::from(format!("/tmp/claude-1001/{SLUG}/{ID}/tasks"))],
        model::unix_now(),
    );
    let found = claude::discover(&[fd], &panes, &parents, root.path());
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].source, CandidateSource::Fd);

    // Engine pane markers win even if tmux enumeration is unavailable.
    let mut owned = proc(
        &["claude", "--session-id", ID],
        "/work/dev/clinx",
        Vec::new(),
        model::unix_now(),
    );
    owned.environ = vec![("CLINX_TASK_REF".into(), "tsk_managed".into())];
    assert!(claude::discover(&[owned], &panes, &parents, root.path()).is_empty());

    let now = model::unix_now();
    let path = root.path().join(SLUG).join(format!("{ID}.jsonl"));
    write_lines(&path, &[assistant("old", "end_turn")]);
    let cwd = proc(
        &["claude"],
        "/work/dev/clinx",
        Vec::new(),
        now.saturating_sub(3_600),
    );
    let found = claude::discover(&[cwd], &panes, &parents, root.path());
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].source, CandidateSource::Cwd);

    // A second newer transcript makes the fallback ambiguous: never guess.
    let other = "bd413080-82aa-409e-a66e-753ad50810ef";
    write_lines(
        &root.path().join(SLUG).join(format!("{other}.jsonl")),
        &[assistant("other", "end_turn")],
    );
    let ambiguous = proc(
        &["claude"],
        "/work/dev/clinx",
        Vec::new(),
        now.saturating_sub(3_600),
    );
    assert!(claude::discover(&[ambiguous], &panes, &parents, root.path()).is_empty());
}

#[test]
fn observer_streams_activity_idle_and_writes_result_only_after_exit() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("projects");
    std::fs::create_dir_all(&root).unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_transcript_root(&root);
    let store = Store::open(&config.db_path).unwrap();
    let path = root.join(SLUG).join(format!("{ID}.jsonl"));
    write_lines(&path, &[assistant("working", "")]);
    let (task_ref, execution_ref) = model::external_refs("claude", ID);
    let mut tailers = external::Tailers::new();

    assert_eq!(
        external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers)
            .unwrap(),
        1
    );
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, model::TASK_RUNNING);
    assert_eq!(task.title, "clinx「dev · Claude」");
    let before_exit = store.recent_events(&task_ref, 50).unwrap();
    assert!(
        before_exit
            .iter()
            .any(|event| event.kind == "provider.assistant.message")
    );
    assert!(
        before_exit
            .iter()
            .all(|event| event.kind != "provider.result")
    );
    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert!(detail["final_result"].is_null());

    // End of turn: alive but idle.
    write_lines(&path, &[assistant("done", "end_turn")]);
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers).unwrap();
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
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut restarted).unwrap();
    assert_eq!(store.recent_events(&task_ref, 50).unwrap().len(), count);

    assert!(
        store
            .complete_external_session(&task_ref, Some("done"))
            .unwrap()
    );
    let result = store
        .recent_events(&task_ref, 50)
        .unwrap()
        .into_iter()
        .find(|event| event.kind == "provider.result")
        .unwrap();
    let payload: Value = serde_json::from_str(&result.payload).unwrap();
    assert_eq!(payload["result_status"], "COMPLETED");
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_COMPLETED);
    assert_eq!(task.result_status.as_deref(), Some("COMPLETED"));

    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert_eq!(detail["final_result"]["status"], "COMPLETED");
    assert!(detail["final_result"]["validation"].is_null());
    assert_eq!(execution_ref.len(), model::EXT_EXEC_PREFIX.len() + 24);
}

fn set_mtime_secs_ago(path: &Path, seconds: u64) {
    let when = UNIX_EPOCH + Duration::from_secs(model::unix_now().saturating_sub(seconds));
    std::fs::OpenOptions::new()
        .write(true)
        .open(path)
        .unwrap()
        .set_modified(when)
        .unwrap();
}

#[test]
fn observer_idles_a_silent_claude_session_and_reactivates_on_new_activity() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("projects");
    std::fs::create_dir_all(&root).unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_transcript_root(&root);
    let store = Store::open(&config.db_path).unwrap();
    let path = root.join(SLUG).join(format!("{ID}.jsonl"));
    let (task_ref, _) = model::external_refs("claude", ID);
    let mut tailers = external::Tailers::new();

    // A turn with no `end_turn` yet is genuinely running.
    write_lines(&path, &[assistant("working", "")]);
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers).unwrap();
    assert_eq!(
        store.get_task(&task_ref).unwrap().unwrap().stage,
        model::TASK_RUNNING
    );

    // No new bytes, but the file has been quiet past the window: IDLE must be
    // derived from the clock on every scan, not only when the poll grew.
    set_mtime_secs_ago(&path, claude::SILENCE_SECS + 30);
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, "IDLE");
    let active = store.list_tasks("active", 10, 0).unwrap();
    assert!(active.iter().all(|row| row.task_ref != task_ref));
    let recent = store.list_tasks("recent", 10, 0).unwrap();
    let idle = recent
        .iter()
        .find(|row| row.task_ref == task_ref)
        .expect("idle external session belongs in Recent");
    assert_eq!(idle.state, model::TASK_COMPLETED);
    assert_eq!(idle.stage, "IDLE");
    assert!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );

    // New input in the same terminal reactivates it on the next scan.
    write_lines(
        &path,
        &[json!({"type": "user", "sessionId": ID,
                 "message": {"content": "next question"}})],
    );
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, model::TASK_RUNNING);
    assert!(task.completed_at.is_none());
    assert!(
        store
            .list_tasks("active", 10, 0)
            .unwrap()
            .iter()
            .any(|row| row.task_ref == task_ref && row.state == model::TASK_RUNNING)
    );
    assert!(
        store
            .list_tasks("recent", 10, 0)
            .unwrap()
            .iter()
            .all(|row| row.task_ref != task_ref)
    );
}

#[test]
fn metadata_records_do_not_flip_a_finished_claude_turn_back_to_running() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("projects");
    std::fs::create_dir_all(&root).unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_transcript_root(&root);
    let store = Store::open(&config.db_path).unwrap();
    let path = root.join(SLUG).join(format!("{ID}.jsonl"));
    let (task_ref, _) = model::external_refs("claude", ID);
    let mut tailers = external::Tailers::new();

    write_lines(&path, &[assistant("done", "end_turn")]);
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers).unwrap();
    assert_eq!(store.get_task(&task_ref).unwrap().unwrap().stage, "IDLE");

    // Claude appends hook/system notifications after the turn. Those are not
    // user activity, so the persisted end-turn fact must survive the poll that
    // only read metadata.
    write_lines(
        &path,
        &[json!({"type": "system", "subtype": "hook_result", "sessionId": ID})],
    );
    external::observe_candidates(&store, &config, vec![candidate(&root)], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, "IDLE");
}

#[test]
fn observer_completes_a_session_only_when_its_process_is_gone() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("projects");
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_transcript_root(&root);
    let store = Store::open(&config.db_path).unwrap();
    let mut gone = candidate(&root);
    gone.pid = 999_999;
    gone.boot_id = "another-boot".into();
    let mut tailers = external::Tailers::new();
    external::observe_candidates(&store, &config, vec![gone], &mut tailers).unwrap();
    let (task_ref, _) = model::external_refs("claude", ID);
    assert_eq!(
        store.get_task(&task_ref).unwrap().unwrap().state,
        model::TASK_RUNNING
    );

    // No candidates: the recorded PID no longer exists, so archive it.
    external::observe_candidates(&store, &config, Vec::new(), &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_COMPLETED);
    assert_eq!(task.result_status.as_deref(), Some("COMPLETED"));
    assert_eq!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .filter(|event| event.kind == "provider.result")
            .count(),
        1
    );
}
