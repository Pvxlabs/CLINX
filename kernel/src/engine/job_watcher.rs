//! Background sampler for managed long-running jobs.
//!
//! Every two seconds the watcher:
//!
//! 1. samples live `/proc` CPU/RSS for each `STARTING`/`RUNNING` job,
//! 2. ingests `progress_file` / `metrics_file` and emits throttled
//!    `job.progress` events,
//! 3. fails a job whose process died without a supervisor completion, and
//! 4. when every job of a `WAITING_JOBS` task is terminal, emits
//!    `task.jobs_finished` and re-queues the same task for `attempt + 1` with
//!    the structured `[Managed Jobs Summary]` continuation prompt.
//!
//! The watcher never launches or signals a job: `loop-job` and cancellation do.

use crate::engine::{Result, Store, experiments, jobs, model};
use serde_json::json;
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const SAMPLE_INTERVAL: Duration = Duration::from_millis(2_000);
/// A job process must stay dead across this grace before the watcher declares
/// it failed, giving the detached supervisor time to write its real exit code.
const DEAD_GRACE: Duration = Duration::from_secs(5);
/// Minimum spacing between `job.progress` events for one job.
const PROGRESS_THROTTLE: Duration = Duration::from_secs(10);

pub struct Handle {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

#[derive(Default)]
pub struct WatchState {
    cpu: HashMap<String, (u64, Instant)>,
    dead_since: HashMap<String, Instant>,
    progress_at: HashMap<String, Instant>,
}

pub fn start(store: Arc<Store>) -> Handle {
    let stop = Arc::new(AtomicBool::new(false));
    let thread_stop = stop.clone();
    let thread = thread::spawn(move || run(store, thread_stop));
    Handle {
        stop,
        thread: Some(thread),
    }
}

pub fn stop(mut handle: Handle) {
    handle.stop.store(true, Ordering::Release);
    if let Some(thread) = handle.thread.take() {
        let _ = thread.join();
    }
}

fn run(store: Arc<Store>, stop: Arc<AtomicBool>) {
    let mut state = WatchState::default();
    loop {
        if let Err(error) = tick(&store, &mut state) {
            eprintln!("loop-engine job watcher: {error}");
        }
        let deadline = Instant::now() + SAMPLE_INTERVAL;
        while Instant::now() < deadline {
            if stop.load(Ordering::Acquire) {
                return;
            }
            thread::sleep(Duration::from_millis(100));
        }
    }
}

/// One sampler pass. Public so tests can drive the transition deterministically
/// without waiting on the two-second loop.
pub fn tick(store: &Store, state: &mut WatchState) -> Result<()> {
    sample_active(store, state)?;
    resume_waiting(store)?;
    Ok(())
}

fn sample_active(store: &Store, state: &mut WatchState) -> Result<()> {
    let active = store.list_active_jobs()?;
    let now = Instant::now();
    let live_refs = active
        .iter()
        .map(|job| job.job_ref.clone())
        .collect::<Vec<_>>();
    state
        .cpu
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));
    state
        .dead_since
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));
    state
        .progress_at
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));

    for job in active {
        let mut cpu_pct = None;
        let mut rss_bytes = None;
        let mut observed_alive = None;
        if job.pid.is_some() || job.pgid.is_some() {
            if let Some((ticks, rss)) = jobs::proc_group_sample(job.pid, job.pgid) {
                observed_alive = Some(true);
                if let Some((previous_ticks, at)) = state.cpu.get(&job.job_ref) {
                    cpu_pct = jobs::cpu_percent(*previous_ticks, ticks, now.duration_since(*at));
                }
                state.cpu.insert(job.job_ref.clone(), (ticks, now));
                rss_bytes = rss;
            } else if job.pid.is_some() {
                observed_alive = Some(false);
            }
        }

        let progress = job
            .progress_file
            .as_deref()
            .and_then(jobs::read_telemetry_file);
        let metrics = job
            .metrics_file
            .as_deref()
            .and_then(jobs::read_telemetry_file);

        if observed_alive == Some(true) && job.state == model::JOB_STARTING {
            store.update_job_telemetry(
                &job.job_ref,
                None,
                None,
                Some(model::JOB_RUNNING),
                cpu_pct,
                rss_bytes,
                progress.as_deref(),
                metrics.as_deref(),
            )?;
        } else if cpu_pct.is_some()
            || rss_bytes.is_some()
            || progress.is_some()
            || metrics.is_some()
        {
            store.update_job_telemetry(
                &job.job_ref,
                None,
                None,
                None,
                cpu_pct,
                rss_bytes,
                progress.as_deref(),
                metrics.as_deref(),
            )?;
        }

        let changed = progress.as_deref() != job.progress_json.as_deref()
            || metrics.as_deref() != job.metrics_json.as_deref();
        let due = state
            .progress_at
            .get(&job.job_ref)
            .is_none_or(|at| now.duration_since(*at) >= PROGRESS_THROTTLE);
        if changed || due {
            let payload = json!({
                "job_ref": job.job_ref,
                "name": job.name,
                "state": job.state,
                "cpu_pct": cpu_pct.or(job.cpu_pct),
                "rss_bytes": rss_bytes.or(job.rss_bytes),
                "progress": progress
                    .as_deref()
                    .and_then(|value| serde_json::from_str::<serde_json::Value>(value).ok())
                    .or_else(|| job.progress_json.as_deref().and_then(|v| serde_json::from_str(v).ok())),
                "metrics": metrics
                    .as_deref()
                    .and_then(|value| serde_json::from_str::<serde_json::Value>(value).ok())
                    .or_else(|| job.metrics_json.as_deref().and_then(|v| serde_json::from_str(v).ok())),
            });
            let _ = store.append_event(
                &job.task_ref,
                job.execution_ref.as_deref(),
                "job.progress",
                "exact",
                None,
                &payload,
            );
            state.progress_at.insert(job.job_ref.clone(), now);
        }

        let eff_progress = progress.as_deref().or(job.progress_json.as_deref());
        let eff_metrics = metrics.as_deref().or(job.metrics_json.as_deref());
        if let Some(reason) = check_prune_rule(job.params_json.as_deref(), eff_progress, eff_metrics) {
            jobs::terminate_group(job.pgid);
            store.cancel_job(&job.job_ref)?;
            state.dead_since.remove(&job.job_ref);
            state.cpu.remove(&job.job_ref);
            state.progress_at.remove(&job.job_ref);
            let _ = store.append_event(
                &job.task_ref,
                job.execution_ref.as_deref(),
                "job.pruned",
                "exact",
                None,
                &json!({
                    "job_ref": job.job_ref,
                    "name": job.name,
                    "reason": reason,
                }),
            );
            continue;
        }

        if observed_alive == Some(false) {
            let first = *state.dead_since.entry(job.job_ref.clone()).or_insert(now);
            if now.duration_since(first) >= DEAD_GRACE {
                store.finish_job(&job.job_ref, model::JOB_FAILED, Some(-1))?;
                state.dead_since.remove(&job.job_ref);
                state.cpu.remove(&job.job_ref);
                let _ = store.append_event(
                    &job.task_ref,
                    job.execution_ref.as_deref(),
                    "job.failed",
                    "exact",
                    None,
                    &json!({
                        "job_ref": job.job_ref,
                        "name": job.name,
                        "exit_code": -1,
                        "reason": "PROCESS_DIED_WITHOUT_SUPERVISOR",
                    }),
                );
            }
        } else if observed_alive == Some(true) {
            state.dead_since.remove(&job.job_ref);
        }
    }
    Ok(())
}

fn resume_waiting(store: &Store) -> Result<()> {
    for task in store.list_waiting_jobs_tasks()? {
        let task_jobs = store.list_jobs_for_task(&task.task_ref)?;
        if task_jobs.iter().any(|job| model::job_active(&job.state)) {
            continue;
        }
        let artifacts = task_jobs
            .iter()
            .flat_map(|job| jobs::verify_artifacts(job.expected_artifacts_json.as_deref()))
            .collect::<Vec<_>>();
        let all_artifacts_ok = artifacts.iter().all(jobs::ArtifactCheck::ok);
        let _ = store.append_event(
            &task.task_ref,
            None,
            "task.jobs_finished",
            "exact",
            None,
            &json!({
                "jobs": task_jobs.iter().map(|job| json!({
                    "job_ref": job.job_ref,
                    "name": job.name,
                    "state": job.state,
                    "exit_code": job.exit_code,
                })).collect::<Vec<_>>(),
                "all_artifacts_ok": all_artifacts_ok,
                "artifacts": artifacts.iter().map(jobs::ArtifactCheck::to_json).collect::<Vec<_>>(),
            }),
        );
        store.resume_from_jobs(&task.task_ref)?;
    }
    Ok(())
}

/// Parse a normalized `[0.0, 1.0]` progress fraction from `progress_json`.
fn progress_fraction(progress_json: &str) -> Option<f64> {
    let value: serde_json::Value = serde_json::from_str(progress_json).ok()?;
    let obj = value.as_object()?;
    if let Some(pct) = obj.get("pct").and_then(serde_json::Value::as_f64) {
        return Some(if pct > 1.0 { pct / 100.0 } else { pct }.clamp(0.0, 1.0));
    }
    if let Some(frac) = obj.get("fraction").and_then(serde_json::Value::as_f64) {
        return Some(frac.clamp(0.0, 1.0));
    }
    let step = obj
        .get("step")
        .or_else(|| obj.get("current"))
        .or_else(|| obj.get("done"))
        .and_then(serde_json::Value::as_f64)?;
    let total = obj
        .get("total")
        .or_else(|| obj.get("steps"))
        .and_then(serde_json::Value::as_f64)?;
    (total > 0.0).then(|| (step / total).clamp(0.0, 1.0))
}

/// Opt-in runtime early-stop check configured via `params_json.prune_rule`.
///
/// Example `params_json`:
/// `{"prune_rule": {"min_progress": 0.30, "metric": "net_bp", "op": "<", "value": -2.0}}`
///
/// Jobs without `prune_rule` are never pruned.
fn check_prune_rule(
    params_json: Option<&str>,
    progress_json: Option<&str>,
    metrics_json: Option<&str>,
) -> Option<String> {
    let params: serde_json::Value = serde_json::from_str(params_json?).ok()?;
    let rule = params.get("prune_rule")?.as_object()?;
    let metric_key = rule.get("metric")?.as_str()?.trim();
    let op = rule.get("op")?.as_str()?.trim();
    let threshold = rule.get("value")?.as_f64()?;
    let min_progress = rule
        .get("min_progress")
        .and_then(serde_json::Value::as_f64)
        .unwrap_or(0.0);
    if min_progress > 0.0 {
        let frac = progress_fraction(progress_json?)?;
        if frac < min_progress {
            return None;
        }
    }
    let actual = experiments::extract_metric(metrics_json, metric_key)?;
    let triggered = match op {
        "<" => actual < threshold,
        "<=" => actual <= threshold,
        ">" => actual > threshold,
        ">=" => actual >= threshold,
        _ => false,
    };
    triggered.then(|| {
        format!("PRUNE_RULE_TRIGGERED:{metric_key} ({actual:.4}) {op} {threshold:.4}")
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::{JobRegistration, SubmitRequest};

    fn store(dir: &tempfile::TempDir) -> Arc<Store> {
        Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap())
    }

    fn queued_task(store: &Store, dir: &tempfile::TempDir) -> model::TaskRow {
        store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "run a job".into(),
                title: None,
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
            })
            .unwrap()
    }

    fn register(store: &Store, task: &model::TaskRow, job_ref: &str, state: &str) {
        store
            .register_job(&JobRegistration {
                job_ref: job_ref.into(),
                task_ref: task.task_ref.clone(),
                execution_ref: None,
                name: "train".into(),
                command: "sleep 30".into(),
                cwd: "/tmp".into(),
                pid: None,
                pgid: None,
                state: state.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: Some("Write the report".into()),
                started_at: model::now(),
            })
            .unwrap();
    }

    #[test]
    fn finished_jobs_requeue_the_task_with_a_summary() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        register(&store, &task, "job_a", "RUNNING");
        assert!(store.set_waiting_jobs(&task.task_ref, "exe_1").unwrap());
        let parked = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(parked.state, model::TASK_RUNNING);
        assert_eq!(parked.stage, model::STAGE_WAITING_JOBS);

        // Still active: the watcher must not resume.
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().stage,
            model::STAGE_WAITING_JOBS
        );

        store
            .finish_job("job_a", model::JOB_COMPLETED, Some(0))
            .unwrap();
        let job = store.get_job("job_a").unwrap().unwrap();
        assert_eq!(job.state, model::JOB_COMPLETED);
        assert_eq!(job.exit_code, Some(0));

        tick(&store, &mut state).unwrap();
        let resumed = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(resumed.state, model::TASK_QUEUED);
        assert!(resumed.effective_prompt.contains("[Managed Jobs Summary]"));
        assert!(
            resumed
                .effective_prompt
                .contains("on_complete: Write the report")
        );

        // A second claim uses attempt 2 on the same task_ref.
        assert!(store.claim(&task.task_ref, "exe_2").unwrap());
        assert_eq!(
            store
                .latest_execution(&task.task_ref)
                .unwrap()
                .unwrap()
                .attempt,
            2
        );
    }

    #[test]
    fn dead_processes_are_failed_after_the_grace_window() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        store
            .register_job(&JobRegistration {
                job_ref: "job_dead".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: None,
                name: "dead".into(),
                command: "true".into(),
                cwd: "/tmp".into(),
                pid: None,
                pgid: None,
                state: "RUNNING".into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        // Simulate a process that already exited: the watcher records the first
        // dead observation but must not fail it inside the grace window.
        store
            .update_job_telemetry(
                "job_dead",
                Some(2_147_483_647),
                None,
                None,
                None,
                None,
                None,
                None,
            )
            .unwrap();
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_job("job_dead").unwrap().unwrap().state,
            model::JOB_RUNNING
        );
        // Backdate the observation instead of sleeping five seconds.
        state
            .dead_since
            .insert("job_dead".into(), Instant::now() - DEAD_GRACE);
        tick(&store, &mut state).unwrap();
        let failed = store.get_job("job_dead").unwrap().unwrap();
        assert_eq!(failed.state, model::JOB_FAILED);
        assert_eq!(failed.exit_code, Some(-1));
    }

    #[test]
    fn opt_in_prune_rule_cancels_underperforming_job() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        let progress_path = dir.path().join("progress.json");
        let metrics_path = dir.path().join("metrics.json");
        std::fs::write(&progress_path, r#"{"step": 2, "total": 10}"#).unwrap();
        std::fs::write(&metrics_path, r#"{"net_bp": -3.5}"#).unwrap();

        store
            .register_job(&JobRegistration {
                job_ref: "job_prune".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "cand-a".into(),
                command: "sleep 30".into(),
                cwd: dir.path().display().to_string(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: Some(
                    r#"{"prune_rule": {"min_progress": 0.30, "metric": "net_bp", "op": "<", "value": -2.0}}"#
                        .into(),
                ),
                progress_file: Some(progress_path.display().to_string()),
                metrics_file: Some(metrics_path.display().to_string()),
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        // At 20% progress (< 30%), prune rule must NOT fire.
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_job("job_prune").unwrap().unwrap().state,
            model::JOB_RUNNING
        );

        // At 40% progress (>= 30%) with net_bp = -3.5 < -2.0, prune rule fires.
        std::fs::write(&progress_path, r#"{"step": 4, "total": 10}"#).unwrap();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_job("job_prune").unwrap().unwrap().state,
            model::JOB_CANCELLED
        );
    }
}
