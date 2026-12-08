//! External discovery policy: de-duplication, the three exclusions and the
//! PID-reuse guard. These tests never read or signal a live CLI session.

use clinx_decision_kernel::engine::external::{
    process,
    registry::{Candidate, CandidateSource, select},
    tmux,
};
use std::{collections::HashSet, path::PathBuf};

fn candidate(identity: &str, pid: i32, session: Option<&str>) -> Candidate {
    Candidate {
        provider: "claude".into(),
        session_identity: identity.into(),
        transcript_path: None,
        pid,
        start_ticks: 1,
        boot_id: "boot".into(),
        started_unix: 0,
        workspace: PathBuf::from("/tmp/demo"),
        project: "demo".into(),
        tmux_session: session.map(str::to_owned),
        tty: None,
        cmdline: vec!["claude".into()],
        source: CandidateSource::Cmdline,
    }
}

#[test]
fn infrastructure_engine_sessions_and_managed_pids_are_excluded() {
    let mut router = candidate("router", 10, None);
    router.cmdline = vec!["/home/x/.local/bin/claude-router".into()];
    let mut remote = candidate("remote", 11, None);
    remote.cmdline = vec![
        "/home/x/.claude/remote/srv/abc/server".into(),
        "--serve".into(),
    ];
    let engine = candidate("engine", 12, Some("clx-4bb746ce8de9"));
    let managed_pid = candidate("managed", 13, Some("dev"));
    let managed_tag = candidate("managed-tag", 14, Some("by-tag"));
    let external = candidate("external", 15, Some("Train"));

    let selected = select(
        vec![router, remote, engine, managed_pid, managed_tag, external],
        &HashSet::from([13]),
        &HashSet::from(["by-tag".to_owned()]),
    );
    assert_eq!(selected.len(), 1);
    assert_eq!(selected[0].session_identity, "external");
}

#[test]
fn duplicate_identity_prefers_cmdline_then_fd_then_cwd() {
    let mut cwd = candidate("same", 30, Some("dev"));
    cwd.source = CandidateSource::Cwd;
    let mut fd = candidate("same", 31, Some("dev"));
    fd.source = CandidateSource::Fd;
    let cmdline = candidate("same", 32, Some("dev"));
    let selected = select(vec![cwd, fd, cmdline], &HashSet::new(), &HashSet::new());
    assert_eq!(selected.len(), 1);
    assert_eq!(selected[0].pid, 32);
    assert_eq!(selected[0].source, CandidateSource::Cmdline);
}

#[test]
fn pid_reuse_guard_requires_the_same_start_ticks_and_boot() {
    let pid = std::process::id() as i32;
    let info = process::read_process(pid).expect("current process is readable");
    let ticks = info.start_ticks as i64;
    assert!(process::alive(pid as i64, Some(ticks), Some(&info.boot_id)));
    assert!(!process::alive(
        pid as i64,
        Some(ticks + 1),
        Some(&info.boot_id)
    ));
    assert!(!process::alive(
        pid as i64,
        Some(ticks),
        Some("another-boot")
    ));
    assert!(!process::alive(i64::MAX, None, None));
}

#[test]
fn tmux_snapshot_parses_tabs_and_walks_up_to_the_pane() {
    let panes = tmux::parse(
        "dev\t%0\t1958839\t/dev/pts/10\tclaude\n\
         Train\t%1\t1998455\t/dev/pts/12\tclaude\n",
    );
    assert_eq!(panes.len(), 2);
    let parents =
        std::collections::HashMap::from([(1999200, 1999198), (1999198, 1998455), (1998455, 1)]);
    let owner = tmux::owner_for(1999200, &panes, &parents).unwrap();
    assert_eq!(owner.session, "Train");
    assert_eq!(owner.pane_pid, 1998455);
    assert!(tmux::owner_for(42, &panes, &parents).is_none());
}
