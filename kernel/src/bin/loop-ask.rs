//! `loop-ask`: cross-CLI interactive confirmation card helper.
//!
//! Any agent CLI (`agy`, `claude`, `codex`, shell scripts) running inside a
//! Loop task pane inherits `LOOP_TASK_REF` and `LOOP_ENGINE_DB`. Invoking
//! `loop-ask` parks the task at `WAITING_INPUT`, renders a native multi-choice
//! card in `Loop.app`, and prints the operator's answer to stdout once clicked.

#![forbid(unsafe_code)]

use loop_decision_kernel::engine::{EngineConfig, Store, transcript};
use serde_json::{Value, json};
use std::{io::Read, path::PathBuf};

fn usage() -> ! {
    eprintln!(
        "usage:\n  \
         loop-ask --question <text> [--header <badge>] [--option <label>[:<desc>]]... [--multi-select] [--timeout <sec>] [--format text|json]\n  \
         loop-ask --json '<payload>' [--timeout <sec>] [--format text|json]\n  \
         echo '<payload>' | loop-ask [--timeout <sec>] [--format text|json]"
    );
    std::process::exit(2);
}

fn parse_option(raw: &str) -> Value {
    if let Some((label, desc)) = raw.split_once("::") {
        json!({"label": label.trim(), "description": desc.trim()})
    } else {
        json!({"label": raw.trim()})
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let mut explicit_task = false;
    let mut task_ref = std::env::var("LOOP_TASK_REF")
        .ok()
        .map(|v| v.trim().to_owned())
        .filter(|v| !v.is_empty());
    let mut db_path = std::env::var("LOOP_ENGINE_DB")
        .ok()
        .map(|v| v.trim().to_owned())
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    let mut raw_json: Option<String> = None;
    let mut question_text: Option<String> = None;
    let mut header_text: Option<String> = None;
    let mut options: Vec<Value> = Vec::new();
    let mut multi_select = false;
    let mut timeout_s: u64 = 1800;
    let mut format = "text".to_owned();

    while let Some(flag) = args.next() {
        match flag.as_str() {
            "--help" | "-h" => usage(),
            "--task" | "--task-ref" => {
                task_ref = Some(args.next().unwrap_or_else(|| usage()));
                explicit_task = true;
            }
            "--db" => {
                db_path = Some(PathBuf::from(args.next().unwrap_or_else(|| usage())));
            }
            "--json" => {
                raw_json = Some(args.next().unwrap_or_else(|| usage()));
            }
            "--question" | "-q" => {
                question_text = Some(args.next().unwrap_or_else(|| usage()));
            }
            "--header" => {
                header_text = Some(args.next().unwrap_or_else(|| usage()));
            }
            "--option" | "-o" => {
                options.push(parse_option(&args.next().unwrap_or_else(|| usage())));
            }
            "--multi-select" => {
                multi_select = true;
            }
            "--timeout" => {
                let value = args.next().unwrap_or_else(|| usage());
                timeout_s = value.parse().unwrap_or_else(|_| usage());
            }
            "--format" => {
                format = args.next().unwrap_or_else(|| usage());
            }
            other => {
                eprintln!("loop-ask: unknown argument: {other}");
                usage();
            }
        }
    }

    let Some(raw_task_ref) = task_ref else {
        eprintln!("loop-ask: LOOP_TASK_REF is not set (pass --task <task_ref>)");
        std::process::exit(1);
    };

    let input_value: Value = if let Some(raw) = raw_json {
        serde_json::from_str(&raw).unwrap_or_else(|err| {
            eprintln!("loop-ask: invalid --json payload: {err}");
            std::process::exit(2);
        })
    } else if let Some(question) = question_text {
        json!({
            "question": question,
            "header": header_text,
            "options": options,
            "multi_select": multi_select,
        })
    } else {
        let mut buf = String::new();
        if std::io::stdin().read_to_string(&mut buf).is_err() || buf.trim().is_empty() {
            usage();
        }
        serde_json::from_str(buf.trim()).unwrap_or_else(|err| {
            eprintln!("loop-ask: invalid stdin JSON payload: {err}");
            std::process::exit(2);
        })
    };

    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let ask_id = format!("ask_{}_{}", std::process::id(), nanos);
    let Some(question) =
        transcript::normalize_question_payload(Some(&ask_id), &input_value, Some("loop_ask_user"))
    else {
        eprintln!("loop-ask: question payload must include a non-empty question or options");
        std::process::exit(2);
    };

    let db_path = match db_path {
        Some(path) => path,
        None => EngineConfig::from_env()
            .unwrap_or_else(|err| {
                eprintln!("loop-ask: failed to resolve config: {err}");
                std::process::exit(1);
            })
            .db_path,
    };
    let store = Store::open(&db_path).unwrap_or_else(|err| {
        eprintln!("loop-ask: failed to open store {}: {err}", db_path.display());
        std::process::exit(1);
    });
    let task_ref = if explicit_task {
        raw_task_ref
    } else {
        store
            .resolve_active_turn_refs(&raw_task_ref, None)
            .map(|(resolved, _)| resolved)
            .unwrap_or(raw_task_ref)
    };

    let outcome = store
        .ask_user_blocking(&task_ref, &question, timeout_s)
        .unwrap_or_else(|err| {
            eprintln!("loop-ask: {err}");
            std::process::exit(1);
        });

    if format.eq_ignore_ascii_case("json") {
        println!("{}", serde_json::to_string(&outcome).unwrap());
    } else if outcome["status"] == "answered" {
        println!("{}", outcome["answer"].as_str().unwrap_or(""));
    } else {
        eprintln!(
            "loop-ask: {}",
            outcome["status"].as_str().unwrap_or("aborted")
        );
        std::process::exit(1);
    }
}
