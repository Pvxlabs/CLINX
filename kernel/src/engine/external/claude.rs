//! `claude` CLI session discovery.
//!
//! Identity resolution order:
//! 1. explicit `--session-id <uuid>` on the command line;
//! 2. an open descriptor under `/tmp/claude-<uid>/<slug>/<uuid>/{tasks,started}`;
//! 3. `cwd`-derived project slug plus a unique transcript newer than the
//!    process start time.
//!
//! The first two are exact. The third only accepts a single converged file so
//! an ambiguous directory is never guessed into the wrong session.

use super::{
    process::ProcInfo,
    registry::{Candidate, CandidateSource},
    tmux::Pane,
};
use crate::engine::model;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

/// A transcript that has not grown for this long means the turn is over even
/// when its final record was not a plain `end_turn`.
pub const SILENCE_SECS: u64 = 120;

/// `RUNNING` / `IDLE` for a live `claude` process.
///
/// The session is idle when the newest *meaningful* record is an `end_turn`
/// with no outstanding tool call. Independently, transcript silence beyond
/// [`SILENCE_SECS`] is treated as idle: some turns finish behind a metadata or
/// notification record, and a stalled tool must not pin the session to
/// `RUNNING` forever. This predicate is evaluated on every scan, even when no
/// new bytes were appended.
pub fn stage(
    last_end_turn: bool,
    pending_tool_use: bool,
    last_modified_unix: Option<u64>,
    now_unix: u64,
) -> &'static str {
    if last_end_turn && !pending_tool_use {
        return super::STAGE_IDLE;
    }
    match last_modified_unix {
        Some(modified) if now_unix.saturating_sub(modified) > SILENCE_SECS => super::STAGE_IDLE,
        _ => model::TASK_RUNNING,
    }
}

/// Paths that identify CLI infrastructure rather than a user conversation.
pub fn looks_like_claude(cmdline: &[String]) -> bool {
    let Some(argv0) = cmdline.first() else {
        return false;
    };
    let name = Path::new(argv0)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("");
    if matches!(name, "claude" | "claude-go") {
        return true;
    }
    cmdline.iter().any(|arg| {
        arg.ends_with("/claude")
            || arg.contains("/@anthropic-ai/claude-code/")
            || arg.contains("/claude-code/cli.js")
    })
}

pub fn valid_session_identity(value: &str) -> bool {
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

/// `--session-id <uuid>` or `--session-id=<uuid>`.
pub fn session_id_from_cmdline(cmdline: &[String]) -> Option<String> {
    let mut arguments = cmdline.iter();
    while let Some(argument) = arguments.next() {
        if argument == "--session-id" {
            let value = arguments.next()?;
            if valid_session_identity(value) {
                return Some(value.to_ascii_lowercase());
            }
        } else if let Some(value) = argument.strip_prefix("--session-id=") {
            if valid_session_identity(value) {
                return Some(value.to_ascii_lowercase());
            }
        }
    }
    None
}

/// `/tmp/claude-<uid>/<slug>/<uuid>/tasks[/...]` (also `started`).
pub fn parse_fd_target(path: &Path) -> Option<(String, String)> {
    let text = path.to_string_lossy();
    let rest = text.strip_prefix("/tmp/claude-")?;
    let mut parts = rest.splitn(4, '/');
    let uid = parts.next()?;
    if uid.is_empty() || !uid.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let slug = parts.next()?;
    let identity = parts.next()?;
    let kind = parts.next().unwrap_or("");
    let expected = kind == "tasks"
        || kind == "started"
        || kind.starts_with("tasks/")
        || kind.starts_with("started/");
    if !expected || slug.is_empty() || !valid_session_identity(identity) {
        return None;
    }
    Some((slug.to_owned(), identity.to_ascii_lowercase()))
}

/// Claude Code's project directory name for a workspace path.
pub fn slug_for_cwd(cwd: &Path) -> String {
    cwd.to_string_lossy().replace('/', "-")
}

pub fn expected_transcript(root: &Path, slug: &str, identity: &str) -> PathBuf {
    root.join(slug).join(format!("{identity}.jsonl"))
}

fn modified_unix(path: &Path) -> Option<u64> {
    std::fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_secs())
}

/// Unique transcript newer than the process start. Returns `None` when zero or
/// more than one file matches.
fn converged_transcript(root: &Path, slug: &str, started_unix: u64) -> Option<String> {
    let entries = std::fs::read_dir(root.join(slug)).ok()?;
    let mut matches = entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            if path.extension().and_then(|value| value.to_str()) != Some("jsonl") {
                return None;
            }
            let identity = path.file_stem()?.to_str()?.to_owned();
            if !valid_session_identity(&identity) {
                return None;
            }
            let modified = modified_unix(&path)?;
            (started_unix == 0 || modified >= started_unix).then_some(identity)
        })
        .collect::<Vec<_>>();
    if matches.len() == 1 {
        matches.pop()
    } else {
        None
    }
}

/// Build candidates from a read-only process/pane snapshot.
pub fn discover(
    processes: &[ProcInfo],
    panes: &[Pane],
    parents: &HashMap<i32, i32>,
    transcript_root: &Path,
) -> Vec<Candidate> {
    let mut candidates = Vec::new();
    for process in processes {
        if !looks_like_claude(&process.cmdline) {
            continue;
        }
        // Pane-scoped engine markers are authoritative even when a concurrent
        // tmux snapshot is unavailable. Engine-launched processes carry them.
        if process
            .environ
            .iter()
            .any(|(key, _)| matches!(key.as_str(), "CLINX_TASK_REF" | "CLINX_TMUX_SESSION"))
        {
            continue;
        }
        let (identity, slug, source) =
            if let Some(identity) = session_id_from_cmdline(&process.cmdline) {
                let slug = slug_for_cwd(&process.cwd);
                (identity, slug, CandidateSource::Cmdline)
            } else if let Some((slug, identity)) =
                process.fds.iter().find_map(|path| parse_fd_target(path))
            {
                (identity, slug, CandidateSource::Fd)
            } else {
                let slug = slug_for_cwd(&process.cwd);
                match converged_transcript(transcript_root, &slug, process.started_unix) {
                    Some(identity) => (identity, slug, CandidateSource::Cwd),
                    None => continue,
                }
            };
        let pane = super::tmux::owner_for(process.pid, panes, parents);
        let workspace = if process.cwd.as_os_str().is_empty() {
            PathBuf::from("/")
        } else {
            process.cwd.clone()
        };
        let project = model::project_name(&workspace);
        candidates.push(Candidate {
            provider: "claude".into(),
            transcript_path: Some(expected_transcript(transcript_root, &slug, &identity)),
            session_identity: identity,
            pid: process.pid,
            start_ticks: process.start_ticks,
            boot_id: process.boot_id.clone(),
            started_unix: process.started_unix,
            workspace,
            project,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fd_targets_yield_slug_and_identity() {
        let (slug, identity) = parse_fd_target(Path::new(
            "/tmp/claude-1001/-home-pvxlabs/bd413080-82aa-409e-a66e-753ad50810ef/tasks/b5.output",
        ))
        .unwrap();
        assert_eq!(slug, "-home-pvxlabs");
        assert_eq!(identity, "bd413080-82aa-409e-a66e-753ad50810ef");
        assert!(parse_fd_target(Path::new("/tmp/claude-1001/x/y/tasks")).is_none());
    }

    #[test]
    fn cmdline_session_id_is_preferred_and_validated() {
        let args = vec![
            "claude".to_owned(),
            "--session-id".to_owned(),
            "389a204d-9d59-476c-bce5-5c52c4a7ff8f".to_owned(),
        ];
        assert_eq!(
            session_id_from_cmdline(&args).as_deref(),
            Some("389a204d-9d59-476c-bce5-5c52c4a7ff8f")
        );
        assert!(looks_like_claude(&args));
        assert!(!looks_like_claude(&["claude-router".to_owned()]));
    }

    #[test]
    fn stage_prefers_end_turn_then_silence() {
        let now = 1_000_000;
        // A finished turn with no outstanding tool is idle immediately.
        assert_eq!(stage(true, false, Some(now), now), "IDLE");
        // Never trust `end_turn` while a tool result is still missing.
        assert_eq!(stage(true, true, Some(now), now), "RUNNING");
        // No end_turn, but the transcript has been quiet past the window.
        assert_eq!(
            stage(false, false, Some(now - SILENCE_SECS - 1), now),
            "IDLE"
        );
        // Fresh activity keeps it running.
        assert_eq!(
            stage(false, false, Some(now - SILENCE_SECS), now),
            "RUNNING"
        );
        assert_eq!(stage(false, false, None, now), "RUNNING");
    }
}
