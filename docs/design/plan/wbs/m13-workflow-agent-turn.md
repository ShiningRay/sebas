# development-plan M13.2 · workflow agent.turn 回合原语：触发唤起目标 Agent 的完整 LLM 对话回合（8–12 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M13 主期](m13-self-update.md) ｜ [M13.1 上下文检查器](m13-context-inspector.md)
> 契约：[workflow-agent-turn.md](../../proposals/workflow-agent-turn.md)；
> Proposal [#1246](https://github.com/ShiningRay/sebas/issues/1246) 已 accepted-design，原排 M12.11 后由 Maintainer 改裁「改到m13」入 M13.2（M13.1 已由 #1254 占用）。
> 期子卡：[#1273](https://github.com/ShiningRay/sebas/issues/1273)；工作包 #1274–#1278。

## 1. 范围与裁决

M13 子期 M13.2，Automation order `[13, 2, n]`，排在 M13 主期 `[13, 0, n]` 与 M13.1 `[13, 1, n]` 之后；
五个实现工作包合计 8–12 pd（WP1→WP2→{WP3, WP4}→WP5）；期子卡 #1273（`kind:tracking`）不计实现包数或 pd。
不改变当前 active 主线（仍为 M11），M13 milestone 标题与 `order: 13` / `track: main` 不变；
v0.11.0 发版须等 M13（含 M13.1、M13.2）清零并过 m13-gate。

- Q1=A：DSL 新增 `agent.turn` 进 `KNOWN_TOOLS`；`args` 键闭集仅 `{prompt}`（UTF-8 字节 ≤16384、非空），
  非空 `approval.mode` 与非空自定义 `idempotency_key` 装载期拒绝。
- Q2 会话粒度=A：含 `agent.turn` 的 workflow 由 `RunSession.for` 派生 `agent:<owner>:engine:workflow:<wf_id>`
  （纯工具 workflow 保持 `agent:<owner>:engine:orchestration` 不变）；显式 `ctx_session` 以本次实际值为准；
  M11.7 `RunEndCompaction.applicable?` 经 `RunSession.for` 自动覆盖。
- Q2 执行车道=B：Gateway keyed 串行执行器 + run 级临界区（覆盖 `agent_turn` 至 `emit_run_terminal` 的
  report 与 M11.7 封口完成），不走 `scheduling.admit` 批次、不占 `Agents::Pool`，不依赖 #1066 的 admission 骨架。
- Q3=A：复用已上线的 `report` 块扩第 8 个模板变量 `${run.reply}`（Engine 写 `run_reply:<run_id>` memo，
  `ReportDelivery` 经 `@store` 读取并截断至 4000 字符，不改 `on_run_terminal` 签名；未知 `${...}` 键原样保留）。
- Q4–Q6 按建议默认：缺省 `effectful` 不盲重放（显式 `replay: safe` 按 `turn` task 终态与 transcript 标记判重）；
  v1 只承诺静态 `args.prompt`；工具面走 `build_tool_face` 的 `tools.allow` 衰减，未知 agent/装配失败/未接线 runner fail-closed 不回退 main。
- 采纳研判与契约事实订正：`fork_factory` 取 `snapshot.default_agent_id`（非字符串写死 main）；契约不写行号锚；
  终答 `agent` 行由 runner 写入而非 `agent_turn` 内部；`AgentConfig` 无 `disabled` 字段，按配置存在性与 provider 装配结果 fail-closed。

非目标：`session_mode` 参数、跨动作 `${...}` 结果插值与 `${trigger.*}` 插值、`batch_id`/正文自动拼 prompt、
`run_hooks_batch` 存量 Pool 轮询改造、跨 agent `subagent.ask` 复活、`model`/`thinking` 动作级覆盖（归 #1244）、
新增管理命令或改 manifest 基线/`KINDS` 枚举、`sebas-web` 前端代码。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| `RunSession` 派生单点与 `RunEndCompaction` 适用判定（#689 / M11.7） | 已交付 | 改 `RunSession.for` 单点即贯通 `ctx_session_for` 与 `applicable?`；不建跨期边 |
| `Gateway#agent_turn` ReAct 循环与 `turn_history` / `token_trigger_messages`（M4.3 / M11.6） | 已交付 | Gateway 内部复用私有方法；不建跨期边 |
| #948 `report` 块与 `ReportDelivery` | 已合入 main | WP1–WP5 均为扩展既有代码，不建跨期边 |
| #1066（M12.6-WP2 notice 内部投递接线） | WP3 开工前 | 同触 `src/platform/cli/` Gateway 接线文件；原生 `blocked_by`（文件冲突前置） |
| #1156（M12.7-WP3 `agent_turn` 每轮上下文重算接线） | WP3 开工前 | 同改 `agent_turn` 组装调用点；原生 `blocked_by` |
| #1270（M13.1-WP1 `turn_system_prompt` 纯组装抽取） | WP3 开工前 | 抽取 `agent_turn` 上游 prompt 组装函数；原生 `blocked_by` |
| #1274–#1277（M13.2 内部 WP） | 按 DAG 依赖 | 均为同卡原生 `blocked_by`，见 §3/§4 |

外部与未实测风险见 [risks.md](../risks.md) E.1-38，不写 `Automation.external`（保持空数组或缺省）。
上述跨子期文件冲突前置均属于 M12 或 M13.1，顺序本就在 M13.2 之前，方向后指向前，不构成依赖环。

## 3. 工作包

### M13.2-WP1 DSL agent.turn 白名单与参数校验、回合归属会话派生与 M11.7 适用判定（1.5–2.5 pd，#1274）

- 目标：`agent.turn` 进入 DSL 白名单并严格校验参数闭集；含 `agent.turn` 的 workflow 由 `RunSession.for` 派生专属归属会话，M11.7 自动覆盖。
- 范围：`src/orchestration/dsl/dsl.cr`（`KNOWN_TOOLS` 与 `validate_actions`）、`src/orchestration/run_session.cr`（两个 `for` 重载共用派生后缀逻辑，保留 solo `agent_id` 语义）；
对应 DSL / 会话派生 / `compaction_run_end` / `run_end_registration` spec。`run_end_compaction.cr` 预期零改动（以 spec 断言锁定）。
- 交付物：白名单与校验逻辑、`session_key_for` 派生、正反例 spec；契约 `workflow-agent-turn.md` §4 落地段注记（纳入 scope，满足 src→docs 联动）。
- 依赖：无（`order [13, 2, 1]`）。
- 验收：契约 §9 E1–E4；纯工具 workflow 的 `RunSession.for` 输出与基线一致。
- Automation scope：`src/orchestration/dsl/dsl.cr`、`src/orchestration/run_session.cr`、4 个对应 `spec/orchestration/` spec 文件、`docs/design/proposals/workflow-agent-turn.md`。

### M13.2-WP2 Engine 接入 agent.turn 动作：runner/会话锁桥接、临界区、memo 与重放取消收口（2–3 pd，#1275）

- 目标：Engine 以注入 `Proc` 执行 `agent.turn`（不进全局 `@executor`），run 级锁覆盖至终态回调完成，落实 reply memo 与缺省 `effectful` 恢复语义。
- 范围：`src/orchestration/engine.cr`（`AgentTurnRequest`/`AgentTurnResult`、`agent_turn_runner` 与 `agent_turn_session_lock` 属性、`execute_phases` 特判分支、三条 run 入口外层锁包裹含 `emit_run_terminal`、`run_reply:<run_id>` 覆盖写、失败/取消/超时收口、`run_sync` 会话对齐 `workflow_session`）；
`engine_spec` / 新 `agent_turn_action_spec` / `run_recovery_spec` / `run_replay_spec`。
- 交付物：Engine 执行分支与注入接口、临界区与 memo 测试、契约 §5 落地段注记（纳入 scope）。
- 依赖：M13.2-WP1（#1274，`order [13, 2, 2]`）。
- 验收：契约 §9 E5–E9；纯工具 workflow 不取锁、不检查 runner 注入。
- Automation scope：`src/orchestration/engine.cr`、4 个 `spec/orchestration/` spec 文件、`docs/design/proposals/workflow-agent-turn.md`。

### M13.2-WP3 Gateway 回合执行器：keyed 串行会话锁、agent_turn 复用与权限边界（2–3 pd，#1276）

- 目标：Gateway 装配 `agent_turn_runner` 与 `agent_turn_session_lock`，复用私有 `agent_turn` 在归属会话执行并写 `user`/`agent` transcript，不占 Pool。
- 范围：新 `src/platform/cli/gateway_agent_turn_runs.cr`（keyed `Mutex` 池、`unknown_agent`/`agent_turn_unavailable` fail-closed、`turn:agent_turn:<run_id>:<action_id>` task 复用、`[run:…:action:…]` `injected` 判重、
`MessageSource` 落库、终答 `agent` 行写入、`STOPPED_TEXT` 分类、deadline/cancellation 监视线程与 `TurnRegistry#request_stop` 桥接）、
Gateway include 与注入接线（`gateway.cr` / `gateway_dispatch.cr` / `gateway_turn.cr` 必要适配）、新 `agent_turn_runs_spec.cr`。
- 交付物：Gateway 回合执行器与装配、权限/并发/Pool 满载隔离测试、契约 §6 落地段注记（纳入 scope）。
- 依赖：M13.2-WP2（#1275）及跨子期文件冲突前置 #1066、#1156、#1270（全部原生 `blocked_by`，`order [13, 2, 3]`）。
- 验收：契约 §9 E10–E13；不新增 admission 分支、不改 `KINDS` 或 manifest。
- Automation scope：`gateway_agent_turn_runs.cr`、`gateway_turn.cr`、`gateway.cr`、`gateway_dispatch.cr`、`spec/platform/cli/agent_turn_runs_spec.cr`、`docs/design/proposals/workflow-agent-turn.md`。

### M13.2-WP4 report 模板扩 run.reply 变量：memo 读取、截断与幂等投递回写（1–1.5 pd，#1277）

- 目标：`report` 支持 `${run.reply}`，从 `run_reply:<run_id>` memo 读取并投递，不改 `on_run_terminal` 签名。
- 范围：`src/orchestration/report_delivery.cr`（`render` 末尾加 `reply : String? = nil`、`values` 第 8 键截断 4000、`deliver` 与恢复收口路径传 memo 值）；
`report_delivery_spec` / `report_delivery_engine_spec` / `report_recovery_closure_spec`；`workflow-report-channel.md` 补变量说明（纳入 scope）。
- 交付物：`run.reply` 模板支持、幂等回执测试、`workflow-report-channel.md` 变量表更新。
- 依赖：M13.2-WP2（#1275，`order [13, 2, 4]`）；与 WP3 的 `Automation.scope` 完全不相交，可并行认领。
- 验收：契约 §9 E14–E15；未知模板键仍原样保留，未配 `on: [done]` 不外发。
- Automation scope：`report_delivery.cr`、3 个 report spec 文件、`docs/design/proposals/workflow-report-channel.md`。

### M13.2-WP5 端到端与故障注入独立验收、契约/spec 回写与 m13-gate 增补（1.5–2 pd，#1278）

- 目标：独立复核 E1–E16、并发与 Pool 满载/三窗口崩溃矩阵与纯工具对照组，完成设计正文与 `m13-gate.md` 证据回写。
- 范围：新 `spec/orchestration/agent_turn_e2e_spec.cr`、`spec/orchestration/agent_turn_fault_spec.cr`（只写验收测试不改生产代码）；
spec 06/07/08/13/14、契约 `workflow-agent-turn.md` 状态、`m13-gate.md` M13.2 段（文件不存在时按 `m12-gate.md` 体例新建并注明 M13 其他段待各自收口）、`CHANGELOG.md`。
- 交付物：验收 spec 与故障注入报告、spec 正文回写、m13-gate M13.2 段与 CHANGELOG 条目。
- 依赖：M13.2-WP3（#1276）与 M13.2-WP4（#1277）（均原生 `blocked_by`，`order [13, 2, 5]`，传递覆盖 WP1/WP2）。
- 验收：契约 §9 E16 并复核 E1–E15；WP5 未过不得打 v0.11.0 tag。
- Automation scope：上述 2 个新验收 spec 与文档文件（无 `src/` 生产代码）。

## 4. DAG 与开工三闸

```text
#1274（WP1）→ #1275（WP2）→ #1276（WP3）→ #1278（WP5）
                       #1275（WP2）→ #1277（WP4）→ #1278（WP5）
#1066（M12.6-WP2）─→ #1276（WP3，文件冲突前置）
#1156（M12.7-WP3）─→ #1276（WP3，文件冲突前置）
#1270（M13.1-WP1）─→ #1276（WP3，文件冲突前置）
```

- 全部前置均为 GitHub 原生 `blocked_by`（经专用端点写入并回读）；正文「## 依赖」只作镜像，Automation 不写 `depends_on`/`kind`。
- 期子卡 #1273 挂 Proposal #1246（sub-issue），五张 WP 挂 #1273（sub-issues）；#1246 自身不挂其他 WP 前置。
- WP3 与 WP4 可并行（各自只 `blocked_by` #1275，且 `Automation.scope` 不相交）；WP5 须等 WP3 与 WP4 均 completed。
- 只有 active milestone（当前为 M11，M11 清零后依次 M12、M13）、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑 `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过（macOS 腿暂停期间口径）。
- 含 `src/` 改动的 WP PR 须同时改 `spec/` 与 `docs/`（各 WP scope 已预置对应契约文档路径，实现者只需小幅回写本包段落即可满足路径联动，不得靠虚假「无行为变更」豁免）。
- WP5 把 E1–E16 逐项映射到证据并写入 `docs/design/review/m13-gate.md` 的 M13.2 段；允许明确「未实测」，不许编证据；v0.11.0 发版仍须等 M13 全部子期清零。
- No-Go 判据：任一「未标注 `replay` 的 `agent.turn` 中断后被自动重放」「并发同会话 run 互相封进对方消息」「Pool 满载时 `agent.turn` 死锁」「未知/禁用目标 agent 回退到 `main` 执行」「纯工具 workflow 归属会话或执行行为改变」「未配 `on: [done]` 却外发终答」「匿名或越权读取/执行新增管理面」复现即判 No-Go（本契约无新增管理面，
后者恒由无新命令保证）。

## 6. 风险

- **在途同文件并行改动**：#1066、#1156、#1270 虽已由原生 `blocked_by` 串在 WP3 之前，但若 M13 主期（#1141–#1145，改 `gateway.cr` 启停装配）与 WP3 并行施工，合入时仍需在 Gateway 装配点做小范围文本合并；CI 以合并后分支为准。
- **长 provider 挂起**：单次 provider 调用超时若大于动作 deadline，`request_stop` 只在轮边界生效，须确认 provider 请求自身超时小于或接近 `deadline` 或配置合理 HTTP 超时（记入 WP3 未验证项直至实测）。
- **memo 与 task 双写窗口**：`run_reply:<run_id>` 在 phase checkpoint 前写入，崩溃于两者之间时动作 memo 仍为 `running`——缺省 `effectful` 因此判 `outcome_unknown` 不会重复执行；
显式 `replay: safe` 时凭 `turn` task `done` 复用结果不重复调 LLM，设计已闭环但须故障注入实测（WP5）。
- **token 阈值封口**：M11.6 开启时同 run 可跨两段（契约 §6.5），验收断言不得写死「每 run 恰好一个 sealed 段」，应按无 token 触发时一段、有触发时允许两段断言。
