# development-plan M12.6 · Agent 广播与系统状态通知：notice 会话、事件源、幂等与聚合回执（10–16 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 MCP 能力面接入收尾](m12-mcp-client-wiring.md) ｜ [M12.2 webhook 公网暴露安全加固](m12-webhook-ingress-security.md)
> ｜ [M12.3 email 入站正文规范化](m12-email-inbound-normalization.md) ｜ [M12.4 Agent 同僚发现与目标校验](m12-agent-roster-discovery.md)
> ｜ [M12.5 Sebas CLI 双模命令行工具](m12-sebas-cli.md)
> 契约：[agent-broadcast-notices.md](../../proposals/agent-broadcast-notices.md)；
> Proposal [#1035](https://github.com/ShiningRay/sebas/issues/1035) 于 2026-12-21 accepted-design 并排入 M12.6。
> 期子卡 #1064。

## 1. 范围与裁决

M12.6 补「一次广播、可审计、可重放」的机制：一次广播 = 一条持久记录 + 向发射时 `Config.agents.keys`
快照里的全部 agent 扇出，返回逐目标聚合回执（accepted / duplicate / rejected / skipped + reason）与
总数；部分失败可见、同 `broadcast_id` 重发幂等。v1 自动源接账号健康状态迁移（过滤中间态、同 key
合并抖动）与管理员命令（token 鉴权）；每个 agent 有独立 notice 会话
`agent:<to>:internal:notice:system`（kind=notice），单向、`expect_reply=false`，不生成回声链。
2026-12-21 Maintainer 指令「通过 #1035，排 M12」，按提案与研判建议口径：

- Q1：v1 不做 agent 可调用广播工具；仅系统组件与管理员（token）可触发。
- Q2：主动 turn，复用协作投递链路（每收方在 notice 会话执行一轮）；不做被动收件箱 / severity 混合。
- Q3：v1 自动源 = 账号健康状态迁移 + 管理员命令；`config.reload` 与 provider 健康不入 v1。
- Q4：新增 channel_type=notice、kind=notice；每 agent 一个收件箱 `agent:<to>:internal:notice:system`；
  不复用 collaboration。
- Q5：`health_window_ms=30000`、`source_cooldown_ms=60000`、`max_targets=100`、`max_body_bytes=4096`；
  顶层 `notices` 配置段可配、严格校验、热更新。
- Q6：`broadcast_id` 可由调用方提供（缺省生成）；同 id 重发幂等且只重试未成功目标；无自动重试；
  部分失败如实入账。
- Q7：目标集合直接读 `Config.agents` 快照，不硬依赖 #1034。
- Q8：v1 提供 `notices.list` 只读查询（IPC/HTTP，token）；不做 Web/CLI 面板与保留期清理。
- Q9：不与 account-trigger workflow 联动；事件 trigger 保持现状。

Scribe 落地细化（非新增裁决）：表名 `broadcasts` / `broadcast_deliveries`；
`delivery_id = notice:<broadcast_id>:<agent_id>`；管理命令 `notices.broadcast` / `notices.list`；
回执键 `broadcast_id/total/accepted/duplicate/rejected/skipped`；`notices.enabled` 缺省 true 且仅控自动源；
`AccountEvent` 增可选 `previous_kind` 承载旧状态，缺失按 unknown。

边界：不重开 M12 主期三包（#1016–#1018）、M12.2 五包（#1026–#1030）、M12.3 五包（#1038–#1042）、
M12.4 五包（#1048–#1052）与 M12.5 六包（#1055–#1060，WP0 #1054 不计）；M12 标题与 active 主线不改；
不改 `message_agent` 投递 / expect_reply / max_hops；不改 account-trigger workflow；不新增匿名命令。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #185/#186（message_agent 与协作 admission/intent 三明治） | 已交付 | 复用 admission、批次、replay 基座，不建边 |
| #952 事件触发（cron/恢复扫描复活与内联消费） | 已交付 | account-trigger 现状不改，不建边 |
| 账号健康事件源（Supervisor → Bus::AccountEvent） | 已交付 | v1 自动源；`previous_kind` 由本子期补 |
| 本地捕获型 Provider / 隔离实例 / 假时钟 | WP1–WP6 | 广播、notice turn、合并窗口、重放验收 |
| 真实账号 health 抖动与真实 provider 成本 | 未就绪 | 只以假适配器 / 合成事件验证；未实测不得宣称 |

无跨期前置；与 M12 既有子期不共享改动文件依赖，不建跨期边。

## 3. 工作包

### M12.6-WP1 广播核心与持久化：broadcasts / broadcast_deliveries、幂等与聚合回执（2–3 pd，#1065）

- 目标：广播核心的持久记录、发射时配置快照、确定性 delivery_id、幂等与重试、逐目标聚合回执。
- 范围：新增 `src/orchestration/notices/` 纯核心（Broadcast / BroadcastDelivery / BroadcastReceipt、
  请求校验、聚合逻辑）；store 模块与迁移（`broadcasts` 主键、fingerprint、kind、severity、title、
  body、source、created_at、targets_snapshot；`broadcast_deliveries` 主键 (broadcast_id, agent_id)、
  delivery_id UNIQUE、session_key、status、reason、batch_id、updated_at）；`delivery_id =
  notice:<broadcast_id>:<agent_id>`；admission 由外部注入回调；同 broadcast_id 同指纹重发幂等且只
  重试未成功目标，不同指纹 409 conflict，无自动重试；部分成功不回滚、回执按 agent 排序；超
  `notices.max_targets` / `max_body_bytes` 拒绝并记录，不静默截断。
- 交付物：`src/orchestration/notices/` 类型与聚合逻辑、`src/platform/store/notice_store.cr` 与迁移、
  幂等 / 部分失败 / 上限 / 重试 / 重开库回读 spec。
- 依赖：无前置。
- 验收：契约 §8 E1–E4；回执键与排序稳定；迁移可回放且旧数据不变。
- 实现记录（2026-12-25，#1065）：新增 `src/orchestration/notices/{notices,types,errors,admission,broadcaster}.cr`
  ——`Broadcast` / `BroadcastDelivery` / `BroadcastReceipt`、`Limits` 默认 100/4096、词法与 UTF-8/上限校验、
  内容 SHA-256 指纹、`Broadcaster#emit` 首次原子写广播+逐目标占位 delivery、注入 admission 回调逐目标
  更新并聚合回执（按 agent 排序）；同 id 同指纹只重试 rejected/skipped、accepted 计 duplicate，不同
  指纹抛 `BroadcastConflictError`（`code=broadcast_id_conflict`），部分失败不回滚、无自动重试。新增
  `src/platform/store/notice_store.cr` 与 store `MIGRATIONS` v23（`broadcasts` / `broadcast_deliveries`、
  主键/UNIQUE/CHECK 与索引；读写、最近列表、按目标更新、计数/别名）；新增
  `spec/orchestration/notices_spec.cr`（E1–E3 8 例）与 `spec/platform/store/notice_store_spec.cr`
  （E4 3 例：v22→v23 旧数据不变、重开回读、读写/约束）。文档回写 `spec/03`、`spec/13`、`spec/14` 与
  本 WBS；未验证：真实 Gateway admission / notice 会话 / 管理命令 / 配置热更新 / 账号健康源（WP2–WP4）。

### M12.6-WP2 notice 会话与内部投递链路：admission、批次执行与崩溃重放（2.5–4 pd，#1066）

- 目标：`notice` 内部渠道的投递链路，复用既有 admission / intent / 批次 / replay，不新开旁路。
- 范围：新增 `src/platform/cli/gateway_notices.cr` 与 notice Delivery 载荷（channel_type=notice、
  peer=system、`agent:<to>:internal:notice:system`、`delivery_id=notice:<broadcast_id>:<agent_id>`、
  kind/severity/title/body/broadcast_id）；正文首行 `System notice (<kind>/<severity>): …` 与
  `[notice: …] [broadcast: …]` 标记；来源 `MessageSource.new("notice", "internal", "system")`；
  `admit_notice` 看 `@config.agents`、archived → skipped `session_archived`、unknown →
  skipped `unknown_agent`、其余 `scheduling.admit` 并 `lifecycle_store.touch(..., "notice")`；
  `run_batch_job` 识别 notice → `run_notice_batch`（intent 三明治、transcript 执行期写入与去重、
  `agent_turn(... collab_hops: 0)`、无 expect_reply / 无回投、单目标失败不阻断其他目标）；
  `replay_unfinished` 增加 notice 分支；`SessionKey.kind_for` / admin `KINDS` / `RESERVED_SOURCES`
  增 notice；notice 与主会话 / collaboration 会话隔离。
- 交付物：notice channel/kind 映射、Delivery 与 admission、批次执行与 replay、来源标记 / 标记、
  sessions.kind 与 KINDS、隔离 / 单向 / 崩溃恢复 spec。
- 依赖：#1065（WP1）。
- 验收：契约 §8 E5–E7；既有协作 / message_agent 不回归。
- 实现记录（2026-12-26，#1066）：新增 `src/orchestration/notices/delivery.cr` 与
  `src/platform/cli/gateway_notices.cr`；`gateway_dispatch.cr` 增 notice 批次分流与 replay 分支；
  `SessionKey.kind_for`/`INTERNAL_CHANNELS`、admin `KINDS`、`RESERVED_SOURCES` 增 notice；
  `admit_notice` 返回 `AdmissionOutcome`（duplicate 幂等受理），task done/已注入/已回复重放幂等，
  单目标 provider 失败只收口该 intent；测试 `notices_delivery_spec.cr`、`notice_delivery_spec.cr`（E5–E7）、
  `notice_session_key_spec.cr`、`session_filter_notice_spec.cr`、`notice_source_spec.cr` 与既有 notice/
  协作/存储/管理回归定向 72 examples 绿。
  未验证：WP3–WP6（管理命令/配置/健康事件源/文档独立验收）。

### M12.6-WP3 管理面命令与配置：notices.broadcast / notices.list 与 notices 配置热更新（1.5–2.5 pd，#1067）

- 目标：提供 token 鉴权的 `notices.broadcast` 写命令与 `notices.list` 只读查询，新增顶层 `notices`
  配置段与热更新。
- 范围：`Commands::COMMANDS` 加两条命令，`ANONYMOUS_READ` 不变；HTTP `POST /api/v1/notices.broadcast`、
  `GET /api/v1/notices.list`；IPC 同 `Commands#call`；Gateway 注入 NoticesService（未注入 501）；
  `notices.broadcast` 参数 `body`（必填）、`severity?`、`title?`、`kind?`、`broadcast_id?` 与回执
  形状；`notices.list` 的 limit 1..200 缺省 50、可选 broadcast_id、摘要 / 详情 / 404；`NoticesConfig`
  （enabled / health_window_ms / source_cooldown_ms / max_targets / max_body_bytes）与 Strict 校验、
  边界范围、热更新 invalid 保旧；命令日志不记正文。
- 交付物：两个命令 + HTTP 路由 + service、NoticesConfig 与 loader 校验、Gateway 注入、spec
  （参数 / 权限 / 幂等 / list / 配置热更新）。
- 依赖：#1066（WP2）。
- 验收：契约 §8 E8–E10；双传输同形、token 必需。
- 实现记录（2026-12-26，#1067）：新增 `src/admin/service/notices.cr` + `command_handlers/notices.cr`
  （notices.broadcast/list，默认需 token；参数闭集、回执、摘要/详情/404、日志不含正文）、
  `src/platform/config/notices_config.cr`（NoticesConfig Strict 校验与 loader 接线）、
  `src/platform/cli/gateway_notices_admin.cr`（Gateway 注入，目标/limits 读 @config 热更新快照）；
  manifest 基线 83 条。测试 `notices_config_spec.cr`、`notices_command_spec.cr`、
  `notices_transport_spec.cr`、`gateway_notices_admin_spec.cr` 与相关回归定向 138 examples 绿。
  未验证：WP4–WP6（健康事件源/文档独立验收）。

### M12.6-WP4 账号健康事件源、合并限流与安全边界（2–3 pd，#1068）

- 目标：账号健康状态迁移成为 v1 自动源，过滤中间态、同 key 合并抖动、冷却与上限，通知不含凭据。
- 范围：`Bus::AccountEvent` 增可选 `previous_kind`（尾置默认，旧构造 / JSON 兼容），Supervisor
  携带前一状态；只在 `health.*` 且 status ∈ CONNECT_OK / CONNECT_FAILED 触发；Gateway
  `consume_bus` AccountEvent 分支在既有 admin 事件与 trigger 派发后追加 notice 发射（异常隔离）；
  `notices.enabled=false` 只停自动源；健康合并器（key=(channel_type, account_id)、
  `health_window_ms` 窗口、`source_cooldown_ms` 冷却、old/new/transitions/time、末状态决定 severity、
  同 key+窗口确定性 broadcast_id、可注入时钟、Gateway 后台 fiber flush）；结构化通知正文只带状态
  与 id；超限拒绝并记 WARN；不改 account-trigger workflow。
- 交付物：`previous_kind` 事件字段、Supervisor 变更、Gateway 接线与健康合并器、结构化通知与 spec。
- 依赖：#1067（WP3）。
- 验收：契约 §8 E11–E12；旧 AccountEvent 与 account-trigger 行为不回归。
- 实现记录（2026-12-26，#1068）：`Bus::AccountEvent` 增尾置 `previous_kind`（旧构造/旧 JSON 兼容）；
  Supervisor 健康转换事件携带前一状态（首次 nil）；`src/orchestration/notices/health_merger.cr` 纯状态机
  （过滤中间态、key 窗口合并、末状态 severity、key+窗口确定性 broadcast_id、冷却顺延、可注入时钟）；
  `src/platform/cli/gateway_notice_health.cr` 接入 Gateway（后台 fiber ≤1s flush、`notices.enabled`、
  结构化正文、`max_body_bytes`/`max_targets` 拒绝 WARN、异常隔离）并在 `consume_bus` AccountEvent 分支
  tap publish 与 trigger dispatch 之后观察；新增 bus/supervisor/merger/Gateway 自动源 e2e spec。
  后台 flush fiber 经 wake channel 可停（shutdown 不泄漏）；定向回归 91 examples 绿；
  未验证：WP5–WP6（文档全量/独立验收）。

### M12.6-WP5 契约与文档回写：spec 08/09/10/11/13、示例与 CHANGELOG（0.5–1 pd，#1069）

- 目标：把广播核心、notice 会话、管理面命令与配置、账号健康事件源写回权威 spec、示例与 CHANGELOG。
- 范围：`spec/08` §8.1、`spec/09`（notices.broadcast / notices.list / COMMANDS / sessions kind）、
  `spec/10`（权限、token、限流、隔离、不记正文）、`spec/11`（notices 配置热更新）、`spec/13`
  （`src/orchestration/notices/`、`notice_store.cr`、`gateway_notices.cr`）；
  `examples/config.example.yaml` 的 `notices` 段；`CHANGELOG.md` `[Unreleased]`（以 PR 号结尾）；
  实现偏差回写契约。
- 交付物：五份 spec 回写、示例配置、CHANGELOG、必要契约勘误。
- 依赖：#1068（WP4）。
- 验收：契约 §8 E13；`check_docs` FAIL=0；verify docs / anchors 通过；无行号锚 / 死链。

### M12.6-WP6 独立验收：E1–E16、故障注入与 M12 门禁增补（1.5–2.5 pd，#1070）

- 目标：独立复跑 M12.6 全链，证据并入 `docs/design/review/m12-gate.md` 的 M12.6 段，未实测项明确标注。
- 范围：隔离实例逐项验证 E1–E16；重启后广播幂等；同 id 重发只重试未成功目标；部分失败与 skipped
  原因；notice 会话键 / kind / 来源标记与隔离；单向与 hops；账号健康窗口合并 / 冷却 / 假时钟；admin
  命令 token / 参数 / 回执 / 查询；配置默认值 / 越界 / 热更新；故障与负例（unknown/archived 目标、
  容量拒绝、正文超限、目标超限、同 id 冲突、payload 畸形、重放崩溃窗口）；对照组（message_agent、
  account-trigger workflow、admin account event、sessions.list 过滤、tools.allow 不回归）；标准四条、
  docs-check、verify docs / anchors、三平台 CI。
- 交付物：验收记录、`m12-gate.md` M12.6 段、未验证项清单、发版检查清单。
- 依赖：#1069（WP5）。
- 验收：契约 §8 E1–E16 每项有证据或明确「未验证」；任一 No-Go 项复现即阻断并交回实现方；
  WP6 未过不得打 v0.10.0 tag。
- 验收记录（2026-12-26，#1070）：新增 `spec/support/m12_6_acceptance_support.cr` 与
  `spec/acceptance/m12_6_notices_{e2e,fault}_acceptance_spec.cr`（9+5 例）隔离实例覆盖 E1–E16、
  故障注入与对照组；详表/门禁/CI/未验证项/发版检查清单见
  [m12.6-acceptance.md](../../review/m12.6-acceptance.md) 与 `m12-gate.md` §10；未改实现。

## 4. DAG 与开工三闸

```text
#1065（WP1）→ #1066（WP2）→ #1067（WP3）→ #1068（WP4）→ #1069（WP5）→ #1070（WP6，v0.10.0 发版）
```

- 全部边使用 GitHub 原生 `blocked_by`；正文「依赖」只作人读核对，Automation 不写 depends_on / kind。
- 六包挂同一 M12.6 期子卡 #1064，#1064 挂 Proposal #1035；父卡只聚合，不能替代依赖边。
- Automation order 为 `[12, 6, n]`，排在 M12 主期 `[12, 0, n]`、M12.2 `[12, 2, n]`、M12.3
  `[12, 3, n]`、M12.4 `[12, 4, n]` 与 M12.5 `[12, 5, n]` 之后；M12 合计 30 包 / 50.5–81 pd，
  全程序总量 519–826 pd / 313 包（development-plan 口径；weekly 509–808.5 pd / 303 包）。
  不改变 active 主线。
- 无跨期前置；#185/#186、#952 与 Supervisor 健康事件已交付作复用基座，不建边。
- 只有 active milestone、WP 前置完成证据与外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；三平台 CI 全过。
- WP6 把 E1–E16 逐项映射到证据并写入 `docs/design/review/m12-gate.md` 的 M12.6 段；允许「未实测」，
  不许编证据；真实 provider / 账号 health 抖动、大团队 token 成本等未验证项单列。
- v0.10.0 使用 manual minor；M12 清零（主期三包 + M12.2 五包 + M12.3 五包 + M12.4 五包 + M12.5 六包
  + M12.6 六包全部通过各自验收）后发布，并完成三平台资产、sha256 与裸 ubuntu:24.04 容器冒烟；
  M12.6-WP6 未过不得打 tag。
- 任一 No-Go 复现即阻断：「同 broadcast_id 双发或重复 turn」「notice 落进主会话 / collaboration
  会话」「agent 可触发广播（v1）」「notice turn 可回投或绕过 max_hops」「账号健康抖动刷 N 轮或中间态
  广播」「部分失败被吞或整体回滚」「正文 / 日志出现 token 或凭据」「既有 account-trigger workflow
  行为改变」。

## 6. 风险

- **默认开启的 token 成本**：`notices.enabled` 缺省 true，一次账号健康广播 = N 个 agent turn；窗口 /
  冷却为落地默认值，未在真实大团队与真实 provider 上实测成本。
- **真实 health 抖动**：不同适配器 health 状态机与平台网络抖动未真机实测；合并 / 冷却参数可能需按
  实测调整。
- **崩溃时 pending 窗口**：合并窗口在内存中，进程崩溃可能丢尚未 flush 的窗口（已 accepted 的广播
  持久化可重放）；不承诺崩溃后补发未 flush 的窗口。
- **存储增长**：v1 不做保留期清理；`broadcasts` / `broadcast_deliveries` 随事件累积，后续按保留策略
  另案。
- **`previous_kind` 兼容**：新增可选字段对旧事件 / 旧 JSON 的兼容需 spec 锁定；首次事件旧状态未知。
- **未实测**：真实 provider / 真实账号 health 抖动、Windows 时间与持久化行为、大团队 fanout 的
  token 成本与延迟、真实崩溃时序下 notice replay 的端到端表现。
