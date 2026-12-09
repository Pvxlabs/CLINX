//! Local Unix-domain socket execution proxy between sandboxed `loop-mcp`
//! clients and the unsandboxed `loop-engine` user daemon.
//!
//! When `loop-mcp` is spawned by a sandboxed desktop host (e.g., macOS App
//! Sandbox), in-process `fork/exec` inherits that sandbox and cannot access
//! Keychain (`codesign`), LaunchServices (`open -a`), `ps`, or SSH agent.
//! Running `loop-engine` as a standalone user LaunchAgent / systemd service
//! exposes a `0600` Unix socket (`~/.local/share/loop/engine-exec.sock`) that
//! executes `loop_exec*` and `loop_supervisor_*` with full user permissions.

use crate::engine::{
    Result, memory,
    shell_exec::{self, ExecRequest},
    supervisor::{
        SupervisorConfig, SupervisorHarness,
        router::{EscalationRequest, RouteRequest},
    },
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::{
        fs::PermissionsExt,
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

/// Maximum framed request/response size over the local exec socket (2 MiB).
const MAX_SOCKET_LINE_BYTES: usize = 2 * 1024 * 1024;
/// Socket connect/read timeout generous enough for `MAX_TIMEOUT_MS` (300s).
const CLIENT_READ_TIMEOUT_SECS: u64 = 315;

/// Default socket path alongside the engine SQLite store:
/// `<db_dir>/engine-exec.sock` (e.g. `~/.local/share/loop/engine-exec.sock`),
/// overridable via `LOOP_ENGINE_EXEC_SOCKET`.
pub fn socket_path_for_db(db_path: &Path) -> PathBuf {
    if let Some(override_path) = std::env::var_os("LOOP_ENGINE_EXEC_SOCKET")
        .filter(|v| !v.is_empty())
    {
        return PathBuf::from(override_path);
    }
    db_path
        .parent()
        .map(|parent| parent.join("engine-exec.sock"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-engine-exec.sock"))
}

pub struct ServerHandle {
    socket_path: PathBuf,
    stop: Arc<AtomicBool>,
    join: Option<thread::JoinHandle<()>>,
}

impl ServerHandle {
    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    pub fn stop(mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
        let _ = fs::remove_file(&self.socket_path);
    }
}

/// Start the `0600` Unix-domain socket server inside `loop-engine`.
pub fn start(socket_path: PathBuf, shell: Arc<shell_exec::Manager>) -> Result<ServerHandle> {
    if let Some(parent) = socket_path.parent() {
        fs::create_dir_all(parent).map_err(|_| "EXEC_SOCKET_DIR_UNAVAILABLE")?;
    }
    if socket_path.exists() {
        let _ = fs::remove_file(&socket_path);
    }
    let listener = UnixListener::bind(&socket_path).map_err(|_| "EXEC_SOCKET_BIND_FAILED")?;
    let _ = fs::set_permissions(&socket_path, fs::Permissions::from_mode(0o600));
    listener
        .set_nonblocking(true)
        .map_err(|_| "EXEC_SOCKET_NONBLOCK_FAILED")?;

    let stop = Arc::new(AtomicBool::new(false));
    let stop_flag = stop.clone();
    let path_for_thread = socket_path.clone();

    let join = thread::spawn(move || {
        while !stop_flag.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((stream, _)) => {
                    let shell_clone = shell.clone();
                    thread::spawn(move || handle_client(stream, shell_clone));
                }
                Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(40));
                }
                Err(_) => {
                    thread::sleep(Duration::from_millis(100));
                }
            }
        }
        let _ = fs::remove_file(&path_for_thread);
    });

    Ok(ServerHandle {
        socket_path,
        stop,
        join: Some(join),
    })
}

/// Attempt to forward a tool invocation to the local unsandboxed `loop-engine`
/// daemon over `socket_path`.
///
/// Returns `None` if the socket does not exist or the daemon is unreachable so
/// `loop-mcp` can cleanly fall back to in-process execution.
pub fn try_invoke(socket_path: &Path, method: &str, arguments: &Value) -> Option<Result<Value>> {
    if !socket_path.exists() {
        return None;
    }
    let mut stream = UnixStream::connect(socket_path).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(CLIENT_READ_TIMEOUT_SECS)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    let request = json!({
        "method": method,
        "arguments": arguments,
    });
    let mut encoded = serde_json::to_vec(&request).ok()?;
    encoded.push(b'\n');
    if stream.write_all(&encoded).is_err() || stream.flush().is_err() {
        return None;
    }

    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    if reader.read_line(&mut line).ok()? == 0 {
        return Some(Err("EXEC_PROXY_EMPTY_RESPONSE".into()));
    }
    let resp: Value = match serde_json::from_str(line.trim()) {
        Ok(val) => val,
        Err(_) => return Some(Err("EXEC_PROXY_INVALID_RESPONSE".into())),
    };
    if resp.get("ok").and_then(Value::as_bool) == Some(true) {
        Some(Ok(resp.get("result").cloned().unwrap_or(Value::Null)))
    } else {
        let code = resp
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("EXEC_PROXY_FAILED")
            .to_owned();
        Some(Err(code))
    }
}

fn handle_client(stream: UnixStream, shell: Arc<shell_exec::Manager>) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(15)));

    let mut reader = BufReader::new(match stream.try_clone() {
        Ok(clone) => clone,
        Err(_) => return,
    });
    let mut writer = stream;

    let mut buf = Vec::new();
    let mut limited = std::io::Read::take(&mut reader, (MAX_SOCKET_LINE_BYTES + 1) as u64);
    let Ok(read) = limited.read_until(b'\n', &mut buf) else {
        return;
    };
    if read == 0 || buf.len() > MAX_SOCKET_LINE_BYTES {
        let _ = write_response(&mut writer, Err("EXEC_PROXY_REQUEST_TOO_LARGE".into()));
        return;
    }

    let req: Value = match serde_json::from_slice(&buf) {
        Ok(val) => val,
        Err(_) => {
            let _ = write_response(&mut writer, Err("EXEC_PROXY_INVALID_JSON".into()));
            return;
        }
    };
    let method = req.get("method").and_then(Value::as_str).unwrap_or("");
    let arguments = req.get("arguments").cloned().unwrap_or_else(|| json!({}));

    let outcome = dispatch(&shell, method, &arguments);
    let _ = write_response(&mut writer, outcome);
}

fn write_response(writer: &mut UnixStream, outcome: Result<Value>) -> std::io::Result<()> {
    let payload = match outcome {
        Ok(result) => json!({"ok": true, "result": result}),
        Err(error) => json!({"ok": false, "error": error}),
    };
    let mut bytes = serde_json::to_vec(&payload).unwrap_or_else(|_| b"{\"ok\":false,\"error\":\"ENCODE_FAILED\"}".to_vec());
    bytes.push(b'\n');
    writer.write_all(&bytes)?;
    writer.flush()
}

fn dispatch(shell: &Arc<shell_exec::Manager>, method: &str, arguments: &Value) -> Result<Value> {
    match method {
        "ping" => Ok(json!({
            "pong": true,
            "pid": std::process::id(),
        })),
        "loop_exec" => exec_cmd(shell, arguments),
        "loop_exec_read" => exec_read(shell, arguments),
        "loop_exec_stop" => exec_stop(shell, arguments),
        "loop_supervisor_triage" => supervisor_triage(shell, arguments),
        "loop_supervisor_run" => supervisor_run(shell, arguments),
        "loop_supervisor_supervise" => supervisor_supervise(shell, arguments),
        "loop_supervisor_usage" => supervisor_usage(shell),
        "loop_supervisor_route" => supervisor_route(shell, arguments),
        "loop_supervisor_escalate" => supervisor_escalate(shell, arguments),
        "loop_memory_read" => memory_read(arguments),
        "loop_memory_write" => memory_write(arguments),
        "loop_memory_sync" => memory_sync(arguments),
        _ => Err("TOOL_NOT_FOUND".into()),
    }
}

fn exec_cmd(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let command = required_str(arguments, "command")?.to_owned();
    let cwd = optional_str(arguments, "cwd")?;
    let timeout_ms = optional_u64(arguments, "timeout_ms")?.unwrap_or(shell_exec::DEFAULT_TIMEOUT_MS);
    if !(100..=shell_exec::MAX_TIMEOUT_MS).contains(&timeout_ms) {
        return Err("TIMEOUT_MS_INVALID".into());
    }
    let background = optional_bool(arguments, "background")?.unwrap_or(false);
    let env = optional_env_map(arguments, "env")?;
    shell.exec(ExecRequest {
        command,
        cwd,
        timeout_ms,
        background,
        env,
    })
}

fn exec_read(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let exec_id = required_str(arguments, "exec_id")?;
    let cursor = optional_usize(arguments, "cursor")?.unwrap_or(0);
    let wait_ms = optional_u64(arguments, "wait_ms")?.unwrap_or(0);
    if wait_ms > shell_exec::MAX_READ_WAIT_MS {
        return Err("WAIT_MS_INVALID".into());
    }
    let max_bytes = optional_usize(arguments, "max_bytes")?.unwrap_or(shell_exec::DEFAULT_READ_MAX_BYTES);
    if !(256..=shell_exec::MAX_READ_BYTES).contains(&max_bytes) {
        return Err("MAX_BYTES_INVALID".into());
    }
    shell.read(exec_id, cursor, wait_ms, max_bytes)
}

fn exec_stop(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let exec_id = required_str(arguments, "exec_id")?;
    let signal = optional_str(arguments, "signal")?.unwrap_or_else(|| "SIGTERM".into());
    shell.stop(exec_id, &signal)
}

fn supervisor_harness(shell: &Arc<shell_exec::Manager>) -> SupervisorHarness {
    SupervisorHarness::from_config(SupervisorConfig::load(), shell.clone())
}

fn supervisor_triage(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let state = arguments
        .get("state")
        .filter(|v| !v.is_null())
        .cloned()
        .ok_or_else(|| "STATE_REQUIRED".to_owned())?;
    let triage = supervisor_harness(shell).triage_waiting_input(state)?;
    serde_json::to_value(triage).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
}

fn supervisor_run(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let prompt = required_str(arguments, "prompt")?;
    let cwd = optional_str(arguments, "cwd")?.unwrap_or_else(default_home_dir);
    let session_id = optional_str(arguments, "session_id")?
        .unwrap_or_else(|| format!("loop-daemon-sup-{}", std::process::id()));
    let outcome = supervisor_harness(shell).run_local_task(&session_id, prompt, &cwd)?;
    serde_json::to_value(outcome).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
}

fn supervisor_supervise(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let state = arguments
        .get("state")
        .filter(|v| !v.is_null())
        .cloned()
        .ok_or_else(|| "STATE_REQUIRED".to_owned())?;
    let cwd = optional_str(arguments, "cwd")?.unwrap_or_else(default_home_dir);
    let session_id = optional_str(arguments, "session_id")?
        .unwrap_or_else(|| format!("loop-daemon-sup-{}", std::process::id()));
    let outcome = supervisor_harness(shell).supervise_waiting_input(&session_id, state, &cwd)?;
    serde_json::to_value(outcome).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
}

fn supervisor_usage(shell: &Arc<shell_exec::Manager>) -> Result<Value> {
    Ok(supervisor_harness(shell).usage_report())
}

fn supervisor_route(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let prompt = required_str(arguments, "prompt")?.to_owned();
    let workspace = optional_str(arguments, "workspace")?;
    let project = optional_str(arguments, "project")?;
    let host = optional_str(arguments, "host")?;
    let opencode_rolling_remaining_pct = arguments
        .get("opencode_rolling_remaining_pct")
        .and_then(Value::as_f64);
    let decision = supervisor_harness(shell).route_task(RouteRequest {
        prompt,
        workspace,
        project,
        host,
        opencode_rolling_remaining_pct,
    });
    serde_json::to_value(decision).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
}

fn supervisor_escalate(shell: &Arc<shell_exec::Manager>, arguments: &Value) -> Result<Value> {
    let current_provider = required_str(arguments, "current_provider")?.to_owned();
    let current_model = optional_str(arguments, "current_model")?;
    let current_effort = optional_str(arguments, "current_effort")?;
    let failure_count = optional_usize(arguments, "failure_count")?.unwrap_or(1) as u32;
    let error_summary = optional_str(arguments, "error_summary")?;
    let broad_implementation = optional_bool(arguments, "broad_implementation")?.unwrap_or(false);
    let decision = supervisor_harness(shell).escalate_task(&EscalationRequest {
        current_provider,
        current_model,
        current_effort,
        failure_count,
        error_summary,
        broad_implementation,
    });
    serde_json::to_value(decision).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
}

fn memory_read(arguments: &Value) -> Result<Value> {
    let project = optional_str(arguments, "project")?;
    let bucket = optional_str(arguments, "bucket")?;
    let query = optional_str(arguments, "query")?;
    let limit = optional_usize(arguments, "limit")?.unwrap_or(20).clamp(1, 100);
    Ok(memory::read_summary_json(
        &memory::memory_root(),
        project.as_deref(),
        bucket.as_deref(),
        query.as_deref(),
        limit,
    ))
}

fn memory_write(arguments: &Value) -> Result<Value> {
    let text = required_str(arguments, "text")?;
    let project = optional_str(arguments, "project")?;
    let bucket = optional_str(arguments, "bucket")?.unwrap_or_else(|| "decisions".into());
    let host = optional_str(arguments, "host")?.unwrap_or_else(|| {
        if cfg!(target_os = "macos") {
            "imac".to_owned()
        } else {
            "p620".to_owned()
        }
    });
    let task_ref = optional_str(arguments, "task_ref")?;
    let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
    let root = memory::memory_root();
    let entry = memory::append_entry(
        &root,
        project.as_deref(),
        &bucket,
        &host,
        task_ref.as_deref(),
        text,
    )?;
    let sync_report = if sync {
        memory::default_sync_peer().and_then(|peer| memory::sync_with_peer(&root, &peer).ok())
    } else {
        None
    };
    Ok(json!({
        "entry": entry,
        "synced": sync_report,
    }))
}

fn memory_sync(arguments: &Value) -> Result<Value> {
    let peer = optional_str(arguments, "peer")?
        .or_else(memory::default_sync_peer)
        .ok_or_else(|| "MEMORY_SYNC_PEER_REQUIRED".to_owned())?;
    let report = memory::sync_with_peer(&memory::memory_root(), &peer)?;
    serde_json::to_value(report).map_err(|e| format!("MEMORY_ENCODE:{e}"))
}

fn default_home_dir() -> String {
    std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_owned())
}

fn required_str<'a>(arguments: &'a Value, key: &str) -> Result<&'a str> {
    arguments[key]
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("{key}_REQUIRED").to_ascii_uppercase())
}

fn optional_str(arguments: &Value, key: &str) -> Result<Option<String>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => {
            let value = value.trim();
            Ok((!value.is_empty()).then(|| value.to_owned()))
        }
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_bool(arguments: &Value, key: &str) -> Result<Option<bool>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(value)) => Ok(Some(*value)),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_usize(arguments: &Value, key: &str) -> Result<Option<usize>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(number)) => number
            .as_u64()
            .and_then(|value| usize::try_from(value).ok())
            .map(Some)
            .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase()),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_u64(arguments: &Value, key: &str) -> Result<Option<u64>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(number)) => number
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase()),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_env_map(arguments: &Value, key: &str) -> Result<BTreeMap<String, String>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(BTreeMap::new()),
        Some(Value::Object(map)) => {
            let mut out = BTreeMap::new();
            for (k, v) in map {
                if k.trim().is_empty() || k.contains('=') || k.contains('\0') {
                    return Err(format!("{key}_INVALID").to_ascii_uppercase());
                }
                let val = v
                    .as_str()
                    .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase())?;
                if val.contains('\0') {
                    return Err(format!("{key}_INVALID").to_ascii_uppercase());
                }
                out.insert(k.clone(), val.to_owned());
            }
            Ok(out)
        }
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proxy_roundtrips_ping_and_exec_and_returns_none_when_absent() {
        let dir = tempfile::tempdir().unwrap();
        let sock = dir.path().join("engine-exec.sock");

        // Absent socket returns None for transparent fallback.
        assert!(try_invoke(&sock, "ping", &json!({})).is_none());

        let shell = Arc::new(shell_exec::Manager::new(
            dir.path().join("logs"),
            shell_exec::default_child_path(),
        ));
        let handle = start(sock.clone(), shell).unwrap();

        let pong = try_invoke(&sock, "ping", &json!({})).unwrap().unwrap();
        assert_eq!(pong["pong"], true);

        let res = try_invoke(
            &sock,
            "loop_exec",
            &json!({"command": "echo hello-daemon", "cwd": dir.path().to_string_lossy()}),
        )
        .unwrap()
        .unwrap();
        assert_eq!(res["status"], "done");
        assert_eq!(res["exit_code"], 0);
        assert!(res["stdout"].as_str().unwrap().contains("hello-daemon"));

        handle.stop();
        assert!(!sock.exists());
    }
}
