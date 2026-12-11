//! Parallel scheduler with workspace exclusion and staggered starts.
//!
//! A single scheduler thread owns admission; each admitted task runs on its
//! own thread. The database is the shared truth, so a restarted engine can
//! recover interrupted work without trusting in-memory state.

use crate::engine::{
    EngineConfig, Result, Store,
    model::{self, TaskRow},
    runner,
    store::Finish,
    tmux,
};
use serde_json::json;
use std::{
    collections::{HashMap, HashSet},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

pub struct Scheduler {
    store: Arc<Store>,
    config: Arc<EngineConfig>,
    /// Tasks admitted but not yet claimed, mapped to their workspace.
    pending: Mutex<HashMap<String, String>>,
    /// Tasks with a live runner thread.
    running: Mutex<HashSet<String>>,
    heartbeat: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
}

impl Scheduler {
    pub fn new(store: Arc<Store>, config: Arc<EngineConfig>) -> Arc<Self> {
        Arc::new(Self {
            store,
            config,
            pending: Mutex::new(HashMap::new()),
            running: Mutex::new(HashSet::new()),
            heartbeat: Arc::new(AtomicU64::new(model::unix_now())),
            stop: Arc::new(AtomicBool::new(false)),
        })
    }

    pub fn heartbeat(&self) -> Arc<AtomicU64> {
        self.heartbeat.clone()
    }

    pub fn start(self: &Arc<Self>) -> JoinHandle<()> {
        if self.config.tmux_reaper_enabled {
            tmux::spawn_reaper(self.store.clone(), self.config.clone(), self.stop.clone());
        }
        self.reattach_running();
        let this = self.clone();
        thread::spawn(move || {
            while !this.stop.load(Ordering::Acquire) {
                this.tick();
                thread::sleep(Duration::from_millis(250));
            }
        })
    }

    /// Adopt live `tmux` turns preserved across an engine restart so their
    /// transcripts, hooks, and completion events continue streaming seamlessly.
    fn reattach_running(self: &Arc<Self>) {
        let Ok(active) = self.store.list_running_tmux_reattach() else {
            return;
        };
        for (task, execution) in active {
            let inserted = self
                .running
                .lock()
                .map(|mut set| set.insert(task.task_ref.clone()))
                .unwrap_or(false);
            if !inserted {
                continue;
            }
            let this = self.clone();
            thread::spawn(move || {
                if let Err(code) = crate::engine::tmux_runner::reattach(
                    &this.store,
                    &this.config,
                    &task,
                    &execution,
                ) {
                    fail_if_running(&this.store, &task.task_ref, &execution.execution_ref, &code);
                }
                if let Ok(mut set) = this.running.lock() {
                    set.remove(&task.task_ref);
                }
            });
        }
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::Release);
    }

    fn tick(self: &Arc<Self>) {
        self.heartbeat.store(model::unix_now(), Ordering::Release);
        let running = self.running.lock().map(|set| set.len()).unwrap_or(0);
        let pending = self
            .pending
            .lock()
            .map(|map| map.clone())
            .unwrap_or_default();
        let Ok(queued) = self.store.list_queued(64) else {
            return;
        };
        if queued.is_empty() && pending.is_empty() && running == 0 {
            return;
        }
        let mut busy: HashSet<String> = self
            .store
            .running_workspaces()
            .unwrap_or_default()
            .into_iter()
            .filter(|ws| !crate::engine::workspace_memory::is_node_root(ws))
            .collect();
        for workspace in pending.values() {
            if !crate::engine::workspace_memory::is_node_root(workspace) {
                busy.insert(workspace.clone());
            }
        }
        let mut slots = self
            .config
            .max_concurrent
            .saturating_sub(running.saturating_add(pending.len()));
        let mut selected = Vec::new();
        for task in &queued {
            if slots == 0 {
                break;
            }
            let exclusive = !crate::engine::workspace_memory::is_node_root(&task.workspace);
            if pending.contains_key(&task.task_ref) || (exclusive && busy.contains(&task.workspace))
            {
                continue;
            }
            if exclusive {
                busy.insert(task.workspace.clone());
            }
            selected.push(task.clone());
            slots -= 1;
        }
        for task in &queued {
            if selected.iter().any(|item| item.task_ref == task.task_ref)
                || pending.contains_key(&task.task_ref)
            {
                continue;
            }
            let exclusive = !crate::engine::workspace_memory::is_node_root(&task.workspace);
            let reason = if exclusive && busy.contains(&task.workspace) {
                "WORKSPACE_BUSY"
            } else {
                "CONCURRENCY_LIMIT"
            };
            let _ = self.store.update_queue_reason(&task.task_ref, Some(reason));
        }
        let batch = selected.len();
        for (index, task) in selected.into_iter().enumerate() {
            let delay = if batch > 1 && self.config.jitter_ms > 0 {
                Duration::from_millis(
                    index as u64 * self.config.jitter_ms + model::random_below(300).unwrap_or(0),
                )
            } else {
                Duration::ZERO
            };
            if let Ok(mut map) = self.pending.lock() {
                map.insert(task.task_ref.clone(), task.workspace.clone());
            }
            self.spawn(task, delay);
        }
    }

    fn spawn(self: &Arc<Self>, task: TaskRow, delay: Duration) {
        let this = self.clone();
        thread::spawn(move || {
            if !delay.is_zero() {
                thread::sleep(delay);
            }
            if this.stop.load(Ordering::Acquire) {
                if let Ok(mut map) = this.pending.lock() {
                    map.remove(&task.task_ref);
                }
                return;
            }
            let execution_ref = match model::new_execution_ref() {
                Ok(value) => value,
                Err(_) => {
                    if let Ok(mut map) = this.pending.lock() {
                        map.remove(&task.task_ref);
                    }
                    return;
                }
            };
            let claimed = this
                .store
                .claim(&task.task_ref, &execution_ref)
                .unwrap_or(false);
            if let Ok(mut map) = this.pending.lock() {
                map.remove(&task.task_ref);
            }
            if !claimed {
                return;
            }
            if this.store.needs_auto_title(&task.task_ref).unwrap_or(false) {
                crate::engine::memory::spawn_background_title_generation(
                    this.store.clone(),
                    task.task_ref.clone(),
                    task.project.clone(),
                    task.prompt.clone(),
                );
            }
            if let Ok(mut set) = this.running.lock() {
                set.insert(task.task_ref.clone());
            }
            if let Err(code) = runner::run(&this.store, &this.config, &task, &execution_ref) {
                fail_if_running(&this.store, &task.task_ref, &execution_ref, &code);
            }
            if let Ok(mut set) = this.running.lock() {
                set.remove(&task.task_ref);
            }
        });
    }
}

fn fail_if_running(store: &Store, task_ref: &str, execution_ref: &str, code: &str) {
    let Ok(Some(current)) = store.get_task(task_ref) else {
        return;
    };
    if current.state != model::TASK_RUNNING {
        return;
    }
    let _ = store.append_event(
        task_ref,
        Some(execution_ref),
        "provider.error",
        "unknown",
        None,
        &json!({"error_code": code}),
    );
    let _ = store.finish(
        task_ref,
        execution_ref,
        Finish {
            state: model::TASK_FAILED,
            result_status: Some("FAILED".into()),
            result_text: None,
            error_code: Some(code.to_owned()),
            error_message: None,
        },
    );
}

pub fn recover(store: &Store) -> Result<usize> {
    store.recover_interrupted()
}
