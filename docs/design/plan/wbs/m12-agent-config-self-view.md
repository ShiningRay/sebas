# development-plan M12.9 · Agent 配置自省：脱敏生效配置只读视图 config.view_self（2.5–4 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 主期](m12-mcp-client-wiring.md) ｜ [Agent 同僚名册](m12-agent-roster-discovery.md)
> 契约：[agent-config-self-view.md](../../proposals/agent-config-self-view.md)；
> Proposal [#1131](https://github.com/ShiningRay/sebas/issues/1131) 已 accepted-design 并排入 M12.9。
> 期子卡：[#1163](https://github.com/ShiningRay/sebas/issues/1163)；工作包 #1164–#1166。

## 1. 范围与裁决

M12 子期 M12.9，Automation order `[12, 9, n]`，排在 M12.8 之后；三个实现包串行，合计 2.5–4 pd；
期子卡不计实现包数或 pd。不改变当前 active 主线，v0.10.0 发版须等 M12 清零。

- Q1=A：仅自身生效视图（无 `agent_id` 入参，目标由当前 turn 身份派生；不返回其他 agent/运维字段）。
- Q2=A：本期先做只读阶段 A；写入阶段 B 另案（待字段边界与审批模型再裁决）。
- Q3=A：写入另案口径——独立开关全局默认关、仍受 `tools.allow`、每次 L3 人工批准不 memo、无人值守
  必拒、`approval.mode=off` 时仍需独立 opt-in 且拒绝自动放行。
- Q4=A：`config.view_self` 默认随工具面开启、仍受 `tools.allow` 裁剪与前台只读收窄、读调用记审计、
  脱敏字段不按渠道额外收紧。
- Q5=A：写入另案携带 revision/digest 做 CAS、冲突返回 conflict。
- Q6=A：旁路收口另案，本期不改 `file.write`/`command.exec` 语义。

非目标：阶段 B 写入工具、审批/并发写路径、`file.write`/`command.exec` 收紧、其他 agent/全局配置查询、
原始 YAML/整份配置/秘密/连接串返回、system prompt 注入脱敏配置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| `ProvidersView`（configured/missing）与 `ToolsView`/`Face` 生效面 | 已交付 | 复用口径与共享原语；不建边 |
| `Reception::READ_ONLY_TOOLS` 前台只读收窄 | 已交付 | 只读工具前台保留；不建边 |
| #1034（M12.4 同僚名册） | 背景参考 | 名册字段边界参考，不建边 |
| #697 能力面管理视图 | 已交付 | 生效工具面口径参考，不建边 |

## 3. 工作包

### M12.9-WP1 自身生效配置视图投影器：脱敏字段闭集、来源层与版本化结构（1–1.5 pd，#1164）

- 目标：纯投影器从 turn 开始配置快照产出脱敏、结构化、版本化自身生效配置视图；复用
  `ProvidersView`/`ToolsView`/`Face` 口径。
- 范围：投影器（`src/agents/` 或共享纯视图原语）；四分区字段闭集（model/limits/tools/skills）与
  `schema_version`；来源层；未知/未装配显式 null/unavailable；脱敏边界（无 YAML/环境值/秘密/
  连接串/其他 agent/运维字段）；复用或抽取共享原语。
- 交付物：投影器、版本化结构样例、脱敏与来源层 spec、字段说明文档。
- 依赖：无本期前置。
- 验收：契约 §8 的 E1–E4；旧视图语义不回归。
- Automation scope：`src/agents/`、`src/tools/`、`src/admin/service/`、`spec/agents/`、
  `spec/tools/`、`spec/admin/`、`docs/`。

### M12.9-WP2 config.view_self 工具注册与工具面接线：只读工具、tools.allow 裁剪、前台只读与调用审计（1–1.5 pd，#1165）

- 目标：注册只读工具 `config.view_self`，默认随工具面开启，受 `tools.allow` 裁剪与前台只读收窄，
  读调用记审计。
- 范围：`ReadOnly` 工具与输入 schema（可选 section，无 agent_id/路径/raw）；Face 来源与排除原因
  差集；`tools.allow` 裁剪；前台 `READ_ONLY_TOOLS` 保留；读调用审计；日志/审计无秘密。
- 交付物：工具实现与注册、Face 来源/差集接线、裁剪与前台只读 spec、审计记录、文档回写。
- 依赖：M12.9-WP1（#1164）。
- 验收：契约 §8 的 E5–E7；既有工具面/前台不回归。
- Automation scope：`src/tools/`、`src/agents/`、`src/platform/cli/`、`spec/tools/`、
  `spec/agents/`、`spec/platform/`、`docs/`。

### M12.9-WP3 脱敏与裁剪验收、文档回写与 m12-gate 增补（0.5–1 pd，#1166）

- 目标：完成脱敏负例、裁剪/前台只读、审计、快照语义验收与文档回写，证据归 `m12-gate.md` M12.9 段。
- 范围：字段闭集与排序、脱敏负例矩阵、`tools.allow`/前台只读、无 agent_id 入参、审计无秘密、
  turn 快照与热更新下一 turn；spec 08/09/10/13 与 CHANGELOG 回写；未实测项单列。
- 交付物：验收 spec、负例响应样例、审计样例、m12-gate M12.9 段证据与未验证清单、文档回写。
- 依赖：M12.9-WP2（#1165）。
- 验收：契约 §8 的 E8–E9 并复核 E1–E7；WP3 未过不得打 v0.10.0 tag。
- Automation scope：`spec/agents/`、`spec/tools/`、`spec/platform/`、`docs/`。

## 4. DAG 与开工三闸

```text
#1164（WP1）→ #1165（WP2）→ #1166（WP3，M12.9 收口）
```

- 两条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写 depends_on/kind。
- 四卡挂同一 M12.9 期子卡 #1163，期子卡挂 Proposal #1131；父卡只聚合，不能替代依赖边。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过。
- WP3 把 E1–E9 逐项映射到证据并进入 `docs/design/review/m12-gate.md` 的 M12.9 段；允许明确「未实测」，
  不许编证据；WP3 未过不得打 v0.10.0 tag。
- 任一「返回原始 YAML/整份配置」「响应含 API key/token/密码/私钥/环境值/连接串」「返回其他 agent
  或运维字段」「未开写开关却可写」「工具绕过 tools.allow/前台只读」复现即 No-Go。

## 6. 风险

- **视图口径漂移**：工具与管理面必须共用原语，避免两套生效面算法。
- **脱敏回归**：新增字段漏出秘密/连接串/其他 agent 信息即泄密；负例矩阵与审计兜底。
- **真实模型使用**：Agent 按视图回答自身配置的稳定性未实测，WP3 单列。
- **写入另案**：阶段 B 未实现，Q3/Q5 仅记录，不得宣称已支持写入。
- **旁路仍在**：Q6=A 本期不改 `file.write`/`command.exec`，收紧另案。

## 7. 实施记录

- M12.9-WP2 #1165（Implementer 自动化验收，2026-12-26）：新增 `src/tools/config_view_self_tool.cr`
  （`config.view_self` ReadOnly/Safe/Low，可选 `section` 四分区/默认摘要，无 `agent_id`/路径/raw 入参，
  结构化错误，`tools.config_view_self` 读审计不含视图/秘密）；`src/tools/executor.cr` 默认注册；
  `src/tools/face.cr` 新增 `SOURCE_CONFIG = "config"` 与来源差集；`src/tools/view_projection.cr` 契约来源
  仍映射 `builtin`；`src/agents/reception/reception.cr` 将 `config.view_self` 加入 `READ_ONLY_TOOLS`；
  `src/platform/cli/gateway_turn.cr` 每 turn 绑定已认证 agent 身份与 turn 起始快照投影闭包（不读用户入参，
  未改 `gateway_dispatch.cr`）。
- spec：`spec/tools/config_view_self_tool_spec.cr`、`spec/tools/config_view_self_face_spec.cr`、
  `spec/platform/cli/config_view_self_turn_spec.cr` 覆盖 E5–E7；同步既有工具面/前台断言到新只读集。
  未实现 `config.update_self`/审批、system prompt 注入、管理面命令；证据与未验证项待 WP3 入
  `docs/design/review/m12-gate.md` M12.9 段。

## 8. WP3 验收记录（#1166）

- 验收 spec：`spec/agents/m12_9_self_config_view_acceptance_spec.cr`（5 例：E1 版本化/闭集/稳定排序、
  E2 来源层与 null/unavailable、E3 脱敏负例矩阵、E4 复用 Face/ViewProjection/ProviderSecretStatus、
  E8 纯投影快照）、`spec/tools/m12_9_config_view_self_acceptance_spec.cr`（6 例：只读/注册、输入闭集、
  身份隔离、脱敏 No-Go、allow/前台裁剪、审计）、`spec/platform/cli/m12_9_config_view_self_snapshot_acceptance_spec.cr`
  （4 例：Gateway 分区/审计、越权/裁剪、前台 turn、热更新并发快照）。
- E1–E9 证据、No-Go 五条逐项结论、未实测项与本地门禁记录入 `docs/design/review/m12-gate.md` M12.9 段；
  spec 08 §8.8、spec 09 工具面、spec 10 §10.13、spec 13 已回写；CHANGELOG `[Unreleased]` 含本卡条目。
- 未改 `src/`/`examples/`/proposals；未交付 `config.update_self`/审批、system prompt 注入、管理面命令与
  旁路收紧；WP3 未过不得打 v0.10.0 tag。
