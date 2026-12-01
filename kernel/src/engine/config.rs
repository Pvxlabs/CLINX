//! Engine paths, credentials and provider launch configuration.
//!
//! Configuration comes from the environment so a user-session systemd unit can
//! supply it without a parser that writes files. The token file is the only
//! file this module creates; it is written 0600 on first use.

use crate::engine::{MAX_CONCURRENT, SPAWN_JITTER_MS, model};
use crate::provider::Result;
use std::{
    fs,
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
};

#[derive(Clone, Debug)]
pub struct EngineConfig {
    pub db_path: PathBuf,
    pub port: u16,
    pub token: String,
    pub max_concurrent: usize,
    pub jitter_ms: u64,
    pub claude_bin: String,
    pub agy_bin: String,
    pub claude_env: Vec<(String, String)>,
    pub agy_env: Vec<(String, String)>,
}

impl EngineConfig {
    pub fn from_env() -> Result<Self> {
        let data = data_dir()?;
        let config = config_dir()?;
        fs::create_dir_all(&data).map_err(|_| "ENGINE_DATA_DIR_UNAVAILABLE")?;
        fs::create_dir_all(&config).map_err(|_| "ENGINE_CONFIG_DIR_UNAVAILABLE")?;
        let db_path = std::env::var_os("CLINX_ENGINE_DB")
            .map(PathBuf::from)
            .unwrap_or_else(|| data.join("engine.sqlite3"));
        let token_file = std::env::var_os("CLINX_ENGINE_TOKEN_FILE")
            .map(PathBuf::from)
            .unwrap_or_else(|| config.join("engine-token"));
        let token = match std::env::var("CLINX_ENGINE_TOKEN") {
            Ok(value) if !value.is_empty() => value,
            _ => load_or_create_token(&token_file)?,
        };
        if !token_valid(&token) {
            return Err("CLINX_ENGINE_TOKEN_INVALID".into());
        }
        let port = number("CLINX_ENGINE_PORT", 18_788, 1, 65_535)?;
        let max_concurrent = number(
            "CLINX_ENGINE_MAX_CONCURRENT",
            MAX_CONCURRENT as u64,
            1,
            16,
        )? as usize;
        let jitter_ms = number("CLINX_ENGINE_JITTER_MS", SPAWN_JITTER_MS, 0, 60_000)?;
        let home = std::env::var("HOME").map_err(|_| "ENGINE_HOME_UNAVAILABLE")?;
        let claude_bin = std::env::var("CLINX_ENGINE_CLAUDE_BIN").unwrap_or_else(|_| {
            let wrapper = PathBuf::from(&home).join(".local/bin/claude-go");
            if wrapper.is_file() {
                wrapper.to_string_lossy().into_owned()
            } else {
                "claude".into()
            }
        });
        let agy_bin = std::env::var("CLINX_ENGINE_AGY_BIN").unwrap_or_else(|_| "agy".into());
        Ok(Self {
            db_path,
            port: port as u16,
            token,
            max_concurrent,
            jitter_ms,
            claude_bin,
            agy_bin,
            claude_env: env_pairs("CLINX_ENGINE_CLAUDE_ENV")?,
            agy_env: env_pairs("CLINX_ENGINE_AGY_ENV")?,
        })
    }

    /// Deterministic configuration for tests and embedded use.
    pub fn for_tests(
        db_path: PathBuf,
        token: &str,
        claude_bin: String,
        agy_bin: String,
    ) -> Self {
        Self {
            db_path,
            port: 0,
            token: token.into(),
            max_concurrent: MAX_CONCURRENT,
            jitter_ms: 0,
            claude_bin,
            agy_bin,
            claude_env: Vec::new(),
            agy_env: Vec::new(),
        }
    }
}

fn env_number(name: &str) -> Option<u64> {
    std::env::var(name).ok()?.trim().parse().ok()
}

fn number(name: &str, default: u64, min: u64, max: u64) -> Result<u64> {
    let value = match std::env::var(name) {
        Ok(text) => text
            .trim()
            .parse::<u64>()
            .map_err(|_| format!("{name}_INVALID"))?,
        Err(_) => env_number(name).unwrap_or(default),
    };
    Ok(value.clamp(min, max))
}

pub fn token_valid(token: &str) -> bool {
    (32..=256).contains(&token.len())
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

pub fn data_dir() -> Result<PathBuf> {
    if let Some(root) = std::env::var_os("CLINX_ENGINE_DATA_DIR") {
        return Ok(PathBuf::from(root));
    }
    if let Some(root) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(root).join("clinx"));
    }
    let home = std::env::var_os("HOME").ok_or("ENGINE_HOME_UNAVAILABLE")?;
    Ok(PathBuf::from(home).join(".local/share/clinx"))
}

pub fn config_dir() -> Result<PathBuf> {
    if let Some(root) = std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(root).join("clinx"));
    }
    let home = std::env::var_os("HOME").ok_or("ENGINE_HOME_UNAVAILABLE")?;
    Ok(PathBuf::from(home).join(".config/clinx"))
}

fn load_or_create_token(path: &PathBuf) -> Result<String> {
    if let Ok(value) = fs::read_to_string(path) {
        let value = value.trim().to_owned();
        if token_valid(&value) {
            return Ok(value);
        }
    }
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|_| "ENGINE_CONFIG_DIR_UNAVAILABLE")?;
    }
    // token_valid requires 32..=256 characters; 48 hex characters is 192 bits.
    let token = model::random_hex(48)?;
    let mut file = fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(path)
        .map_err(|_| "ENGINE_TOKEN_WRITE_FAILED")?;
    file.write_all(token.as_bytes())
        .and_then(|_| file.write_all(b"\n"))
        .map_err(|_| "ENGINE_TOKEN_WRITE_FAILED")?;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    Ok(token)
}

fn env_pairs(name: &str) -> Result<Vec<(String, String)>> {
    let Ok(raw) = std::env::var(name) else {
        return Ok(Vec::new());
    };
    if raw.trim().is_empty() {
        return Ok(Vec::new());
    }
    let value: serde_json::Value =
        serde_json::from_str(&raw).map_err(|_| format!("{name}_INVALID"))?;
    let object = value
        .as_object()
        .ok_or_else(|| format!("{name}_INVALID"))?;
    let mut pairs = Vec::with_capacity(object.len());
    for (key, value) in object {
        let value = value
            .as_str()
            .ok_or_else(|| format!("{name}_INVALID"))?;
        pairs.push((key.clone(), value.to_owned()));
    }
    Ok(pairs)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generated_token_satisfies_the_observer_contract() {
        let token = model::random_hex(48).unwrap();
        assert_eq!(token.len(), 48);
        assert!(token_valid(&token));
        assert!(!token_valid(&"a".repeat(24)));
    }
}
