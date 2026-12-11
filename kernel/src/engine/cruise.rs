//! Proactive Cruise (后台巡航) engine for Memory Capsules.
//!
//! Design invariants:
//! 1. Strictly read-only against business repositories (`FACTS.md`, whitelist shared memory).
//! 2. Zero primary-provider quota burn: uses System 2 (`OpenCodeGoClient` DeepSeek) with a clean
//!    deterministic offline fallback when no API key is configured.
//! 3. Three-stage restraint & taste filter:
//!    - Anchored to active bottlenecks / open goals for the target Memory Capsule.
//!    - Domain taste redlines + code-level `[FALSIFIED]` dead-end & duplicate-pending hard block.
//!    - Hard cap of `max_proposals_per_run` (clamped `1..=2`); returns empty rather than padding.
//! 4. Closed-loop preference feedback: `adopt` / `dismiss` distills preference signals back into
//!    the target `MemoryCapsule.preference_signals` (`liked` / `disliked`, capped at 20 each).
//! 5. Default-off silent idle trigger (`auto_idle_enabled = false`, `frequency = "manual"`).

use crate::engine::{
    Result, Store,
    capsules::{self, MemoryCapsule},
    memory, model, repo_steward,
    supervisor::{
        SupervisorConfig,
        opencode_go::{ChatMessage, OpenCodeGoClient},
    },
    workspace_memory::WorkspaceMemoryRow,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

pub const ALLOWED_FREQUENCIES: [&str; 3] = ["manual", "hourly", "daily"];
pub const ALLOWED_IDLE_THRESHOLDS: [u32; 4] = [15, 30, 60, 120];
pub const MAX_PROPOSALS_CAP: u8 = 2;
pub const NO_HIGH_VALUE_SUMMARY: &str = "暂无高价值演进建议";
const MAX_STORED_DECIDED_PROPOSALS: usize = 120;

static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);
static CRUISE_IO_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn io_lock() -> &'static Mutex<()> {
    CRUISE_IO_LOCK.get_or_init(|| Mutex::new(()))
}

fn default_frequency() -> String {
    "manual".to_owned()
}

fn default_idle_threshold() -> u32 {
    30
}

fn default_max_proposals() -> u8 {
    MAX_PROPOSALS_CAP
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseConfig {
    #[serde(default)]
    pub auto_idle_enabled: bool,
    #[serde(default = "default_frequency")]
    pub frequency: String,
    #[serde(default = "default_idle_threshold")]
    pub idle_threshold_minutes: u32,
    #[serde(default = "default_max_proposals")]
    pub max_proposals_per_run: u8,
}

impl Default for CruiseConfig {
    fn default() -> Self {
        Self {
            auto_idle_enabled: false,
            frequency: default_frequency(),
            idle_threshold_minutes: default_idle_threshold(),
            max_proposals_per_run: default_max_proposals(),
        }
    }
}

impl CruiseConfig {
    /// Normalize fields loaded from disk to safe bounds.
    pub fn normalize(&mut self) {
        let freq = self.frequency.trim().to_ascii_lowercase();
        self.frequency = if ALLOWED_FREQUENCIES.contains(&freq.as_str()) {
            freq
        } else {
            default_frequency()
        };
        if !ALLOWED_IDLE_THRESHOLDS.contains(&self.idle_threshold_minutes) {
            self.idle_threshold_minutes = default_idle_threshold();
        }
        self.max_proposals_per_run = self.max_proposals_per_run.clamp(1, MAX_PROPOSALS_CAP);
    }

    /// Strict validation for external config updates.
    pub fn validate(&self) -> Result<()> {
        let freq = self.frequency.trim().to_ascii_lowercase();
        if !ALLOWED_FREQUENCIES.contains(&freq.as_str()) {
            return Err("CRUISE_FREQUENCY_INVALID".into());
        }
        if !ALLOWED_IDLE_THRESHOLDS.contains(&self.idle_threshold_minutes) {
            return Err("CRUISE_IDLE_THRESHOLD_INVALID".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CruiseProposalStatus {
    Pending,
    Adopted,
    Dismissed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseProposal {
    pub id: String,
    pub capsule_id: String,
    pub capsule_name: String,
    pub title: String,
    pub why_now: String,
    pub action_prompt: String,
    #[serde(default)]
    pub demo_hint: Option<String>,
    pub status: CruiseProposalStatus,
    pub created_at: String,
    #[serde(default)]
    pub decided_at: Option<String>,
    #[serde(default)]
    pub dismiss_reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseRunStatus {
    pub ran_at: String,
    pub status: String,
    pub summary: String,
    pub proposal_count: usize,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseProposalsFile {
    #[serde(default)]
    pub proposals: Vec<CruiseProposal>,
    #[serde(default)]
    pub last_runs: BTreeMap<String, CruiseRunStatus>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseStateSnapshot {
    pub schema_version: String,
    pub config: CruiseConfig,
    pub proposals: Vec<CruiseProposal>,
    pub last_runs: BTreeMap<String, CruiseRunStatus>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseRunOutcome {
    pub capsule_id: String,
    pub capsule_name: String,
    pub run_status: CruiseRunStatus,
    pub new_proposals: Vec<CruiseProposal>,
    pub snapshot: CruiseStateSnapshot,
}

/// Pure context passed to `should_trigger_idle_cruise`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IdleCruiseContext {
    pub active_task_count: usize,
    pub seconds_since_last_activity: u64,
    pub seconds_since_last_cruise: Option<u64>,
}

/// Return cooldown window in seconds for non-manual frequencies.
pub fn frequency_cooldown_secs(frequency: &str) -> Option<u64> {
    match frequency.trim().to_ascii_lowercase().as_str() {
        "hourly" => Some(3600),
        "daily" => Some(86_400),
        _ => None,
    }
}

/// Pure gate deciding whether silent idle cruise may run now.
pub fn should_trigger_idle_cruise(config: &CruiseConfig, ctx: &IdleCruiseContext) -> bool {
    if !config.auto_idle_enabled {
        return false;
    }
    let Some(cooldown_s) = frequency_cooldown_secs(&config.frequency) else {
        return false;
    };
    if ctx.active_task_count > 0 {
        return false;
    }
    let threshold_s = u64::from(config.idle_threshold_minutes.max(1)) * 60;
    if ctx.seconds_since_last_activity < threshold_s {
        return false;
    }
    match ctx.seconds_since_last_cruise {
        Some(elapsed) => elapsed >= cooldown_s,
        None => true,
    }
}

/// Resolve the data root holding `cruise-config.json` and `cruise-proposals.json`.
pub fn cruise_dir() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CRUISE_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    for env_key in ["LOOP_CAPSULES_DIR", "LOOP_MEMORY_DIR"] {
        if let Some(custom) = std::env::var_os(env_key).filter(|v| !v.is_empty()) {
            let path = PathBuf::from(custom);
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                return parent.to_path_buf();
            }
        }
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop"))
}

/// Resolve cruise state directory colocated with a specific `engine.sqlite3` path.
pub fn cruise_dir_for_db(db_path: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CRUISE_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    for env_key in ["LOOP_CAPSULES_DIR", "LOOP_MEMORY_DIR"] {
        if let Some(custom) = std::env::var_os(env_key).filter(|v| !v.is_empty()) {
            let path = PathBuf::from(custom);
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                return parent.to_path_buf();
            }
        }
    }
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        return parent.to_path_buf();
    }
    cruise_dir()
}

pub fn config_path(root: &Path) -> PathBuf {
    root.join("cruise-config.json")
}

pub fn proposals_path(root: &Path) -> PathBuf {
    root.join("cruise-proposals.json")
}

pub fn load_config(root: &Path) -> Result<CruiseConfig> {
    let path = config_path(root);
    if !path.is_file() {
        return Ok(CruiseConfig::default());
    }
    let raw = fs::read_to_string(&path).map_err(|e| format!("CRUISE_CONFIG_READ:{e}"))?;
    let mut cfg: CruiseConfig =
        serde_json::from_str(&raw).map_err(|e| format!("CRUISE_CONFIG_DECODE:{e}"))?;
    cfg.normalize();
    Ok(cfg)
}

pub fn save_config(root: &Path, input: &CruiseConfig) -> Result<CruiseConfig> {
    input.validate()?;
    let mut cfg = input.clone();
    cfg.normalize();
    let _guard = io_lock().lock().map_err(|_| "CRUISE_LOCK_POISONED")?;
    let _flock = acquire_lock(root)?;
    let encoded =
        serde_json::to_string_pretty(&cfg).map_err(|e| format!("CRUISE_CONFIG_ENCODE:{e}"))?;
    write_atomic(&config_path(root), &format!("{encoded}\n"))?;
    Ok(cfg)
}

pub fn load_proposals_file(root: &Path) -> Result<CruiseProposalsFile> {
    let path = proposals_path(root);
    if !path.is_file() {
        return Ok(CruiseProposalsFile::default());
    }
    let raw = fs::read_to_string(&path).map_err(|e| format!("CRUISE_PROPOSALS_READ:{e}"))?;
    let file: CruiseProposalsFile =
        serde_json::from_str(&raw).map_err(|e| format!("CRUISE_PROPOSALS_DECODE:{e}"))?;
    Ok(file)
}

fn save_proposals_file(root: &Path, file: &CruiseProposalsFile) -> Result<()> {
    let encoded =
        serde_json::to_string_pretty(file).map_err(|e| format!("CRUISE_PROPOSALS_ENCODE:{e}"))?;
    write_atomic(&proposals_path(root), &format!("{encoded}\n"))
}

pub fn get_cruise_state(root: &Path, capsule_id: Option<&str>) -> Result<CruiseStateSnapshot> {
    let config = load_config(root)?;
    let file = load_proposals_file(root)?;
    Ok(build_snapshot(config, file, capsule_id))
}

fn build_snapshot(
    config: CruiseConfig,
    file: CruiseProposalsFile,
    capsule_id: Option<&str>,
) -> CruiseStateSnapshot {
    let filter = capsule_id
        .map(capsules::sanitize_capsule_slug)
        .filter(|s| !s.is_empty() && s != "auto");
    let proposals = match &filter {
        Some(target) => file
            .proposals
            .into_iter()
            .filter(|p| p.capsule_id == *target)
            .collect(),
        None => file.proposals,
    };
    let last_runs = match &filter {
        Some(target) => file
            .last_runs
            .into_iter()
            .filter(|(k, _)| k == target)
            .collect(),
        None => file.last_runs,
    };
    CruiseStateSnapshot {
        schema_version: "1".to_owned(),
        config,
        proposals,
        last_runs,
    }
}

/// Abstract LLM completion interface so unit tests can inject deterministic mock responses.
pub trait CruiseLlm {
    fn complete(&self, system_prompt: &str, user_prompt: &str, session_id: &str) -> Result<String>;
}

pub struct OpenCodeCruiseLlm {
    client: OpenCodeGoClient,
}

impl OpenCodeCruiseLlm {
    pub fn from_supervisor_config(cfg: &SupervisorConfig) -> Option<Self> {
        let key = cfg
            .opencode_go_api_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())?;
        let client = OpenCodeGoClient::new(key.to_owned())
            .with_model(cfg.opencode_model.clone())
            .with_timeout_secs(20)
            .with_max_retries(2);
        Some(Self { client })
    }
}

impl CruiseLlm for OpenCodeCruiseLlm {
    fn complete(&self, system_prompt: &str, user_prompt: &str, session_id: &str) -> Result<String> {
        let messages = [
            ChatMessage::system(system_prompt),
            ChatMessage::user(user_prompt),
        ];
        let completion = self
            .client
            .chat(session_id, &messages, &[], Some(1400))?;
        Ok(completion.content.unwrap_or_default())
    }
}

#[derive(Clone, Debug, Deserialize)]
struct RawProposalCandidate {
    #[serde(default)]
    title: String,
    #[serde(default)]
    why_now: String,
    #[serde(default)]
    action_prompt: String,
    #[serde(default)]
    demo_hint: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
struct RawCruisePayload {
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    proposals: Vec<RawProposalCandidate>,
}

/// Run one read-only Proactive Cruise pass for `capsule_id` using the configured System 2
/// DeepSeek client (or deterministic offline fallback when no API key is present).
pub fn run_cruise_for_capsule(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Result<CruiseRunOutcome> {
    let sup_cfg = SupervisorConfig::load();
    let llm = OpenCodeCruiseLlm::from_supervisor_config(&sup_cfg);
    run_cruise_for_capsule_with_llm(
        cruise_root,
        capsules_root,
        memory_root,
        capsule_id,
        known_workspaces,
        llm.as_ref().map(|v| v as &dyn CruiseLlm),
    )
}

/// Resolve the target capsule for a cruise pass.
///
/// When `capsule_id` is empty or `"auto"` (case-insensitive), automatically select
/// the capsule with the highest `use_count` (tie-broken by most recent `updated_at`,
/// then workspace match / canonical order) rather than looking up a literal `auto.json`.
fn resolve_cruise_capsule(
    capsules_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Result<MemoryCapsule> {
    let all_capsules = capsules::ensure_builtin_capsules(capsules_root)?;
    let trimmed = capsule_id.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
        return select_auto_cruise_capsule(&all_capsules, known_workspaces)
            .ok_or_else(|| "CAPSULE_NOT_FOUND:auto".to_owned());
    }
    let slug = capsules::sanitize_capsule_slug(trimmed);
    if slug.is_empty() {
        return Err("CAPSULE_ID_INVALID".into());
    }
    capsules::load_capsule(capsules_root, &slug)?
        .ok_or_else(|| format!("CAPSULE_NOT_FOUND:{slug}"))
}

fn select_auto_cruise_capsule(
    capsules: &[MemoryCapsule],
    known_workspaces: &[WorkspaceMemoryRow],
) -> Option<MemoryCapsule> {
    if capsules.is_empty() {
        return None;
    }
    if let Some(best) = capsules
        .iter()
        .rev()
        .filter(|c| c.use_count > 0)
        .max_by(|a, b| {
            a.use_count
                .cmp(&b.use_count)
                .then_with(|| a.updated_at.cmp(&b.updated_at))
        })
    {
        return Some(best.clone());
    }
    for ws in known_workspaces {
        let ws_name = Path::new(&ws.workspace)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(ws.name.as_str());
        if let Some(matched) = capsules.iter().find(|cap| {
            cap.repos
                .iter()
                .any(|repo| repo.eq_ignore_ascii_case(ws_name) || repo.eq_ignore_ascii_case(&ws.name))
        }) {
            return Some(matched.clone());
        }
    }
    capsules
        .iter()
        .rev()
        .max_by(|a, b| a.updated_at.cmp(&b.updated_at))
        .cloned()
        .or_else(|| capsules.first().cloned())
}

pub fn run_cruise_for_capsule_with_llm(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
    llm: Option<&dyn CruiseLlm>,
) -> Result<CruiseRunOutcome> {
    let config = load_config(cruise_root)?;
    let capsule = resolve_cruise_capsule(capsules_root, capsule_id, known_workspaces)?;

    // Strictly read-only context assembly: repo FACTS.md + capsule-scoped whitelist memory.
    let facts_blocks = collect_capsule_facts(&capsule, known_workspaces);
    let primary_proj = capsule.memory_projects.first().map(String::as_str);
    let memory_entries = memory::read_whitelist_entries(
        memory_root,
        &capsule.memory_projects,
        primary_proj,
        None,
        40,
    );
    let mut falsified_entries = Vec::new();
    let mut recent_entries = Vec::new();
    for entry in memory_entries {
        if entry.text.to_ascii_uppercase().contains("[FALSIFIED]") {
            falsified_entries.push(entry.text);
        } else if recent_entries.len() < 15 {
            recent_entries.push(entry.text);
        }
    }

    let existing_file = load_proposals_file(cruise_root)?;
    let existing_pending_titles: BTreeSet<String> = existing_file
        .proposals
        .iter()
        .filter(|p| p.capsule_id == capsule.id && p.status == CruiseProposalStatus::Pending)
        .map(|p| normalize_title_key(&p.title))
        .collect();

    let (raw_summary, raw_candidates, run_mode) = match llm {
        Some(client) => {
            let (sys, usr) = build_cruise_prompts(
                &capsule,
                &facts_blocks,
                &recent_entries,
                &falsified_entries,
                &existing_pending_titles,
                config.max_proposals_per_run.clamp(1, MAX_PROPOSALS_CAP),
            );
            let session_id = format!("loop-cruise-{}", capsule.id);
            let reply = client.complete(&sys, &usr, &session_id)?;
            let parsed = parse_llm_response(&reply)?;
            (parsed.summary, parsed.proposals, "ok")
        }
        None => (None, Vec::new(), "offline"),
    };

    let falsified_patterns = extract_falsified_patterns(&capsule, &falsified_entries);
    let disliked_keys: BTreeSet<String> = capsule
        .preference_signals
        .disliked
        .iter()
        .map(|s| normalize_title_key(s))
        .filter(|s| !s.is_empty())
        .collect();

    let max_keep = usize::from(config.max_proposals_per_run.clamp(1, MAX_PROPOSALS_CAP));
    let mut seen_new_titles = BTreeSet::new();
    let mut new_proposals = Vec::new();
    let created_at = model::now();

    for cand in raw_candidates {
        if new_proposals.len() >= max_keep {
            break;
        }
        let title = collapse_ws(&cand.title);
        let why_now = collapse_ws(&cand.why_now);
        let action_prompt = cand.action_prompt.trim().to_owned();
        let demo_hint = cand
            .demo_hint
            .as_deref()
            .map(collapse_ws)
            .filter(|s| !s.is_empty());

        // Filter 1: must be anchored & concrete (no empty placeholders).
        if title.is_empty() || why_now.is_empty() || action_prompt.is_empty() {
            continue;
        }
        let title_key = normalize_title_key(&title);
        if title_key.is_empty()
            || existing_pending_titles.contains(&title_key)
            || !seen_new_titles.insert(title_key.clone())
        {
            continue;
        }
        if disliked_keys.contains(&title_key) {
            continue;
        }

        // Filter 2: code-level [FALSIFIED] & disliked hard block.
        let combined = format!(
            "{title} {why_now} {action_prompt} {}",
            demo_hint.as_deref().unwrap_or("")
        );
        if hits_falsified(&combined, &falsified_patterns) {
            continue;
        }
        if hits_disliked_signal(&combined, &capsule.preference_signals.disliked) {
            continue;
        }

        let id = format!(
            "crp_{}",
            &model::random_hex(16).unwrap_or_else(|_| {
                let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("{:016x}", seq)
            })[..16]
        );
        new_proposals.push(CruiseProposal {
            id,
            capsule_id: capsule.id.clone(),
            capsule_name: capsule.name.clone(),
            title: clip_chars(&title, 120),
            why_now: clip_chars(&why_now, 240),
            action_prompt: clip_chars(&action_prompt, 4000),
            demo_hint: demo_hint.map(|h| clip_chars(&h, 160)),
            status: CruiseProposalStatus::Pending,
            created_at: created_at.clone(),
            decided_at: None,
            dismiss_reason: None,
        });
    }

    // Filter 3: empty list is valid and preferable to filler.
    let (status_label, summary) = if new_proposals.is_empty() {
        (
            if run_mode == "offline" {
                "offline".to_owned()
            } else {
                "empty".to_owned()
            },
            NO_HIGH_VALUE_SUMMARY.to_owned(),
        )
    } else {
        let s = raw_summary
            .as_deref()
            .map(collapse_ws)
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| format!("生成 {} 条演进建议", new_proposals.len()));
        ("ok".to_owned(), clip_chars(&s, 200))
    };

    let run_status = CruiseRunStatus {
        ran_at: created_at,
        status: status_label,
        summary,
        proposal_count: new_proposals.len(),
    };

    let _guard = io_lock().lock().map_err(|_| "CRUISE_LOCK_POISONED")?;
    let _flock = acquire_lock(cruise_root)?;
    let mut file = load_proposals_file(cruise_root)?;
    for prop in new_proposals.iter().rev() {
        file.proposals.insert(0, prop.clone());
    }
    trim_old_decided(&mut file.proposals);
    file.last_runs.insert(capsule.id.clone(), run_status.clone());
    save_proposals_file(cruise_root, &file)?;

    let snapshot = build_snapshot(config, file, None);
    Ok(CruiseRunOutcome {
        capsule_id: capsule.id,
        capsule_name: capsule.name,
        run_status,
        new_proposals,
        snapshot,
    })
}

/// Apply an `adopt` or `dismiss` decision to a pending proposal and distill the preference
/// back into `MemoryCapsule.preference_signals` (`liked` / `disliked`, capped at 20).
pub fn decide_proposal(
    cruise_root: &Path,
    capsules_root: &Path,
    proposal_id: &str,
    decision: &str,
    reason: Option<&str>,
) -> Result<CruiseStateSnapshot> {
    let target_id = proposal_id.trim();
    if target_id.is_empty() {
        return Err("PROPOSAL_ID_REQUIRED".into());
    }
    let normalized_decision = decision.trim().to_ascii_lowercase();
    let liked = match normalized_decision.as_str() {
        "adopt" | "adopted" => true,
        "dismiss" | "dismissed" => false,
        _ => return Err("PROPOSAL_DECISION_INVALID".into()),
    };
    let clean_reason = reason
        .map(collapse_ws)
        .filter(|s| !s.is_empty())
        .map(|s| clip_chars(&s, 180));

    let _guard = io_lock().lock().map_err(|_| "CRUISE_LOCK_POISONED")?;
    let _flock = acquire_lock(cruise_root)?;
    let mut file = load_proposals_file(cruise_root)?;
    let idx = file
        .proposals
        .iter()
        .position(|p| p.id == target_id)
        .ok_or_else(|| "PROPOSAL_NOT_FOUND".to_owned())?;

    if file.proposals[idx].status != CruiseProposalStatus::Pending {
        return Err("PROPOSAL_ALREADY_DECIDED".into());
    }

    let now = model::now();
    file.proposals[idx].status = if liked {
        CruiseProposalStatus::Adopted
    } else {
        CruiseProposalStatus::Dismissed
    };
    file.proposals[idx].decided_at = Some(now);
    if !liked {
        file.proposals[idx].dismiss_reason = clean_reason.clone();
    }

    let capsule_id = file.proposals[idx].capsule_id.clone();
    let signal = distill_preference_signal(&file.proposals[idx].title, clean_reason.as_deref(), liked);

    save_proposals_file(cruise_root, &file)?;

    // Distill preference into the MemoryCapsule (best effort if custom capsule deleted, error only if write fails).
    if capsules::load_capsule(capsules_root, &capsule_id)?.is_some()
        || matches!(capsule_id.as_str(), "strategy-dev" | "loop-dev" | "infra-ops")
    {
        let _ = capsules::record_preference_signal(capsules_root, &capsule_id, liked, &signal)?;
    }

    let config = load_config(cruise_root)?;
    Ok(build_snapshot(config, file, None))
}

fn distill_preference_signal(title: &str, reason: Option<&str>, liked: bool) -> String {
    let base = collapse_ws(title);
    let text = match (liked, reason) {
        (false, Some(r)) => format!("{base}（原因：{r}）"),
        (true, Some(r)) => format!("{base}（{r}）"),
        _ => base,
    };
    clip_chars(&text, 120)
}

fn trim_old_decided(proposals: &mut Vec<CruiseProposal>) {
    let decided_count = proposals
        .iter()
        .filter(|p| p.status != CruiseProposalStatus::Pending)
        .count();
    if decided_count <= MAX_STORED_DECIDED_PROPOSALS {
        return;
    }
    let mut to_drop = decided_count - MAX_STORED_DECIDED_PROPOSALS;
    let mut kept_rev = Vec::with_capacity(proposals.len());
    for prop in proposals.iter().rev() {
        if to_drop > 0 && prop.status != CruiseProposalStatus::Pending {
            to_drop -= 1;
            continue;
        }
        kept_rev.push(prop.clone());
    }
    kept_rev.reverse();
    *proposals = kept_rev;
}

fn collect_capsule_facts(
    capsule: &MemoryCapsule,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for repo in &capsule.repos {
        if let Some(path) = capsules::resolve_repo_path(repo, None, known_workspaces)
            && let Some(facts) = repo_steward::read_live_repo_facts(&path)
        {
            out.push((repo.clone(), facts));
        }
    }
    out
}

fn taste_redlines_for_capsule(capsule: &MemoryCapsule) -> String {
    match capsule.id.as_str() {
        "strategy-dev" => "品味红线（策略研发）：\n\
            - 坚持：微秒确定性、跨标的泛化、物理/微观结构规律、严格样本外验证、长耗时回测走 loop-job。\n\
            - 拦截：单标的过拟合调参、无物理依据的特征堆砌、手工轮询状态文件、重复已被 [FALSIFIED] 证伪的方向。"
            .to_owned(),
        "loop-dev" => "品味红线（Loop 开发）：\n\
            - 坚持：Linear 极简美学、单人零心智负担、ADR-007 纯 Rust 后端（Swift 仅 macOS UI）。\n\
            - 拦截：过度设计、冗余 UI 卡片/副标题、额外后台守护进程、新增 Python 运行时或业务逻辑。"
            .to_owned(),
        "infra-ops" => "品味红线（数据与运维）：\n\
            - 坚持：iMac/Air/P620/东京/GCP 多节点幂等只读诊断与 /cold、/hot 存储边界。\n\
            - 拦截：破坏性清理、盲改生产服务/数据库、无验证的跨节点同步脚本。"
            .to_owned(),
        _ => {
            let mut parts = vec![format!("领域定位：{}", capsule.description)];
            if !capsule.skills_and_runbooks.is_empty() {
                parts.push(format!("核心约束：{}", capsule.skills_and_runbooks.join("；")));
            }
            if !capsule.routing_hint.trim().is_empty() {
                parts.push(format!("路由提示：{}", capsule.routing_hint.trim()));
            }
            parts.join("\n")
        }
    }
}

fn build_cruise_prompts(
    capsule: &MemoryCapsule,
    facts_blocks: &[(String, String)],
    recent_entries: &[String],
    falsified_entries: &[String],
    existing_pending_titles: &BTreeSet<String>,
    max_proposals: u8,
) -> (String, String) {
    let system_prompt = format!(
        "你是 LOOP 后台巡航（Proactive Cruise）的克制演进顾问。\n\
        你严格只读仓库事实与白名单记忆，绝不提议泛泛的新闻资讯或无根据的大重构。\n\
        必须通过三道把关：\n\
        1. 锚定当下卡点：只围绕该记忆体当前的未决目标、实验瓶颈或工程缺口提出演进建议或轻量 Demo。\n\
        2. 品味对齐 + 死路拦截：严格遵守领域品味红线与用户偏好，绝不触碰任何 [FALSIFIED] 证伪方向，也不重复已存在的 pending 提案。\n\
        3. 宁缺毋滥：最多返回 {max_proposals} 条提案；若当下没有真正高价值、可立即验证的建议，必须返回空数组 `\"proposals\": []`，绝不凑数。\n\
        输出严格 JSON：\n\
        {{\"summary\":\"一句话概括本轮判断\",\"proposals\":[{{\"title\":\"6-18字标题\",\"why_now\":\"一句话说明为何现在值得做\",\"action_prompt\":\"可直接发给 +Loop 执行的清晰只读分析/Demo提示词\",\"demo_hint\":\"可选轻量Demo验证思路或null\"}}]}}"
    );

    let mut user_sections = vec![
        format!("记忆体：{} ({})", capsule.name, capsule.id),
        taste_redlines_for_capsule(capsule),
    ];

    if !facts_blocks.is_empty() {
        let mut section = String::from("[关联仓库 FACTS.md]\n");
        for (repo, content) in facts_blocks {
            section.push_str(&format!("--- {repo} ---\n{}\n", clip_chars(content, 1800)));
        }
        user_sections.push(section);
    }

    if !recent_entries.is_empty() {
        let lines = recent_entries
            .iter()
            .take(12)
            .map(|t| format!("- {}", clip_chars(t, 220)))
            .collect::<Vec<_>>()
            .join("\n");
        user_sections.push(format!("[近期进展（白名单记忆）]\n{lines}"));
    }

    if !falsified_entries.is_empty() {
        let lines = falsified_entries
            .iter()
            .map(|t| format!("- {}", clip_chars(t, 220)))
            .collect::<Vec<_>>()
            .join("\n");
        user_sections.push(format!("[FALSIFIED 死路清单（严禁提议）]\n{lines}"));
    }

    if !capsule.preference_signals.liked.is_empty() {
        user_sections.push(format!(
            "[历史偏好：采纳过]\n{}",
            capsule
                .preference_signals
                .liked
                .iter()
                .map(|s| format!("- {s}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }
    if !capsule.preference_signals.disliked.is_empty() {
        user_sections.push(format!(
            "[历史偏好：忽略过（避免同类）]\n{}",
            capsule
                .preference_signals
                .disliked
                .iter()
                .map(|s| format!("- {s}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }
    if !existing_pending_titles.is_empty() {
        user_sections.push(format!(
            "[已存在的 pending 提案标题（避免重复）]\n{}",
            existing_pending_titles
                .iter()
                .map(|t| format!("- {t}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }

    (system_prompt, user_sections.join("\n\n"))
}

fn parse_llm_response(raw: &str) -> Result<RawCruisePayload> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(RawCruisePayload {
            summary: None,
            proposals: Vec::new(),
        });
    }
    let json_text = strip_code_fences(trimmed);
    if let Ok(payload) = serde_json::from_str::<RawCruisePayload>(json_text) {
        return Ok(payload);
    }
    if let Ok(list) = serde_json::from_str::<Vec<RawProposalCandidate>>(json_text) {
        return Ok(RawCruisePayload {
            summary: None,
            proposals: list,
        });
    }
    if let Some(extracted) = extract_json_slice(json_text) {
        if let Ok(payload) = serde_json::from_str::<RawCruisePayload>(extracted) {
            return Ok(payload);
        }
        if let Ok(list) = serde_json::from_str::<Vec<RawProposalCandidate>>(extracted) {
            return Ok(RawCruisePayload {
                summary: None,
                proposals: list,
            });
        }
    }
    Err("CRUISE_LLM_JSON_INVALID".into())
}

fn strip_code_fences(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some(after_start) = trimmed.strip_prefix("```") {
        let body = after_start
            .split_once('\n')
            .map(|(_, rest)| rest)
            .unwrap_or(after_start);
        return body.trim_end().strip_suffix("```").unwrap_or(body).trim();
    }
    trimmed
}

fn extract_json_slice(raw: &str) -> Option<&str> {
    let obj_start = raw.find('{');
    let obj_end = raw.rfind('}');
    if let (Some(s), Some(e)) = (obj_start, obj_end)
        && s < e
    {
        return Some(&raw[s..=e]);
    }
    let arr_start = raw.find('[');
    let arr_end = raw.rfind(']');
    if let (Some(s), Some(e)) = (arr_start, arr_end)
        && s < e
    {
        return Some(&raw[s..=e]);
    }
    None
}

#[derive(Clone, Debug)]
struct FalsifiedPattern {
    /// Specific technical identifiers/phrases extracted from a `[FALSIFIED]` line.
    strong_terms: Vec<String>,
    /// General tokens of a `[FALSIFIED]` line (checked as a multi-token overlap).
    overlap_tokens: Vec<String>,
}

fn extract_falsified_patterns(
    capsule: &MemoryCapsule,
    falsified_entries: &[String],
) -> Vec<FalsifiedPattern> {
    let mut ignored: BTreeSet<String> = [
        "falsified",
        "deadend",
        "the",
        "and",
        "for",
        "with",
        "from",
        "that",
        "this",
        "into",
        "only",
        "test",
        "demo",
        "loop",
        "rust",
        "swift",
        "strategy",
        "alpha",
        "feature",
        "model",
        "策略",
        "特征",
        "模型",
        "测试",
        "验证",
        "优化",
        "方案",
        "实验",
        "无效",
        "失败",
        "证伪",
        "死路",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    for item in capsule
        .repos
        .iter()
        .chain(capsule.memory_projects.iter())
        .chain(std::iter::once(&capsule.id))
    {
        let low = item.trim().to_ascii_lowercase();
        if !low.is_empty() {
            ignored.insert(low);
        }
    }

    let mut patterns = Vec::new();
    for entry in falsified_entries {
        let stripped = entry
            .replace("[FALSIFIED]", " ")
            .replace("[falsified]", " ");
        let mut strong_terms = Vec::new();
        let mut overlap_tokens = Vec::new();

        for token in tokenize_terms(&stripped) {
            if ignored.contains(&token) {
                continue;
            }
            let has_tech_shape = token.contains('-')
                || token.contains('_')
                || token.bytes().any(|b| b.is_ascii_digit())
                || (!token.is_ascii() && token.chars().count() >= 4);
            if has_tech_shape && token.chars().count() >= 3 {
                if !strong_terms.contains(&token) {
                    strong_terms.push(token.clone());
                }
            }
            if token.chars().count() >= 3 && !overlap_tokens.contains(&token) {
                overlap_tokens.push(token);
            }
        }
        if !strong_terms.is_empty() || overlap_tokens.len() >= 2 {
            patterns.push(FalsifiedPattern {
                strong_terms,
                overlap_tokens,
            });
        }
    }
    patterns
}

fn hits_falsified(candidate_text: &str, patterns: &[FalsifiedPattern]) -> bool {
    let lower = candidate_text.to_ascii_lowercase();
    if lower.contains("[falsified]") {
        return true;
    }
    for pat in patterns {
        if pat.strong_terms.iter().any(|term| lower.contains(term)) {
            return true;
        }
        if pat.overlap_tokens.len() >= 2 {
            let hits = pat
                .overlap_tokens
                .iter()
                .filter(|tok| lower.contains(tok.as_str()))
                .count();
            if hits >= 2 {
                return true;
            }
        }
    }
    false
}

fn hits_disliked_signal(candidate_text: &str, disliked: &[String]) -> bool {
    let lower = candidate_text.to_ascii_lowercase();
    for raw in disliked {
        let base = raw.split('（').next().unwrap_or(raw).trim();
        let norm = base.to_ascii_lowercase();
        if norm.chars().count() >= 4 && lower.contains(&norm) {
            return true;
        }
    }
    false
}

fn tokenize_terms(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in text.chars() {
        if ch.is_alphanumeric() || ch == '_' || ch == '-' {
            cur.push(ch.to_ascii_lowercase());
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn normalize_title_key(raw: &str) -> String {
    raw.trim()
        .to_ascii_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric() || !c.is_whitespace() && !c.is_ascii_punctuation())
        .collect()
}

fn collapse_ws(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn clip_chars(raw: &str, max_chars: usize) -> String {
    let count = raw.chars().count();
    if count <= max_chars {
        return raw.to_owned();
    }
    raw.chars().take(max_chars).collect()
}

fn acquire_lock(root: &Path) -> Result<fs::File> {
    fs::create_dir_all(root).map_err(|e| format!("CRUISE_DIR_CREATE:{e}"))?;
    let _ = fs::set_permissions(root, fs::Permissions::from_mode(0o700));
    let lock_path = root.join(".cruise.lock");
    let file = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("CRUISE_LOCK_OPEN:{e}"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive)
        .map_err(|e| format!("CRUISE_LOCK_FLOCK:{e}"))?;
    Ok(file)
}

fn write_atomic(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("CRUISE_DIR_CREATE:{e}"))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.tmp.{}.{}", std::process::id(), seq));
    fs::write(&tmp, content.as_bytes()).map_err(|e| format!("CRUISE_TMP_WRITE:{e}"))?;
    let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    fs::rename(&tmp, path).map_err(|e| format!("CRUISE_RENAME:{e}"))?;
    Ok(())
}

/// Optional background idle monitor spawned by `loop-engine`.
/// Default `auto_idle_enabled == false`, so this performs zero LLM calls unless enabled.
pub fn spawn_idle_watcher(store: Arc<Store>, stop: Arc<AtomicBool>) -> JoinHandle<()> {
    thread::spawn(move || {
        while !stop.load(Ordering::Acquire) {
            for _ in 0..60 {
                if stop.load(Ordering::Acquire) {
                    return;
                }
                thread::sleep(Duration::from_secs(1));
            }
            let _ = check_and_run_idle_once(&store);
        }
    })
}

pub fn check_and_run_idle_once(store: &Store) -> Result<bool> {
    let cruise_root = cruise_dir_for_db(store.path());
    let config = load_config(&cruise_root)?;
    if !config.auto_idle_enabled || frequency_cooldown_secs(&config.frequency).is_none() {
        return Ok(false);
    }
    let active_task_count = store.active_task_count()?;
    let now_unix = model::unix_now();
    let seconds_since_last_activity = match store.last_activity_timestamp()? {
        Some(ts) => parse_rfc3339_unix(&ts)
            .map(|last| now_unix.saturating_sub(last))
            .unwrap_or(u64::MAX),
        None => u64::MAX,
    };

    let capsules_root = capsules::capsules_root_for_db(store.path());
    let memory_root = memory::memory_root_for_db(store.path());
    let caps = capsules::ensure_builtin_capsules(&capsules_root)?;
    let proposals_file = load_proposals_file(&cruise_root)?;
    let known_workspaces = store.list_workspace_memory(50).unwrap_or_default();

    let mut triggered_any = false;
    for cap in caps {
        let seconds_since_last_cruise = proposals_file
            .last_runs
            .get(&cap.id)
            .and_then(|run| parse_rfc3339_unix(&run.ran_at))
            .map(|ran| now_unix.saturating_sub(ran));

        let ctx = IdleCruiseContext {
            active_task_count,
            seconds_since_last_activity,
            seconds_since_last_cruise,
        };
        if should_trigger_idle_cruise(&config, &ctx) {
            let _ = run_cruise_for_capsule(
                &cruise_root,
                &capsules_root,
                &memory_root,
                &cap.id,
                &known_workspaces,
            );
            triggered_any = true;
            // Only cruise one capsule per idle wake tick to stay maximally restrained.
            break;
        }
    }
    Ok(triggered_any)
}

fn parse_rfc3339_unix(raw: &str) -> Option<u64> {
    DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|dt| dt.with_timezone(&Utc).timestamp().max(0) as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::memory::append_entry;

    struct MockLlm {
        response: Result<String>,
    }

    impl CruiseLlm for MockLlm {
        fn complete(&self, _sys: &str, _user: &str, _session_id: &str) -> Result<String> {
            self.response.clone()
        }
    }

    #[test]
    fn config_defaults_persistence_and_clamping() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        let default_cfg = load_config(root).unwrap();
        assert!(!default_cfg.auto_idle_enabled);
        assert_eq!(default_cfg.frequency, "manual");
        assert_eq!(default_cfg.idle_threshold_minutes, 30);
        assert_eq!(default_cfg.max_proposals_per_run, 2);

        let updated = CruiseConfig {
            auto_idle_enabled: true,
            frequency: "hourly".into(),
            idle_threshold_minutes: 60,
            max_proposals_per_run: 5,
        };
        let saved = save_config(root, &updated).unwrap();
        assert_eq!(saved.max_proposals_per_run, 2);
        assert!(saved.auto_idle_enabled);

        let reloaded = load_config(root).unwrap();
        assert_eq!(reloaded, saved);

        let bad = CruiseConfig {
            frequency: "every_minute".into(),
            ..Default::default()
        };
        assert!(save_config(root, &bad).is_err());

        let bad_threshold = CruiseConfig {
            idle_threshold_minutes: 5,
            ..Default::default()
        };
        assert!(save_config(root, &bad_threshold).is_err());
    }

    #[test]
    fn should_trigger_idle_cruise_respects_all_gates() {
        let mut cfg = CruiseConfig::default();
        let ctx_idle = IdleCruiseContext {
            active_task_count: 0,
            seconds_since_last_activity: 3600,
            seconds_since_last_cruise: None,
        };
        // Default auto_idle_enabled = false -> never triggers.
        assert!(!should_trigger_idle_cruise(&cfg, &ctx_idle));

        // Enabled + manual -> never triggers.
        cfg.auto_idle_enabled = true;
        assert!(!should_trigger_idle_cruise(&cfg, &ctx_idle));

        // Hourly enabled, but active task running -> blocked.
        cfg.frequency = "hourly".into();
        cfg.idle_threshold_minutes = 30;
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 1,
                seconds_since_last_activity: 3600,
                seconds_since_last_cruise: None,
            }
        ));

        // Idle time below threshold -> blocked.
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1799,
                seconds_since_last_cruise: None,
            }
        ));

        // Within hourly cooldown -> blocked.
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: Some(3599),
            }
        ));

        // All gates met -> triggers.
        assert!(should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: Some(3600),
            }
        ));

        // Daily requires 86400s cooldown.
        cfg.frequency = "daily".into();
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: Some(86_399),
            }
        ));
        assert!(should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: None,
            }
        ));
    }

    #[test]
    fn cruise_filters_falsified_duplicates_and_caps_at_two() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        // Record a [FALSIFIED] entry in strategy-dev's whitelisted project (`orion-hft`).
        append_entry(
            &memory_root,
            Some("orion-hft"),
            "research",
            "p620",
            None,
            "[FALSIFIED] rsi-14 均线交叉反转信号在跨标的样本外 IC 为负",
        )
        .unwrap();

        let mock = MockLlm {
            response: Ok(r#"```json
            {
              "summary": "发现 2 条聚焦跨标的验证的建议",
              "proposals": [
                {
                  "title": "验证 rsi-14 均线交叉反转信号",
                  "why_now": "再试一次",
                  "action_prompt": "跑 rsi-14 均线交叉回测",
                  "demo_hint": null
                },
                {
                  "title": "ORION Stage 4 跨标的微秒延迟基线",
                  "why_now": "当前主线卡在跨标的延迟抖动诊断",
                  "action_prompt": "只读检查 ORION Stage 4 跨标的延迟采样日志并跑轻量对比",
                  "demo_hint": "loop-job run 50ms 延迟直方图"
                },
                {
                  "title": "microfm 盘口失衡物理量纲归一检查",
                  "why_now": "样本外泛化前需确认物理量纲一致",
                  "action_prompt": "只读审计 microfm 特征量纲归一化实现",
                  "demo_hint": null
                },
                {
                  "title": "多余的第三条提案应被硬上限拦截",
                  "why_now": "凑数",
                  "action_prompt": "不应保留",
                  "demo_hint": null
                }
              ]
            }
            ```"#
            .into()),
        };

        let out = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&mock),
        )
        .unwrap();

        // First proposal hit [FALSIFIED] (`rsi-14` / `均线交叉`), fourth exceeded cap of 2.
        assert_eq!(out.new_proposals.len(), 2);
        assert_eq!(out.new_proposals[0].title, "ORION Stage 4 跨标的微秒延迟基线");
        assert_eq!(out.new_proposals[1].title, "microfm 盘口失衡物理量纲归一检查");
        assert_eq!(out.run_status.proposal_count, 2);
        assert_eq!(out.run_status.status, "ok");

        // Second run returning duplicate pending title should filter it out and yield empty.
        let dup_mock = MockLlm {
            response: Ok(r#"{
              "summary": "无新建议",
              "proposals": [
                {
                  "title": "ORION Stage 4 跨标的微秒延迟基线",
                  "why_now": "重复",
                  "action_prompt": "重复",
                  "demo_hint": null
                }
              ]
            }"#
            .into()),
        };
        let second = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&dup_mock),
        )
        .unwrap();
        assert!(second.new_proposals.is_empty());
        assert_eq!(second.run_status.summary, NO_HIGH_VALUE_SUMMARY);
        assert_eq!(second.run_status.status, "empty");
    }

    #[test]
    fn cruise_offline_fallback_and_decide_feedback_loop() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        // Offline fallback (no LLM key) succeeds cleanly with empty list.
        let offline = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            None,
        )
        .unwrap();
        assert!(offline.new_proposals.is_empty());
        assert_eq!(offline.run_status.status, "offline");
        assert_eq!(offline.run_status.summary, NO_HIGH_VALUE_SUMMARY);

        // Generate 2 proposals via mock and test adopt + dismiss feedback loop.
        let mock = MockLlm {
            response: Ok(r#"{
              "summary": "两条 Loop 开发建议",
              "proposals": [
                {
                  "title": "收敛 ObserverClient 重试退避抖动",
                  "why_now": "减少 Tailnet 瞬断时的重试毛刺",
                  "action_prompt": "只读检查 ObserverClient.swift 重试逻辑并给出极简补丁建议",
                  "demo_hint": null
                },
                {
                  "title": "增加花哨的全屏仪表盘弹窗",
                  "why_now": "展示更多图表",
                  "action_prompt": "新增大弹窗",
                  "demo_hint": null
                }
              ]
            }"#
            .into()),
        };
        let run = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&mock),
        )
        .unwrap();
        assert_eq!(run.new_proposals.len(), 2);

        let adopted_id = run.new_proposals[0].id.clone();
        let dismissed_id = run.new_proposals[1].id.clone();

        let snap1 =
            decide_proposal(cruise_root, &capsules_root, &adopted_id, "adopt", None).unwrap();
        let p1 = snap1
            .proposals
            .iter()
            .find(|p| p.id == adopted_id)
            .unwrap();
        assert_eq!(p1.status, CruiseProposalStatus::Adopted);
        assert!(p1.decided_at.is_some());

        // Deciding twice is rejected cleanly.
        assert!(decide_proposal(cruise_root, &capsules_root, &adopted_id, "dismiss", None).is_err());

        let snap2 = decide_proposal(
            cruise_root,
            &capsules_root,
            &dismissed_id,
            "dismiss",
            Some("偏离 Linear 极简"),
        )
        .unwrap();
        let p2 = snap2
            .proposals
            .iter()
            .find(|p| p.id == dismissed_id)
            .unwrap();
        assert_eq!(p2.status, CruiseProposalStatus::Dismissed);
        assert_eq!(p2.dismiss_reason.as_deref(), Some("偏离 Linear 极简"));

        let cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        assert_eq!(
            cap.preference_signals.liked,
            vec!["收敛 ObserverClient 重试退避抖动"]
        );
        assert_eq!(
            cap.preference_signals.disliked,
            vec!["增加花哨的全屏仪表盘弹窗（原因：偏离 Linear 极简）"]
        );
    }

    #[test]
    fn cruise_auto_and_empty_capsule_id_selects_active_capsule() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        let seeded = capsules::ensure_builtin_capsules(&capsules_root).unwrap();
        assert!(!seeded.is_empty());

        // Bump loop-dev use_count so "auto" / "" resolves to loop-dev instead of failing with CAPSULE_NOT_FOUND:auto.
        let mut loop_cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        loop_cap.use_count = 7;
        loop_cap.updated_at = "2026-12-11T10:00:00Z".to_owned();
        capsules::save_capsule(&capsules_root, &loop_cap).unwrap();

        let mock = MockLlm {
            response: Ok(r#"{
              "summary": "Auto 巡航命中 loop-dev",
              "proposals": [
                {
                  "title": "检查 Safari 巡航状态同步",
                  "why_now": "最近高频使用 loop-dev",
                  "action_prompt": "只读检查 MonitorState cruise 状态同步",
                  "demo_hint": null
                }
              ]
            }"#
            .into()),
        };

        let out_auto = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "auto",
            &[],
            Some(&mock),
        )
        .unwrap();
        assert_eq!(out_auto.capsule_id, "loop-dev");
        assert_eq!(out_auto.new_proposals.len(), 1);
        assert_eq!(out_auto.new_proposals[0].capsule_id, "loop-dev");

        // Empty capsule_id also resolves cleanly and filters out "auto" in get_cruise_state.
        let out_empty = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "   ",
            &[],
            None,
        )
        .unwrap();
        assert_eq!(out_empty.capsule_id, "loop-dev");

        let snap = get_cruise_state(cruise_root, Some("auto")).unwrap();
        assert_eq!(snap.proposals.len(), 1);
        assert_eq!(snap.proposals[0].capsule_id, "loop-dev");
    }
}
