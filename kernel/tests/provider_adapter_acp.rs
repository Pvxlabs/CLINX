//! Contract tests for AcpAdapter against a scripted fake ACP agent
//! (`tests/fixtures/fake_acp.sh`) speaking newline-delimited JSON-RPC over
//! stdio. Covers handshake capability mapping, session create/load, turn
//! observation to terminal `stopReason`, exact-turn evidence, generation
//! fencing on resume, and cancel evidence — without a live agent or quota.
use clinx_decision_kernel::provider_adapter::acp::{AcpAdapter, AcpProfile};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, Correlation, OperationContext, Outcome, PermissionPolicy, ProviderAdapter,
    ProviderSessionRef,
};
use serde_json::json;
use std::path::PathBuf;

fn fixture(mode: &str, cwd: &std::path::Path) -> AcpAdapter {
    AcpAdapter::new(AcpProfile {
        provider_id: "fake-acp".into(),
        bin: env!("CARGO_BIN_EXE_clinx_acp_fixture_agent").into(),
        extra_args: vec![],
        env: vec![("FAKE_ACP_MODE".into(), mode.into())],
        cwd: cwd.to_path_buf(),
        permission_policy: PermissionPolicy::Deny,
        auth: None,
    })
}

fn ctx(session: &ProviderSessionRef, op: &str) -> OperationContext {
    OperationContext {
        execution_id: "exec-acp".into(),
        attempt_id: "attempt-acp".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: op.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

fn workdir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("clinx-acp-test-{tag}-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn acp_handshake_create_turn_and_exact() {
    let work = workdir("turn");
    let mut adapter = fixture("eager", &work);

    let caps = adapter.handshake().unwrap();
    assert_eq!(caps.provider_id, "fake-acp");
    assert_eq!(caps.provider_version.as_deref(), Some("0.0.1"));
    assert_eq!(caps.state("session.prompt"), CapabilityState::Supported);
    assert_eq!(caps.state("session.resume"), CapabilityState::Supported);
    assert_eq!(caps.state("turn.exact_read"), CapabilityState::Unsupported);

    let session = adapter
        .create_session("clinx-acp-sess", work.to_str().unwrap(), None)
        .unwrap();
    assert_eq!(session.provider_handle, "fake-acp-session-1");

    // ACP v1 has no stable per-session model selection.
    assert!(
        adapter
            .create_session("other", ".", Some("model-x"))
            .is_err()
    );

    let c = ctx(&session, "op-1");
    assert_eq!(
        adapter
            .start_turn(&session, &c, &json!("do the thing"))
            .unwrap(),
        Outcome::Accepted
    );
    let events = adapter.observe(&session, &c, 5_000).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert!(kinds.contains(&"assistant.message"), "kinds: {kinds:?}");
    assert!(kinds.contains(&"tool.call"), "kinds: {kinds:?}");
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    assert_eq!(terminal.kind, "turn.result");
    assert_eq!(terminal.correlation, Correlation::Exact);
    assert_eq!(terminal.payload["result"]["stopReason"], "end_turn");

    let exact = adapter.exact_turn(&session, "op-1").unwrap();
    assert_eq!(exact["stopReason"], "end_turn");

    adapter.close().unwrap();
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn acp_resume_replays_updates_under_new_generation() {
    let work = workdir("resume");
    let mut adapter = fixture("eager", &work);
    adapter.handshake().unwrap();
    let session = adapter
        .create_session("clinx-acp-sess", work.to_str().unwrap(), None)
        .unwrap();

    let resumed = adapter.resume_session(&session).unwrap();
    assert_eq!(resumed.provider_handle, session.provider_handle);
    assert_eq!(
        resumed.connection_generation,
        session.connection_generation + 1
    );

    // session/load replay was buffered as evidence under the new generation.
    let c = ctx(&resumed, "op-resume");
    let events = adapter.observe(&resumed, &c, 1_000).unwrap();
    assert!(events.iter().any(|e| e.kind == "user.message"));
    assert!(
        events
            .iter()
            .all(|e| e.connection_generation == resumed.connection_generation)
    );

    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn acp_interrupt_produces_cancel_evidence() {
    let work = workdir("cancel");
    let mut adapter = fixture("cancel_wait", &work);
    adapter.handshake().unwrap();
    let session = adapter
        .create_session("clinx-acp-sess", work.to_str().unwrap(), None)
        .unwrap();
    let c = ctx(&session, "op-cancel");

    adapter
        .start_turn(&session, &c, &json!("long running task"))
        .unwrap();
    // First observe drains the progress chunk; no terminal yet.
    let first = adapter.observe(&session, &c, 1_000).unwrap();
    assert!(!first.iter().any(|e| e.terminal_observed));

    assert_eq!(
        adapter.interrupt(&session, &c).unwrap(),
        Outcome::CancelRequested
    );
    let second = adapter.observe(&session, &c, 5_000).unwrap();
    let terminal = second.iter().find(|e| e.terminal_observed).unwrap();
    assert!(terminal.cancel_observed, "events: {second:?}");
    assert_eq!(terminal.payload["result"]["stopReason"], "cancelled");

    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}
