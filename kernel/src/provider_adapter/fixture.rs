//! Scripted fixture transport and adapter for provider-adapter contract tests.
//!
//! The fixture replays recorded NDJSON lines and injected faults through the
//! real `ProviderAdapter` trait surface, so contract tests cover every
//! `Outcome` class without a live provider CLI. It is test infrastructure
//! only: it is never constructed by runtime dispatch paths.
use super::{
    Capabilities, Capability, CapabilityState, Correlation, NormalizedEvent, OperationContext,
    Outcome, ProviderAdapter, ProviderSessionRef, Result,
};
use serde_json::{Value, json};
use std::collections::VecDeque;

/// Faults injected at transport boundaries. `SendFails` fails before the line
/// reaches the provider; `SendAcceptedThenLost` records delivery and then
/// loses the response path; `Eof` closes the stream; `Hang` produces no data
/// before the deadline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    SendFails,
    SendAcceptedThenLost,
    Eof,
    Hang,
}

/// A scripted provider CLI endpoint. Lines queued in `stdout` are emitted in
/// order by `observe`; lines written by the adapter are recorded in `stdin`.
#[derive(Debug)]
pub struct ScriptedTransport {
    pub stdout: VecDeque<String>,
    pub stdin: Vec<String>,
    pub faults: VecDeque<Fault>,
    pub closed: bool,
    pub generation: u64,
}

impl ScriptedTransport {
    pub fn new() -> Self {
        Self {
            stdout: VecDeque::new(),
            stdin: Vec::new(),
            faults: VecDeque::new(),
            closed: false,
            generation: 0,
        }
    }

    pub fn emit(mut self, line: &str) -> Self {
        self.stdout.push_back(line.to_owned());
        self
    }

    pub fn fault(mut self, fault: Fault) -> Self {
        self.faults.push_back(fault);
        self
    }

    fn next_fault(&mut self) -> Option<Fault> {
        self.faults.pop_front()
    }
}

impl Default for ScriptedTransport {
    fn default() -> Self {
        Self::new()
    }
}

/// Minimal scripted provider used by contract tests. It implements the real
/// `ProviderAdapter` trait over `ScriptedTransport` so outcome classification,
/// correlation, generation fencing, and cancellation evidence are exercised
/// through the same surface real adapters must satisfy.
pub struct ScriptedCliAdapter {
    provider: String,
    /// Exposed so contract tests can assert recorded stdin and queued faults.
    pub transport: ScriptedTransport,
    session: Option<ProviderSessionRef>,
    turn_seq: u64,
    receipts: u64,
    closed_flag: bool,
}

impl ScriptedCliAdapter {
    pub fn new(provider: &str, transport: ScriptedTransport) -> Self {
        Self {
            provider: provider.to_owned(),
            transport,
            session: None,
            turn_seq: 0,
            receipts: 0,
            closed_flag: false,
        }
    }

    fn next_receipt(&mut self) -> String {
        self.receipts += 1;
        format!("fixture-receipt-{}", self.receipts)
    }

    fn classify_line(&mut self, ctx: &OperationContext, line: &str) -> Result<NormalizedEvent> {
        let value: Value =
            serde_json::from_str(line).map_err(|_| "PROVIDER_PROTOCOL_INVALID".to_owned())?;
        let kind = value["type"].as_str().unwrap_or("message").to_owned();
        let event_gen = value["generation"]
            .as_u64()
            .unwrap_or(ctx.connection_generation);
        let correlation = if event_gen != ctx.connection_generation {
            Correlation::Stale
        } else if let Some(turn) = value["turn_id"].as_str() {
            if turn == ctx.operation_id {
                Correlation::Exact
            } else {
                Correlation::Mismatch
            }
        } else {
            Correlation::Unknown
        };
        Ok(NormalizedEvent {
            receipt_id: self.next_receipt(),
            provider_id: self.provider.clone(),
            connection_generation: event_gen,
            kind,
            correlation,
            cursor: value["cursor"].as_str().map(str::to_owned),
            terminal_observed: value["terminal"] == true,
            cancel_observed: value["cancel"] == true,
            error: value.get("error").cloned(),
            duplicate: value["duplicate"] == true,
            payload: value,
        })
    }
}

impl ProviderAdapter for ScriptedCliAdapter {
    fn provider_id(&self) -> &str {
        &self.provider
    }

    fn handshake(&mut self) -> Result<Capabilities> {
        if self.transport.closed {
            return Err("TRANSPORT_LOSS".into());
        }
        Ok(Capabilities {
            provider_id: self.provider.clone(),
            provider_version: Some("fixture-0".into()),
            items: [
                ("session.create", true),
                ("session.resume", true),
                ("turn.start", true),
                ("turn.interrupt", true),
                ("turn.exact_read", true),
                ("model.list", false),
            ]
            .into_iter()
            .map(|(name, supported)| {
                (
                    name.to_owned(),
                    Capability {
                        name: name.to_owned(),
                        state: if supported {
                            CapabilityState::Supported
                        } else {
                            CapabilityState::Unsupported
                        },
                        evidence: Some("scripted-fixture".into()),
                        provider_version: Some("fixture-0".into()),
                        detail: None,
                    },
                )
            })
            .collect(),
        })
    }

    fn create_session(
        &mut self,
        clinx_session_id: &str,
        _cwd: &str,
        _model: Option<&str>,
    ) -> Result<ProviderSessionRef> {
        self.handshake()?;
        let session = ProviderSessionRef {
            clinx_session_id: clinx_session_id.to_owned(),
            provider_id: self.provider.clone(),
            provider_handle: format!("fixture-session-{}", self.transport.generation + 1),
            connection_generation: self.transport.generation + 1,
        };
        self.transport.generation += 1;
        self.session = Some(session.clone());
        Ok(session)
    }

    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef> {
        if session.provider_id != self.provider {
            return Err("SESSION_PROVIDER_CONFLICT".into());
        }
        let resumed = ProviderSessionRef {
            clinx_session_id: session.clinx_session_id.clone(),
            provider_id: session.provider_id.clone(),
            provider_handle: session.provider_handle.clone(),
            connection_generation: session.connection_generation + 1,
        };
        self.transport.generation = resumed.connection_generation;
        self.session = Some(resumed.clone());
        Ok(resumed)
    }

    fn start_turn(
        &mut self,
        session: &ProviderSessionRef,
        ctx: &OperationContext,
        input: &Value,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        if ctx.session_id != session.clinx_session_id
            || ctx.connection_generation != session.connection_generation
        {
            return Err("OPERATION_CONTEXT_CONFLICT".into());
        }
        match self.transport.next_fault() {
            Some(Fault::SendFails) => return Err("TRANSPORT_SEND_FAILED".into()),
            Some(Fault::SendAcceptedThenLost) => {
                self.transport
                    .stdin
                    .push(serde_json::to_string(input).unwrap_or_default());
                return Err("SIDE_EFFECT_OUTCOME_UNKNOWN".into());
            }
            Some(Fault::Eof) => {
                self.transport.closed = true;
                return Err("TRANSPORT_LOSS".into());
            }
            Some(Fault::Hang) => return Err("TIMEOUT".into()),
            None => {}
        }
        if self.transport.closed {
            return Err("TRANSPORT_LOSS".into());
        }
        self.transport
            .stdin
            .push(serde_json::to_string(input).unwrap_or_default());
        self.turn_seq += 1;
        Ok(Outcome::Accepted)
    }

    fn observe(
        &mut self,
        _session: &ProviderSessionRef,
        ctx: &OperationContext,
        _deadline_ms: u64,
    ) -> Result<Vec<NormalizedEvent>> {
        if self.transport.closed {
            return Err("TRANSPORT_LOSS".into());
        }
        let mut events = Vec::new();
        while let Some(line) = self.transport.stdout.pop_front() {
            events.push(self.classify_line(ctx, &line)?);
        }
        Ok(events)
    }

    fn exact_turn(&mut self, _session: &ProviderSessionRef, _turn: &str) -> Result<Value> {
        match self.transport.stdout.pop_front() {
            Some(line) => {
                let value: Value =
                    serde_json::from_str(&line).map_err(|_| "NATIVE_HISTORY_INVALID".to_owned())?;
                Ok(value)
            }
            None => Err("EXACT_NATIVE_TURN_UNAVAILABLE".into()),
        }
    }

    fn interrupt(
        &mut self,
        _session: &ProviderSessionRef,
        _ctx: &OperationContext,
    ) -> Result<Outcome> {
        match self.transport.next_fault() {
            Some(Fault::SendFails) => return Err("TRANSPORT_SEND_FAILED".into()),
            Some(Fault::Eof) => {
                self.transport.closed = true;
                return Err("TRANSPORT_LOSS".into());
            }
            Some(Fault::Hang) => return Err("TIMEOUT".into()),
            Some(Fault::SendAcceptedThenLost) => {
                return Err("SIDE_EFFECT_OUTCOME_UNKNOWN".into());
            }
            None => {}
        }
        Ok(Outcome::CancelRequested)
    }

    fn close(&mut self) -> Result<()> {
        self.closed_flag = true;
        self.transport.closed = true;
        Ok(())
    }
}

/// Classify a completed or interrupted turn observation into an `Outcome`
/// following the ADR-004 failure table. This is the shared classification
/// contract every adapter family must satisfy; fixture tests exercise the
/// full outcome set through it.
///
/// - `send` is the `start_turn`/`interrupt` result.
/// - `events` are normalized observations drained for the operation.
/// - `provider_exited` reports the underlying process/connection ending
///   without a terminal event (CLI exit, socket close).
pub fn classify_outcome(
    send: &Result<Outcome>,
    events: &[NormalizedEvent],
    provider_exited: bool,
) -> Outcome {
    match send {
        Err(code) if code == "SIDE_EFFECT_OUTCOME_UNKNOWN" => Outcome::SideEffectUnknown,
        Err(code) if code == "TRANSPORT_LOSS" || code == "TRANSPORT_SEND_FAILED" => {
            Outcome::TransportLoss
        }
        Err(code) if code == "TIMEOUT" => Outcome::Timeout,
        Err(code) if code.starts_with("PROVIDER_PROTOCOL") => Outcome::ProtocolError,
        Err(_) => Outcome::UnknownOutcome,
        Ok(Outcome::Unsupported) => Outcome::Unsupported,
        Ok(Outcome::CancelRequested) => {
            if events
                .iter()
                .any(|e| e.cancel_observed && e.terminal_observed)
            {
                Outcome::CancelConfirmed
            } else {
                Outcome::CancelRequested
            }
        }
        Ok(_) => {
            if events
                .iter()
                .any(|e| e.correlation == Correlation::Mismatch)
            {
                Outcome::CorrelationFailure
            } else if events.iter().any(|e| e.terminal_observed) {
                Outcome::Observed
            } else if provider_exited {
                // Process/connection ended without terminal evidence.
                Outcome::UnknownOutcome
            } else {
                Outcome::Accepted
            }
        }
    }
}

/// Test helper: build a minimal operation context for fixture scenarios.
pub fn fixture_context(session: &ProviderSessionRef, operation: &str) -> OperationContext {
    OperationContext {
        execution_id: "exec-fixture".into(),
        attempt_id: "attempt-fixture".into(),
        session_id: session.clinx_session_id.clone(),
        operation_id: operation.into(),
        connection_generation: session.connection_generation,
        assignment_id: None,
    }
}

/// Convenience constructor for a scripted turn event line.
pub fn event_line(kind: &str, turn: &str, generation: u64) -> String {
    json!({"type":kind,"turn_id":turn,"generation":generation,"terminal":false}).to_string()
}
