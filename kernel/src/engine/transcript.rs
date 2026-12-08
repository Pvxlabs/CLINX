//! Incremental reader for `~/.claude/projects/*/<session-id>.jsonl`.
//!
//! The native interactive `claude` process appends one JSON record per line.
//! We remember a byte offset per execution, parse only complete new lines and
//! map them onto `NormalizedEvent` so evidence has the same shape as the
//! headless adapter. Every payload carries `source: "transcript"`.

use crate::{
    engine::Result,
    provider_adapter::{Correlation, NormalizedEvent},
};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

pub const SOURCE: &str = "transcript";
/// A single poll reads at most this much so an adopted long transcript cannot
/// stall the observer's 2s scan loop.
pub const MAX_READ_BYTES: u64 = 1_048_576;

fn modified_unix(metadata: &std::fs::Metadata) -> Option<u64> {
    metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_secs())
}

#[derive(Default)]
pub struct Batch {
    pub events: Vec<NormalizedEvent>,
    /// Any end-of-turn record was observed in this poll (execution completion).
    pub end_turn: bool,
    pub end_turn_text: String,
    /// The newest meaningful record is an end-of-turn assistant message. This
    /// distinguishes "currently idle" from "an old turn ended earlier".
    pub last_end_turn: bool,
    pub grew: bool,
}

pub struct Tailer {
    session_id: String,
    path: Option<PathBuf>,
    offset: u64,
    receipt: u64,
    last_text: Option<String>,
    /// Newest meaningful record overall, not just within the current poll.
    /// Metadata (system/meta/sidechain) records never flip this.
    last_end_turn: bool,
    /// Tool calls still waiting for their `tool_result`. A turn cannot be idle
    /// while a tool call is outstanding.
    pending_tools: HashSet<String>,
    /// Transcript `mtime`. The observer evaluates it on every scan so a turn
    /// whose final record was not `end_turn` still goes idle after silence.
    last_modified_unix: Option<u64>,
}

impl Tailer {
    pub fn new(session_id: &str) -> Self {
        Self {
            session_id: session_id.to_owned(),
            path: None,
            offset: 0,
            receipt: 0,
            last_text: None,
            last_end_turn: false,
            pending_tools: HashSet::new(),
            last_modified_unix: None,
        }
    }

    /// Read a session that was already running before the observer adopted it.
    /// The first poll starts at byte zero; each poll stays bounded by
    /// [`MAX_READ_BYTES`], so a long history catches up over several scans.
    pub fn from_start(session_id: &str) -> Self {
        Self::new(session_id)
    }

    /// Resume a persisted external transcript offset.
    pub fn with_offset(session_id: &str, offset: u64) -> Self {
        let mut tailer = Self::new(session_id);
        tailer.offset = offset;
        tailer
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn last_text(&self) -> Option<&str> {
        self.last_text.as_deref()
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// The newest meaningful record is an `end_turn` assistant message.
    pub fn last_end_turn(&self) -> bool {
        self.last_end_turn
    }

    /// An assistant `tool_use` is still awaiting its `tool_result`.
    pub fn pending_tool_use(&self) -> bool {
        !self.pending_tools.is_empty()
    }

    /// Transcript `mtime` in whole seconds since the Unix epoch.
    pub fn last_modified_unix(&self) -> Option<u64> {
        self.last_modified_unix
    }

    /// Record the current end of the transcript as the turn start offset.
    /// Missing files start at zero; the session id is fresh per execution.
    pub fn start_offset(&mut self, root: &Path) {
        if let Some(path) = locate(root, &self.session_id) {
            let metadata = std::fs::metadata(&path).ok();
            let len = metadata.as_ref().map(|meta| meta.len()).unwrap_or(0);
            self.last_modified_unix = metadata.as_ref().and_then(modified_unix);
            self.path = Some(path);
            self.offset = len;
        }
    }

    /// State carried across polls. A no-growth poll must still expose the newest
    /// meaningful record and the file clock; otherwise a session whose final
    /// record was not read as `end_turn` would stay `RUNNING` forever.
    fn unchanged(&self) -> Batch {
        Batch {
            last_end_turn: self.last_end_turn,
            ..Batch::default()
        }
    }

    pub fn poll(&mut self, root: &Path) -> Result<Batch> {
        if self.path.is_none() {
            self.path = locate(root, &self.session_id);
        }
        let Some(path) = self.path.clone() else {
            return Ok(Batch::default());
        };
        let mut file = match File::open(&path) {
            Ok(file) => file,
            // The transcript may be replaced between locate and open.
            Err(_) => {
                self.last_modified_unix = None;
                return Ok(self.unchanged());
            }
        };
        let metadata = file.metadata().ok();
        let len = metadata.as_ref().map(|meta| meta.len()).unwrap_or(0);
        self.last_modified_unix = metadata.as_ref().and_then(modified_unix);
        if len < self.offset {
            // A new file at the same path: re-read from the beginning.
            self.offset = 0;
            self.last_end_turn = false;
            self.pending_tools.clear();
        }
        if len == self.offset {
            return Ok(self.unchanged());
        }
        let mut bytes = Vec::new();
        let available = len.saturating_sub(self.offset);
        let budget = available.min(MAX_READ_BYTES);
        file.seek(SeekFrom::Start(self.offset))
            .map_err(|_| "TRANSCRIPT_READ_FAILED")?;
        file.take(budget)
            .read_to_end(&mut bytes)
            .map_err(|_| "TRANSCRIPT_READ_FAILED")?;
        let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') else {
            // A line longer than the read budget can never be parsed; drop the
            // oversize chunk instead of wedging the tailer. A partial line at
            // EOF is kept for the next poll.
            if budget == MAX_READ_BYTES && available > budget {
                self.offset += bytes.len() as u64;
            }
            return Ok(self.unchanged());
        };
        let complete = &bytes[..=last_newline];
        self.offset += complete.len() as u64;
        let text = String::from_utf8_lossy(complete);
        let mut batch = Batch {
            grew: true,
            ..Batch::default()
        };
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            let Ok(record) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            self.map_record(&record, &mut batch);
        }
        batch.last_end_turn = self.last_end_turn;
        Ok(batch)
    }

    fn event(&mut self, kind: &str, payload: Value) -> NormalizedEvent {
        self.receipt += 1;
        NormalizedEvent {
            receipt_id: format!("transcript-{}", self.receipt),
            provider_id: "claude".into(),
            connection_generation: 1,
            kind: kind.into(),
            correlation: Correlation::Exact,
            cursor: Some(format!("transcript:{}", self.receipt)),
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        }
    }

    fn map_record(&mut self, record: &Value, batch: &mut Batch) {
        if record["sessionId"].as_str() != Some(self.session_id.as_str()) {
            return;
        }
        if record["isSidechain"] == true || record["isMeta"] == true {
            return;
        }
        let record_type = record["type"].as_str().unwrap_or("");
        if matches!(
            record_type,
            "cost-state" | "summary" | "file-history-snapshot"
        ) || (record_type == "system" && record["subtype"].as_str() == Some("away_summary"))
        {
            return;
        }
        match record_type {
            "assistant" => {
                let message = &record["message"];
                let stop_reason = message["stop_reason"].as_str().unwrap_or("");
                let mut turn_text = Vec::new();
                if let Some(blocks) = message["content"].as_array() {
                    for block in blocks {
                        match block["type"].as_str().unwrap_or("") {
                            "text" => {
                                let text = block["text"].as_str().unwrap_or("");
                                turn_text.push(text.to_owned());
                                self.last_text = Some(text.to_owned());
                                let event = self.event(
                                    "assistant.message",
                                    json!({
                                        "source": SOURCE,
                                        "type": "text",
                                        "text": text,
                                        "stop_reason": stop_reason,
                                        "model": message["model"],
                                    }),
                                );
                                batch.events.push(event);
                            }
                            "thinking" => {
                                let event = self.event(
                                    "assistant.thinking",
                                    json!({
                                        "source": SOURCE,
                                        "type": "thinking",
                                        "thinking": block["thinking"],
                                    }),
                                );
                                batch.events.push(event);
                            }
                            "tool_use" => {
                                if let Some(id) = block["id"].as_str() {
                                    self.pending_tools.insert(id.to_owned());
                                }
                                let event = self.event(
                                    "assistant.tool_use",
                                    json!({
                                        "source": SOURCE,
                                        "type": "tool_use",
                                        "id": block["id"],
                                        "name": block["name"],
                                        "input": block["input"],
                                    }),
                                );
                                batch.events.push(event);
                            }
                            other => {
                                let event = self.event(
                                    "assistant.content",
                                    json!({
                                        "source": SOURCE,
                                        "type": other,
                                        "block": block,
                                    }),
                                );
                                batch.events.push(event);
                            }
                        }
                    }
                }
                if stop_reason == "end_turn" {
                    batch.end_turn = true;
                    self.last_end_turn = true;
                    batch.last_end_turn = true;
                    batch.end_turn_text = turn_text.join("\n");
                    if let Some(event) = batch.events.iter_mut().last() {
                        event.terminal_observed = true;
                    }
                } else {
                    self.last_end_turn = false;
                    batch.last_end_turn = false;
                }
            }
            "user" => {
                self.last_end_turn = false;
                batch.last_end_turn = false;
                match &record["message"]["content"] {
                    Value::String(text) => {
                        // A typed prompt starts a new turn; tool calls from the
                        // previous one can no longer be outstanding.
                        self.pending_tools.clear();
                        let event = self.event(
                            "user.message",
                            json!({"source": SOURCE, "type": "text", "text": text}),
                        );
                        batch.events.push(event);
                    }
                    Value::Array(blocks) => {
                        for block in blocks {
                            match block["type"].as_str().unwrap_or("") {
                                "tool_result" => {
                                    if let Some(id) = block["tool_use_id"].as_str() {
                                        self.pending_tools.remove(id);
                                    }
                                    let event = self.event(
                                        "user.tool_result",
                                        json!({
                                            "source": SOURCE,
                                            "type": "tool_result",
                                            "tool_use_id": block["tool_use_id"],
                                            "is_error": block["is_error"],
                                            "content": block["content"],
                                        }),
                                    );
                                    batch.events.push(event);
                                }
                                "text" => {
                                    let event = self.event(
                                        "user.message",
                                        json!({
                                            "source": SOURCE,
                                            "type": "text",
                                            "text": block["text"],
                                        }),
                                    );
                                    batch.events.push(event);
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
            "system" => {
                let event = self.event(
                    "system.event",
                    json!({
                        "source": SOURCE,
                        "subtype": record["subtype"],
                    }),
                );
                batch.events.push(event);
            }
            _ => {}
        }
    }
}

/// Find `<uuid>.jsonl` under any project directory. The project slug is a
/// function of cwd, so a scan is more robust than reconstructing it.
pub fn locate(root: &Path, session_id: &str) -> Option<PathBuf> {
    let file = format!("{session_id}.jsonl");
    let entries = std::fs::read_dir(root).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let candidate = path.join(&file);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Test/qualification helper: append records to a transcript path.
#[cfg(test)]
pub fn append(path: &Path, records: &[Value]) -> Result<()> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|_| "TRANSCRIPT_WRITE_FAILED")?;
    }
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .map_err(|_| "TRANSCRIPT_WRITE_FAILED")?;
    for record in records {
        writeln!(file, "{record}").map_err(|_| "TRANSCRIPT_WRITE_FAILED")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("proj")).unwrap();
        dir
    }

    #[test]
    fn only_complete_lines_are_parsed_and_end_turn_is_detected() {
        let dir = root();
        let session = "11111111-2222-4333-8444-555555555555";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[json!({
                "type": "assistant",
                "sessionId": session,
                "message": {
                    "content": [{"type": "text", "text": "hello"}],
                    "stop_reason": "end_turn"
                }
            })],
        )
        .unwrap();
        let mut tailer = Tailer::new(session);
        tailer.start_offset(dir.path());
        // start_offset points past the existing line, so replay from zero.
        let mut fresh = Tailer::new(session);
        let batch = fresh.poll(dir.path()).unwrap();
        assert!(batch.end_turn);
        assert_eq!(batch.end_turn_text, "hello");
        assert_eq!(fresh.last_text(), Some("hello"));
        assert_eq!(batch.events[0].kind, "assistant.message");
        assert_eq!(batch.events[0].payload["source"], SOURCE);

        let empty = fresh.poll(dir.path()).unwrap();
        assert!(!empty.grew);
    }

    #[test]
    fn partial_line_waits_for_its_newline() {
        use std::io::Write;
        let dir = root();
        let session = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        let mut file = File::create(&path).unwrap();
        write!(
            file,
            "{{\"type\":\"assistant\",\"sessionId\":\"{session}\",\"message\":{{\"content\":[]"
        )
        .unwrap();
        file.flush().unwrap();
        let mut tailer = Tailer::new(session);
        assert!(!tailer.poll(dir.path()).unwrap().grew);
        writeln!(file, "}}}}").unwrap();
        drop(file);
        assert!(tailer.poll(dir.path()).unwrap().grew);
    }
}
