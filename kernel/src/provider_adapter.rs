//! Provider-neutral adapter contract for multi-provider task routing.
//!
//! This module freezes the V1 wire/semantic contract proposed in
//! `docs/architecture/MULTI_PROVIDER_ADAPTER_DESIGN_V1.md`. Adapters produce
//! evidence only: they never write Task, Execution, Attempt, lease,
//! runtime-control, or Linear state. Semantics are inherited from the
//! superseded ADR-004 provider adapter contract and remain binding.
//!
//! Two adapter families are expected:
//! - `NativeProtocolAdapter` wraps an existing provider protocol client
//!   (e.g. the Codex app-server JSON-RPC client).
//! - `CliSubprocessAdapter` drives headless CLI providers over a generic
//!   NDJSON/stream-json transport.
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

pub mod acp;
pub mod claude_stream;
pub mod desktop;
pub mod dsh_sdk;
pub mod fixture;
pub mod gemini_cli;
pub mod ndjson;

pub type Result<T> = std::result::Result<T, String>;

/// Generate a random UUIDv4 string from `/dev/urandom` for client-chosen
/// provider session handles.
pub(crate) fn random_uuid() -> Result<String> {
    use std::io::Read;
    let mut bytes = [0u8; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|_| "RANDOM_UNAVAILABLE")?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let h = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &h[0..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..32]
    ))
}

/// How an adapter answers provider→client permission/tool-use requests.
/// `Deny` is the fail-closed default; callers that want interactive approval
/// must implement an explicit policy before enabling tool use.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionPolicy {
    Deny,
    /// Auto-approve every request. Only for isolated qualification runs that
    /// already launch the provider in an unrestricted permission mode.
    Allow,
}

/// Bounded evidence payload carried by normalized events. Oversized provider
/// payloads must be replaced by a hash-and-size truncation record before they
/// reach this type.
pub const MAX_EVENT_PAYLOAD_BYTES: usize = 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CapabilityState {
    Supported,
    Unsupported,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Capability {
    pub name: String,
    pub state: CapabilityState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub evidence: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<Value>,
}

/// Capability lookup never silently falls back: a missing entry is `unknown`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Capabilities {
    pub provider_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_version: Option<String>,
    #[serde(default)]
    pub items: BTreeMap<String, Capability>,
}

impl Capabilities {
    pub fn state(&self, name: &str) -> CapabilityState {
        self.items
            .get(name)
            .map(|c| c.state)
            .unwrap_or(CapabilityState::Unknown)
    }
}

/// Stable CLINX session identity plus the opaque provider handle. The handle
/// is continuity data, not an authorization credential.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ProviderSessionRef {
    pub clinx_session_id: String,
    pub provider_id: String,
    pub provider_handle: String,
    pub connection_generation: u64,
}

/// Exact correlation context for one provider operation. Latest results,
/// timestamps, and transcript text are never correlation mechanisms.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OperationContext {
    pub execution_id: String,
    pub attempt_id: String,
    pub session_id: String,
    pub operation_id: String,
    pub connection_generation: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assignment_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Correlation {
    Exact,
    Unknown,
    Mismatch,
    Stale,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NormalizedEvent {
    pub receipt_id: String,
    pub provider_id: String,
    pub connection_generation: u64,
    pub kind: String,
    pub correlation: Correlation,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    #[serde(default)]
    pub terminal_observed: bool,
    #[serde(default)]
    pub cancel_observed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<Value>,
    #[serde(default)]
    pub duplicate: bool,
    pub payload: Value,
}

/// Outcome classes stay distinct. `terminal_observed` on an event is provider
/// evidence only and cannot write terminal Task/Execution state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Accepted,
    Observed,
    Unsupported,
    ProtocolError,
    TransportLoss,
    Timeout,
    CancelRequested,
    CancelConfirmed,
    CorrelationFailure,
    SideEffectUnknown,
    UnknownOutcome,
}

/// Provider-neutral adapter boundary. One adapter owns one connection (or one
/// logical CLI session factory) and allows one active operation at a time;
/// concurrent sessions require separate adapter instances. Reconnect creates
/// a new `connection_generation` and resumes the exact opaque provider handle;
/// it never creates a new Execution or Attempt.
pub trait ProviderAdapter {
    fn provider_id(&self) -> &str;

    /// Connect/initialize and return the advertised capability set. Missing
    /// capabilities must be reported `unknown`, never assumed.
    fn handshake(&mut self) -> Result<Capabilities>;

    /// Create a new provider session. Returns the session reference including
    /// the opaque provider handle and current generation.
    fn create_session(
        &mut self,
        clinx_session_id: &str,
        cwd: &str,
        model: Option<&str>,
    ) -> Result<ProviderSessionRef>;

    /// Resume an exact opaque provider handle under a new connection
    /// generation. Must not mint a new CLINX session identity.
    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef>;

    /// Deliver one bounded input to the session. `accepted` means the request
    /// reached the provider; it is not a terminal or business result.
    fn start_turn(
        &mut self,
        session: &ProviderSessionRef,
        ctx: &OperationContext,
        input: &Value,
    ) -> Result<Outcome>;

    /// Drain bounded observed events for the active operation. Events carry
    /// their own correlation verdict; stale-generation evidence is returned
    /// for diagnostics but is never authority-eligible.
    fn observe(
        &mut self,
        session: &ProviderSessionRef,
        ctx: &OperationContext,
        deadline_ms: u64,
    ) -> Result<Vec<NormalizedEvent>>;

    /// Read exact provider-side turn evidence for the given handle/turn.
    /// Absence of exact evidence is an error, not an empty success.
    fn exact_turn(&mut self, session: &ProviderSessionRef, turn: &str) -> Result<Value>;

    /// Request cancellation. A returned `CancelRequested` means the request
    /// was delivered; `CancelConfirmed` additionally requires exact terminal
    /// cancel evidence observed through `observe`.
    fn interrupt(
        &mut self,
        session: &ProviderSessionRef,
        ctx: &OperationContext,
    ) -> Result<Outcome>;

    /// Idempotent connection/process cleanup. Only adapter-owned resources
    /// are closed.
    fn close(&mut self) -> Result<()>;
}
