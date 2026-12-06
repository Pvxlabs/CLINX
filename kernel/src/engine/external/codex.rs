//! `codex` CLI session discovery.
//!
//! Only interactive processes are considered. Codex app-server/mcp-server
//! daemons are excluded before any rollout lookup. Identity resolution order:
//! 1. an open descriptor under `~/.codex/sessions/**/rollout-*.jsonl`;
//! 2. `session_meta.cwd` plus the process start time and rollout mtime,
//!    optionally disambiguated by `session_index.jsonl`.
//!
//! `.jsonl.zst` archives are never opened: they belong to finished sessions.
//! The rollout reader is incremental and bounded to 1 MiB per poll.

use super::{
    process::ProcInfo,
    registry::{Candidate, CandidateSource},
    tmux::Pane,
};
use crate::{
    engine::model,
    provider_adapter::{Correlation, NormalizedEvent},
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File},
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

/// A single rollout poll reads at most this much.
pub const MAX_READ_BYTES: u64 = 1_048_576;
/// Turn state is reconstructed from at most this much history before a
/// resumed offset. Bounded so an adopted long rollout cannot stall a scan.
const SEED_BYTES: u64 = 524_288;
const MAX_TEXT: usize = 8_192;

pub fn valid_identity(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() == 36
        && [8usize, 13, 18, 23]
            .iter()
            .all(|index| bytes.get(*index) == Some(&b'-'))
        && bytes
            .iter()
            .enumerate()
            .all(|(index, byte)| [8, 13, 18, 23].contains(&index) || byte.is_ascii_hexdigit())
}

fn basename(cmdline: &[String]) -> &str {
    cmdline
        .first()
        .and_then(|arg| Path::new(arg).file_name())
        .and_then(|name| name.to_str())
        .unwrap_or("")
}

fn daemon_subcommand(cmdline: &[String]) -> bool {
    cmdline.iter().skip(1).any(|argument| {
        matches!(
            argument.as_str(),
            "app-server" | "app_server" | "mcp-server" | "mcp_server"
        ) || argument.contains("app-server")
    })
}

/// Interactive codex CLI, never the app-server/mcp-server daemon.
pub fn looks_like_codex(cmdline: &[String]) -> bool {
    if basename(cmdline) != "codex" {
        // Node wrappers run `node .../codex.js`; the vendor binary is `codex`.
        let wrapper = cmdline.iter().take(3).any(|argument| {
            let path = Path::new(argument);
            path.file_name().and_then(|name| name.to_str()) == Some("codex")
                || argument.contains("/@openai/codex/")
        });
        if !wrapper {
            return false;
        }
    }
    !daemon_subcommand(cmdline)
}

fn engine_owned(process: &ProcInfo) -> bool {
    process
        .environ
        .iter()
        .any(|(key, _)| matches!(key.as_str(), "CLINX_TASK_REF" | "CLINX_TMUX_SESSION"))
}

pub fn sessions_root(home: &Path) -> PathBuf {
    home.join("sessions")
}

/// UUID encoded in `rollout-<timestamp>-<uuid>.jsonl`.
pub fn identity_from_path(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    let stem = name.strip_suffix(".jsonl")?;
    if !stem.starts_with("rollout-") || stem.len() < 36 {
        return None;
    }
    let identity = &stem[stem.len() - 36..];
    valid_identity(identity).then(|| identity.to_ascii_lowercase())
}

#[derive(Clone, Debug, Default)]
pub struct Meta {
    pub id: String,
    pub cwd: Option<PathBuf>,
}

fn read_first_line(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut line = String::new();
    BufReader::new(file)
        .take(256 * 1024)
        .read_line(&mut line)
        .ok()?;
    Some(line.trim_end_matches(['\n', '\r']).to_owned())
}

pub fn read_meta(path: &Path) -> Option<Meta> {
    let line = read_first_line(path)?;
    let record: Value = serde_json::from_str(&line).ok()?;
    if record["type"].as_str() != Some("session_meta") {
        return None;
    }
    let payload = &record["payload"];
    let id = payload["id"]
        .as_str()
        .or_else(|| payload["session_id"].as_str())?;
    if !valid_identity(id) {
        return None;
    }
    Some(Meta {
        id: id.to_ascii_lowercase(),
        cwd: payload["cwd"]
            .as_str()
            .map(PathBuf::from)
            .filter(|path| !path.as_os_str().is_empty()),
    })
}

fn modified_unix(path: &Path) -> u64 {
    fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

fn collect_rollouts(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > 4 {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_rollouts(&path, depth + 1, out);
            continue;
        }
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        // `.jsonl.zst` is a finished archive; it must never be read here.
        if name.starts_with("rollout-")
            && path.extension().and_then(|ext| ext.to_str()) == Some("jsonl")
        {
            out.push(path);
        }
    }
}

pub fn rollout_files(root: &Path) -> Vec<PathBuf> {
    let mut files = Vec::new();
    collect_rollouts(root, 0, &mut files);
    files.sort();
    files
}

/// Exact rollout held open by the process.
fn fd_rollout(process: &ProcInfo, root: &Path) -> Option<PathBuf> {
    let mut matches = process
        .fds
        .iter()
        .filter(|path| path.starts_with(root))
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("rollout-"))
                && path.extension().and_then(|ext| ext.to_str()) == Some("jsonl")
        })
        .cloned()
        .collect::<Vec<_>>();
    matches.sort();
    matches.dedup();
    if matches.len() == 1 {
        matches.pop()
    } else {
        None
    }
}

fn index_ids(home: &Path) -> HashSet<String> {
    let mut ids = HashSet::new();
    let Ok(text) = fs::read_to_string(home.join("session_index.jsonl")) else {
        return ids;
    };
    for line in text.lines() {
        let Ok(record) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if let Some(id) = record["id"].as_str() {
            if valid_identity(id) {
                ids.insert(id.to_ascii_lowercase());
            }
        }
    }
    ids
}

/// `~/dev` is a symlink to `/work/dev`; `/proc/<pid>/cwd` is canonical while
/// `session_meta.cwd` keeps the launch spelling, so compare both forms.
fn same_workspace(left: &Path, right: &Path) -> bool {
    left == right
        || match (fs::canonicalize(left), fs::canonicalize(right)) {
            (Ok(left), Ok(right)) => left == right,
            _ => false,
        }
}

/// `cwd` + process start + mtime convergence. Ambiguity is never guessed.
fn converged_rollout(
    process: &ProcInfo,
    root: &Path,
    index: &HashSet<String>,
) -> Option<(PathBuf, Meta)> {
    if process.cwd.as_os_str().is_empty() {
        return None;
    }
    let earliest = process.started_unix.saturating_sub(2);
    let matches = rollout_files(root)
        .into_iter()
        .filter_map(|path| {
            let meta = read_meta(&path)?;
            (meta
                .cwd
                .as_deref()
                .is_some_and(|cwd| same_workspace(cwd, &process.cwd))
                && modified_unix(&path) >= earliest)
                .then_some((path, meta))
        })
        .collect::<Vec<_>>();
    if matches.len() == 1 {
        return matches.into_iter().next();
    }
    if matches.len() > 1 && !index.is_empty() {
        let mut indexed = matches
            .into_iter()
            .filter(|(_, meta)| index.contains(&meta.id))
            .collect::<Vec<_>>();
        if indexed.len() == 1 {
            return indexed.pop();
        }
    }
    None
}

/// Build candidates from a read-only process/pane snapshot.
pub fn discover(
    processes: &[ProcInfo],
    panes: &[Pane],
    parents: &HashMap<i32, i32>,
    home: &Path,
) -> Vec<Candidate> {
    let root = sessions_root(home);
    let index = index_ids(home);
    let mut candidates = Vec::new();
    for process in processes {
        if !looks_like_codex(&process.cmdline) || engine_owned(process) {
            continue;
        }
        let (path, meta, source) = if let Some(path) = fd_rollout(process, &root) {
            let meta = read_meta(&path).unwrap_or_default();
            (path, meta, CandidateSource::Fd)
        } else {
            match converged_rollout(process, &root, &index) {
                Some((path, meta)) => (path, meta, CandidateSource::Cwd),
                None => continue,
            }
        };
        let identity = if valid_identity(&meta.id) {
            meta.id.clone()
        } else {
            match identity_from_path(&path) {
                Some(identity) => identity,
                None => continue,
            }
        };
        let workspace = meta
            .cwd
            .filter(|path| !path.as_os_str().is_empty())
            .unwrap_or_else(|| process.cwd.clone());
        let workspace = if workspace.as_os_str().is_empty() {
            PathBuf::from("/")
        } else {
            workspace
        };
        let pane = super::tmux::owner_for(process.pid, panes, parents);
        candidates.push(Candidate {
            provider: "codex".into(),
            transcript_path: Some(path),
            session_identity: identity,
            pid: process.pid,
            start_ticks: process.start_ticks,
            boot_id: process.boot_id.clone(),
            started_unix: process.started_unix,
            project: model::project_name(&workspace),
            workspace,
            tmux_session: pane.map(|pane| pane.session.clone()),
            tty: pane
                .map(|pane| pane.tty.clone())
                .filter(|tty| !tty.is_empty())
                .or_else(|| process.tty.clone()),
            cmdline: process.cmdline.clone(),
            source,
        });
    }
    candidates
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Turn {
    Running,
    Idle,
    Cancelled,
}

pub struct Batch {
    pub events: Vec<NormalizedEvent>,
    pub offset: u64,
    pub grew: bool,
    pub last_text: Option<String>,
    pub stage: &'static str,
}

/// Incremental bounded rollout reader plus the turn state machine.
pub struct Tailer {
    path: PathBuf,
    offset: u64,
    turn: Turn,
    last_text: Option<String>,
    receipt: u64,
}

impl Tailer {
    pub fn open(path: &Path, offset: u64) -> Self {
        let mut tailer = Self {
            path: path.to_owned(),
            offset,
            turn: Turn::Running,
            last_text: None,
            receipt: 0,
        };
        if offset > 0 {
            tailer.seed(offset);
        }
        tailer
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn last_text(&self) -> Option<&str> {
        self.last_text.as_deref()
    }

    pub fn stage(&self) -> &'static str {
        match self.turn {
            Turn::Running => "RUNNING",
            Turn::Idle => "IDLE",
            Turn::Cancelled => "CANCELLED",
        }
    }

    fn push(&mut self, events: &mut Vec<NormalizedEvent>, kind: &str, payload: Value) {
        self.receipt += 1;
        events.push(NormalizedEvent {
            receipt_id: format!("codex-{}", self.receipt),
            provider_id: "codex".into(),
            connection_generation: 1,
            kind: kind.into(),
            correlation: Correlation::Exact,
            cursor: Some(format!("stable:codex:{}:{}", self.offset, events.len())),
            terminal_observed: false,
            cancel_observed: self.turn == Turn::Cancelled,
            error: None,
            duplicate: false,
            payload,
        });
    }

    fn seed(&mut self, offset: u64) {
        let start = offset.saturating_sub(SEED_BYTES);
        let Ok(mut file) = File::open(&self.path) else {
            return;
        };
        if file.seek(SeekFrom::Start(start)).is_err() {
            return;
        }
        let mut bytes = Vec::new();
        if file.take(offset - start).read_to_end(&mut bytes).is_err() {
            return;
        }
        let text = String::from_utf8_lossy(&bytes);
        let mut lines = text.split('\n');
        if start > 0 {
            // Drop the partial line created by the seek window.
            lines.next();
        }
        let mut scratch = Vec::new();
        for line in lines {
            if line.trim().is_empty() {
                continue;
            }
            if let Ok(record) = serde_json::from_str::<Value>(line) {
                self.map_record(&record, &mut scratch);
            }
        }
    }

    pub fn poll(&mut self) -> Batch {
        let mut batch = Batch {
            events: Vec::new(),
            offset: self.offset,
            grew: false,
            last_text: self.last_text.clone(),
            stage: self.stage(),
        };
        let Ok(mut file) = File::open(&self.path) else {
            return batch;
        };
        let len = file.metadata().map(|meta| meta.len()).unwrap_or(0);
        if len < self.offset {
            // A replaced rollout starts over.
            self.offset = 0;
            self.turn = Turn::Running;
            self.last_text = None;
        }
        if len == self.offset {
            batch.offset = self.offset;
            batch.stage = self.stage();
            return batch;
        }
        let available = len.saturating_sub(self.offset);
        let budget = available.min(MAX_READ_BYTES);
        if file.seek(SeekFrom::Start(self.offset)).is_err() {
            return batch;
        }
        let mut bytes = Vec::new();
        if file.take(budget).read_to_end(&mut bytes).is_err() {
            return batch;
        }
        let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') else {
            // An oversized line without a newline can never be parsed; skip it
            // rather than wedging the reader. A partial normal line waits.
            if budget == MAX_READ_BYTES && available > budget {
                self.offset += bytes.len() as u64;
                batch.offset = self.offset;
            }
            return batch;
        };
        let complete = &bytes[..=last_newline];
        self.offset += complete.len() as u64;
        let text = String::from_utf8_lossy(complete);
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            let Ok(record) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            self.map_record(&record, &mut batch.events);
        }
        batch.grew = true;
        batch.offset = self.offset;
        batch.last_text = self.last_text.clone();
        batch.stage = self.stage();
        batch
    }

    fn map_record(&mut self, record: &Value, events: &mut Vec<NormalizedEvent>) {
        match record["type"].as_str().unwrap_or("") {
            "session_meta" => {
                let payload = &record["payload"];
                self.push(
                    events,
                    "session.init",
                    json!({
                        "source": "codex",
                        "session_id": payload["id"].as_str().or_else(|| payload["session_id"].as_str()),
                        "cwd": payload["cwd"],
                        "originator": payload["originator"],
                        "cli_version": payload["cli_version"],
                        "model_provider": payload["model_provider"],
                    }),
                );
            }
            "event_msg" => self.map_event(record, events),
            "response_item" => self.map_response_item(record, events),
            _ => {}
        }
    }

    fn map_event(&mut self, record: &Value, events: &mut Vec<NormalizedEvent>) {
        let payload = &record["payload"];
        let timestamp = record["timestamp"].clone();
        match payload["type"].as_str().unwrap_or("") {
            "task_started" => {
                self.turn = Turn::Running;
                self.push(
                    events,
                    "step",
                    json!({
                        "source": "codex",
                        "subtype": "task_started",
                        "turn_id": payload["turn_id"],
                        "timestamp": timestamp,
                    }),
                );
            }
            "task_complete" => {
                self.turn = Turn::Idle;
                let text = bounded(payload["last_agent_message"].as_str().unwrap_or(""));
                if !text.is_empty() {
                    self.last_text = Some(text.clone());
                    self.push(
                        events,
                        "assistant.message",
                        json!({
                            "source": "codex",
                            "subtype": "task_complete",
                            "text": text,
                            "stop_reason": "end_turn",
                            "turn_id": payload["turn_id"],
                        }),
                    );
                } else {
                    self.push(
                        events,
                        "system.event",
                        json!({
                            "source": "codex",
                            "subtype": "task_complete",
                            "turn_id": payload["turn_id"],
                        }),
                    );
                }
            }
            "turn_aborted" => {
                let reason = payload["reason"]
                    .as_str()
                    .or_else(|| payload["error"].as_str())
                    .unwrap_or("")
                    .to_owned();
                self.turn = if cancel_reason(&reason) {
                    Turn::Cancelled
                } else {
                    Turn::Idle
                };
                self.push(
                    events,
                    "interrupted",
                    json!({
                        "source": "codex",
                        "subtype": "turn_aborted",
                        "reason": reason,
                    }),
                );
            }
            "user_message" => {
                let text = bounded(
                    payload["message"]
                        .as_str()
                        .or_else(|| payload["text"].as_str())
                        .unwrap_or(""),
                );
                self.push(
                    events,
                    "user.message",
                    json!({"source": "codex", "type": "text", "text": text}),
                );
            }
            "agent_message" => {
                let text = bounded(
                    payload["message"]
                        .as_str()
                        .or_else(|| payload["text"].as_str())
                        .unwrap_or(""),
                );
                if !text.is_empty() {
                    self.last_text = Some(text.clone());
                    self.push(
                        events,
                        "assistant.message",
                        json!({"source": "codex", "type": "text", "text": text}),
                    );
                }
            }
            "exec_command_begin" => {
                self.push(
                    events,
                    "assistant.tool_use",
                    json!({
                        "source": "codex",
                        "name": "exec_command",
                        "command": bounded(payload["command"].as_str().unwrap_or("")),
                        "call_id": payload["call_id"],
                    }),
                );
            }
            "exec_command_end" => {
                self.push(
                    events,
                    "user.tool_result",
                    json!({
                        "source": "codex",
                        "name": "exec_command",
                        "exit_code": payload["exit_code"],
                        "output": bounded(payload["stdout"].as_str().unwrap_or("")),
                        "call_id": payload["call_id"],
                    }),
                );
            }
            _ => {}
        }
    }

    fn map_response_item(&mut self, record: &Value, events: &mut Vec<NormalizedEvent>) {
        let payload = &record["payload"];
        match payload["type"].as_str().unwrap_or("") {
            "message" => {
                let role = payload["role"].as_str().unwrap_or("");
                if !matches!(role, "assistant" | "user") {
                    return;
                }
                let text = bounded(&content_text(&payload["content"]));
                if text.is_empty() {
                    return;
                }
                if role == "assistant" {
                    self.last_text = Some(text.clone());
                    self.push(
                        events,
                        "assistant.message",
                        json!({"source": "codex", "type": "text", "text": text}),
                    );
                } else {
                    self.push(
                        events,
                        "user.message",
                        json!({"source": "codex", "type": "text", "text": text}),
                    );
                }
            }
            "reasoning" => {
                let mut parts = Vec::new();
                if let Some(summary) = payload["summary"].as_array() {
                    for item in summary {
                        if let Some(text) = item["text"].as_str() {
                            parts.push(text.to_owned());
                        }
                    }
                }
                if let Some(text) = payload["text"].as_str() {
                    parts.push(text.to_owned());
                }
                self.push(
                    events,
                    "assistant.thinking",
                    json!({
                        "source": "codex",
                        "type": "thinking",
                        "thinking": bounded(&parts.join("\n")),
                    }),
                );
            }
            "custom_tool_call" | "function_call" => {
                let input = payload["input"]
                    .as_str()
                    .map(str::to_owned)
                    .or_else(|| payload["arguments"].as_str().map(str::to_owned))
                    .unwrap_or_default();
                self.push(
                    events,
                    "assistant.tool_use",
                    json!({
                        "source": "codex",
                        "id": payload["call_id"],
                        "name": payload["name"],
                        "input": bounded(&input),
                    }),
                );
            }
            "custom_tool_call_output" | "function_call_output" => {
                self.push(
                    events,
                    "user.tool_result",
                    json!({
                        "source": "codex",
                        "tool_use_id": payload["call_id"],
                        "content": bounded(&content_text(&payload["output"])),
                    }),
                );
            }
            "exec_command_begin" => {
                self.push(
                    events,
                    "assistant.tool_use",
                    json!({
                        "source": "codex",
                        "name": "exec_command",
                        "command": bounded(payload["command"].as_str().unwrap_or("")),
                        "call_id": payload["call_id"],
                    }),
                );
            }
            "exec_command_end" => {
                self.push(
                    events,
                    "user.tool_result",
                    json!({
                        "source": "codex",
                        "name": "exec_command",
                        "exit_code": payload["exit_code"],
                        "output": bounded(payload["stdout"].as_str().unwrap_or("")),
                        "call_id": payload["call_id"],
                    }),
                );
            }
            _ => {}
        }
    }
}

fn cancel_reason(reason: &str) -> bool {
    let reason = reason.to_ascii_lowercase();
    ["interrupt", "abort", "cancel", "sigint", "escape"]
        .iter()
        .any(|marker| reason.contains(marker))
}

fn content_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(items) => items
            .iter()
            .filter_map(|item| item["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

fn bounded(text: &str) -> String {
    if text.len() <= MAX_TEXT {
        return text.to_owned();
    }
    let mut end = MAX_TEXT;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn daemon_and_identity_rules_hold() {
        assert!(looks_like_codex(&[
            "codex".into(),
            "--model".into(),
            "gpt".into()
        ]));
        assert!(!looks_like_codex(&[
            "codex".into(),
            "-c".into(),
            "features.code_mode_host=true".into(),
            "app-server".into(),
        ]));
        assert!(!looks_like_codex(&["codex-router".into()]));
        assert_eq!(
            identity_from_path(Path::new(
                "rollout-2026-10-31T08-42-20-01a1911f-c3dd-7151-a9bc-f6dcd0d4f0ad.jsonl"
            ))
            .as_deref(),
            Some("01a1911f-c3dd-7151-a9bc-f6dcd0d4f0ad")
        );
        assert!(identity_from_path(Path::new("rollout-x.jsonl.zst")).is_none());
    }

    #[test]
    fn workspace_comparison_resolves_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("work");
        std::fs::create_dir_all(&real).unwrap();
        let link = dir.path().join("dev");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        assert!(same_workspace(&link, &real));
        assert!(!same_workspace(&link, &dir.path().join("other")));
    }
}
