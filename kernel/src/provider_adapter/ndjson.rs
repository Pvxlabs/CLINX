//! Generic NDJSON-over-stdio child process transport shared by CLI-subprocess
//! provider adapters (Claude Agent SDK stream-json, ACP stdio servers).
//!
//! A dedicated reader thread forwards stdout lines over a channel so callers
//! can apply absolute deadlines without blocking on pipe reads. All provider
//! IO stays outside any state transaction; this type owns no task state.
use std::{
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, ChildStdin, Command, ExitStatus, Stdio},
    sync::mpsc::{Receiver, channel},
    thread,
    time::Duration,
};

use super::Result;

/// One stdout line, or end-of-stream when the child closes its stdout.
pub enum NdjsonItem {
    Line(String),
    Eof,
}

pub enum Poll {
    Line(String),
    Eof,
    Timeout,
}

/// A spawned NDJSON child. `send_line` writes one JSON line; `poll` returns
/// the next stdout line, EOF, or timeout without blocking past `deadline`.
pub struct NdjsonChild {
    child: Child,
    stdin: ChildStdin,
    rx: Receiver<NdjsonItem>,
}

impl NdjsonChild {
    /// Spawn `argv[0]` with `argv[1..]` in `cwd`, stdin/stdout piped, stderr
    /// inherited to the parent's stderr for diagnostics.
    pub fn spawn(argv: &[String], cwd: &Path) -> Result<Self> {
        Self::spawn_with_env(argv, cwd, &[])
    }

    /// `spawn` plus explicit child environment overrides. Callers must never
    /// place secrets in `argv`; env values are not logged by this transport.
    pub fn spawn_with_env(argv: &[String], cwd: &Path, env: &[(String, String)]) -> Result<Self> {
        if argv.is_empty() {
            return Err("NDJSON_ARGV_EMPTY".into());
        }
        let mut command = Command::new(&argv[0]);
        command
            .args(&argv[1..])
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        for (k, v) in env {
            command.env(k, v);
        }
        let mut child = command
            .spawn()
            .map_err(|_| "NDJSON_SPAWN_FAILED".to_owned())?;
        let stdin = child.stdin.take().ok_or("NDJSON_STDIN_UNAVAILABLE")?;
        let stdout = child.stdout.take().ok_or("NDJSON_STDOUT_UNAVAILABLE")?;
        let (tx, rx) = channel::<NdjsonItem>();
        thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            let mut buf = String::new();
            loop {
                buf.clear();
                match reader.read_line(&mut buf) {
                    Ok(0) | Err(_) => {
                        let _ = tx.send(NdjsonItem::Eof);
                        return;
                    }
                    Ok(_) => {
                        while buf.ends_with('\n') || buf.ends_with('\r') {
                            buf.pop();
                        }
                        if tx.send(NdjsonItem::Line(buf.clone())).is_err() {
                            return;
                        }
                    }
                }
            }
        });
        Ok(Self { child, stdin, rx })
    }

    /// Write one NDJSON line. A write failure means the provider is gone;
    /// callers must classify it, never retry silently.
    pub fn send_line(&mut self, line: &str) -> Result<()> {
        let mut line = line.to_owned();
        line.push('\n');
        self.stdin
            .write_all(line.as_bytes())
            .and_then(|_| self.stdin.flush())
            .map_err(|_| "NDJSON_SEND_FAILED".to_owned())
    }

    /// Poll for the next stdout item up to `timeout`. `Timeout` is not a
    /// provider verdict; the caller decides whether the deadline expired.
    pub fn poll(&self, timeout: Duration) -> Poll {
        match self.rx.recv_timeout(timeout) {
            Ok(NdjsonItem::Line(l)) => Poll::Line(l),
            Ok(NdjsonItem::Eof) => Poll::Eof,
            Err(_) => Poll::Timeout,
        }
    }

    /// Non-blocking child exit probe. `None` while still running.
    pub fn try_exit(&mut self) -> Option<ExitStatus> {
        self.child.try_wait().ok().flatten()
    }

    /// Idempotent termination. Does not wait for exit evidence; callers that
    /// need confirmed cancellation must still observe a terminal event.
    pub fn kill(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
