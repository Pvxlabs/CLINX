//! Adapter construction for the headless (`stdio`) providers.
//!
//! Claude runs the native `claude` CLI by default (falling back to the
//! `claude-go` wrapper only when `claude` is missing). The native binary needs
//! `--permission-mode bypassPermissions` for headless stream-json turns; a
//! wrapper already supplies it, so the flags are not duplicated. `agy` uses
//! its own login state. `pi` is tmux-only and has no stdio adapter here; an
//! explicit `execution_mode=stdio` request fails closed as unsupported. The
//! engine never injects credentials.

use crate::{
    engine::{EngineConfig, Result, model},
    provider_adapter::{
        PermissionPolicy, ProviderAdapter,
        claude_stream::{ClaudeStreamAdapter, ClaudeStreamProfile},
        gemini_cli::{GeminiCliAdapter, GeminiCliProfile},
    },
};
use std::path::Path;

pub fn build(
    provider: &str,
    config: &EngineConfig,
    workspace: &Path,
    model: Option<&str>,
    task_ref: &str,
    execution_ref: &str,
) -> Result<Box<dyn ProviderAdapter>> {
    let env = |base: &[(String, String)]| {
        with_managed_env(
            base,
            &config.child_path(),
            task_ref,
            execution_ref,
            config.db_path.as_path(),
        )
    };
    match provider {
        "claude" => {
            let (clean_model, clean_effort) = model::split_model_effort(model);
            // Empty for wrappers (they inject their own flags); a native
            // `claude` needs the permission mode or headless tool use stalls
            // on approval prompts.
            let mut extra_args = config.claude_bare_args();
            if let Some(effort) = clean_effort {
                extra_args.push("--effort".into());
                extra_args.push(effort.to_owned());
            }
            Ok(Box::new(ClaudeStreamAdapter::new(ClaudeStreamProfile {
                bin: config.claude_bin.clone(),
                cwd: workspace.to_path_buf(),
                extra_args,
                env: env(&config.claude_env),
                model: clean_model.map(str::to_owned),
                permission_policy: PermissionPolicy::Allow,
            })))
        }
        "agy" => {
            let (clean_model, clean_effort) = model::split_model_effort(model);
            let mut extra_args = Vec::new();
            if let Some(effort) = clean_effort
                && !clean_model.is_some_and(|model| model.contains("orchestrator"))
            {
                extra_args.push("--effort".into());
                extra_args.push(effort.to_owned());
            }
            Ok(Box::new(GeminiCliAdapter::new(GeminiCliProfile {
                provider_id: "agy".into(),
                bin: config.agy_bin.clone(),
                extra_args,
                env: env(&config.agy_env),
                cwd: workspace.to_path_buf(),
                resume_arg: Some("--conversation".into()),
                model_arg: Some("--model".into()),
            })))
        }
        other => Err(format!("PROVIDER_UNSUPPORTED:{other}")),
    }
}

/// Always hand the child a PATH that can find `claude`/`agy` (unless the
/// operator supplied an explicit PATH override) plus the managed-job identity:
/// `LOOP_TASK_REF` keeps the external observer from re-adopting the process,
/// and `LOOP_TASK_REF` / `LOOP_EXECUTION_REF` / `LOOP_ENGINE_DB` let the
/// agent's `loop-job` calls attach jobs to the right task and database.
fn with_managed_env(
    env: &[(String, String)],
    path: &str,
    task_ref: &str,
    execution_ref: &str,
    db_path: &Path,
) -> Vec<(String, String)> {
    let mut env = env.to_vec();
    if !env.iter().any(|(key, _)| key.eq_ignore_ascii_case("PATH")) {
        env.push(("PATH".into(), path.to_owned()));
    }
    for key in ["LOOP_TASK_REF", "LOOP_EXECUTION_REF", "LOOP_ENGINE_DB"] {
        env.retain(|(name, _)| name != key);
    }
    env.push(("LOOP_TASK_REF".into(), task_ref.to_owned()));
    env.push(("LOOP_EXECUTION_REF".into(), execution_ref.to_owned()));
    env.push((
        "LOOP_ENGINE_DB".into(),
        db_path.to_string_lossy().into_owned(),
    ));
    env
}
