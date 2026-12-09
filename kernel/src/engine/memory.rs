//! Shared cross-host Markdown memory layer for Loop (iMac <-> P620 <-> CMUX CLI).
//!
//! Layout under `~/.local/share/loop/memory/` (overridable via `LOOP_MEMORY_DIR`):
//! - `global/decisions.md`              — cross-project conventions, infra notes, global preferences
//! - `projects/<project>/decisions.md`  — engineering decisions, root-cause pitfalls, key paths
//! - `projects/<project>/research.md`   — strategy hypotheses, validated findings, disproven directions
//!
//! Design invariants:
//! 1. **Plain Markdown as source of truth**: readable directly by `claude` / `agy` in CMUX fallback.
//! 2. **Conflict-free cross-host sync (iMac <-> P620)**: every machine entry carries a deterministic
//!    `<!-- loop-mem:id=<hash> ... -->` marker, enabling lossless bidirectional union merges.
//! 3. **Zero AGY quota cost**: post-task distillation uses System 2 (OpenCode Go DeepSeek Flash).

use crate::engine::{
    Result, model,
    supervisor::{
        SupervisorConfig,
        opencode_go::{ChatMessage, OpenCodeGoClient},
    },
    workspace_memory,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

/// Maximum active entries retained per memory file before older entries roll into `archive/`.
const MAX_ACTIVE_ENTRIES_PER_FILE: usize = 160;
/// Maximum characters injected into a fresh task's effective prompt (~1,200–1,500 tokens).
pub const DEFAULT_PROMPT_MEMORY_CHARS: usize = 3200;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemoryEntry {
    pub id: String,
    pub timestamp: String,
    pub host: String,
    pub project: String,
    pub bucket: String,
    #[serde(default)]
    pub task_ref: Option<String>,
    pub text: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SyncReport {
    pub peer: String,
    pub files_merged: usize,
    pub entries_total: usize,
    pub pushed_to_peer: bool,
}

/// Root directory for Loop's shared Markdown memory on this machine.
pub fn memory_root() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_MEMORY_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop/memory");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop/memory"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-memory"))
}

pub fn sanitize_project(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_matches(|c| c == '.' || c == '_');
    if trimmed.is_empty() {
        "global".to_owned()
    } else {
        trimmed.chars().take(64).collect()
    }
}

pub fn resolve_bucket(raw: &str) -> Result<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "decisions" | "decision" | "engineering" | "eng" => Ok("decisions"),
        "research" | "strategy" | "quant" => Ok("research"),
        _ => Err("MEMORY_BUCKET_INVALID".into()),
    }
}

pub fn memory_file_path(root: &Path, project: Option<&str>, bucket: &str) -> PathBuf {
    let bucket_file = format!("{bucket}.md");
    match project.map(str::trim).filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global")) {
        Some(proj) => root.join("projects").join(sanitize_project(proj)).join(bucket_file),
        None => root.join("global").join(bucket_file),
    }
}

/// Append a deduplicated entry to a shared Markdown memory file and roll overflow to `archive/`.
pub fn append_entry(
    root: &Path,
    project: Option<&str>,
    bucket: &str,
    host: &str,
    task_ref: Option<&str>,
    text: &str,
) -> Result<MemoryEntry> {
    let bucket = resolve_bucket(bucket)?;
    let clean_text = normalize_entry_text(text);
    if clean_text.is_empty() {
        return Err("MEMORY_TEXT_REQUIRED".into());
    }
    let scope_project = project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
        .map(sanitize_project)
        .unwrap_or_else(|| "global".to_owned());
    let clean_host = host.trim();
    let host_label = if clean_host.is_empty() {
        "local"
    } else {
        clean_host
    };
    let timestamp = model::now();
    let digest = model::sha(
        format!(
            "{}:{}:{}",
            scope_project,
            bucket,
            clean_text.to_ascii_lowercase()
        )
        .as_bytes(),
    );
    let entry = MemoryEntry {
        id: digest[..12].to_owned(),
        timestamp,
        host: host_label.to_owned(),
        project: scope_project.clone(),
        bucket: bucket.to_owned(),
        task_ref: task_ref.map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned),
        text: clean_text,
    };

    let path = memory_file_path(root, Some(&scope_project), bucket);
    let existing_raw = fs::read_to_string(&path).unwrap_or_default();
    let (preamble, mut entries) = parse_markdown_document(&existing_raw, &scope_project, bucket);

    if let Some(pos) = entries.iter().position(|e| e.id == entry.id) {
        entries[pos] = entry.clone();
    } else {
        entries.push(entry.clone());
    }
    entries.sort_by(|a, b| a.timestamp.cmp(&b.timestamp).then_with(|| a.id.cmp(&b.id)));

    if entries.len() > MAX_ACTIVE_ENTRIES_PER_FILE {
        let overflow_count = entries.len() - MAX_ACTIVE_ENTRIES_PER_FILE;
        let archived: Vec<MemoryEntry> = entries.drain(..overflow_count).collect();
        let archive_path = path
            .parent()
            .unwrap_or(root)
            .join("archive")
            .join(format!("{bucket}.md"));
        let prev_archive = fs::read_to_string(&archive_path).unwrap_or_default();
        let (arch_preamble, mut arch_entries) =
            parse_markdown_document(&prev_archive, &scope_project, bucket);
        for item in archived {
            if !arch_entries.iter().any(|e| e.id == item.id) {
                arch_entries.push(item);
            }
        }
        arch_entries.sort_by(|a, b| a.timestamp.cmp(&b.timestamp).then_with(|| a.id.cmp(&b.id)));
        let arch_header = if arch_preamble.trim().is_empty() {
            default_header(&scope_project, bucket, true)
        } else {
            arch_preamble
        };
        write_atomic(&archive_path, &format_markdown_document(&arch_header, &arch_entries))?;
    }

    let header = if preamble.trim().is_empty() {
        default_header(&scope_project, bucket, false)
    } else {
        preamble
    };
    write_atomic(&path, &format_markdown_document(&header, &entries))?;
    Ok(entry)
}

/// Read and rank entries from global + project memory files.
pub fn read_entries(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> Vec<MemoryEntry> {
    let buckets: Vec<&str> = match bucket.and_then(|b| resolve_bucket(b).ok()) {
        Some(single) => vec![single],
        None => vec!["decisions", "research"],
    };

    let mut files: Vec<(String, &'static str, PathBuf)> = Vec::new();
    for b in &buckets {
        files.push(("global".to_owned(), *b, memory_file_path(root, None, b)));
    }
    if let Some(proj) = project
        .map(str::trim)
        .filter(|p| !p.is_empty() && !p.eq_ignore_ascii_case("global"))
    {
        let clean = sanitize_project(proj);
        for b in &buckets {
            files.push((clean.clone(), *b, memory_file_path(root, Some(&clean), b)));
        }
    }

    let mut all = Vec::new();
    for (proj_name, b, path) in files {
        if let Ok(raw) = fs::read_to_string(&path) {
            let (_, entries) = parse_markdown_document(&raw, &proj_name, b);
            all.extend(entries);
        }
    }

    let query_tokens: Vec<String> = query
        .map(workspace_memory::extract_keywords)
        .unwrap_or_default()
        .into_iter()
        .map(|t| t.to_ascii_lowercase())
        .collect();

    all.sort_by(|a, b| {
        let sa = relevance_score(a, project, &query_tokens);
        let sb = relevance_score(b, project, &query_tokens);
        sb.cmp(&sa)
            .then_with(|| b.timestamp.cmp(&a.timestamp))
            .then_with(|| a.id.cmp(&b.id))
    });
    all.truncate(limit.max(1));
    all
}

/// Format a compact `[Loop Shared Memory]` context block ready to prepend to a fresh task prompt.
pub fn render_prompt_context(
    root: &Path,
    project: Option<&str>,
    prompt: &str,
    max_chars: usize,
) -> Option<String> {
    let entries = read_entries(root, project, None, Some(prompt), 12);
    if entries.is_empty() {
        return None;
    }
    let mut lines = Vec::new();
    let header = "[Loop Shared Memory — cross-host decisions & research]";
    lines.push(header.to_owned());
    let mut used = header.len();

    for entry in entries {
        let day = entry.timestamp.get(..10).unwrap_or("unknown");
        let scope = if entry.project == "global" {
            "global".to_owned()
        } else {
            format!("{}/{}", entry.project, entry.bucket)
        };
        let line = format!("- [{day} · {} · {scope}] {}", entry.host, entry.text);
        if used + line.len() + 1 > max_chars {
            break;
        }
        used += line.len() + 1;
        lines.push(line);
    }

    if lines.len() <= 1 {
        return None;
    }
    Some(lines.join("\n"))
}

/// Compose a prompt with `[Loop Shared Memory]` injected before the user task.
pub fn inject_memory_into_prompt(
    root: &Path,
    project: Option<&str>,
    prompt: &str,
    max_chars: usize,
) -> String {
    if prompt.contains("[Loop Shared Memory") {
        return prompt.to_owned();
    }
    match render_prompt_context(root, project, prompt, max_chars) {
        Some(block) => format!("{block}\n\n[User Task]\n{prompt}"),
        None => prompt.to_owned(),
    }
}

/// Conflict-free bidirectional merge of two memory Markdown files (e.g. iMac + P620).
pub fn merge_markdown_documents(
    local_md: &str,
    remote_md: &str,
    project: &str,
    bucket: &str,
) -> String {
    let (local_pre, local_entries) = parse_markdown_document(local_md, project, bucket);
    let (remote_pre, remote_entries) = parse_markdown_document(remote_md, project, bucket);

    let mut by_id: BTreeMap<String, MemoryEntry> = BTreeMap::new();
    for entry in local_entries.into_iter().chain(remote_entries.into_iter()) {
        by_id
            .entry(entry.id.clone())
            .and_modify(|existing| {
                if entry.timestamp > existing.timestamp {
                    *existing = entry.clone();
                }
            })
            .or_insert(entry);
    }

    let mut merged: Vec<MemoryEntry> = by_id.into_values().collect();
    merged.sort_by(|a, b| a.timestamp.cmp(&b.timestamp).then_with(|| a.id.cmp(&b.id)));

    let preamble = if local_pre.trim().len() >= remote_pre.trim().len() && !local_pre.trim().is_empty()
    {
        local_pre
    } else if !remote_pre.trim().is_empty() {
        remote_pre
    } else {
        default_header(project, bucket, false)
    };

    format_markdown_document(&preamble, &merged)
}

/// Distill 0–3 durable takeaways from a completed task using System 2 (OpenCode Go DeepSeek Flash).
/// Spends zero AGY quota and skips trivial tasks automatically.
pub fn distill_task_completion(
    config: &SupervisorConfig,
    root: &Path,
    host: &str,
    project: Option<&str>,
    task_ref: &str,
    prompt: &str,
    result_text: &str,
) -> Result<Vec<MemoryEntry>> {
    let trimmed_result = result_text.trim();
    if trimmed_result.chars().count() < 80 {
        return Ok(Vec::new());
    }
    let Some(api_key) = config.opencode_go_api_key.as_deref().filter(|k| !k.is_empty()) else {
        return Ok(Vec::new());
    };

    let client = OpenCodeGoClient::new(api_key.to_owned()).with_model(config.opencode_model.clone());
    let proj_label = project.unwrap_or("global");
    let sys = "You distill completed engineering or quant research tasks into durable cross-host memory.\n\
        Return ONLY a JSON array of 0 to 3 items. Each item MUST have:\n\
        {\"bucket\": \"decisions\"|\"research\", \"scope\": \"project\"|\"global\", \"text\": \"one crisp factual sentence <= 160 chars\"}\n\
        Rules:\n\
        - Record ONLY durable architectural/engineering decisions, root-cause bug pitfalls, verified data/file paths, or validated/disproven strategy hypotheses.\n\
        - Return [] for routine status checks, simple git ops, trivial edits, or ephemeral output.\n\
        - Never wrap JSON in markdown fences if avoidable; output valid JSON array only.";

    let user = format!(
        "host: {host}\nproject: {proj_label}\ntask_ref: {task_ref}\n\n[Prompt]\n{}\n\n[Result]\n{}",
        prompt.chars().take(1200).collect::<String>(),
        trimmed_result.chars().take(3600).collect::<String>()
    );

    let session_id = format!("loop-mem-distill-{task_ref}");
    let completion = client.chat(
        &session_id,
        &[ChatMessage::system(sys), ChatMessage::user(user)],
        &[],
        Some(512),
    )?;
    let raw = completion.content.unwrap_or_default();
    let extracted = parse_distilled_items(&raw);

    let mut written = Vec::new();
    for item in extracted.into_iter().take(3) {
        let target_proj = if item.scope == "global" {
            None
        } else {
            project
        };
        if let Ok(entry) = append_entry(
            root,
            target_proj,
            &item.bucket,
            host,
            Some(task_ref),
            &item.text,
        ) {
            written.push(entry);
        }
    }
    Ok(written)
}

/// Detect the peer SSH alias for cross-host iMac <-> P620 memory sync.
pub fn default_sync_peer() -> Option<String> {
    if let Ok(explicit) = std::env::var("LOOP_MEMORY_SYNC_PEER") {
        let trimmed = explicit.trim();
        if trimmed.eq_ignore_ascii_case("none") || trimmed.eq_ignore_ascii_case("off") {
            return None;
        }
        if !trimmed.is_empty() {
            return Some(trimmed.to_owned());
        }
    }
    if cfg!(target_os = "macos")
        && let Some(home) = std::env::var_os("HOME")
        && let Ok(cfg) = fs::read_to_string(PathBuf::from(home).join(".ssh/config"))
    {
        for line in cfg.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Host ")
                && rest
                    .split_whitespace()
                    .any(|alias| alias.eq_ignore_ascii_case("p620"))
            {
                return Some("p620".to_owned());
            }
        }
    }
    None
}

/// Bidirectionally sync `~/.local/share/loop/memory/` with an SSH peer (`p620`)
/// using conflict-free Markdown union merges.
pub fn sync_with_peer(root: &Path, peer_alias: &str) -> Result<SyncReport> {
    let peer = peer_alias.trim();
    if peer.is_empty() {
        return Err("MEMORY_SYNC_PEER_REQUIRED".into());
    }
    fs::create_dir_all(root).map_err(|e| format!("MEMORY_DIR_CREATE:{e}"))?;

    // 1. Pull remote Markdown files as a JSON map { "rel/path.md": "content" }.
    let pull_script = r#"
python3 - <<'PY'
import json, os
root = os.environ.get("LOOP_MEMORY_DIR") or os.path.join(
    os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"),
    "loop", "memory"
)
out = {}
if os.path.isdir(root):
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            if not name.endswith(".md"):
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            try:
                with open(full, "r", encoding="utf-8", errors="replace") as f:
                    out[rel] = f.read()
            except OSError:
                pass
print(json.dumps(out, ensure_ascii=False))
PY
"#;

    let pull = Command::new("/usr/bin/ssh")
        .args(["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-T", peer, pull_script])
        .output()
        .map_err(|e| format!("MEMORY_SYNC_SSH_EXEC:{e}"))?;
    if !pull.status.success() {
        let err = String::from_utf8_lossy(&pull.stderr).trim().to_owned();
        return Err(format!("MEMORY_SYNC_PULL_FAILED:{err}"));
    }

    let remote_map: BTreeMap<String, String> = serde_json::from_slice(&pull.stdout)
        .map_err(|e| format!("MEMORY_SYNC_PULL_DECODE:{e}"))?;

    let mut local_map = collect_local_markdown(root);
    let mut all_paths: BTreeSet<String> = BTreeSet::new();
    all_paths.extend(local_map.keys().cloned());
    all_paths.extend(remote_map.keys().cloned());

    let mut merged_map: BTreeMap<String, String> = BTreeMap::new();
    let mut entries_total = 0usize;

    for rel in all_paths {
        if rel.contains("..") || rel.starts_with('/') {
            continue;
        }
        let local_raw = local_map.remove(&rel).unwrap_or_default();
        let remote_raw = remote_map.get(&rel).map(String::as_str).unwrap_or("");
        let (project, bucket) = infer_project_bucket_from_rel(&rel);
        let merged = merge_markdown_documents(&local_raw, remote_raw, &project, &bucket);
        let (_, parsed) = parse_markdown_document(&merged, &project, &bucket);
        entries_total += parsed.len();

        let dest = root.join(&rel);
        write_atomic(&dest, &merged)?;
        merged_map.insert(rel, merged);
    }

    // 2. Push merged files back to peer so both iMac and P620 converge.
    // Must use `python3 -c` (not a heredoc) so `sys.stdin` receives the piped JSON payload.
    let push_script = r#"python3 -c 'import json, os, sys
root = os.environ.get("LOOP_MEMORY_DIR") or os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "loop", "memory")
payload = json.loads(sys.stdin.read() or "{}")
os.makedirs(root, exist_ok=True)
for rel, content in payload.items():
    if ".." in rel or rel.startswith("/"):
        continue
    dest = os.path.join(root, rel)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = dest + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp, dest)
print("OK")'"#;

    let payload = serde_json::to_vec(&merged_map).map_err(|e| format!("MEMORY_SYNC_ENCODE:{e}"))?;
    let mut child = Command::new("/usr/bin/ssh")
        .args(["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-T", peer, push_script])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("MEMORY_SYNC_PUSH_SPAWN:{e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(&payload);
    }
    let push_out = child
        .wait_with_output()
        .map_err(|e| format!("MEMORY_SYNC_PUSH_WAIT:{e}"))?;

    Ok(SyncReport {
        peer: peer.to_owned(),
        files_merged: merged_map.len(),
        entries_total,
        pushed_to_peer: push_out.status.success(),
    })
}

/// Non-blocking background distillation + optional peer sync triggered after a task completes.
pub fn spawn_background_distill(
    host: String,
    project: String,
    task_ref: String,
    prompt: String,
    result_text: String,
) {
    if result_text.trim().chars().count() < 80 {
        return;
    }
    std::thread::spawn(move || {
        let config = SupervisorConfig::load();
        let root = memory_root();
        let proj_opt = (!project.trim().is_empty() && !project.eq_ignore_ascii_case(&host))
            .then_some(project.as_str());
        if let Ok(entries) = distill_task_completion(
            &config,
            &root,
            &host,
            proj_opt,
            &task_ref,
            &prompt,
            &result_text,
        ) && !entries.is_empty()
            && let Some(peer) = default_sync_peer()
        {
            let _ = sync_with_peer(&root, &peer);
        }
    });
}

#[derive(Deserialize)]
struct DistilledItem {
    bucket: String,
    #[serde(default = "default_project_scope")]
    scope: String,
    text: String,
}

fn default_project_scope() -> String {
    "project".to_owned()
}

fn parse_distilled_items(raw: &str) -> Vec<DistilledItem> {
    let trimmed = raw.trim();
    let candidate = if let (Some(start), Some(end)) = (trimmed.find('['), trimmed.rfind(']'))
        && start <= end
    {
        &trimmed[start..=end]
    } else {
        trimmed
    };
    let Ok(items) = serde_json::from_str::<Vec<DistilledItem>>(candidate) else {
        return Vec::new();
    };
    items
        .into_iter()
        .filter(|i| resolve_bucket(&i.bucket).is_ok() && !normalize_entry_text(&i.text).is_empty())
        .collect()
}

fn normalize_entry_text(raw: &str) -> String {
    raw.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(360)
        .collect()
}

fn default_header(project: &str, bucket: &str, archived: bool) -> String {
    let kind = if bucket == "research" {
        "Research Memory"
    } else {
        "Decisions & Pitfalls"
    };
    let suffix = if archived { " (Archive)" } else { "" };
    format!("# Loop {kind} · {project}{suffix}\n")
}

fn parse_markdown_document(raw: &str, project: &str, bucket: &str) -> (String, Vec<MemoryEntry>) {
    let mut preamble_lines: Vec<&str> = Vec::new();
    let mut entries: Vec<MemoryEntry> = Vec::new();
    let mut seen_marker = false;

    let lines: Vec<&str> = raw.lines().collect();
    let mut i = 0;
    while i < lines.len() {
        let line = lines[i];
        if let Some(meta) = parse_marker_line(line) {
            seen_marker = true;
            let mut body_lines = Vec::new();
            i += 1;
            while i < lines.len() && parse_marker_line(lines[i]).is_none() {
                if !lines[i].trim().is_empty() {
                    body_lines.push(lines[i].trim());
                }
                i += 1;
            }
            let raw_body = body_lines.join(" ");
            let text = strip_display_prefix(&raw_body);
            if !text.is_empty() {
                entries.push(MemoryEntry {
                    id: meta.id,
                    timestamp: meta.ts,
                    host: meta.host,
                    project: project.to_owned(),
                    bucket: bucket.to_owned(),
                    task_ref: meta.task,
                    text,
                });
            }
        } else {
            if !seen_marker {
                preamble_lines.push(line);
            }
            i += 1;
        }
    }

    let preamble = preamble_lines.join("\n").trim_end().to_owned();
    (preamble, entries)
}

struct MarkerMeta {
    id: String,
    ts: String,
    host: String,
    task: Option<String>,
}

fn parse_marker_line(line: &str) -> Option<MarkerMeta> {
    let trimmed = line.trim();
    let inner = trimmed
        .strip_prefix("<!-- loop-mem:")?
        .strip_suffix("-->")?
        .trim();
    let mut id = String::new();
    let mut ts = String::new();
    let mut host = "local".to_owned();
    let mut task = None;
    for part in inner.split_whitespace() {
        if let Some((k, v)) = part.split_once('=') {
            match k {
                "id" => id = v.to_owned(),
                "ts" => ts = v.to_owned(),
                "host" => host = v.to_owned(),
                "task" if !v.is_empty() && v != "-" => task = Some(v.to_owned()),
                _ => {}
            }
        }
    }
    if id.is_empty() {
        return None;
    }
    Some(MarkerMeta { id, ts, host, task })
}

fn strip_display_prefix(line: &str) -> String {
    let s = line.trim().trim_start_matches('-').trim();
    if let Some(rest) = s.strip_prefix("**[")
        && let Some((_, after)) = rest.split_once("]**")
    {
        return after.trim().to_owned();
    }
    s.to_owned()
}

fn format_markdown_document(preamble: &str, entries: &[MemoryEntry]) -> String {
    let mut out = String::new();
    let clean_pre = preamble.trim_end();
    if !clean_pre.is_empty() {
        out.push_str(clean_pre);
        out.push_str("\n\n");
    }
    for entry in entries {
        let day = entry.timestamp.get(..10).unwrap_or("unknown");
        let task_part = entry.task_ref.as_deref().unwrap_or("-");
        out.push_str(&format!(
            "<!-- loop-mem:id={} ts={} host={} task={} bucket={} -->\n",
            entry.id, entry.timestamp, entry.host, task_part, entry.bucket
        ));
        out.push_str(&format!(
            "- **[{day} · {}]** {}\n\n",
            entry.host, entry.text
        ));
    }
    out
}

fn relevance_score(entry: &MemoryEntry, project: Option<&str>, query_tokens: &[String]) -> usize {
    let mut score = 0usize;
    if let Some(proj) = project.map(sanitize_project)
        && entry.project.eq_ignore_ascii_case(&proj)
    {
        score += 20;
    }
    if !query_tokens.is_empty() {
        let hay = entry.text.to_ascii_lowercase();
        let hits = query_tokens
            .iter()
            .filter(|t| hay.contains(t.as_str()))
            .count();
        score += hits * 15;
    }
    score
}

fn collect_local_markdown(root: &Path) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    collect_md_recursive(root, root, &mut out);
    out
}

fn collect_md_recursive(base: &Path, dir: &Path, out: &mut BTreeMap<String, String>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_md_recursive(base, &path, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("md")
            && let Ok(rel) = path.strip_prefix(base)
            && let Ok(content) = fs::read_to_string(&path)
        {
            out.insert(rel.to_string_lossy().replace('\\', "/"), content);
        }
    }
}

fn infer_project_bucket_from_rel(rel: &str) -> (String, String) {
    let parts: Vec<&str> = rel.split('/').collect();
    let bucket = parts
        .last()
        .and_then(|name| name.strip_suffix(".md"))
        .and_then(|b| resolve_bucket(b).ok())
        .unwrap_or("decisions")
        .to_owned();
    let project = if parts.len() >= 3 && parts[0] == "projects" {
        parts[1].to_owned()
    } else {
        "global".to_owned()
    };
    (project, bucket)
}

fn write_atomic(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("MEMORY_MKDIR:{e}"))?;
    }
    let tmp = path.with_extension("md.tmp");
    fs::write(&tmp, content).map_err(|e| format!("MEMORY_WRITE:{e}"))?;
    fs::rename(&tmp, path).map_err(|e| format!("MEMORY_RENAME:{e}"))?;
    Ok(())
}

/// Build a JSON summary of available memory files and entries for MCP `loop_memory_read`.
pub fn read_summary_json(
    root: &Path,
    project: Option<&str>,
    bucket: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> Value {
    let entries = read_entries(root, project, bucket, query, limit);
    json!({
        "memory_root": root.to_string_lossy(),
        "project": project,
        "bucket": bucket,
        "count": entries.len(),
        "entries": entries,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn append_read_and_inject_prompt_memory() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        append_entry(
            root,
            Some("orion-hft"),
            "research",
            "p620",
            Some("tsk_1"),
            "leadmm 滑点参数在 0.8bps 以上样本外显著衰减，不要继续扩大挂单偏离",
        )
        .unwrap();
        append_entry(
            root,
            Some("orion-hft"),
            "decisions",
            "imac",
            Some("tsk_2"),
            "replay-engine 编译前需先运行 cargo check --workspace 验证特征一致性",
        )
        .unwrap();
        append_entry(
            root,
            None,
            "decisions",
            "imac",
            None,
            "Loop UI 严禁出现多余副标题，保持 Linear 扁平风",
        )
        .unwrap();

        let entries = read_entries(root, Some("orion-hft"), None, Some("leadmm 滑点"), 10);
        assert_eq!(entries.len(), 3);
        assert!(entries[0].text.contains("leadmm"));

        let prompt = inject_memory_into_prompt(root, Some("orion-hft"), "优化 leadmm 滑点模型", 2000);
        assert!(prompt.contains("[Loop Shared Memory"));
        assert!(prompt.contains("leadmm"));
        assert!(prompt.contains("[User Task]"));
    }

    #[test]
    fn conflict_free_merge_combines_imac_and_p620_entries() {
        let dir_a = tempfile::tempdir().unwrap();
        let dir_b = tempfile::tempdir().unwrap();

        append_entry(
            dir_a.path(),
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_a"),
            "iMac 决策：模型选择器新增 Auto (JEV) 路由",
        )
        .unwrap();
        append_entry(
            dir_b.path(),
            Some("loop"),
            "decisions",
            "p620",
            Some("tsk_b"),
            "P620 决策：AGY Carbon 用于 L3 疑难根因定位",
        )
        .unwrap();

        let a_md = fs::read_to_string(memory_file_path(dir_a.path(), Some("loop"), "decisions")).unwrap();
        let b_md = fs::read_to_string(memory_file_path(dir_b.path(), Some("loop"), "decisions")).unwrap();

        let merged = merge_markdown_documents(&a_md, &b_md, "loop", "decisions");
        let (_, entries) = parse_markdown_document(&merged, "loop", "decisions");
        assert_eq!(entries.len(), 2);
        assert!(entries.iter().any(|e| e.host == "imac"));
        assert!(entries.iter().any(|e| e.host == "p620"));
    }

    #[test]
    fn parses_distilled_json_even_with_fences() {
        let sample = "```json\n[{\"bucket\":\"decisions\",\"scope\":\"project\",\"text\":\"Use Carbon for L3 bugs\"}]\n```";
        let parsed = parse_distilled_items(sample);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].bucket, "decisions");
        assert_eq!(parsed[0].text, "Use Carbon for L3 bugs");
    }
}
