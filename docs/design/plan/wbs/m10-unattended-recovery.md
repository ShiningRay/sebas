# development-plan M10 · 无人值守任务自动恢复（16–24 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M9 Web 管理台](m9-web-console.md) ｜ [M10.2 渠道接入](m10-channel-onboarding.md) ｜ [M10.3 钉钉渠道](m10-dingtalk.md)
> ｜ [M10.6 /fork 斜杠指令](m10-console-fork-command.md)
> ｜ [M9 Web 管理台](m9-web-console.md)
> 契约：[unattended-recovery.md](../../proposals/unattended-recovery.md)；
> Proposal [#827](https://github.com/ShiningRay/sebas/issues/827) 已 accepted-design 并排入 M10。
> 期父卡 [#828](https://github.com/ShiningRay/sebas/issues/828)。

## 1. 范围与裁决

M10 为无人值守 workflow Run 建立结构化错误、持久恢复、自动安全重试、等待用户、
结果对账与受控重计划。一次 Attempt 失败不等于用户目标被放弃，原 Run 审计不得被清除。

- 复用 `tasks.parent_id`、`occurrences`、原子 claim、memo、lease、replay trigger scope
  与 NotificationDelivery，不新建 RecoveryCase 表。
- Q7=C：只有 `transient + replay: safe` 默认自动恢复；未知与未标注输入 fail-closed。
- Q5=A：预算耗尽时 Run 保持 `failed`，恢复记录进入 `needs_attention`，不新增 Run 终态。
- Q4=A：首期不做 `waiting_approval`，无人值守审批默认 deny 不变。
- Q2/Q3：首接 workflow Run，先安全动作后幂等写；#252 与 #824 保持独立。
- Q6/Q8：不能对账则等待用户；三层预算共享最终 deadline，不做全局预算求解器。

非目标：无限重试、任意整 Run 盲重放、LLM 自主决定副作用重试、所有工具均可对账、
SessionScheduler 与 Agent turn 接线、放宽审批或工具权限。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #68 Run 持久恢复 | 已合入 | 提供 `RunRecovery`、memo、lease 与 `outcome_unknown` 基座 |
| M9 主线（已随 v0.6.0 收尾） | M10 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| #252 / #824 | 无硬前置 | 两者独立交付，不阻塞 M10-WP1 |
| 外部账户或服务 | 无 | 本地故障注入、环回服务与脚本化 provider 即可验收核心逻辑 |

## 3. 工作包

### M10-WP1 结构化工具错误与兼容迁移（2–3 pd，#829）

- 目标：给 `ToolResult` 增加稳定 `code / category / retry_after`，迁移既有错误工厂与调用点。
- 范围：`transient / permanent / needs_user / outcome_unknown` 四分类；
  `interrupted` 前缀升格；`task.end.error.code` 对齐；旧错误默认无自动恢复资格。
- 交付物：错误类型、兼容工厂、调用点盘点、错误码清单与 spec。
- 依赖：无。
- 验收：四分类与兼容路径均有测试；消费者不再解析 interrupted 前缀；不改变 Engine 失败行为；
  新增字段不泄露正文或凭据。

### M10-WP2 恢复裁决、持久状态与只读投影（2–3 pd，#830）

- 目标：实现恢复裁决纯函数、occurrence 持久扩展、Attempt 谱系与只读恢复查询。
- 范围：`retry_later / wait_user / reconcile / needs_attention / fail` 输出；
  `retry_wait / waiting_user / reconciling / needs_attention` 状态；
  默认 3 次总 Attempt、30s/15m 退避、2h max elapsed；`recoveries.list/get`。
- 交付物：策略纯函数、schema 迁移与仓储、只读投影和 IPC/HTTP 查询、状态机与裁决 spec。
- 依赖：#829。
- 验收：Q7/Q5 边界、deadline、重启读回、并发 claim、脱敏投影全部通过；存量 Run 尚未自动改道。

### M10-WP3 安全动作自动恢复与 Attempt 接线（3–4 pd，#831）

- 目标：把安全恢复接进 Engine、生产到期扫描和 replay Attempt。
- 范围：原失败审计保留、确定性恢复 id、原 trigger scope 与幂等键、原子 claim、
  手工 replay 互斥、workflow 有限预算与显式禁用配置。
- 交付物：Engine/dispatcher/配置与生产装配、Attempt 谱系、故障注入和端到端 spec。
- 依赖：#830。
- 验收：两次 transient 后第三次成功；重启不丢；缺幂等键的 effectful 前缀不自动重放；
  并发只有一个执行者；预算耗尽转 `needs_attention`。

### M10-WP4 等待用户、needs_attention 与通知处置（2–3 pd，#832）

- 目标：让补凭据、补信息和预算耗尽记录可见、可操作、可续跑。
- 范围：有鉴权的 `resume / retry / skip / cancel`、TUI/管理面投影、状态迁移审计、
  `waiting_user` 条件恢复、四类状态迁移通知与同因去重。
- 交付物：恢复写服务与命令、TUI/HTTP/IPC 视图、通知与鉴权 spec。
- 依赖：#831。
- 验收：401 等待凭据更新后续跑；重复操作不双发；skip/cancel 不伪报成功；
  通知失败只影响 Delivery；审批边界不变。

### M10-WP5 幂等写恢复与结果对账（3–5 pd，#833）

- 目标：在证明不重复副作用后开放稳定幂等键写动作，并提供确定性 reconcile。
- 范围：`applied / not_applied / unknown` 三值契约、参考适配器、原 Run 审计保留、
  同键重试、无能力转 `waiting_user`、响应丢失与回执窗口故障注入。
- 交付物：reconcile 接口、写恢复策略、参考实现、对账证据与故障矩阵。
- 依赖：#832。
- 验收：跨 Attempt 键不变且外部只记一次效应；三值路径正确；unknown 不重放；
  not_applied 不得跳过失败动作；任一强杀点无双发。

### M10-WP6 受控重计划与跨层期限（2–3 pd，#834）

- 目标：让 LLM 提供受约束的解释/重计划建议，并使三层预算服从共享 deadline。
- 范围：脱敏输入、结构化建议、确定性 retry/reconcile 闸、effectful 变更用户确认、
  原工具权限与审批继承、共享 deadline 传播和分层耗尽证据。
- 交付物：重计划 schema 与应用闸、脚本化 provider spec、跨层预算与期限 spec。
- 依赖：#833。
- 验收：模型建议重复未知效应被拒；新增 effectful 未确认不执行；任何层到期均无新 Attempt；
  不泄露 secret，不扩 tools.allow。

### M10-WP7 故障注入、端到端验收与 v0.8.0 门禁（2–3 pd，#835）

- 目标：完成全链故障矩阵、三平台质量门禁、文档回写与 m10-gate。
- 范围：Proposal 九项验收主线、并发与崩溃窗口、安全负例、通知去重、存量兼容；
  spec §7/§9/§10/§14/§15、配置示例、`docs/design/review/m10-gate.md`。
- 交付物：确定性测试套件、端到端证据、M-gate、文档与发布检查清单。
- 依赖：#834。
- 验收：九项主线全部有证据；标准四条、三平台 CI、docs-check、verify 全绿；
  未实测外部 reconcile 明示；M10 清零后才允许人工发布 v0.8.0。

## 4. DAG 与开工三闸

```text
#829 → #830 → #831 → #832 → #833 → #834 → #835
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 七包均挂 #828，#828 挂 #827；父卡只聚合，不能替代依赖边。
- M10 为 `order: 10`、`track: main`，排在 M9 后；只有 active milestone、前置完成证据和
  外部依赖三项均满足时才可由 Implementer 认领。
- WP1 无代码前置，不代表可越过 M8/M9 提前开工。

## 5. 期级门禁与发版

- 七包验收逐项进入 `m10-gate.md`，§14 M10 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一未知效应自动重放、幂等键漂移、并发双执行、审批绕过或通知污染目标状态均判 No-Go。
- 未实测的外部服务对账不计入真机验收，须进入 §15 风险与 release notes。
- v0.8.0 使用 manual minor；M10 清零后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- 扩展 `occurrences` 状态必须保留既有 cron 与 commitment 消费语义，迁移和旧行兼容需重点核验。
- 新 Attempt 重放历史 effectful 前缀是最高风险路径，缺稳定幂等键时必须拒绝自动恢复。
- ToolResult 调用点较多，分类错误会放大自动行为；WP1 未完整迁移前不得接 Engine。
- 跨层预算可能产生过长等待，deadline 与 max elapsed 必须同时存在，不能只限制次数。
- 本地对账装具不能证明第三方服务真实支持回执，未验证能力不得包装成普遍可用。
