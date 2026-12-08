# 统一单进程任务引擎 V1（M0）

用途：P620 用户态单进程多路并行任务引擎的现状、契约与操作入口。
适用范围：`kernel/src/engine/`、`clinx-engine`、`clinx-mcp` 与新 `clinx/mcp/engine-registry.json`。
状态：CURRENT（M0 垂直切片）。验证：`cargo test --test engine_*`、`clinx-engine` 冒烟流程。

## 1. 边界

一个用户态进程同时承担：

- **调度器**：SQLite 队列、最多 4 个并行任务、同 workspace 互斥、批量启动阶梯错峰；
- **执行器**：复用 `ClaudeStreamAdapter` / `GeminiCliAdapter` 驱动 `claude-go` 与 `agy`；
- **只读投影**：复用 `observer_http` 的 Bearer 鉴权与 GET-only 路由，供 MonitorApp 直接连接。

旧 `authority` / `centre` / `tunnel` / `mDNS` 模块在 M0 仍编译但不可达（回滚安全）；
M1 再物理删除。`clinx-runtime` 等旧二进制不属于本引擎的启动路径。

## 2. 存储

路径：`~/.local/share/clinx/engine.sqlite3`（`XDG_DATA_HOME` 可用；目录 0700、文件 0600）。

WAL + `synchronous=NORMAL` + `busy_timeout=5000`。表：

| 表 | 作用 |
| --- | --- |
| `meta` | `schema_version = engine-2` |
| `tasks` | 任务、父任务、原始/生效 prompt、状态、队列原因、结果 |
| `executions` | 每次尝试的 provider、opaque handle、代际、起止 |
| `events` | 自增 `seq` 游标、kind、correlation、有界 payload（>64 KiB 存摘要） |

写者纪律：引擎是状态机唯一写者；`clinx-mcp` 只做入队与取消请求两条短事务。

## 3. 调度语义

- 全局并发上限 `4`（`CLINX_ENGINE_MAX_CONCURRENT`，1..16）。
- 同一 `workspace`（canonicalize 后）只允许 1 个 RUNNING；其余 `queue_reason=WORKSPACE_BUSY`。
- 一轮选中 ≥2 个任务时，第 i 个延迟 `i × 1500ms + rand(0..300ms)`（`CLINX_ENGINE_JITTER_MS`）。
- **不自动重试**：失败即 `FAILED` + `retry_required=1`；重新执行需新提交任务。
- 取消：QUEUED 直接 `CANCELLED`；RUNNING 调用 adapter `interrupt`，claude 等终态 `result`，
  agy 以子进程 EOF 为取消证据；10 秒未确认则强制关闭。
- 崩溃恢复：启动时把遗留 RUNNING/STARTING 标为 `FAILED`（`ENGINE_RESTARTED`）并写
  `engine.recovered` 事件。

## 3.5 tmux 原生执行（方案 B 第二期）

- `claude` 与 `agy` 都默认 `execution_mode=tmux`：提交时预创建
  `clx-<12 hex>`（或 `clx-<tmux_tag>`）占位会话，`clx_submit_task` 返回
  `attach_command` / `attach_new_command` / `attach_ready`。显式
  `execution_mode=stdio` 保留旧 headless adapter 作为回滚通道。
- 调度器 claim 后用 `respawn-pane -k` 启动 provider：
  - `claude`（裸 `claude` 才补 `--permission-mode`）通过 `--session-id` 跟踪
    `~/.claude/projects/*/<uuid>.jsonl`，`stop_reason=end_turn` 即完成；
  - `agy` 通过 `--settings` 会话级预信任当前 workspace（不写用户全局配置）
    并加 `--dangerously-skip-permissions`，以 `SessionStart`/`Stop` hook 判定
    开始与结束；`Stop` 的 `transcript_full.jsonl` 中最后一条非空
    `PLANNER_RESPONSE.content` 作为结果文本，不可读时回退 `capture-pane` 并
    标记 `source=screen`。
- `agy` 的 hook sink 为 `~/.local/share/clinx/runs/<task_ref>/agy-hooks.ndjson`
  （`CLINX_ENGINE_AGY_HOOK_ROOT` 可覆盖），由
  `~/.gemini/config/hooks.json` 的 `clinx-task` 条目在设置 `CLINX_HOOK_SINK`
  时写入；未设置时该 hook 完全 no-op：

  ```json
  "clinx-task": {
    "SessionStart": [{"type": "command", "command": "/bin/sh -c 'if [ -n \"${CLINX_HOOK_SINK:-}\" ]; then mkdir -p \"$(dirname \"$CLINX_HOOK_SINK\")\" 2>/dev/null; /usr/bin/env cat >> \"$CLINX_HOOK_SINK\"; printf \"\\n\" >> \"$CLINX_HOOK_SINK\"; else /usr/bin/env cat >/dev/null 2>&1; fi; printf \"%s\\n\" \"{}\"'", "timeout": 10}],
    "Stop": [{"type": "command", "command": "/bin/sh -c 'if [ -n \"${CLINX_HOOK_SINK:-}\" ]; then mkdir -p \"$(dirname \"$CLINX_HOOK_SINK\")\" 2>/dev/null; /usr/bin/env cat >> \"$CLINX_HOOK_SINK\"; printf \"\\n\" >> \"$CLINX_HOOK_SINK\"; else /usr/bin/env cat >/dev/null 2>&1; fi; printf \"%s\\n\" \"{}\"'", "timeout": 10}]
  }
  ```

  修改前先对 `hooks.json` 做时间戳备份；`orca-status` 等其他条目保持不变。
  `SessionStart` 超过
  `CLINX_ENGINE_AGY_HOOK_GRACE_S`（默认 60 秒）未到达则 fail-closed 为
  `AGY_HOOK_UNAVAILABLE`；workspace 不一致为 `AGY_WORKSPACE_MISMATCH`。
- 取消：`claude` 发送 `Escape`，`agy` 发送 `C-c`；两者都在宽限期后
  `kill-pane` 并标记 `CANCELLED`。
- `clx-*` 会话统一设置 `mouse on`：本机没有 `~/.tmux.conf`，全局默认
  `mouse off`，而 `agy` 主视图不启用 mouse reporting、也不停留在备用屏，
  滚轮因此完全不会进入 copy-mode。会话级 `mouse on` 让 tmux 默认
  `WheelUpPane` 对 `agy` 进入 copy-mode，对自带 mouse reporting 的
  `claude` 仍转发滚轮。
- 相关环境变量：`CLINX_ENGINE_TMUX_BIN`、`CLINX_ENGINE_TMUX_IDLE_TIMEOUT_S`
  （默认 1800，0 关闭）、`CLINX_ENGINE_TMUX_KEEP_S`（默认 86400）、
  `CLINX_ENGINE_TMUX_ORPHAN_KEEP_S`（默认 3600）、
  `CLINX_ENGINE_TMUX_CANCEL_GRACE_S`（默认 10）、
  `CLINX_ENGINE_AGY_HOOK_GRACE_S`（默认 60）、`CLINX_ENGINE_AGY_HOOK_ROOT`。
- 所有 tmux 目标使用 `=<name>:` 精确匹配；reaper 只扫描 `clx-*`，尊重
  `@clx_keep=1`，绝不触碰其他会话。

## 4. 上游上下文（任务接力）

`clinx_submit_task` 可带 `parent_task_id`。提交时注入父任务当时的 `result_text`；
执行开始前会重新读取父任务结果并刷新 `effective_prompt`：

```text
[Upstream Task Context: tsk_…]
status: COMPLETED
result:
<父任务 result_text，最多 16 KiB>

[Your Task]
<原始 prompt>
```

`clinx_get_task` 同时返回 `parent_task_id` 与完整 `result_text`。

## 5. MCP 工具

| 工具 | 说明 |
| --- | --- |
| `clinx_submit_task` | `provider`(claude\|agy)、`workspace`、`prompt`、可选 `title/project/model/parent_task_id` |
| `clinx_list_tasks` | `state`(active\|recent\|all)、`limit`、`offset` |
| `clinx_get_task` | 任务、execution、result、父任务 |
| `clinx_get_events` | 按 `after` 游标分页，返回 kind/correlation/payload |
| `clinx_wait_task` | 阻塞等待终态；`timeout_s`(1..600，默认 300)、`poll_ms`(250..5000，默认 1500)，额外返回 `timed_out`/`waited_ms` |
| `clinx_cancel_task` | `approved=true` |

注册到 Claude Code：

```sh
claude mcp add clinx -- "$HOME/dev/clinx/kernel/target/release/clinx-mcp" --stdio
```

`--db` 可显式指定数据库；默认读取 `CLINX_ENGINE_DB` 或 XDG 路径。

## 6. 运行

```sh
# 构建（CARGO_TARGET_DIR 指向 /work/cache）
CARGO_TARGET_DIR=/work/cache/clinx-engine-target \
  cargo build --locked --manifest-path kernel/Cargo.toml --bins

# 前台启动；token 首次运行自动生成到 ~/.config/clinx/engine-token (0600)
CLINX_ENGINE_PORT=18788 /work/cache/clinx-engine-target/debug/clinx-engine

# 读取 token（用于 Mac Keychain）
/work/cache/clinx-engine-target/debug/clinx-engine --print-token

# 验证两个 provider 可探测且可执行（systemd user 环境同样适用）
/home/pvxlabs/.local/bin/clinx-engine --check-providers
```

### systemd（用户级）

`systemd/clinx-engine.service` 为模板；安装到 `~/.config/systemd/user/` 后：

```sh
systemctl --user daemon-reload
systemctl --user enable --now clinx-engine
```

### macOS（iMac 节点，launchd）

iMac 与 P620 对等运行同一个 `clinx-engine` / `clinx-mcp`，各自持有本机
SQLite（`~/.local/share/clinx/engine.sqlite3`）与本机 tmux/provider。

节点身份来自 `CLINX_ENGINE_HOST`：取 trim 后的非空值，否则取本机短
hostname（小写、去掉 `.local` 等域名后缀，`iMac.local` → `imac`），都不可得
时回退 `p620`。该值写入 `tasks.host`，外部会话投影同样使用它；启动日志会打印
`host=<host>`。模板 `/work/dev/clinx/launchd/com.pvxlabs.clinx.engine.plist`
固定 `CLINX_ENGINE_HOST=imac`。

构建并安装（macOS 上同样使用外置 `CARGO_TARGET_DIR` 指向本机缓存目录，避免污染仓库工作树）：

```sh
CARGO_TARGET_DIR="$HOME/Library/Caches/clinx-target" \
  cargo build --locked --release --manifest-path kernel/Cargo.toml --bin clinx-engine --bin clinx-mcp
install -m 0755 "$HOME/Library/Caches/clinx-target/release/clinx-engine" ~/.local/bin/clinx-engine
install -m 0755 "$HOME/Library/Caches/clinx-target/release/clinx-mcp"    ~/.local/bin/clinx-mcp
```

launchd 用户级启动（`@HOME@` 会替换为当前用户家目录）：

```sh
sed "s|@HOME@|$HOME|g" launchd/com.pvxlabs.clinx.engine.plist \
  > ~/Library/LaunchAgents/com.pvxlabs.clinx.engine.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.pvxlabs.clinx.engine.plist
launchctl print gui/$(id -u)/com.pvxlabs.clinx.engine | head
```

日志：`~/Library/Logs/clinx-engine.log`。`KeepAlive` 仅在非 0 退出时重启；
升级二进制后：

```sh
launchctl kickstart -k gui/$(id -u)/com.pvxlabs.clinx.engine
```

`launchd` 的极简 `PATH` 不包含 Homebrew 前缀，引擎已把
`/opt/homebrew/bin`、`/opt/homebrew/sbin` 加入 provider 解析与子进程 `PATH`，
因此 `tmux`、`claude`、`agy` 可直接由 brew 安装。

Tailnet TLS 暴露（与 P620 相同）：

```sh
tailscale serve --bg --https=18789 http://127.0.0.1:18788
```

MacBook Air 端通过 SSH 注册 iMac 的 MCP（stdio 直连 iMac 本机引擎）：

```sh
claude mcp add clinx-imac -- ssh imac ~/.local/bin/clinx-mcp --stdio
```

若 SSH 目标使用 Tailscale MagicDNS，`imac` 即 `imac.<tailnet>.ts.net`；需要显式
指定数据库时追加 `--db ~/.local/share/clinx/engine.sqlite3`。
外部 CLI 观察器依赖 Linux `procfs`；macOS 上扫描为空列表，引擎不会刷错误日志，
其余调度、tmux 与 MCP 行为与 P620 一致。

### MonitorApp 接入

App 只接受 HTTPS。引擎只监听 `127.0.0.1:18788`，经 Tailnet TLS 暴露：

```sh
tailscale serve --bg --https=18789 http://127.0.0.1:18788
```

Mac 上将同一 token 写入 Keychain（account 固定为 `p620-observer`）：

```sh
security add-generic-password -U -a p620-observer \
  -s com.pvxlabs.clinx.monitor.observer -w '<token>'
```

App → Settings → Connection → `https://<host>.<tailnet>.ts.net:18789`。

## 7. HTTP 契约

| 路由 | 行为 |
| --- | --- |
| `GET /v1/health` | `schema_version=1`、`read_only=true`、`authority_liveness=LIVE/STALE` |
| `GET /v1/tasks?state=active\|recent&offset=` | `TaskPage`，每页 100 |
| `GET /v1/tasks/{ref}` | `ObservedTask` |
| `GET /v1/tasks/{ref}/events?after=` | 事件游标页；游标 `sha256(task_ref)[0..8] hex . seq` |
| `GET /v1/tasks/{ref}/activity` | 合法空页，`availability=UNAVAILABLE` |
| `GET /v2/observations` | 合法空页（MonitorApp 每次刷新都会读取） |

投影兼容点：`QUEUED` 在线上映射为 `DISPATCHING`（Active 视图可见），`stage` 保留真实状态；
`mutation_boundary` 恒为只读，`allowed_actions=[]`。

## 8. 测试

```sh
cargo test --locked --manifest-path kernel/Cargo.toml \
  --test engine_store --test engine_mcp --test engine_http --test engine_scheduler \
  --test engine_tmux
```

- `engine_store`：迁移、入队、父任务注入、原子认领、游标。
- `engine_mcp`：6 个工具、参数校验、取消、父任务回读、阻塞等待终态。
- `engine_http`：Bearer/方法限制、`/v1` 字段与游标形状、`/v2` 空页。
- `engine_scheduler`：跨 workspace 并行、同 workspace 串行、事件落库（fixture 驱动，无真实额度）。

Fixture：`clinx_stream_fixture`（agy wire）与 `clinx_claude_stream_fixture`（Claude wire），
支持 `eager/slow/hang/error` 模式，仅测试使用。
