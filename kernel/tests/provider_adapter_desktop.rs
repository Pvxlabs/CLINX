//! Contract tests for GeminiDesktopAdapter. GUI injection itself requires
//! macOS + Accessibility permission and is NOT_RUN on Linux CI; these tests
//! pin the fail-closed behavior on non-macOS hosts and the nominal session
//! semantics that are platform-independent.
use clinx_decision_kernel::provider_adapter::desktop::{DesktopProfile, GeminiDesktopAdapter};
use clinx_decision_kernel::provider_adapter::{
    CapabilityState, ProviderAdapter, ProviderSessionRef,
};

fn adapter() -> GeminiDesktopAdapter {
    GeminiDesktopAdapter::new(DesktopProfile {
        provider_id: "gemini-desktop".into(),
        app_name: "Gemini".into(),
        ..Default::default()
    })
}

#[test]
fn desktop_capabilities_fail_closed_off_macos() {
    let mut adapter = adapter();
    let caps = adapter.handshake().unwrap();
    if cfg!(target_os = "macos") {
        // On macOS the probe decides; never assume support silently.
        assert!(caps.state("turn.observe") == CapabilityState::Unsupported);
    } else {
        for (name, state) in [
            ("session.create", CapabilityState::Unsupported),
            ("turn.input_inject", CapabilityState::Unsupported),
            ("turn.observe", CapabilityState::Unsupported),
            ("session.resume", CapabilityState::Unsupported),
        ] {
            assert_eq!(caps.state(name), state, "capability {name}");
        }
    }
    adapter.close().unwrap();
}

#[test]
fn desktop_operations_fail_closed_off_macos() {
    if cfg!(target_os = "macos") {
        // GUI injection is intentionally unqualified; skip live paths.
        return;
    }
    let mut adapter = adapter();
    adapter.handshake().unwrap();
    assert!(adapter.create_session("s1", ".", None).is_err());
    adapter.close().unwrap();
}

#[test]
fn desktop_session_identity_is_checked_before_platform_gate_subtleties() {
    // resume_session on a foreign provider id is rejected regardless of host.
    let mut adapter = adapter();
    let foreign = ProviderSessionRef {
        clinx_session_id: "s".into(),
        provider_id: "other".into(),
        provider_handle: "h".into(),
        connection_generation: 1,
    };
    assert!(adapter.resume_session(&foreign).is_err());
    adapter.close().unwrap();
}
