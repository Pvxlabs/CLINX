//! `loop-job` — agent-side registration CLI for managed long-running jobs.
//!
//! The kernel treats an agent turn as finished when the provider stops
//! producing events, even if the agent started a two-hour training run. This
//! CLI bridges that gap: the agent launches its work through `loop-job run
//! --detach`, the detached supervisor owns the process group, writes exact
//! exit codes into `task_jobs`, and the engine's `JobWatcher` resumes the task
//! when every job is done.
//!
//! Modes:
//!   run [opts] -- <cmd> [args...]     foreground (no `--detach`) or detached
//!   _supervise [opts] --job <ref> -- <cmd>   internal detached supervisor
//!   status --task <ref>               list a task's jobs
//!   update --job <ref> [--progress <json>] [--metrics <json>]
//!   cancel --job <ref>                SIGTERM then SIGKILL the process group
#![forbid(unsafe_code)]

use loop_decision_kernel::engine::{Result, Store, config, jobs, model, store::JobRegistration};
use serde_json::{Value, json};
use std::{
    env,
    fs::{self, OpenOptions},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

const SUPERVISE: &str = "_supervise";
const PIPED_POLL: Duration = Duration::from_millis(500);
const START_HANDSHAKE: Duration = Duration::from_secs(3);

#[derive(Default, Debug)]
struct Options {
    task: Option<String>,
    db: Option<PathBuf>,
    job: Option<String>,
    name: Option<String>,
    cwd: Option<PathBuf>,
    params: Option<String>,
    progress_file: Option<PathBuf>,
    metrics_file: Option<PathBuf>,
    expected_artifacts: Option<String>,
    on_complete: Option<String>,
    log: Option<PathBuf>,
    detach: bool,
    progress: Option<String>,
    metrics: Option<String>,
    command: Vec<String>,
}

fn main() {
    match run() {
        Ok(code) => std::process::exit(code),
        Err(error) => {
            eprintln!("loop-job: {error}");
            std::process::exit(2);
        }
    }
}

fn run() -> Result<i32> {
    let mut args = env::args().skip(1);
    let Some(mode) = args.next() else {
        print_usage();
        return Ok(0);
    };
    if matches!(mode.as_str(), "--help" | "-h" | "help") {
        print_usage();
        return Ok(0);
    }
    let options = parse(args.collect())?;
    match mode.as_str() {
        "run" => run_foreground_or_detach(options),
        SUPERVISE => supervise(options),
        "status" => status(&options),
        "update" => update(&options),
        "cancel" => cancel(&options),
        other => Err(format!("JOB_UNKNOWN_MODE:{other}")),
    }
}

fn print_usage() {
    println!(
        "\
loop-job — register managed long-running jobs with loop-engine

Usage:
  loop-job run [options] -- <cmd> [args...]
  loop-job status --task <ref>
  loop-job update --job <ref> [--progress <json>] [--metrics <json>]
  loop-job cancel --job <ref>
  loop-job --help

run options:
  --task <ref>               task to attach to (default: LOOP_TASK_REF)
  --db <path>                engine database (default: LOOP_ENGINE_DB)
  --name <name>              display name (default: command basename)
  --cwd <dir>                working directory
  --params <json|@file>      structured parameters
  --progress-file <path>     file polled into progress_json
  --metrics-file <path>      file polled into metrics_json
  --expected-artifacts <json|@file>
                             paths verified before the task resumes
  --on-complete <prompt>     instruction added to the resume summary
  --log <path>               stdout/stderr log (default under /tmp/loop-jobs)
  --detach                   return immediately; a detached supervisor owns the job

Environment:
  LOOP_TASK_REF, LOOP_EXECUTION_REF, LOOP_ENGINE_DB"
    );
}

fn parse(args: Vec<String>) -> Result<Options> {
    let mut options = Options::default();
    let mut args = args.into_iter().peekable();
    while let Some(argument) = args.next() {
        let mut next = |name: &str| -> Result<String> {
            args.next()
                .ok_or_else(|| format!("JOB_ARGUMENT_MISSING:{name}"))
        };
        match argument.as_str() {
            "--task" => options.task = Some(next("--task")?),
            "--db" => options.db = Some(PathBuf::from(next("--db")?)),
            "--job" => options.job = Some(next("--job")?),
            "--name" => options.name = Some(next("--name")?),
            "--cwd" => options.cwd = Some(PathBuf::from(next("--cwd")?)),
            "--params" => options.params = Some(read_inline(&next("--params")?)?),
            "--progress-file" => {
                options.progress_file = Some(PathBuf::from(next("--progress-file")?))
            }
            "--metrics-file" => options.metrics_file = Some(PathBuf::from(next("--metrics-file")?)),
            "--expected-artifacts" => {
                options.expected_artifacts = Some(read_inline(&next("--expected-artifacts")?)?)
            }
            "--on-complete" => options.on_complete = Some(next("--on-complete")?),
            "--log" => options.log = Some(PathBuf::from(next("--log")?)),
            "--progress" => options.progress = Some(next("--progress")?),
            "--metrics" => options.metrics = Some(next("--metrics")?),
            "--detach" => options.detach = true,
            "--" => {
                options.command = args.by_ref().collect();
                break;
            }
            other if other.starts_with("--") => {
                return Err(format!("JOB_ARGUMENT_UNKNOWN:{other}"));
            }
            other => {
                // A bare command without `--` is accepted from position one.
                options.command.push(other.to_owned());
                options.command.extend(args.by_ref());
                break;
            }
        }
    }
    Ok(options)
}

/// `@path` reads a file; everything else is the literal value.
fn read_inline(value: &str) -> Result<String> {
    match value.strip_prefix('@') {
        Some(path) => fs::read_to_string(path).map_err(|_| "JOB_FILE_UNREADABLE".to_owned()),
        None => Ok(value.to_owned()),
    }
}

fn db_path(options: &Options) -> Result<PathBuf> {
    if let Some(path) = &options.db {
        return Ok(path.clone());
    }
    if let Ok(value) = env::var("LOOP_ENGINE_DB")
        && !value.trim().is_empty()
    {
        return Ok(PathBuf::from(value));
    }
    Ok(config::data_dir()?.join("engine.sqlite3"))
}

fn task_ref(options: &Options) -> Result<String> {
    options
        .task
        .clone()
        .or_else(|| {
            env::var("LOOP_TASK_REF")
                .ok()
                .map(|value| value.trim().to_owned())
                .filter(|value| !value.is_empty())
        })
        .ok_or_else(|| "JOB_TASK_REF_REQUIRED".into())
}

fn open_store(options: &Options) -> Result<Store> {
    Store::open(&db_path(options)?)
}

fn registration(
    options: &Options,
    job_ref: &str,
    task_ref: &str,
    pid: Option<i64>,
    pgid: Option<i64>,
    state: &str,
    log_path: Option<&Path>,
) -> JobRegistration {
    let command = options.command.join(" ");
    let name = options
        .name
        .clone()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| {
            options
                .command
                .first()
                .and_then(|arg| Path::new(arg).file_name())
                .and_then(|name| name.to_str())
                .unwrap_or("job")
                .to_owned()
        });
    let cwd = options
        .cwd
        .clone()
        .or_else(|| env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    JobRegistration {
        job_ref: job_ref.to_owned(),
        task_ref: task_ref.to_owned(),
        execution_ref: env::var("LOOP_EXECUTION_REF")
            .ok()
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty()),
        name,
        command,
        cwd: cwd.to_string_lossy().into_owned(),
        pid,
        pgid,
        state: state.to_owned(),
        log_path: log_path.map(|path| path.to_string_lossy().into_owned()),
        params_json: options.params.clone(),
        progress_file: options
            .progress_file
            .as_ref()
            .map(|path| path.to_string_lossy().into_owned()),
        metrics_file: options
            .metrics_file
            .as_ref()
            .map(|path| path.to_string_lossy().into_owned()),
        expected_artifacts_json: options.expected_artifacts.clone(),
        on_complete_prompt: options
            .on_complete
            .clone()
            .filter(|value| !value.trim().is_empty()),
        started_at: model::now(),
    }
}

fn run_foreground_or_detach(options: Options) -> Result<i32> {
    if options.command.is_empty() {
        return Err("JOB_COMMAND_REQUIRED".into());
    }
    let task_ref = task_ref(&options)?;
    let job_ref = model::new_job_ref()?;
    let log_path = options
        .log
        .clone()
        .unwrap_or_else(|| jobs::default_log_path(&job_ref));
    if options.detach {
        detach(options, &task_ref, &job_ref, &log_path)
    } else {
        foreground(options, &task_ref, &job_ref, &log_path)
    }
}

fn spawn_args(
    options: &Options,
    job_ref: &str,
    task_ref: &str,
    log_path: &Path,
    db: &Path,
) -> Vec<String> {
    let mut args = vec![
        SUPERVISE.to_owned(),
        "--job".to_owned(),
        job_ref.to_owned(),
        "--task".to_owned(),
        task_ref.to_owned(),
        "--db".to_owned(),
        db.to_string_lossy().into_owned(),
        "--log".to_owned(),
        log_path.to_string_lossy().into_owned(),
    ];
    let mut push = |flag: &str, value: Option<&str>| {
        if let Some(value) = value {
            args.push(flag.to_owned());
            args.push(value.to_owned());
        }
    };
    push("--name", options.name.as_deref());
    push(
        "--cwd",
        options
            .cwd
            .as_ref()
            .map(|path| path.to_string_lossy())
            .as_deref(),
    );
    push("--params", options.params.as_deref());
    push(
        "--progress-file",
        options
            .progress_file
            .as_ref()
            .map(|path| path.to_string_lossy())
            .as_deref(),
    );
    push(
        "--metrics-file",
        options
            .metrics_file
            .as_ref()
            .map(|path| path.to_string_lossy())
            .as_deref(),
    );
    push(
        "--expected-artifacts",
        options.expected_artifacts.as_deref(),
    );
    push("--on-complete", options.on_complete.as_deref());
    args.push("--".into());
    args.extend(options.command.iter().cloned());
    args
}

fn detach(options: Options, task_ref: &str, job_ref: &str, log_path: &Path) -> Result<i32> {
    jobs::ensure_parent(log_path)?;
    OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(log_path)
        .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
    let db = db_path(&options)?;
    let binary = env::current_exe().map_err(|_| "JOB_BINARY_UNAVAILABLE".to_owned())?;
    let mut command = Command::new(binary);
    command
        .args(spawn_args(&options, job_ref, task_ref, log_path, &db))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut supervisor = command
        .spawn()
        .map_err(|_| "JOB_SUPERVISOR_UNAVAILABLE".to_owned())?;

    // The supervisor registers the job and then the command pid. Poll briefly
    // so the caller receives the real process identity, not just the wrapper.
    let store = Store::open(&db)?;
    let deadline = Instant::now() + START_HANDSHAKE;
    let mut row = None;
    // A registered row starts as `STARTING` with the supervisor's own pid; the
    // handshake is only complete once the command pid is recorded (`RUNNING`)
    // or the command already exited.
    while Instant::now() < deadline {
        if let Some(found) = store.get_job(job_ref)?
            && (found.state == model::JOB_RUNNING || model::job_terminal(&found.state))
        {
            row = Some(found);
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let Some(row) = row else {
        let _ = supervisor.kill();
        let _ = supervisor.wait();
        return Err("JOB_SUPERVISOR_UNREGISTERED".into());
    };
    println!(
        "{}",
        json!({
            "job_ref": row.job_ref,
            "task_ref": row.task_ref,
            "pid": row.pid,
            "pgid": row.pgid,
            "log_path": row.log_path.unwrap_or_else(|| log_path.to_string_lossy().into_owned()),
        })
    );
    Ok(0)
}

fn foreground(options: Options, task_ref: &str, job_ref: &str, log_path: &Path) -> Result<i32> {
    let store = open_store(&options)?;
    // Only a `--log` run writes the file; without it the child inherits the
    // agent's stdio, so recording a log path would be misleading.
    let log = options.log.as_deref();
    store.register_job(&registration(
        &options,
        job_ref,
        task_ref,
        None,
        None,
        model::JOB_STARTING,
        log,
    ))?;
    let mut command = command_for(&options)?;
    if options.log.is_some() {
        jobs::ensure_parent(log_path)?;
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(log_path)
            .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
        let stderr = file
            .try_clone()
            .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
        command
            .stdout(Stdio::from(file))
            .stderr(Stdio::from(stderr));
    }
    let mut child = command.spawn().map_err(|_| "JOB_SPAWN_FAILED".to_owned())?;
    let pid = child.id() as i64;
    store.update_job_telemetry(
        job_ref,
        Some(pid),
        Some(pid),
        Some(model::JOB_RUNNING),
        None,
        None,
        None,
        None,
    )?;
    let status = child.wait().map_err(|_| "JOB_WAIT_FAILED".to_owned())?;
    let code = status.code().unwrap_or(-1);
    let state = if status.success() {
        model::JOB_COMPLETED
    } else {
        model::JOB_FAILED
    };
    store.finish_job(job_ref, state, Some(code as i64))?;
    Ok(code)
}

fn command_for(options: &Options) -> Result<Command> {
    let program = options
        .command
        .first()
        .ok_or_else(|| "JOB_COMMAND_REQUIRED".to_owned())?;
    let mut command = Command::new(program);
    command.args(&options.command[1..]);
    if let Some(cwd) = &options.cwd {
        command.current_dir(cwd);
    }
    // A dedicated process group lets cancellation signal the whole tree.
    command.process_group(0);
    Ok(command)
}

fn supervise(options: Options) -> Result<i32> {
    let job_ref = options
        .job
        .clone()
        .ok_or_else(|| "JOB_REF_REQUIRED".to_owned())?;
    let task_ref = task_ref(&options)?;
    let log_path = options
        .log
        .clone()
        .unwrap_or_else(|| jobs::default_log_path(&job_ref));
    let store = open_store(&options)?;
    // Detach from the agent's session so a tmux teardown cannot take the
    // supervisor (and the job it owns) with it.
    let _ = rustix::process::setsid();
    store.register_job(&registration(
        &options,
        &job_ref,
        &task_ref,
        Some(std::process::id() as i64),
        Some(std::process::id() as i64),
        model::JOB_STARTING,
        Some(&log_path),
    ))?;
    jobs::ensure_parent(&log_path)?;
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
    let stderr = file
        .try_clone()
        .map_err(|_| "JOB_LOG_UNAVAILABLE".to_owned())?;
    let mut command = command_for(&options)?;
    command
        .stdout(Stdio::from(file))
        .stderr(Stdio::from(stderr));
    let mut child = command.spawn().map_err(|_| "JOB_SPAWN_FAILED".to_owned())?;
    let pid = child.id() as i64;
    store.update_job_telemetry(
        &job_ref,
        Some(pid),
        Some(pid),
        Some(model::JOB_RUNNING),
        None,
        None,
        None,
        None,
    )?;

    loop {
        let progress = options
            .progress_file
            .as_deref()
            .and_then(|path| jobs::read_telemetry_file(&path.to_string_lossy()));
        let metrics = options
            .metrics_file
            .as_deref()
            .and_then(|path| jobs::read_telemetry_file(&path.to_string_lossy()));
        if progress.is_some() || metrics.is_some() {
            let _ = store.update_job_telemetry(
                &job_ref,
                None,
                None,
                None,
                None,
                None,
                progress.as_deref(),
                metrics.as_deref(),
            );
        }
        match child.try_wait() {
            Ok(Some(status)) => {
                let code = status.code().unwrap_or(-1);
                let state = if status.success() {
                    model::JOB_COMPLETED
                } else {
                    model::JOB_FAILED
                };
                store.finish_job(&job_ref, state, Some(code as i64))?;
                return Ok(0);
            }
            Ok(None) => std::thread::sleep(PIPED_POLL),
            Err(_) => {
                store.finish_job(&job_ref, model::JOB_FAILED, Some(-1))?;
                return Ok(0);
            }
        }
    }
}

fn status(options: &Options) -> Result<i32> {
    let task_ref = task_ref(options)?;
    let store = open_store(options)?;
    let task = store
        .get_task(&task_ref)?
        .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
    let task_jobs = store.list_jobs_for_task(&task_ref)?;
    let observed_at = model::now();
    println!(
        "{}",
        json!({
            "task_ref": task.task_ref,
            "state": task.state,
            "stage": task.stage,
            "jobs": jobs::jobs_json(&task_jobs, &observed_at),
        })
    );
    Ok(0)
}

fn update(options: &Options) -> Result<i32> {
    let job_ref = options
        .job
        .clone()
        .ok_or_else(|| "JOB_REF_REQUIRED".to_owned())?;
    let store = open_store(options)?;
    if store.get_job(&job_ref)?.is_none() {
        return Err("JOB_NOT_FOUND".into());
    }
    let progress = options.progress.as_deref().map(validate_json).transpose()?;
    let metrics = options.metrics.as_deref().map(validate_json).transpose()?;
    store.update_job_telemetry(
        &job_ref,
        None,
        None,
        None,
        None,
        None,
        progress.as_deref(),
        metrics.as_deref(),
    )?;
    println!("{}", json!({"job_ref": job_ref, "updated": true}));
    Ok(0)
}

fn validate_json(value: &str) -> Result<String> {
    let parsed: Value = serde_json::from_str(value).map_err(|_| "JOB_JSON_INVALID".to_owned())?;
    Ok(parsed.to_string())
}

fn cancel(options: &Options) -> Result<i32> {
    let job_ref = options
        .job
        .clone()
        .ok_or_else(|| "JOB_REF_REQUIRED".to_owned())?;
    let store = open_store(options)?;
    let job = store
        .get_job(&job_ref)?
        .ok_or_else(|| "JOB_NOT_FOUND".to_owned())?;
    if model::job_terminal(&job.state) {
        println!(
            "{}",
            json!({"job_ref": job_ref, "state": job.state, "cancelled": false})
        );
        return Ok(0);
    }
    jobs::terminate_group(job.pgid);
    // The supervisor may observe the signal exit and write `FAILED` first; an
    // explicit cancel must own the final state.
    store.cancel_job(&job_ref)?;
    println!(
        "{}",
        json!({"job_ref": job_ref, "state": model::JOB_CANCELLED, "cancelled": true})
    );
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parser_splits_flags_and_command() {
        let options = parse(
            [
                "--task", "tsk_1", "--detach", "--name", "train", "--", "python", "train.py",
                "--epochs", "2",
            ]
            .into_iter()
            .map(str::to_owned)
            .collect(),
        )
        .unwrap();
        assert_eq!(options.task.as_deref(), Some("tsk_1"));
        assert!(options.detach);
        assert_eq!(options.name.as_deref(), Some("train"));
        assert_eq!(options.command, ["python", "train.py", "--epochs", "2"]);
    }

    #[test]
    fn parser_accepts_bare_command_start() {
        let options = parse(["sleep", "30"].into_iter().map(str::to_owned).collect()).unwrap();
        assert_eq!(options.command, ["sleep", "30"]);
    }

    #[test]
    fn parser_reads_params_from_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("params.json");
        fs::write(&path, r#"{"lr":0.1}"#).unwrap();
        let options = parse(
            ["--params", &format!("@{}", path.display())]
                .into_iter()
                .map(str::to_owned)
                .collect(),
        )
        .unwrap();
        assert_eq!(options.params.as_deref(), Some(r#"{"lr":0.1}"#));
    }
}
