//! Read-only tmux snapshot used to attribute a process to a session.
//!
//! Only `list-panes` is invoked. The observer never creates, renames, respawns
//! or kills a tmux session; engine-owned sessions (`clx-*`) are excluded by the
//! registry rather than being touched here.

use crate::engine::Result;
use std::{
    collections::HashMap,
    process::{Command, Stdio},
};

const FORMAT: &str = "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_tty}\t#{pane_current_command}";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pane {
    pub session: String,
    pub pane_id: String,
    pub pane_pid: i32,
    pub tty: String,
    pub command: String,
}

/// Snapshot every pane. A missing tmux server is an empty snapshot, not an
/// error: a host simply may not use tmux.
pub fn snapshot(bin: &str) -> Result<Vec<Pane>> {
    let output = Command::new(bin)
        .args(["list-panes", "-a", "-F", FORMAT])
        .stdin(Stdio::null())
        .output()
        .map_err(|_| "EXTERNAL_TMUX_UNAVAILABLE".to_string())?;
    if !output.status.success() {
        return Ok(Vec::new());
    }
    let text = String::from_utf8_lossy(&output.stdout);
    Ok(parse(&text))
}

pub fn parse(text: &str) -> Vec<Pane> {
    text.lines()
        .filter_map(|line| {
            let mut fields = line.split('\t');
            let session = fields.next()?.to_owned();
            let pane_id = fields.next()?.to_owned();
            let pane_pid = fields.next()?.parse().ok()?;
            let tty = fields.next().unwrap_or("").to_owned();
            let command = fields.next().unwrap_or("").to_owned();
            (!session.is_empty()).then_some(Pane {
                session,
                pane_id,
                pane_pid,
                tty,
                command,
            })
        })
        .collect()
}

/// Walk `pid` up its parent chain until it reaches a pane root.
pub fn owner_for<'a>(
    pid: i32,
    panes: &'a [Pane],
    parents: &HashMap<i32, i32>,
) -> Option<&'a Pane> {
    let mut current = pid;
    for _ in 0..32 {
        if let Some(pane) = panes.iter().find(|pane| pane.pane_pid == current) {
            return Some(pane);
        }
        let next = *parents.get(&current)?;
        if next <= 1 || next == current {
            return None;
        }
        current = next;
    }
    None
}
