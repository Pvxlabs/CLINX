//! Lightweight CLI driver for the Loop two-tier Supervisor Harness.
//!
//! Usage:
//!   loop-supervisor triage "<waiting_prompt>"
//!   loop-supervisor run [--cwd <dir>] "<local_task_prompt>"
//!   loop-supervisor supervise [--cwd <dir>] "<waiting_prompt>"

use loop_decision_kernel::engine::shell_exec::{Manager as ShellExecManager, default_child_path};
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
            "USAGE: loop-supervisor <triage|run|supervise> [--cwd <dir>] <text>".to_owned(),
        );
    };

    let mut cwd = std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| ".".to_owned());
    let mut rest = Vec::new();
    while let Some(arg) = args.next() {
        if arg == "--cwd" {
            cwd = args
                .next()
                .ok_or_else(|| "MISSING_CWD_VALUE".to_owned())?;
        } else {
            rest.push(arg);
        }
    }
    let text = rest.join(" ").trim().to_owned();
    let config = SupervisorConfig::load();
    let shell = Arc::new(ShellExecManager::new(default_shell_log_dir(), default_child_path()));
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

fn default_shell_log_dir() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(|h| std::path::PathBuf::from(h).join(".local/share/loop/shell-exec"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-shell-exec"))
}
