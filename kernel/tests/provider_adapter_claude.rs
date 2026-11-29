//! Live qualification for ClaudeCodeStreamJsonAdapter against the real
//! `claude` CLI on P620 (launched through `claude-deepseek`, which injects
//! the DeepSeek Anthropic endpoint credentials).
//!
//! This test is opt-in: it runs only when `CLINX_CLAUDE_LIVE=1` is set and
//! spends real provider quota. Default `cargo test` runs skip it. Evidence
//! class: LIVE_CLI_QUALIFICATION, not canonical runtime authorization.
use clinx_decision_kernel::provider_adapter::claude_stream::{
    ClaudeStreamAdapter, ClaudeStreamProfile,
};
use clinx_decision_kernel::provider_adapter::{Outcome, PermissionPolicy, ProviderAdapter};
use serde_json::json;
use std::time::{Duration, Instant};

fn live_enabled() -> bool {
    std::env::var("CLINX_CLAUDE_LIVE").is_ok()
}

fn profile(cwd: &std::path::Path) -> ClaudeStreamProfile {
    ClaudeStreamProfile {
        bin: "claude-deepseek".into(),
        cwd: cwd.to_path_buf(),
        extra_args: vec!["--permission-mode".into(), "bypassPermissions".into()],
        env: vec![],
        model: None,
        permission_policy: PermissionPolicy::Allow,
    }
}

fn ctx(
    session: &clinx_decision_kernel::provider_adapter::ProviderSessionRef,
    op: &str,
) -> clinx_decision_kernel::provider_adapter::OperationContext {
    clinx_decision_kernel::provider_adapter::OperationContext {
        execution_id: "exec-live".into(),
        attempt_id: "attempt-live".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: op.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

fn observe_until_terminal(
    adapter: &mut ClaudeStreamAdapter,
    session: &clinx_decision_kernel::provider_adapter::ProviderSessionRef,
    c: &clinx_decision_kernel::provider_adapter::OperationContext,
    budget: Duration,
) -> Vec<clinx_decision_kernel::provider_adapter::NormalizedEvent> {
    let mut all = Vec::new();
    let deadline = Instant::now() + budget;
    loop {
        let remain = deadline.saturating_duration_since(Instant::now());
        if remain.is_zero() {
            panic!("observe budget exhausted without terminal result");
        }
        let events = adapter
            .observe(session, c, remain.as_millis() as u64)
            .unwrap();
        let terminal = events.iter().any(|e| e.terminal_observed);
        all.extend(events);
        if terminal {
            return all;
        }
    }
}

#[test]
fn claude_stream_json_live_qualification() {
    if !live_enabled() {
        eprintln!("SKIP: set CLINX_CLAUDE_LIVE=1 to run live Claude qualification");
        return;
    }
    let work = std::env::temp_dir().join(format!("clinx-claude-live-{}", std::process::id()));
    std::fs::create_dir_all(&work).unwrap();
    let mut adapter = ClaudeStreamAdapter::new(profile(&work));

    let caps = adapter.handshake().expect("handshake");
    assert_eq!(caps.provider_id, "claude-code");
    assert_eq!(
        caps.state("session.prompt"),
        clinx_decision_kernel::provider_adapter::CapabilityState::Supported
    );
    assert!(caps.provider_version.is_some(), "init must report model");

    let session = adapter
        .create_session("clinx-live-sess", work.to_str().unwrap(), None)
        .expect("create_session");
    assert!(!session.provider_handle.is_empty());

    // Turn 1: trivial prompt, full observe to terminal result.
    let c1 = ctx(&session, "op-1");
    let outcome = adapter
        .start_turn(
            &session,
            &c1,
            &json!("Reply with exactly: CLINX_ADAPTER_OK"),
        )
        .unwrap();
    assert_eq!(outcome, Outcome::Accepted);
    let events = observe_until_terminal(&mut adapter, &session, &c1, Duration::from_secs(180));
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    assert_eq!(
        terminal.correlation,
        clinx_decision_kernel::provider_adapter::Correlation::Exact
    );
    let result_text = terminal.payload["result"].as_str().unwrap_or("");
    assert!(
        result_text.contains("CLINX_ADAPTER_OK"),
        "unexpected result: {result_text}"
    );
    let exact = adapter.exact_turn(&session, "op-1").expect("exact_turn");
    assert_eq!(exact["type"], "result");

    // Resume: new generation, same opaque provider handle.
    let resumed = adapter.resume_session(&session).expect("resume_session");
    assert_eq!(resumed.provider_handle, session.provider_handle);
    assert_eq!(
        resumed.connection_generation,
        session.connection_generation + 1
    );
    let c2 = ctx(&resumed, "op-2");
    adapter
        .start_turn(
            &resumed,
            &c2,
            &json!("What exact token did I ask you to reply with? One word."),
        )
        .unwrap();
    let events2 = observe_until_terminal(&mut adapter, &resumed, &c2, Duration::from_secs(180));
    let terminal2 = events2.iter().find(|e| e.terminal_observed).unwrap();
    let text2 = terminal2.payload["result"].as_str().unwrap_or("");
    assert!(
        text2.contains("CLINX_ADAPTER_OK"),
        "resume lost session context: {text2}"
    );

    adapter.close().unwrap();
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}
