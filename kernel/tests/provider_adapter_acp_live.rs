//! Live qualification for AcpAdapter against real ACP agents on P620.
//!
//! Opt-in: runs only when `CLINX_ACP_LIVE` names a provider
//! (`devin`, `agy`, or `gemini`) and spends real provider quota. Default
//! `cargo test` runs skip it. Evidence class: LIVE_CLI_QUALIFICATION.
use clinx_decision_kernel::provider_adapter::acp::{AcpAdapter, AcpAuth, AcpProfile};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, Outcome, PermissionPolicy, ProviderAdapter, ProviderSessionRef,
};
use serde_json::json;
use std::time::{Duration, Instant};

/// Devin ACP refuses local CLI credentials and requires `authenticate` with
/// the account API key in `_meta.api_key`. The key is read from the existing
/// Devin CLI credential file and never printed.
fn devin_auth() -> Option<AcpAuth> {
    let creds = std::fs::read_to_string(
        std::env::var("HOME").unwrap() + "/.local/share/devin/credentials.toml",
    )
    .ok()?;
    let key = creds.lines().find_map(|l| {
        l.trim().strip_prefix("windsurf_api_key").and_then(|rest| {
            rest.trim_start()
                .strip_prefix('=')
                .map(|v| v.trim().trim_matches('"').to_owned())
        })
    })?;
    Some(AcpAuth {
        method_id: "devin-browser".into(),
        meta: json!({"api_key": key}),
    })
}

fn profile_for(provider: &str, cwd: &std::path::Path) -> AcpProfile {
    let (provider_id, bin, extra_args) = match provider {
        "devin" => ("devin", "devin", vec!["acp".to_owned()]),
        "agy" => ("agy", "agy", vec!["acp".to_owned()]),
        "gemini" => (
            "gemini",
            "npx",
            vec![
                "-y".to_owned(),
                "@google/gemini-cli".to_owned(),
                "--acp".to_owned(),
            ],
        ),
        other => panic!("unknown CLINX_ACP_LIVE provider: {other}"),
    };
    AcpProfile {
        provider_id: provider_id.into(),
        bin: bin.into(),
        extra_args,
        env: vec![],
        cwd: cwd.to_path_buf(),
        // Qualification only: the prompt asks for text, no tools needed.
        permission_policy: PermissionPolicy::Deny,
        auth: if provider == "devin" {
            devin_auth()
        } else {
            None
        },
    }
}

fn ctx(
    session: &ProviderSessionRef,
    op: &str,
) -> clinx_decision_kernel::provider_adapter::OperationContext {
    clinx_decision_kernel::provider_adapter::OperationContext {
        execution_id: "exec-acp-live".into(),
        attempt_id: "attempt-acp-live".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: op.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

fn observe_until_terminal(
    adapter: &mut AcpAdapter,
    session: &ProviderSessionRef,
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
fn acp_live_qualification() {
    let Ok(provider) = std::env::var("CLINX_ACP_LIVE") else {
        eprintln!("SKIP: set CLINX_ACP_LIVE=devin|agy|gemini to run live ACP qualification");
        return;
    };
    let work = std::env::temp_dir().join(format!("clinx-acp-live-{}", std::process::id()));
    std::fs::create_dir_all(&work).unwrap();
    let mut adapter = AcpAdapter::new(profile_for(&provider, &work));

    let caps = adapter.handshake().expect("handshake");
    assert_eq!(caps.provider_id, provider);
    eprintln!("caps: {:?}", caps.provider_version);

    let session = adapter
        .create_session("clinx-acp-live-sess", work.to_str().unwrap(), None)
        .expect("create_session");
    assert!(!session.provider_handle.is_empty());

    let c1 = ctx(&session, "op-1");
    let outcome = adapter
        .start_turn(&session, &c1, &json!("Reply with exactly: CLINX_ACP_OK"))
        .unwrap();
    assert_eq!(outcome, Outcome::Accepted);
    let events = observe_until_terminal(&mut adapter, &session, &c1, Duration::from_secs(300));
    let terminal = events.iter().find(|e| e.terminal_observed).unwrap();
    eprintln!(
        "terminal kinds: {:?}",
        events.iter().map(|e| &e.kind).collect::<Vec<_>>()
    );
    let stop = terminal.payload["result"]["stopReason"]
        .as_str()
        .unwrap_or("");
    assert!(
        ["end_turn", "max_tokens", "max_turn_requests", "refusal"].contains(&stop)
            || terminal.payload["result"].is_object(),
        "unexpected stopReason: {stop}"
    );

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
        eprintln!("resume stopReason: {}", t2.payload["result"]["stopReason"]);
    }

    adapter.close().unwrap();
    adapter.close().unwrap();
    let _ = std::fs::remove_dir_all(&work);
}
