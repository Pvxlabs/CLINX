//! Gemini Desktop GUI-channel adapter (macOS prototype).
//!
//! Drives the Gemini desktop app through macOS automation primitives:
//! `open -a` activation, `pbcopy`/`pbpaste` clipboard injection with
//! save/restore protection, and `osascript` System Events keystrokes for
//! the focus hotkey, paste, submit, and escape. Requires macOS 15+ and
//! Accessibility permission for the hosting process; on any other platform
//! every capability reports `Unsupported` and operations fail closed.
//!
//! Scope limits (deliberate, recorded as evidence gaps):
//! - Output capture is NOT implemented: the app exposes no stable
//!   accessibility identifier contract yet, so `observe` only drains
//!   adapter-local events and `turn.exact_read`/`turn.observe` are
//!   `Unsupported`. This channel can inject input evidence only.
//! - Clipboard protection covers plain-text payloads up to
//!   `max_clipboard_bytes`; richer pasteboard types are not preserved.
//!
//! Evidence only: this adapter never writes Task/Execution/lease state.
use super::{
    Capabilities, Capability, CapabilityState, Correlation, NormalizedEvent, OperationContext,
    Outcome, ProviderAdapter, ProviderSessionRef, Result,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    path::PathBuf,
    time::Duration,
};

/// Spawn-free profile for the desktop GUI channel.
#[derive(Debug, Clone)]
pub struct DesktopProfile {
    /// Stable provider id, e.g. `gemini-desktop`.
    pub provider_id: String,
    /// Application name passed to `open -a`, e.g. `Gemini`.
    pub app_name: String,
    /// Keystroke that focuses the prompt input, e.g. `["option","shift"]`
    /// + `" "`. Sent via System Events `keystroke ... using {...}`.
    pub focus_modifiers: Vec<String>,
    pub focus_key: String,
    /// Key code sent to submit the prompt (36 = Return).
    pub submit_key_code: u16,
    /// Key code sent by `interrupt` (53 = Escape).
    pub interrupt_key_code: u16,
    /// Delay after `open -a` before the focus hotkey.
    pub activate_delay: Duration,
    /// Delay after the focus hotkey before paste.
    pub paste_delay: Duration,
    /// Delay after paste before submit.
    pub submit_delay: Duration,
    /// Upper bound for clipboard save/restore payloads.
    pub max_clipboard_bytes: usize,
    /// Process working directory (unused by GUI injection; kept for profile
    /// symmetry).
    pub cwd: PathBuf,
}

impl Default for DesktopProfile {
    fn default() -> Self {
        Self {
            provider_id: "gemini-desktop".into(),
            app_name: "Gemini".into(),
            focus_modifiers: vec!["option".into(), "shift".into()],
            focus_key: " ".into(),
            submit_key_code: 36,
            interrupt_key_code: 53,
            activate_delay: Duration::from_millis(800),
            paste_delay: Duration::from_millis(300),
            submit_delay: Duration::from_millis(200),
            max_clipboard_bytes: 1024 * 1024,
            cwd: PathBuf::from("."),
        }
    }
}

pub struct GeminiDesktopAdapter {
    profile: DesktopProfile,
    session: Option<ProviderSessionRef>,
    generation: u64,
    next_receipt: u64,
    pending_events: VecDeque<NormalizedEvent>,
    closed_flag: bool,
}

impl GeminiDesktopAdapter {
    pub fn new(profile: DesktopProfile) -> Self {
        Self {
            profile,
            session: None,
            generation: 0,
            next_receipt: 0,
            pending_events: VecDeque::new(),
            closed_flag: false,
        }
    }

    fn push_event(&mut self, kind: &str, payload: Value) {
        self.next_receipt += 1;
        let generation = self
            .session
            .as_ref()
            .map(|s| s.connection_generation)
            .unwrap_or(0);
        self.pending_events.push_back(NormalizedEvent {
            receipt_id: format!("{}-receipt-{}", self.profile.provider_id, self.next_receipt),
            provider_id: self.profile.provider_id.clone(),
            connection_generation: generation,
            kind: kind.to_owned(),
            correlation: Correlation::Unknown,
            cursor: None,
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        });
    }

    fn require_macos(&self) -> Result<()> {
        if cfg!(target_os = "macos") {
            Ok(())
        } else {
            Err("DESKTOP_REQUIRES_MACOS".into())
        }
    }

    /// `pbpaste` bounded read. Binary payloads are preserved as bytes.
    fn clipboard_read(&self) -> Result<Vec<u8>> {
        let out = std::process::Command::new("pbpaste")
            .output()
            .map_err(|_| "DESKTOP_CLIPBOARD_UNAVAILABLE")?;
        if !out.status.success() {
            return Err("DESKTOP_CLIPBOARD_READ_FAILED".into());
        }
        if out.stdout.len() > self.profile.max_clipboard_bytes {
            return Err("DESKTOP_CLIPBOARD_TOO_LARGE".into());
        }
        Ok(out.stdout)
    }

    fn clipboard_write(&self, bytes: &[u8]) -> Result<()> {
        use std::io::Write;
        let mut child = std::process::Command::new("pbcopy")
            .stdin(std::process::Stdio::piped())
            .spawn()
            .map_err(|_| "DESKTOP_CLIPBOARD_UNAVAILABLE")?;
        child
            .stdin
            .as_mut()
            .ok_or("DESKTOP_CLIPBOARD_UNAVAILABLE")?
            .write_all(bytes)
            .map_err(|_| "DESKTOP_CLIPBOARD_WRITE_FAILED")?;
        let status = child.wait().map_err(|_| "DESKTOP_CLIPBOARD_WRITE_FAILED")?;
        if !status.success() {
            return Err("DESKTOP_CLIPBOARD_WRITE_FAILED".into());
        }
        Ok(())
    }

    fn osascript(&self, script: &str) -> Result<String> {
        let out = std::process::Command::new("osascript")
            .args(["-e", script])
            .output()
            .map_err(|_| "DESKTOP_AUTOMATION_UNAVAILABLE")?;
        if !out.status.success() {
            return Err(format!(
                "DESKTOP_AUTOMATION_FAILED:{}",
                String::from_utf8_lossy(&out.stderr)
                    .chars()
                    .take(200)
                    .collect::<String>()
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
    }

    /// AppleScript literal escaping for double-quoted strings.
    fn osa_quote(s: &str) -> String {
        s.replace('\\', "\\\\").replace('"', "\\\"")
    }

    /// `keystroke "<key>" using {<mod> down, ...}` — focus hotkey.
    fn focus_script(&self) -> String {
        let mods = self
            .profile
            .focus_modifiers
            .iter()
            .map(|m| format!("{m} down"))
            .collect::<Vec<_>>()
            .join(", ");
        format!(
            "tell application \"System Events\" to keystroke \"{}\" using {{{}}}",
            Self::osa_quote(&self.profile.focus_key),
            mods
        )
    }

    /// `keystroke "v" using command down` — paste.
    fn paste_script() -> &'static str {
        "tell application \"System Events\" to keystroke \"v\" using {command down}"
    }

    /// `key code <n>` — submit/interrupt.
    fn key_code_script(code: u16) -> String {
        format!("tell application \"System Events\" to key code {code}")
    }
}

impl ProviderAdapter for GeminiDesktopAdapter {
    fn provider_id(&self) -> &str {
        &self.profile.provider_id
    }

    /// Probes the automation toolchain on macOS (`osascript`, `pbcopy`,
    /// `open`). Non-macOS hosts get an all-`Unsupported` capability set; no
    /// silent fallback exists.
    fn handshake(&mut self) -> Result<Capabilities> {
        if self.closed_flag {
            return Err("ADAPTER_CLOSED".into());
        }
        let macos = cfg!(target_os = "macos");
        let probe_ok = macos
            && std::process::Command::new("osascript")
                .args(["-e", "return \"ok\""])
                .output()
                .map(|o| o.status.success())
                .unwrap_or(false);
        let state = |supported: bool| {
            if !macos {
                CapabilityState::Unsupported
            } else if probe_ok {
                if supported {
                    CapabilityState::Supported
                } else {
                    CapabilityState::Unknown
                }
            } else {
                CapabilityState::Unsupported
            }
        };
        let mut items = BTreeMap::new();
        let mut insert = |name: &str, st: CapabilityState| {
            items.insert(
                name.to_owned(),
                Capability {
                    name: name.to_owned(),
                    state: st,
                    evidence: Some("gemini-desktop-gui".into()),
                    provider_version: None,
                    detail: None,
                },
            );
        };
        insert("session.create", state(true));
        insert("turn.input_inject", state(true));
        insert("turn.observe", CapabilityState::Unsupported);
        insert("turn.exact_read", CapabilityState::Unsupported);
        insert("session.resume", CapabilityState::Unsupported);
        insert("session.interrupt", state(true));
        insert("model.select", CapabilityState::Unsupported);
        insert("model.list", CapabilityState::Unsupported);
        insert("tool.use", CapabilityState::Unsupported);
        insert("permission.callbacks", CapabilityState::Unsupported);
        Ok(Capabilities {
            provider_id: self.profile.provider_id.clone(),
            provider_version: None,
            items,
        })
    }

    /// The desktop app has a single foreground conversation; the returned
    /// handle is nominal and carries no provider-side session identity.
    fn create_session(
        &mut self,
        clinx_session_id: &str,
        _cwd: &str,
        _model: Option<&str>,
    ) -> Result<ProviderSessionRef> {
        self.require_macos()?;
        if self.session.is_some() {
            return Err("ADAPTER_SESSION_ACTIVE".into());
        }
        self.generation += 1;
        let session = ProviderSessionRef {
            clinx_session_id: clinx_session_id.to_owned(),
            provider_id: self.profile.provider_id.clone(),
            provider_handle: format!("desktop:{}", self.profile.app_name),
            connection_generation: self.generation,
        };
        self.session = Some(session.clone());
        Ok(session)
    }

    /// No provider-side session to resume; returns the same nominal handle
    /// under a new generation.
    fn resume_session(&mut self, session: &ProviderSessionRef) -> Result<ProviderSessionRef> {
        if session.provider_id != self.profile.provider_id {
            return Err("SESSION_PROVIDER_CONFLICT".into());
        }
        self.require_macos()?;
        self.generation += 1;
        let resumed = ProviderSessionRef {
            clinx_session_id: session.clinx_session_id.clone(),
            provider_id: session.provider_id.clone(),
            provider_handle: session.provider_handle.clone(),
            connection_generation: self.generation,
        };
        self.session = Some(resumed.clone());
        Ok(resumed)
    }

    /// Inject `input` (string or `{"text": ...}`) into the app's prompt:
    /// clipboard save → `open -a` → focus hotkey → paste → submit →
    /// clipboard restore. Emits `desktop.input_injected` evidence; there is
    /// no turn result on this channel.
    fn start_turn(
        &mut self,
        session: &ProviderSessionRef,
        ctx: &OperationContext,
        input: &Value,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        self.require_macos()?;
        if ctx.session_id != session.clinx_session_id
            || ctx.connection_generation != session.connection_generation
        {
            return Err("OPERATION_CONTEXT_CONFLICT".into());
        }
        let text = match input {
            Value::String(s) => s.clone(),
            Value::Object(_) => input["text"]
                .as_str()
                .ok_or("DESKTOP_PROMPT_CONTENT_INVALID")?
                .to_owned(),
            _ => return Err("DESKTOP_PROMPT_CONTENT_INVALID".into()),
        };
        if text.len() > self.profile.max_clipboard_bytes {
            return Err("DESKTOP_PROMPT_TOO_LARGE".into());
        }
        // Clipboard protection: save, inject, submit, restore. The restore
        // runs even when injection fails so the user's clipboard survives.
        let saved = self.clipboard_read()?;
        let result = (|| -> Result<()> {
            self.clipboard_write(text.as_bytes())?;
            std::process::Command::new("open")
                .args(["-a", &self.profile.app_name])
                .status()
                .map_err(|_| "DESKTOP_ACTIVATE_FAILED")?;
            std::thread::sleep(self.profile.activate_delay);
            self.osascript(&self.focus_script())?;
            std::thread::sleep(self.profile.paste_delay);
            self.osascript(Self::paste_script())?;
            std::thread::sleep(self.profile.submit_delay);
            self.osascript(&Self::key_code_script(self.profile.submit_key_code))?;
            Ok(())
        })();
        let _ = self.clipboard_write(&saved);
        result?;
        self.push_event(
            "desktop.input_injected",
            json!({"app": self.profile.app_name, "bytes": text.len()}),
        );
        Ok(Outcome::Accepted)
    }

    /// Output capture is unimplemented; drains adapter-local events only.
    fn observe(
        &mut self,
        session: &ProviderSessionRef,
        _ctx: &OperationContext,
        _deadline_ms: u64,
    ) -> Result<Vec<NormalizedEvent>> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        Ok(self.pending_events.drain(..).collect())
    }

    fn exact_turn(&mut self, _session: &ProviderSessionRef, _turn: &str) -> Result<Value> {
        Err("EXACT_NATIVE_TURN_UNAVAILABLE".into())
    }

    /// Escape keystroke to dismiss the in-flight generation UI.
    fn interrupt(
        &mut self,
        session: &ProviderSessionRef,
        _ctx: &OperationContext,
    ) -> Result<Outcome> {
        if self.session.as_ref() != Some(session) {
            return Err("SESSION_IDENTITY_CONFLICT".into());
        }
        self.require_macos()?;
        self.osascript(&Self::key_code_script(self.profile.interrupt_key_code))?;
        Ok(Outcome::CancelRequested)
    }

    fn close(&mut self) -> Result<()> {
        self.closed_flag = true;
        self.session = None;
        Ok(())
    }
}
