//! Unified engine MCP server over stdio.
//!
//! No authority socket, no provider credentials: the server enqueues tasks and
//! reads task/event state directly from the engine SQLite store.
#![forbid(unsafe_code)]
use clinx_decision_kernel::{
    engine::{config::EngineConfig, mcp_surface::serve_stdio, store::Store},
    provider::Result,
};
use std::{path::PathBuf, sync::Arc};

fn run() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let mut stdio = false;
    let mut database: Option<PathBuf> = None;
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--stdio" => stdio = true,
            "--db" | "--engine-db" => {
                database = Some(PathBuf::from(
                    args.next().ok_or("MCP_ARGUMENT_INVALID")?,
                ));
            }
            _ => return Err("MCP_ARGUMENT_INVALID".into()),
        }
    }
    if !stdio {
        return Err("MCP_STDIO_REQUIRED".into());
    }
    let config = EngineConfig::from_env()?;
    let path = database.unwrap_or(config.db_path);
    let store = Arc::new(Store::open(&path)?);
    serve_stdio(store)
}

fn main() {
    if let Err(error) = run() {
        eprintln!("MCP_SERVER=BLOCKED: {error}");
        std::process::exit(1);
    }
}
