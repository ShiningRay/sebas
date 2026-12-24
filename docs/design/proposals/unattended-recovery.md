# 无人值守任务自动恢复：结构化错误、持久恢复与结果对账（Proposal）

> 状态：**accepted**（2026-12-15 定稿）；实现排期 M10，工作包见
> [plan/wbs/m10-unattended-recovery.md](../plan/wbs/m10-unattended-recovery.md)。
> Tracking：[Proposal #827](https://github.com/ShiningRay/sebas/issues/827)；
> [期父卡 #828](https://github.com/ShiningRay/sebas/issues/828)；
> [裁决评论](https://github.com/ShiningRay/sebas/issues/827#issuecomment-7729088858)；
> [研判评论](https://github.com/ShiningRay/sebas/issues/827#issuecomment-7728183647)。
> 关联：[spec/07-orchestration.md](../spec/07-orchestration.md)、
> [commitments-calendar-integration.md](commitments-calendar-integration.md)、
> #68（已合入的 Run 恢复基座）、#252（独立的 SessionScheduler 重试）、
> #824（独立的 Provider 默认重试配置）。
> 修订记录：2026-12-15 初稿并按 Maintainer 裁决定稿，排入 M10 · v0.8.0；
> 2026-12-24 §10 补恢复收口终态回执的边界指引（#967）。

## 1. 背景与问题

Personal Agent 多数时间无人值守。Provider 已有单次补全重试与备用模型，编排也已有
intent、phase checkpoint、memo、lease、崩溃恢复和 `restartLimit`。但普通动作返回错误后，
Engine 仍直接写入 `failed:` memo 并终结 Run；源码明确把失败重试交给上层，而这个上层
尚无持久实现。

现状不是“所有恢复机件都要从零新建”：

- `ToolResult.interrupted` 已表达部分结果未知，但消费者仍依赖字符串前缀。
- `tasks.parent_id` 可承载 Attempt 谱系；`occurrences` 已有到期时间、原子 claim 和租约过期回收。
- `RunRecovery` 已有恢复裁决纯函数先例；replay 已有新 Run id 与原 trigger scope。
- Calendar projection 已有同幂等键重试与 attempt 计数；NotificationDelivery 已与目标完成解耦。
- 无人值守审批默认 deny、hardline 和 `outcome_unknown` 禁盲重放均为必须保留的安全边界。

M10 的增量是把上述机件接成一条通用 workflow Run 恢复链，而不是另造竞争性调度或副作用系统。

## 2. 已裁决事项

| 编号 | 定稿结论 |
|---|---|
| Q1 | 复用 `tasks.parent_id` 与 `occurrences` 扩展，不新建 RecoveryCase 表 |
| Q2 | 首阶段只接 workflow Run；#252 保持独立，不接 SessionScheduler |
| Q3 | 先开放安全动作；幂等写须故障注入证明后再开放 |
| Q4 | 首期不开放 `waiting_approval`；`waiting_user` 只承载补凭据与补信息 |
| Q5 | 预算耗尽时 Run 保持 `failed`，目标进入 `needs_attention`，不新增 Run 终态词 |
| Q6 | 无 `reconcile` 能力且结果未知时等待用户，不得假装已对账 |
| Q7 | 仅内置 `transient + replay: safe` 的安全错误默认自动恢复；未标注与未知错误 fail-closed |
| Q8 | Provider / Action / Intent 各有次数预算并共享最终 deadline；不做全局预算求解器 |

## 3. 目标与非目标

目标：

- 一次 Attempt 失败不直接放弃用户目标；安全短暂故障可在有限预算内自动恢复。
- 进程重启后恢复计划仍有效，重复扫描和并发 worker 不会生成竞争 Attempt。
- 原 Run、memo 与账本保持可审计，任何 Attempt 都复用原副作用幂等作用域。
- 需要用户时停止无效重试；条件满足后可从原恢复记录继续。
- 未知外部效应先对账；不能对账时明确等待用户，不猜测成功或失败。
- 用户能看到待处理项、已完成进度、失败原因、下次重试时间与适用操作。

非目标：

- 不做无限重试、任意整 Run 盲重放或跨层统一重试开关。
- 不让 LLM 决定是否重复未知副作用，不绕过审批、hardline 或工具白名单。
- 不承诺所有第三方工具支持幂等或结果对账。
- 不改 #252、#824 的独立范围，不在 M10 接 Agent turn 或 SessionScheduler。

## 4. 结构化工具错误

`ToolResult` 保留 `ok / output / error / digest`，新增稳定 `code`、`category` 与可选
`retry_after`。`category` 闭集：

| category | 含义 | 自动恢复资格 |
|---|---|---|
| `transient` | 限流、临时不可用、明确未产生未知效应的传输失败 | 还须满足 replay、幂等和预算条件 |
| `permanent` | 参数、权限、业务规则或确定性拒绝 | 无 |
| `needs_user` | 凭据失效、缺少信息或需要用户选择 | 只进入 `waiting_user` |
| `outcome_unknown` | 请求可能已生效，但结果无法确认 | 只可 reconcile 或等待用户 |

契约：

- `ToolResult.interrupted` 映射为 `outcome_unknown`，不再要求消费者解析 `interrupted: ` 前缀。
- 旧错误工厂保留兼容；未分类错误不具自动恢复资格，禁止从自由文本猜“应该安全”。
- `task.end.error.code` 使用同一稳定码；人类可读消息与机器分类分离。
- 错误详情、hook 和日志必须脱敏，不新增响应正文、secret 或完整敏感参数采集。

## 5. 目标、恢复记录与 Attempt

```text
用户目标 / 原 workflow Run
  └─ 恢复 occurrence：retry_wait / waiting_user / reconciling / needs_attention
      └─ Attempt Run：每次执行均有独立终态、memo 与账本
```

- 恢复记录是调度与处置状态，不是新的 Run 终态，也不强迫所有 Run 变成 Commitment。
- `tasks.parent_id` 连接 Attempt 与原 Run；既有 `replay_of` 和 attempt 计数字段继续保留。
- 恢复身份按原 Run 与失败 action 确定性派生，同一组合至多一条活动恢复记录。
- `due_at` 表示下次自动检查时间；`claim_expires_at` 与既有原子 claim 保证单执行者。
- 原 Run 的 `failed` 或 `outcome_unknown` 不被后续 Attempt 清除；成功属于新 Attempt。

状态语义：

| 状态 | 进入条件 | 离开条件 |
|---|---|---|
| `retry_wait` | 可自动恢复且尚未到期 | 到期被原子 claim，或用户取消/跳过 |
| `waiting_user` | 需要补凭据、补信息或无法自动对账 | 条件满足后显式 resume，或取消 |
| `reconciling` | 有确定对账能力且效应未知 | applied / not_applied / unknown 的裁决完成 |
| `needs_attention` | 预算耗尽、deadline 风险或需用户裁决 | 用户 retry / skip / cancel |

## 6. 确定性恢复裁决

恢复策略是纯函数。输入至少包含：结构化错误、动作 `replay`、幂等键、checkpoint、
Attempt 次数、elapsed、最终 deadline、`retry_after` 和可用 reconcile 能力。

输出闭集为 `retry_later / wait_user / reconcile / needs_attention / fail`。判定顺序：

1. `outcome_unknown`：有可靠 reconcile 则 `reconcile`，否则 `wait_user`；不得直接 `retry_later`。
2. `needs_user`：进入 `wait_user`，不消耗自动 Attempt。
3. `permanent`：保持失败，不做无意义重试。
4. `transient`：只有 Q7 安全条件或后续已批准的幂等写条件成立，才可进入退避计算。
5. 次数、elapsed 或 deadline 耗尽：Run 保持失败，恢复记录转 `needs_attention`。
6. 未标注 replay、未知错误码、证据不足或并发归属不清：fail-closed。

## 7. 分层预算与时间

Provider、Action、Intent/Checkpoint 是三个独立层次：

- Provider 处理秒级单次补全；#824 只影响这一层。
- Action 处理分钟级安全或幂等动作；默认总 Attempt 为 3 次，含原 Run。
- Intent/Checkpoint 处理小时级或条件驱动的目标重估，不扩大 Action 次数。

Action 默认起始退避 30 秒、上限 15 分钟、max elapsed 2 小时，指数增长并加抖动。
合法 `retry_after` 可以延后本次唤醒，但不能越过共享最终 deadline。任何层到期后，
不得再安排新等待或新 Attempt；预算不能通过切换 Run id 重置。

workflow 可声明有限预算与显式禁用安全恢复。缺省配置只对 Q7 安全集合生效；
未标注动作保持原行为。M10 不做全局费用优化或自动扩预算。

## 8. Attempt、幂等与并发

- Engine 先保存原失败 Run、memo 与账本，再建立恢复记录；不得“洗白”原 Run 后原地重跑。
- 新 Attempt 复用 replay run id、原 trigger scope 与 `tasks.parent_id`，副作用幂等键逐字稳定。
- 自动 Attempt 必须满足现有 replay 前置。需要跨越的历史 effectful 动作缺稳定键时，
  不得自动整 Run 重放。
- 到期扫描、崩溃恢复与手工 replay 共用恢复服务及原子 claim；同一记录只有一个执行者。
- Attempt 创建前后各写入点使用确定性 id 和回读对账。崩溃留下的中间态不得被当作成功。
- 已完成安全动作可以重放；已有副作用只能经 checkpoint、memo、幂等键或对账证据去重。

## 9. 等待用户与审批边界

`waiting_user` 只处理补凭据与补信息。凭据更新或信息补齐后，恢复服务从原记录继续，
不复制用户目标，也不重跑已完成效应。

M10 不新增 `waiting_approval`。现有无人值守默认 deny、审批超时、hardline、展示不全
deny-only 均保持不变。需要审批的动作不能借恢复、重计划或新 Attempt 自动放行。

## 10. 管理面与通知

只读面提供 `recoveries.list / recoveries.get`；写面提供 `resume / retry / skip / cancel`，
全部经同一恢复服务、鉴权和 guarded transition。展示层不得绕过服务直写 SQLite。

`needs_attention` 至少展示：目标摘要、最近 checkpoint、稳定错误码、已尝试次数、
下一动作与 deadline。`skip/cancel` 不伪报原 Run 成功，终态后不得再自动派发。

只在以下迁移通知：进入 `waiting_user`、无法自动对账、预算耗尽、deadline 风险。
同一目标与原因去重或合并；状态不变时不重复提醒。通知包含进度、原因、已采取动作、
下次时间与适用操作。NotificationDelivery 的结果不反推目标完成。
恢复收口（Attempt `done` 或用户 `skip` / `cancel`）之后的 workflow 终态回执（`report` 块）不归本节：
其与恢复的时序、闭集与幂等键归 [workflow-report-channel.md](workflow-report-channel.md) §4.3。

## 11. 结果对账与幂等写

工具可选实现 `reconcile`，返回：

| 结果 | 含义 | 后续 |
|---|---|---|
| `applied` | 有确定证据证明目标效应已生效 | 记录证据，通过新 Attempt 流程继续 |
| `not_applied` | 有确定证据证明效应未发生 | 仅在原重试条件满足时重试该动作 |
| `unknown` | 无足够证据 | 等待用户，不自动重放 |

对账不得覆盖原 Run 审计。`not_applied` 不允许跳过失败动作直接执行后续动作。
远程服务没有可靠回执时，必须返回 `unknown`，不能以“调用没有报错”推断 applied。

写动作只有明确声明幂等、携带稳定键且错误可恢复时才开放自动重试。M10 用本地假服务
和至少一个现有幂等写路径做参考实现，不据此宣称所有渠道均已支持。

## 12. 受控重计划

LLM 可生成结构化“失败解释 + 重计划建议”，输入只含脱敏错误、允许的 checkpoint 摘要、
工具元数据与剩余预算。模型不获得重复副作用的裁决权。

- retry、reconcile 与预算仍由 §6 纯函数决定。
- 仅包含既有安全动作的建议可在原权限校验后执行。
- 新增或改变 effectful 动作必须形成用户确认建议，不得静默应用。
- 工具白名单、审批、hardline、执行身份和幂等键均不可由模型修改。

## 13. 可观测性与故障矩阵

账本至少记录：恢复创建、裁决结果、退避、claim、Attempt 创建、等待用户、对账、
预算耗尽、用户操作和通知去重键。日志不记录 secret 或完整敏感响应。

必须注入的故障：

- 到期前、Attempt 创建前、创建后未回写、执行中、结果落库前分别强杀。
- 两个 worker 同时扫描同一到期记录，以及自动恢复与手工 replay 竞争。
- 原效应已生效但响应丢失，回执已落库与未落库两种窗口。
- 次数、elapsed、deadline 分别耗尽，通知渠道失败与重复通知。
- LLM 建议重复未知效应、越权工具或新增未批准 effectful 动作。

## 14. 兼容、安全与隐私

- 未标注动作、未知错误和未启用的新能力保持原行为；Q7 安全集合是唯一默认变化面。
- Provider 重试、#252 和 #824 不得因 M10 出现语义回归。
- 所有管理写命令鉴权；所有恢复写路径复用 lease/claim 与审计。
- 通知、投影和 LLM 输入均执行脱敏，Delivery 不污染目标状态。
- 本地假服务只能证明协议与恢复逻辑，不能替代外部服务真机声明。

## 15. 验收主线

1. 安全动作两次 transient 后第三次成功，中途重启不丢恢复计划。
2. 永久 401 不做无效重试，凭据更新后可从原记录继续。
3. 未知效应不自动重复；applied / not_applied / unknown 三路径均正确。
4. 原 Run、memo、账本与幂等作用域在全部 Attempt 中可审计且稳定。
5. 扫描、崩溃恢复和手工操作并发时只有一个执行者。
6. 预算耗尽进入 `needs_attention`，同因不重复通知。
7. 等待用户不占执行 worker，恢复后权限与审批不变。
8. 通知失败不改变目标或 Run 状态。
9. 未标注存量工作流与 Provider 重试行为无回归。

详细包级验收见 [plan/wbs/m10-unattended-recovery.md](../plan/wbs/m10-unattended-recovery.md)，
期级证据归 `docs/design/review/m10-gate.md`。

## 16. 工作包与排期

M10 · v0.8.0 共 7 个实现包、16–24 pd，期父卡 #828：

- #829 M10-WP1 结构化工具错误与兼容迁移。
- #830 M10-WP2 恢复裁决、持久状态与只读投影。
- #831 M10-WP3 安全动作自动恢复与 Attempt 接线。
- #832 M10-WP4 等待用户、needs_attention 与通知处置。
- #833 M10-WP5 幂等写恢复与结果对账。
- #834 M10-WP6 受控重计划与跨层期限。
- #835 M10-WP7 故障注入、端到端验收与 v0.8.0 门禁。

依赖为 #829 → #830 → #831 → #832 → #833 → #834 → #835。
M10 排在 M9 之后；挂 milestone 不代表可绕过 active milestone 或开工三闸。
