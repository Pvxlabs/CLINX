# CLINX 变更记录

用途：追踪源码与兼容边界变化。适用范围：Git 主线；不是已部署版本清单。
状态：CURRENT。验证：Git diff/log、[测试指南](docs/TESTING.md)与候选 manifest。

## 未发布 — 2026-12-11（pi 成为第三个一等 provider）

- 新增 `pi`（pi.dev CLI）provider，与 `claude`/`agy` 一样默认 `execution_mode=tmux`。
  `loop_submit_task`、Campaign researcher/critic、`loop-engine --check-providers`
  与 `loop_engine_status` 均识别 `pi`。
- `EngineConfig` 新增 `pi_bin`（`LOOP_ENGINE_PI_BIN`）、`pi_env`
  （`LOOP_ENGINE_PI_ENV`）与 `pi_session_dir`（`LOOP_ENGINE_PI_SESSION_DIR`，
  默认 `~/.local/share/loop/pi-sessions`）。`pi` 从 `~/.local/bin`、`PATH`
  和 nvm `bin` 解析，所在目录（含同级 `node`）进入子进程 `PATH`。
- 新增 `kernel/src/engine/pi_session.rs`：增量解析 `pi` session JSONL；
  assistant `stopReason=stop|length` 完成、`toolUse|pending|deferred` 继续、
  `error|aborted` 失败。`invalid_grant`/`invalid_dpop_proof` 映射
  `PI_AUTH_EXPIRED`，429/quota 映射 `PI_RATE_LIMITED`。
- `pi` argv 默认 `--provider google-ai-ultra --model gemini-4-neon`；简写模型
  自动归属 `google-ai-ultra`，`provider/model` 原样传递，Loop `effort` 映射为
  `--thinking`；`--approve` 预信任 workspace，`--session-dir`/`--session-id`
  跟踪会话与续接。取消发送 `Escape`。
- SQLite 迁移：`tasks.provider` 与 `campaigns.provider/critic_provider`
  的 CHECK 约束从 `('claude','agy')` 原位重建为
  `('claude','agy','pi')`，保留既有行、索引与外键，并在迁移后执行
  `PRAGMA foreign_key_check`。
- 引擎重启恢复读取 `pi` session JSONL（仅统计 execution 开始后的记录），
  job watcher 将 `pi`/`node ... pi` provider 进程排除出 workload 自动收养。
- MonitorApp：模型选择器移除 Claude Code CLI（保留历史任务展示与追问），默认切至 `pi`；`pi` 模型目录新增 `DeepSeek V4.1 Flash`（`opencode-go/deepseek-v4.1-flash`），`agy` 默认切至 `Gemini 4 Carbon`，并修复切换目标主机时重置 `pi` 的问题。
- Supervisor 路由（`kernel/src/engine/supervisor/router.rs`）收敛至 2-CLI 策略：L0（`pi` · `opencode-go/deepseek-v4.1-flash`，5h 额度 <15% 切 `pi` Hydrogen）、L1（`pi` · `gemini-4-hydrogen`）与 L2（`pi` · `gemini-4-neon` high）统一优先走 `pi` CLI；L3 最高推理（`agy` · `gemini-4-carbon-high` 或 `gemini-pro-orchestrator`）保持走 `agy` CLI。

## 未发布 — 2026-12-08（引擎交互输入与只读自省）

- `claude` transcript 的 `AskUserQuestion`（及 `mcp__*__ask_user_question`
  等同类确认工具）归一化为 `tasks.pending_question` JSON，任务
  `stage=WAITING_INPUT`、`state` 仍为 `RUNNING`；idle watchdog 不再把等待
  人工的 turn 判为 `PROVIDER_STALLED`。SQLite 增量迁移新增
  `tasks.pending_question` 列（`ALTER TABLE`，不破坏既有库）。
- 新增 MCP `loop_send_input`（`task_ref`、`input`≤16 KiB、`approved=true`）：
  经 0600 文件 paste 进存活 pane 并回车，清除 `pending_question`，审计事件
  `provider.tmux.input_injected` 只记录字节数与 SHA-256。
- 新增只读 `loop_peek_pane`（`lines` 1..200，默认 60）：`capture-pane -p -S`
  抓取尾部、返回 `pane_current_command`，复用 Bearer/sk/赋值型 token 脱敏。
- 新增只读 `loop_engine_status`：host、并发上限、运行/排队计数、SQLite 文件
  大小、provider 可用性与最近活跃 workspace。
- `loop_get_events` 新增 `tail`（与 `after` 互斥）与 `compact`；`loop_wait_task`
  默认 `timeout_s=20`（上限 300）、新增 `wake_on_waiting_input`（默认 true）
  并返回 `wake_reason`/`last_event_kind`/`last_activity_summary`。

## 未发布 — 2026-12-06（方案 B 第二期：agy 原生 tmux）

- 新增只读 MCP 工具 `clinx_wait_task`：按 `poll_ms`（250..5000，默认 1500）
  只读轮询，阻塞到任务进入 `COMPLETED`/`FAILED`/`CANCELLED` 或
  `timeout_s`（1..600，默认 300）到期；返回 `clinx_get_task` 同构载荷并附加
  `timed_out`/`waited_ms`，未知 `task_ref` 立即返回 `TASK_NOT_FOUND`。
- `agy` 默认改为原生交互式 tmux PTY；显式 `execution_mode=stdio` 保留回滚。
  移除 `TMUX_EXECUTION_UNSUPPORTED_FOR_PROVIDER` 拦截。
- 新增 `kernel/src/engine/agy_hooks.rs`：增量解析 `CLINX_HOOK_SINK` 的
  `SessionStart`/`Stop`（camelCase，兼容 snake_case），`SessionStart` 写入
  `executions.provider_handle` 并校验 `cwd`/`workspacePaths`；`Stop` 从
  `transcript_full.jsonl` 提取最后一条非空 `PLANNER_RESPONSE.content`，
  不可读时回退 `capture-pane`（`source=screen`）。
- `agy` 启动参数使用会话级 `--settings` 预信任 workspace（不写全局配置）并加
  `--dangerously-skip-permissions`；`SessionStart` 在
  `CLINX_ENGINE_AGY_HOOK_GRACE_S`（默认 60 秒）内缺失时 fail-closed 为
  `AGY_HOOK_UNAVAILABLE`；workspace 不一致为 `AGY_WORKSPACE_MISMATCH`。
- `agy` 取消发送 `C-c`，宽限期后 `kill-pane` 标 `CANCELLED`；复用 idle
  watchdog、`pane_dead` 检测与 `pid`/`exit_code` 落库。
- `clx-*` 会话创建时设置 `mouse on`，修复本机 `mouse off` 默认下 `agy`
  滚轮无法滚动的问题；已用 pty 客户端实测 `mouse on` 时滚轮进入 copy-mode。
- `~/.gemini/config/hooks.json` 增加 `clinx-task`（`SessionStart` + `Stop`）
  条目：未设置 `CLINX_HOOK_SINK` 时完全 no-op，不影响现有 `orca-status`。

- tmux 原生执行第一期（方案 B）：
  - `clinx_submit_task` 新增 `execution_mode`（`tmux`/`stdio`）与 `tmux_tag`；
    `claude` 默认 tmux，`agy` 默认 stdio，`agy + tmux` 提交阶段 fail-closed。
  - SQLite `engine-2` 增量迁移：`tasks.tmux_session/tmux_tag/execution_mode`、
    `executions.execution_mode/tmux_session/tmux_pane` 与部分唯一索引，
    `Store::open` 在 IMMEDIATE 事务中按 `PRAGMA table_info` 补列。
  - 提交即预创建 `clx-*` 占位会话，`respawn-pane -k` 启动 `claude-go`，
    以 transcript `end_turn` 判定完成；新增 idle watchdog、pane 提前退出、
    取消（Escape + 宽限 + kill-pane）与 `clx-*` reaper。
  - MCP / Observer 投影新增 `execution_mode`、`tmux_session`、attach 命令与
    best-effort `tmux` 状态；新增 `engine_tmux` 测试套件。

## 未发布 — 2026-12-01

- 新增统一用户态单进程任务引擎 M0（`kernel/src/engine/`、`clinx-engine`）：
  - SQLite WAL 存储（`~/.local/share/clinx/engine.sqlite3`）持久化 tasks /
    executions / events（自增 `seq` 游标）；引擎为状态机唯一写者。
  - 并行调度：全局上限 4；同一 canonical workspace 互斥排队；批量启动按
    `i × 1500ms + rand(0..300ms)` 阶梯错峰；失败不自动重试；启动时恢复遗留
    RUNNING 为 FAILED。
  - 复用 `ClaudeStreamAdapter`（经 `claude-go`）与 `GeminiCliAdapter`（`agy`），
    适配器仍只产出证据，不写任务状态。
  - 任务接力：`tasks.parent_task_id` + 提交/启动时把父任务 `result_text` 以
    `[Upstream Task Context: …]` 注入 `effective_prompt`。
  - `clinx-mcp --stdio` 改为直连引擎库，提供 `clinx_submit_task` /
    `clinx_list_tasks` / `clinx_get_task` / `clinx_get_events` /
    `clinx_cancel_task`；移除 `CLINX_RUST_SOCKET` / authority 依赖。
  - Observer HTTP 复用 `observer_http`，默认端口 `18788`；投影兼容现有
    MonitorApp `/v1` 契约（游标 `16hex.seq`、QUEUED→DISPATCHING、只读边界），
    并为 `/v1/tasks/{ref}/activity` 与 `/v2/observations` 提供合法空页。
  - 旧 authority / centre / tunnel / mDNS 模块在 M0 继续编译但不可达，M1 再删除。
  - 测试：`engine_store` / `engine_mcp` / `engine_http` / `engine_scheduler`
    及 `clinx_claude_stream_fixture`，覆盖跨 workspace 并行、同 workspace 串行、
    事件落库与 HTTP 契约。

- M1 前置解耦（PR-1 / PR-2）：在物理删除旧模块前先切断引擎侧依赖。
  - 引擎与 Observer HTTP 改用本地 `Result` / `MAX_FRAME_BYTES`；
    `public_json` / `tool_result` 移入 `engine/model.rs` 与
    `engine/mcp_surface.rs`；`observer_http` 内联 `text` / `truth` /
    `compact` / `now`，不再引用旧 `provider` / `mcp` / `node_tls` /
    `read_projection` 定义（旧模块定义暂留，M1 再删）。
  - 源码审计门禁对齐：`clinx-engine` 列为 standalone 二进制；补录 M0 的
    16 个源文件并收敛 5 条依赖声明；新增 `ENGINE_LEGACY_DEPENDENCY_FORBIDDEN`
    反向门禁，防止引擎面重新依赖旧模块；`docs()` 增加
    `docs/ENGINE_UNIFIED_V1.md`。

- MonitorApp 适配单进程引擎：Observer 端点策略显式接受 `.ts.net`、`.local`、
  `.lan`、`.internal`、单标签主机名与 IP 字面量（非 443 端口仅对这些私有主机
  开放），并为 Tailnet + 18789 增加回归测试；退役的本地 node helper 缺失或返回
  `NODE_RESPONSE_UNAVAILABLE` 时显示中性的 “Not installed (Manual connection mode)”，
  不再渲染红色错误。

- 修复引擎在 systemd user 环境下找不到 provider 二进制（首个真实任务报
  `PROVIDER_BINARY_UNAVAILABLE`）：
  - `config.rs` 把 `claude`/`agy` 解析为绝对路径：优先环境变量，其次
    `~/.local/bin`、`PATH` 与所有 `~/.nvm/versions/node/*/bin`；
  - `providers.rs` 为子进程补全 `PATH`（`claude-go` 需要 nvm 里的 `claude`）；
  - `clinx-engine` 启动日志打印解析结果，并新增 `--check-providers`；
  - `systemd/clinx-engine.service` 显式设置 `PATH`。

## 未发布 — 2026-11-29

- P2 扩展：新增两个 provider adapter（均不接入 dispatch 路径）：
  - `GeminiCliAdapter`（`provider_adapter/gemini_cli.rs`）：headless
    stream-json 通道，按 P620 实测的 agy
    `--input-format/--output-format stream-json` 协议实现——`init`
    事件的 `conversation_id` 作为 opaque provider handle、`user` 输入行、
    `step_update`/`result` 事件流、`--conversation` 跨进程恢复（恢复后
    `init` 必须回报同一 id，否则拒绝）、interrupt 以终止子进程并把 EOF
    作为 cancel 证据。profile 的 `bin`/`resume_arg`/`model_arg` 可指向
    `agy` 或 `gemini`；gemini CLI 的 stream-json schema 未实测，标记为
    未 qualification。P620 live qualification 通过（agy 1.5.20：
    create/turn/resume 上下文回忆，`CLINX_CLI_STREAM_LIVE=agy` 门控）。
  - `GeminiDesktopAdapter`（`provider_adapter/desktop.rs`）：macOS 桌面
    GUI 通道原型——`open -a` 激活、`pbcopy`/`pbpaste` 剪贴板注入与保护、
    System Events 按键（焦点热键/粘贴/提交/Escape）。输出捕获未实现，
    `turn.observe`/`turn.exact_read` 显式 Unsupported；非 macOS 全部
    fail closed。GUI 注入路径 NOT_RUN（P620 为 Linux，无 macOS 验证）。
  - fixture：`clinx_stream_fixture`（excluded dev binary）模拟 agy
    stream-json 线协议；契约测试覆盖 handshake/turn/resume 代际围栏/
    in-flight 拒绝/interrupt cancel 证据/ERROR 终态。

## 未发布 — 2026-11-25

- 新增 `provider_adapter` 模块：provider-neutral 的 ProviderAdapter trait 与
  Capabilities/SessionRef/OperationContext/NormalizedEvent/Outcome 契约类型，
  语义继承自已 SUPERSEDED 的 ADR-004；附 scripted NDJSON fixture 与覆盖全部
  Outcome 类的契约测试。当前仅为契约与测试基建，不接入任何 dispatch 路径，
  不改变 Codex Provider 行为；多 Provider 设计提案见
  [MULTI_PROVIDER_ADAPTER_DESIGN_V1](docs/architecture/MULTI_PROVIDER_ADAPTER_DESIGN_V1.md)（PROPOSED）。
- P1 落地 `ClaudeCodeStreamJsonAdapter`（`provider_adapter/claude_stream.rs`）
  与通用 `NdjsonChild` stdio 传输（`provider_adapter/ndjson.rs`）：按实测
  wire 协议实现 handshake（`--version` 探测 + 能力声明）、`--session-id`
  客户端选定会话、`control_request initialize` 就绪证明、stream-json turn
  观察至 `result` 终态、`--resume` 断线恢复、interrupt 与 `can_use_tool`
  权限回调应答。P620 真实 CLI（`claude-deepseek`）live qualification 通过：
  create/turn/resume 上下文回忆/终态关联 Exact 全部验证；cancel 路径为
  协议实现、live 未覆盖。不接入任何 dispatch 路径，不改变 Codex Provider
  行为；live 测试仅在 `CLINX_CLAUDE_LIVE=1` 时运行并消耗真实额度。
- P2 落地两个新 adapter（均不接入 dispatch 路径）：
  - `AcpAdapter`（`provider_adapter/acp.rs`）：Agent Client Protocol v1
    stdio JSON-RPC，覆盖 `devin acp`/`agy acp`/`gemini --acp`；实现
    initialize/session-new/session-load/session-prompt/session-cancel、
    `session/update` 事件流、`session/request_permission` 策略应答、
    `authenticate`（`_meta` 扩展凭据）。`PermissionPolicy` 上移至契约层共用。
    agy live qualification 通过（create/turn/resume）；devin 握手与
    session 建立成功但 prompt 被服务端 permission_denied 拒绝（账号凭据
    问题，非协议问题）；gemini CLI 未安装、缺凭据，均未 qualification。
  - `DshSdkAdapter`（`provider_adapter/dsh_sdk.rs`）：DeepSeek Harness
    `dsh --profile sdk` stdio JSON-RPC（dsh-sdk-protocol）；实现
    initialize/session-prompt/session-resume/session-event 流、
    `turn/end` 终态证据、approval/request 应答。SDK 无 cancel 方法，
    interrupt 按协议以关闭 runtime 进程实现。P620 live qualification 通过
    （create/turn/turn.end completed/exact_turn/resume 新代际）。
  - ACP fixture agent 改为 Rust 实现
    （`kernel/src/bin/clinx_acp_fixture_agent.rs`，excluded dev binary），
    替代被源码策略禁止的 shell fixture。
  - live 测试：`CLINX_ACP_LIVE=devin|agy|gemini`、`CLINX_DSH_LIVE=1`，
    默认 cargo test 跳过。

## 未发布 — 2026-10-28

- Tunnel 增加显式低频 poll 恢复：快速预算耗尽后保持原锁，每300秒最多试启动一代，
  不复位快速额度；须真实 fresh poll 稳定推进后才恢复额度。进程重启不能绕过等待，
  身份/未知启动/退出不明及无poll错误证据仍HOLD；不重放Task。发布策略选择该模式，
  旧无参数CLI和身份编码保持兼容。源码/候选验证不等于已经部署或修复上游网络。

## 未发布 — 2026-10-27

- 修复 Monitor 把旧任务长期列为 Running 的原生状态采集缺口：在已验证 UID 的本地
  Codex socket 上精确读取 thread/cwd/latest turn，接收真实 completed/interrupted/failed
  修正过时 inProgress 索引。卸载聊天不再因无活跃 writer 丢失终态；不推导完成时间、
  不改写原生历史库、不执行新任务、不确认或释放 Authority lease。
- 精确终态恢复按一个完整 turn 分页，保留最近 100 个 turn 的查询范围；避免批量长历史
  超过 Provider 消息上限后一直停留 RECOVERY_REQUIRED/HELD。保留完整 checkpoint、容量、
  nonce/deadline、取消和幂等语义，不重发输入或直接释放 lease。

## 0.3.2 (295) — 发布候选 2026-10-26

- macOS Recorded updates 改为逐条懒布局，不再展开时同时布局全部长文和表格。
  Markdown 解析与重复快照去重在独立 UI actor 执行，复用当前页不变文本；
  以原 observation/turn/内容身份稳定展示行，轮询 receipt 更新不再重建相同正文。
  缓存随当前有界页收缩，不修改 Rust 历史、Codex 文本、状态或 ACK。

## 0.3.2 (294) — 发布候选 2026-10-26

- 新增精确撤销待处理 adoption 的 Authority/MCP 操作，保留原记录和事务回执；
  从工作队列移出并拒绝迟到的登记提交，不取消原生会话、不修改 Task/Execution/lease。
  已完成登记的请求不能通过此操作撤销。
- Monitor 直接映射 Codex TurnStatus，不再因采集过期把 Running 改为 Unknown 并移出 Active。
  更新延迟/连接中断另行标注并保留上次状态；Interrupted 不改写为 Cancelled，CLINX 账本不覆盖原生状态。
  原 Execution 生命周期单独保留，无进度时间证据不显示刚刚更新。
- Collector 优先排空有界 FIFO、按原 seq/ACK 恢复，采样按软预算分片并保留未采样 metadata；
  轮换实时与历史优先级，托管运行任务在 native 历史缺失时仍继续精确探测，不凭账本状态假定 LIVE。
  服务端增加 `liveness_reason`、`liveness_valid_until` 供观测质量诊断，均不作为任务状态。

## 0.3.2 (293) — 发布候选 2026-10-26

- 完整历史输入恢复从固定 5 页改为 1024 页及原 16 MiB 容量边界，覆盖超过 500 条记录的长任务；
  保留唯一输入、重复 cursor、nonce 和不重发语义。增加固定免密精确恢复入口。
- Collector 只让最新 turn 决定实时采样优先级；保留历史未完成记录，避免历史记录持续占据活跃队列。
- Monitor 的历史 RUNNING 在实时证据未确认时显示 UNKNOWN，与详情及 Active 筛选一致。
- 补充独立 Observer/user service 发布检查，并修复既有全仓 Rust 格式差异。

## 0.3.2 (292) — 发布候选 2026-10-26

- macOS Provider 使用 `getpeereid` 校验已连接 Unix socket 的真实对端 UID，支持 Codex
  的稳定 socket 符号链接；Linux 保留 `SO_PEERCRED`。错误 UID 在握手前拒绝，
  不以符号链接自身的文件类型代替对端身份。复用 nix 的安全 socket API，保留
  `forbid(unsafe_code)`，不放宽 mTLS/项目授权。
- Provider IO 按原绝对 deadline 使用非阻塞读写与 poll；Darwin 对端关闭后仍排空缓冲帧，
  不因重新设置 socket timeout 的 `EINVAL` 丢失已经收到的响应。未知发送仍不得重放。

## 0.3.2 (291) — 发布候选 2026-10-26

- 修复 Darwin 非阻塞 listener 的 accepted socket 继承行为：Node 和配对 TLS worker
  显式转回 blocking IO，再应用既有超时；保留认证、ACK 和任务状态语义。
- 增加 root 所有的 Rust `clinx-admin` 固定运维入口、摘要绑定的专用 sudoers 安装器；
  替换退役 Python staging 和免密 unit 编辑规则，校验发布目录及祖先权限。
  入口覆盖只读诊断、配对、已有共享范围授权、发布暂存/切换和原有策略 CAS 工具，
  不授予任意 Shell、SQL、服务或输出路径。规则安装、部署与真实设备验收分别记录。

## 0.3.2 (290) — 发布候选 2026-10-26

macOS 版本号从现装 `0.3.1 (289)` 前进到 `0.3.2 (290)`；P620 release 仍按内容哈希编号。
以下源码已进入本次候选；安装与生产验收须以当次部署回执为准。

- 增加受限 Rust 离线设备路由增配：精确身份/CAS、零活动执行、仅追加、原子审计回执；
  不改变公开 MCP、任务状态机或现有路由。见 [ADR-008](docs/architecture/ADR-008-additive-device-routes.md)。
- 修正 writer-lock 回归的临时目录前提：显式私有权限与 canonical 路径，
  在 CI 的 `umask 022` 下保持原有 writer 排他、子进程继承和关闭释放断言。
- 限制 CI 独立测试 fixture 并发，避免未优化 OPAQUE 计算争用共享 CPU；保留生产超时、
  原有并发测试和全部断言，资源实验与历史失败边界见[测试指南](docs/TESTING.md)。

- 修复 macOS Rust Helper 编译：以平台适配保持 socket FD/阻塞标志、时钟和设备号类型正确，
  新增六种 socket 模式回归；Linux 原有 socket/lease 语义保持。验证入口见
  [macOS 编译回归](docs/TESTING.md#macos-编译兼容回归)，不代表客户端安装或设备执行验收。

- 修复 Codex 显式模型选择：原生/Host/API 发送前读取目标 Provider 的有界模型清单，
  校验原生 ID 与各模型 effort，统一 `extra_high` → `xhigh`；禁止静默降级。
  失败回执保留脱敏 Provider 类别、底层码和阶段，发送未知继续精确读回原执行。
  契约及本次证据边界见 [模型选择](docs/CODEX_MODEL_SELECTION.md)。源码修复不代表部署。

- 以 `1340861e6e9956cdb21532031a542c0b86645178` 为核对基线，统一产品、架构、开发、
  契约、配置运维、测试与历史文档地图。修正 Python Owner 和 pytest 当前入口矛盾。
- AGENTS 强制 Rust 后端、Swift UI、零 Python 运行/构建/发布依赖和单一权威；新增 ADR-007。
- 在现有 Rust source audit 加入项目文档、源码归属、直接依赖及发布一致性检查，CI 调用相同入口。
- 不变更业务协议、数据库 schema、现有运行语义或生产部署；外部 Go Transport 兼容边界明确保留。

## 基线历史

本记录从上述基线开始，不补造历史 SemVer 或发布验收。Cargo package `0.1.0` 不是安装
release ID。历史 Rust 迁移、外部 Transport 重建及生产回执见[文档地图](docs/README.md)；
它们各自的日期、SHA、失败和未验证范围保留。具体版本/升级规则见[配置与运维](docs/OPERATIONS.md)。
