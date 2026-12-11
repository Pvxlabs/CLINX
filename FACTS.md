# LOOP Live Repository Facts

## Core Modules & Entry Points
- `kernel/` (`loop-decision-kernel`, Rust 2024): sole backend authority, SQLite store, task engine, MCP, supervisor, and CLI binaries (`loop-engine`, `loop-mcp`, `loop-supervisor`, `loop-job`, `loop-ask`, `loop-admin`, `loop-source-audit`).
- `kernel/src/engine/`: unified user-space engine — `store.rs` (SQLite WAL authority), `scheduler.rs`, `tmux_runner.rs` (Claude/Agy/Pi tmux sessions), `mcp_surface.rs`, `http.rs` (Observer API), `memory.rs` (3-node LWW Markdown memory + prompt injection), `campaigns.rs` (multi-arm research worktrees), `jobs.rs` / `experiments.rs` (`loop-job` / `loop-exp` with noise filter), `repo_steward.rs` (`/cold` archive, worktree convergence/sweep, `FACTS.md` sync).
- `kernel/src/engine/supervisor/`: System 1 JEV (`jev.rs`, `router.rs`) + System 2 OpenCode Go DeepSeek (`opencode_go.rs`) + usage metering (`usage.rs`).
- `MonitorApp/`: native macOS SwiftUI client (`MonitorApp/Sources/Loop/`), read-only observer + composer + Cruise translucent proposal orbs + 5-stage Flywheel closed-loop UI (with Stage 03 `loop-exp` ledger & compare) + dedicated Experiment Card.
- `architecture/source-policy.json`: mandatory source classification & dependency policy checked by `loop-source-audit --check-project`.

## Environment & Data Paths
- Canonical P620 repo: `/home/pvxlabs/dev/loop` (symlinked/accessible under `/work/dev/loop`); iMac dev checkout: `/Users/tinzleung/github/loop`.
- P620 Rust build cache: `/work/cache/loop-engine-target` via local `.cargo/config.toml` (do not recreate `kernel/target` on P620).
- Local engine DB & shared memory: `~/.local/share/loop/engine.sqlite3` and `~/.local/share/loop/memory/` (3-node hub sync via `p620`).
- Worktree archive root: `/cold/loop-worktree-archive/<project>/<YYYY-MM-DD>/` on P620; local staging `~/.local/share/loop/worktree-archive-staging/` with async `rsync` to `p620:/cold` on macOS nodes.
- Installed MCP & CLI binaries: `$HOME/.local/bin/` (`loop-mcp`, `loop-engine`, `loop-supervisor`, `loop-job`, `loop-exp -> loop-job`).
- Supervisor secrets/config: `~/.config/loop/supervisor.env` (`TYPESAFE_API_KEY`, `OPENCODE_GO_API_KEY`).

## Current Version & Runtime State
- Single active branch: `main` across P620, origin, and iMac (`refs/archive/*`, `refs/recovery/*`, `clinx-*` tags are read-only recovery evidence).
- Store schema marker: `engine-2` (SQLite WAL, `PRAGMA auto_vacuum = INCREMENTAL`).
- Prompt pipeline (fresh turns): `[Loop Shared Memory]` -> `[Live Repo Facts (FACTS.md)]` -> `[Loop Runtime Capabilities]` -> `[User Task]`.
- Post-task hooks in `Store::finish`: `campaigns::on_task_finished` -> `repo_steward::on_task_finished` (worktree archive/merge/sweep + async JEV/DeepSeek `FACTS.md` sync) -> `memory::spawn_background_distill`.

## Key Decisions & Conclusions
- Rust is the sole backend runtime language; Swift is macOS UI only; Shell is thin glue only; zero Python in runtime/build/release (ADR-007).
- Non-empty non-main worktrees MUST be archived (`branch.bundle`, `uncommitted.patch`, `untracked.tar.gz`, `meta.json`) and verified on disk before any `git worktree remove`; merge conflicts trigger `git merge --abort` and preserve the worktree.
- `FACTS.md` is updated strictly via in-place overwrite (<= 60 lines) and committed with `git commit --only -- FACTS.md` so unrelated dirty files are never swept in.
- Strategy backtests/sweeps/OOS MUST run via `loop-exp run` (auto-sets `kind=experiment`, git provenance, and `LOOP_EXP_{MODE,PROGRESS_FILE,METRICS_FILE}`); general builds/dataprep/ops use `loop-job run` and are filtered out of `experiments`. tmux 3.x unset `@loop_*` option checks return `Ok(None)`.
