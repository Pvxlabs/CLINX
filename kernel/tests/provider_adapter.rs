//! ProviderAdapter contract coverage using the scripted NDJSON fixture.
//! No live provider CLI, socket, task state, or authority store is used; the
//! fixture exercises the same trait surface real adapters must satisfy.
use clinx_decision_kernel::provider_adapter::fixture::{
    Fault, ScriptedCliAdapter, ScriptedTransport, classify_outcome, event_line, fixture_context,
};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, Correlation, NormalizedEvent, Outcome, ProviderAdapter,
};
use serde_json::json;

fn session_and_ctx(
    adapter: &mut ScriptedCliAdapter,
) -> (
    clinx_decision_kernel::provider_adapter::ProviderSessionRef,
    clinx_decision_kernel::provider_adapter::OperationContext,
) {
    let caps = adapter.handshake().expect("handshake");
    assert_eq!(caps.state("turn.start"), CapabilityState::Supported);
    assert_eq!(caps.state("model.list"), CapabilityState::Unsupported);
    // Missing capability lookup is unknown, never a silent fallback.
    assert_eq!(
        caps.state("nonexistent.capability"),
        CapabilityState::Unknown
    );
    let session = adapter
        .create_session("clinx-sess-1", "/tmp/work", Some("model-x"))
        .expect("create_session");
    let ctx = fixture_context(&session, "op-1");
    (session, ctx)
}

#[test]
fn handshake_reports_capabilities_without_fallback() {
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", ScriptedTransport::new());
    let caps = adapter.handshake().unwrap();
    assert_eq!(caps.provider_id, "fixture-cli");
    assert_eq!(caps.state("missing"), CapabilityState::Unknown);
}

#[test]
fn session_resume_bumps_generation_and_preserves_identity() {
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", ScriptedTransport::new());
    let first = adapter
        .create_session("clinx-sess-1", "/tmp", None)
        .unwrap();
    let resumed = adapter.resume_session(&first).unwrap();
    assert_eq!(resumed.clinx_session_id, first.clinx_session_id);
    assert_eq!(resumed.provider_handle, first.provider_handle);
    assert_eq!(
        resumed.connection_generation,
        first.connection_generation + 1
    );
    // A foreign provider handle is rejected.
    let foreign = clinx_decision_kernel::provider_adapter::ProviderSessionRef {
        provider_id: "other".into(),
        ..first.clone()
    };
    assert!(adapter.resume_session(&foreign).is_err());
}

#[test]
fn start_turn_accepted_records_input_and_returns_accepted() {
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", ScriptedTransport::new());
    let (session, ctx) = session_and_ctx(&mut adapter);
    let outcome = adapter
        .start_turn(&session, &ctx, &json!({"prompt":"hello"}))
        .unwrap();
    assert_eq!(outcome, Outcome::Accepted);
    assert_eq!(adapter.transport.stdin.len(), 1);
}

#[test]
fn send_failures_map_to_transport_outcomes() {
    for (fault, expect_err) in [
        (Fault::SendFails, "TRANSPORT_SEND_FAILED"),
        (Fault::Eof, "TRANSPORT_LOSS"),
        (Fault::Hang, "TIMEOUT"),
    ] {
        let transport = ScriptedTransport::new().fault(fault);
        let mut adapter = ScriptedCliAdapter::new("fixture-cli", transport);
        let session = adapter.create_session("s", "/tmp", None).unwrap();
        let ctx = fixture_context(&session, "op");
        let err = adapter
            .start_turn(&session, &ctx, &json!({"prompt":"x"}))
            .unwrap_err();
        assert_eq!(err, expect_err, "fault {fault:?}");
    }
}

#[test]
fn send_accepted_then_lost_is_side_effect_unknown_and_never_resent() {
    let transport = ScriptedTransport::new().fault(Fault::SendAcceptedThenLost);
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", transport);
    let session = adapter.create_session("s", "/tmp", None).unwrap();
    let ctx = fixture_context(&session, "op");
    let err = adapter
        .start_turn(&session, &ctx, &json!({"prompt":"x"}))
        .unwrap_err();
    assert_eq!(err, "SIDE_EFFECT_OUTCOME_UNKNOWN");
    // The input was recorded once; a retry is a new explicit decision, not
    // an automatic resend inside the adapter.
    assert_eq!(adapter.transport.stdin.len(), 1);
}

#[test]
fn observe_normalizes_events_with_correlation_verdicts() {
    let generation = 1u64;
    let transport = ScriptedTransport::new()
        .emit(&event_line("message", "op-1", generation))
        .emit(&event_line("message", "other-turn", generation))
        .emit(&event_line("status", "op-1", generation - 1))
        .emit(r#"{"type":"terminal","turn_id":"op-1","generation":1,"terminal":true}"#);
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", transport);
    let session = adapter.create_session("s", "/tmp", None).unwrap();
    let ctx = fixture_context(&session, "op-1");
    let events = adapter.observe(&session, &ctx, 1000).unwrap();
    assert_eq!(events.len(), 4);
    assert_eq!(events[0].correlation, Correlation::Exact);
    assert_eq!(events[1].correlation, Correlation::Mismatch);
    assert_eq!(events[2].correlation, Correlation::Stale);
    assert!(events[3].terminal_observed);
    // Duplicate marker is preserved from the provider payload.
    let dup_transport = ScriptedTransport::new()
        .emit(r#"{"type":"message","turn_id":"op-1","generation":1,"duplicate":true}"#);
    let mut dup = ScriptedCliAdapter::new("fixture-cli", dup_transport);
    let dup_session = dup.create_session("s", "/tmp", None).unwrap();
    let dup_ctx = fixture_context(&dup_session, "op-1");
    let dup_events = dup.observe(&dup_session, &dup_ctx, 1000).unwrap();
    assert!(dup_events[0].duplicate);
}

#[test]
fn malformed_provider_line_is_protocol_error() {
    let transport = ScriptedTransport::new().emit("not-json{");
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", transport);
    let session = adapter.create_session("s", "/tmp", None).unwrap();
    let ctx = fixture_context(&session, "op");
    let err = adapter.observe(&session, &ctx, 1000).unwrap_err();
    assert_eq!(err, "PROVIDER_PROTOCOL_INVALID");
    assert_eq!(
        classify_outcome(&Err(err), &[], false),
        Outcome::ProtocolError
    );
}

#[test]
fn interrupt_requests_cancel_and_terminal_event_confirms() {
    let transport = ScriptedTransport::new()
        .emit(r#"{"type":"cancel","turn_id":"op-1","generation":1,"terminal":true,"cancel":true}"#);
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", transport);
    let session = adapter.create_session("s", "/tmp", None).unwrap();
    let ctx = fixture_context(&session, "op-1");
    let outcome = adapter.interrupt(&session, &ctx).unwrap();
    assert_eq!(outcome, Outcome::CancelRequested);
    let events = adapter.observe(&session, &ctx, 1000).unwrap();
    assert_eq!(
        classify_outcome(&Ok(outcome), &events, false),
        Outcome::CancelConfirmed
    );
    // Interrupt without terminal evidence stays cancel_requested.
    let mut bare = ScriptedCliAdapter::new("fixture-cli", ScriptedTransport::new());
    let bare_session = bare.create_session("s", "/tmp", None).unwrap();
    let bare_ctx = fixture_context(&bare_session, "op");
    let bare_outcome = bare.interrupt(&bare_session, &bare_ctx).unwrap();
    assert_eq!(
        classify_outcome(&Ok(bare_outcome), &[], false),
        Outcome::CancelRequested
    );
}

#[test]
fn exact_turn_requires_exact_evidence() {
    let transport = ScriptedTransport::new().emit(r#"{"id":"turn-1","status":"completed"}"#);
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", transport);
    let session = adapter.create_session("s", "/tmp", None).unwrap();
    let turn = adapter.exact_turn(&session, "turn-1").unwrap();
    assert_eq!(turn["id"], "turn-1");
    let err = adapter.exact_turn(&session, "missing").unwrap_err();
    assert_eq!(err, "EXACT_NATIVE_TURN_UNAVAILABLE");
}

#[test]
fn close_is_idempotent_and_blocks_later_io() {
    let mut adapter = ScriptedCliAdapter::new("fixture-cli", ScriptedTransport::new());
    let session = adapter.create_session("s", "/tmp", None).unwrap();
    let ctx = fixture_context(&session, "op");
    adapter.close().unwrap();
    adapter.close().unwrap();
    // handshake on a closed transport fails closed.
    assert!(adapter.handshake().is_err());
    assert!(adapter.resume_session(&session).is_ok()); // resume is local identity math
    assert!(
        adapter
            .start_turn(&session, &ctx, &json!({"prompt":"x"}))
            .is_err()
    );
}

#[test]
fn outcome_classification_covers_full_set() {
    let mk_event = |correlation, terminal, cancel| NormalizedEvent {
        receipt_id: "r".into(),
        provider_id: "fixture-cli".into(),
        connection_generation: 1,
        kind: "message".into(),
        correlation,
        cursor: None,
        terminal_observed: terminal,
        cancel_observed: cancel,
        error: None,
        duplicate: false,
        payload: json!({}),
    };
    // accepted: send ok, no terminal, provider still running
    assert_eq!(
        classify_outcome(&Ok(Outcome::Accepted), &[], false),
        Outcome::Accepted
    );
    // observed: terminal evidence present
    assert_eq!(
        classify_outcome(
            &Ok(Outcome::Accepted),
            &[mk_event(Correlation::Exact, true, false)],
            false
        ),
        Outcome::Observed
    );
    // unsupported: capability-gated operation
    assert_eq!(
        classify_outcome(&Ok(Outcome::Unsupported), &[], false),
        Outcome::Unsupported
    );
    // protocol_error / transport_loss / timeout via send errors
    assert_eq!(
        classify_outcome(&Err("PROVIDER_PROTOCOL_INVALID".into()), &[], false),
        Outcome::ProtocolError
    );
    assert_eq!(
        classify_outcome(&Err("TRANSPORT_LOSS".into()), &[], false),
        Outcome::TransportLoss
    );
    assert_eq!(
        classify_outcome(&Err("TIMEOUT".into()), &[], false),
        Outcome::Timeout
    );
    // correlation_failure: mismatched turn evidence
    assert_eq!(
        classify_outcome(
            &Ok(Outcome::Accepted),
            &[mk_event(Correlation::Mismatch, true, false)],
            false
        ),
        Outcome::CorrelationFailure
    );
    // side_effect_unknown
    assert_eq!(
        classify_outcome(&Err("SIDE_EFFECT_OUTCOME_UNKNOWN".into()), &[], false),
        Outcome::SideEffectUnknown
    );
    // unknown_outcome: provider exited without terminal evidence
    assert_eq!(
        classify_outcome(&Ok(Outcome::Accepted), &[], true),
        Outcome::UnknownOutcome
    );
    assert_eq!(
        classify_outcome(&Err("SOMETHING_ELSE".into()), &[], false),
        Outcome::UnknownOutcome
    );
}
