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
        let home = PathBuf::from(std::env::var("HOME").map_err(|_| "ENGINE_HOME_UNAVAILABLE")?);
        // Resolve to absolute paths: a systemd user unit starts with a minimal
        // PATH that does not include ~/.local/bin or nvm's global bin.
        let claude_bin = resolve_provider("claude", std::env::var("CLINX_ENGINE_CLAUDE_BIN").ok(), &home);
        let agy_bin = resolve_provider("agy", std::env::var("CLINX_ENGINE_AGY_BIN").ok(), &home);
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

    /// PATH handed to provider child processes. `claude-go` shells out to
    /// `claude` (nvm global bin) and both wrappers need ~/.local/bin.
    pub fn child_path(&self) -> String {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        self.child_path_for(&home)
    }

    fn child_path_for(&self, home: &std::path::Path) -> String {
        let mut dirs: Vec<PathBuf> = Vec::new();
        for bin in [&self.claude_bin, &self.agy_bin] {
            if let Some(parent) = std::path::Path::new(bin).parent() {
                if !parent.as_os_str().is_empty() {
                    dirs.push(parent.to_path_buf());
                }
            }
        }
        dirs.push(home.join(".local/bin"));
        dirs.extend(nvm_bin_dirs(home));
        if let Some(path) = std::env::var_os("PATH") {
            dirs.extend(std::env::split_paths(&path));
        }
        for dir in ["/usr/local/bin", "/usr/bin", "/bin"] {
            dirs.push(PathBuf::from(dir));
        }
        let mut seen = std::collections::BTreeSet::new();
        let mut out = Vec::new();
        for dir in dirs {
            let text = dir.to_string_lossy().into_owned();
            if !text.is_empty() && seen.insert(text.clone()) {
                out.push(text);
            }
        }
        out.join(":")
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


fn executable(path: &std::path::Path) -> bool {
    std::fs::metadata(path)
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

fn nvm_bin_dirs(home: &std::path::Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(home.join(".nvm/versions/node")) else {
        return Vec::new();
    };
    let mut bins: Vec<PathBuf> = entries
        .flatten()
        .filter(|entry| entry.path().is_dir())
        .map(|entry| entry.path().join("bin"))
        .filter(|path| path.is_dir())
        .collect();
    bins.sort();
    bins.reverse();
    bins
}

fn which(name: &str, home: &std::path::Path) -> Option<PathBuf> {
    let candidate = std::path::Path::new(name);
    if candidate.is_absolute() || name.contains('/') {
        return executable(candidate).then(|| candidate.to_path_buf());
    }
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Some(path) = std::env::var_os("PATH") {
        dirs.extend(std::env::split_paths(&path));
    }
    dirs.push(home.join(".local/bin"));
    dirs.extend(nvm_bin_dirs(home));
    dirs.push(PathBuf::from("/usr/local/bin"));
    dirs.push(PathBuf::from("/usr/bin"));
    dirs.push(PathBuf::from("/bin"));
    dirs.into_iter()
        .map(|dir| dir.join(name))
        .find(|path| executable(path))
}

/// Absolute provider binary. `CLINX_ENGINE_CLAUDE_BIN` / `_AGY_BIN` win; a
/// non-absolute value is searched through PATH, ~/.local/bin and nvm.
fn resolve_provider(kind: &str, configured: Option<String>, home: &std::path::Path) -> String {
    if let Some(value) = configured.filter(|value| !value.trim().is_empty()) {
        let value = value.trim().to_owned();
        return which(&value, home)
            .map(|path| path.to_string_lossy().into_owned())
            .unwrap_or(value);
    }
    let candidates: &[&str] = match kind {
        "claude" => &["claude-go", "claude"],
        _ => &["agy"],
    };
    for name in candidates {
        let local = home.join(".local/bin").join(name);
        if executable(&local) {
            return local.to_string_lossy().into_owned();
        }
        if let Some(path) = which(name, home) {
            return path.to_string_lossy().into_owned();
        }
    }
    candidates.first().copied().unwrap_or(kind).to_owned()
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

    fn fake_binary(path: &std::path::Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn provider_resolution_prefers_local_bin_without_path() {
        let home = tempfile::tempdir().unwrap();
        let agy = home.path().join(".local/bin/agy");
        fake_binary(&agy);
        assert_eq!(
            resolve_provider("agy", None, home.path()),
            agy.to_string_lossy()
        );
        let configured = agy.to_string_lossy().into_owned();
        assert_eq!(
            resolve_provider("agy", Some(configured.clone()), home.path()),
            configured
        );
    }

    #[test]
    fn child_path_covers_local_bin_and_nvm() {
        let home = tempfile::tempdir().unwrap();
        fake_binary(&home.path().join(".local/bin/agy"));
        fake_binary(&home.path().join(".nvm/versions/node/v24.19.0/bin/claude"));
        let nvm = home.path().join(".nvm/versions/node/v24.19.0/bin");
        std::fs::create_dir_all(&nvm).unwrap();
        let config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            home.path().join(".local/bin/claude-go").to_string_lossy().into_owned(),
            home.path().join(".local/bin/agy").to_string_lossy().into_owned(),
        );
        let path = config.child_path_for(home.path());
        assert!(path.contains(&*home.path().join(".local/bin").to_string_lossy()));
        assert!(path.contains(&*nvm.to_string_lossy()));
    }
}
