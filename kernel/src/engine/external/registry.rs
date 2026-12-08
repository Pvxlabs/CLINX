//! Candidate de-duplication and the three exclusion layers.
//!
//! Discovery is allowed to be broad; this module is the policy boundary. A
//! candidate is dropped when it belongs to an engine-owned `loop-*` session, is
//! the live PID of a managed execution, or is CLI infrastructure rather than a
//! user session.

use std::{
    collections::{BTreeMap, HashSet},
    path::PathBuf,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum CandidateSource {
    /// `cwd` + transcript mtime fallback.
    Cwd,
    /// `/proc/<pid>/fd/*` pointed at the per-session runtime directory.
    Fd,
    /// Explicit `--session-id` on the command line.
    Cmdline,
}

#[derive(Clone, Debug)]
pub struct Candidate {
    pub provider: String,
    pub session_identity: String,
    pub transcript_path: Option<PathBuf>,
    pub pid: i32,
    pub start_ticks: u64,
    pub boot_id: String,
    pub started_unix: u64,
    pub workspace: PathBuf,
    pub project: String,
    pub tmux_session: Option<String>,
    pub tty: Option<String>,
    pub cmdline: Vec<String>,
    pub source: CandidateSource,
}

pub const SESSION_PREFIX: &str = "loop-";

const INFRASTRUCTURE: [&str; 8] = [
    "claude-router",
    "codex app-server",
    "agy-keeper",
    "language_server",
    "antigravity-hub-server",
    ".claude/remote/srv/",
    "claude-code-router",
    "claude_router",
];

pub fn is_infrastructure(cmdline: &[String]) -> bool {
    let command = cmdline.join(" ").to_ascii_lowercase();
    INFRASTRUCTURE.iter().any(|marker| command.contains(marker))
}

fn excluded(
    candidate: &Candidate,
    managed_pids: &HashSet<i64>,
    managed_sessions: &HashSet<String>,
    managed_handles: &HashSet<(String, String)>,
) -> bool {
    if is_infrastructure(&candidate.cmdline) {
        return true;
    }
    if managed_pids.contains(&(candidate.pid as i64)) {
        return true;
    }
    if managed_handles.contains(&(
        candidate.provider.clone(),
        candidate.session_identity.to_ascii_lowercase(),
    )) {
        return true;
    }
    if let Some(session) = candidate.tmux_session.as_deref() {
        if session.starts_with(SESSION_PREFIX) || managed_sessions.contains(session) {
            return true;
        }
    }
    false
}

/// Apply exclusions then collapse duplicates on `provider + session_identity`.
/// A richer discovery source wins; ties keep the oldest PID deterministically.
pub fn select(
    candidates: Vec<Candidate>,
    managed_pids: &HashSet<i64>,
    managed_sessions: &HashSet<String>,
) -> Vec<Candidate> {
    select_with_handles(candidates, managed_pids, managed_sessions, &HashSet::new())
}

/// Same as [`select`], plus excluding any candidate whose `(provider,
/// session_identity)` already belongs to a managed execution handle.
pub fn select_with_handles(
    candidates: Vec<Candidate>,
    managed_pids: &HashSet<i64>,
    managed_sessions: &HashSet<String>,
    managed_handles: &HashSet<(String, String)>,
) -> Vec<Candidate> {
    let mut unique: BTreeMap<(String, String), Candidate> = BTreeMap::new();
    for candidate in candidates {
        if excluded(&candidate, managed_pids, managed_sessions, managed_handles) {
            continue;
        }
        let key = (
            candidate.provider.clone(),
            candidate.session_identity.clone(),
        );
        match unique.get(&key) {
            Some(existing)
                if existing.source > candidate.source
                    || (existing.source == candidate.source && existing.pid <= candidate.pid) => {}
            _ => {
                unique.insert(key, candidate);
            }
        }
    }
    unique.into_values().collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate(identity: &str, pid: i32, session: Option<&str>) -> Candidate {
        Candidate {
            provider: "claude".into(),
            session_identity: identity.into(),
            transcript_path: None,
            pid,
            start_ticks: 1,
            boot_id: "boot".into(),
            started_unix: 0,
            workspace: PathBuf::from("/tmp"),
            project: "tmp".into(),
            tmux_session: session.map(str::to_owned),
            tty: None,
            cmdline: vec!["claude".into()],
            source: CandidateSource::Cmdline,
        }
    }

    #[test]
    fn infrastructure_and_engine_sessions_are_excluded() {
        let mut router = candidate("a", 10, None);
        router.cmdline = vec!["/home/x/.local/bin/claude-router".into()];
        let engine = candidate("b", 11, Some("loop-abc"));
        let managed = candidate("c", 12, Some("dev"));
        let kept = candidate("d", 13, Some("dev"));
        let sessions = HashSet::from(["managed-by-tag".to_owned()]);
        let mut managed_by_tag = candidate("e", 14, Some("managed-by-tag"));
        managed_by_tag.pid = 14;
        let selected = select(
            vec![router, engine, managed, kept, managed_by_tag],
            &HashSet::from([12]),
            &sessions,
        );
        assert_eq!(selected.len(), 1);
        assert_eq!(selected[0].session_identity, "d");
    }

    #[test]
    fn duplicate_identity_prefers_the_strongest_source() {
        let mut fd = candidate("same", 20, Some("dev"));
        fd.source = CandidateSource::Fd;
        let mut cwd = candidate("same", 21, Some("dev"));
        cwd.source = CandidateSource::Cwd;
        let mut cmdline = candidate("same", 22, Some("dev"));
        cmdline.source = CandidateSource::Cmdline;
        let selected = select(vec![cwd, fd, cmdline], &HashSet::new(), &HashSet::new());
        assert_eq!(selected.len(), 1);
        assert_eq!(selected[0].pid, 22);
    }

    #[test]
    fn managed_provider_handles_are_excluded_case_insensitively() {
        let stdio_dup = candidate("A1B2C3D4-0000-4000-8000-000000000001", 30, None);
        let truly_external = candidate("f1f2f3f4-0000-4000-8000-000000000002", 31, None);
        let handles = HashSet::from([(
            "claude".to_owned(),
            "a1b2c3d4-0000-4000-8000-000000000001".to_owned(),
        )]);
        let selected = select_with_handles(
            vec![stdio_dup, truly_external],
            &HashSet::new(),
            &HashSet::new(),
            &handles,
        );
        assert_eq!(selected.len(), 1);
        assert_eq!(
            selected[0].session_identity,
            "f1f2f3f4-0000-4000-8000-000000000002"
        );
    }
}
