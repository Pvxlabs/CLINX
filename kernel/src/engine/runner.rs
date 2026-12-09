//! One task execution: build an adapter, drive one turn, persist normalized
//! evidence, honour cancellation and write the terminal state.

use crate::{
    engine::{
        EngineConfig, Result, Store,
        model::{self, TaskRow},
        providers,
        store::Finish,
        tmux_runner,
    },
    provider_adapter::{Correlation, NormalizedEvent, OperationContext},
};
use serde_json::{Value, json};
use std::{
    path::PathBuf,
    time::{Duration, Instant},
};

const OBSERVE_SLICE_MS: u64 = 500;
const CANCEL_GRACE: Duration = Duration::from_secs(10);
const RESULT_TEXT_LIMIT: usize = 32 * 1024;

enum Terminal {
    Completed {
        result_status: String,
        result_text: String,
    },
    Cancelled,
    Failed {
        code: String,
        message: String,
    },
}

pub fn run(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
) -> Result<()> {
    let effective = store.refresh_effective_prompt(&task.task_ref)?;
    if task.execution_mode == model::MODE_TMUX {
        return tmux_runner::run(store, config, task, execution_ref, &effective);
    }
    let workspace = PathBuf::from(&task.workspace);
    let (clean_model, _) = model::split_model_effort(task.model.as_deref());
    let mut adapter = providers::build(
        &task.provider,
        config,
        &workspace,
        task.model.as_deref(),
        &task.task_ref,
        execution_ref,
    )?;
    adapter.handshake()?;
    let session = adapter.create_session(&task.task_ref, &task.workspace, clean_model)?;
    store.mark_execution_running(
        &task.task_ref,
        execution_ref,
        &session.provider_handle,
        session.connection_generation,
    )?;
    let context = OperationContext {
        execution_id: execution_ref.to_owned(),
        attempt_id: "1".into(),
        session_id: session.loop_session_id.clone(),
        operation_id: execution_ref.to_owned(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    };
    let accepted = adapter.start_turn(&session, &context, &Value::String(effective))?;
    store.append_event(
        &task.task_ref,
        Some(execution_ref),
        "provider.turn.accepted",
        "exact",
        None,
        &json!({"outcome": format!("{accepted:?}")}),
    )?;

    let mut cancel_sent = false;
    let mut cancel_deadline: Option<Instant> = None;
    let mut last_touch = Instant::now();
    let terminal = loop {
        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            let _ = adapter.interrupt(&session, &context);
            cancel_sent = true;
            cancel_deadline = Some(Instant::now() + CANCEL_GRACE);
        }
        if cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ = adapter.close();
            break Terminal::Cancelled;
        }
        match adapter.observe(&session, &context, OBSERVE_SLICE_MS) {
            Ok(events) => {
                for event in &events {
                    persist_event(store, task, execution_ref, event);
                }
                if !events.is_empty() && last_touch.elapsed() >= Duration::from_millis(500) {
                    let _ = store.touch(&task.task_ref);
                    last_touch = Instant::now();
                }
                if events.iter().any(|event| event.cancel_observed) {
                    break Terminal::Cancelled;
                }
                if let Some(event) = events.iter().find(|event| event.terminal_observed) {
                    break classify(&task.provider, &event.payload);
                }
            }
            Err(code) => {
                if cancel_sent {
                    break Terminal::Cancelled;
                }
                break Terminal::Failed {
                    code: code.clone(),
                    message: code,
                };
            }
        }
    };
    let _ = adapter.close();

    let finish = match terminal {
        Terminal::Completed {
            result_status,
            result_text,
        } => Finish {
            state: model::TASK_COMPLETED,
            result_status: Some(result_status),
            result_text: Some(bounded_text(&result_text)),
            error_code: None,
            error_message: None,
        },
        Terminal::Cancelled => Finish {
            state: model::TASK_CANCELLED,
            result_status: Some("CANCELLED".into()),
            result_text: None,
            error_code: None,
            error_message: None,
        },
        Terminal::Failed { code, message } => Finish {
            state: model::TASK_FAILED,
            result_status: Some("FAILED".into()),
            result_text: None,
            error_code: Some(code),
            error_message: Some(bounded_text(&message)),
        },
    };
    // False-completion guard: the provider turn ended, but managed jobs it
    // launched are still alive. Park the task instead of reporting PASS.
    if finish.state == model::TASK_COMPLETED && store.has_active_jobs(&task.task_ref)? {
        store.set_waiting_jobs(&task.task_ref, execution_ref)?;
        return Ok(());
    }
    store.finish(&task.task_ref, execution_ref, finish)
}

pub(super) fn persist_event(
    store: &Store,
    task: &TaskRow,
    execution_ref: &str,
    event: &NormalizedEvent,
) {
    let kind = normalize_kind(&event.kind);
    if kind == "provider.system.thinking_tokens" {
        return;
    }
    let correlation = match event.correlation {
        Correlation::Exact => "exact",
        Correlation::Unknown => "unknown",
        Correlation::Mismatch => "mismatch",
        Correlation::Stale => "stale",
    };
    // Never persist provider credential keys even if a provider echoes them.
    let payload = model::public_json(event.payload.clone());
    let _ = store.append_event(
        &task.task_ref,
        Some(execution_ref),
        &kind,
        correlation,
        None,
        &payload,
    );
}

fn normalize_kind(kind: &str) -> String {
    match kind {
        "result" | "turn.result" => "provider.result".into(),
        "session.init" => "provider.session.init".into(),
        other if other.starts_with("provider.") => other.to_owned(),
        other => format!("provider.{other}"),
    }
}

fn classify(provider: &str, payload: &Value) -> Terminal {
    if payload["event"] == "result" {
        // agy / Gemini CLI stream-json terminal event.
        let result = &payload["result"];
        let status = result["status"].as_str().unwrap_or("");
        let text = result["response"].as_str().unwrap_or("").to_owned();
        if status.eq_ignore_ascii_case("SUCCESS") {
            Terminal::Completed {
                result_status: "PASS".into(),
                result_text: text,
            }
        } else {
            Terminal::Failed {
                code: format!(
                    "PROVIDER_{}",
                    if status.is_empty() { "ERROR" } else { status }
                ),
                message: result["error"]
                    .as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| text),
            }
        }
    } else {
        // Claude Agent SDK stream-json terminal `result` message.
        let is_error = payload["is_error"] == true;
        let text = match &payload["result"] {
            Value::String(text) => text.clone(),
            Value::Null => String::new(),
            other => other.to_string(),
        };
        if is_error {
            Terminal::Failed {
                code: payload["subtype"]
                    .as_str()
                    .map(|subtype| format!("PROVIDER_{}", subtype.to_ascii_uppercase()))
                    .unwrap_or_else(|| "PROVIDER_ERROR".into()),
                message: text,
            }
        } else {
            let _ = provider;
            Terminal::Completed {
                result_status: "PASS".into(),
                result_text: text,
            }
        }
    }
}

pub(super) fn bounded_text(text: &str) -> String {
    if text.len() <= RESULT_TEXT_LIMIT {
        return text.to_owned();
    }
    let mut end = RESULT_TEXT_LIMIT;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}\n…[truncated]", &text[..end])
}
