//! Fake stream-json CLI used exclusively by `provider_adapter_gemini_cli`
//! contract tests. Mimics the agy `--input-format/--output-format
//! stream-json` wire: emits `init` at startup, answers each
//! `{"event":"user",...}` stdin line with `step_update` notifications and a
//! terminal `result`.
//!
//! Behavior is selected by `FIXTURE_STREAM_MODE`:
//!   eager  - step_update ACTIVE/DONE then result status SUCCESS.
//!   hang   - step_update ACTIVE then never completes (interrupt testing).
//!   slow   - step_update ACTIVE/DONE, wait 1200 ms, then result SUCCESS.
//!   error  - result status ERROR.
//!
//! `--conversation <id>` is echoed back as `conversation_id` so resume
//! fencing can be tested. This binary is test infrastructure; it is never
//! launched by runtime dispatch paths.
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
        println!("agy-fixture 0.0.0");
        return;
    }
    let conversation_id = args
        .windows(2)
        .find(|w| w[0] == "--conversation")
        .map(|w| w[1].clone())
        .unwrap_or_else(|| "fixture-conv-1".into());
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();

    send(
        &mut out,
        json!({"event":"init","conversation_id":conversation_id,
               "init":{"cwd":".","tools":[],"permission_mode":"request-review"}}),
    );

    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(msg) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if msg["event"] != "user" {
            continue;
        }
        let text = msg["message"]["content"]
            .as_str()
            .unwrap_or("")
            .chars()
            .take(120)
            .collect::<String>();
        send(
            &mut out,
            json!({"event":"step_update","step_update":{
                "conversation_id":conversation_id,"step_index":0,
                "state":"ACTIVE","step_type":"agent_response",
                "text_delta":"working"}}),
        );
        if mode == "hang" {
            loop {
                std::thread::sleep(std::time::Duration::from_secs(3600));
            }
        }
        if mode == "slow" {
            std::thread::sleep(std::time::Duration::from_millis(1200));
        }
        send(
            &mut out,
            json!({"event":"step_update","step_update":{
                "conversation_id":conversation_id,"step_index":0,
                "state":"DONE","step_type":"agent_response",
                "text_delta":"done","duration_seconds":0.01,
                "usage":{"input_tokens":1,"output_tokens":1,
                         "thinking_tokens":0,"cache_read_tokens":0,
                         "total_tokens":2}}}),
        );
        let result = if mode == "error" {
            json!({"conversation_id":conversation_id,"status":"ERROR",
                   "response":"","error":"fixture failure",
                   "duration_seconds":0.01,"num_turns":1,
                   "usage":{"input_tokens":0,"output_tokens":0,
                            "thinking_tokens":0,"cache_read_tokens":0,
                            "total_tokens":0},
                   "finished_reason":"error"})
        } else {
            json!({"conversation_id":conversation_id,"status":"SUCCESS",
                   "response":format!("FIXTURE_ECHO:{text}\n"),
                   "duration_seconds":0.01,"num_turns":1,
                   "usage":{"input_tokens":1,"output_tokens":1,
                            "thinking_tokens":0,"cache_read_tokens":0,
                            "total_tokens":2}})
        };
        send(&mut out, json!({"event":"result","result":result}));
    }
}
