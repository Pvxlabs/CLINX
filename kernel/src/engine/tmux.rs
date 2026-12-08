//! tmux lifecycle for the native interactive `claude` PTY.
//!
//! Every target is addressed with tmux's exact-match form `=<name>:` so a
//! session named `loop-abc` can never resolve to `loop-abc-2`. Sessions are
//! pre-created at submit time so a client can attach before execution starts;
//! the scheduler replaces the placeholder pane with `respawn-pane -k`.
//!
//! The reaper only ever considers `loop-*` sessions and honours `@loop_keep=1`.

use crate::engine::{EngineConfig, Result, model, store::Store};
use regex::Regex;
use serde_json::json;
use std::{
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

pub const SESSION_PREFIX: &str = "loop-";
pub const OWNER: &str = "loop-engine";
pub const OPT_TASK_REF: &str = "@loop_task_ref";
pub const OPT_OWNER: &str = "@loop_owner";
pub const OPT_CREATED_AT: &str = "@loop_created_at";
pub const OPT_KEEP: &str = "@loop_keep";

const TAG_PATTERN: &str = r"^[a-z][a-z0-9-]{1,31}$";

/// Validate a user supplied tag. Rejects `default`, non-lowercase forms and
/// every character tmux treats as a target separator.
pub fn validate_tag(tag: &str) -> Result<()> {
    let pattern = Regex::new(TAG_PATTERN).expect("static tmux tag expression");
    if !pattern.is_match(tag)
        || tag == "default"
        || tag.bytes().all(|byte| byte.is_ascii_digit())
        || tag.contains([':', '.', '/', ' '])
    {
        return Err("TMUX_TAG_INVALID".into());
    }
    Ok(())
}

/// `loop-<first 12 hex chars of the task ref>` or `loop-<tag>`.
pub fn session_name(task_ref: &str, tag: Option<&str>) -> Result<String> {
    if let Some(tag) = tag {
        validate_tag(tag)?;
        return Ok(format!("{SESSION_PREFIX}{tag}"));
    }
    let hex = task_ref
        .strip_prefix("tsk_")
        .unwrap_or(task_ref)
        .chars()
        .take_while(|character| character.is_ascii_hexdigit())
        .take(12)
        .collect::<String>();
    if hex.len() != 12 {
        return Err("TMUX_SESSION_NAME_INVALID".into());
    }
    Ok(format!("{SESSION_PREFIX}{hex}"))
}

/// tmux target with exact session matching and a pane qualifier.
pub fn target(name: &str) -> String {
    format!("={name}:")
}

pub fn available(bin: &str) -> bool {
    Command::new(bin)
        .arg("-V")
        .stdin(Stdio::null())
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

fn run(bin: &str, args: &[String]) -> Result<Output> {
    Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|_| "TMUX_UNAVAILABLE".to_string())
}

fn checked(bin: &str, args: &[String]) -> Result<Output> {
    let output = run(bin, args)?;
    if !output.status.success() {
        return Err(format!(
            "TMUX_COMMAND_FAILED:{}:{}",
            args.first().map(String::as_str).unwrap_or(""),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(output)
}

/// True when the exact session exists. Exit status 1 is "no such session" or
/// "no server running" and is not an error.
pub fn has_session(bin: &str, name: &str) -> Result<bool> {
    let args = vec!["has-session".into(), "-t".into(), target(name)];
    let output = run(bin, &args)?;
    if output.status.success() {
        return Ok(true);
    }
    match output.status.code() {
        Some(1) => Ok(false),
        _ => Err("TMUX_UNAVAILABLE".into()),
    }
}

fn env_args(env: &[(String, String)]) -> Vec<String> {
    let mut args = Vec::with_capacity(env.len() * 2);
    for (key, value) in env {
        args.push("-e".into());
        args.push(format!("{key}={value}"));
    }
    args
}

pub fn set_option(bin: &str, name: &str, key: &str, value: &str) -> Result<()> {
    checked(
        bin,
        &[
            "set-option".into(),
            "-t".into(),
            target(name),
            key.into(),
            value.into(),
        ],
    )?;
    Ok(())
}

/// Set a pane-scoped option (for example the CANCELLED banner state).
pub fn set_pane_option(bin: &str, name: &str, key: &str, value: &str) -> Result<()> {
    checked(
        bin,
        &[
            "set-option".into(),
            "-p".into(),
            "-t".into(),
            target(name),
            key.into(),
            value.into(),
        ],
    )?;
    Ok(())
}

pub fn show_option(bin: &str, name: &str, key: &str) -> Result<Option<String>> {
    let output = checked(
        bin,
        &[
            "show-options".into(),
            "-t".into(),
            target(name),
            "-v".into(),
            key.into(),
        ],
    )?;
    let value = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    Ok((!value.is_empty()).then_some(value))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placeholder {
    Created,
    Existing,
}

/// Idempotently create the placeholder session for one task.
///
/// An existing session owned by the same task ref is success; a session owned
/// by anything else is a conflict.
pub fn ensure_placeholder(
    bin: &str,
    name: &str,
    task_ref: &str,
    env: &[(String, String)],
) -> Result<Placeholder> {
    if has_session(bin, name)? {
        let owner = show_option(bin, name, OPT_TASK_REF)?;
        if owner.as_deref() != Some(task_ref) {
            return Err("TMUX_SESSION_CONFLICT".into());
        }
        // Re-apply on an existing owned session so a session created by an
        // older engine (or an operator) still gains wheel scrolling.
        apply_scroll_options(bin, name)?;
        return Ok(Placeholder::Existing);
    }
    let mut args = vec!["new-session".into(), "-d".into(), "-s".into(), name.into()];
    args.extend(["-x".into(), "220".into(), "-y".into(), "50".into()]);
    args.extend(env_args(env));
    checked(bin, &args)?;
    set_option(bin, name, "remain-on-exit", "on")?;
    set_option(bin, name, OPT_TASK_REF, task_ref)?;
    set_option(bin, name, OPT_OWNER, OWNER)?;
    set_option(bin, name, OPT_CREATED_AT, &model::now())?;
    set_option(bin, name, OPT_KEEP, "0")?;
    apply_scroll_options(bin, name)?;
    Ok(Placeholder::Created)
}

/// Mouse-wheel scrolling inside `loop-*` sessions.
///
/// The observed root cause of "agy cannot scroll in tmux": the global default
/// is `mouse off` (no `~/.tmux.conf` on this host), while `agy` neither enables
/// mouse reporting (`#{mouse_any_flag}=0`) nor keeps the alternate screen on
/// (`#{alternate_on}=0`) in its main view. With mouse off tmux ignores the
/// wheel completely, so the pane never enters copy-mode. Enabling the session
/// option makes tmux's default `WheelUpPane` binding enter copy-mode for a pane
/// that does not report mouse; panes that do report mouse (`claude`) still get
/// the wheel forwarded by the same binding.
pub fn apply_scroll_options(bin: &str, name: &str) -> Result<()> {
    set_option(bin, name, "mouse", "on")
}

/// Replace the placeholder shell with the provider process.
pub fn respawn(
    bin: &str,
    name: &str,
    workspace: &Path,
    argv: &[String],
    env: &[(String, String)],
) -> Result<()> {
    if argv.is_empty() {
        return Err("TMUX_ARGV_EMPTY".into());
    }
    let mut args = vec![
        "respawn-pane".into(),
        "-k".into(),
        "-t".into(),
        target(name),
        "-c".into(),
        workspace.to_string_lossy().into_owned(),
    ];
    args.extend(env_args(env));
    args.push("--".into());
    args.extend(argv.iter().cloned());
    checked(bin, &args)?;
    Ok(())
}

#[derive(Clone, Debug, Default)]
pub struct PaneState {
    pub pane_id: Option<String>,
    pub pane_pid: Option<i64>,
    pub pane_dead: bool,
    pub pane_dead_status: Option<i64>,
    pub pane_dead_signal: Option<String>,
    pub current_command: Option<String>,
    pub attached_clients: u64,
}

const PANE_FORMAT: &str = "#{pane_id}\t#{pane_pid}\t#{pane_dead}\t#{pane_dead_status}\t\
                           #{pane_dead_signal}\t#{pane_current_command}\t#{session_attached}";

pub fn pane_state(bin: &str, name: &str) -> Result<PaneState> {
    let output = checked(
        bin,
        &[
            "list-panes".into(),
            "-t".into(),
            target(name),
            "-F".into(),
            PANE_FORMAT.into(),
        ],
    )?;
    let line = String::from_utf8_lossy(&output.stdout)
        .lines()
        .next()
        .unwrap_or("")
        .to_owned();
    let fields = line.split('\t').collect::<Vec<_>>();
    let field = |index: usize| fields.get(index).copied().unwrap_or("").trim();
    Ok(PaneState {
        pane_id: (!field(0).is_empty()).then(|| field(0).to_owned()),
        pane_pid: field(1).parse().ok(),
        pane_dead: field(2) == "1",
        pane_dead_status: field(3).parse().ok(),
        pane_dead_signal: (!field(4).is_empty()).then(|| field(4).to_owned()),
        current_command: (!field(5).is_empty()).then(|| field(5).to_owned()),
        attached_clients: field(6).parse().unwrap_or(0),
    })
}

pub fn capture(bin: &str, name: &str) -> Result<String> {
    capture_lines(bin, name, 80)
}

/// Capture the pane scrollback starting `lines` rows before the visible top.
/// `lines` is clamped by the caller; the argument is always formatted as an
/// integer so a task ref can never become a tmux format string.
pub fn capture_lines(bin: &str, name: &str, lines: usize) -> Result<String> {
    let output = checked(
        bin,
        &[
            "capture-pane".into(),
            "-p".into(),
            "-t".into(),
            target(name),
            "-S".into(),
            format!("-{}", lines.clamp(1, 200)),
        ],
    )?;
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Evidence-friendly tail of the visible pane: the last `max_lines` non-empty
/// lines of `capture-pane -p -S -30`, bounded to `max_bytes` at a UTF-8
/// boundary. A dead pane still exposes its final screen with `remain-on-exit`.
pub fn capture_tail(bin: &str, name: &str, max_lines: usize, max_bytes: usize) -> String {
    let output = match checked(
        bin,
        &[
            "capture-pane".into(),
            "-p".into(),
            "-t".into(),
            target(name),
            "-S".into(),
            "-30".into(),
        ],
    ) {
        Ok(output) => output,
        Err(_) => return String::new(),
    };
    tail_text(
        &String::from_utf8_lossy(&output.stdout),
        max_lines,
        max_bytes,
    )
}

fn tail_text(screen: &str, max_lines: usize, max_bytes: usize) -> String {
    let lines = screen
        .lines()
        .map(str::trim_end)
        .filter(|line| !line.trim().is_empty())
        .collect::<Vec<_>>();
    let start = lines.len().saturating_sub(max_lines);
    truncate_utf8(lines[start..].join("\n"), max_bytes)
}

fn truncate_utf8(text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

pub fn send_key(bin: &str, name: &str, key: &str) -> Result<()> {
    checked(
        bin,
        &["send-keys".into(), "-t".into(), target(name), key.into()],
    )?;
    Ok(())
}

pub fn send_enter(bin: &str, name: &str) -> Result<()> {
    send_key(bin, name, "Enter")
}

pub fn send_escape(bin: &str, name: &str) -> Result<()> {
    send_key(bin, name, "Escape")
}

pub fn send_down(bin: &str, name: &str) -> Result<()> {
    send_key(bin, name, "Down")
}

pub fn kill_pane(bin: &str, name: &str) -> Result<()> {
    checked(bin, &["kill-pane".into(), "-t".into(), target(name)])?;
    Ok(())
}

pub fn kill_session(bin: &str, name: &str) -> Result<()> {
    checked(bin, &["kill-session".into(), "-t".into(), target(name)])?;
    Ok(())
}

pub fn load_buffer(bin: &str, buffer: &str, path: &Path) -> Result<()> {
    checked(
        bin,
        &[
            "load-buffer".into(),
            "-b".into(),
            buffer.into(),
            path.to_string_lossy().into_owned(),
        ],
    )?;
    Ok(())
}

pub fn paste_buffer(bin: &str, buffer: &str, name: &str) -> Result<()> {
    checked(
        bin,
        &[
            "paste-buffer".into(),
            "-p".into(),
            "-d".into(),
            "-b".into(),
            buffer.into(),
            "-t".into(),
            target(name),
        ],
    )?;
    Ok(())
}

/// Write the initial prompt 0600 inside a 0700 directory.
pub fn write_prompt(dir: &Path, task_ref: &str, prompt: &str) -> Result<PathBuf> {
    write_secure_text(dir, &format!("{task_ref}.prompt"), prompt)
}

/// Write an operator response for `loop_send_input` next to the prompt files,
/// 0600 inside a 0700 directory. It uses a distinct suffix so the submitted
/// prompt evidence is never overwritten.
pub fn write_input(dir: &Path, task_ref: &str, input: &str) -> Result<PathBuf> {
    write_secure_text(dir, &format!("{task_ref}.input"), input)
}

fn write_secure_text(dir: &Path, name: &str, text: &str) -> Result<PathBuf> {
    std::fs::create_dir_all(dir).map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    let path = dir.join(name);
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    file.write_all(text.as_bytes())
        .map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    Ok(path)
}

/// Inject a prepared prompt file into the pane after the TUI is ready.
pub fn inject_prompt(bin: &str, name: &str, task_ref: &str, path: &Path) -> Result<()> {
    let buffer = format!("loop-{}", &task_ref[..task_ref.len().min(18)]);
    load_buffer(bin, &buffer, path)?;
    paste_buffer(bin, &buffer, name)?;
    send_enter(bin, name)
}

#[derive(Clone, Debug, Default)]
pub struct SessionInfo {
    pub name: String,
    pub task_ref: Option<String>,
    pub owner: Option<String>,
    pub created_at: Option<String>,
    pub keep: bool,
}

const SESSION_FORMAT: &str = "#{session_name}\t#{@loop_task_ref}\t#{@loop_owner}\t\
                             #{@loop_created_at}\t#{@loop_keep}";

pub fn list_sessions(bin: &str) -> Result<Vec<SessionInfo>> {
    let args = vec!["list-sessions".into(), "-F".into(), SESSION_FORMAT.into()];
    let output = run(bin, &args)?;
    if !output.status.success() {
        match output.status.code() {
            // No server running / no sessions: not an error for the reaper.
            Some(1) => return Ok(Vec::new()),
            _ => return Err("TMUX_UNAVAILABLE".into()),
        }
    }
    let sessions = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            let fields = line.split('\t').collect::<Vec<_>>();
            let field = |index: usize| fields.get(index).copied().unwrap_or("").trim();
            SessionInfo {
                name: field(0).to_owned(),
                task_ref: (!field(1).is_empty()).then(|| field(1).to_owned()),
                owner: (!field(2).is_empty()).then(|| field(2).to_owned()),
                created_at: (!field(3).is_empty()).then(|| field(3).to_owned()),
                keep: field(4) == "1",
            }
        })
        .collect();
    Ok(sessions)
}

fn epoch(value: &str) -> Option<u64> {
    chrono::DateTime::parse_from_rfc3339(value)
        .ok()
        .and_then(|time| u64::try_from(time.timestamp()).ok())
}

fn pool_age(created_at: Option<&str>, now: u64) -> Option<u64> {
    created_at.and_then(epoch).map(|at| now.saturating_sub(at))
}

/// Pure retention decision, kept separate so the policy is testable without a
/// live tmux server. Only `loop-*` names can ever be returned.
pub fn plan(
    sessions: &[SessionInfo],
    tasks: &[crate::engine::store::TmuxTaskRow],
    now: u64,
    keep_s: u64,
    orphan_keep_s: u64,
) -> Vec<String> {
    let mut kills = Vec::new();
    for session in sessions {
        if !session.name.starts_with(SESSION_PREFIX) || session.keep {
            continue;
        }
        // A follow-up task can share its parent's session name, so retention
        // must consider every task that references it. The session is only
        // reaped once none of them is still active.
        let owners = tasks.iter().filter(|task| {
            task.tmux_session == session.name
                || session.task_ref.as_deref() == Some(task.task_ref.as_str())
        });
        let mut active = false;
        let mut newest: Option<&str> = None;
        let mut found = false;
        for task in owners {
            found = true;
            if !model::terminal(&task.state) {
                active = true;
                break;
            }
            let at = task
                .completed_at
                .as_deref()
                .or(Some(task.created_at.as_str()));
            if at.is_some_and(|at| newest.is_none_or(|current| at > current)) {
                newest = at;
            }
        }
        if active {
            continue;
        }
        if found {
            if pool_age(newest, now).is_some_and(|age| age >= keep_s) {
                kills.push(session.name.clone());
            }
        } else if pool_age(session.created_at.as_deref(), now)
            .is_some_and(|age| age >= orphan_keep_s)
        {
            kills.push(session.name.clone());
        }
    }
    kills
}

/// Kill nothing when tmux is absent; surface per-session failures as evidence
/// instead of aborting the whole sweep.
pub fn reap(bin: &str, store: &Store, keep_s: u64, orphan_keep_s: u64) -> Result<Vec<String>> {
    if !available(bin) {
        return Ok(Vec::new());
    }
    let sessions = list_sessions(bin)?;
    let tasks = store.tmux_tasks()?;
    let victims = plan(&sessions, &tasks, model::unix_now(), keep_s, orphan_keep_s);
    for name in &victims {
        if let Err(error) = kill_session(bin, name) {
            eprintln!("loop-engine reaper: {name}: {error}");
        }
    }
    Ok(victims)
}

/// Spawn the startup + 60s reaper. Detached: the engine process owns shutdown.
pub fn spawn_reaper(store: Arc<Store>, config: Arc<EngineConfig>, stop: Arc<AtomicBool>) {
    let bin = config.tmux_bin.clone();
    if !available(&bin) {
        return;
    }
    let keep_s = config.tmux_keep_s;
    let orphan_keep_s = config.tmux_orphan_keep_s;
    thread::spawn(move || {
        loop {
            if stop.load(Ordering::Acquire) {
                return;
            }
            if let Err(error) = reap(&bin, &store, keep_s, orphan_keep_s) {
                eprintln!("loop-engine reaper: {error}");
            }
            for _ in 0..600 {
                if stop.load(Ordering::Acquire) {
                    return;
                }
                thread::sleep(Duration::from_millis(100));
            }
        }
    });
}

/// Pre-bound tmux configuration used by the MCP surface. `disabled` keeps
/// tests hermetic and still returns deterministic session names.
#[derive(Clone, Debug)]
pub struct Runtime {
    bin: String,
    enabled: bool,
    env: Vec<(String, String)>,
}

impl Runtime {
    pub fn disabled() -> Self {
        Self {
            bin: "tmux".into(),
            enabled: false,
            env: Vec::new(),
        }
    }

    pub fn from_config(config: &EngineConfig) -> Self {
        Self {
            bin: config.tmux_bin.clone(),
            enabled: available(&config.tmux_bin),
            env: config.tmux_env(),
        }
    }

    pub fn enabled(&self) -> bool {
        self.enabled
    }

    pub fn ensure(&self, task_ref: &str, session: &str) -> Result<bool> {
        if !self.enabled {
            return Ok(false);
        }
        let mut env = self.env.clone();
        env.push(("LOOP_TASK_REF".into(), task_ref.to_owned()));
        env.push(("LOOP_TMUX_SESSION".into(), session.to_owned()));
        ensure_placeholder(&self.bin, session, task_ref, &env)?;
        Ok(true)
    }

    /// Best-effort projection for `loop_get_task`.
    pub fn inspect(&self, session: &str) -> serde_json::Value {
        if !self.enabled {
            return json!({"alive": false, "error": "TMUX_UNAVAILABLE"});
        }
        match has_session(&self.bin, session) {
            Ok(false) => json!({"alive": false, "error": "TMUX_SESSION_NOT_FOUND"}),
            Err(error) => json!({"alive": false, "error": error}),
            Ok(true) => match pane_state(&self.bin, session) {
                Ok(state) => json!({
                    "alive": true,
                    "pane_dead": state.pane_dead,
                    "pane_dead_status": state.pane_dead_status,
                    "pane_dead_signal": state.pane_dead_signal,
                    "pane_pid": state.pane_pid,
                    "current_command": state.current_command,
                    "attached_clients": state.attached_clients,
                    "error": serde_json::Value::Null,
                }),
                Err(error) => json!({"alive": true, "error": error}),
            },
        }
    }

    pub fn kill(&self, session: &str) {
        if self.enabled {
            let _ = kill_session(&self.bin, session);
        }
    }

    /// Read-only pane view for `loop_peek_pane`: the tail of the captured
    /// screen plus the pane command. A dead pane keeps its final screen because
    /// every `loop-*` session sets `remain-on-exit`.
    pub fn capture_pane(&self, session: &str, lines: usize) -> Result<(String, PaneState)> {
        if !self.enabled {
            return Err("TMUX_UNAVAILABLE".into());
        }
        let text = capture_lines(&self.bin, session, lines)?;
        let state = pane_state(&self.bin, session).unwrap_or_default();
        Ok((text, state))
    }

    /// Paste an operator response into a live pane through a 0600 file, then
    /// submit it. Returns the injected byte count. No shell is involved, so
    /// arbitrary text cannot be interpreted as a command.
    pub fn inject_text(
        &self,
        task_ref: &str,
        session: &str,
        dir: &Path,
        text: &str,
    ) -> Result<usize> {
        if !self.enabled {
            return Err("TMUX_UNAVAILABLE".into());
        }
        let path = write_input(dir, task_ref, text)?;
        let digest = model::sha(task_ref.as_bytes());
        let buffer = format!("loop-input-{}", &digest[..12]);
        load_buffer(&self.bin, &buffer, &path)?;
        paste_buffer(&self.bin, &buffer, session)?;
        send_enter(&self.bin, session)?;
        // tmux owns the text now; keep only the audit digest in the store.
        let _ = std::fs::remove_file(&path);
        Ok(text.len())
    }
}

/// Small helper for evidence payloads.
pub fn snapshot_payload(state: &PaneState) -> serde_json::Value {
    json!({
        "pane_id": state.pane_id,
        "pane_pid": state.pane_pid,
        "pane_dead": state.pane_dead,
        "pane_dead_status": state.pane_dead_status,
        "pane_dead_signal": state.pane_dead_signal,
        "current_command": state.current_command,
        "attached_clients": state.attached_clients,
    })
}
