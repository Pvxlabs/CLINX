//! Native interactive `claude` execution inside a tmux PTY.
//!
//! The scheduler claims a task, this runner replaces the placeholder pane with
//! the provider process, injects the prompt through a 0600 file and watches the
//! provider's JSONL transcript for the turn's `end_turn` record. Completion is
//! transcript evidence, never a guess from the screen; `capture-pane` is only a
//! last-resort result fallback.

use crate::{
    engine::{
        EngineConfig, Result, Store, agy_hooks, model, runner, tmux, transcript,
        model::TaskRow,
        store::Finish,
    },
    provider_adapter::NormalizedEvent,
};
use serde_json::json;
use std::{
    path::Path,
    time::{Duration, Instant},
};

const POLL: Duration = Duration::from_millis(250);
const READY_DEADLINE: Duration = Duration::from_secs(30);
/// The interactive screen must stay stable this long before the prompt paste.
const READY_STABLE: Duration = Duration::from_millis(500);
const PANE_TAIL_LINES: usize = 8;
const PANE_TAIL_BYTES: usize = 500;
/// Markers of the interactive main view. The splash banner and an unrendered
/// pane deliberately do not count: injecting into those loses the prompt.
const READY_MARKERS: [&str; 4] = [
    "bypass permissions",
    "? for shortcuts",
    "shift+tab",
    "│ >",
];
const TRUST_DIALOG_MARKERS: [&str; 2] = ["Quick safety check", "Yes, I trust this folder"];
/// `agy` main view. `? for shortcuts` is shared with `claude`; `CTX:` and the
/// mode banner are agy-specific but kept as independent alternatives.
const AGY_READY_MARKERS: [&str; 3] = ["? for shortcuts", "CTX:", "Auto mode:"];
const AGY_TRUST_DIALOG_MARKERS: [&str; 2] = [
    "Do you trust the contents of this project?",
    "Yes, I trust this folder",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Screen {
    /// Workspace trust prompt. `highlight_on_yes` reports whether the `❯`
    /// cursor already sits on "Yes, I trust this folder".
    TrustDialog { highlight_on_yes: bool },
    /// Interactive main view; safe to paste the prompt after a stable pause.
    Ready,
    /// Blank, splash, or transitional frame; keep waiting.
    Waiting,
}

enum Terminal {
    Completed { result_text: String, source: &'static str },
    Cancelled,
    Failed { code: String, message: String },
}

/// Build the interactive provider argv. A native `claude` gets
/// `--permission-mode bypassPermissions` (plus an optional operator-supplied
/// `--settings`); a `claude-go` wrapper already supplies both and must not
/// receive them twice.
pub fn build_argv(config: &EngineConfig, model: Option<&str>, session_id: &str) -> Vec<String> {
    let mut argv = vec![config.claude_bin.clone()];
    argv.extend(config.claude_bare_args());
    argv.push("--session-id".into());
    argv.push(session_id.to_owned());
    if let Some(model) = model.filter(|value| !value.is_empty()) {
        argv.push("--model".into());
        argv.push(model.to_owned());
    }
    argv
}

/// Interactive `agy` argv. The session-only `--settings` pre-trusts exactly
/// this workspace and keeps tool calls auto-approved; nothing is persisted to
/// the user's global settings. `--dangerously-skip-permissions` is required for
/// unattended execution but, as measured on agy 1.5.25, does **not** bypass the
/// workspace trust dialog; the settings file is what avoids that stall.
pub fn build_agy_argv(config: &EngineConfig, model: Option<&str>, workspace: &Path) -> Vec<String> {
    let mut argv = vec![config.agy_bin.clone()];
    let settings = json!({
        "trustedWorkspaces": [workspace.to_string_lossy()],
        "toolPermission": "always-proceed",
    });
    argv.push("--settings".into());
    argv.push(settings.to_string());
    argv.push("--dangerously-skip-permissions".into());
    if let Some(model) = model.filter(|value| !value.is_empty()) {
        argv.push("--model".into());
        argv.push(model.to_owned());
    }
    argv
}

fn pane_env(config: &EngineConfig, task: &TaskRow, session: &str) -> Vec<(String, String)> {
    let mut env = config.tmux_env_for(&task.provider);
    env.push(("CLINX_TASK_REF".into(), task.task_ref.clone()));
    env.push(("CLINX_TMUX_SESSION".into(), session.to_owned()));
    env
}

pub fn run(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
) -> Result<()> {
    let Some(session) = task.tmux_session.clone() else {
        return Err("TMUX_SESSION_MISSING".into());
    };
    if task.provider == "agy" {
        return run_agy(store, config, task, execution_ref, effective_prompt, &session);
    }
    run_claude(store, config, task, execution_ref, effective_prompt, &session)
}

fn run_claude(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
    session: &str,
) -> Result<()> {
    let env = pane_env(config, task, session);
    tmux::ensure_placeholder(&config.tmux_bin, session, &task.task_ref, &env)?;
    let session_id = crate::provider_adapter::random_uuid()?;
    let prompt_path = tmux::write_prompt(&config.prompt_dir, &task.task_ref, effective_prompt)?;
    let argv = build_argv(config, task.model.as_deref(), &session_id);
    let mut tailer = transcript::Tailer::new(&session_id);
    tailer.start_offset(&config.transcript_root);

    tmux::respawn(
        &config.tmux_bin,
        session,
        Path::new(&task.workspace),
        &argv,
        &env,
    )?;
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    store.mark_tmux_running(
        &task.task_ref,
        execution_ref,
        session,
        pane.pane_id.as_deref(),
        pane.pane_pid,
    )?;
    store.append_event(
        &task.task_ref,
        Some(execution_ref),
        "provider.tmux.launch",
        "exact",
        None,
        &json!({
            "source": "tmux",
            "tmux_session": session,
            "session_id": session_id,
            "argv": argv,
            "prompt_file": prompt_path,
        }),
    )?;

    let mut cancel_sent = false;
    let mut cancel_deadline: Option<Instant> = None;
    let mut last_activity = Instant::now();
    let mut injected = false;
    let mut trust_handled = false;
    let mut ready_since: Option<Instant> = None;
    let ready_deadline = Instant::now() + READY_DEADLINE;

    let terminal = loop {
        if !injected {
            if store.is_cancel_requested(&task.task_ref)? {
                let _ = tmux::send_escape(&config.tmux_bin, session);
                let _ = tmux::set_pane_option(&config.tmux_bin, session, "@clx_cancelled", "1");
                let _ = tmux::kill_pane(&config.tmux_bin, session);
                break Terminal::Cancelled;
            }
            if Instant::now() >= ready_deadline {
                break Terminal::Failed {
                    code: "PROVIDER_START_TIMEOUT".into(),
                    message: "claude TUI did not become ready".into(),
                };
            }
            if pane_is_dead(&config.tmux_bin, session) {
                break early_exit(store, config, task, execution_ref, session);
            }
            match screen_state(&config.tmux_bin, session) {
                // Never paste into the workspace trust prompt: the default
                // choice is "No, exit" and an Enter there kills the provider.
                Screen::TrustDialog { highlight_on_yes } => {
                    ready_since = None;
                    if !trust_handled {
                        let highlight_move = if highlight_on_yes {
                            Ok(())
                        } else {
                            tmux::send_down(&config.tmux_bin, session)
                        };
                        if let Err(error) = highlight_move {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        if let Err(error) = tmux::send_enter(&config.tmux_bin, session) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        trust_handled = true;
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.trust_accepted",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "highlight_on_yes": highlight_on_yes,
                                "action": if highlight_on_yes { "enter" } else { "down+enter" },
                            }),
                        )?;
                    }
                }
                Screen::Ready => {
                    let now = Instant::now();
                    let stable = ready_since
                        .is_some_and(|since| now.duration_since(since) >= READY_STABLE);
                    if stable {
                        if let Err(error) = tmux::inject_prompt(
                            &config.tmux_bin,
                            session,
                            &task.task_ref,
                            &prompt_path,
                        ) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        injected = true;
                        ready_since = None;
                        last_activity = Instant::now();
                        let _ = store.touch(&task.task_ref);
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.prompt_injected",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "prompt_file": prompt_path,
                                "bytes": effective_prompt.len(),
                            }),
                        )?;
                    } else if ready_since.is_none() {
                        ready_since = Some(now);
                    }
                }
                Screen::Waiting => ready_since = None,
            }
            std::thread::sleep(POLL);
            continue;
        }

        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            let _ = tmux::send_escape(&config.tmux_bin, session);
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({"source": "tmux", "grace_s": config.tmux_cancel_grace_s}),
            )?;
            cancel_sent = true;
            cancel_deadline = Some(
                Instant::now() + Duration::from_secs(config.tmux_cancel_grace_s),
            );
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ = tmux::set_pane_option(&config.tmux_bin, session, "@clx_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let batch = tailer.poll(&config.transcript_root)?;
        if batch.grew {
            last_activity = Instant::now();
            for event in &batch.events {
                persist(store, task, execution_ref, event);
            }
            if !batch.events.is_empty() {
                let _ = store.touch(&task.task_ref);
            }
        }

        if batch.end_turn {
            let mut source = "transcript";
            let mut text = batch.end_turn_text.clone();
            if text.trim().is_empty() {
                text = tailer.last_text().unwrap_or("").to_owned();
            }
            if text.trim().is_empty() {
                text = tmux::capture(&config.tmux_bin, session).unwrap_or_default();
                source = "screen";
            }
            break Terminal::Completed {
                result_text: text,
                source,
            };
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }

        if config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": "transcript",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no transcript activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(&config.tmux_bin, session, "@clx_finished_at", &model::now());
    let finish = match terminal {
        Terminal::Completed {
            result_text,
            source,
        } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.result",
                "exact",
                None,
                &json!({
                    "source": source,
                    "result_status": "PASS",
                    "text": result_text,
                }),
            )?;
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some(runner::bounded_text(&result_text)),
                error_code: None,
                error_message: None,
            }
        }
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
            error_message: Some(runner::bounded_text(&message)),
        },
    };
    store.finish(&task.task_ref, execution_ref, finish)
}

/// Native interactive `agy` turn.
///
/// Evidence comes from `~/.gemini/config/hooks.json` -> `CLINX_HOOK_SINK`:
/// `SessionStart` provides the conversation id (written to
/// `executions.provider_handle`) and `Stop` terminates the turn. The transcript
/// named by `Stop` is authoritative for the result text; `capture-pane` is only
/// used when the transcript cannot be read. Missing hooks fail closed.
fn run_agy(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
    session: &str,
) -> Result<()> {
    let sink = agy_hooks::sink_path(&config.agy_hook_root, &task.task_ref)?;
    let mut env = pane_env(config, task, session);
    env.push(("CLINX_HOOK_SINK".into(), sink.to_string_lossy().into_owned()));
    tmux::ensure_placeholder(&config.tmux_bin, session, &task.task_ref, &env)?;
    let prompt_path = tmux::write_prompt(&config.prompt_dir, &task.task_ref, effective_prompt)?;
    let workspace = Path::new(&task.workspace);
    let argv = build_agy_argv(config, task.model.as_deref(), workspace);
    tmux::respawn(&config.tmux_bin, session, workspace, &argv, &env)?;
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    store.mark_tmux_running(
        &task.task_ref,
        execution_ref,
        session,
        pane.pane_id.as_deref(),
        pane.pane_pid,
    )?;
    store.append_event(
        &task.task_ref,
        Some(execution_ref),
        "provider.tmux.launch",
        "exact",
        None,
        &json!({
            "source": "tmux",
            "provider": "agy",
            "tmux_session": session,
            "argv": argv,
            "prompt_file": prompt_path,
            "hook_sink": sink,
        }),
    )?;

    let mut tailer = agy_hooks::Tailer::new(sink);
    let mut session_start: Option<agy_hooks::HookRecord> = None;
    let mut conversation: Option<String> = None;
    let mut transcript_path: Option<std::path::PathBuf> = None;
    let mut transcript_len = 0u64;
    let mut injected = false;
    let mut trust_handled = false;
    let mut ready_since: Option<Instant> = None;
    let started = Instant::now();
    let ready_deadline = started + READY_DEADLINE;
    let hook_deadline = started + Duration::from_secs(config.agy_hook_grace_s);
    let mut last_activity = Instant::now();
    let mut cancel_sent = false;
    let mut cancel_deadline: Option<Instant> = None;

    let terminal = 'outer: loop {
        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            // `agy` exits a running turn on Ctrl-C; a bare Escape is handled by
            // its modal UI instead of the turn.
            let _ = tmux::send_key(&config.tmux_bin, session, "C-c");
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "signal": "C-c",
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            cancel_sent = true;
            cancel_deadline =
                Some(Instant::now() + Duration::from_secs(config.tmux_cancel_grace_s));
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ = tmux::set_pane_option(&config.tmux_bin, session, "@clx_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }
        // `agy` may exit on Ctrl-C before the grace deadline; that is still a
        // cancellation, not a provider failure.
        if cancel_sent && pane_is_dead(&config.tmux_bin, session) {
            let _ = tmux::set_pane_option(&config.tmux_bin, session, "@clx_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let records = tailer.poll()?;
        if !records.is_empty() {
            last_activity = Instant::now();
            let _ = store.touch(&task.task_ref);
        }
        // A long turn may run many tool calls between the two hooks; growing
        // transcript bytes are the activity signal the claude runner gets from
        // its JSONL tail.
        if let Some(path) = transcript_path.as_deref()
            && let Ok(meta) = std::fs::metadata(path)
        {
            if meta.len() > transcript_len {
                transcript_len = meta.len();
                last_activity = Instant::now();
            }
        }
        for record in records {
            // A requested cancellation wins over any later hook evidence.
            if cancel_sent {
                continue;
            }
            match record.event.as_str() {
                agy_hooks::EVENT_SESSION_START => {
                    if session_start.is_some() {
                        continue;
                    }
                    if !agy_hooks::workspace_matches(&record, workspace) {
                        let tail = tmux::capture_tail(
                            &config.tmux_bin,
                            session,
                            PANE_TAIL_LINES,
                            PANE_TAIL_BYTES,
                        );
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.error",
                            "exact",
                            None,
                            &json!({
                                "source": "hook",
                                "error_code": "AGY_WORKSPACE_MISMATCH",
                                "cwd": record.cwd,
                                "workspace_paths": record.workspace_paths,
                                "pane_tail": tail,
                            }),
                        )?;
                        let mut message = format!(
                            "agy SessionStart workspace mismatch (cwd={:?}, workspace={})",
                            record.cwd, task.workspace
                        );
                        if !tail.is_empty() {
                            message.push('\n');
                            message.push_str(&tail);
                        }
                        break 'outer Terminal::Failed {
                            code: "AGY_WORKSPACE_MISMATCH".into(),
                            message,
                        };
                    }
                    conversation = record.conversation_id.clone();
                    if let Some(handle) = conversation.as_deref() {
                        store.set_provider_handle(execution_ref, handle)?;
                    }
                    store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.hook.session_start",
                        "exact",
                        None,
                        &json!({
                            "source": "hook",
                            "conversation_id": conversation,
                            "cwd": record.cwd,
                            "model": record.model_name,
                            "transcript_path": record.transcript_path,
                        }),
                    )?;
                    transcript_path = record.transcript_path.clone();
                    if let Some(path) = transcript_path.as_deref() {
                        transcript_len =
                            std::fs::metadata(path).map(|meta| meta.len()).unwrap_or(0);
                    }
                    session_start = Some(record);
                }
                agy_hooks::EVENT_STOP => {
                    if cancel_sent {
                        continue;
                    }
                    if let (Some(expected), Some(actual)) =
                        (conversation.as_deref(), record.conversation_id.as_deref())
                        && expected != actual
                    {
                        continue;
                    }
                    store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.hook.stop",
                        "exact",
                        None,
                        &json!({
                            "source": "hook",
                            "conversation_id": record.conversation_id,
                            "termination_reason": record.termination_reason,
                            "fully_idle": record.fully_idle,
                            "transcript_path": record.transcript_path,
                        }),
                    )?;
                    if record.failed() {
                        let message = record
                            .error
                            .clone()
                            .unwrap_or_else(|| "agy reported a provider error".into());
                        break 'outer Terminal::Failed {
                            code: "AGY_STOP_ERROR".into(),
                            message: runner::bounded_text(&message),
                        };
                    }
                    // A per-step stop can arrive before the whole turn is
                    // idle; only a terminal stop may finish the task.
                    if !record.fully_idle && record.termination_reason.is_none() {
                        continue;
                    }
                    let mut source = agy_hooks::SOURCE;
                    let mut text = record
                        .transcript_path
                        .as_deref()
                        .and_then(agy_hooks::last_assistant_text)
                        .unwrap_or_default();
                    if text.trim().is_empty() {
                        text = tmux::capture_tail(
                            &config.tmux_bin,
                            session,
                            PANE_TAIL_LINES,
                            PANE_TAIL_BYTES,
                        );
                        source = "screen";
                    }
                    break 'outer Terminal::Completed {
                        result_text: text,
                        source,
                    };
                }
                _ => {}
            }
        }

        if !injected {
            if Instant::now() >= ready_deadline {
                break Terminal::Failed {
                    code: "PROVIDER_START_TIMEOUT".into(),
                    message: "agy TUI did not become ready".into(),
                };
            }
            if pane_is_dead(&config.tmux_bin, session) {
                break early_exit(store, config, task, execution_ref, session);
            }
            match agy_screen_state(&config.tmux_bin, session) {
                Screen::TrustDialog { highlight_on_yes } => {
                    ready_since = None;
                    if !trust_handled {
                        // `agy` defaults to "Yes, I trust this folder"; unlike
                        // claude the safe Enter is first when the cursor is on
                        // the trust option.
                        let highlight_move = if highlight_on_yes {
                            Ok(())
                        } else {
                            tmux::send_down(&config.tmux_bin, session)
                        };
                        if let Err(error) = highlight_move {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        if let Err(error) = tmux::send_enter(&config.tmux_bin, session) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        trust_handled = true;
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.trust_accepted",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "provider": "agy",
                                "highlight_on_yes": highlight_on_yes,
                                "action": if highlight_on_yes { "enter" } else { "down+enter" },
                            }),
                        )?;
                    }
                }
                Screen::Ready => {
                    let now = Instant::now();
                    let stable = ready_since
                        .is_some_and(|since| now.duration_since(since) >= READY_STABLE);
                    if stable {
                        if let Err(error) = tmux::inject_prompt(
                            &config.tmux_bin,
                            session,
                            &task.task_ref,
                            &prompt_path,
                        ) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        injected = true;
                        ready_since = None;
                        last_activity = Instant::now();
                        let _ = store.touch(&task.task_ref);
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.prompt_injected",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "provider": "agy",
                                "prompt_file": prompt_path,
                                "bytes": effective_prompt.len(),
                            }),
                        )?;
                    } else if ready_since.is_none() {
                        ready_since = Some(now);
                    }
                }
                Screen::Waiting => ready_since = None,
            }
            std::thread::sleep(POLL);
            continue;
        }

        if session_start.is_none() && Instant::now() >= hook_deadline {
            let tail =
                tmux::capture_tail(&config.tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.error",
                "exact",
                None,
                &json!({
                    "source": "hook",
                    "error_code": "AGY_HOOK_UNAVAILABLE",
                    "grace_s": config.agy_hook_grace_s,
                    "pane_tail": tail,
                }),
            )?;
            let mut message = format!(
                "agy SessionStart hook missing after {}s",
                config.agy_hook_grace_s
            );
            if !tail.is_empty() {
                message.push('\n');
                message.push_str(&tail);
            }
            break Terminal::Failed {
                code: "AGY_HOOK_UNAVAILABLE".into(),
                message,
            };
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }

        if config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": "hook",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no agy hook activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(&config.tmux_bin, session, "@clx_finished_at", &model::now());
    finish_terminal(store, task, execution_ref, terminal)
}

fn finish_terminal(
    store: &Store,
    task: &TaskRow,
    execution_ref: &str,
    terminal: Terminal,
) -> Result<()> {
    let finish = match terminal {
        Terminal::Completed {
            result_text,
            source,
        } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.result",
                "exact",
                None,
                &json!({
                    "source": source,
                    "result_status": "PASS",
                    "text": result_text,
                }),
            )?;
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some(runner::bounded_text(&result_text)),
                error_code: None,
                error_message: None,
            }
        }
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
            error_message: Some(runner::bounded_text(&message)),
        },
    };
    store.finish(&task.task_ref, execution_ref, finish)
}

fn early_exit(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    session: &str,
) -> Terminal {
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    let _ = store.record_pane_dead(
        &task.task_ref,
        execution_ref,
        pane.pane_dead_status,
        pane.pane_dead_signal.as_deref(),
    );
    // The real cause (untrusted folder, bad flag, crash banner) is only on the
    // pane; without it `clinx_get_task` shows an opaque exit status.
    let tail = tmux::capture_tail(&config.tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
    let mut message = format!(
        "provider exited before end_turn (status={:?}, signal={:?})",
        pane.pane_dead_status, pane.pane_dead_signal
    );
    if !tail.is_empty() {
        message.push('\n');
        message.push_str(&tail);
    }
    store.append_event(
        &task.task_ref,
        Some(execution_ref),
        "provider.error",
        "exact",
        None,
        &json!({
            "source": "tmux",
            "error_code": "PROVIDER_EXITED_EARLY",
            "exit_code": pane.pane_dead_status,
            "signal": pane.pane_dead_signal,
            "pane_tail": tail,
        }),
    ).ok();
    Terminal::Failed {
        code: "PROVIDER_EXITED_EARLY".into(),
        message,
    }
}

fn persist(store: &Store, task: &TaskRow, execution_ref: &str, event: &NormalizedEvent) {
    runner::persist_event(store, task, execution_ref, event);
}

fn pane_is_dead(bin: &str, session: &str) -> bool {
    tmux::pane_state(bin, session)
        .map(|state| state.pane_dead)
        .unwrap_or(false)
}

fn screen_state(bin: &str, session: &str) -> Screen {
    let Ok(screen) = tmux::capture(bin, session) else {
        return Screen::Waiting;
    };
    classify_screen(&screen)
}

fn agy_screen_state(bin: &str, session: &str) -> Screen {
    let Ok(screen) = tmux::capture(bin, session) else {
        return Screen::Waiting;
    };
    classify_agy_screen(&screen)
}

fn classify_agy_screen(screen: &str) -> Screen {
    if AGY_TRUST_DIALOG_MARKERS
        .iter()
        .all(|marker| screen.contains(marker))
    {
        return Screen::TrustDialog {
            highlight_on_yes: trust_highlight_on_yes(screen),
        };
    }
    if AGY_READY_MARKERS.iter().any(|marker| screen.contains(marker)) {
        return Screen::Ready;
    }
    Screen::Waiting
}

/// Classify a `capture-pane -p` snapshot. Trust detection is checked first so
/// a dialog is never mistaken for the main view.
fn classify_screen(screen: &str) -> Screen {
    if is_trust_dialog(screen) {
        return Screen::TrustDialog {
            highlight_on_yes: trust_highlight_on_yes(screen),
        };
    }
    if READY_MARKERS.iter().any(|marker| screen.contains(marker)) {
        return Screen::Ready;
    }
    Screen::Waiting
}

fn is_trust_dialog(screen: &str) -> bool {
    TRUST_DIALOG_MARKERS
        .iter()
        .all(|marker| screen.contains(marker))
}

/// The selected option is drawn with a leading `❯` (or `>` on terminals that
/// fold the glyph). Only a cursor on the trust option means Enter is safe;
/// anything else needs one Down first.
fn trust_highlight_on_yes(screen: &str) -> bool {
    screen.lines().any(|line| {
        let line = line.trim_start_matches(|character: char| {
            character.is_whitespace() || character == '│' || character == '|'
        });
        let selected =
            line.starts_with('❯') || line.starts_with('>') || line.starts_with('»');
        selected && line.contains("Yes, I trust this folder")
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(bin: &str) -> EngineConfig {
        EngineConfig::for_tests(
            std::path::PathBuf::from("/tmp/engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            bin.into(),
            "agy".into(),
        )
    }

    #[test]
    fn wrapper_argv_leaves_permission_flags_to_claude_go() {
        let argv = build_argv(&config("/home/u/.local/bin/claude-go"), None, "sid-1");
        assert_eq!(argv[0], "/home/u/.local/bin/claude-go");
        assert!(!argv.iter().any(|arg| arg == "--permission-mode"));
        assert!(argv.windows(2).any(|pair| pair == ["--session-id", "sid-1"]));
    }

    #[test]
    fn bare_claude_gets_permission_mode_and_optional_settings() {
        let mut config = config("/home/u/.local/bin/claude");
        config.claude_settings = Some("/tmp/settings.json".into());
        let argv = build_argv(&config, Some("m1"), "sid-2");
        assert!(argv.windows(2).any(|pair| pair == ["--permission-mode", "bypassPermissions"]));
        assert!(argv.windows(2).any(|pair| pair == ["--settings", "/tmp/settings.json"]));
        assert!(argv.windows(2).any(|pair| pair == ["--model", "m1"]));
        assert!(argv.windows(2).any(|pair| pair == ["--session-id", "sid-2"]));
    }

    #[test]
    fn agy_argv_pre_trusts_only_the_task_workspace() {
        let mut config = config("/home/u/.local/bin/claude");
        config.agy_bin = "/home/u/.local/bin/agy".into();
        let argv = build_agy_argv(&config, Some("m2"), Path::new("/work/dev/demo"));
        assert_eq!(argv[0], "/home/u/.local/bin/agy");
        let settings_at = argv
            .iter()
            .position(|arg| arg == "--settings")
            .expect("settings flag");
        let settings: serde_json::Value =
            serde_json::from_str(&argv[settings_at + 1]).expect("inline settings JSON");
        assert_eq!(settings["trustedWorkspaces"][0], "/work/dev/demo");
        assert_eq!(settings["toolPermission"], "always-proceed");
        assert!(argv.iter().any(|arg| arg == "--dangerously-skip-permissions"));
        assert!(argv.windows(2).any(|pair| pair == ["--model", "m2"]));
    }

    #[test]
    fn agy_screen_classification_prefers_trust_then_ready() {
        let trust = "Do you trust the contents of this project?\n> Yes, I trust this folder\n  No, exit";
        assert!(matches!(
            classify_agy_screen(trust),
            Screen::TrustDialog {
                highlight_on_yes: true
            }
        ));
        let ready = "> Auto mode: edits & safe commands auto-approved\n? for shortcuts\nCTX: 1%";
        assert!(matches!(classify_agy_screen(ready), Screen::Ready));
        assert!(matches!(classify_agy_screen("starting"), Screen::Waiting));
    }
}
