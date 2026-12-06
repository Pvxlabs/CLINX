//! Read-only `/proc` inspection for the external CLI observer.
//!
//! Every function only opens and reads procfs files. Nothing here signals,
//! attaches to or mutates another process. A `(pid, start_ticks, boot_id)`
//! triple guards against PID reuse across reboots and process churn.
//!
//! The scan itself is Linux-only: macOS has no procfs. The platform stubs at
//! the bottom keep every other target compiling and make `scan_uid` return an
//! empty list instead of logging errors on every observation tick.

use std::{
    collections::HashMap,
    path::{Path, PathBuf},
};

#[cfg(target_os = "linux")]
use std::{fs, os::unix::fs::MetadataExt};

/// Linux `USER_HZ`; `/proc/<pid>/stat` starttime is expressed in these ticks.
#[cfg(target_os = "linux")]
const CLOCK_TICKS: u64 = 100;

#[derive(Clone, Debug)]
pub struct ProcInfo {
    pub pid: i32,
    pub ppid: i32,
    pub uid: u32,
    /// Kernel start time in clock ticks since boot.
    pub start_ticks: u64,
    /// Wall-clock start time derived from boot time + start ticks.
    pub started_unix: u64,
    pub boot_id: String,
    pub cmdline: Vec<String>,
    pub cwd: PathBuf,
    /// Controlling terminal derived from stdin when it is a real tty.
    pub tty: Option<String>,
    /// `readlink` targets of every open descriptor (bounded by the kernel).
    pub fds: Vec<PathBuf>,
    pub environ: Vec<(String, String)>,
}

impl ProcInfo {
    pub fn command(&self) -> String {
        self.cmdline.join(" ")
    }

    pub fn argv0_name(&self) -> &str {
        self.cmdline
            .first()
            .and_then(|arg| Path::new(arg).file_name())
            .and_then(|name| name.to_str())
            .unwrap_or("")
    }
}

#[cfg(target_os = "linux")]
pub fn boot_id() -> Option<String> {
    fs::read_to_string("/proc/sys/kernel/random/boot_id")
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

#[cfg(target_os = "linux")]
fn boot_time_secs() -> Option<u64> {
    let stat = fs::read_to_string("/proc/stat").ok()?;
    stat.lines()
        .find_map(|line| line.strip_prefix("btime "))
        .and_then(|value| value.trim().parse().ok())
}

/// `(ppid, start_ticks)` from `/proc/<pid>/stat`. The comm field is wrapped in
/// parentheses and may itself contain spaces, so parsing starts after the last
/// closing parenthesis.
#[cfg(target_os = "linux")]
pub fn read_stat(pid: i32) -> Option<(i32, u64)> {
    let text = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let close = text.rfind(')')?;
    let rest = text.get(close + 1..)?.split_whitespace().collect::<Vec<_>>();
    // rest[0] = field 3 (state), rest[1] = field 4 (ppid), rest[19] = field 22.
    let ppid = rest.get(1)?.parse().ok()?;
    let ticks = rest.get(19)?.parse().ok()?;
    Some((ppid, ticks))
}

#[cfg(target_os = "linux")]
pub fn read_process(pid: i32) -> Option<ProcInfo> {
    let dir = PathBuf::from(format!("/proc/{pid}"));
    let uid = fs::symlink_metadata(&dir).ok()?.uid();
    let (ppid, start_ticks) = read_stat(pid)?;
    let boot_id = boot_id()?;
    let started_unix = boot_time_secs()
        .map(|boot| boot.saturating_add(start_ticks / CLOCK_TICKS))
        .unwrap_or(0);
    let cmdline = fs::read(dir.join("cmdline"))
        .ok()
        .map(|bytes| {
            bytes
                .split(|byte| *byte == 0)
                .filter(|part| !part.is_empty())
                .map(|part| String::from_utf8_lossy(part).into_owned())
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let cwd = fs::read_link(dir.join("cwd")).unwrap_or_default();
    let tty = fs::read_link(dir.join("fd/0"))
        .ok()
        .and_then(|path| {
            let text = path.to_string_lossy().into_owned();
            (text.starts_with("/dev/pts/") || text.starts_with("/dev/tty"))
                .then_some(text)
        });
    let fds = fs::read_dir(dir.join("fd"))
        .map(|entries| {
            entries
                .flatten()
                .filter_map(|entry| fs::read_link(entry.path()).ok())
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let environ = fs::read(dir.join("environ"))
        .ok()
        .map(|bytes| {
            bytes
                .split(|byte| *byte == 0)
                .filter_map(|part| {
                    let text = String::from_utf8_lossy(part);
                    let (key, value) = text.split_once('=')?;
                    Some((key.to_owned(), value.to_owned()))
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    Some(ProcInfo {
        pid,
        ppid,
        uid,
        start_ticks,
        started_unix,
        boot_id,
        cmdline,
        cwd,
        tty,
        fds,
        environ,
    })
}

/// All processes owned by `uid`. Unreadable or exited entries are skipped.
#[cfg(target_os = "linux")]
pub fn scan_uid(uid: u32) -> Vec<ProcInfo> {
    let Ok(entries) = fs::read_dir("/proc") else {
        return Vec::new();
    };
    let mut processes = entries
        .flatten()
        .filter_map(|entry| entry.file_name().to_str()?.parse::<i32>().ok())
        .filter_map(read_process)
        .filter(|process| process.uid == uid)
        .collect::<Vec<_>>();
    processes.sort_by_key(|process| process.pid);
    processes
}

/// Parent map for walking a process up to its tmux pane.
pub fn parent_map(processes: &[ProcInfo]) -> HashMap<i32, i32> {
    processes
        .iter()
        .map(|process| (process.pid, process.ppid))
        .collect()
}

/// True only when the current PID still has the recorded start time under the
/// same boot. This is the PID-reuse guard used before archiving a session.
#[cfg(target_os = "linux")]
pub fn alive(pid: i64, start_ticks: Option<i64>, expected_boot: Option<&str>) -> bool {
    let Ok(pid) = i32::try_from(pid) else {
        return false;
    };
    if pid <= 0 {
        return false;
    }
    if let (Some(expected), Some(current)) = (expected_boot, boot_id()) {
        if expected != current {
            return false;
        }
    }
    let Some((_, ticks)) = read_stat(pid) else {
        return false;
    };
    match start_ticks.and_then(|value| u64::try_from(value).ok()) {
        Some(expected) => ticks == expected,
        None => true,
    }
}

/// Current user id, without a libc dependency.
///
/// `/proc/self` is a magic symlink owned by root, so `symlink_metadata` reports
/// uid 0 and the observer would scan the wrong user. Follow the link to the
/// real `/proc/<pid>` directory, which is owned by the process's user, and fall
/// back to the `Uid:` line of `/proc/self/status` if it cannot be followed.
#[cfg(target_os = "linux")]
pub fn current_uid() -> u32 {
    if let Ok(meta) = fs::metadata("/proc/self") {
        return meta.uid();
    }
    fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|text| {
            text.lines()
                .find_map(|line| line.strip_prefix("Uid:"))
                .and_then(|value| value.split_whitespace().next())
                .and_then(|value| value.parse::<u32>().ok())
        })
        .unwrap_or(0)
}

/// macOS/BSD stubs. The external observer is a Linux procfs projection; on
/// other targets the scan is a clean no-op so `clinx-engine` runs without
/// per-tick `/proc` read failures.
#[cfg(not(target_os = "linux"))]
mod platform {
    use super::*;

    pub fn boot_id() -> Option<String> {
        None
    }

    pub fn read_stat(_pid: i32) -> Option<(i32, u64)> {
        None
    }

    pub fn read_process(_pid: i32) -> Option<ProcInfo> {
        None
    }

    pub fn scan_uid(_uid: u32) -> Vec<ProcInfo> {
        Vec::new()
    }

    pub fn alive(_pid: i64, _start_ticks: Option<i64>, _expected_boot: Option<&str>) -> bool {
        false
    }

    pub fn current_uid() -> u32 {
        0
    }
}

#[cfg(not(target_os = "linux"))]
pub use platform::*;

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    /// Independent oracle: the real uid reported by `/proc/self/status`.
    fn status_uid() -> Option<u32> {
        fs::read_to_string("/proc/self/status")
            .ok()?
            .lines()
            .find_map(|line| line.strip_prefix("Uid:"))?
            .split_whitespace()
            .next()?
            .parse()
            .ok()
    }

    #[test]
    fn current_uid_is_the_process_user_not_the_proc_symlink_owner() {
        let expected = status_uid().expect("status exposes Uid");
        assert_eq!(current_uid(), expected);
        // `/proc/self` itself is root-owned; the old implementation used this
        // and reported 0 for every non-root service.
        let symlink_owner = fs::symlink_metadata("/proc/self")
            .map(|meta| meta.uid())
            .unwrap_or(expected);
        if symlink_owner == 0 && expected != 0 {
            assert_ne!(current_uid(), symlink_owner);
        }
    }
}
