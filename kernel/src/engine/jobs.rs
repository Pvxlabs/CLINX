//! Managed long-running job helpers shared by the engine, the projection, the
//! `JobWatcher` and the agent-side `loop-job` CLI.
//!
//! Everything here is process/file inspection plus deterministic formatting.
//! The SQLite state machine lives in `store.rs`; this module never writes.

use crate::engine::{MAX_PROMPT_BYTES, Result, model};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

/// `/proc/<pid>/stat` stime+utime fields are expressed in `USER_HZ` ticks.
const CLOCK_TICKS: f64 = 100.0;
/// Bound on `progress_file` / `metrics_file` content persisted verbatim.
pub const TELEMETRY_FILE_LIMIT: usize = 256 * 1024;
/// Bound on one log tail included in a projection or resume summary.
pub const LOG_TAIL_LIMIT: usize = 16 * 1024;
pub const LOG_TAIL_LINES: usize = 20;
/// SIGTERM grace before a cancelled job group receives SIGKILL.
const CANCEL_GRACE: Duration = Duration::from_secs(5);

fn pid(value: i64) -> Option<rustix::process::Pid> {
    (value > 0)
        .then(|| rustix::process::Pid::from_raw(value as i32))
        .flatten()
}

/// `kill(pid, 0) == 0` (or `EPERM`) means the process still exists. Zombies
/// count as alive: the supervisor that reaps them owns the terminal state.
pub fn process_alive(pid_value: i64) -> bool {
    let Some(pid) = pid(pid_value) else {
        return false;
    };
    match rustix::process::test_kill_process(pid) {
        Ok(()) => true,
        Err(error) => error != rustix::io::Errno::SRCH,
    }
}

pub fn group_alive(pgid: i64) -> bool {
    if pgid <= 1 {
        return false;
    }
    let Some(pid) = rustix::process::Pid::from_raw(pgid as i32) else {
        return false;
    };
    match rustix::process::test_kill_process_group(pid) {
        Ok(()) => true,
        Err(error) => error != rustix::io::Errno::SRCH,
    }
}

fn signal_group(pgid: i64, signal: rustix::process::Signal) {
    if pgid <= 1 {
        return;
    }
    if let Some(pid) = rustix::process::Pid::from_raw(pgid as i32) {
        let _ = rustix::process::kill_process_group(pid, signal);
    }
}

/// SIGTERM, wait up to five seconds, then SIGKILL. Idempotent: a dead group
/// records `ESRCH` on every call and returns immediately.
pub fn terminate_group(pgid: Option<i64>) {
    let Some(pgid) = pgid else {
        return;
    };
    signal_group(pgid, rustix::process::Signal::TERM);
    let deadline = std::time::Instant::now() + CANCEL_GRACE;
    while group_alive(pgid) && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
    if group_alive(pgid) {
        signal_group(pgid, rustix::process::Signal::KILL);
    }
}

/// Parse `(pgrp, utime + stime)` from `/proc/<pid>/stat`.
fn proc_stat_pgrp_and_ticks(pid_value: i64) -> Option<(i64, u64)> {
    let text = fs::read_to_string(format!("/proc/{pid_value}/stat")).ok()?;
    let rest = text.get(text.rfind(')')? + 1..)?;
    let fields = rest.split_whitespace().collect::<Vec<_>>();
    // fields[0] is field 3 (state); pgrp is field 5 (index 2), utime 14 (11), stime 15 (12).
    let pgrp: i64 = fields.get(2)?.parse().ok()?;
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    Some((pgrp, utime + stime))
}

/// `utime + stime` for one process, in clock ticks.
pub fn proc_cpu_ticks(pid_value: i64) -> Option<u64> {
    proc_stat_pgrp_and_ticks(pid_value).map(|(_, ticks)| ticks)
}

/// Resident set size in bytes from `/proc/<pid>/status` (`VmRSS`).
pub fn proc_rss_bytes(pid_value: i64) -> Option<i64> {
    let text = fs::read_to_string(format!("/proc/{pid_value}/status")).ok()?;
    text.lines()
        .find_map(|line| line.strip_prefix("VmRSS:"))
        .and_then(|value| value.split_whitespace().next())
        .and_then(|value| value.parse::<i64>().ok())
        .map(|kb| kb * 1024)
}

/// Aggregate `(cpu_ticks, rss_bytes)` across every process in `pgid`, falling
/// back to the single `pid` when `pgid` is absent or `/proc` has no group match.
pub fn proc_group_sample(pid_value: Option<i64>, pgid_value: Option<i64>) -> Option<(u64, Option<i64>)> {
    if let Some(pgid) = pgid_value.filter(|&value| value > 1)
        && let Ok(entries) = fs::read_dir("/proc")
    {
        let mut total_ticks: u64 = 0;
        let mut total_rss: i64 = 0;
        let mut saw_rss = false;
        let mut matched = 0usize;
        for entry in entries.flatten() {
            let Ok(name) = entry.file_name().into_string() else {
                continue;
            };
            let Ok(member_pid) = name.parse::<i64>() else {
                continue;
            };
            let Some((pgrp, ticks)) = proc_stat_pgrp_and_ticks(member_pid) else {
                continue;
            };
            if pgrp != pgid {
                continue;
            }
            matched += 1;
            total_ticks = total_ticks.saturating_add(ticks);
            if let Some(rss) = proc_rss_bytes(member_pid) {
                total_rss = total_rss.saturating_add(rss);
                saw_rss = true;
            }
        }
        if matched > 0 {
            return Some((total_ticks, saw_rss.then_some(total_rss)));
        }
    }
    let pid_value = pid_value?;
    let ticks = proc_cpu_ticks(pid_value)?;
    Some((ticks, proc_rss_bytes(pid_value)))
}

/// Percentage of one CPU over `elapsed` since the previous sample.
pub fn cpu_percent(previous_ticks: u64, ticks: u64, elapsed: Duration) -> Option<f64> {
    let elapsed = elapsed.as_secs_f64();
    if elapsed <= 0.0 || ticks < previous_ticks {
        return None;
    }
    Some((ticks - previous_ticks) as f64 / CLOCK_TICKS / elapsed * 100.0)
}

/// Read a telemetry file. Values larger than `TELEMETRY_FILE_LIMIT` are
/// replaced by a bounded `{"truncated":...}` record so the JSON column stays
/// queryable.
pub fn read_telemetry_file(path: &str) -> Option<String> {
    let bytes = fs::read(path).ok()?;
    if bytes.len() <= TELEMETRY_FILE_LIMIT {
        return Some(String::from_utf8_lossy(&bytes).into_owned());
    }
    Some(
        json!({
            "truncated": true,
            "original_bytes": bytes.len(),
            "sha256": model::sha(&bytes),
        })
        .to_string(),
    )
}

/// Tail of a job log, bounded by both line count and bytes.
pub fn log_tail(path: Option<&str>, lines: usize) -> String {
    let Some(path) = path.filter(|value| !value.is_empty()) else {
        return String::new();
    };
    let Ok(bytes) = fs::read(path) else {
        return String::new();
    };
    let start = bytes.len().saturating_sub(LOG_TAIL_LIMIT);
    let slice = &bytes[start..];
    let text = String::from_utf8_lossy(slice);
    let collected = text.lines().collect::<Vec<_>>();
    collected
        .get(collected.len().saturating_sub(lines)..)
        .unwrap_or_default()
        .join("\n")
}

#[derive(Clone, Debug)]
pub struct ArtifactCheck {
    pub path: String,
    pub exists: bool,
    pub bytes: Option<u64>,
}

impl ArtifactCheck {
    pub fn ok(&self) -> bool {
        self.exists && self.bytes.is_some_and(|bytes| bytes > 0)
    }

    pub fn to_json(&self) -> Value {
        json!({
            "path": self.path,
            "exists": self.exists,
            "bytes": self.bytes,
            "ok": self.ok(),
        })
    }
}

/// Verify `expected_artifacts_json`. Accepted shapes:
/// `["/path/a", "/path/b"]` and `[{"path": "/a", "min_bytes": 1}]`.
pub fn verify_artifacts(value: Option<&str>) -> Vec<ArtifactCheck> {
    let Some(value) = value.filter(|value| !value.trim().is_empty()) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(value) else {
        return Vec::new();
    };
    let entries = match parsed {
        Value::Array(entries) => entries,
        other => vec![other],
    };
    let mut checks = Vec::with_capacity(entries.len());
    for entry in entries {
        let path = match &entry {
            Value::String(path) => path.clone(),
            Value::Object(object) => object
                .get("path")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned(),
            _ => continue,
        };
        if path.is_empty() {
            continue;
        }
        let metadata = fs::metadata(&path).ok();
        checks.push(ArtifactCheck {
            path,
            exists: metadata.is_some(),
            bytes: metadata.map(|meta| meta.len()),
        });
    }
    checks
}

fn progress_counters(progress: Option<&Value>) -> Option<(String, String)> {
    let progress = progress?.as_object()?;
    for (current_key, total_key) in [
        ("current", "total"),
        ("completed", "total"),
        ("done", "total"),
        ("step", "steps"),
    ] {
        if let (Some(current), Some(total)) = (
            progress.get(current_key).and_then(Value::as_u64),
            progress.get(total_key).and_then(Value::as_u64),
        ) {
            return Some((current.to_string(), total.to_string()));
        }
    }
    None
}

fn progress_fraction(progress: Option<&Value>) -> Option<f64> {
    let progress = progress?.as_object()?;
    for (current_key, total_key) in [
        ("done", "total"),
        ("current", "total"),
        ("completed", "total"),
        ("step", "steps"),
    ] {
        if let (Some(current), Some(total)) = (
            progress.get(current_key).and_then(Value::as_f64),
            progress.get(total_key).and_then(Value::as_f64),
        ) && total > 0.0
        {
            return Some((current / total).clamp(0.0, 1.0));
        }
    }
    if let Some(fraction) = progress.get("fraction").and_then(Value::as_f64)
        && fraction.is_finite()
    {
        return Some(fraction.clamp(0.0, 1.0));
    }
    for key in ["pct", "percent"] {
        if let Some(pct) = progress.get(key).and_then(Value::as_f64)
            && pct.is_finite()
        {
            return Some((pct / 100.0).clamp(0.0, 1.0));
        }
    }
    None
}

fn estimate_eta_seconds(
    state: &str,
    elapsed: Option<i64>,
    progress: Option<&Value>,
) -> Option<i64> {
    if !model::job_active(state) {
        return None;
    }
    if let Some(explicit) = progress
        .and_then(Value::as_object)
        .and_then(|obj| obj.get("eta_seconds"))
        .and_then(Value::as_f64)
        && explicit.is_finite()
        && explicit >= 0.0
    {
        return Some(explicit.round() as i64);
    }
    let elapsed = elapsed.filter(|&secs| secs >= 2)?;
    let fraction = progress_fraction(progress)?;
    if fraction > 0.001 && fraction < 0.999 {
        let remaining = (elapsed as f64) * (1.0 - fraction) / fraction;
        if remaining.is_finite() && remaining >= 0.0 {
            return Some(remaining.round() as i64);
        }
    }
    None
}

/// Human label for `current_activity` while a task waits on jobs, e.g.
/// `"Running job train (20/60)"`.
pub fn activity_label(jobs: &[model::JobRow]) -> Option<String> {
    let active = jobs.iter().find(|job| model::job_active(&job.state))?;
    let progress = active
        .progress_json
        .as_deref()
        .and_then(|value| serde_json::from_str::<Value>(value).ok());
    let suffix = match progress_counters(progress.as_ref()) {
        Some((current, total)) => format!(" ({current}/{total})"),
        None => progress
            .as_ref()
            .and_then(|value| {
                value
                    .get("pct")
                    .and_then(Value::as_f64)
                    .or_else(|| value.get("percent").and_then(Value::as_f64))
            })
            .map(|percent| format!(" ({percent:.0}%)"))
            .unwrap_or_default(),
    };
    Some(format!("Running job {}{suffix}", active.name))
}

/// Projection shape shared by `GET /v1/tasks/{ref}` and `loop_get_task`.
pub fn job_json(job: &model::JobRow, observed_at: &str) -> Value {
    let elapsed = model::seconds_between(
        &job.started_at,
        job.completed_at.as_deref().unwrap_or(observed_at),
    );
    let progress = job
        .progress_json
        .as_deref()
        .and_then(|value| serde_json::from_str::<Value>(value).ok());
    let eta_seconds = estimate_eta_seconds(&job.state, elapsed, progress.as_ref());
    let artifacts = verify_artifacts(job.expected_artifacts_json.as_deref());
    json!({
        "job_ref": job.job_ref,
        "name": job.name,
        "state": job.state,
        "pid": job.pid,
        "pgid": job.pgid,
        "exit_code": job.exit_code,
        "cpu_pct": job.cpu_pct,
        "rss_bytes": job.rss_bytes,
        "elapsed_seconds": elapsed,
        "eta_seconds": eta_seconds,
        "command": job.command,
        "cwd": job.cwd,
        "params": job
            .params_json
            .as_deref()
            .and_then(|value| serde_json::from_str::<Value>(value).ok()),
        "progress": progress,
        "metrics": job
            .metrics_json
            .as_deref()
            .and_then(|value| serde_json::from_str::<Value>(value).ok()),
        "log_path": job.log_path,
        "log_tail": log_tail(job.log_path.as_deref(), LOG_TAIL_LINES),
        "expected_artifacts": artifacts.iter().map(ArtifactCheck::to_json).collect::<Vec<_>>(),
        "started_at": job.started_at,
        "updated_at": job.updated_at,
        "completed_at": job.completed_at,
    })
}

pub fn jobs_json(jobs: &[model::JobRow], observed_at: &str) -> Value {
    Value::Array(jobs.iter().map(|job| job_json(job, observed_at)).collect())
}

/// Structured continuation context appended to `effective_prompt` when every
/// job of a task has finished.
pub fn summary_block(task: &model::TaskRow, jobs: &[model::JobRow]) -> String {
    summary_block_with_notes(task, jobs, &std::collections::BTreeMap::new())
}

/// Same as `summary_block`, with optional per-job advisory lines (such as
/// `.loop/gates.toml` checks and `vs champion` metric deltas).
pub fn summary_block_with_notes(
    task: &model::TaskRow,
    jobs: &[model::JobRow],
    notes: &std::collections::BTreeMap<String, Vec<String>>,
) -> String {
    let mut block = String::new();
    block.push_str("[Managed Jobs Summary]\n");
    block.push_str(&format!("task: {}\n", task.task_ref));
    for job in jobs {
        let elapsed = model::seconds_between(
            &job.started_at,
            job.completed_at.as_deref().unwrap_or(&job.updated_at),
        )
        .unwrap_or(0);
        block.push_str(&format!(
            "- {} ({}): {} exit={} elapsed={}s\n",
            job.name,
            job.job_ref,
            job.state,
            job.exit_code
                .map(|code| code.to_string())
                .unwrap_or_else(|| "none".into()),
            elapsed
        ));
        let artifacts = verify_artifacts(job.expected_artifacts_json.as_deref());
        if !artifacts.is_empty() {
            let rendered = artifacts
                .iter()
                .map(|check| {
                    let status = if check.ok() { "ok" } else { "FAILED" };
                    format!("{}={}", status, check.path)
                })
                .collect::<Vec<_>>()
                .join(", ");
            block.push_str(&format!("  artifacts: {rendered}\n"));
        }
        if let Some(job_notes) = notes.get(&job.job_ref) {
            for line in job_notes {
                if !line.trim().is_empty() {
                    block.push_str(&format!("  {line}\n"));
                }
            }
        }
        let tail = log_tail(job.log_path.as_deref(), LOG_TAIL_LINES);
        if !tail.trim().is_empty() {
            block.push_str("  log tail:\n");
            for line in tail.lines() {
                block.push_str(&format!("    {line}\n"));
            }
        }
        if let Some(prompt) = job
            .on_complete_prompt
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            block.push_str(&format!("  on_complete: {prompt}\n"));
        }
    }
    block
}

pub fn cap_prompt(prompt: &str) -> Result<()> {
    if prompt.len() > MAX_PROMPT_BYTES {
        return Err("PROMPT_TOO_LARGE".into());
    }
    Ok(())
}

/// Default log location for `loop-job run` when `--log` is omitted.
pub fn default_log_path(job_ref: &str) -> PathBuf {
    std::env::temp_dir()
        .join("loop-jobs")
        .join(format!("{job_ref}.log"))
}

pub fn ensure_parent(path: &Path) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|_| "JOB_LOG_DIR_UNAVAILABLE")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn job(name: &str, state: &str, exit_code: Option<i64>) -> model::JobRow {
        model::JobRow {
            job_ref: format!("job_{name}"),
            task_ref: "tsk_test".into(),
            execution_ref: None,
            name: name.into(),
            command: "sleep 1".into(),
            cwd: "/tmp".into(),
            pid: None,
            pgid: None,
            state: state.into(),
            exit_code,
            log_path: None,
            params_json: None,
            progress_file: None,
            metrics_file: None,
            progress_json: None,
            metrics_json: None,
            expected_artifacts_json: None,
            on_complete_prompt: None,
            cpu_pct: None,
            rss_bytes: None,
            started_at: model::now(),
            updated_at: model::now(),
            completed_at: None,
        }
    }

    #[test]
    fn activity_label_summarises_machine_readable_progress() {
        let mut active = job("train", "RUNNING", None);
        assert_eq!(
            activity_label(&[active.clone()]).unwrap(),
            "Running job train"
        );
        active.progress_json = Some(r#"{"current":20,"total":60}"#.into());
        assert_eq!(
            activity_label(&[active.clone()]).unwrap(),
            "Running job train (20/60)"
        );
        active.progress_json = Some(r#"{"percent":42.5}"#.into());
        assert_eq!(
            activity_label(&[active]).unwrap(),
            "Running job train (42%)"
        );
        assert!(activity_label(&[job("done", "COMPLETED", Some(0))]).is_none());
    }

    #[test]
    fn artifact_verification_accepts_strings_and_objects() {
        let dir = tempfile::tempdir().unwrap();
        let present = dir.path().join("present.txt");
        fs::write(&present, b"data").unwrap();
        let missing = dir.path().join("missing.txt");
        let expected = json!([present.to_string_lossy(), missing.to_string_lossy()]);
        let checks = verify_artifacts(Some(&expected.to_string()));
        assert_eq!(checks.len(), 2);
        assert!(checks[0].ok());
        assert!(!checks[1].ok());
    }

    #[test]
    fn summary_block_includes_status_exit_artifacts_and_prompt() {
        let dir = tempfile::tempdir().unwrap();
        let artifact = dir.path().join("out.bin");
        fs::write(&artifact, b"ok").unwrap();
        let log = dir.path().join("job.log");
        fs::write(&log, b"line one\nline two\n").unwrap();
        let mut row = job("train", "COMPLETED", Some(0));
        row.log_path = Some(log.to_string_lossy().into_owned());
        row.expected_artifacts_json = Some(json!([artifact.to_string_lossy()]).to_string());
        row.on_complete_prompt = Some("Summarise the run".into());
        row.completed_at = Some(model::now());
        let task = model::TaskRow {
            task_ref: "tsk_test".into(),
            workspace: "/tmp".into(),
            project: "tmp".into(),
            title: "t".into(),
            host: "p620".into(),
            provider: "claude".into(),
            model: None,
            prompt: "do".into(),
            effective_prompt: "do".into(),
            state: model::TASK_RUNNING.into(),
            stage: model::STAGE_WAITING_JOBS.into(),
            queue_reason: None,
            priority: 0,
            retry_required: false,
            created_at: model::now(),
            updated_at: model::now(),
            started_at: None,
            last_progress_at: None,
            completed_at: None,
            cancel_requested_at: None,
            error_code: None,
            error_message: None,
            result_status: None,
            result_text: None,
            parent_task_id: None,
            tmux_session: None,
            tmux_tag: None,
            execution_mode: "stdio".into(),
            continue_session: false,
            parent_session_id: None,
            pending_question: None,
        };
        let block = summary_block(&task, &[row]);
        assert!(block.contains("[Managed Jobs Summary]"));
        assert!(block.contains("COMPLETED exit=0"));
        assert!(block.contains("artifacts: ok="));
        assert!(block.contains("line two"));
        assert!(block.contains("on_complete: Summarise the run"));
    }
}
