//! Incremental reader for the `pi` CLI session JSONL.
//!
//! `pi` stores one session per file under `--session-dir`, named
//! `<ISO-timestamp>_<session-id>.jsonl`. The engine passes its own session id
//! and directory, so the file is addressable before the TUI creates it.
//!
//! Turn completion is transcript evidence, never a screen guess. Persisted
//! assistant messages carry `stopReason`:
//!
//! - `stop` / `length` end the turn (the latter with truncated output),
//! - `toolUse` / `pending` / `deferred` still have work in flight,
//! - `error` / `aborted` fail the turn; Google AI Ultra authorization expiry
//!   surfaces as `invalid_grant` / `invalid_dpop_proof` and 429s as quota
//!   errors, which are mapped to dedicated engine error codes below.

use crate::engine::Result;
use serde_json::Value;
use std::{
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::SystemTime,
};

/// Evidence source recorded on `provider.result` / `provider.error` events.
pub const SOURCE: &str = "pi_session";

/// A provider failure that the runner turns into a task error code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
}

/// A terminal assistant message observed in the session.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Terminal {
    Completed(String),
    Failed(Failure),
}

/// One incremental poll over newly appended session records.
#[derive(Clone, Debug, Default)]
pub struct Batch {
    /// New bytes were appended, even if no complete record has landed yet.
    pub grew: bool,
    /// The last terminal assistant message in this batch.
    pub terminal: Option<Terminal>,
    /// Last non-empty assistant text in this batch.
    pub last_text: Option<String>,
}

/// Tails the JSONL file belonging to one engine-assigned pi session id.
pub struct Tailer {
    session_id: String,
    path: Option<PathBuf>,
    offset: u64,
    partial: Vec<u8>,
    last_text: Option<String>,
}

impl Tailer {
    pub fn new(session_id: &str) -> Self {
        Self {
            session_id: session_id.trim().to_owned(),
            path: None,
            offset: 0,
            partial: Vec::new(),
            last_text: None,
        }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// Start tailing at the current end of the session. A follow-up turn in a
    /// reused session must never re-read the parent turn's terminal record.
    pub fn start_offset(&mut self, root: &Path) {
        let Some(path) = locate(root, &self.session_id) else {
            return;
        };
        self.offset = std::fs::metadata(&path).map(|meta| meta.len()).unwrap_or(0);
        self.path = Some(path);
    }

    /// Read newly appended complete records. Partial trailing lines stay
    /// buffered until their newline arrives.
    pub fn poll(&mut self, root: &Path) -> Result<Batch> {
        if self.path.is_none() {
            self.path = locate(root, &self.session_id);
        }
        let Some(path) = self.path.clone() else {
            return Ok(Batch::default());
        };
        let mut file = match File::open(&path) {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                self.path = None;
                return Ok(Batch::default());
            }
            Err(error) => return Err(format!("PI_SESSION_READ_FAILED: {error}")),
        };
        let len = file
            .metadata()
            .map_err(|error| format!("PI_SESSION_READ_FAILED: {error}"))?
            .len();
        if len < self.offset {
            // The file was truncated or replaced underneath us.
            self.offset = 0;
            self.partial.clear();
            self.last_text = None;
        }
        if len == self.offset {
            return Ok(Batch::default());
        }
        file.seek(SeekFrom::Start(self.offset))
            .map_err(|error| format!("PI_SESSION_READ_FAILED: {error}"))?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)
            .map_err(|error| format!("PI_SESSION_READ_FAILED: {error}"))?;
        self.offset = len;
        self.partial.extend_from_slice(&bytes);

        let mut batch = Batch {
            grew: true,
            ..Batch::default()
        };
        let mut consumed = 0;
        while let Some(relative) = self.partial[consumed..]
            .iter()
            .position(|byte| *byte == b'\n')
        {
            let end = consumed + relative;
            let line = self.partial[consumed..end].to_vec();
            self.consume(&line, &mut batch);
            consumed = end + 1;
        }
        self.partial.drain(..consumed);
        // A single malformed/huge line must not grow memory without bound.
        if self.partial.len() > 8 * 1024 * 1024 {
            self.partial.clear();
        }
        Ok(batch)
    }

    pub fn last_text(&self) -> Option<&str> {
        self.last_text.as_deref()
    }

    fn consume(&mut self, line: &[u8], batch: &mut Batch) {
        let Ok(record) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        if record.get("type").and_then(Value::as_str) != Some("message") {
            return;
        }
        let Some(message) = record.get("message") else {
            return;
        };
        if message.get("role").and_then(Value::as_str) != Some("assistant") {
            return;
        }
        let text = assistant_text(message);
        if !text.trim().is_empty() {
            self.last_text = Some(text.clone());
            batch.last_text = Some(text.clone());
        }
        match message.get("stopReason").and_then(Value::as_str) {
            Some("stop") | Some("length") => {
                let result = if text.trim().is_empty() {
                    self.last_text.clone().unwrap_or_default()
                } else {
                    text
                };
                batch.terminal = Some(Terminal::Completed(result));
            }
            Some("error") => {
                let message = message
                    .get("errorMessage")
                    .and_then(Value::as_str)
                    .unwrap_or("pi reported a provider error");
                batch.terminal = Some(Terminal::Failed(classify_error(message)));
            }
            Some("aborted") => {
                batch.terminal = Some(Terminal::Failed(Failure {
                    code: "PI_ABORTED",
                    message: "pi aborted the turn".into(),
                }));
            }
            // `toolUse`, `pending`, `deferred` and unknown reasons keep the
            // turn open; more records will follow in the same session file.
            _ => {}
        }
    }
}

/// Find the newest session file whose name ends in `_<session_id>.jsonl`.
pub fn locate(root: &Path, session_id: &str) -> Option<PathBuf> {
    let id = session_id.trim();
    if id.is_empty() || id.contains('/') || id.contains('\\') {
        return None;
    }
    let suffix = format!("_{id}.jsonl");
    let mut newest: Option<(SystemTime, PathBuf)> = None;
    for entry in std::fs::read_dir(root).ok()?.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if !name.ends_with(&suffix) {
            continue;
        }
        let modified = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .unwrap_or(SystemTime::UNIX_EPOCH);
        let path = entry.path();
        if newest
            .as_ref()
            .is_none_or(|(existing, _)| modified >= *existing)
        {
            newest = Some((modified, path));
        }
    }
    newest.map(|(_, path)| path)
}

/// Completion evidence written after `started_at` (the execution start).
///
/// A restarted engine reattaches to a still-live pane. Scanning the whole
/// session from byte zero would treat the parent turn's terminal record as the
/// child's completion, so only assistant messages at or after the execution
/// start are considered. `started_at = None` deliberately reports nothing.
pub fn terminal_after(root: &Path, session_id: &str, started_at: Option<&str>) -> Option<Terminal> {
    let started_at = started_at
        .map(str::trim)
        .filter(|value| !value.is_empty())?;
    let path = locate(root, session_id)?;
    let file = File::open(path).ok()?;
    let mut last_text: Option<String> = None;
    let mut terminal: Option<Terminal> = None;
    for line in BufReader::new(file).lines() {
        let Ok(line) = line else { break };
        let Ok(record) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if record.get("type").and_then(Value::as_str) != Some("message") {
            continue;
        }
        let Some(message) = record.get("message") else {
            continue;
        };
        if message.get("role").and_then(Value::as_str) != Some("assistant") {
            continue;
        }
        let timestamp = record
            .get("timestamp")
            .and_then(Value::as_str)
            .unwrap_or("");
        if !at_or_after(timestamp, started_at) {
            continue;
        }
        let text = assistant_text(message);
        if !text.trim().is_empty() {
            last_text = Some(text.clone());
        }
        terminal = match message.get("stopReason").and_then(Value::as_str) {
            Some("stop") | Some("length") => Some(Terminal::Completed(if text.trim().is_empty() {
                last_text.clone().unwrap_or_default()
            } else {
                text
            })),
            Some("error") => Some(Terminal::Failed(classify_error(
                message
                    .get("errorMessage")
                    .and_then(Value::as_str)
                    .unwrap_or("pi reported a provider error"),
            ))),
            Some("aborted") => Some(Terminal::Failed(Failure {
                code: "PI_ABORTED",
                message: "pi aborted the turn".into(),
            })),
            // The last assistant message is still mid-turn.
            _ => None,
        };
    }
    terminal
}

/// Map provider errors to stable engine codes. Google AI Ultra authorization
/// expiry (`invalid_grant` / `invalid_dpop_proof`) and 429/quota pressure are
/// the two failure modes an operator can act on, so they get dedicated codes.
pub fn classify_error(message: &str) -> Failure {
    let message = message.trim();
    let lower = message.to_ascii_lowercase();
    let code = if lower.contains("invalid_grant") || lower.contains("invalid_dpop_proof") {
        "PI_AUTH_EXPIRED"
    } else if [
        "429",
        "rate limit",
        "rate_limit",
        "resource_exhausted",
        "quota exceeded",
        "quota_exceeded",
        "exceeded your current quota",
        "too many requests",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
    {
        "PI_RATE_LIMITED"
    } else {
        "PI_PROVIDER_ERROR"
    };
    Failure {
        code,
        message: if message.is_empty() {
            "pi reported a provider error".into()
        } else {
            message.to_owned()
        },
    }
}

fn at_or_after(record: &str, started_at: &str) -> bool {
    match (
        chrono::DateTime::parse_from_rfc3339(record),
        chrono::DateTime::parse_from_rfc3339(started_at),
    ) {
        (Ok(record), Ok(started_at)) => record >= started_at,
        // An unparseable timestamp cannot safely prove the record is ours.
        _ => false,
    }
}

fn assistant_text(message: &Value) -> String {
    let Some(content) = message.get("content").and_then(Value::as_array) else {
        return String::new();
    };
    let mut out = String::new();
    for block in content {
        if block.get("type").and_then(Value::as_str) != Some("text") {
            continue;
        }
        let Some(text) = block.get("text").and_then(Value::as_str) else {
            continue;
        };
        if text.is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(text);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::{fs, io::Write};

    fn session_line(_role: &str, message: Value, timestamp: &str) -> String {
        json!({
            "type": "message",
            "id": "entry",
            "parentId": null,
            "timestamp": timestamp,
            "message": message,
        })
        .to_string()
    }

    fn assistant(stop: &str, text: &str) -> Value {
        json!({
            "role": "assistant",
            "content": [{"type": "text", "text": text}],
            "stopReason": stop,
        })
    }

    fn write_session(root: &Path, id: &str, lines: &[String]) -> PathBuf {
        fs::create_dir_all(root).unwrap();
        let path = root.join(format!("2026-12-11T08-00-00-000Z_{id}.jsonl"));
        fs::write(&path, lines.join("\n") + "\n").unwrap();
        path
    }

    #[test]
    fn complete_session_file_is_located_by_id() {
        let root = tempfile::tempdir().unwrap();
        write_session(root.path(), "session-abc", &[]);
        assert!(locate(root.path(), "session-abc").is_some());
        assert!(locate(root.path(), "session-other").is_none());
        assert!(locate(root.path(), "../escape").is_none());
    }

    #[test]
    fn stop_reason_completes_the_turn_with_the_last_text() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s1", &[]);
        let mut tailer = Tailer::new("s1");
        tailer.start_offset(root.path());
        assert_eq!(tailer.offset(), fs::metadata(&path).unwrap().len());

        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line(
                        "assistant",
                        assistant("stop", "PONG"),
                        "2026-12-11T08:00:01.000Z"
                    )
                )
                .as_bytes(),
            )
            .unwrap();
        let batch = tailer.poll(root.path()).unwrap();
        assert!(batch.grew);
        assert_eq!(batch.terminal, Some(Terminal::Completed("PONG".into())));
    }

    #[test]
    fn tool_use_keeps_the_turn_open_until_the_final_stop() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s2", &[]);
        let tailer = {
            let mut tailer = Tailer::new("s2");
            tailer.start_offset(root.path());
            tailer
        };
        let tool_use = json!({
            "role": "assistant",
            "content": [{"type": "toolCall", "id": "c1", "name": "bash", "arguments": {}}],
            "stopReason": "toolUse",
        });
        let partial = format!(
            "{}\n{}\n",
            session_line("assistant", tool_use, "2026-12-11T08:00:01.000Z"),
            session_line(
                "toolResult",
                json!({"role": "toolResult"}),
                "2026-12-11T08:00:02.000Z"
            )
        );
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(partial.as_bytes())
            .unwrap();
        let mut tailer = tailer;
        let batch = tailer.poll(root.path()).unwrap();
        assert!(batch.terminal.is_none());

        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line(
                        "assistant",
                        assistant("stop", "done"),
                        "2026-12-11T08:00:03.000Z"
                    )
                )
                .as_bytes(),
            )
            .unwrap();
        assert_eq!(
            tailer.poll(root.path()).unwrap().terminal,
            Some(Terminal::Completed("done".into()))
        );
    }

    #[test]
    fn authorization_and_rate_limit_errors_get_actionable_codes() {
        assert_eq!(
            classify_error("OAuth error: invalid_grant (token expired)").code,
            "PI_AUTH_EXPIRED"
        );
        assert_eq!(
            classify_error("invalid_dpop_proof: proof is stale").code,
            "PI_AUTH_EXPIRED"
        );
        assert_eq!(
            classify_error("429 Too Many Requests").code,
            "PI_RATE_LIMITED"
        );
        assert_eq!(
            classify_error("RESOURCE_EXHAUSTED: quota exceeded").code,
            "PI_RATE_LIMITED"
        );
        // A 400 model-support error mentions "per-user quota" but is not a
        // throttling response; it must stay a generic provider error.
        assert_eq!(
            classify_error("400 Model gemini-9-nope is not supported for per-user quota requests.")
                .code,
            "PI_PROVIDER_ERROR"
        );
        assert_eq!(
            classify_error("500 internal error").code,
            "PI_PROVIDER_ERROR"
        );
    }

    #[test]
    fn error_stop_reason_fails_the_turn_and_surfaces_the_message() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s3", &[]);
        let mut tailer = Tailer::new("s3");
        tailer.start_offset(root.path());
        let error = json!({
            "role": "assistant",
            "content": [],
            "stopReason": "error",
            "errorMessage": "invalid_grant: reauthorize Google AI Ultra",
        });
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line("assistant", error, "2026-12-11T08:00:04.000Z")
                )
                .as_bytes(),
            )
            .unwrap();
        let terminal = tailer.poll(root.path()).unwrap().terminal;
        assert!(matches!(
            terminal,
            Some(Terminal::Failed(Failure {
                code: "PI_AUTH_EXPIRED",
                ..
            }))
        ));
    }

    #[test]
    fn partial_lines_wait_for_their_newline() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s4", &[]);
        let mut tailer = Tailer::new("s4");
        tailer.start_offset(root.path());
        let record = session_line(
            "assistant",
            assistant("stop", "late"),
            "2026-12-11T08:00:05.000Z",
        );
        let (head, tail) = record.split_at(10);
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(head.as_bytes())
            .unwrap();
        assert!(tailer.poll(root.path()).unwrap().terminal.is_none());
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(format!("{tail}\n").as_bytes())
            .unwrap();
        assert_eq!(
            tailer.poll(root.path()).unwrap().terminal,
            Some(Terminal::Completed("late".into()))
        );
    }

    #[test]
    fn reattach_ignores_terminal_records_from_before_the_execution_start() {
        let root = tempfile::tempdir().unwrap();
        write_session(
            root.path(),
            "s5",
            &[
                session_line(
                    "assistant",
                    assistant("stop", "parent turn"),
                    "2026-12-11T08:00:01.000Z",
                ),
                session_line(
                    "assistant",
                    assistant("stop", "child turn"),
                    "2026-12-11T08:00:05.000Z",
                ),
            ],
        );
        assert_eq!(
            terminal_after(root.path(), "s5", Some("2026-12-11T08:00:04.000Z")),
            Some(Terminal::Completed("child turn".into()))
        );
        assert_eq!(
            terminal_after(root.path(), "s5", Some("2026-12-11T08:00:06.000Z")),
            None
        );
        assert_eq!(terminal_after(root.path(), "s5", None), None);
    }

    #[test]
    fn reattach_reports_a_failed_child_turn() {
        let root = tempfile::tempdir().unwrap();
        let error = json!({
            "role": "assistant",
            "content": [],
            "stopReason": "error",
            "errorMessage": "429 rate limited",
        });
        write_session(
            root.path(),
            "s6",
            &[session_line("assistant", error, "2026-12-11T08:00:05.000Z")],
        );
        assert!(matches!(
            terminal_after(root.path(), "s6", Some("2026-12-11T08:00:04.000Z")),
            Some(Terminal::Failed(Failure {
                code: "PI_RATE_LIMITED",
                ..
            }))
        ));
    }
}
