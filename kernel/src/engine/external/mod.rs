//! Read-only discovery of CLI sessions started outside the engine.
//!
//! The observer is a separate, purely observational loop. It never creates or
//! kills a tmux session, never writes `tasks`/`executions`/`events`, and never
//! participates in admission, workspace exclusion or `recover_interrupted`.
//! External evidence lands in `external_*` tables, which the read projection
//! merges only when a managed row is missing.

pub mod agy;
pub mod claude;
pub mod codex;
pub mod process;
pub mod record;
pub mod registry;
pub mod tmux;

use crate::engine::{EngineConfig, Result, Store, model, transcript};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

/// Exponential backoff cap for a failing scan loop.
const MAX_BACKOFF_MS: u64 = 60_000;

/// Stage values written to `external_sessions.stage`. `IDLE` keeps the wire
/// state at `RUNNING`: the process is alive and waiting for the next prompt.
pub const STAGE_IDLE: &str = "IDLE";

struct Poll {
    events: Vec<crate::provider_adapter::NormalizedEvent>,
    offset: u64,
    grew: bool,
    last_text: Option<String>,
    stage: &'static str,
    activity: agy::Activity,
    last_event_unix: Option<u64>,
}

enum Reader {
    Claude(transcript::Tailer),
    Codex(codex::Tailer),
    Agy(agy::Tailer),
}

impl Reader {
    fn poll(&mut self, config: &EngineConfig) -> Result<Poll> {
        match self {
            Reader::Claude(tailer) => {
                let batch = tailer.poll(&config.transcript_root)?;
                // Evaluate the persisted last record and the file clock on every
                // scan. Testing only the bytes read by this poll left a session
                // stuck at RUNNING when its turn ended behind a metadata record
                // or when no later poll had anything new to read.
                let stage = claude::stage(
                    tailer.last_end_turn(),
                    tailer.pending_tool_use(),
                    tailer.last_modified_unix(),
                    model::unix_now(),
                );
                Ok(Poll {
                    events: batch.events,
                    offset: tailer.offset(),
                    grew: batch.grew,
                    last_text: if batch.end_turn_text.trim().is_empty() {
                        tailer.last_text().map(str::to_owned)
                    } else {
                        Some(batch.end_turn_text)
                    },
                    stage,
                    activity: agy::Activity::None,
                    last_event_unix: None,
                })
            }
            Reader::Codex(tailer) => {
                let batch = tailer.poll();
                Ok(Poll {
                    events: batch.events,
                    offset: batch.offset,
                    grew: batch.grew,
                    last_text: batch.last_text,
                    stage: batch.stage,
                    activity: agy::Activity::None,
                    last_event_unix: None,
                })
            }
            Reader::Agy(tailer) => {
                let batch = tailer.poll(&config.agy_home);
                Ok(Poll {
                    events: batch.events,
                    offset: batch.offset,
                    grew: batch.grew,
                    last_text: batch.last_text,
                    // Refined by `observe_candidates` with the summary row.
                    stage: model::TASK_RUNNING,
                    activity: batch.activity,
                    last_event_unix: batch.last_event_unix,
                })
            }
        }
    }
}

/// Per-session readers plus the throttled agy summary cache. The map is keyed
/// by `task_ref`, which is stable for a provider session identity.
pub struct Tailers {
    readers: HashMap<String, Reader>,
    summaries: agy::SummaryCache,
}

impl Default for Tailers {
    fn default() -> Self {
        Self::new()
    }
}

impl Tailers {
    pub fn new() -> Self {
        Self {
            readers: HashMap::new(),
            summaries: agy::SummaryCache::new(),
        }
    }

    /// Qualification helper: zero interval makes every agy scan refresh the
    /// read-only summary database.
    pub fn with_summary_interval(interval: Duration) -> Self {
        Self {
            readers: HashMap::new(),
            summaries: agy::SummaryCache::with_interval(interval),
        }
    }

    fn ensure(
        &mut self,
        row: &crate::engine::store::ExternalSessionRow,
        config: &EngineConfig,
    ) -> Option<&mut Reader> {
        if !self.readers.contains_key(&row.task_ref) {
            let reader = match row.provider.as_str() {
                "claude" => {
                    let tailer = if row.transcript_offset > 0 {
                        transcript::Tailer::with_offset(
                            &row.session_identity,
                            row.transcript_offset as u64,
                        )
                    } else {
                        transcript::Tailer::from_start(&row.session_identity)
                    };
                    Reader::Claude(tailer)
                }
                "codex" => {
                    let path = row.transcript_path.as_deref().map(Path::new)?;
                    Reader::Codex(codex::Tailer::open(path, row.transcript_offset as u64))
                }
                "agy" => Reader::Agy(agy::Tailer::open(
                    &config.agy_home,
                    &row.session_identity,
                    row.transcript_offset as u64,
                )),
                _ => return None,
            };
            self.readers.insert(row.task_ref.clone(), reader);
        }
        self.readers.get_mut(&row.task_ref)
    }

    fn remove(&mut self, task_ref: &str) {
        self.readers.remove(task_ref);
    }
}

pub struct Handle {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

/// Start the observer when enabled. `None` means the feature is off (the test
/// default) and no thread was created.
pub fn start(store: Arc<Store>, config: Arc<EngineConfig>) -> Option<Handle> {
    if !config.external_observer {
        return None;
    }
    let stop = Arc::new(AtomicBool::new(false));
    let thread_stop = stop.clone();
    let thread = thread::spawn(move || run(store, config, thread_stop));
    Some(Handle {
        stop,
        thread: Some(thread),
    })
}

pub fn stop(mut handle: Handle) {
    handle.stop.store(true, Ordering::Release);
    if let Some(thread) = handle.thread.take() {
        let _ = thread.join();
    }
}

fn run(store: Arc<Store>, config: Arc<EngineConfig>, stop: Arc<AtomicBool>) {
    let interval = Duration::from_millis(config.external_scan_ms.max(100));
    let mut backoff = interval;
    let mut tailers = Tailers::new();
    while !stop.load(Ordering::Acquire) {
        match scan_once(&store, &config, &mut tailers) {
            Ok(_) => backoff = interval,
            Err(error) => {
                eprintln!("clinx-engine external observer: {error}");
                backoff = backoff
                    .saturating_mul(2)
                    .min(Duration::from_millis(MAX_BACKOFF_MS));
            }
        }
        sleep_unless_stopped(&stop, backoff);
    }
}

fn sleep_unless_stopped(stop: &AtomicBool, duration: Duration) {
    let mut remaining = duration;
    let slice = Duration::from_millis(100);
    while !stop.load(Ordering::Acquire) && !remaining.is_zero() {
        let step = remaining.min(slice);
        thread::sleep(step);
        remaining = remaining.saturating_sub(step);
    }
}

/// One complete read-only discovery pass. Public so qualification tests can
/// drive it without spawning a thread or depending on the host's live CLIs.
pub fn scan_once(store: &Store, config: &EngineConfig, tailers: &mut Tailers) -> Result<usize> {
    scan_once_uid(store, config, tailers, process::current_uid())
}

/// Same scan for an explicit uid. The service scans its own uid; qualification
/// runs use this entry point to inspect the owning user when the test harness
/// itself runs as root.
pub fn scan_once_uid(
    store: &Store,
    config: &EngineConfig,
    tailers: &mut Tailers,
    uid: u32,
) -> Result<usize> {
    let processes = process::scan_uid(uid);
    let panes = tmux::snapshot(&config.tmux_bin).unwrap_or_default();
    let parents = process::parent_map(&processes);
    let mut candidates = claude::discover(&processes, &panes, &parents, &config.transcript_root);
    candidates.extend(codex::discover(
        &processes,
        &panes,
        &parents,
        &config.codex_home,
    ));
    candidates.extend(agy::discover(
        &processes,
        &panes,
        &parents,
        &config.agy_home,
    ));
    let managed_pids = store.active_execution_pids()?;
    let managed_sessions = store
        .tmux_tasks()?
        .into_iter()
        .map(|task| task.tmux_session)
        .collect::<HashSet<_>>();
    let selected = registry::select(candidates, &managed_pids, &managed_sessions);
    observe_candidates(store, config, selected, tailers)
}

/// Adopt candidates, append new transcript evidence and archive sessions whose
/// process has verifiably exited. Returns the number of observed candidates.
pub fn observe_candidates(
    store: &Store,
    config: &EngineConfig,
    candidates: Vec<registry::Candidate>,
    tailers: &mut Tailers,
) -> Result<usize> {
    let existing = store.list_external_sessions()?;
    let mut by_identity = HashMap::new();
    for session in &existing {
        by_identity.insert(
            (session.provider.clone(), session.session_identity.clone()),
            session.clone(),
        );
    }
    let mut observed_tasks = HashSet::new();
    let mut count = 0usize;

    for candidate in candidates {
        let key = (
            candidate.provider.clone(),
            candidate.session_identity.clone(),
        );
        let previous = by_identity.get(&key);
        let (pid, start_ticks, boot_id) = match previous {
            Some(session)
                if session.pid.is_some()
                    && session.pid != Some(candidate.pid as i64)
                    && process::alive(
                        session.pid.unwrap_or_default(),
                        session.pid_start_ticks,
                        session.boot_id.as_deref(),
                    ) =>
            {
                // A still-live adopted process keeps its PID; the new PID is a
                // child or a stale duplicate of the same identity.
                (
                    session.pid,
                    session.pid_start_ticks,
                    session.boot_id.clone(),
                )
            }
            _ => (
                Some(candidate.pid as i64),
                Some(candidate.start_ticks as i64),
                Some(candidate.boot_id.clone()),
            ),
        };
        let previous_stage = previous.map(|session| session.stage.clone());
        let started_at = previous
            .map(|session| session.started_at.clone())
            .unwrap_or_else(|| rfc3339(candidate.started_unix));
        // A transient tmux enumeration failure must not erase a known label.
        let tmux_session = candidate
            .tmux_session
            .clone()
            .or_else(|| previous.and_then(|session| session.tmux_session.clone()));
        let tty = candidate
            .tty
            .clone()
            .or_else(|| previous.and_then(|session| session.tty.clone()));
        let title = match previous {
            Some(session) if candidate.tmux_session.is_none() && candidate.tty.is_none() => {
                session.title.clone()
            }
            _ => record::title(
                &candidate.project,
                tmux_session.as_deref(),
                tty.as_deref(),
                &candidate.provider,
            ),
        };
        let write = crate::engine::store::ExternalSessionWrite {
            provider: candidate.provider.clone(),
            session_identity: candidate.session_identity.clone(),
            project: candidate.project.clone(),
            workspace: candidate.workspace.to_string_lossy().into_owned(),
            title,
            tmux_session,
            tty,
            pid,
            pid_start_ticks: start_ticks,
            boot_id,
            transcript_path: candidate
                .transcript_path
                .as_ref()
                .map(|path| path.to_string_lossy().into_owned()),
            started_at,
        };
        let row = store.upsert_external_session(&write)?;
        let poll = match tailers.ensure(&row, config) {
            Some(reader) => Some(reader.poll(config)?),
            None => None,
        };
        let stage = match row.provider.as_str() {
            // Claude persists the newest meaningful record and transcript
            // mtime in its tailer, so the `Poll` stage is valid even when this
            // scan read no new bytes.
            "agy" => {
                let poll = poll.as_ref();
                let summary = tailers
                    .summaries
                    .get(&config.agy_home, &row.session_identity);
                agy::stage(
                    summary,
                    poll.map(|value| value.activity)
                        .unwrap_or(agy::Activity::None),
                    poll.and_then(|value| value.last_event_unix),
                    model::unix_now(),
                )
                .to_owned()
            }
            _ => poll
                .as_ref()
                .map(|poll| poll.stage.to_owned())
                .or(previous_stage.clone())
                .unwrap_or_else(|| model::TASK_RUNNING.to_owned()),
        };
        if let Some(poll) = poll {
            let should_write = poll.grew || previous_stage.as_deref() != Some(stage.as_str());
            if should_write {
                let events = poll
                    .events
                    .iter()
                    .enumerate()
                    .map(|(index, event)| {
                        let mut payload = event.payload.clone();
                        if let Value::Object(object) = &mut payload {
                            object.insert("source".into(), json!("external"));
                        }
                        let event_key = event
                            .cursor
                            .as_deref()
                            .and_then(|cursor| cursor.strip_prefix("stable:"))
                            .map(str::to_owned)
                            .unwrap_or_else(|| {
                                format!("{}:{}:{}", row.execution_ref, poll.offset, index)
                            });
                        crate::engine::store::ExternalEventWrite {
                            kind: normalize_kind(&event.kind),
                            correlation: "exact".into(),
                            occurred_at: None,
                            payload,
                            event_key,
                        }
                    })
                    .collect::<Vec<_>>();
                store.record_external_poll(
                    &row.task_ref,
                    &row.execution_ref,
                    &events,
                    poll.offset,
                    &stage,
                    poll.last_text.as_deref(),
                    poll.grew,
                )?;
            }
        }
        observed_tasks.insert(row.task_ref.clone());
        count += 1;
    }

    // A session disappears only when its recorded process is verifiably gone.
    // A tmux listing hiccup or a temporary /proc failure must not archive it.
    for session in existing {
        if observed_tasks.contains(&session.task_ref) || session.state != model::TASK_RUNNING {
            continue;
        }
        if process::alive(
            session.pid.unwrap_or_default(),
            session.pid_start_ticks,
            session.boot_id.as_deref(),
        ) {
            continue;
        }
        let completed =
            store.complete_external_session(&session.task_ref, session.result_text.as_deref())?;
        if completed {
            tailers.remove(&session.task_ref);
        }
    }
    Ok(count)
}

fn normalize_kind(kind: &str) -> String {
    match kind {
        "result" | "turn.result" => "provider.result".into(),
        other if other.starts_with("provider.") => other.to_owned(),
        other => format!("provider.{other}"),
    }
}

fn rfc3339(unix: u64) -> String {
    if unix == 0 {
        return model::now();
    }
    chrono::DateTime::<chrono::Utc>::from(std::time::UNIX_EPOCH + Duration::from_secs(unix))
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}
