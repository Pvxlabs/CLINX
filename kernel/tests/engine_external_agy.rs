//! Agy external observation: exact fd identity, read-only summary reads, the
//! transcript state machine and live Activity projection. The summary database
//! is a temporary fixture; the host's live database is never opened here.

use clinx_decision_kernel::engine::{
    EngineConfig, Store,
    external::{
        self,
        agy::{self, Activity, Summary, Tailer},
        process,
    },
    model, projection,
};
use rusqlite::Connection;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Write,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

const ID: &str = "1d0f17b6-0c85-4dbe-8bd3-7f66b23d841f";
const OTHER: &str = "5371754b-d2c8-4169-ad71-ba92536ed9b2";
const TOKEN: &str = "abcdefghijklmnopqrstuvwxyz012345";

fn summary_db(home: &Path) -> Connection {
    std::fs::create_dir_all(home).unwrap();
    let connection = Connection::open(home.join("conversation_summaries.db")).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE conversation_summaries (
               conversation_id TEXT PRIMARY KEY,
               title TEXT NOT NULL DEFAULT '',
               workspace_uris TEXT NOT NULL DEFAULT '',
               status TEXT NOT NULL DEFAULT '',
               not_fully_idle INTEGER NOT NULL DEFAULT 0,
               killed INTEGER NOT NULL DEFAULT 0,
               last_modified_time TEXT NOT NULL
             );",
        )
        .unwrap();
    connection
}

fn insert_summary(
    connection: &Connection,
    id: &str,
    status: &str,
    not_fully_idle: i64,
    killed: i64,
    modified: &str,
) {
    connection
        .execute(
            "INSERT INTO conversation_summaries \
             (conversation_id, title, workspace_uris, status, not_fully_idle, killed, last_modified_time) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            rusqlite::params![
                id,
                "Tox-Escape-v1 Feasibility Analysis",
                "[\"file:///work/dev/clinx\"]",
                status,
                not_fully_idle,
                killed,
                modified,
            ],
        )
        .unwrap();
}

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

fn current_proc(fds: Vec<PathBuf>) -> process::ProcInfo {
    let pid = std::process::id() as i32;
    let mut info = process::read_process(pid).expect("current process is readable");
    info.cmdline = vec!["/home/pvxlabs/.local/bin/agy.real".into()];
    info.cwd = PathBuf::from("/work/dev/clinx");
    info.tty = Some("/dev/pts/14".into());
    info.fds = fds;
    info.environ.clear();
    info
}

fn fake_proc(pid: i32, cmdline: &[&str], cwd: &str, fds: Vec<PathBuf>) -> process::ProcInfo {
    process::ProcInfo {
        pid,
        ppid: 1,
        uid: process::current_uid(),
        start_ticks: 10,
        started_unix: 0,
        boot_id: "boot".into(),
        cmdline: cmdline.iter().map(|value| (*value).to_owned()).collect(),
        cwd: PathBuf::from(cwd),
        tty: None,
        fds,
        environ: Vec::new(),
    }
}

fn pane(session: &str, pane_pid: i32) -> external::tmux::Pane {
    external::tmux::Pane {
        session: session.into(),
        pane_id: "%0".into(),
        pane_pid,
        tty: "/dev/pts/14".into(),
        command: "agy.real".into(),
    }
}

fn conversation_db(home: &Path, id: &str) -> PathBuf {
    home.join("conversations").join(format!("{id}.db"))
}

#[test]
fn summaries_are_read_only_and_keep_the_previous_snapshot_under_lock() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let connection = summary_db(home);
    insert_summary(
        &connection,
        ID,
        "CASCADE_RUN_STATUS_IDLE",
        1,
        0,
        "2026-12-06 19:20:28.178575379+00:00",
    );
    let rows = agy::read_summaries(home).unwrap();
    let summary = rows.get(ID).unwrap();
    assert_eq!(summary.title, "Tox-Escape-v1 Feasibility Analysis");
    assert_eq!(summary.workspace_uris, vec!["/work/dev/clinx"]);
    assert_eq!(summary.status, "CASCADE_RUN_STATUS_IDLE");
    assert!(summary.not_fully_idle);
    assert!(!summary.killed);
    assert!(summary.last_modified_unix > 0);

    let mut cache = agy::SummaryCache::with_interval(Duration::ZERO);
    cache.refresh(home);
    assert!(cache.get(home, ID).is_some());

    // A concurrent writer holds an exclusive lock. The read-only refresh must
    // fail softly, keep the previous snapshot and return promptly.
    connection.execute_batch("BEGIN EXCLUSIVE").unwrap();
    let started = Instant::now();
    cache.refresh(home);
    assert!(started.elapsed() < Duration::from_secs(2));
    assert!(cache.get(home, ID).is_some());
    connection.execute_batch("ROLLBACK").unwrap();
    assert!(
        connection
            .execute("DELETE FROM conversation_summaries", [])
            .is_ok()
    );
}

#[test]
fn transcript_parser_and_state_machine_cover_all_agy_inputs() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let path = agy::transcript_path(home, ID);
    write_lines(
        &path,
        &[
            json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-06T18:59:22Z",
                "content": "do the work",
            }),
            json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T18:59:23Z",
                "content": "starting",
                "thinking": "plan",
                "tool_calls": [{"name": "run_command", "args": {"CommandLine": "ls"}}],
            }),
            json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-06T18:59:30Z",
                "content": "command output",
            }),
        ],
    );
    let mut tailer = Tailer::open(home, ID, 0);
    let batch = tailer.poll(home);
    assert!(batch.grew);
    assert_eq!(batch.activity, Activity::Output);
    assert!(batch.last_event_unix.is_some());
    let kinds = batch
        .events
        .iter()
        .map(|event| event.kind.as_str())
        .collect::<Vec<_>>();
    for expected in [
        "user.message",
        "assistant.thinking",
        "assistant.message",
        "assistant.tool_use",
        "user.tool_result",
    ] {
        assert!(kinds.contains(&expected), "missing {expected}: {kinds:?}");
    }

    let now = 1_800_000_000u64;
    let quiet_idle = Summary {
        status: "CASCADE_RUN_STATUS_IDLE".into(),
        last_modified_unix: (now - 300) as i64,
        ..Summary::default()
    };
    assert_eq!(
        agy::stage(Some(&quiet_idle), Activity::Assistant, None, now),
        "IDLE"
    );
    assert_eq!(
        agy::stage(Some(&quiet_idle), Activity::ToolCall, None, now),
        "RUNNING"
    );
    let recent = Summary {
        status: "CASCADE_RUN_STATUS_IDLE".into(),
        last_modified_unix: (now - 5) as i64,
        ..Summary::default()
    };
    assert_eq!(
        agy::stage(Some(&recent), Activity::Assistant, None, now),
        "RUNNING"
    );
    let killed = Summary {
        killed: true,
        ..quiet_idle.clone()
    };
    assert_eq!(
        agy::stage(Some(&killed), Activity::Assistant, None, now),
        "CANCELLED"
    );
    let busy = Summary {
        not_fully_idle: true,
        ..quiet_idle.clone()
    };
    assert_eq!(
        agy::stage(Some(&busy), Activity::Assistant, None, now),
        "RUNNING"
    );
    assert_eq!(
        agy::stage(None, Activity::Assistant, Some(now - 5), now),
        "RUNNING"
    );
    assert_eq!(
        agy::stage(None, Activity::Assistant, Some(now - 500), now),
        "IDLE"
    );
}

#[test]
fn discovery_locks_identity_by_fd_and_excludes_infrastructure_and_engine() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let panes = vec![pane("ML-Colab", 100)];
    let parents = HashMap::from([(4242, 100), (100, 1)]);

    let external = fake_proc(
        4242,
        &["/home/pvxlabs/.local/bin/agy.real"],
        "/work/dev/clinx",
        vec![conversation_db(home, ID)],
    );
    let keeper = fake_proc(
        4243,
        &["/home/pvxlabs/.local/bin/agy.real", "agy-keeper"],
        "/work/dev/clinx",
        vec![conversation_db(home, OTHER)],
    );
    let mut owned = fake_proc(
        4244,
        &["/home/pvxlabs/.local/bin/agy.real"],
        "/work/dev/clinx",
        vec![conversation_db(home, OTHER)],
    );
    owned.environ = vec![("CLINX_TASK_REF".into(), "tsk_managed".into())];
    let found = agy::discover(&[external, keeper, owned], &panes, &parents, home);
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].session_identity, ID);
    assert_eq!(found[0].provider, "agy");
    assert_eq!(found[0].project, "clinx");
    assert_eq!(found[0].tmux_session.as_deref(), Some("ML-Colab"));

    // An engine-owned clx-* pane is never proposed.
    let clx_panes = vec![pane("clx-smoke-agy", 100)];
    let engine = fake_proc(
        4245,
        &["/home/pvxlabs/.local/bin/agy.real"],
        "/work/dev/clinx",
        vec![home.join("presence").join(format!("{ID}.lock"))],
    );
    let mut engine_parents = parents.clone();
    engine_parents.insert(4245, 100);
    assert!(agy::discover(&[engine], &clx_panes, &engine_parents, home).is_empty());

    // A process without an exact conversation descriptor is not guessed.
    let vague = fake_proc(4246, &["agy.real"], "/work/dev/clinx", Vec::new());
    assert!(agy::discover(&[vague], &panes, &parents, home).is_empty());
}

#[test]
fn observer_projects_idle_cancelled_and_result_on_exit() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("antigravity-cli");
    let connection = summary_db(&home);
    insert_summary(
        &connection,
        ID,
        "CASCADE_RUN_STATUS_IDLE",
        0,
        0,
        "2026-12-01 00:00:00+00:00",
    );
    write_lines(
        &agy::transcript_path(&home, ID),
        &[
            json!({
                "step_index": 0,
                "type": "USER_INPUT",
                "created_at": "2026-12-01T00:00:00Z",
                "content": "do the work",
            }),
            json!({
                "step_index": 1,
                "type": "GENERIC",
                "created_at": "2026-12-01T00:00:01Z",
                "content": "output",
            }),
        ],
    );
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_agy_home(&home)
    .with_transcript_root(dir.path().join("claude-projects"));
    let store = Store::open(&config.db_path).unwrap();
    let panes = vec![pane("ML-Colab", 100)];
    let pid = std::process::id() as i32;
    let parents = HashMap::from([(pid, 100), (100, 1)]);
    let candidate = agy::discover(
        &[current_proc(vec![conversation_db(&home, ID)])],
        &panes,
        &parents,
        &home,
    )
    .into_iter()
    .next()
    .expect("agy candidate");
    let (task_ref, _) = model::external_refs("agy", ID);

    let mut tailers = external::Tailers::with_summary_interval(Duration::ZERO);
    external::observe_candidates(&store, &config, vec![candidate.clone()], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, "IDLE");
    assert_eq!(task.title, "clinx「ML-Colab · Agy」");
    assert!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );
    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert_eq!(detail["current_activity"]["label"], "Idle");

    connection
        .execute(
            "UPDATE conversation_summaries SET killed = 1 WHERE conversation_id = ?1",
            rusqlite::params![ID],
        )
        .unwrap();
    let mut tailers = external::Tailers::with_summary_interval(Duration::ZERO);
    external::observe_candidates(&store, &config, vec![candidate], &mut tailers).unwrap();
    let task = store.get_task(&task_ref).unwrap().unwrap();
    assert_eq!(task.state, model::TASK_RUNNING);
    assert_eq!(task.stage, "CANCELLED");
    let detail = projection::task_detail(&store, &task, &model::now()).unwrap();
    assert_eq!(detail["current_activity"]["label"], "Cancelled");
    // Alive: a killed conversation still never emits `provider.result`.
    assert!(
        store
            .recent_events(&task_ref, 50)
            .unwrap()
            .iter()
            .all(|event| event.kind != "provider.result")
    );
}

/// P620 read-only live scan. Ignored by default because it reads the host's
/// real `~/.codex`, `~/.gemini/antigravity-cli` and `~/.claude` trees. It uses
/// a temporary store and never opens the live engine database.
#[test]
#[ignore = "manual P620 read-only live scan"]
fn live_host_scan_discovers_external_claude_and_agy_only() {
    let home = PathBuf::from(std::env::var_os("HOME").expect("HOME"));
    let dir = tempfile::tempdir().unwrap();
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_transcript_root(home.join(".claude/projects"))
    .with_codex_home(home.join(".codex"))
    .with_agy_home(home.join(".gemini/antigravity-cli"));
    let store = Store::open(&config.db_path).unwrap();
    let mut tailers = external::Tailers::new();
    // The test harness may run as root; scan the user that owns `$HOME`.
    use std::os::unix::fs::MetadataExt;
    let uid = std::fs::metadata(&home).unwrap().uid();
    let observed = external::scan_once_uid(&store, &config, &mut tailers, uid).unwrap();
    let sessions = store.list_external_sessions().unwrap();
    eprintln!(
        "live scan uid={uid} observed={observed} sessions={:?}",
        sessions
            .iter()
            .map(|session| (
                session.provider.as_str(),
                session.session_identity.as_str(),
                session.title.as_str(),
                session.tmux_session.as_deref(),
            ))
            .collect::<Vec<_>>()
    );
    assert!(observed >= 1, "no external sessions: {sessions:?}");
    assert!(
        sessions.iter().all(|session| !session
            .tmux_session
            .as_deref()
            .unwrap_or("")
            .starts_with("clx-")),
        "engine-owned session leaked: {sessions:?}"
    );
    assert!(
        sessions.iter().any(|session| session.provider == "agy"
            && session.tmux_session.as_deref() == Some("ML-Colab")),
        "external agy (ML-Colab) not discovered: {sessions:?}"
    );
    assert!(
        sessions.iter().any(|session| session.provider == "claude"),
        "external claude not discovered: {sessions:?}"
    );
}

#[test]
fn observer_completes_agy_only_after_the_process_is_gone() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("antigravity-cli");
    let connection = summary_db(&home);
    insert_summary(
        &connection,
        ID,
        "CASCADE_RUN_STATUS_IDLE",
        0,
        0,
        "2026-12-01 00:00:00+00:00",
    );
    write_lines(
        &agy::transcript_path(&home, ID),
        &[json!({
            "step_index": 0,
            "type": "GENERIC",
            "created_at": "2026-12-01T00:00:01Z",
            "content": "output",
        })],
    );
    let config = EngineConfig::for_tests(
        dir.path().join("engine.sqlite3"),
        TOKEN,
        "claude".into(),
        "agy".into(),
    )
    .with_agy_home(&home)
    .with_transcript_root(dir.path().join("claude-projects"));
    let store = Store::open(&config.db_path).unwrap();
    let (task_ref, _) = model::external_refs("agy", ID);
    let mut process = fake_proc(
        999_999,
        &["/home/pvxlabs/.local/bin/agy.real"],
        "/work/dev/clinx",
        vec![conversation_db(&home, ID)],
    );
    process.boot_id = "another-boot".into();
    let candidate = agy::discover(&[process], &[], &HashMap::new(), &home)
        .into_iter()
        .next()
        .expect("agy candidate");
    let mut tailers = external::Tailers::with_summary_interval(Duration::ZERO);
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
