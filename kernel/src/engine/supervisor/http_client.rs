//! Zero-dependency HTTPS JSON transport for the Loop Supervisor.
//!
//! Uses `/usr/bin/curl` directly (no shell) with `Authorization` passed via
//! stdin `--config -` and request body stored in a `0600` temp file so API keys
//! and payloads never appear in process arguments (`ps aux`).

use crate::engine::Result;
use serde_json::Value;
use std::io::Write;
use std::process::{Command, Stdio};
use tempfile::NamedTempFile;

pub struct HttpResponse {
    pub status: u16,
    pub body: String,
    pub elapsed_ms: u64,
}

/// Perform an HTTPS GET with custom headers.
pub fn get_json(url: &str, headers: &[(&str, &str)], timeout_secs: u64) -> Result<HttpResponse> {
    get_https(url, headers, timeout_secs, false, None)
}

/// Perform an HTTPS GET for text/XML/Atom/JSON feeds with redirect following
/// (`-L --max-redirs 3`) and a bounded response body size.
pub fn get_text(
    url: &str,
    headers: &[(&str, &str)],
    timeout_secs: u64,
    max_body_bytes: usize,
) -> Result<HttpResponse> {
    get_https(url, headers, timeout_secs, true, Some(max_body_bytes))
}

fn get_https(
    url: &str,
    headers: &[(&str, &str)],
    timeout_secs: u64,
    follow_redirects: bool,
    max_body_bytes: Option<usize>,
) -> Result<HttpResponse> {
    if !url.starts_with("https://") {
        return Err("SUPERVISOR_URL_MUST_BE_HTTPS".into());
    }

    let mut config_lines = String::new();
    config_lines.push_str(&format!("url = \"{}\"\n", escape_curl_config(url)));
    config_lines.push_str("request = \"GET\"\n");
    for (name, value) in headers {
        let header_line = format!("{name}: {value}");
        config_lines.push_str(&format!(
            "header = \"{}\"\n",
            escape_curl_config(&header_line)
        ));
    }

    let started = std::time::Instant::now();
    let mut cmd = Command::new("/usr/bin/curl");
    cmd.arg("-sS")
        .arg("--fail-with-body")
        .arg("--connect-timeout")
        .arg("5")
        .arg("--max-time")
        .arg(timeout_secs.max(1).to_string());
    if follow_redirects {
        cmd.arg("-L").arg("--max-redirs").arg("3");
    }
    let mut child = cmd
        .arg("-w")
        .arg("\n__LOOP_HTTP_STATUS__:%{http_code}")
        .arg("--config")
        .arg("-")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("SUPERVISOR_CURL_SPAWN:{e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(config_lines.as_bytes())
            .map_err(|e| format!("SUPERVISOR_CURL_STDIN:{e}"))?;
    }

    let output = child
        .wait_with_output()
        .map_err(|e| format!("SUPERVISOR_CURL_WAIT:{e}"))?;
    let mut resp = finish_curl_output(output, started)?;
    if let Some(limit) = max_body_bytes
        && resp.body.len() > limit
    {
        let mut cut = limit;
        while cut > 0 && !resp.body.is_char_boundary(cut) {
            cut -= 1;
        }
        resp.body.truncate(cut);
    }
    Ok(resp)
}

/// Perform an HTTPS POST with JSON body and custom headers.
pub fn post_json(
    url: &str,
    headers: &[(&str, &str)],
    payload: &Value,
    timeout_secs: u64,
) -> Result<HttpResponse> {
    if !url.starts_with("https://") {
        return Err("SUPERVISOR_URL_MUST_BE_HTTPS".into());
    }

    let mut body_file = NamedTempFile::new().map_err(|e| format!("SUPERVISOR_TMP_IO:{e}"))?;
    let body_bytes =
        serde_json::to_vec(payload).map_err(|e| format!("SUPERVISOR_JSON_ENCODE:{e}"))?;
    body_file
        .write_all(&body_bytes)
        .map_err(|e| format!("SUPERVISOR_TMP_WRITE:{e}"))?;
    body_file
        .flush()
        .map_err(|e| format!("SUPERVISOR_TMP_FLUSH:{e}"))?;

    let mut config_lines = String::new();
    config_lines.push_str(&format!("url = \"{}\"\n", escape_curl_config(url)));
    config_lines.push_str("request = \"POST\"\n");
    config_lines.push_str("header = \"Content-Type: application/json\"\n");
    for (name, value) in headers {
        let header_line = format!("{name}: {value}");
        config_lines.push_str(&format!(
            "header = \"{}\"\n",
            escape_curl_config(&header_line)
        ));
    }

    let started = std::time::Instant::now();
    let mut child = Command::new("/usr/bin/curl")
        .arg("-sS")
        .arg("--fail-with-body")
        .arg("--connect-timeout")
        .arg("10")
        .arg("--max-time")
        .arg(timeout_secs.to_string())
        .arg("-w")
        .arg("\n__LOOP_HTTP_STATUS__:%{http_code}")
        .arg("--data-binary")
        .arg(format!("@{}", body_file.path().display()))
        .arg("--config")
        .arg("-")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("SUPERVISOR_CURL_SPAWN:{e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(config_lines.as_bytes())
            .map_err(|e| format!("SUPERVISOR_CURL_STDIN:{e}"))?;
    }

    let output = child
        .wait_with_output()
        .map_err(|e| format!("SUPERVISOR_CURL_WAIT:{e}"))?;
    finish_curl_output(output, started)
}

fn finish_curl_output(
    output: std::process::Output,
    started: std::time::Instant,
) -> Result<HttpResponse> {
    let elapsed_ms = started.elapsed().as_millis() as u64;
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let marker = "\n__LOOP_HTTP_STATUS__:";
    let (body, status) = match stdout.rsplit_once(marker) {
        Some((raw_body, code_str)) => {
            let code = code_str.trim().parse::<u16>().unwrap_or(0);
            (raw_body.to_owned(), code)
        }
        None => {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(format!(
                "SUPERVISOR_HTTP_TRANSPORT:{}",
                stderr.trim().chars().take(240).collect::<String>()
            ));
        }
    };

    if status == 0 {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "SUPERVISOR_HTTP_NETWORK:{}",
            stderr.trim().chars().take(240).collect::<String>()
        ));
    }

    Ok(HttpResponse {
        status,
        body,
        elapsed_ms,
    })
}

fn escape_curl_config(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' | '\r' => out.push(' '),
            other => out.push(other),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_non_https_urls() {
        let err = post_json("http://example.com", &[], &serde_json::json!({}), 5)
            .err()
            .unwrap();
        assert_eq!(err, "SUPERVISOR_URL_MUST_BE_HTTPS");
        let get_err = get_json("http://example.com", &[], 5).err().unwrap();
        assert_eq!(get_err, "SUPERVISOR_URL_MUST_BE_HTTPS");
    }

    #[test]
    fn escapes_quotes_and_newlines_in_curl_config() {
        assert_eq!(escape_curl_config("a\"b\\c\nd"), "a\\\"b\\\\c d");
    }
}
