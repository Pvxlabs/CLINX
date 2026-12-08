//! Fake Claude Agent SDK stream-json CLI used by engine tests.
//!
//! Mimics `claude -p --input-format stream-json --output-format stream-json`:
//! answers the initialize control request, replies to each user message with
//! one assistant message and a terminal `result`.
//!
//! `FIXTURE_STREAM_MODE`:
//!   eager - assistant then result success (default).
//!   slow  - assistant, wait 1200 ms, then result success.
//!   hang  - assistant then never completes.
//!   error - terminal result with is_error.
//!
//! Test infrastructure only; never launched by a runtime dispatch path.
use serde_json::{Value, json};
use std::io::{BufRead, Write};

fn send(out: &mut impl Write, msg: Value) {
    let mut line = serde_json::to_string(&msg).unwrap();
    line.push('\n');
    let _ = out.write_all(line.as_bytes());
    let _ = out.flush();
}

fn main() {
    let mode = std::env::var("FIXTURE_STREAM_MODE").unwrap_or_else(|_| "eager".into());
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|argument| argument == "--version") {
        println!("claude-fixture 0.0.0");
        return;
    }
    let session_id = args
        .windows(2)
        .find(|pair| pair[0] == "--session-id" || pair[0] == "--resume")
        .map(|pair| pair[1].clone())
        .unwrap_or_else(|| "fixture-session-1".into());
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();

    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(msg) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        match msg["type"].as_str().unwrap_or("") {
            "control_request" => {
                send(
                    &mut out,
                    json!({
                        "type": "control_response",
                        "response": {
                            "subtype": "success",
                            "request_id": msg["request_id"],
                            "response": {"commands": []},
                        },
                        "session_id": session_id,
                    }),
                );
            }
            "user" => {
                let text = msg["message"]["content"]
                    .as_str()
                    .unwrap_or("")
                    .chars()
                    .take(120)
                    .collect::<String>();
                send(
                    &mut out,
                    json!({
                        "type": "assistant",
                        "message": {
                            "role": "assistant",
                            "content": [{"type": "text", "text": "working"}],
                        },
                        "session_id": session_id,
                    }),
                );
                if mode == "hang" {
                    loop {
                        std::thread::sleep(std::time::Duration::from_secs(3600));
                    }
                }
                if mode == "slow" {
                    std::thread::sleep(std::time::Duration::from_millis(1200));
                }
                let (subtype, is_error, result) = if mode == "error" {
                    ("error_during_execution", true, String::new())
                } else {
                    ("success", false, format!("FIXTURE_ECHO:{text}\n"))
                };
                send(
                    &mut out,
                    json!({
                        "type": "result",
                        "subtype": subtype,
                        "is_error": is_error,
                        "result": result,
                        "session_id": session_id,
                        "duration_ms": 10,
                        "num_turns": 1,
                    }),
                );
            }
            _ => {}
        }
    }
}
