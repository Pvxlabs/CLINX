//! Live qualification for GeminiCliAdapter against real stream-json CLIs on
//! P620.
//!
//! Opt-in: runs only when `CLINX_CLI_STREAM_LIVE` names a provider
//! (`agy` or `gemini`) and spends real provider quota. Default
//! `cargo test` runs skip it. Evidence class: LIVE_CLI_QUALIFICATION.
//! The agy stream-json wire was verified 2026-11-29; `gemini` CLI schema
//! parity is unverified and may fail at `init`.
use clinx_decision_kernel::provider_adapter::gemini_cli::{GeminiCliAdapter, GeminiCliProfile};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, OperationContext, Outcome, ProviderAdapter, ProviderSessionRef,
};
use serde_json::json;
use std::time::{Duration, Instant};

fn profile_for(provider: &str, cwd: &std::path::Path) -> GeminiCliProfile {
    let (bin, resume_arg) = match provider {
        "agy" => ("agy", Some("--conversation".to_owned())),
        "gemini" => ("gemini", Some("--resume".to_owned())),
        other => panic!("unknown CLINX_CLI_STREAM_LIVE provider: {other}"),
    };
    GeminiCliProfile {
        provider_id: provider.into(),
        bin: bin.into(),
        extra_args: vec![],
        env: vec![],
        cwd: cwd.to_path_buf(),
        resume_arg,
        model_arg: Some("--model".into()),
    }
}

fn ctx(session: &ProviderSessionRef, op: &str) -> OperationContext {
    OperationContext {
        execution_id: "exec-cli-live".into(),
        attempt_id: "attempt-cli-live".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: op.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

fn observe_until_terminal(
    adapter: &mut GeminiCliAdapter,
    session: &ProviderSessionRef,
    c: &OperationContext,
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
fn cli_stream_live_qualification() {
    let Ok(provider) = std::env::var("CLINX_CLI_STREAM_LIVE") else {
        eprintln!("SKIP: set CLINX_CLI_STREAM_LIVE=agy|gemini to run live qualification");
        return;
    };
    let work = std::env::temp_dir().join(format!("clinx-cli-live-{}", std::process::id()));
    std::fs::create_dir_all(&work).unwrap();
    let mut adapter = GeminiCliAdapter::new(profile_for(&provider, &work));

    let caps = adapter.handshake().expect("handshake");
    assert_eq!(caps.provider_id, provider);
    eprintln!("caps: {:?}", caps.provider_version);

    let session = adapter
        .create_session("clinx-cli-live-sess", work.to_str().unwrap(), None)
        .expect("create_session");
    assert!(!session.provider_handle.is_empty());
    eprintln!("provider_handle: {}", session.provider_handle);

    let c1 = ctx(&session, "op-1");
    let outcome = adapter
        .start_turn(&session, &c1, &json!("Reply with exactly: CLINX_CLI_OK"))
        .unwrap();
    assert_eq!(outcome, Outcome::Accepted);
    let events = observe_until_terminal(&mut adapter, &session, &c1, Duration::from_secs(300));
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    eprintln!(
        "terminal kinds: {:?}",
        events.iter().map(|e| &e.kind).collect::<Vec<_>>()
    );
    assert_eq!(terminal.payload["result"]["status"], "SUCCESS");

    if caps.state("session.resume") == CapabilityState::Supported {
        let resumed = adapter.resume_session(&session).expect("resume_session");
        assert_eq!(resumed.provider_handle, session.provider_handle);
        let c2 = ctx(&resumed, "op-2");
        adapter
            .start_turn(
                &resumed,
                &c2,
                &json!("What exact token did I ask you to reply with? One word."),
            )
            .unwrap();
        let events2 = observe_until_terminal(&mut adapter, &resumed, &c2, Duration::from_secs(300));
        let t2 = events2.iter().find(|e| e.terminal_observed).unwrap();
        assert_eq!(t2.payload["result"]["status"], "SUCCESS");
        eprintln!("resume response: {}", t2.payload["result"]["response"]);
    }

    adapter.close().unwrap();
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}
