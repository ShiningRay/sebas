# workflow 运行回执通道：cron/webhook run 终态的可配置回报出口（Proposal）

> 状态：**accepted**（2026-12-20 定稿）；五包全部合入（WP5 独立验收随 PR #1222 并入 m11-gate.md，2026-12-24；验收后状态行订正 2027-01-01）。
> Tracking：[Proposal #948](https://github.com/ShiningRay/sebas/issues/948)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/948#issuecomment-7880627787)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/948#issuecomment-7879330728)。
> 关联：[#827](https://github.com/ShiningRay/sebas/issues/827) 无人值守恢复、
> [#832](https://github.com/ShiningRay/sebas/issues/832) M10-WP4 等待用户 / needs_attention 与通知处置、
> [#952](https://github.com/ShiningRay/sebas/issues/952) cron 触发器不 fire、
> [unattended-recovery.md](unattended-recovery.md)（恢复态通知边界）、
> [workflow-write-consistency.md](workflow-write-consistency.md)（写命令与装载）、
> [fork-join-semantics.md](fork-join-semantics.md)（join.report 回写先例）、
> [spec/07](../spec/07-orchestration.md) §7.3 / §7.6、
> [M11.4 WBS](../plan/wbs/m11-workflow-report-channel.md)。
> 本文职责：定义 run **终态回执**的声明字段、模板展开最小集、与恢复的时序关系、
> 投递 / 幂等 / 账本语义与装载期校验。
> 动作间数据流（`${<action>.result}`）与 webhook payload 注入只划边界不在本文（§3）。
> 修订记录：2026-12-20 初稿（PR #947）；2026-12-20 按研判建议项定稿并排入 M11 子期 M11.4
> （研判 Q1–Q5 取建议项，§7 落卡号，§8 转裁决记录）；2026-12-24 按 #967 增 §11 实现偏差与口径回写，
> 并对齐 §4.3 用户处置收口回执时序。

## 1. 背景

#948 指出：cron / webhook 触发的是 workflow run——确定性动作序列，不跑 agent turn、没有 LLM 总结——
run 结束后「结果」没有出口。唯一主动出站是手写 `message.send` 动作，而动作实参不做模板展开，
只能发静态文案，报不了「哪个动作、什么错误」。

2026-12-20 Maintainer 指令「通过，排 M11」。研判确认方向成立，并修正三处与代码对不上的前提：
`on` 终态闭集、恢复 Attempt 的二次报告、装载期校验的输入面。本契约据此定稿：`on` 闭集改为
`done / failed / stopped`（§4.1），补恢复时序（§4.3），装载期校验经 `Validator` 签名扩展取得
账号输入面（§4.5）。

## 2. 现状与差距（2026-12-20 main `22d842b` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| 动作实参只注入展开后的幂等键，展开面唯一是 `${trigger.event_id}` | `src/orchestration/engine.cr`（`action_args`、`expand_idempotency_key`） | 无 run 结果变量可展开 |
| `fire_webhook` 的 `payload` 形参接收后零引用 | `src/orchestration/triggers/triggers.cr`（`fire_webhook`） | webhook 请求体进不了动作与回执 |
| Run 终态集合为 `done / failed / stopped / cancelled / interrupted` | `src/platform/store/store.cr`（`TERMINAL_RUN_STATUSES`） | 提案的 `expired` 不是 Run 终态，`stopped` 被漏掉 |
| 终态写入点分散：`complete_task`、`fail_task`（`action_failed` 与 `execute_phases` 内三处）、`stop_task` | `src/orchestration/engine.cr`（`execute_phases`、`action_failed`、`stop_cancelled_run`） | 无统一终态出口 |
| 启动时超过 `restartLimit` 的 interrupted run 在存储层直接置 `failed`（`restart limit exceeded`），不经 Engine 的 `fail_task` | `src/platform/store/store.cr`（`recover!`）、`src/orchestration/engine.cr`（`resume_interrupted`） | 崩溃循环终止这条终态路径须单独评估回执 |
| 恢复挂钩在失败审计之后调用；裁决为 `fail` 与未分类不落记录，其余落 `retry_wait` / `waiting_user` / `needs_attention` | `src/orchestration/recovery_dispatcher.cr`（`on_action_failed`、`create_by_verdict`） | 失败时是否已进入恢复，须先于回执判定 |
| 恢复记录持久态 `retry_wait / waiting_user / reconciling / needs_attention`，租约态 `claimed`，用户终态 `skipped / superseded`；成功收口 `claimed → done` 并清 payload | `src/platform/store/run_recovery_store.cr`（`ACTIVE_RECOVERY_STATES`、`RECOVERY_TERMINAL_STATES`、`complete_run_recovery`） | 「恢复收口」须按本状态机定义 |
| Attempt 是新 run `<orig>:replay:<n>`，`Engine.trigger_scope_for` 剥后缀使幂等作用域与原 Run 相同 | `src/orchestration/engine.cr`（`replay`、`trigger_scope_for`）、`src/orchestration/recovery_dispatcher.cr`（`create_attempt`） | 按 run 粒度报会双发 |
| 用户处置终态 `skipped / superseded` 的写入口归 #832（M10-WP4），main 上尚无调用点 | `src/platform/store/run_recovery_store.cr`（`transition_run_recovery`）、`src/orchestration/recovery_decision.cr`（`TRANSITIONS`） | 用户收口后的回执须挂在 #832 之后 |
| `Validator.validate(workflow, agent_names)` 只收 agent 名；`WorkflowDirectory.scan` 与 `WorkflowWriter#parse_source` 两条直接路径、gateway 的 `load_workflows` / `WorkflowReloader` / `WorkflowWriter` 装配都只传 agent ids | `src/orchestration/dsl/dsl.cr`（`Validator.validate`）、`src/orchestration/workflow_directory.cr`、`src/admin/service/workflow_writer.cr`、`src/platform/cli/gateway_hooks.cr` | 装载期校验账号须扩签名 |
| `message.send` 经 `Channels::Registry.resolve` 解析出站账号，缺失即 `no_adapter`（Permanent）；幂等 memo `tool-send:<key>`，`intent` 态 fail-closed 不重发 | `src/tools/executor.cr`（`MessageSendTool#run`）、`src/channels/registry.cr`（`resolve`） | 回执可复用同一通道解析与幂等面 |
| `message.send` 是 `SideEffect::NetWrite`；L3 门只对 `Irreversible` 生效 | `src/tools/executor.cr`（`irreversible_gate?`、`MessageSendTool`） | 免审批即现状语义，无需新增豁免 |
| `NotificationDelivery` 绑定 `reminders`（`reminder_id` / `escalate_budget`）的七态投递 | `src/orchestration/delivery.cr`（`Dispatcher#dispatch`） | 回执无提醒升级语义，不复用 |
| `account_ids(channel_type)` 按渠道返回已配置账号 id | `src/platform/config/schema.cr`（`Channels#account_ids`） | 装载期账号校验的输入面 |

## 3. 目标与非目标

目标：

- workflow 可用一段声明表达「run 到终态时把结果回报到哪里、回报什么」。
- 回报内容覆盖终态与失败摘要（动作与错误），模板按最小变量集展开。
- 回执不重复、不改变 run 终态；与自动恢复的时序有确定口径，整条谱系按原 Run 粒度报一次。
- 无 `report` 块的 workflow 行为零变化；非法 `report` 在装载期被拒。

非目标：

- 动作间数据流（`${<action>.result}`）与 webhook payload 注入动作上下文：两者是「报动态结果」的前置，
  依赖动作结果结构化暴露，另案提案。
- `cancelled` / `interrupted` 的回执：两者是恢复待裁决态，不进 `on` 闭集。
- run 中间态推送（进度通知）与前端实时横幅。
- 恢复 `waiting_user` / `needs_attention` 的出站通知：归 unattended-recovery（#827 契约 §10，实现 #832）。
- fork 路径的 `join.report`（其回写父会话语义不变）、`trigger` / `condition` / `actions` 语义与
  `KNOWN_TOOLS` 白名单、回执重试与升级。

## 4. 设计

### 4.1 字段形态（workflow 级 `report` 块）

```yaml
report:
  on: [failed, stopped]          # 终态闭集 done / failed / stopped 的子集；缺省 [failed, stopped]
  channel: email                 # 复用 message.send 通道闭集
  account: personal-mailbox      # 须命中已配置出站账号
  peer: you@example.com
  template: |                    # ${...} 占位，最小集见 §4.2；未命中原样保留
    workflow ${workflow.id} ${run.status}（run ${run.id}）
    失败动作：${run.failed_action}：${run.error}
```

- 与 `trigger` / `actions` / `recovery` 同层的 workflow 级可选块；**缺省无 `report` 块 = 现状零变化**（不回报）。
- `on`：闭集 `{done, failed, stopped}` 的非空子集，无重复；缺省 `[failed, stopped]`（Q1=B）。
  `cancelled` / `interrupted` 是恢复待裁决态，`expired` 不是 Run 终态，三者不在闭集内，写了即装载失败。
- `channel` / `account` / `peer` / `template` 必填且非空；块内只允许这五个键。
- 不提供 `run.report` 内置工具：报告动作显式调用在失败路径拿不到（动作失败即 run 失败，报告动作自身不执行），
  且占用动作序列；声明式块没有这两个问题。

### 4.2 模板变量最小集与渲染（Q3=A）

| 变量 | 来源 | 说明 |
|---|---|---|
| `${workflow.id}` | DSL | |
| `${run.id}` | 判定回执所依据的那次 Run | 恢复收口时为收口所依据的 Run（§4.3） |
| `${run.status}` | 回执状态 | `done` / `failed` / `stopped` |
| `${run.failed_action}` / `${run.error}` | 已落定的失败事实 | 仅 `failed` 时有值，其余状态为空串 |
| `${trigger.event_id}` | 幂等作用域 | `Engine.trigger_scope_for` 的结果，Attempt 与原 Run 相同 |
| `${trigger.source}` | DSL | cron 为空串 |

- 语法统一 `${...}`，与幂等键展开和 spec 07 示例同形；不支持 `{{...}}`、过滤器与嵌套。
- 渲染是纯函数：只替换上表七个名字；未命中的 `${...}` **原样保留**（不空串、不抛错）——模板错误不吞回报。
- `run.failed_action` / `run.error` 只读取已落定的事实，不重新执行或推断：即时回执取本次失败的 action id
  与错误消息；收口回执取恢复记录 payload 的 `action_id` 与谱系内该失败 Run 的 `tasks.result`。
- `run.error` 与 ledger `action.failed` 的 `error`、`task.end` 的 `error.message` 同源，截断至 500 字符；
  不取动作实参、输出或响应体。

### 4.3 与恢复的时序（Q2=B）

判定顺序固定，回执粒度是**原 Run（原事件）**：

1. Run 终态落定（`tasks.status` 已写）之后才评估回执，回执不先于终态。存储层直接置 `failed` 的
   崩溃循环终止（`recover!` 的 `restart limit exceeded`）在 `resume_interrupted` 之后按同一规则评估。
2. `failed` 的评估在恢复挂钩之后。`action_failed` 的顺序为 失败审计 → `on_action_failed` → 回执评估，
   因此评估时「是否进入恢复」已是事实。
3. 无活动恢复记录 → 立即回执（状态在 `on` 内才发）。
4. 有活动恢复记录（持久态 `retry_wait` / `waiting_user` / `reconciling` / `needs_attention`，或租约态 `claimed`）
   → 该谱系的 Run 终态一律不回执，留待恢复收口。
5. 恢复收口时回执一次，收口状态映射如下，仍受 `on` 过滤：
   - 记录 `done`（某次 Attempt 成功）→ `done`；
   - 记录 `skipped` / `superseded`（用户跳过 / 取消）→ 谱系最近一次 Run 的终态为 `stopped` 则 `stopped`，
     其余为 `failed`。
6. `needs_attention` / `waiting_user` 期间不出回执：这两个态的通知归 unattended-recovery，本契约不重复出站。

- 整条谱系（原 Run + 全部 Attempt）每个状态至多一封；手工 `runs.replay` 与自动恢复同谱系、同判定。
- Attempt `done` 收口回执先于记录收口落库发送（`complete_run_recovery` 之前）：回执幂等由键保证（§4.4），
  崩溃后重扫不会双发；投递失败不阻塞收口。用户处置终态（`skipped` / `superseded`）的回执经存储层落库后的
  终止回调发出（先落库后回执，见 §11），投递失败不阻塞收口。
- 用户处置终态（`skipped` / `superseded`）的写入口由 #832（M10-WP4）提供；#966 已接入该入口的落库后回调
  （§11）。
- **与 run 终态封口的衔接（M11.7）**：`Engine#emit_run_terminal` 在同一终态单一出口内先执行回执评估
  （`on_run_terminal`），再执行 run 终态封口（`on_run_terminal_seal`，`compaction-run-terminal-seal.md` §4.5）；
  封口失败只 warn、段保持 open，不改变 run 终态、账本或本契约的回执。

### 4.4 投递、幂等与账本

- 回执是一次合成的内部 `message.send`：实参为 `channel` / `account` / `peer` / `content` / `idempotency_key`，
  经 `Tools::Executor#run` 走与手写 `message.send` 动作完全相同的通道解析（`Channels::Registry.resolve`）、
  幂等 memo、hook 门面与副作用记账；不新增通道抽象，不改 `message.send` 的接口。
- **幂等键 `report:${trigger.event_id}:${status}`**：同一事件同一状态至多发出一次。重放、恢复重跑、收口重扫
  命同键时由 `message.send` 的 memo 短路（`done:` 不重发；`intent` 态按既有 fail-closed 口径记失败、不重发）。
  实现另在发送前检查判定 Run 的账本是否已有 `report.*` 事件（含仅 `report.requested` 的丢失窗口），已评估即
  不再发送（§11）。
- **投递失败不重试**（Q4=A）：`no_adapter`、发送错误、hook deny、preflight 拒绝、`intent` 未知态均落账本
  `report.failed`，不改 run 终态与恢复记录状态。不复用 `Orchestration::Delivery`——该面绑定 commitments 的
  `reminders` 与升级预算，回执没有提醒升级语义。
- 账本三事件，挂在判定回执的那次 Run id 下：`report.requested`（评估通过、发送前落）、`report.sent`、
  `report.failed`。载荷只含状态、幂等键、渠道 / 账号 id 与稳定错误码；**不落正文、目标地址与凭据**。
  `report.requested` 之后没有终事件，即「回执丢失」的可查证据。
- 账号在装载后被移除或适配器未就绪：运行期按 `no_adapter` 落 `report.failed`，不回溯装载期校验，
  也不静默改投默认账号。

### 4.5 装载期校验（Q5=A）

- `DSL::Validator.validate` 增参接收账号解析器（渠道类型 → 已配置账号 id），gateway 以
  `Config#account_ids` 注入；`WorkflowDirectory.scan`、`WorkflowWriter#parse_source` 两条直接路径与 gateway 的
  `load_workflows` / `WorkflowReloader` / `WorkflowWriter` 装配同步改。新增参数不得带「放行」缺省：
  调用点遗漏应表现为校验失败或编译错误，而不是跳过账号校验。
- 校验项，任一不满足即该 workflow 整条拒绝（fail-closed：不注册触发器、不落盘）：
  1. `report` 须为 mapping，键限于 `on` / `channel` / `account` / `peer` / `template`；
  2. `on` 为闭集子集、非空、无重复；
  3. `channel` / `account` 命中账号解析器的结果（`account_ids(channel)` 含 `account`）；
  4. `peer` / `template` 非空；`template` 不超过 4000 字符。
- 错误定位形如 `workflow.<id>.report.<field>: …`；经 `workflows.create` / `workflows.update` 写命令与
  热更新同样被拒。
- `enabled: false` 的 workflow 不校验 `report`（沿用 disabled 先于校验的既有顺序）。

### 4.6 与审批、hook 门面的关系

- **免审批即现状语义**：`message.send` 是 `SideEffect::NetWrite`，L3 门只对 `Irreversible` 生效，
  workflow 路径的 `ToolContext` 不带审批；回执不新增豁免，也不新增审批。
- 回执不豁免任何既有闸：`tool.call.before`、preflight 规则闸、`message.sending` gate（插件可 deny 或改写正文）
  照常生效，被拒即 `report.failed`。
- 回执的目标 peer 是 workflow 作者声明的固定值，非模型动态决定；workflow 声明不扩权。

### 4.7 兼容与迁移

- `report` 是可选块；无 `report` 的 workflow 行为不变，存量配置无需迁移。
- `task.end` hook（M3-WP5）照旧发出，回执不新增 hook 事件；插件仍可自行订阅 `task.end` 做旁路通知。
- 新增账本事件三个与 memo 键一族（`tool-send:report:…`）；不新增表与迁移。
- 装载期账号校验与运行期通道解析是两个时点：`report` 通过装载期校验不保证运行期可达（§4.4）。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/07-orchestration.md` §7.6 | 字段表增 `report` 行；新增「运行回执 `report`」说明段（闭集、缺省、恢复时序、幂等键） |
| `spec/07-orchestration.md` §7.3 | 幂等说明补 `report:${trigger.event_id}:${status}` |
| `spec/07-orchestration.md` §7.6 示例 | 一则带 `report` 块的 workflow |
| `examples/` | 一则带 `report` 的示例 workflow |
| `unattended-recovery.md` §10 | 补一句边界：恢复收口后的终态回执归本契约 |
| `CHANGELOG.md` | `[Unreleased]` 条目 |

## 6. 验收口径

每条可在隔离实例复现（假渠道适配器、脚本化失败、恢复派发器的时钟盒注入）：

- E1 无 `report` 块的 workflow：装载、执行、终态与账本与引入前逐项一致（全量 spec 对照组）。
- E2 `on` 含 `done` 的 run 落 `done` → 恰一封回执，正文为模板渲染结果；`on` 为缺省时 `done` 不出站。
- E3 动作失败且无活动恢复记录（`permanent` / 未分类 / `recovery.enabled: false` / 未装配恢复）→
  终态落定后立即报 `failed`，正文含 `run.failed_action` 与 `run.error`；`on` 不含 `failed` 时不出站。
- E4 动作失败且落了活动恢复记录 → 原 Run 与各次 Attempt 的 `failed` 均不出站；
  Attempt 成功收口时 `on` 含 `done` 则恰一封 `done`，全谱系无 `failed` 回执。
- E5 预算耗尽转 `needs_attention`、进入 `waiting_user` 期间 → 不出回执；
  用户跳过 / 取消收口后恰一封 `failed`（谱系最近 Run 为 `stopped` 时为 `stopped`）。
- E6 用户 `/stop` 使 Run 落 `stopped`、且无活动恢复记录 → 立即报 `stopped`。
- E7 同一事件的重放、恢复重跑、收口重扫命同一幂等键 → 不双发；不同状态各至多一封。
- E8 模板只替换七个变量；未命中的 `${...}` 原样保留且投递成功；`run.error` 截断生效。
- E9 出站不可达（`no_adapter`）、发送失败、hook deny、preflight 拒绝 → 账本有 `report.failed`，
  run 终态与恢复记录状态不变，不重试。
- E10 装载期拒绝：`on` 含 `cancelled` / `interrupted` / `expired` 或未知值、`on` 为空或重复、
  `channel` / `account` 未配置、`peer` / `template` 为空、模板超长、未知键；
  经 `workflows.create` / `workflows.update` 与热更新同样被拒，错误定位到 `workflow.<id>.report.<field>`。
- E11 账本三事件 `report.requested` / `report.sent` / `report.failed` 齐全；载荷不含正文、目标地址与凭据。
- E12 回执经与手写 `message.send` 相同的 hook 门面（`message.sending` 可 deny / 改写正文），不经 L3 审批。
- E13 文档同步：`spec/07` §7.6 字段表有 `report` 行与回执说明段，§7.3 有回执幂等键，
  示例可被装载校验通过。
- 对照组：手写 `message.send` 动作、恢复派发与手工 replay、`NotificationDelivery`、`task.end` hook 不回归。

## 7. 工作包切片（M11.4）

2026-12-20 排入 M11 · v0.9.0 子期 M11.4（M11.3 已由同日先入排的 #949 占用），期子卡 #963；
WBS 见 [m11-workflow-report-channel.md](../plan/wbs/m11-workflow-report-channel.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | `report` 块解析与装载期校验：终态闭集、出站账号 fail-closed、`Validator` 签名扩展与调用点同步 | 0.5–1 pd | #964 |
| WP2 | Engine 终态回执：终态挂钩、模板渲染、内部 `message.send` 投递、幂等键与账本三事件 | 1–1.5 pd | #965 |
| WP3 | 恢复收口回执：活动恢复记录暂缓、收口后按原 Run 粒度单报、与 #832 用户处置终态的接线 | 1–1.5 pd | #966 |
| WP4 | 契约与文档回写：spec 07 字段表与示例、`unattended-recovery.md` §10 边界、CHANGELOG | 0.5–1 pd | #967 |
| WP5 | 独立验收：E1–E13、故障注入、对照组与 v0.9.0 门禁增补 | 1–1.5 pd | #968 |

合计 4–6 pd。WP1 → WP2 → WP3 → WP4 → WP5，GitHub 原生 `blocked_by`；
跨期边 #904、#905（M10.4）→ WP1，#832（M10-WP4）→ WP3。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-20 Maintainer 指令「通过，排 M11」，判 accepted-design。研判评论所列 Q1–Q5 均取建议项，
五项未经 Maintainer 逐项指定，按整体通过取建议项；提案原列而研判未改动的三项维持提案建议。
§4.3 的收口状态映射、§4.4 的账本三事件与「先回执后收口」顺序、§4.5 的未知键拒绝与长度上限
由 Scribe 按研判展开，属建议项的落地细化而非新增裁决；如需改动在裁决评论下追加说明，Scribe 据此修订。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | `on` 终态闭集 | B：`done / failed / stopped`，缺省 `[failed, stopped]`；`cancelled` / `interrupted` 为恢复待裁决态不进闭集，`expired` 不是 Run 终态 |
| Q2 | 恢复 Attempt 的二次报告 | B：有活动恢复记录时暂缓，恢复收口后按原 Run 粒度报一次 |
| Q3 | 模板占位语法 | A：统一 `${...}`，不保留 `{{...}}` |
| Q4 | 投递失败 | A：只落 ledger `report.failed`、不重试；不复用 `Orchestration::Delivery` |
| Q5 | 装载期 fail-closed 校验 | A：扩展 `Validator.validate` 签名接入 `Config#account_ids`，调用点同步改 |
| 提案 Q2 | 模板集范围 | 最小集；动作间数据流与 payload 注入另案 |
| 提案 Q3 | 字段位置 | workflow 级 `report` 块，不做 `run.report` 工具 |
| 提案 Q4 | 审批 | 免审批——`NetWrite` 不过 L3，现状语义，不新增豁免 |
| 提案 Q5 | 幂等键 | `report:${trigger.event_id}:${status}` |

评审请留意四处落地细化（均在上文标注）：`needs_attention` / `waiting_user` 期间不出回执（§4.3）；
用户处置收口的状态映射（§4.3）；账本三事件与「先回执后收口」（§4.4）；`report` 块未知键拒绝、
模板长度上限与 `run.error` 截断（§4.1、§4.2、§4.5）。

## 9. 风险与兼容性

- **即时回执的丢失窗口**：终态落库与发送之间进程崩溃，该回执不再补发（Q4=A 不重试）；
  账本留 `report.requested` 而无终事件，可查不可补。
- **`needs_attention` / `waiting_user` 期间无回执是设计选择**：其通知由 #832 交付；#832 未交付前这两态
  没有出站通知，回执也暂缓，失败只有库内证据。M11.4-WP3 以 #832 为跨期前置即为此。
- **回执正文经外部渠道出站**：`run.error` 来自工具错误串。内置工具的错误串须由实现核对不含凭据与实参；
  插件工具的错误串不受本契约控制，文档明示，模板作者自行决定是否带 `run.error`。
- **两个时点的账号事实**：装载期校验通过不保证运行期可达；账号被移除后回执落 `report.failed`，
  不静默改投默认账号。
- **与 M10.4 同改装载与写命令路径**：`WorkflowDirectory` 与 `WorkflowWriter` 正由 M10.4（#904–#909）调整；
  M10.4 先于 M11，WP1 以跨期 `blocked_by`（#904、#905）表达，在其单文件判定入口上接账号解析器，
  不并行改同一批文件。
- **cron 触发器在运行中的 gateway 不 fire**（#952，open）：E2 的端到端走查须待 #952 修复，或在 spec 内
  直接驱动 Engine；未跑通不得宣称 cron 回执可用。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。

## 10. 未验证与来源

- 代码事实核实：2026-12-20，macOS arm64，origin/main `22d842b`；源码阅读。
- 未实测：回执在 email / lark / wecom / tui 的真实出站、恢复收口回执在崩溃窗口的行为、cron 触发链路；
  本文为设计定稿而非实现验证，实现后由 M11.4-WP5 按契约 §6 复跑。
- 源码依据：`src/orchestration/engine.cr`、`src/orchestration/dsl/dsl.cr`、
  `src/orchestration/recovery_dispatcher.cr`、`src/orchestration/recovery_decision.cr`、
  `src/orchestration/triggers/triggers.cr`、
  `src/orchestration/workflow_directory.cr`、`src/orchestration/reload/workflow_reloader.cr`、
  `src/orchestration/delivery.cr`、`src/orchestration/ledger.cr`、
  `src/platform/store/store.cr`、`src/platform/store/run_recovery_store.cr`、`src/platform/config/schema.cr`、
  `src/platform/cli/gateway_hooks.cr`、`src/admin/service/workflow_writer.cr`、`src/tools/executor.cr`、
  `src/tools/registry.cr`、`src/channels/registry.cr`、`src/channels/tui/bridge.cr`。

## 11. 实现偏差与口径回写（M11.4-WP4 #967）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3 记录 WP1–WP3 实现相对契约的偏差与运行口径，
供 M11.4-WP5 验收对账：

- **评估屏障与账本锚定**（#965/#966）：`ReportDelivery` 发送前先查判定回执的那次 Run 的账本——已有任意
  `report.*` 事件（含仅 `report.requested` 的丢失窗口）即视为已评估、不再发送也不重试；跨 Run / 重放去重仍由
  `message.send` memo 键 `report:${trigger.event_id}:${status}` 承担。`report.requested` 写失败则不发送；
  `report.sent` / `report.failed` 写失败只保留 `report.requested`。账本载荷 `report.requested` / `report.sent`
  为 `status` / `idempotency_key` / `channel` / `account` 四键，`report.failed` 另加 `error_code`
  （工具失败取稳定错误码，异常取 `send_failed`）；不落正文、目标地址与凭据。
- **崩溃循环重启上限的账本占位**（#965）：存储层 `recover!` 置 `failed` 的 `restart limit exceeded` 在
  `resume_interrupted` 末尾评估，先以单条 `ledger_append_once` 写 `run.restart_limit_exhausted` 占位
  （`restart_count`），再按同一规则发 `failed` 回执；仅对本次 Engine 已注册 workflow 生效，异常为
  `restart limit exceeded`、无 `failed_action`。该 `run.*` 事件不属于三事件 `report.*`。
- **用户处置收口回执时序**（#966）：Attempt `done` 收口先回执后 `complete_run_recovery`；用户 `skip` / `cancel`
  的 `skipped` / `superseded` 经 `RunRecoveryStoreMethods#transition_run_recovery` 落库后的
  `Store#on_run_recovery_terminated` 回调发回执（先落库后回执）。因此该路径若在落库后、回执前崩溃，回执不再
  补发（与即时回执丢失窗口同口径）；投递失败只落 `report.failed`、不改终态。回调由 `RecoveryDispatcher`
  初始化时安装到 Store 单一回调位。
- **活动恢复记录与坏 payload 判定**（#966）：`active_run_recovery_for?` 按原 Run 匹配四持久态 + `claimed`
  的恢复记录（跨 action）；任一活动记录 payload 解析失败即 fail-closed 视作存在，暂缓该 Run 回执；账本读取或
  活动记录查询异常同样 fail-closed（暂缓 / 不发送）。
- **恢复收口失败事实**（#966）：`run.failed_action` 取恢复记录 payload 的 `action_id`；`run.error` 取谱系内最近
  一次 `failed` Run 的 `tasks.result` 原文（`stopped` 收口时取最近 failed Run），渲染时截断 500 字符；`run.id`
  为收口所依据的 Run（`done` 为成功 Attempt；用户处置为谱系最近 Run），账本三事件挂在该 Run id 下。
- **`report.on` 的 YAML 1.1 键归一**（#964）：未加引号的 `on:` 会被 YAML 1.1 解析为布尔键 `true`，解析器将其
  归一为 `on`（与引号写法等价），故契约示例中的 `on: [failed, stopped]` 可直接装载。
