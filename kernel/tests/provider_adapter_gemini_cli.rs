//! Contract tests for GeminiCliAdapter against a scripted fake stream-json
//! CLI (`clinx_stream_fixture`) speaking the agy
//! `--input-format/--output-format stream-json` wire. Covers handshake
//! capability mapping, init-derived session handle, turn observation to
//! terminal `result`, exact-turn evidence, generation fencing on resume,
//! in-flight rejection, and interrupt cancel evidence — without a live
//! provider or quota.
use clinx_decision_kernel::provider_adapter::gemini_cli::{GeminiCliAdapter, GeminiCliProfile};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, Correlation, OperationContext, Outcome, ProviderAdapter, ProviderSessionRef,
};
use serde_json::json;
use std::path::PathBuf;

fn fixture(mode: &str, cwd: &std::path::Path) -> GeminiCliAdapter {
    GeminiCliAdapter::new(GeminiCliProfile {
        provider_id: "fixture-cli".into(),
        bin: env!("CARGO_BIN_EXE_clinx_stream_fixture").into(),
        extra_args: vec![],
        env: vec![("FIXTURE_STREAM_MODE".into(), mode.into())],
        cwd: cwd.to_path_buf(),
        resume_arg: Some("--conversation".into()),
        model_arg: Some("--model".into()),
    })
}

fn ctx(session: &ProviderSessionRef, op: &str) -> OperationContext {
    OperationContext {
        execution_id: "exec-cli".into(),
        attempt_id: "attempt-cli".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: op.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

fn workdir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("clinx-cli-test-{tag}-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn cli_handshake_create_turn_and_exact() {
    let work = workdir("turn");
    let mut adapter = fixture("eager", &work);

    let caps = adapter.handshake().unwrap();
    assert_eq!(caps.provider_id, "fixture-cli");
    assert_eq!(caps.state("session.prompt"), CapabilityState::Supported);
    assert_eq!(caps.state("session.resume"), CapabilityState::Supported);
    assert_eq!(caps.state("model.select"), CapabilityState::Supported);
    assert_eq!(caps.state("turn.exact_read"), CapabilityState::Unsupported);

    let session = adapter
        .create_session("clinx-cli-sess", work.to_str().unwrap(), Some("m1"))
        .unwrap();
    assert_eq!(session.provider_handle, "fixture-conv-1");

    // cwd must match the profile exactly.
    assert!(
        adapter
            .create_session("other", "/nonexistent", None)
            .is_err()
    );

    let c = ctx(&session, "op-1");
    assert_eq!(
        adapter
            .start_turn(&session, &c, &json!("hello fixture"))
            .unwrap(),
        Outcome::Accepted
    );
    // A second turn while one is in flight is rejected.
    assert!(adapter.start_turn(&session, &c, &json!("again")).is_err());

    let events = adapter.observe(&session, &c, 5_000).unwrap();
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    assert_eq!(terminal.kind, "turn.result");
    assert_eq!(terminal.correlation, Correlation::Exact);
    assert_eq!(terminal.payload["result"]["status"], "SUCCESS");
    assert!(
        events.iter().any(|e| e.kind == "assistant.message"),
        "events: {events:?}"
    );

    let exact = adapter.exact_turn(&session, "op-1").unwrap();
    assert_eq!(exact["status"], "SUCCESS");
    assert!(exact["response"].as_str().unwrap().contains("FIXTURE_ECHO"));

    adapter.close().unwrap();
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn cli_resume_fences_generation_and_rejects_mismatch() {
    let work = workdir("resume");
    let mut adapter = fixture("eager", &work);
    adapter.handshake().unwrap();
    let session = adapter
        .create_session("clinx-cli-sess", work.to_str().unwrap(), None)
        .unwrap();

    let resumed = adapter.resume_session(&session).unwrap();
    assert_eq!(resumed.provider_handle, session.provider_handle);
    assert_eq!(
        resumed.connection_generation,
        session.connection_generation + 1
    );

    // A stale-generation context is rejected.
    let stale = ctx(&session, "op-stale");
    assert!(adapter.start_turn(&resumed, &stale, &json!("hi")).is_err());

    // Wrong provider id is rejected.
    let mut foreign = resumed.clone();
    foreign.provider_id = "other".into();
    assert!(adapter.resume_session(&foreign).is_err());

    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn cli_interrupt_produces_cancel_evidence() {
    let work = workdir("cancel");
    let mut adapter = fixture("hang", &work);
    adapter.handshake().unwrap();
    let session = adapter
        .create_session("clinx-cli-sess", work.to_str().unwrap(), None)
        .unwrap();
    let c = ctx(&session, "op-cancel");

    adapter
        .start_turn(&session, &c, &json!("long running task"))
        .unwrap();
    // First observe drains the ACTIVE step; no terminal yet.
    let first = adapter.observe(&session, &c, 1_000).unwrap();
    assert!(!first.iter().any(|e| e.terminal_observed));

    assert_eq!(
        adapter.interrupt(&session, &c).unwrap(),
        Outcome::CancelRequested
    );
    let second = adapter.observe(&session, &c, 5_000).unwrap();
    let terminal = second.iter().find(|e| e.terminal_observed).unwrap();
    assert!(terminal.cancel_observed, "events: {second:?}");
    assert_eq!(terminal.correlation, Correlation::Exact);

    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn cli_error_status_is_terminal_evidence_not_transport_loss() {
    let work = workdir("error");
    let mut adapter = fixture("error", &work);
    adapter.handshake().unwrap();
    let session = adapter
        .create_session("clinx-cli-sess", work.to_str().unwrap(), None)
        .unwrap();
    let c = ctx(&session, "op-err");
    adapter.start_turn(&session, &c, &json!("doomed")).unwrap();
    let events = adapter.observe(&session, &c, 5_000).unwrap();
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    assert_eq!(terminal.payload["result"]["status"], "ERROR");
    assert!(terminal.error.is_some());
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}

#[test]
fn cli_resume_without_flag_is_unsupported() {
    let work = workdir("noresume");
    let mut profile = GeminiCliProfile {
        provider_id: "fixture-cli".into(),
        bin: env!("CARGO_BIN_EXE_clinx_stream_fixture").into(),
        extra_args: vec![],
        env: vec![("FIXTURE_STREAM_MODE".into(), "eager".into())],
        cwd: work.clone(),
        resume_arg: None,
        model_arg: None,
    };
    profile.cwd = work.clone();
    let mut adapter = GeminiCliAdapter::new(profile);
    let caps = adapter.handshake().unwrap();
    assert_eq!(caps.state("session.resume"), CapabilityState::Unsupported);
    assert_eq!(caps.state("model.select"), CapabilityState::Unsupported);
    let session = adapter
        .create_session("clinx-cli-sess", work.to_str().unwrap(), None)
        .unwrap();
    assert!(adapter.resume_session(&session).is_err());
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}
