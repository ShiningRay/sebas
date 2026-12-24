# development-plan M11.4 · workflow 运行回执通道：cron/webhook run 终态的可配置回报出口（4–6 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M11 全渠道外部对话](m11-external-conversations.md)
> ｜ [M11.2 AMF 与批量导入](m11-agent-manifest-import.md)
> ｜ [M11.5 transcript 全文检索](m11-transcript-full-text-search.md) ｜ [M11.6 动态压缩](m11-compaction-token-trigger.md) ｜ [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[workflow-report-channel.md](../../proposals/workflow-report-channel.md)；
> Proposal [#948](https://github.com/ShiningRay/sebas/issues/948) 已 accepted-design 并排入 M11。
> 期子卡 #963。
> 实现进度（2026-12-24）：WP1 #964（PR #1184）、WP2 #965（PR #1188）、WP3 #966（PR #1194）、
> WP4 #967（PR #1196）已合入；WP5 #968（PR #1222）完成隔离实例 E1–E13、故障注入与对照组验收
> （证据见 [m11-gate.md](../../review/m11-gate.md) M11.4 段）；五包合计 4–6 pd 不变。

## 1. 范围与裁决

M11.4 让 workflow run 的结果有出口（#948 研判确认的缺口与三处事实修正）：一段与 `recovery` 同层的 `report`
声明，按 `${...}` 模板最小集渲染 run 终态与失败摘要，合成一次内部 `message.send` 发到声明的出站账号；
与自动恢复的时序有确定口径——有活动恢复记录时暂缓，恢复收口后按原 Run 粒度报一次。
Maintainer 2026-12-20 指令「通过，排 M11」。

- 终态闭集（Q1=B）：`on` 取 `done / failed / stopped` 的非空子集，缺省 `[failed, stopped]`；
  `cancelled` / `interrupted` 是恢复待裁决态，`expired` 不是 Run 终态，均不进闭集。
- 恢复时序（Q2=B）：有活动恢复记录时该谱系的 Run 终态不回执；恢复收口时回执一次——
  记录 `done` 报 `done`，用户跳过 / 取消按谱系最近 Run 终态报 `stopped` 或 `failed`。
- 模板语法（Q3=A）：占位统一 `${...}`，只替换七个变量，未命中原样保留。
- 投递失败（Q4=A）：只落 ledger `report.failed`、不重试，不改 run 终态与恢复记录状态；
  不复用 `Orchestration::Delivery`。
- 装载期校验（Q5=A）：`DSL::Validator.validate` 增参接入 `Config#account_ids`，调用点同步改，
  `channel` / `account` 未配置即整条拒绝。

非目标：动作间数据流（`${<action>.result}`）与 webhook payload 注入、`cancelled` / `interrupted` 的回执、
run 中间态推送与前端横幅、恢复 `waiting_user` / `needs_attention` 的出站通知、`run.report` 内置工具、
回执重试与升级、fork 路径的 `join.report`。

边界：

- 研判 Q1–Q5 按建议项落地，未经 Maintainer 逐项指定；收口状态映射、账本三事件与「先回执后收口」顺序、
  `report` 块未知键拒绝与长度上限由 Scribe 按研判展开（契约 §8）。如需改动在裁决评论下追加说明，
  Scribe 据此修订本文件与工作包。
- 免审批是现状语义（`message.send` 为 `SideEffect::NetWrite`，L3 门只拦 `Irreversible`），不新增豁免；
  回执不豁免任何既有 hook 门面与 preflight 规则。
- 现有 M11-WP1–WP7（#923）与 M11.2 六包（#161）名称、卡不动，M11 标题不改。M11.4 的 Automation order
  取 `[11, 4, n]`，排在 `[11, 0, n]` 与 `[11, 2, n]` 之后（`[11, 3, n]` 归同日先入排的 #949）；
  不改变当前 active 主线。
- M11.4 五包因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #832（M10-WP4 等待用户、needs_attention 与通知处置） | M11.4-WP3 开工前 | 原生 `blocked_by` 跨期边；用户处置终态 `skipped` / `superseded` 的写入口在 #832，收口回执挂其后 |
| #831（M10-WP3 安全动作自动恢复与 Attempt 接线，2026-12-19 合入 `55dd390`） | 已交付 | 恢复派发器、恢复记录状态机与 Attempt 谱系；复用基座，不建跨期 blocked_by |
| #711（M9.2-WP4 `runs.replay`）、#710（M9.2-WP3 `/stop`） | 已交付 | replay run id 与 trigger scope；协作式取消落 `stopped` |
| #904（M10.4-WP1 单文件判定单一真源）、#905（M10.4-WP2 写前查重与写后对账） | M11.4-WP1 开工前 | 原生 `blocked_by` 跨期边；三包同改 `WorkflowDirectory` 与 `WorkflowWriter`，WP1 在其单文件判定入口上接账号解析器 |
| #952（cron 触发器在运行中的 gateway 不 fire） | M11.4-WP5 端到端走查前 | 未修复则 E2 在 spec 内直接驱动 Engine，不宣称 cron 回执可用 |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| 外部依赖 | 无 | 验收用隔离实例、假渠道适配器与时钟盒注入 |

#832 与 M10.4 的 #904 / #905 尚未开工。它们若调整拆包，M11.4 的跨期边与 WP1 的接入点随之更新。

## 3. 工作包

### M11.4-WP1 `report` 块解析与装载期校验：终态闭集、出站账号 fail-closed 与 Validator 签名扩展（0.5–1 pd，#964）

- 目标：`report` 块有唯一的解析与校验入口；非法声明在触发器注册与写命令落盘之前被拒。
- 范围：DSL 增 `ReportPolicy`（`on` / `channel` / `account` / `peer` / `template`）与 `Workflow#report`
  可选字段，与 `recovery` 同层；块须为 mapping、未知键拒绝、类型错误定位到 `workflow.<id>.report.<field>`；
  `on` 闭集 `done / failed / stopped`、非空、无重复，缺省 `[failed, stopped]`；`Validator.validate` 增参接收
  账号解析器（无「放行」缺省），`channel` / `account` 须命中 `account_ids(channel)`，`peer` / `template` 非空、
  模板不超过 4000 字符；`WorkflowDirectory.scan`、`WorkflowWriter#parse_source` 与 gateway 的 `load_workflows` /
  `WorkflowReloader` / `WorkflowWriter` 装配同步接入 `Config#account_ids`。
- 交付物：解析、校验、调用点接入、spec。
- 依赖：#904、#905（M10.4）。
- 验收：契约 §6 的 E1（解析层与对照组）、E10；`enabled: false` 的 workflow 不校验 `report`。

### M11.4-WP2 Engine 终态回执：模板渲染、内部 message.send 投递、幂等键与账本（1–1.5 pd，#965）

- 目标：Run 终态落定后按声明发出恰一封回执；无 `report` 块的 workflow 行为零变化。
- 范围：Engine 增可选终态挂钩（nil = 不接，行为与现状一致），覆盖 `done`（`complete_task` 后）、`failed`
  （`action_failed` 在恢复挂钩之后，及 `execute_phases` 内三处 `fail_task`、`resume_interrupted` 之后存储层
  置 `failed` 的崩溃循环终止）、`stopped`（`stop_cancelled_run`）；渲染器纯函数——`${...}` 七变量最小集、
  未命中原样保留、`run.error` 取失败消息截断 500 字符；以 `report:${trigger.event_id}:${status}` 为幂等键
  合成一次内部 `message.send`，经 `Tools::Executor#run` 复用通道解析、memo、hook 门面与副作用记账；
  账本三事件 `report.requested` / `report.sent` / `report.failed`，载荷不落正文、目标地址与凭据；
  投递失败不重试、不改终态；gateway 装配经 `gateway_hooks` 的 `wire_*` 模块，不进 `gateway.cr` 主体。
- 交付物：终态挂钩、渲染器、回执投递、账本事件、装配、spec。
- 依赖：M11.4-WP1。
- 验收：契约 §6 的 E2、E3（无活动恢复记录）、E6–E9、E11、E12。
- 实现记录（2026-12-24，#965）：已落地 `ReportDelivery`、稳定 `run_id` 与 Engine 终态挂钩，覆盖
  `done`、`stopped`、无活动恢复记录的失败、动作失败恢复后拒绝重试 / 丢失领取以及崩溃循环重启上限；
  投递经 `Tools::Executor` 复用通道解析、memo 与 hook 门面，账本记录
  `report.requested` / `report.sent` / `report.failed`。重启上限用单条
  `Store#ledger_append_once` 原子占位，避免多恢复 worker 重复发报。
  活动恢复记录的暂缓与收口回执仍归 WP3（#966）。

### M11.4-WP3 恢复收口回执：活动恢复记录暂缓与收口后按原 Run 粒度单报（1–1.5 pd，#966）

- 目标：有活动恢复记录的谱系只在恢复收口后报一次，不出现「failed 之后又 done」的双报。
- 范围：终态评估时按原 Run 判定是否存在活动恢复记录（四个持久恢复态或 `claimed`），存在即暂缓；
  `RecoveryDispatcher` 在 Attempt `done` 收口时以 `done` 回执——先回执后 `complete_run_recovery`，
  回执幂等由键保证，投递失败不阻塞收口；用户处置收口（#832 的 skip / cancel → `skipped` / `superseded`）
  按谱系最近 Run 终态回执——`stopped` → `stopped`，其余 → `failed`，失败事实取恢复记录 payload 的
  `action_id` 与该失败 Run 的 `tasks.result`；`needs_attention` / `waiting_user` 期间不出回执。
- 交付物：暂缓判定、收口回执、与 #832 用户处置终态的接线、spec。
- 依赖：M11.4-WP2；#832（M10-WP4）。
- 验收：契约 §6 的 E3（有活动恢复记录）、E4、E5、E7；收口前后强杀的故障注入不双发、不阻塞收口。
- 实现记录（2026-12-24，#966）：已落地 `Store#active_run_recovery_for?` 原 Run 活动记录判定
  （四持久态 + `claimed`，坏 payload fail-closed）、`ReportDelivery#on_run_terminal` 暂缓与
  `on_recovery_closed` 收口入口；`RecoveryDispatcher` 在谱系 `done` 收口时先回执后
  `complete_run_recovery`，并经 Store 用户处置终态回调接入 #832 的 `skip` / `cancel`（按谱系
  最近 Run 映射 `stopped` / `failed`，失败事实取 payload `action_id` 与失败 Run 的
  `tasks.result`）；手工 `runs.replay` 沿同一恢复记录与 trigger 幂等键收口。spec 覆盖
  E3（活动恢复记录）、E4、E5、E7 与收口强杀 / 投递失败 / requested-only 故障注入；
  `needs_attention` / `waiting_user` 期间不出回执。

### M11.4-WP4 契约与文档回写：spec 07 字段表、示例与 CHANGELOG（0.5–1 pd，#967）

- 目标：`report` 块落进 spec 与示例；恢复通知边界写明分工；实现偏差回写契约。
- 范围：`spec/07-orchestration.md` §7.6 字段表增 `report` 行与「运行回执」说明段（闭集、缺省、恢复时序、
  幂等键），§7.3 幂等说明补回执键，§7.6 示例一则；`examples/` 一则带 `report` 的示例 workflow；
  `unattended-recovery.md` §10 补边界一句；契约实现偏差回写；`docs/design/README.md` 状态；CHANGELOG 条目
  （含「回执正文可能带工具错误串」的提示）。
- 交付物：spec 回写、示例、边界说明、CHANGELOG。
- 依赖：M11.4-WP3。
- 验收：契约 §6 的 E13；`check_docs` FAIL=0；verify docs 与 anchors 通过；示例可被装载校验通过。
- 实现记录（2026-12-24，#967）：spec 07 §7.3 补回执幂等键、§7.6 补 `report` 说明段（七变量、错误串提示）与带
  `report` 块的 workflow 示例，新增 `examples/workflows/report-on-failure.yaml`；`unattended-recovery.md` §10 补
  恢复收口终态回执边界；`workflow-report-channel.md` 按 proposal-lifecycle §3.3 增 §11 实现偏差记录并同步
  §4.3 用户处置收口时序；`docs/design/README.md` 登记契约状态；CHANGELOG `[Unreleased]` 条目（含回执正文可能
  带工具错误串提示）。本地验证结果见 PR 正文。

### M11.4-WP5 独立验收：E1–E13 验收口径、故障注入与 v0.9.0 门禁增补（1–1.5 pd，#968）

- 目标：对 M11.4 全链做独立验收，证据并入 `m11-gate.md`。
- 范围：隔离实例按契约 §6 复跑 E1–E13（假渠道适配器、脚本化失败、恢复派发器时钟盒注入）；故障注入
  （终态落库后回执前强杀、收口落库前后强杀、`intent` 未知态）；对照组回归（无 `report` 的存量 workflow、
  手写 `message.send`、恢复派发与手工 replay、`NotificationDelivery`、`task.end` hook）；标准四条与
  三平台 CI；`check_docs` FAIL=0；回写 `spec/14-roadmap.md` 与 `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m11-gate.md` 的 M11.4 段、未验证项清单、发布检查清单。
- 依赖：M11.4-WP4。
- 验收：契约 §6 每条有证据或明确标注「未验证」；任一「有活动恢复记录时发出回执」「同一事件同一状态双发」
  「无 `report` 块的 workflow 行为变化」「回执改变 run 终态或恢复记录状态」复现判 No-Go。
- 实现记录（2026-12-24，#968 / PR #1222）：新增 `spec/support/m11_4_acceptance_support.cr`、
  `spec/acceptance/m11_4_report_e2e_acceptance_spec.cr`（18 例）与
  `spec/acceptance/m11_4_report_fault_acceptance_spec.cr`（5 例）；E1–E13、故障注入、对照组与四条
  No-Go 红线证据见 `m11-gate.md` M11.4 段。

## 4. DAG 与开工三闸

```text
#964（WP1）→ #965（WP2）→ #966（WP3）→ #967（WP4）→ #968（WP5，v0.9.0 发版）
跨期边：#904、#905（M10.4）→ #964（WP1）；#832（M10-WP4）→ #966（WP3）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 五包均挂期子卡 #963，期子卡挂 Proposal #948；父卡只聚合，不能替代依赖边。
- 跨期边指向 M10 的工作包，方向后指向前，不构成回依赖；#904 / #905 未清零前 WP1 不可认领，
  #832 未清零前 WP3 不可认领。
- #876（M10.2-WP2）已于 2026-12-20 合入（#977），其与 WP1 / WP2 同改的 `src/platform/cli/gateway_hooks.cr` 不再构成 scope 重叠。
- WP1–WP3 同改 `src/orchestration/`，WP1 与 M10.4 同改 `WorkflowDirectory` / `WorkflowWriter`，
  scope 重叠，按依赖串行认领。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。
- #985 已于同日排入 M11.7，其 WP2 任务包子项 B（#1213）以本子期 #965 为前置：终态单一出口的第二个挂接方（run 终态封口），
  方向后指向前，不构成回依赖（[m11-compaction-run-terminal-seal.md](m11-compaction-run-terminal-seal.md)）。

## 5. 期级门禁与发版

- 五包验收逐项进入 `m11-gate.md` 的 M11.4 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「有活动恢复记录时发出回执」「同一事件同一状态双发」「无 `report` 块的 workflow 行为变化」
  「回执改变 run 终态或恢复记录状态」复现判 No-Go。
- 回执在真实渠道的出站与 cron 触发链路未跑通不得宣称可用；未实测项进入 §15 风险与 release notes。
- v0.9.0 使用 manual minor；M11 清零（含 M11.4 五包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **即时回执的丢失窗口**：终态落库与发送之间进程崩溃，该回执不再补发；账本 `report.requested` 无终事件可查。
- **等待态无回执**：`needs_attention` / `waiting_user` 的通知由 #832 交付；#832 未交付前这两态没有出站通知，
  回执也暂缓，失败只有库内证据。WP3 以 #832 为跨期前置即为此。
- **回执正文出站**：`run.error` 来自工具错误串；内置工具由实现核对不含凭据与实参，插件工具的错误串不受控，
  文档明示并交模板作者决定是否带入。
- **与 M10.4 同改装载路径**：`WorkflowDirectory` 与 `WorkflowWriter` 正由 M10.4（#904 / #905）调整；
  WP1 以跨期 `blocked_by` 表达，在其落地后接入。
- **cron 触发器不 fire（#952）**：端到端走查依赖其修复，未修复时验收只在 spec 内驱动 Engine。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
