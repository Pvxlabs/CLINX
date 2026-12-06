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
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
};

pub const SOURCE: &str = "transcript";

#[derive(Default)]
pub struct Batch {
    pub events: Vec<NormalizedEvent>,
    pub end_turn: bool,
    pub end_turn_text: String,
    pub grew: bool,
}

pub struct Tailer {
    session_id: String,
    path: Option<PathBuf>,
    offset: u64,
    receipt: u64,
    last_text: Option<String>,
}

impl Tailer {
    pub fn new(session_id: &str) -> Self {
        Self {
            session_id: session_id.to_owned(),
            path: None,
            offset: 0,
            receipt: 0,
            last_text: None,
        }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn last_text(&self) -> Option<&str> {
        self.last_text.as_deref()
    }

    /// Record the current end of the transcript as the turn start offset.
    /// Missing files start at zero; the session id is fresh per execution.
    pub fn start_offset(&mut self, root: &Path) {
        if let Some(path) = locate(root, &self.session_id) {
            let len = std::fs::metadata(&path).map(|meta| meta.len()).unwrap_or(0);
            self.path = Some(path);
            self.offset = len;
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
            Err(_) => return Ok(Batch::default()),
        };
        let len = file.metadata().map(|meta| meta.len()).unwrap_or(0);
        if len < self.offset {
            // A new file at the same path: re-read from the beginning.
            self.offset = 0;
        }
        if len == self.offset {
            return Ok(Batch::default());
        }
        let mut bytes = Vec::new();
        file.seek(SeekFrom::Start(self.offset))
            .map_err(|_| "TRANSCRIPT_READ_FAILED")?;
        file.read_to_end(&mut bytes)
            .map_err(|_| "TRANSCRIPT_READ_FAILED")?;
        let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') else {
            // Keep the partial line for the next poll.
            return Ok(Batch::default());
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
        if record["isSidechain"] == true {
            return;
        }
        match record["type"].as_str().unwrap_or("") {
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
                    batch.end_turn_text = turn_text.join("\n");
                    if let Some(event) = batch.events.iter_mut().last() {
                        event.terminal_observed = true;
                    }
                }
            }
            "user" => {
                match &record["message"]["content"] {
                    Value::String(text) => {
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
