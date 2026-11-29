//! Live qualification for DshSdkAdapter against the real `dsh --profile sdk`
//! JSON-RPC runtime on P620. Opt-in: runs only when `CLINX_DSH_LIVE=1` is
//! set and spends real provider quota (DEEPSEEK_API_KEY read from the
//! existing claude-deepseek credentials file, never printed). Evidence
//! class: LIVE_CLI_QUALIFICATION, not canonical runtime authorization.
use clinx_decision_kernel::provider_adapter::dsh_sdk::{DshSdkAdapter, DshSdkProfile};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, Outcome, PermissionPolicy, ProviderAdapter, ProviderSessionRef,
};
use serde_json::json;
use std::time::{Duration, Instant};

fn live_enabled() -> bool {
    std::env::var("CLINX_DSH_LIVE").is_ok()
}

/// Read DEEPSEEK_API_KEY from the existing claude-deepseek credentials file.
fn deepseek_key() -> Option<String> {
    let path = std::env::var("HOME").ok()? + "/.config/claude-deepseek/credentials.env";
    let text = std::fs::read_to_string(path).ok()?;
    text.lines().find_map(|l| {
        l.trim()
            .strip_prefix("DEEPSEEK_API_KEY=")
            .map(|v| v.trim().trim_matches('"').to_owned())
            .filter(|v| !v.is_empty())
    })
}

fn profile(cwd: &std::path::Path) -> DshSdkProfile {
    DshSdkProfile {
        bin: "dsh".into(),
        args: vec!["--profile".into(), "sdk".into()],
        cwd: cwd.to_path_buf(),
        provider: "deepseek-official".into(),
        model: "deepseek-flash".into(),
        reasoning_effort: None,
        env: deepseek_key()
            .map(|k| vec![("DEEPSEEK_API_KEY".into(), k)])
            .unwrap_or_default(),
        permission_policy: PermissionPolicy::Deny,
    }
}

fn ctx(
    session: &ProviderSessionRef,
    op: &str,
) -> clinx_decision_kernel::provider_adapter::OperationContext {
    clinx_decision_kernel::provider_adapter::OperationContext {
        execution_id: "exec-dsh-live".into(),
        attempt_id: "attempt-dsh-live".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: op.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

fn observe_until_terminal(
    adapter: &mut DshSdkAdapter,
    session: &ProviderSessionRef,
    c: &clinx_decision_kernel::provider_adapter::OperationContext,
    budget: Duration,
) -> Vec<clinx_decision_kernel::provider_adapter::NormalizedEvent> {
    let mut all = Vec::new();
    let deadline = Instant::now() + budget;
    loop {
        let remain = deadline.saturating_duration_since(Instant::now());
        if remain.is_zero() {
            panic!("observe budget exhausted without terminal turn/end");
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
fn dsh_sdk_live_qualification() {
    if !live_enabled() {
        eprintln!("SKIP: set CLINX_DSH_LIVE=1 to run live dsh qualification");
        return;
    }
    if deepseek_key().is_none() {
        eprintln!("SKIP: DEEPSEEK_API_KEY not found in claude-deepseek credentials");
        return;
    }
    let work = std::env::temp_dir().join(format!("clinx-dsh-live-{}", std::process::id()));
    std::fs::create_dir_all(&work).unwrap();
    let mut adapter = DshSdkAdapter::new(profile(&work));

    let caps = adapter.handshake().expect("handshake");
    assert_eq!(caps.provider_id, "deepseek-harness");
    assert_eq!(caps.state("session.prompt"), CapabilityState::Supported);
    eprintln!("dsh version: {:?}", caps.provider_version);

    let session = adapter
        .create_session("clinx-dsh-live-sess", work.to_str().unwrap(), None)
        .expect("create_session");
    assert!(session.provider_handle.starts_with("clinx-dsh-"));

    let c1 = ctx(&session, "op-1");
    let outcome = adapter
        .start_turn(&session, &c1, &json!("Reply with exactly: CLINX_DSH_OK"))
        .unwrap();
    assert_eq!(outcome, Outcome::Accepted);
    let events = observe_until_terminal(&mut adapter, &session, &c1, Duration::from_secs(300));
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    assert_eq!(terminal.kind, "turn.end");
    eprintln!("turn/end reason: {}", terminal.payload["data"]["reason"]);
    assert_eq!(
        terminal.payload["data"]["reason"]["kind"],
        json!("completed")
    );
    assert!(events.iter().any(|e| e.kind == "assistant.message"));

    let exact = adapter.exact_turn(&session, "op-1").expect("exact_turn");
    assert_eq!(exact["type"], "turn/end");

    // Resume on a fresh runtime generation; the persisted session keeps its
    // history, so the model should recall the earlier token.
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
            &json!("What exact token did I ask you to reply with earlier? One word."),
        )
        .unwrap();
    let events2 = observe_until_terminal(&mut adapter, &resumed, &c2, Duration::from_secs(300));
    let t2 = events2.iter().find(|e| e.terminal_observed).unwrap();
    assert_eq!(t2.payload["data"]["reason"]["kind"], json!("completed"));
    eprintln!(
        "resume turn completed; assistant events: {}",
        events2
            .iter()
            .filter(|e| e.kind == "assistant.message")
            .count()
    );

    adapter.close().unwrap();
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}
