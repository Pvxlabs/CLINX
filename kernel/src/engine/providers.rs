//! Adapter construction for the two qualified providers.
//!
//! Claude always runs through the `claude-go` wrapper so the LiteLLM route and
//! permission mode stay identical to an interactive session. `agy` uses its
//! own login state. The engine never injects credentials.

use crate::{
    engine::EngineConfig,
    provider::Result,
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
) -> Result<Box<dyn ProviderAdapter>> {
    match provider {
        "claude" => Ok(Box::new(ClaudeStreamAdapter::new(ClaudeStreamProfile {
            bin: config.claude_bin.clone(),
            cwd: workspace.to_path_buf(),
            extra_args: Vec::new(),
            env: config.claude_env.clone(),
            model: model.map(str::to_owned),
            // The wrapper already runs --permission-mode bypassPermissions.
            permission_policy: PermissionPolicy::Allow,
        }))),
        "agy" => Ok(Box::new(GeminiCliAdapter::new(GeminiCliProfile {
            provider_id: "agy".into(),
            bin: config.agy_bin.clone(),
            extra_args: Vec::new(),
            env: config.agy_env.clone(),
            cwd: workspace.to_path_buf(),
            resume_arg: Some("--conversation".into()),
            model_arg: Some("--model".into()),
        }))),
        other => Err(format!("PROVIDER_UNSUPPORTED:{other}")),
    }
}
