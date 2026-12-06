//! SQLite WAL store for tasks, executions and events.
//!
//! The engine is the only state-machine writer. `clinx-mcp` performs two short
//! cross-process writes (enqueue and cancel-request) in an IMMEDIATE
//! transaction; WAL plus a five-second busy timeout serialize those.

use crate::engine::{
    EVENT_PAYLOAD_LIMIT, MAX_PROMPT_BYTES, Result, SCHEMA_VERSION, tmux,
    model::{self, EventRow, ExecutionRow, TaskRow, TASK_COLUMNS, EXEC_COLUMNS, EVENT_COLUMNS},
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::Mutex,
    time::Duration,
};

const MIGRATION: &str = r#"
CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS tasks (
  task_ref        TEXT PRIMARY KEY,
  workspace       TEXT NOT NULL,
  project         TEXT NOT NULL,
  title           TEXT NOT NULL,
  host            TEXT NOT NULL DEFAULT 'p620',
  provider        TEXT NOT NULL CHECK (provider IN ('claude','agy')),
  model           TEXT,
  prompt          TEXT NOT NULL,
  effective_prompt TEXT NOT NULL,
  state           TEXT NOT NULL CHECK (state IN
                    ('QUEUED','RUNNING','COMPLETED','FAILED','CANCELLED')),
  stage           TEXT NOT NULL,
  queue_reason    TEXT,
  priority        INTEGER NOT NULL DEFAULT 0,
  retry_required  INTEGER NOT NULL DEFAULT 0,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  started_at      TEXT,
  last_progress_at TEXT,
  completed_at    TEXT,
  cancel_requested_at TEXT,
  error_code      TEXT,
  error_message   TEXT,
  result_status   TEXT,
  result_text     TEXT,
  parent_task_id  TEXT REFERENCES tasks(task_ref),
  tmux_session    TEXT,
  tmux_tag        TEXT,
  execution_mode  TEXT NOT NULL DEFAULT 'stdio'
) STRICT;

CREATE TABLE IF NOT EXISTS executions (
  execution_ref  TEXT PRIMARY KEY,
  task_ref       TEXT NOT NULL REFERENCES tasks(task_ref) ON DELETE CASCADE,
  attempt        INTEGER NOT NULL,
  provider       TEXT NOT NULL,
  provider_handle TEXT,
  connection_generation INTEGER NOT NULL DEFAULT 1,
  state          TEXT NOT NULL CHECK (state IN
                   ('STARTING','RUNNING','COMPLETED','FAILED','CANCELLED')),
  pid            INTEGER,
  started_at     TEXT,
  completed_at   TEXT,
  exit_code      INTEGER,
  cancel_requested INTEGER NOT NULL DEFAULT 0,
  error_code     TEXT,
  execution_mode TEXT NOT NULL DEFAULT 'stdio',
  tmux_session   TEXT,
  tmux_pane      TEXT,
  UNIQUE (task_ref, attempt)
) STRICT;

CREATE TABLE IF NOT EXISTS events (
  seq            INTEGER PRIMARY KEY AUTOINCREMENT,
  task_ref       TEXT NOT NULL REFERENCES tasks(task_ref) ON DELETE CASCADE,
  execution_ref  TEXT,
  kind           TEXT NOT NULL,
  correlation    TEXT NOT NULL DEFAULT 'unknown',
  occurred_at    TEXT,
  recorded_at    TEXT NOT NULL,
  payload        TEXT NOT NULL,
  payload_bytes  INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS tasks_state_created  ON tasks(state, created_at DESC);
CREATE INDEX IF NOT EXISTS tasks_workspace      ON tasks(workspace, state);
CREATE INDEX IF NOT EXISTS tasks_created        ON tasks(created_at DESC);
CREATE INDEX IF NOT EXISTS executions_task      ON executions(task_ref, attempt);
CREATE INDEX IF NOT EXISTS events_task_seq      ON events(task_ref, seq);
CREATE INDEX IF NOT EXISTS events_execution_seq ON events(execution_ref, seq);
"#;

/// Columns added after `engine-1`. `Store::open` replays these with
/// `ALTER TABLE ... ADD COLUMN` inside an IMMEDIATE transaction so an existing
/// database upgrades in place without a destructive migration.
const ADDED_COLUMNS: [(&str, &str, &str); 6] = [
    ("tasks", "tmux_session", "TEXT"),
    ("tasks", "tmux_tag", "TEXT"),
    ("tasks", "execution_mode", "TEXT NOT NULL DEFAULT 'stdio'"),
    ("executions", "execution_mode", "TEXT NOT NULL DEFAULT 'stdio'"),
    ("executions", "tmux_session", "TEXT"),
    ("executions", "tmux_pane", "TEXT"),
];

const TMUX_INDEX: &str =
    "CREATE UNIQUE INDEX IF NOT EXISTS tasks_tmux_session ON tasks(tmux_session) \
     WHERE tmux_session IS NOT NULL";

fn db<T>(value: rusqlite::Result<T>) -> Result<T> {
    value.map_err(|error| {
        eprintln!("clinx-engine store error: {error}");
        "ENGINE_STORE_UNAVAILABLE".to_string()
    })
}

/// Preserve a stable, actionable code for a uniqueness violation instead of
/// collapsing every write error into `ENGINE_STORE_UNAVAILABLE`.
fn store_write_error(error: rusqlite::Error, conflict: &str) -> String {
    if let rusqlite::Error::SqliteFailure(inner, message) = &error
        && inner.code == rusqlite::ErrorCode::ConstraintViolation
        && message
            .as_deref()
            .is_some_and(|text| text.contains("tmux_session"))
    {
        return conflict.to_owned();
    }
    eprintln!("clinx-engine store error: {error}");
    "ENGINE_STORE_UNAVAILABLE".to_string()
}

/// Additive schema migration. `engine-1` databases gain the tmux columns in
/// place; the schema marker is upserted in the same IMMEDIATE transaction.
fn migrate(connection: &mut Connection) -> Result<()> {
    let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
    for (table, column, definition) in ADDED_COLUMNS {
        let mut statement = db(transaction.prepare(&format!("PRAGMA table_info({table})")))?;
        let rows = db(statement.query_map([], |row| row.get::<_, String>(1)))?;
        let present = db(rows.collect::<rusqlite::Result<Vec<_>>>())?
            .iter()
            .any(|name| name == column);
        drop(statement);
        if !present {
            db(transaction.execute(
                &format!("ALTER TABLE {table} ADD COLUMN {column} {definition}"),
                [],
            ))?;
        }
    }
    db(transaction.execute_batch(TMUX_INDEX))?;
    db(transaction.execute(
        "INSERT INTO meta (key, value) VALUES ('schema_version', ?1) \
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![SCHEMA_VERSION],
    ))?;
    db(transaction.commit())
}

pub struct Store {
    path: PathBuf,
    connection: Mutex<Connection>,
}

pub struct SubmitRequest {
    pub provider: String,
    pub workspace: String,
    pub prompt: String,
    pub title: Option<String>,
    pub project: Option<String>,
    pub model: Option<String>,
    pub parent_task_id: Option<String>,
    pub execution_mode: Option<String>,
    pub tmux_tag: Option<String>,
}

#[derive(Clone, Debug)]
pub struct TmuxTaskRow {
    pub task_ref: String,
    pub tmux_session: String,
    pub state: String,
    pub created_at: String,
    pub completed_at: Option<String>,
}

pub struct Finish {
    pub state: &'static str,
    pub result_status: Option<String>,
    pub result_text: Option<String>,
    pub error_code: Option<String>,
    pub error_message: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum CancelOutcome {
    Cancelled,
    Requested,
    Terminal,
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|_| "ENGINE_DATA_DIR_UNAVAILABLE")?;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
        let mut connection = db(Connection::open(path))?;
        db(connection.busy_timeout(Duration::from_secs(5)))?;
        let mode: String = db(connection.query_row("PRAGMA journal_mode=WAL", [], |row| row.get(0)))?;
        if !mode.eq_ignore_ascii_case("wal") {
            return Err("ENGINE_STORE_WAL_UNAVAILABLE".into());
        }
        db(connection.pragma_update(None, "synchronous", "NORMAL"))?;
        db(connection.pragma_update(None, "foreign_keys", "ON"))?;
        db(connection.pragma_update(None, "wal_autocheckpoint", 1000))?;
        db(connection.execute_batch(MIGRATION))?;
        migrate(&mut connection)?;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
        Ok(Self {
            path: path.to_path_buf(),
            connection: Mutex::new(connection),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn lock(&self) -> Result<std::sync::MutexGuard<'_, Connection>> {
        self.connection
            .lock()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn schema_version(&self) -> Result<String> {
        let connection = self.lock()?;
        db(connection.query_row(
            "SELECT value FROM meta WHERE key = 'schema_version'",
            [],
            |row| row.get(0),
        ))
    }

    pub fn submit(&self, request: SubmitRequest) -> Result<TaskRow> {
        if !model::provider_supported(&request.provider) {
            return Err("PROVIDER_UNSUPPORTED".into());
        }
        let prompt = request.prompt.trim().to_owned();
        if prompt.is_empty() {
            return Err("PROMPT_REQUIRED".into());
        }
        if prompt.len() > MAX_PROMPT_BYTES {
            return Err("PROMPT_TOO_LARGE".into());
        }
        let execution_mode =
            model::resolve_execution_mode(&request.provider, request.execution_mode.as_deref())?;
        let tmux_tag = request
            .tmux_tag
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        if tmux_tag.is_some() && execution_mode != model::MODE_TMUX {
            return Err("TMUX_TAG_REQUIRES_TMUX_MODE".into());
        }
        if let Some(tag) = tmux_tag.as_deref() {
            tmux::validate_tag(tag)?;
        }
        let workspace = model::normalize_workspace(&request.workspace)?;
        let workspace = workspace.to_string_lossy().into_owned();
        let project = request
            .project
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| model::project_name(Path::new(&workspace)));
        let title = request
            .title
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| model::default_title(&prompt));
        let model = request
            .model
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        let parent = match request.parent_task_id.as_deref() {
            Some(reference) => Some(
                self.get_task(reference)?
                    .ok_or_else(|| "PARENT_TASK_NOT_FOUND".to_owned())?,
            ),
            None => None,
        };
        let effective_prompt = model::compose_prompt(&prompt, parent.as_ref());
        let task_ref = model::new_task_ref()?;
        let tmux_session = (execution_mode == model::MODE_TMUX)
            .then(|| tmux::session_name(&task_ref, tmux_tag.as_deref()))
            .transpose()?;
        let now = model::now();

        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let inserted = transaction.execute(
            &format!(
                "INSERT INTO tasks ({TASK_COLUMNS}) VALUES (?1,?2,?3,?4,'p620',?5,?6,?7,?8,'QUEUED',\
                 'SUBMITTED',NULL,0,0,?9,?9,NULL,?9,NULL,NULL,NULL,NULL,NULL,NULL,?10,?11,?12,?13)"
            ),
            params![
                task_ref,
                workspace,
                project,
                title,
                request.provider,
                model,
                prompt,
                effective_prompt,
                now,
                request.parent_task_id,
                tmux_session,
                tmux_tag,
                execution_mode,
            ],
        );
        if let Err(error) = inserted {
            return Err(store_write_error(error, "TMUX_SESSION_CONFLICT"));
        }
        insert_event(
            &transaction,
            &task_ref,
            None,
            "task.queued",
            "unknown",
            Some(&now),
            &json!({
                "provider": request.provider,
                "workspace": workspace,
                "parent_task_id": request.parent_task_id,
                "execution_mode": execution_mode,
                "tmux_session": tmux_session,
            }),
        )?;
        db(transaction.commit())?;
        drop(connection);
        self.get_task(&task_ref)?.ok_or_else(|| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn get_task(&self, task_ref: &str) -> Result<Option<TaskRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!("SELECT {TASK_COLUMNS} FROM tasks WHERE task_ref = ?1"),
                params![task_ref],
                model::task_from_row,
            )
            .optional())
    }

    pub fn latest_execution(&self, task_ref: &str) -> Result<Option<ExecutionRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!(
                    "SELECT {EXEC_COLUMNS} FROM executions WHERE task_ref = ?1 \
                     ORDER BY attempt DESC LIMIT 1"
                ),
                params![task_ref],
                model::execution_from_row,
            )
            .optional())
    }

    /// Exact execution lookup used by the activity projection. A stale
    /// execution reference must not read another task's events.
    pub fn execution_for_task(
        &self,
        task_ref: &str,
        execution_ref: &str,
    ) -> Result<Option<ExecutionRow>> {
        let connection = self.lock()?;
        db(connection
            .query_row(
                &format!(
                    "SELECT {EXEC_COLUMNS} FROM executions \
                     WHERE task_ref = ?1 AND execution_ref = ?2"
                ),
                params![task_ref, execution_ref],
                model::execution_from_row,
            )
            .optional())
    }

    /// Newer activity events for an exact execution, oldest first.
    pub fn activity_after(
        &self,
        task_ref: &str,
        execution_ref: &str,
        after_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, 40);
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM events \
             WHERE task_ref = ?1 AND execution_ref = ?2 AND seq > ?3 \
             ORDER BY seq ASC LIMIT ?4"
        )))?;
        let rows = db(statement.query_map(
            params![task_ref, execution_ref, after_seq, (limit + 1) as i64],
            model::event_from_row,
        ))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let has_more = events.len() > limit;
        events.truncate(limit);
        Ok((events, has_more))
    }

    /// Older activity events for an exact execution, oldest first.
    pub fn activity_before(
        &self,
        task_ref: &str,
        execution_ref: &str,
        before_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, 40);
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM events \
             WHERE task_ref = ?1 AND execution_ref = ?2 AND seq < ?3 \
             ORDER BY seq DESC LIMIT ?4"
        )))?;
        let rows = db(statement.query_map(
            params![task_ref, execution_ref, before_seq, (limit + 1) as i64],
            model::event_from_row,
        ))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let has_more = events.len() > limit;
        events.truncate(limit);
        events.reverse();
        Ok((events, has_more))
    }

    /// Newest activity events for an exact execution, oldest first.
    pub fn activity_latest(
        &self,
        task_ref: &str,
        execution_ref: &str,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, 40);
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM events \
             WHERE task_ref = ?1 AND execution_ref = ?2 \
             ORDER BY seq DESC LIMIT ?3"
        )))?;
        let rows = db(statement.query_map(
            params![task_ref, execution_ref, (limit + 1) as i64],
            model::event_from_row,
        ))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let has_more = events.len() > limit;
        events.truncate(limit);
        events.reverse();
        Ok((events, has_more))
    }

    pub fn list_queued(&self, limit: usize) -> Result<Vec<TaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks WHERE state = 'QUEUED' \
             ORDER BY priority DESC, created_at ASC, rowid ASC LIMIT ?1"
        )))?;
        let rows = db(statement.query_map(params![limit as i64], model::task_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn list_tasks(&self, kind: &str, limit: usize, offset: usize) -> Result<Vec<TaskRow>> {
        let filter = match kind {
            "active" => "state IN ('QUEUED','RUNNING')",
            "recent" => "state IN ('COMPLETED','FAILED','CANCELLED')",
            _ => "1 = 1",
        };
        let limit = limit.clamp(1, 200) as i64;
        let offset = offset as i64;
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {TASK_COLUMNS} FROM tasks WHERE {filter} \
             ORDER BY created_at DESC, task_ref DESC LIMIT ?1 OFFSET ?2"
        )))?;
        let rows = db(statement.query_map(params![limit, offset], model::task_from_row))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn count_running(&self) -> Result<usize> {
        let connection = self.lock()?;
        let count: i64 = db(connection.query_row(
            "SELECT COUNT(*) FROM tasks WHERE state = 'RUNNING'",
            [],
            |row| row.get(0),
        ))?;
        Ok(count as usize)
    }

    pub fn running_workspaces(&self) -> Result<HashSet<String>> {
        let connection = self.lock()?;
        let mut statement =
            db(connection.prepare("SELECT DISTINCT workspace FROM tasks WHERE state = 'RUNNING'"))?;
        let rows = db(statement.query_map([], |row| row.get::<_, String>(0)))?;
        let workspaces = rows
            .collect::<rusqlite::Result<HashSet<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        Ok(workspaces)
    }

    /// Atomically move one QUEUED task to RUNNING and create its execution.
    pub fn claim(&self, task_ref: &str, execution_ref: &str) -> Result<bool> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let changed = db(transaction.execute(
            "UPDATE tasks SET state = 'RUNNING', stage = 'STARTING', updated_at = ?1, \
             last_progress_at = ?1 WHERE task_ref = ?2 AND state = 'QUEUED'",
            params![now, task_ref],
        ))?;
        if changed == 0 {
            db(transaction.rollback())?;
            return Ok(false);
        }
        db(transaction.execute(
            "INSERT INTO executions (execution_ref, task_ref, attempt, provider, \
             connection_generation, state, started_at, execution_mode, tmux_session) \
             SELECT ?1, task_ref, 1, provider, 1, 'STARTING', ?2, execution_mode, tmux_session \
             FROM tasks WHERE task_ref = ?3",
            params![execution_ref, now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            "task.started",
            "unknown",
            Some(&now),
            &json!({}),
        )?;
        db(transaction.commit())?;
        Ok(true)
    }

    pub fn mark_execution_running(
        &self,
        task_ref: &str,
        execution_ref: &str,
        handle: &str,
        generation: u64,
    ) -> Result<()> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = 'RUNNING', provider_handle = ?1, \
             connection_generation = ?2, started_at = COALESCE(started_at, ?3) \
             WHERE execution_ref = ?4",
            params![handle, generation as i64, now, execution_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', started_at = COALESCE(started_at, ?1), \
             last_progress_at = ?1, updated_at = ?1, queue_reason = NULL WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            "execution.started",
            "unknown",
            Some(&now),
            &json!({"provider_handle": handle, "connection_generation": generation}),
        )?;
        db(transaction.commit())
    }

    /// Record the tmux pane that now owns a claimed execution. tmux mode
    /// reuses `executions.pid` / `executions.exit_code` for the pane pid and
    /// pane dead status; stdio executions leave them NULL.
    pub fn mark_tmux_running(
        &self,
        task_ref: &str,
        execution_ref: &str,
        session: &str,
        pane: Option<&str>,
        pane_pid: Option<i64>,
    ) -> Result<()> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = 'RUNNING', provider_handle = ?1, \
             tmux_session = ?1, tmux_pane = ?2, pid = ?3, \
             started_at = COALESCE(started_at, ?4) WHERE execution_ref = ?5",
            params![session, pane, pane_pid, now, execution_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET stage = 'RUNNING', started_at = COALESCE(started_at, ?1), \
             last_progress_at = ?1, updated_at = ?1, queue_reason = NULL WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            "provider.tmux.started",
            "exact",
            Some(&now),
            &json!({
                "source": "tmux",
                "tmux_session": session,
                "tmux_pane": pane,
                "pane_pid": pane_pid,
            }),
        )?;
        db(transaction.commit())
    }

    /// Replace the execution handle with the provider's own conversation id
    /// once `agy` reports it through `SessionStart`. The tmux session stays in
    /// `tasks.tmux_session` / `executions.tmux_session`.
    pub fn set_provider_handle(&self, execution_ref: &str, handle: &str) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE executions SET provider_handle = ?1 WHERE execution_ref = ?2",
            params![handle, execution_ref],
        ))?;
        Ok(())
    }

    /// Persist a pane exit that happened before the provider end-of-turn.
    pub fn record_pane_dead(
        &self,
        task_ref: &str,
        execution_ref: &str,
        exit_code: Option<i64>,
        signal: Option<&str>,
    ) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE executions SET exit_code = ?1, error_code = 'PROVIDER_EXITED_EARLY' \
             WHERE execution_ref = ?2",
            params![exit_code, execution_ref],
        ))?;
        drop(connection);
        self.append_event(
            task_ref,
            Some(execution_ref),
            "provider.tmux.pane_dead",
            "exact",
            None,
            &json!({
                "source": "tmux",
                "pane_dead_status": exit_code,
                "pane_dead_signal": signal,
            }),
        )?;
        Ok(())
    }

    /// Fail a still-QUEUED task that could not be prepared for execution.
    pub fn fail_queued(&self, task_ref: &str, code: &str) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET state = 'FAILED', stage = 'FAILED', completed_at = ?1, \
             updated_at = ?1, last_progress_at = ?1, error_code = ?2, \
             result_status = 'FAILED', queue_reason = NULL \
             WHERE task_ref = ?3 AND state = 'QUEUED'",
            params![now, code, task_ref],
        ))?;
        Ok(())
    }

    /// tmux sessions owned by tasks, for the reaper's retention policy.
    pub fn tmux_tasks(&self) -> Result<Vec<TmuxTaskRow>> {
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(
            "SELECT task_ref, tmux_session, state, created_at, completed_at \
             FROM tasks WHERE tmux_session IS NOT NULL",
        ))?;
        let rows = db(statement.query_map([], |row| {
            Ok(TmuxTaskRow {
                task_ref: row.get(0)?,
                tmux_session: row.get(1)?,
                state: row.get(2)?,
                created_at: row.get(3)?,
                completed_at: row.get(4)?,
            })
        }))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".into())
    }

    pub fn touch(&self, task_ref: &str) -> Result<()> {
        let now = model::now();
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET last_progress_at = ?1, updated_at = ?1 WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        Ok(())
    }

    pub fn finish(
        &self,
        task_ref: &str,
        execution_ref: &str,
        finish: Finish,
    ) -> Result<()> {
        let now = model::now();
        let retry = i64::from(finish.state == model::TASK_FAILED);
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        db(transaction.execute(
            "UPDATE executions SET state = ?1, completed_at = ?2, error_code = ?3 \
             WHERE execution_ref = ?4",
            params![finish.state, now, finish.error_code, execution_ref],
        ))?;
        db(transaction.execute(
            "UPDATE tasks SET state = ?1, stage = ?1, completed_at = ?2, updated_at = ?2, \
             last_progress_at = ?2, result_status = ?3, result_text = ?4, error_code = ?5, \
             error_message = ?6, retry_required = ?7, queue_reason = NULL WHERE task_ref = ?8",
            params![
                finish.state,
                now,
                finish.result_status,
                finish.result_text,
                finish.error_code,
                finish.error_message,
                retry,
                task_ref,
            ],
        ))?;
        let kind = match finish.state {
            model::TASK_COMPLETED => "task.completed",
            model::TASK_CANCELLED => "task.cancelled",
            _ => "task.failed",
        };
        insert_event(
            &transaction,
            task_ref,
            Some(execution_ref),
            kind,
            "unknown",
            Some(&now),
            &json!({
                "state": finish.state,
                "result_status": finish.result_status,
                "error_code": finish.error_code,
            }),
        )?;
        db(transaction.commit())
    }

    pub fn append_event(
        &self,
        task_ref: &str,
        execution_ref: Option<&str>,
        kind: &str,
        correlation: &str,
        occurred_at: Option<&str>,
        payload: &Value,
    ) -> Result<i64> {
        let connection = self.lock()?;
        let seq = insert_event(
            &connection,
            task_ref,
            execution_ref,
            kind,
            correlation,
            occurred_at,
            payload,
        )?;
        Ok(seq)
    }

    pub fn events_after(
        &self,
        task_ref: &str,
        after_seq: i64,
        limit: usize,
    ) -> Result<(Vec<EventRow>, bool)> {
        let limit = limit.clamp(1, 500);
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 AND seq > ?2 \
             ORDER BY seq ASC LIMIT ?3"
        )))?;
        let rows = db(statement.query_map(
            params![task_ref, after_seq, (limit + 1) as i64],
            model::event_from_row,
        ))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        let has_more = events.len() > limit;
        events.truncate(limit);
        Ok((events, has_more))
    }

    pub fn recent_events(&self, task_ref: &str, limit: usize) -> Result<Vec<EventRow>> {
        let limit = limit.clamp(1, 200) as i64;
        let connection = self.lock()?;
        let mut statement = db(connection.prepare(&format!(
            "SELECT {EVENT_COLUMNS} FROM events WHERE task_ref = ?1 \
             ORDER BY seq DESC LIMIT ?2"
        )))?;
        let rows = db(statement.query_map(params![task_ref, limit], model::event_from_row))?;
        let mut events = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        events.reverse();
        Ok(events)
    }

    pub fn is_cancel_requested(&self, task_ref: &str) -> Result<bool> {
        let connection = self.lock()?;
        let value: Option<Option<String>> = db(connection
            .query_row(
                "SELECT cancel_requested_at FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?;
        Ok(matches!(value, Some(Some(_))))
    }

    pub fn request_cancel(&self, task_ref: &str) -> Result<CancelOutcome> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let state: Option<String> = db(transaction
            .query_row(
                "SELECT state FROM tasks WHERE task_ref = ?1",
                params![task_ref],
                |row| row.get(0),
            )
            .optional())?;
        let Some(state) = state else {
            db(transaction.rollback())?;
            return Err("TASK_NOT_FOUND".into());
        };
        if model::terminal(&state) {
            db(transaction.commit())?;
            return Ok(CancelOutcome::Terminal);
        }
        if state == model::TASK_QUEUED {
            db(transaction.execute(
                "UPDATE tasks SET state = 'CANCELLED', stage = 'CANCELLED', completed_at = ?1, \
                 updated_at = ?1, last_progress_at = ?1, result_status = 'CANCELLED', \
                 queue_reason = NULL WHERE task_ref = ?2 AND state = 'QUEUED'",
                params![now, task_ref],
            ))?;
            insert_event(
                &transaction,
                task_ref,
                None,
                "task.cancelled",
                "exact",
                Some(&now),
                &json!({"reason": "CANCELLED_WHILE_QUEUED"}),
            )?;
            db(transaction.commit())?;
            return Ok(CancelOutcome::Cancelled);
        }
        db(transaction.execute(
            "UPDATE tasks SET cancel_requested_at = COALESCE(cancel_requested_at, ?1), \
             updated_at = ?1 WHERE task_ref = ?2",
            params![now, task_ref],
        ))?;
        insert_event(
            &transaction,
            task_ref,
            None,
            "engine.cancel.requested",
            "exact",
            Some(&now),
            &json!({}),
        )?;
        db(transaction.commit())?;
        Ok(CancelOutcome::Requested)
    }

    pub fn update_queue_reason(&self, task_ref: &str, reason: Option<&str>) -> Result<()> {
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET queue_reason = ?1 WHERE task_ref = ?2 AND state = 'QUEUED'",
            params![reason, task_ref],
        ))?;
        Ok(())
    }

    /// Recompute the effective prompt from the parent's latest result at start.
    pub fn refresh_effective_prompt(&self, task_ref: &str) -> Result<String> {
        let task = self
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let Some(parent_ref) = task.parent_task_id.as_deref() else {
            return Ok(task.effective_prompt);
        };
        let parent = self.get_task(parent_ref)?;
        let effective = model::compose_prompt(&task.prompt, parent.as_ref());
        let connection = self.lock()?;
        db(connection.execute(
            "UPDATE tasks SET effective_prompt = ?1 WHERE task_ref = ?2",
            params![effective, task_ref],
        ))?;
        Ok(effective)
    }

    /// Fail tasks/executions left RUNNING by a previous engine process.
    pub fn recover_interrupted(&self) -> Result<usize> {
        let now = model::now();
        let mut connection = self.lock()?;
        let transaction = db(connection.transaction_with_behavior(TransactionBehavior::Immediate))?;
        let mut statement = db(transaction.prepare(
            "SELECT task_ref, execution_ref FROM executions WHERE state IN ('STARTING','RUNNING')",
        ))?;
        let rows = db(statement.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        }))?;
        let interrupted = rows
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(|_| "ENGINE_STORE_UNAVAILABLE".to_string())?;
        drop(statement);
        for (task_ref, execution_ref) in &interrupted {
            db(transaction.execute(
                "UPDATE executions SET state = 'FAILED', completed_at = ?1, \
                 error_code = 'ENGINE_RESTARTED' WHERE execution_ref = ?2",
                params![now, execution_ref],
            ))?;
            db(transaction.execute(
                "UPDATE tasks SET state = 'FAILED', stage = 'FAILED', completed_at = ?1, \
                 updated_at = ?1, last_progress_at = ?1, error_code = 'ENGINE_RESTARTED', \
                 retry_required = 1, queue_reason = NULL WHERE task_ref = ?2",
                params![now, task_ref],
            ))?;
            insert_event(
                &transaction,
                task_ref,
                Some(execution_ref),
                "engine.recovered",
                "unknown",
                Some(&now),
                &json!({"error_code": "ENGINE_RESTARTED"}),
            )?;
        }
        db(transaction.commit())?;
        Ok(interrupted.len())
    }
}

fn insert_event(
    connection: &Connection,
    task_ref: &str,
    execution_ref: Option<&str>,
    kind: &str,
    correlation: &str,
    occurred_at: Option<&str>,
    payload: &Value,
) -> Result<i64> {
    let (encoded, bytes) = model::bounded_payload(payload, EVENT_PAYLOAD_LIMIT);
    let recorded_at = model::now();
    db(connection.execute(
        "INSERT INTO events (task_ref, execution_ref, kind, correlation, occurred_at, \
         recorded_at, payload, payload_bytes) VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
        params![
            task_ref,
            execution_ref,
            kind,
            correlation,
            occurred_at,
            recorded_at,
            encoded,
            bytes,
        ],
    ))?;
    Ok(connection.last_insert_rowid())
}
