//! Unified single-process task engine.
//!
//! Starts the parallel scheduler and the read-only Observer HTTP projection.
//! The SQLite store is the only authority; no authority/centre/tunnel process
//! participates.
#![forbid(unsafe_code)]
use clinx_decision_kernel::{
    engine::{EngineConfig, Store, http, scheduler::Scheduler},
    observer_http,
    provider::Result,
};
use serde_json::json;
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

fn run() -> Result<()> {
    let mut database: Option<PathBuf> = None;
    let mut port: Option<u16> = None;
    let mut print_token = false;
    let mut args = std::env::args().skip(1);
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--db" => database = Some(PathBuf::from(args.next().ok_or("ENGINE_ARGUMENT_INVALID")?)),
            "--port" => {
                port = Some(
                    args.next()
                        .ok_or("ENGINE_ARGUMENT_INVALID")?
                        .parse()
                        .map_err(|_| "ENGINE_ARGUMENT_INVALID")?,
                )
            }
            "--print-token" => print_token = true,
            _ => return Err("ENGINE_ARGUMENT_INVALID".into()),
        }
    }
    let mut config = EngineConfig::from_env()?;
    if let Some(path) = database {
        config.db_path = path;
    }
    if let Some(value) = port {
        config.port = value;
    }
    if print_token {
        println!("{}", config.token);
        return Ok(());
    }

    let store = Arc::new(Store::open(&config.db_path)?);
    let recovered = store.recover_interrupted()?;
    eprintln!(
        "clinx-engine: db={} schema={} recovered={}",
        config.db_path.display(),
        store.schema_version()?,
        recovered
    );

    let config = Arc::new(config);
    let scheduler = Scheduler::new(store.clone(), config.clone());
    let scheduler_thread = scheduler.start();

    let runtime = observer_http::Runtime::default();
    let heartbeat = scheduler.heartbeat();
    let make_callback = || http::callback(store.clone(), config.token.clone(), heartbeat.clone());
    let bound = runtime.invoke(
        "observer_http.bind",
        &json!({"port": config.port, "audit_methods": false}),
        make_callback(),
    )?;
    runtime.invoke("observer_http.start", &bound, make_callback())?;
    eprintln!(
        "clinx-engine: http=127.0.0.1:{}",
        bound["address"][1].as_u64().unwrap_or_default()
    );

    let stop = Arc::new(AtomicBool::new(false));
    let mut signals = Vec::new();
    for signal in [signal_hook::consts::SIGTERM, signal_hook::consts::SIGINT] {
        signals.push(
            signal_hook::flag::register(signal, stop.clone())
                .map_err(|_| "ENGINE_SIGNAL_REGISTRATION_FAILED")?,
        );
    }
    while !stop.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(200));
    }
    scheduler.stop();
    let _ = scheduler_thread.join();
    runtime.invoke("observer_http.close", &bound, make_callback())?;
    for signal in signals {
        signal_hook::low_level::unregister(signal);
    }
    Ok(())
}

fn main() {
    if let Err(error) = run() {
        eprintln!("ENGINE_BLOCKED: {error}");
        std::process::exit(1);
    }
}
