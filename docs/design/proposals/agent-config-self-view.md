# Agent 配置自省：脱敏生效配置只读视图 config.view_self

> 状态：**accepted**（2026-12-23 定稿）；实现进度以 M12.9 期子卡为准。
> Tracking：[Proposal #1131](https://github.com/ShiningRay/sebas/issues/1131)。
> 期子卡：[#1163](https://github.com/ShiningRay/sebas/issues/1163)；工作包 #1164–#1166。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1131#issuecomment-7997656387)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1131#issuecomment-7991811778)。
> 关联：[管理协议](../spec/09-admin-protocol.md)（ProvidersView/ToolsView 口径）、
> [安全模型](../spec/10-security.md)、[热更新](../spec/11-hot-reload.md)、
> [Agent 同僚名册](agent-roster-discovery.md)（#1034 边界）。
> WBS：[m12-agent-config-self-view.md](../plan/wbs/m12-agent-config-self-view.md)。
> 修订记录：2026-12-23 初稿，按 Maintainer 逐项确认的 Q1–Q6 定稿并排入 M12.9。

## 1. 背景与事实边界

2026-12-23 在 `origin/main` 复核，提案与研判的事实前提成立：

- 默认工具只有 `message.send`、`memory.search/save`、`session.read/topics/topic_read`、
  `file.write`、`skills.list/view/manage`；`Tools::Face.build_with_allow` 再按来源装配协作、
  `web.*`、`command.*`（仅 `command.enabled`）、`fork` 与插件工具，然后按 `tools.allow` 裁剪
  并按前台只读档收窄；没有任何 `config.*` 工具。
- `turn_system_prompt` 只注入技能索引、工具协议与前台转介，不注入配置；Agent 无法从配置真相
  回答自身 provider/model、密钥配置状态、行为上限与被排除工具的原因。
- 管理面已有 `agents.*` / `providers.*` / `bindings.*` / `tools.list` / `config.reload` 等运维
  读写命令，但不在 Agent 工具注册表；`file.write` 仅限 cwd 子树且不走字段白名单/审批；
  `command.exec` 默认关闭、打开后是任意程序与整条命令行审批。二者不适合作为稳定、最小权限的
  自配置接口。
- 既有可复用口径：`ProvidersView` 只回答密钥 `configured|missing`（不读回明文、不泄 base_url）；
  `ToolsView`/`Face` 的生效面与差集原因；`Reception::READ_ONLY_TOOLS` 前台只读收窄；
  turn 使用配置快照（热更新下一 turn 生效）。

## 2. 目标与非目标

目标：

- 给 Agent 一条第一方、默认安全、可审计的自身生效配置只读路径 `config.view_self`：输入仅可选分区，
  目标由当前 turn 身份派生，无 `agent_id` 入参。
- 视图从 turn 开始时的配置快照投影，脱敏、结构化、版本化、稳定排序；值给合并默认/继承后的生效值
  并标明来源层；未知/未装配字段显式 `null` 或 `unavailable`。
- 绝不返回原始 YAML/整份配置、环境值、API key/token/密码/私钥/vault 明文、provider 连接串，
  不返回其他 agent 或运维面字段；密钥只报 `configured|missing`。
- 默认随工具面开启，仍受 `tools.allow` 裁剪与前台只读收窄；读调用记审计。
- 写入（`config.update_self`）另案：本期不实现，仅记录 Q3/Q5 的未来口径。

非目标：

- 阶段 B 写入工具、审批/并发写路径、`file.write`/`command.exec` 旁路收紧（Q2=A、Q6=A 另案）。
- 其他 agent 配置、全局配置摘要、运维面字段、provider 连接串或 base_url。
- system prompt 注入脱敏配置（替代方案未采纳）；把管理面命令/HTTP API 暴露给 Agent。
- 修改既有管理面视图语义或 `file.write`/`command.exec` 既有语义。

## 3. 裁决记录

Maintainer 指令「通过 #1131，排 M12」；研判 Q1–Q6 经 Maintainer 逐项确认：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | 仅自身生效视图 | 工具无 `agent_id` 入参，目标由当前 turn 身份派生；不返回其他 agent/运维字段，名册归 #1034 |
| Q2=A | 本期只读、写入另案 | 阶段 A `config.view_self` 进本期；阶段 B `config.update_self` 待字段边界与审批模型再裁决 |
| Q3=A | 写开关与审批强度（另案口径） | 写工具独立开关全局默认关、仍受 `tools.allow`；每次 L3 人工批准不 memo、无人值守必拒；`approval.mode=off` 时仍需独立 opt-in 且拒绝自动放行 |
| Q4=A | 只读默认开启+记审计 | `config.view_self` 默认随工具面开启、受 `tools.allow` 与前台只读收窄；读调用记审计；脱敏字段不按渠道额外收紧 |
| Q5=A | 并发契约（另案口径） | 写入携带读取时 revision/digest 做 CAS，冲突返回 conflict 不静默覆盖 |
| Q6=A | 旁路收口另案 | 本期不改 `file.write`/`command.exec` 语义，收紧另案 |

## 4. 自身生效配置视图投影器（WP1）

### 4.1 输入与快照

投影器是纯函数：输入为当前 turn 开始时的配置快照（当前 agent 的 `AgentConfig`、全局配置段、
解析后的 provider/model 信息、生效工具面与排除原因、skills 生效面）；不读文件、不读 ENV、不返回
raw 文档；同输入同输出，配置热更新在下一 turn 才反映。

### 4.2 字段闭集与分区

输出 JSON 友好、稳定排序，顶层带 `schema_version`（当前 1；新增字段不破坏旧读者）与
`agent_id`（仅自身）。分区闭集：`model`、`limits`、`tools`、`skills`。

- `model`：生效 model、provider 名、fallbacks 列表、密钥状态（只取 `configured|missing`，与
  `ProvidersView` 同口径，不读回明文、不返回 `base_url`/连接串）。
- `limits`：行为与资源上限的生效值（`memory.window`、compaction 等已支持配置）。
- `tools`：`tools.allow` 原始白名单、生效工具清单与排除原因（复用 `ToolsView`/`Face` 差集口径）。
- `skills`：技能白名单与生效可见面。
- 各分区标来源层（内置默认 / 全局 / agent 覆盖）；未知或未装配字段显式 `null` 或
  `unavailable`，不静默省略。

### 4.3 脱敏边界

禁止出现：原始 YAML 或整份配置、`${VAR}` 所指环境值、API key/token/密码/私钥/vault 明文、
provider `base_url` 或连接串、其他 agent 配置或人格、账号与渠道凭据、运维面字段。密钥只报
`configured|missing`；错误信息同样不得回显秘密或原值。

### 4.4 复用既有口径

复用 `ProvidersView`（configured/missing 不读明文）与 `ToolsView`/`Face` 生效面口径；必要时抽共享
纯视图原语让管理面与工具共用，不新建第二套「真正生效的工具」算法；旧 `agents.list` 形状不整包暴露。

## 5. config.view_self 工具与工具面接线（WP2）

### 5.1 工具契约

`ReadOnly` 工具 `config.view_self`：输入仅可选 `section`（`model` / `limits` / `tools` /
`skills`），默认返回自身摘要；无 `agent_id`、路径或 raw 参数；目标由当前 turn 的已认证 agent
身份派生；非法/未知 section 返回结构化错误；结果经投影器生成。

### 5.2 默认开启与裁剪

默认随工具面开启（无运维 opt-in，Q4=A）；纳入 `Face` 的来源与排除原因差集；被 `tools.allow`
裁剪时排除原因正确；前台只读收窄保留该只读工具（加入 `READ_ONLY_TOOLS`），不授予任何写能力；
脱敏字段不按渠道额外收紧。

### 5.3 读调用审计

读调用记审计：agent/session/turn、工具名、请求分区、结果状态；审计与日志不含秘密值或视图中的
敏感内容；不新增指标子系统。

## 6. 写入另案口径（记录，不在本期实现）

阶段 B `config.update_self` 另案设计时必须遵守已确认口径：独立开关全局默认关闭、仍受
`tools.allow`；每次 L3 人工批准、不 memo、无人值守必拒；`approval.mode=off` 时仍需独立 opt-in 且
拒绝自动放行（Q3=A）；写入携带读取时 revision/digest 做 CAS，冲突返回 conflict 不静默覆盖
（Q5=A）；`tools.allow`、凭据/provider 定义、审批模式、gateway/channel/binding、command/web 开关、
其他 agent 子树永久禁写；复用现有校验/原子写/热重载回滚与审计。本期不创建写入工具与配置开关。

## 7. 契约回写与文档（WP3）

实现期回写：`docs/design/spec/08-multi-agent.md`、`09-admin-protocol.md`、`10-security.md`、
`13` 目录/工具面、`CHANGELOG.md`；证据与未实测项写入 `docs/design/review/m12-gate.md` 的
M12.9 段。引用用 §锚或路径，不用行号。

## 8. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | 投影器输入为 turn 开始配置快照，输出 JSON 友好、稳定排序、带 `schema_version`；同输入同输出 |
| E2 | 字段闭集覆盖 model/limits/tools/skills 四分区与来源层标注；未知/未装配字段显式 null/unavailable |
| E3 | 脱敏：不返回原始 YAML/整份配置、环境值、API key/token/密码/私钥/vault 明文、`base_url`/连接串、其他 agent 或运维字段；密钥只报 configured/missing |
| E4 | 复用 ProvidersView/ToolsView/Face 生效面口径，不另写第二套算法；旧视图语义不回归 |
| E5 | `config.view_self` 只读工具：仅可选 section（四分区）、默认摘要、无 agent_id/路径/raw 参数、目标由当前 turn 身份派生、非法 section 结构化拒绝 |
| E6 | 默认随工具面开启；受 `tools.allow` 裁剪且排除原因正确；前台只读收窄保留该工具且不授予写能力；既有工具面/前台不回归 |
| E7 | 读调用记审计（agent/session/turn、工具名、请求分区、结果状态）；审计与日志不含秘密值或敏感视图内容 |
| E8 | 配置热更新下一 turn 才反映到视图，同 turn 快照稳定；并发/热更新不混用 |
| E9 | 文档回写 spec 08/09/10/13 与 CHANGELOG；docs-check / verify docs / verify anchors 通过；证据与未验证项入 m12-gate M12.9 段；WP3 未过不得打 v0.10.0 tag |

## 9. 工作包切片（M12.9）

| WP | 工作包 issue | 估时 | 契约 | 主要验收 |
|---|---|---|---|---|
| WP1 | #1164 自身生效配置视图投影器 | 1–1.5 pd | §4 | E1–E4 |
| WP2 | #1165 config.view_self 工具注册与工具面接线 | 1–1.5 pd | §5 | E5–E7 |
| WP3 | #1166 脱敏与裁剪验收、文档回写与 m12-gate 增补 | 0.5–1 pd | §7–§8 | E8–E9，复核 E1–E7 |

三包串行（WP1 → WP2 → WP3），合计 2.5–4 pd；期子卡 #1163 只聚合不代替依赖边。

## 10. 风险与未验证

- **视图口径漂移**：工具侧投影器与管理面 `ProvidersView`/`ToolsView` 必须共用原语，避免两套
  「生效面」算法；实现期以对照 spec 锁定。
- **脱敏回归**：新增字段若漏出 `base_url`/环境值/其他 agent 信息会造成泄密；以负例矩阵与审计检查兜底。
- **真实模型使用**：Agent 是否能稳定按视图回答自身配置取决于模型遵循度，未实测项由 WP3 单列。
- **写入另案**：阶段 B 未实现；Q3/Q5 仅作未来口径记录，不得在回执或文档中宣称已支持写入。
- **旁路仍在**：Q6=A 本期不改 `file.write`/`command.exec`；其收紧另案，安全自配置不是唯一路径。
