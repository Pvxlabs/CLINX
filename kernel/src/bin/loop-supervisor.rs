//! Lightweight CLI driver for the Loop two-tier Supervisor Harness, JEV router,
//! and cross-host shared memory store.
//!
//! Usage:
//!   loop-supervisor usage
//!   loop-supervisor route [--workspace <dir>] [--project <name>] [--host <name>] "<prompt>"
//!   loop-supervisor escalate --provider <claude|agy> [--model <m>] [--effort <e>] [--failures <n>] [--broad] [<error>]
//!   loop-supervisor memory-read [--project <name>] [--bucket <decisions|research>] [--limit <n>] [<query>]
//!   loop-supervisor memory-write [--project <name>] [--bucket <decisions|research>] [--host <name>] [--task <tsk>] [--no-sync] "<text>"
//!   loop-supervisor memory-sync [--peer <alias>]
//!   loop-supervisor triage "<waiting_prompt>"
//!   loop-supervisor run [--cwd <dir>] "<local_task_prompt>"
//!   loop-supervisor supervise [--cwd <dir>] "<waiting_prompt>"

use loop_decision_kernel::engine::memory;
use loop_decision_kernel::engine::shell_exec::{Manager as ShellExecManager, default_child_path};
use loop_decision_kernel::engine::supervisor::router::{EscalationRequest, RouteRequest};
use loop_decision_kernel::engine::supervisor::{SupervisorConfig, SupervisorHarness};
use serde_json::json;
use std::sync::Arc;

fn main() {
    if let Err(err) = run() {
        eprintln!("loop-supervisor error: {err}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let mut args = std::env::args().skip(1);
    let Some(cmd) = args.next() else {
        return Err(
            "USAGE: loop-supervisor <usage|route|escalate|memory-read|memory-write|memory-sync|triage|run|supervise> [options] <text>".to_owned(),
        );
    };

    let mut cwd = std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| ".".to_owned());
    let mut workspace: Option<String> = None;
    let mut project: Option<String> = None;
    let mut host: Option<String> = None;
    let mut provider: Option<String> = None;
    let mut model: Option<String> = None;
    let mut effort: Option<String> = None;
    let mut failures: u32 = 1;
    let mut broad = false;
    let mut bucket: Option<String> = None;
    let mut task_ref: Option<String> = None;
    let mut limit: usize = 20;
    let mut peer: Option<String> = None;
    let mut no_sync = false;
    let mut rest = Vec::new();

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--cwd" => cwd = next_val(&mut args, "MISSING_CWD_VALUE")?,
            "--workspace" => workspace = Some(next_val(&mut args, "MISSING_WORKSPACE_VALUE")?),
            "--project" => project = Some(next_val(&mut args, "MISSING_PROJECT_VALUE")?),
            "--host" => host = Some(next_val(&mut args, "MISSING_HOST_VALUE")?),
            "--provider" => provider = Some(next_val(&mut args, "MISSING_PROVIDER_VALUE")?),
            "--model" => model = Some(next_val(&mut args, "MISSING_MODEL_VALUE")?),
            "--effort" => effort = Some(next_val(&mut args, "MISSING_EFFORT_VALUE")?),
            "--failures" => {
                failures = next_val(&mut args, "MISSING_FAILURES_VALUE")?
                    .parse::<u32>()
                    .map_err(|_| "INVALID_FAILURES_VALUE".to_owned())?;
            }
            "--broad" => broad = true,
            "--bucket" => bucket = Some(next_val(&mut args, "MISSING_BUCKET_VALUE")?),
            "--task" => task_ref = Some(next_val(&mut args, "MISSING_TASK_VALUE")?),
            "--limit" => {
                limit = next_val(&mut args, "MISSING_LIMIT_VALUE")?
                    .parse::<usize>()
                    .map_err(|_| "INVALID_LIMIT_VALUE".to_owned())?;
            }
            "--peer" => peer = Some(next_val(&mut args, "MISSING_PEER_VALUE")?),
            "--no-sync" => no_sync = true,
            "--prompt" | "--text" => rest.push(next_val(&mut args, "MISSING_TEXT_VALUE")?),
            _ => rest.push(arg),
        }
    }

    let text = rest.join(" ").trim().to_owned();
    let config = SupervisorConfig::load();
    let shell = Arc::new(ShellExecManager::new(
        default_shell_log_dir(),
        default_child_path(),
    ));
    let harness = SupervisorHarness::from_config(config, shell);
    let session_id = format!("loop-sup-{}", std::process::id());

    match cmd.as_str() {
        "usage" => {
            let outcome = harness.usage_report();
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        "route" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let decision = harness.route_task(RouteRequest {
                prompt: text,
                workspace,
                project,
                host,
                opencode_rolling_remaining_pct: None,
            });
            println!(
                "{}",
                serde_json::to_string_pretty(&decision).map_err(|e| e.to_string())?
            );
        }
        "escalate" => {
            let decision = harness.escalate_task(&EscalationRequest {
                current_provider: provider.unwrap_or_else(|| "claude".to_owned()),
                current_model: model,
                current_effort: effort,
                failure_count: failures,
                error_summary: (!text.is_empty()).then_some(text),
                broad_implementation: broad,
            });
            println!(
                "{}",
                serde_json::to_string_pretty(&decision).map_err(|e| e.to_string())?
            );
        }
        "memory-read" => {
            let summary = memory::read_summary_json(
                &memory::memory_root(),
                project.as_deref(),
                bucket.as_deref(),
                (!text.is_empty()).then_some(text.as_str()),
                limit.clamp(1, 100),
            );
            println!(
                "{}",
                serde_json::to_string_pretty(&summary).map_err(|e| e.to_string())?
            );
        }
        "memory-write" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let root = memory::memory_root();
            let host_label = host.unwrap_or_else(|| {
                if cfg!(target_os = "macos") {
                    "imac".to_owned()
                } else {
                    "p620".to_owned()
                }
            });
            let entry = memory::append_entry(
                &root,
                project.as_deref(),
                bucket.as_deref().unwrap_or("decisions"),
                &host_label,
                task_ref.as_deref(),
                &text,
            )?;
            let synced = if no_sync {
                None
            } else {
                peer.or_else(memory::default_sync_peer)
                    .and_then(|p| memory::sync_with_peer(&root, &p).ok())
            };
            println!(
                "{}",
                serde_json::to_string_pretty(&json!({"entry": entry, "synced": synced}))
                    .map_err(|e| e.to_string())?
            );
        }
        "memory-sync" => {
            let target_peer = peer
                .or_else(memory::default_sync_peer)
                .ok_or_else(|| "MEMORY_SYNC_PEER_REQUIRED".to_owned())?;
            let report = memory::sync_with_peer(&memory::memory_root(), &target_peer)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&report).map_err(|e| e.to_string())?
            );
        }
        "triage" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let outcome = harness.triage_waiting_input(json!(text))?;
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        "run" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let outcome = harness.run_local_task(&session_id, &text, &cwd)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        "supervise" => {
            if text.is_empty() {
                return Err("EMPTY_INPUT_TEXT".to_owned());
            }
            let outcome = harness.supervise_waiting_input(&session_id, json!(text), &cwd)?;
            println!(
                "{}",
                serde_json::to_string_pretty(&outcome).map_err(|e| e.to_string())?
            );
        }
        other => {
            return Err(format!("UNKNOWN_SUBCOMMAND:{other}"));
        }
    }
    Ok(())
}

fn next_val(args: &mut impl Iterator<Item = String>, err: &str) -> Result<String, String> {
    args.next().ok_or_else(|| err.to_owned())
}

fn default_shell_log_dir() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(|h| std::path::PathBuf::from(h).join(".local/share/loop/shell-exec"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-shell-exec"))
}
