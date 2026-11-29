# 多 Provider 适配设计 V1（提案）

- **状态：** PROPOSED，待评审；未批准前不改动 CONTRACTS.md 或任何运行时代码。
- **日期：** 2026-11-25
- **关联：** [ADR-004 Provider Adapter Contract](./ADR-004-provider-adapter-contract.md)（已 SUPERSEDED，其契约概念仍作为本设计的语义来源）、[ADR-007 Rust 源码策略](./ADR-007-rust-source-policy.md)、[当前契约](../CONTRACTS.md)

## 1. 背景与目标

当前 CLINX 的 Provider 边界只覆盖 Codex：`kernel/src/provider.rs` 的 `trait Provider`
直接暴露 Codex app-server 的 JSON-RPC 方法（`thread/read`、`turn/start`、
`thread/turns/list`、`model/list` 等），通过既有 Unix socket 连接。
`provider_adapters/` 目录存在但为空；ADR-004 时代的 Python 实现已退役。

目标：在不改变 Task/Execution/Attempt/lease/Finalizer 权威边界的前提下，引入
provider-neutral 的 Provider Adapter 层，使 CLINX 可以把任务路由给多个 Agent 产品，
并保持身份、幂等、回执、取消和恢复语义不变。

### 1.1 本期范围（Linux CLI/headless）

**2026-11-25 环境实测更新：ACP（Agent Client Protocol，stdio 上的
JSON-RPC 2.0/NDJSON）是统一接入面。** 已在本机实测：

| 产品 | 接入形态 | 实测/文档证据 |
| --- | --- | --- |
| Codex（既有） | Native protocol adapter | app-server JSON-RPC over Unix socket（现有 `provider_client`） |
| Devin | **ACP stdio** | `devin acp` 实测：initialize 返回 `loadSession:true`、session list/close/delete、agentInfo `affogato 3000.14.30821` |
| Antigravity (agy) | **ACP stdio** | `agy acp` 实测：initialize 返回 `loadSession:true`、session resume/close/list、agentInfo `1.5.16`；另有 `-p --output-format stream-json` 备选 |
| Gemini | **ACP stdio** | `gemini --acp`（gemini-cli 官方 ACP 模式；本机未装，经 `npx @google/gemini-cli` 提供）；备选 `-p --output-format stream-json` |
| Claude Code | **SDK stream-json（已实测）** | `claude -p --input-format stream-json --output-format stream-json --verbose`（NDJSON JSON-RPC over stdio）。2026-11-25 在 P620 经 `claude-deepseek`（DeepSeek Anthropic 端点）实测：`system/init` 返回 cwd/真实 session_id/完整 tools 列表/MCP servers 状态/slash_commands；`assistant` 为完整 Anthropic message（thinking+signature、usage）；`system/thinking_tokens` 流式增量；`result` 终态；`--resume <session_id>` 恢复同会话（initialize 内 `resume` 字段无效，必须走 CLI flag）。`control_request`/`can_use_tool` 为权限回调通道。备选：ACP 经 `@agentclientprotocol/claude-agent-acp`（保真度低于原生协议） |
| DeepSeek Harness (dsh) | `DshSdkAdapter`（stdio JSON-RPC） | `dsh --profile sdk` 的 dsh-sdk-protocol：initialize/session-prompt/session-resume/session-event 流；比 Web Host `/api`+WS mux 简单且官方支持；本机 `dsh 0.2.2-rc.1` 已装 |

统一后架构修正（spike 后）：**每产品走其原生协议，不强求单一驱动**——

- `ClaudeCodeStreamJsonAdapter`：Claude Agent SDK wire protocol 直接用
  Rust 实现（NDJSON JSON-RPC），无 Node/Python 依赖，保真度最高
  （完整 message 对象、thinking、usage、MCP 状态、权限 control 通道）。
- `AcpAdapter`：覆盖 Devin/agy/Gemini——ACP 本身就是这三家宣告的
  原生编程接口（`devin acp`、`agy acp`、`gemini --acp`），initialize
  已实测；Claude 也可经 claude-agent-acp 走 ACP，但原生 stream-json
  信息量更大，故 Claude 走前者。
- `DshSdkAdapter`：`dsh --profile sdk` stdio JSON-RPC（P2 实现；原计划的 `/api`+WS mux 方案被更简单的官方 SDK 通道取代）。
- `GeminiCliAdapter`（2026-11-29 增补）：headless `--input-format/--output-format stream-json` 通道，agy wire 已实测并 live qualification 通过。部署环境只有 `agy` CLI（个人订阅统一走 Antigravity），无 `gemini` CLI；profile 的 `bin`/`resume_arg`/`model_arg` 保留通用性但 gemini 分支未验证、不列入 qualification。另有 `GeminiDesktopAdapter` macOS GUI 通道原型（仅输入注入、输出捕获未实现，非 macOS fail closed）。
- `CodexNativeAdapter`：现有 app-server client（P3）。

会话连续性按协议区分：ACP 用 `session/load`；Claude stream-json 用
spawn 参数 `--resume <session_id>`（实测 initialize 内 resume 字段
不生效）；两者都映射为 opaque provider handle + 新 connection
generation，不新建 CLINX 会话。

### 1.2 明确不在本期

- macOS 桌面应用支持：ChatGPT Desktop、Claude Desktop、Gemini Desktop、
  Devin Desktop、DeepSeek Harness desktop。它们是第二阶段，届时单独出 ADR
  （UI 自动化或原生集成，稳定性与工程量风险远高于 CLI）。
- 不持有任何 Provider 的凭据；各 CLI 使用自身登录态/keyring。
- 不新增 Task writer、第二状态权威或 fallback。
- 语言例外：除上表 Claude Agent SDK（用户已批准，Rust 优先）外，不引入
  Python 或其他非 Rust 实现；确需新增例外须再次取得用户明确批准并记录范围。

## 2. 设计

### 2.1 分层

```
MCP / Node / Transport（现有，不变）
        │  现有 Provider 请求面（thread/turn/model 语义）
        ▼
ProviderAdapter（新，provider-neutral trait，Rust）
        │
        ├─ CodexNativeAdapter ─── 包装现有 Codex app-server client
        ├─ ClaudeCodeStreamJsonAdapter ── Claude Agent SDK wire protocol（Rust 原生）
        ├─ AcpAdapter ──────────── ACP stdio JSON-RPC（devin/agy/gemini 薄 profile）
        ├─ DshSdkAdapter ────────── dsh --profile sdk stdio JSON-RPC
        └─ （fixture：scripted NDJSON，已完成）
```

`ProviderAdapter` trait 语义移植自 ADR-004 的 `ProviderAdapter` 契约：

- `Capabilities`：每项能力为 `supported` / `unsupported` / `unknown`，
  带证据来源与 provider 版本；缺失查询返回 `unknown`，不静默回退。
- `ProviderSessionRef`：CLINX session id + provider id + opaque provider
  handle + connection generation。handle 是连续性数据，不是授权凭据。
- `OperationContext`：精确 `execution_id` / `attempt_id` / session /
  operation id / generation；不以 latest result、时间戳或 transcript 推断归属。
- `NormalizedEvent`：adapter receipt id、provider source、generation、
  event kind、exact/unknown/mismatch/stale 关联、cursor、terminal/cancel
  观察、有界 error/evidence、duplicate 标记。
- `Outcome`：`accepted` / `observed` / `unsupported` / `protocol_error` /
  `transport_loss` / `timeout` / `cancel_requested` / `cancel_confirmed` /
  `correlation_failure` / `side_effect_outcome_unknown` / `unknown_outcome`
  保持区分。

Adapter 只产出证据，不能写 Task/Execution 终态、释放 lease、改 runtime-control
或 Linear——这与 ADR-004 的边界一致。

### 2.2 Adapter 家族（spike 后修正：每产品原生协议）

**ClaudeCodeStreamJsonAdapter（首选，已实测）**：

- spawn `claude -p --input-format stream-json --output-format stream-json
  --verbose`（P620 实际入口为 `claude-deepseek`/`claude-go` 包装，注入
  `ANTHROPIC_BASE_URL`/`ANTHROPIC_AUTH_TOKEN`）；stdin/stdout NDJSON。
- 握手：发 `control_request{initialize}` → 收 `control_response` +
  `system/init`（含真实 session_id、tools、mcp_servers、model、
  permissionMode、slash_commands）。
- create：`session/new` 等价物 = 新进程 + initialize；provider_handle
  = init 返回的 session_id。
- resume：spawn 加 `--resume <session_id>`（实测有效；initialize 内
  `resume` 字段无效）。
- start_turn：stdin 写 `{"type":"user","message":{...},"session_id":...}`。
- observe：stdout 的 `assistant`/`user`/`system/*`/`result` 消息流 →
  NormalizedEvent；`result` 为 turn 终态证据。
- interrupt：stdin 写 control/interrupt 或 SIGTERM + 等 `result`
  终态；`can_use_tool` 等 control_request 反向回调映射 CLINX 权限。
- 模型/effort：initialize options 或 spawn env（`ANTHROPIC_MODEL` 等），
  按 init 返回的 model 字段做 exact 校验。

**AcpAdapter（devin/agy/gemini）**：

- spawn `<cli> acp`（或等价入口）子进程，stdin/stdout 走 ACP
  JSON-RPC 2.0/NDJSON；绝对 deadline + 非阻塞 IO（复用
  `native_transport` 的 poll 模式）。
- 每产品只声明：启动 argv、advertised capabilities、模型/effort 参数、
  权限模式、认证状态探测。会话语义全部由 ACP 方法承载：
  `session/new`→create、`session/load`→resume（新 generation + 同一
  opaque session id）、`session/prompt`→start_turn、`session/update`
  通知→observe、`session/cancel`→interrupt、`session/close`→close。
- `session/request_permission` 反向请求映射到 CLINX 权限策略；
  `fs/read_text_file`/`fs/write_text_file`/`terminal/*` 按 client
  capabilities 声明支持或显式拒绝，不静默代理。
- 模型选择走 ACP `session/set_model`（unstable 能力，按
  `agentCapabilities` 声明）；不支持时 Capabilities 标 `unknown`。
- dsh 由 `DshSdkAdapter` 实现（stdio JSON-RPC，复用 `NdjsonChild`），不复用
  ACP 驱动。

### 2.3 失败与恢复语义（继承 ADR-004，Rust 化）

| 情形 | 结果 | 重试规则 |
| --- | --- | --- |
| send 在到达 transport 前失败 | `transport_loss` | 调用方可显式新决策 |
| 已发出但响应丢失 | `side_effect_outcome_unknown`，隔离该连接 | 禁止自动重发；需恢复证据 |
| 协议/JSON 畸形 | `protocol_error` | 不声称 provider 端 exactly-once |
| 观察 deadline | `timeout` | 不等于 provider 停止或执行终态 |
| interrupt 响应到达 | `cancel_requested` | 必须观察到精确终态事件才算 `cancel_confirmed` |
| 过期/错配/旧 generation 事件 | 非权威证据 | 不能推进其他 operation |

CLI 特有补充：子进程退出码非零 + 无终态事件 = `unknown_outcome`；
SIGTERM 后必须等 stream 里的 terminal 事件或进程退出回执，不能仅凭信号
确认取消。

### 2.4 模块落点（提案，待评审）

```
kernel/src/provider_adapter/
    mod.rs → provider_adapter.rs   # trait ProviderAdapter, Capabilities,
                      # SessionRef, OperationContext, NormalizedEvent, Outcome
    fixture.rs       # scripted fixture（已完成）
    claude_stream.rs # Claude Agent SDK stream-json 驱动（P1）
    acp/             # ACP stdio JSON-RPC 驱动（devin/agy/gemini）
        mod.rs       # AcpAdapter：initialize/session/*/cancel/close
        profiles.rs  # 各产品启动 argv 与能力声明
    dsh_sdk.rs       # dsh --profile sdk stdio JSON-RPC（已实现）
    gemini_cli.rs    # headless stream-json CLI（agy 实测；gemini 未验证）
    desktop.rs       # macOS GUI 通道原型（仅输入注入，输出捕获未实现）
    codex_native.rs  # 包装现有 app-server client（P3）
```

- 新增模块必须按 AGENTS.md 更新 `architecture/source-policy.json`。
- CLI 适配器是 evidence source，不写任何持久状态；恢复语义由现有
  Authority/Execution 层承担。

## 3. 分阶段计划

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| P0 | ✅ 已完成（2026-11-25）：`kernel/src/provider_adapter.rs` trait + 契约类型、`provider_adapter/fixture.rs` scripted NDJSON fixture、`kernel/tests/provider_adapter.rs` 覆盖全部 Outcome | `cargo test --test provider_adapter` 11 项通过；`clinx-source-audit --check-project` PASS |
| P1 | ✅ 已完成（2026-11-25）：`ClaudeCodeStreamJsonAdapter`（`provider_adapter/claude_stream.rs`）+ 通用 `NdjsonChild`（`provider_adapter/ndjson.rs`）；`claude-deepseek` live qualification 通过（create/turn/resume 上下文回忆/Exact 关联；cancel 为协议实现、live 未覆盖） | 真实 CLI qualification 证据 |
| P2 | ✅ 已完成（2026-11-25）：`AcpAdapter`（devin/agy/gemini 共用）+ `DshSdkAdapter`（`dsh --profile sdk` stdio JSON-RPC，非 Web Host 方案）。agy 与 dsh live qualification 通过；devin 握手/session 成功但 prompt 被服务端 permission_denied（账号凭据，待 `devin auth login`）；gemini 未安装缺凭据 | 每产品同等 qualification 证据 |
| P3 | Codex 迁移到 NativeProtocolAdapter（行为不变回归）；agy 放最后 | 现有 provider 测试全绿 |
| P4 | macOS 桌面应用（单独 ADR） | 另行立项 |

## 4. 待确认问题

1. ~~**dsh Linux 接口**~~：已确认并升级。除 Web Host `/api`+WS mux 与
   `dsh --profile headless` 外，发现官方 `dsh --profile sdk` stdio
   JSON-RPC 通道（dsh-sdk-protocol），P2 采用该更简单路径；
   实施时需精读 `packages/api/gateway` 与 `packages/client/connection`
   确认方法清单与认证握手。
2. **Gemini CLI 会话恢复**：`--resume`/session id 参数的确切形态。
3. **模型/effort 目录**：各 CLI 是否提供机器可读的模型列表；否则能力
   声明采用何种显式配置格式。
4. **桌面阶段形态**：macOS 桌面 app 走 UI 自动化还是各家是否有本地
   socket/IPC（类似 Codex daemon 的 `/tmp/codex-daemon-*` 模式）。
5. **命名**：`ProviderAdapter` trait 与现有 `trait Provider` 的关系——
   是替换、并存还是 Provider 退化为 Codex 专用实现。

## 5. 非目标重申

不新增持久队列、daemon、第二状态权威、Python 依赖、跨进程 exactly-once
声明；adapter 产出仅为 evidence；真实 Provider qualification 与 canonical
runtime 授权分开记录。
