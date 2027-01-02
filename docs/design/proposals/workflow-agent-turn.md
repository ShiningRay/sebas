# workflow agent.turn 回合原语：触发唤起目标 Agent 的完整 LLM 对话回合（Proposal）

> 状态：**accepted**（2026-12-26 定稿）；实现进度以 M13.2 期子卡 #1273 为准。
> Tracking：[Proposal #1246](https://github.com/ShiningRay/sebas/issues/1246)；期子卡 [#1273](https://github.com/ShiningRay/sebas/issues/1273)。
> 工作包：WP1 [#1274](https://github.com/ShiningRay/sebas/issues/1274)、WP2 [#1275](https://github.com/ShiningRay/sebas/issues/1275)、WP3 [#1276](https://github.com/ShiningRay/sebas/issues/1276)、
WP4 [#1277](https://github.com/ShiningRay/sebas/issues/1277)、WP5 [#1278](https://github.com/ShiningRay/sebas/issues/1278)。
> 裁决：[accepted-design 与 Q1–Q6](https://github.com/ShiningRay/sebas/issues/1246#issuecomment-8082457389)｜[改排 M13（M13.2）补充裁决](https://github.com/ShiningRay/sebas/issues/1246#issuecomment-8082489371)｜[Triager 研判](https://github.com/ShiningRay/sebas/issues/1246#issuecomment-8076473000)。
> 关联：[编排 spec](../spec/07-orchestration.md)、[会话与记忆](../spec/06-session-memory.md)、[工作流执行身份](workflow-exec-agent.md)（#689）、[终态封口契约](compaction-run-terminal-seal.md)（#985）、
[运行回执契约](workflow-report-channel.md)（#948）、[广播通知契约](agent-broadcast-notices.md)（#1035）。
> WBS：[m13-workflow-agent-turn.md](../plan/wbs/m13-workflow-agent-turn.md)。
> 修订记录：2026-12-26 初稿。Maintainer 先裁「通过1246排M12」，随后改裁「改到m13」：归宿由 M12.11 改为 M13.2（M13.1 已被 #1254 占用），Q1–Q6 裁决口径不变。

## 1. 背景与事实边界

本契约只写代码与配置事实。源码引用一律用文件路径 + 类/方法名与文档 `§节号`，不写行号锚。基线：定稿时 `origin/main`（含 M13.1 #1279）。

### 1.1 现状链路

- **Engine 只跑工具流水线**：`src/orchestration/triggers/triggers.cr` 的 `TriggerManager#cron_loop` 到点调 `Engine#start`；
`src/orchestration/engine.cr` 的 `Engine#execute_phases` 除 `fork`/`join` 外逐个动作经 `execute_workflow_tool` 调 `@executor.run`（非 `mcp.` 动作直接用全局 `@executor`）。
- **DSL 白名单无 LLM 动作**：`src/orchestration/dsl/dsl.cr` 的 `Validator::KNOWN_TOOLS` 只有 `message.send`、`memory.search`、`memory.save`、`session.read`、`fork`、`join`；`validate_actions` 另放行 `plugin.*` 与合法 `mcp.<server>.<tool>`。
- **`workflow.agent` 不是触发 LLM**：`ctx_session_for` 经 `RunSession.for` 派生归属会话并供 `workflow_session` 调用；`agent` 字段决定会话 agent 段与授权上下文，不会让 Agent 跑对话 turn。

### 1.2 本机实机证据（2026-12-25）

本机 `data_dir` 下 `workflows/cron-echo.yaml` 只声明一个 `tool: memory.save` 动作（`key: cron-echo`）。
11:00 UTC 触发后日志依次为 `cron fired`、`tool memory.save`（`ctx=agent:main:engine:orchestration`）、`run-end compaction evaluated … result=empty_segment`。

只读查 `data/sebas.db`：run `run:cron-echo:cron:cron-echo:1798196400000` 的 `tasks.status=done`、`result` 记 `actions: 1`；ledger 仅 `run.start` → `action.start(memory.save)` → `action.done` → `run.done` 四条；
`agent:main:engine:orchestration` 的 `transcripts` 行数为 0。

`empty_segment` 来自 `src/sessions/compaction/run_terminal_sealer.cr` 的 `RunTerminalSealer`：open 段查无原文行时按契约跳过。纯工具 run 不写会话 transcript，`MemorySaveTool` 只写记忆索引。

### 1.3 既有原语为什么补不上

- **`fork` 不是对话回合**：`src/orchestration/fork/executor.cr` 的成员执行只做一次 `provider.complete(messages)`，无 ReAct 工具循环；会话键是独立 `fork_child` 会话而非 run 归属会话；
`src/platform/cli/gateway.cr` 的 `fork_factory` 按 `snapshot.default_agent_id`（solo 唯一 agent、非 solo 为 main）取 provider，不随 `workflow.agent` 变化。
结果由 `JoinWriter` 以 `join.report` 写入父会话，后续 `message.send` 取不到（`Engine#action_args` 只对 `idempotency_key` 展开 `${trigger.event_id}`，`args` 不做通用插值）。
- **`process_message` 不能复用做内部回合**：`src/platform/cli/gateway.cr` 的 `Gateway#process_message` 对内容先跑 `handle_command_message`（prompt 若以 `/new`、`/stop` 开头会被斜杠命令吞掉），
随后无条件按 `message.channel_type/account_id/peer` 发 `message.send`。
- **`agent_turn` 本体已就绪但私有**：`src/platform/cli/gateway_turn.cr` 的私有 `Gateway#agent_turn` 驱动 `src/agents/runtime.cr` 的 `AgentRuntime` ReAct 循环（上限 `MAX_TOOL_ROUNDS` 8 轮），用 `build_tool_face` 按目标 agent `tools.allow` 组装工具面，经 `turn_history` 与 `token_trigger_messages`（`src/platform/cli/gateway_topic.cr`）组装「最近 N 段摘要 + open 段原文」。
它只是 `Gateway` 的 `private` 方法，Engine 无法直接调。
- **`TurnRegistry` 不做互斥**：`src/sessions/scheduling/steer.cr` 的 `TurnRegistry#register` 只递增 generation 并覆盖 `@leases[session_key]`，并发在同一会话直接跑两个 `agent_turn` 会互相覆盖 lease、交错写 transcript。
- **并发 run 共享会话会破坏 M11.7 段边界**：`RunTerminalSealer` 取调用时 open 段全部行封口；若 run A 未结束时 run B 也在同一段写 prompt，A 的终态封口会把 B 的在途内容一起封掉。
- **Pool 持位等待风险**：`src/platform/cli/gateway.cr` 的 `build_pool` 为 `Agents::Pool.new(8, 16)`；
`src/platform/cli/gateway_hooks.cr` 的 `run_hooks_batch` 在显式 `workflow.batch` 分支里占着 Pool worker 轮询等 Engine run 终态（最长 30 分钟）。
若 `agent.turn` 也走 admission 等 Pool worker 跑，8 个并发 hook 批次即可占满 8 槽互等死锁。本契约因此选执行车道 B，不占 Pool。
- **`report` 闭集与未知键行为**：`src/orchestration/report_delivery.cr` 的 `ReportDelivery.render` 现有 7 个键，未知 `${...}` 键因 `values[match[1]]? || whole` 原样保留字面量；`on` 已支持 `done`。
- **`/hooks/wake` 现状**：`src/admin/http/server.cr` 的 `handle_hook_route` 只按 hook 名分发到同名 workflow，无唤醒 agent 的专用逻辑；spec §7.6 把它写成示例属历史措辞，回写时澄清。

## 2. 目标与非目标

### 2.1 目标

- workflow 声明 `tool: agent.turn` 即可显式触发目标 Agent 的生产 `agent_turn` ReAct 循环，覆盖 cron / webhook / event / account 四类触发与 `workflows.run`、崩溃恢复与 `runs.replay`。
- 回合写入归属会话的 `user` 与 `agent` transcript；下一次 run 的 `turn_history` 能读到此前 run 封口的段摘要；M11.7 run 终态封口对含 `agent.turn` 的 run 不再恒报 `empty_segment`。
- 终答默认留在内部会话不外发；配置 `report`（`on` 含 `done`）时可用 `${run.reply}` 投递到渠道。
- 不含 `agent.turn` 的纯工具 workflow 在解析、校验、会话派生、执行路径、memo 与封口上零变化。

### 2.2 非目标

- `session_mode` 参数与跨 run 会话模式切换（v1 键闭集只有 `prompt`）；`action_args` 跨动作 `${...}` 结果插值或任意 `${trigger.*}` 注入 prompt。
- `batch_id` / webhook / event 正文自动拼入 prompt（后续增强再做 `<untrusted_trigger_input>` 包裹）。
- `run_hooks_batch` 存量 Pool 占位轮询逻辑改造（另案跟踪；本案车道 B 不依赖 Pool 故不形成死锁环）。
- 复活 #187 移除的跨 agent `subagent.ask` RPC；不改变 `fork`/`join` 既有语义；动作级 `model` / `thinking` / `effort` 覆盖参数（归 Proposal #1244 裁决）。
- 新增管理命令、改动命令 manifest 基线、改动 `sessions.kind` 或 admin `KINDS` 枚举；`sebas-web` 前端代码改动。

## 3. 裁决记录

Maintainer 2026-12-26 先指令「通过1246排M12」落 `accepted-design`，随后补充指令「改到m13」把归宿改为 M13.2（链接见文首）。

| 项 | 定稿口径 | 取值来源说明 |
|---|---|---|
| Q1 入口 | A：DSL 动作 `agent.turn` 进 `KNOWN_TOOLS` | 采纳研判建议，未经 Maintainer 逐项指定 |
| Q2 会话粒度 | A：含 `agent.turn` 的 workflow 按 workflow 派生专属归属会话键；显式 `ctx_session` 以本次实际值为准 | 采纳研判建议，未经逐项指定 |
| Q2 执行车道 | B：Gateway keyed 串行执行器 + run 级临界区（含终态封口），不走 admission 批次、不占 `Agents::Pool` | 采纳研判建议，未经逐项指定 |
| Q2 存量附带项 | `run_hooks_batch` 存量 Pool 轮询不改，列非目标 | 按不扩范围默认收敛，已在裁决评论公开说明 |
| Q3 投递 | A：复用 `report` 块，扩第 8 个模板变量 `${run.reply}` | 采纳研判建议，未经逐项指定 |
| Q4 重放恢复 | 缺省 `effectful` 不自动重放；显式 `replay: safe` 按 turn task 终态与 transcript 标记判重 | 按提案/研判默认建议 |
| Q5 prompt 输入 | v1 只承诺 `args.prompt` 静态字符串，不做触发正文自动拼接 | 按提案/研判默认建议 |
| Q6 权限边界 | 工具面走 `build_tool_face` 的 `tools.allow`；agent 配置缺失/装配失败/runner 未接线 fail-closed，不回退 `main` | 按提案/研判默认建议（含 §6.2 事实订正） |

研判与复核带来的四处口径修正（只修事实描述，不改上述结论）：

1. `fork_factory` 取的是 `snapshot.default_agent_id` 而非字符串写死 `"main"`，但同样不用 `workflow.agent`，§1.3 的排除理由不变。
2. 契约引用源码一律写文件路径、方法名与 `§节号`，不写 `file:line`。
3. `Gateway#agent_turn` 不追加最终 `agent` 终答行（`AgentRuntime` 只写工具轮 `tool` 行），`user` prompt 行与 `agent` 终答行均由调用方（本案 Gateway 回合执行器）写入，与协作链路一致。
4. `Gateway#agent_turn` 保持 `private`，由 Gateway 内部模块方法调用；Engine 只依赖注入的 `Proc` 与本模块纯值对象。

## 4. DSL 动作与归属会话派生（WP1）

### 4.1 白名单与参数闭集

- `src/orchestration/dsl/dsl.cr` 的 `Validator::KNOWN_TOOLS` 增加 `"agent.turn"`。
- `validate_actions` 对 `action.tool == "agent.turn"` 增加专属校验（错误前缀沿用 `workflow.<id>.actions[<action_id>]` tag）：
  - 将 `action.args`（Parser 产出的 JSON 字符串）经 `JSON.parse` 解析，`as_h?` 必须为 Hash；非对象报错。键闭集仅 `prompt`：任何其他键报 `args.<key>: unknown key`。
  - `prompt` 必须存在、`as_s?` 非 nil、`strip` 后非空、UTF-8 `bytesize <= 16384`；否则报明确参数错误（缺 `prompt` / 类型非字符串 / 为空 / 超长分别给可读原因）。
  - `action.approval_mode` 非空报错：`agent.turn` 不支持动作级 approval 配置（回合内工具审批由 `AgentRuntime` 与目标 agent 配置承担）。
  - `action.idempotency_key` 非空报错：`agent.turn` 使用 run/action 派生幂等，不支持自定义幂等键。
  - `action.replay` 沿用既有 `""`、`"safe"`、`"effectful"` 闭集校验。

### 4.2 回合归属会话单点派生

`src/orchestration/run_session.cr` 的 `RunSession` 增私有辅助方法 `session_key_for(workflow, owner)`：当 `workflow.actions` 中存在 `action.tool == "agent.turn"` 时返回 `"agent:#{owner}:engine:workflow:#{workflow.id}"`，
否则返回 `"agent:#{owner}:engine:orchestration"`。

两个公开重载 `RunSession.for(workflow, default_agent : String = DEFAULT_AGENT)` 与 `RunSession.for(workflow, config : Config)` 都改为先取既有 `agent_id(workflow, …)` 再调 `session_key_for`，
保留 solo 强制唯一 agent 与 `DEFAULT_AGENT` 常量语义，不硬编码 `"main"`。

由此自动贯通且签名不变：`Engine#ctx_session_for` → `RunSession.for`；
`Engine#workflow_session` → `RunSession.lock_owner(explicit || ctx_session_for(workflow), config)`（solo 下替换 `parts[1]` 为 solo agent、保留 `:engine:workflow:<wf_id>` 后缀）；
`Engine#start` 与 `Engine#replay` 均已调 `workflow_session`。WP2 将测试入口 `Engine#run_sync` 的 session 计算也对齐为 `workflow_session(workflow, ctx_session)`。

显式传入 `ctx_session`（如 webhook hook 键 `agent:<owner>:hooks:webhook:<name>`）时，`workflow_session` 沿用显式值并套 `lock_owner`；
回合写入、串行锁键与终态封口会话全部等于本次执行实际 `session`（与 #985「内存值透传」口径一致）。新派生键为五段：`agent` / `<owner>` / `engine` / `workflow` / `<wf_id>`。

### 4.3 M11.7 适用判定自动对齐

`src/orchestration/run_end_compaction.cr` 的 `RunEndCompaction.internal_session?` 实现为 `ctx_session == RunSession.for(...)` 或 `HOOK_SESSION_KEY.matches?(ctx_session)`。
因 §4.2 改的是 `RunSession.for` 单点，`internal_session?` 与 `RunEndCompaction.applicable?` **无需改代码即可对新派生键返回 true**，对 hook 显式 `ctx_session` 也照旧返回 true。

WP1 在 `compaction_run_end_spec.cr` 与 `run_end_registration_spec.cr` 加回归断言：新派生键 `applicable?` 为 true、`register_run_session` 以 `RunEndCompaction.agent_id(workflow, config)` touch `kind="user"`、终态封口针对本次 `session`；
`compaction.seal_on_run_end: false` 或 agent compaction `enabled: false` 时仍按 M11.7 原规则不登记/不封口（`agent.turn` 本身照常执行写 transcript）。

### 4.4 落地注记（WP1 #1274）

WP1 已按 §4.1–§4.3 落地：`src/orchestration/dsl/dsl.cr` 的 `Validator::KNOWN_TOOLS` 增 `agent.turn`，`validate_actions` 经 `validate_agent_turn` 校验 `args` 闭集（仅 `prompt`，非空字符串且 UTF-8 字节 ≤ 16384）并拒绝动作级 `approval` 与自定义 `idempotency_key`；
`src/orchestration/run_session.cr` 两个 `RunSession.for` 重载共用私有 `session_key_for(workflow, owner)`，含 `agent.turn` 的 workflow 派生 `agent:<owner>:engine:workflow:<wf_id>`，纯工具 workflow 保持 `agent:<owner>:engine:orchestration` 不变；`src/orchestration/run_end_compaction.cr` 零改动，`applicable?` 经 `RunSession.for` 自动覆盖新键。
正反例与回归落在 `spec/orchestration/{dsl_spec,engine_ctx_session_spec,compaction_run_end_spec,run_end_registration_spec}.cr`（契约 §9 E1–E4）。
本包落地前运行期执行体尚未接入：`agent.turn` 在 Engine 通用执行器查无此工具时 run 以失败收口（执行分支归 WP2 #1275）。

## 5. Engine 编排执行、临界区与重放（WP2）

### 5.1 注入接口与纯值对象

在 `src/orchestration/engine.cr`（或同目录新文件并由 Engine require）定义纯值对象，不引用 `Providers` 或 `Gateway` 类型：

- `AgentTurnRequest`：`run_id : String`、`action_id : String`、`agent_id : String`、`prompt : String`、`ctx_session : String`、`trigger_event_id : String`、`deadline_at : Time?`。
- `AgentTurnResult`：`ok : Bool`、`reply : String`、`turn_task_id : String`、`code : String? = nil`、`error : String? = nil`、`category : Tools::ErrorCategory? = nil`。

`Engine` 增两个可选注入属性（缺省 nil，与 `on_action_failed` 注入惯例一致）：`property agent_turn_runner : Proc(AgentTurnRequest, AgentTurnResult)? = nil` 与 `property agent_turn_session_lock : Proc(String, Proc(Nil), Nil)? = nil`。

### 5.2 run 级临界区与执行分支

- 触发条件：仅当 `workflow.actions.any? { |a| a.tool == "agent.turn" }` 时走加锁路径；纯工具 workflow 不检查注入属性、不取锁、原路径与返回值零变化。
- 锁覆盖范围：用 `agent_turn_session_lock` 包裹整个 run 执行块——从逐动作循环前开始，到 `execute_phases` 正常/失败/取消返回、以及所有终态回调（`emit_run_terminal` 内的 `on_run_terminal` 回执评估与 `on_run_terminal_seal` 封口）执行完毕后才释放。
覆盖入口：`spawn_run`（`start`）、`run_sync`、`resume_interrupted`。锁实现内部 `ensure` 释放。
`action_failed` 与 `stop_cancelled_run` 内部已调 `emit_run_terminal`，因此锁只在外层取一次，内部不得再取同键锁（`Mutex` 非重入）。
- 未接线 fail-closed：`agent_turn_runner` 或 `agent_turn_session_lock` 为 nil 时，`agent.turn` 返回 `code = "agent_turn_unwired"`、`category = Permanent`，走 `action_failed` 标 run `failed`（不静默完成）。
- 动作分流：`execute_phases` 把 `"agent.turn"` 加入编排特判（与 `"fork"`/`"join"` 同级），不进 `execute_workflow_tool` 或 `@executor.run`：
  - prompt 直接取 `JSON.parse(action.args)["prompt"].as_s`（不调 `action_args`）；
  - `agent_id` 取本次实际 `session.split(":")[1]? || "main"`（与会话键 agent 段一致，兼容 solo 与 hook 显式会话）；
  - `trigger_event_id` 传当前 `idempotency_scope`；`deadline_at` 取 `Time.utc + (workflow.recovery.try(&.deadline_seconds) || 1800).seconds`。

### 5.3 memo、reply 持久化与重放/恢复

- 动作开始前：保留既有 `action_memo_key = "action:#{run_id}:#{action.id}"` 的 completed / failed 判定与 `memo_insert?(…, "running")` 原子认领；
认领失败且 `RunRecovery.replayable?(action.replay)` 为 false 时按既有 `action_claim_lost` 路径标 `outcome_unknown`。
- runner 返回 `ok = true`：
  1. 先 `@store.memo_replace("run_reply:#{run_id}", result.reply)`（专用键存纯文本 reply、`memo_replace` 可覆盖，同 run 多个 `agent.turn` 取最后一个成功终答；不加 `done:` 前缀）；
  2. 再按既有顺序写动作 memo（`done:` 前 120 字符截断不变）、`@store.checkpoint(run_id, index + 1)`、ledger `action.done`。
  若 reply memo 写失败抛异常，不让 run 静默越过该 phase（按失败/未 checkpoint 语义收口）。
- runner 返回 `ok = false`：`code == "run_cancelled"` → 走既有 `stop_cancelled_run`（run `stopped`）；
其余失败（含 `agent_turn_unwired`、`agent_turn_timeout`、`unknown_agent`、`agent_turn_unavailable`、`agent_turn_failed`）→ 构造 `Tools::ToolResult.fail`（透传 `error`/`code`/`category`，无 category 不猜分类）走既有 `action_failed`。
- 恢复与 `replay`：`replay` 为 `""` 或 `"effectful"` 时保持 `RunRecovery.replayable?` 原判定，中断在 `running` 的动作不自动重放（判 `outcome_unknown`）；
显式 `replay: safe` 的恢复续跑允许进入分支，防重由 §6.3 的 `turn` task 终态复用与 transcript 标记判重承担。
`Engine#replay` 用新 run id `<orig>:replay:<n>` 从头重跑（新 run memo 天然为空），其人工重放前置审批仍由 `RunReplayWriter` 既有规则负责。

### 5.4 超时与取消

`agent.turn` 不设动作级超时参数，统一取 `recovery.deadline_seconds`（缺省 1800 秒）。到达 `deadline_at` 或 run 取消标记时，Gateway runner 触发协作式停止（§6.4），按来源返回 `run_cancelled` 或 `agent_turn_timeout`；
在途工具不硬杀，遵循 `AgentRuntime` 轮边界停止。

## 6. Gateway 回合执行器与权限边界（WP3）

### 6.1 新模块与装配

- 新文件 `src/platform/cli/gateway_agent_turn_runs.cr` 定义 module `GatewayAgentTurnRuns`，在 Gateway 侧 include（include 放 `gateway_dispatch.cr` 或 `gateway.cr` 同类声明处，保持所在文件物理/等效屏幕行 ≤ 400）。
- 在 Gateway 装配 `Engine`（与 `fork_factory` 注入同处附近）注入两个闭包：`agent_turn_session_lock`（本模块 keyed 锁执行器）与 `agent_turn_runner`（调本模块回合方法，直接调私有 `agent_turn`）。
- keyed 锁实现：外层 `Mutex` + `Hash(String, Mutex)`，按 `ctx_session` 原字符串取/建 `Mutex`，在 `begin … ensure release` 中执行传入 block。同一 run 只在外层取一次该键锁，runner 内不再取同键锁。
Hash 条目复用不删除（单锁对象几十字节，随会话键数有界，避免「删锁后被并发拿到旧引用」竞态）。

### 6.2 agent、provider、工具面与事实订正

- runner 从 `request.agent_id` 取目标 agent，在当前配置快照 `@config.agents[request.agent_id]?` 查找；找不到立即返回 `ok = false, code = "unknown_agent", category = Permanent`（不调 provider、不回退 `main`）。
- **事实订正（替代泛泛的 `disabled` 表述）**：经核 `src/platform/config/schema.cr` 的 `AgentConfig` 无 `enabled`/`disabled` 字段，`workflow-exec-agent.md` 也只用「disabled/装配状态留运行期监督体」泛指。v1 可判定的拒绝条件为：
  1. `request.agent_id` 不在当前配置快照 `agents` 中 → `unknown_agent`；
  2. 配置存在但 provider 装配/模型配置运行期失败（如 `@provider_factory` 抛错）→ 捕获异常返回 `ok = false, code = "agent_turn_unavailable"`，错误消息不含 API key / 凭据。
  若未来运行期新增启停状态接口，在 `unknown_agent` 后同位置追加 fail-closed 分支即可，均不回退 `main`。
- 调 `agent_turn` 时传 `agent_name = request.agent_id`、`agent = 对应 AgentConfig`：provider 由 `agent_turn` 内部 `@providers.for_agent` / `@provider_factory` 解析；
工具面由 `build_tool_face` 按 `tools.allow` 与前台规则衰减（不用 Engine 全局 `@executor`）；历史由 `turn_history` / `token_trigger_messages` 组装；轮数上限沿用 `MAX_TOOL_ROUNDS`；`collab_hops` 传 nil。
- 与 M12.7（#1156）及 M13.1（#1270）协同：`agent_turn` 内部接入 ContextBuilder 或上游 prompt 组装抽纯函数后，runner 调 `agent_turn` 签名不变则自动复用；若签名调整，以合并后 `origin/main` 真实签名适配（WP3 原生 `blocked_by` 已含二者）。

### 6.3 幂等 task、transcript 标记与终答落库

在 keyed 锁内依次执行（此时会话上无第二个本案 turn 并发）：

1. 确定性标识：`turn_task_id = "turn:agent_turn:#{request.run_id}:#{request.action_id}"`（kind `"turn"`）；
`turn_event_id = "#{request.run_id}:#{request.action_id}"`（传 `agent_turn` 的 `event_id`，使其内部 `turn_id = "turn:#{event_id}"` 确定）；`marker = "[run:#{request.run_id}:action:#{request.action_id}]"`。
2. 查 `@store.task_status?(turn_task_id)`：若为 `"done"` 且任务 `result` 可取（覆盖 `replay: safe` 下「turn 已 done 但 phase memo 未 commit」窗口），直接以该 `result` 为 reply 返回 `ok = true`，**不重写 transcript、不调 LLM**。
3. `injected` 判重：`@store.transcripts(request.ctx_session)` 已有 `role == "user"` 且含精确 `marker` 的行则视为已注入。
未注入时先确保 task 行存在（不存在才 `create_task`），再 `@store.append_transcript(ctx_session, "user", "#{prompt}\n\n#{marker}", source: source)`，其中 `source = ::Sebas::Platform::Bus::MessageSource.new("workflow", "internal", request.run_id)`（`account = "internal"` 属既有内部账号，`peer` 为 `run_id` 由 `clean` 自动转义；
来源落旁列 JSON，正文除末尾 marker 外不改写）。已注入但 task 未 done 时不重复 append `user`，复用原 task 行续跑。
4. `begin` 调 `reply = agent_turn(request.agent_id, agent_cfg, request.ctx_session, task_id: turn_task_id, event_id: turn_event_id, collab_hops: nil)`：
   - 正常且 `reply != ::Sebas::Agents::AgentRuntime::STOPPED_TEXT`：`@store.append_transcript(ctx_session, "agent", reply)`（role 用 `"agent"`），`@store.complete_task(turn_task_id, reply)`，返回 `ok = true`。
   - 返回 `STOPPED_TEXT`：不写 `"agent"` 行；若因 run 取消标记触发则 `@store.stop_task(turn_task_id, reply)` 并返回 `code = "run_cancelled"`；否则 `@store.fail_task(turn_task_id, …)` 并返回 `code = "agent_turn_timeout"`。
   - `rescue ex`：`fail_task`（尽力，异常忽略）并返回 `ok = false, code = "agent_turn_failed", error = ex.message`（截断 500 字符，不含凭据）。不抛裸异常穿过外层锁。

### 6.4 停止触发桥接

Gateway runner 在 `agent_turn` 外起一个短生命周期监视 fiber，每 100ms 检查 `Time.utc > request.deadline_at` 或同一 `RunCancellations` 实例的 `cancelled?(request.run_id)`（Engine 已公开 `getter cancellations`）；
命中时调 `@steer_registry.request_stop(ctx_session)`。在 `ensure` 中置停止标志退出监视 fiber，禁止泄漏常驻 fiber。

`TurnRegistry#stop_requested?` 比对当前活跃 `turn_id`，且 `TurnRegistry#register` 注册新 turn 时已清理非本 turn 的旧停止标记，故 `request_stop` 只作用于本次回合，不误停下一 run。

### 6.5 与 admission / M11.7 封口的边界

- 不调 `scheduling.admit`、不写 `session_inputs`、不改 `run_batch_job`；串行完全由 keyed `Mutex` 与「锁覆盖到终态封口完成」保证。
- M11.6 turn 边界 token 阈值封口（`token_trigger_messages` 内，#951）在上下文超阈值时仍会触发，优先级高于「每 run 一段」：此时单 run 可跨两段（防爆段 + run 终态段），run 终态封口只封当前剩余 open 段。
- 回合默认不由系统调 `message.send` 发终答；模型若自己在回合内主动调 `message.send` 工具（在 `tools.allow` 内且过审批）属 LLM 工具行为。系统层外发只走 `report`。

## 7. report 模板 `${run.reply}`（WP4）

### 7.1 `render` 与 `deliver` 扩展

在 `src/orchestration/report_delivery.cr`：

- `ReportDelivery.render` 末尾追加可选参数 `reply : String? = nil`（原 7 个位置参数顺序不变），`values` 增第 8 键 `"run.reply" => (reply || "")[0, 4000]`（按字符截断 4000，与 `run.error` 的 `[0, 500]` 同语义；`nil` 给 `""`）。
- 模板替换保持 `values[match[1]]? || whole`：`run.reply` 被替换，其他未知键仍原样保留字面量。
- 所有调用 `render` 的位置（终态回执 `deliver` 与恢复收口后的回执发送路径）统一改为先 `reply = @store.memo_get("run_reply:#{run_id}")` 再传入。**不改 `Engine#on_run_terminal` 的 `Proc` 类型签名**（维持 6 参数）。

### 7.2 回执时机、幂等与兼容

- `report.on` 含 `"done"` 时 `done` 终态正常投递；缺省 `on` 仍是 `["failed", "stopped"]`，未配 `on: [done]` 时 `agent.turn` 成功也不外发。
- 中途 `failed` 时若此前已有成功 `agent.turn`，`${run.reply}` 取最后那个已完成终答，`${run.error}` 仍给本次失败原因；完全无成功回合或纯工具 workflow 时 `memo_get` 为 nil，`${run.reply}` 渲染为 `""`。
- 幂等与恢复完全复用 #948：`report_evaluated?` 有 `report.*` 事件即跳过、活动恢复记录暂缓至收口单报、`message.send` 幂等键沿用既有派生。
WP4 同步在 `workflow-report-channel.md` 补 `run.reply` 变量行（值来源、4000 截断、空串与未知键原样规则），并更新 `spec/orchestration/` report 相关 spec。

## 8. 契约回写与文档（WP5）

WP5 在验收通过后统一回写以下设计正文（WP1–WP4 各自 PR 已按 scope 在契约文件回写本包落地段注记）：

- `docs/design/spec/07-orchestration.md`：补 `agent.turn`（`args` 键闭集、UTF-8 字节 ≤ 16384、禁动作级 `approval` 与自定义 `idempotency_key`、缺省 `effectful`）、派生会话键形与显式 `ctx_session` 优先规则、run 级锁覆盖至封口、不走 admission/Pool、`report` 的 `run.reply` 用法与完整 YAML 示例；
把 `POST /hooks/wake` 旁注改为普通 hook 名说明；更新「LLM 求助并取结果」注记以区分跨 agent `subagent.ask`（仍非本案）与同 agent 回合 `agent.turn`（本案）。
- `docs/design/spec/06-session-memory.md`：M11.7 适用判定补 `engine:workflow:<wf_id>` 归属键形与 token 阈值跨段例外。
- `docs/design/spec/08-multi-agent.md`：补 `agent.turn` 与 `fork`（单次补全、`fork_child` 会话）及 `message_agent` 的边界。
- `docs/design/spec/13-module-layout.md`：登记 `gateway_agent_turn_runs.cr` 与 Engine 侧 runner/锁值对象位置。
- `docs/design/spec/14-roadmap.md` 与 `CHANGELOG.md`：按实际合并 PR 与证据回写 M13.2 状态与 `[Unreleased]` 条目。

## 9. 验收口径

全部用临时目录、脚本化/假 Provider 与假渠道适配器确定性测试，不依赖外部网络。覆盖分工：WP1 → E1–E4；WP2 → E5–E9；WP3 → E10–E13；WP4 → E14–E15；WP5 → E16 并独立复核 E1–E15。

- **E1（合法解析）**：含合法 `agent.turn`（仅 `prompt` 非空 ≤16384 字节）的 workflow 通过 `Parser` + `Validator`，`agent.turn` 在 `KNOWN_TOOLS` 内。
- **E2（参数反例拒绝）**：非 Hash `args`、空/缺/非字符串 `prompt`、16385 字节 `prompt`、未知键（含 `session_mode`、`task`）、非空 `approval.mode`、非空自定义 `idempotency_key` 均在 Validator 拒绝且带 `workflow.<id>.actions[...]` 定位。
- **E3（会话派生分流）**：含 `agent.turn` 时 `RunSession.for` 两个重载派生 `agent:<owner>:engine:workflow:<wf_id>`（显式 `agent`、缺省默认 agent、solo `lock_owner` 的 `owner` 均正确）；不含时与改动前逐字节一致。
- **E4（M11.7 联动）**：新键形 `applicable?` 为 true 且被 `register_run_session` 登记；`seal_on_run_end: false` 不登记不封口；hook 显式 `ctx_session` 匹配 hook 规则。
- **E5（未接线与执行器隔离）**：未注入 runner 或锁时 `agent.turn` 返回 `agent_turn_unwired` 且 run `failed`；全程不调全局 `@executor.run`。
- **E6（临界区覆盖终态）**：假锁/假 runner 记录顺序为 `锁 acquire → 各动作 → report 钩子 → seal 钩子 → 锁 release`（异常路径也 `release`）；纯工具 workflow 全程不取锁。
- **E7（memo 与多回合 reply）**：同 run 两个成功 `agent.turn` 后 `run_reply:<run_id>` 等于第二个终答，`tasks.status = done`、checkpoint 等于动作数。
- **E8（失败/超时/取消收口）**：runner 分别返回普通失败、`agent_turn_timeout`、`run_cancelled` 时 run 分别为 `failed` / `failed` / `stopped`，终态 report/seal 评估均执行。
- **E9（缺省重放闸）**：`replay` 未标注或 `effectful` 且 memo `running` 时恢复不自动调 runner（`outcome_unknown`）；`Engine#replay` 与 `run_sync` 会话符合 `workflow_session`。
- **E10（Gateway 装配与权限真值）**：非 `main` 的 `workflow.agent` 回合调用该 agent 的 provider；模型可见工具等于 `build_tool_face` 按 `tools.allow` 衰减后的集合；不经过 `fork_factory`。
- **E11（未知 agent / 装配失败）**：不存在的 `agent_id` 返回 `unknown_agent` 且无 provider 请求、不写 transcript；provider 工厂抛错返回 `agent_turn_unavailable`；均不回退 `main`。
- **E12（并发串行不串段）**：同 workflow 两个不同 `trigger_event_id` 并发启动，在共享 `ctx_session`（或同一 hook 键）下 provider 时段互不重叠、transcript 按 run1 封段后 run2 排列，任一段不含另一 run 的 marker，
两个终态封口均非 `empty_segment`（未关封口开关时）。
- **E13（去重与 Pool 满载）**：`user` 已注入且 turn 已 done 时 `replay: safe` 续跑不再 append `user` 且不调 provider；`user` 已注入但 turn 未 done 时不重复 append `user` 但执行 turn；
`Agents::Pool` 8 worker 全被阻塞桩占满时 `agent.turn` 仍在上限内完成。
- **E14（`render` 闭集）**：`reply` 传入时 `${run.reply}` 输出原文、4001 字符截为 4000、`nil` 输出空串；未知 `${run.unknown}` 原样保留；既有 7 键不变。
- **E15（回执投递与幂等）**：`on: [done]` 且有 memo 时假 `message.send` 收到终答且 run 仍 `done`、重复终态评估不重复发；未配 `on: [done]` 零外发；既有 report 回执与恢复单报用例全绿。
- **E16（端到端与对照组）**：
- 端到端：真实 Validator + `Engine#start` + Gateway 注入装配跑含 `agent.turn` workflow（脚本化 Provider 第一轮调只读工具 `memory.search`、第二轮给终答），断言 ≥2 次 provider 请求、写 `tool` 轮 transcript、有 `user`/`agent` 行、终态封口为 `sealed_small` 或 `sealed`（非 `empty_segment`）；
`on: [done]` 假渠道收到终答。
  - 对照组：同形状纯 `memory.save` workflow 跑后 provider 调用 0 次、`ctx_session` 为 `agent:<owner>:engine:orchestration`（或既有 hook 键）、封口与基线一致。
  - 门禁：`check_docs.rb` FAIL=0、verify docs/anchors 通过、标准四条通过，E1–E16 逐项证据与未实测项落入 `m13-gate.md` 的 M13.2 段。

## 10. 工作包切片（M13.2）

| 卡 | 编号 | 类型 | order | 估时 | 直接原生 `blocked_by` |
|---|---|---|---|---|---|
| 期子卡 | #1273 | `kind:tracking`（Task） | `[13, 2, 0]` | 不计 | 无（父挂 Proposal #1246） |
| M13.2-WP1 | #1274 | `work_package`（Feature） | `[13, 2, 1]` | 1.5–2.5 pd | 无 |
| M13.2-WP2 | #1275 | `work_package`（Feature） | `[13, 2, 2]` | 2–3 pd | #1274 |
| M13.2-WP3 | #1276 | `work_package`（Feature） | `[13, 2, 3]` | 2–3 pd | #1275、#1066、#1156、#1270（后三条为跨子期文件冲突前置） |
| M13.2-WP4 | #1277 | `work_package`（Feature） | `[13, 2, 4]` | 1–1.5 pd | #1275（与 WP3 的 `Automation.scope` 不相交，可并行） |
| M13.2-WP5 | #1278 | `work_package`（Feature） | `[13, 2, 5]` | 1.5–2 pd | #1276、#1277（传递覆盖 WP1、WP2） |

合计 5 个实现工作包，8–12 pd。全部挂 milestone `M13 · v0.11.0 主程序自动更新与受控重启`（milestone #12，order 13 / track main）；期子卡 #1273 为 Proposal #1246 的 sub-issue，五张 WP 为 #1273 的 sub-issues；
原生 `blocked_by` 与卡面「## 依赖」双向一致。

跨子期文件冲突前置仅挂 WP3：#1066（同触 `src/platform/cli/` Gateway 接线文件；
不复用其 admission 骨架故不建语义前置，只防并行撞文件）、#1156（改 `agent_turn` 组装调用点，§6.2）、#1270（抽取 `turn_system_prompt` 上游纯组装）。三者均属 M12 或 M13.1，顺序本就在 M13.2 之前，不构成排期倒挂。

## 11. 风险与未验证

- **未实测声明**：本契约为定稿与排期产物，未实现任何 `src/` 代码；并发不串段、Pool 满载不死锁、三窗口崩溃去重均为基于源码控制流的推演，须由 WP2/WP3/WP5 的 spec 实测证实。
- **长 turn 占锁与取消延迟**：锁持有期间同会话下一 run 排队；`agent_turn` 内单个工具调用不响应停止标记，最坏停止延迟取决于单工具超时。
缺省 1800s deadline 须与 provider 单请求超时匹配，避免外层 deadline 到了但单次 provider 请求仍挂起（列入 WP3 验收观察项）。
- **LLM 非确定性与外部副作用**：回合内工具副作用无法跨崩溃重试保证端到端恰好一次，缺省 `effectful` 禁自动重放是核心防线。
- **token 边界封口跨段**：开启 M11.6 token 触发且上下文超阈值时单 run 可跨两段，属预期防爆行为，不用「严格每 run 一段」覆盖防爆。
- **并发合计重算**：若其他入排 PR 同时改 `development-plan.md` 或 `wbs/README.md` 总计行，合并前须基于最新 `origin/main` 合并重算总计与包数。
