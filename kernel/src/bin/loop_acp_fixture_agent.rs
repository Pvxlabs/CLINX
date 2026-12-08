//! Fake ACP agent used exclusively by `provider_adapter_acp` contract tests.
//! Speaks newline-delimited JSON-RPC 2.0 on stdio. Behavior is selected by
//! `FAKE_ACP_MODE`:
//!   eager       - session/prompt emits two session/update notifications then
//!                 a stopReason=end_turn response.
//!   cancel_wait - session/prompt emits one update and holds the response
//!                 until session/cancel arrives, then responds cancelled.
//!   load_replay - session/load replays one historical update, then responds.
//!
//! This binary is test infrastructure; it is never launched by runtime
//! dispatch paths.
use serde_json::{Value, json};
use std::io::{BufRead, Write};

const SESSION_ID: &str = "fake-acp-session-1";

fn send(out: &mut impl Write, msg: Value) {
    let mut line = serde_json::to_string(&msg).unwrap();
    line.push('\n');
    let _ = out.write_all(line.as_bytes());
    let _ = out.flush();
}

fn respond(out: &mut impl Write, id: &Value, result: Value) {
    send(out, json!({"id": id, "jsonrpc": "2.0", "result": result}));
}

fn update(out: &mut impl Write, kind: &str, extra: Value) {
    let mut u = json!({"sessionUpdate": kind});
    if let Value::Object(map) = extra {
        for (k, v) in map {
            u[k] = v;
        }
    }
    send(
        out,
        json!({"method": "session/update",
               "params": {"sessionId": SESSION_ID, "update": u}}),
    );
}

fn main() {
    let mode = std::env::var("FAKE_ACP_MODE").unwrap_or_else(|_| "eager".into());
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();
    let mut prompt_id: Option<Value> = None;
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(msg) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let method = msg["method"].as_str().unwrap_or("");
        let id = msg.get("id").cloned().unwrap_or(Value::Null);
        match method {
            "initialize" => respond(
                &mut out,
                &id,
                json!({"protocolVersion": 1,
                       "agentCapabilities": {"loadSession": true,
                           "promptCapabilities": {"image": false}},
                       "agentInfo": {"name": "fake-acp", "version": "0.0.1"}}),
            ),
            "session/new" => respond(&mut out, &id, json!({"sessionId": SESSION_ID})),
            "session/load" => {
                update(
                    &mut out,
                    "user_message_chunk",
                    json!({"content": {"type": "text", "text": "replayed"}}),
                );
                respond(&mut out, &id, json!({}));
            }
            "session/prompt" => {
                prompt_id = Some(id.clone());
                update(
                    &mut out,
                    "agent_message_chunk",
                    json!({"content": {"type": "text", "text": "working"}}),
                );
                if mode == "eager" {
                    update(
                        &mut out,
                        "tool_call",
                        json!({"toolCallId": "tc-1", "title": "fake tool",
                               "kind": "execute", "status": "completed"}),
                    );
                    if let Some(pid) = prompt_id.take() {
                        respond(&mut out, &pid, json!({"stopReason": "end_turn"}));
                    }
                }
            }
            "session/cancel" => {
                if let Some(pid) = prompt_id.take() {
                    respond(&mut out, &pid, json!({"stopReason": "cancelled"}));
                }
            }
            _ => {}
        }
    }
}
