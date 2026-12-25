# development-plan M12.4 · Agent 同僚发现与目标校验：配置真值、agents.list 与 system prompt 名册（5–8 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 MCP 能力面接入收尾](m12-mcp-client-wiring.md) ｜ [M12.2 webhook 公网暴露安全加固](m12-webhook-ingress-security.md)
> ｜ [M12.3 email 入站正文规范化](m12-email-inbound-normalization.md)
> 契约：[agent-roster-discovery.md](../../proposals/agent-roster-discovery.md)；
> Proposal [#1034](https://github.com/ShiningRay/sebas/issues/1034) 于 2026-12-21 accepted-design 并排入 M12.4。
> 期子卡 #1047。
> 实现进度（2026-12-25）：WP1 #1048 完成目标校验单源（Messenger target_exists 回调 + Gateway 读取当前
> `@config` 接线、`MessageAgentTool` 文案指向 `agents.list`、单测/热重载/registry-only 负例与无目录写入证据）；
> WP2 #1049 完成 `agents.list` 只读名册工具（`AgentRoster` 纯投影、默认基础面注册与 Safe/Low/ReadOnly
> 元数据、字段闭集/排序/空结果/非法参数/allow 裁剪/前台排除 spec、admin `agents.list` 复用且回执不变）；
> WP3 #1050 完成 system prompt 紧凑名册（`AgentRoster.prompt`/`render_prompt` 纯渲染、`turn_system_prompt`
> 在技能索引/工具协议后与前台转介前接线、turn 配置快照与 `face.effective` 可见性、32 条/4 KiB/64 标量/
> tags 8 截断与净化、字节稳定/热更新/in-flight 不变）；WP4–WP5 待开工。

## 1. 范围与裁决

M12.4 补 `message_agent` 的「同僚发现 + 目标校验」缺口：任一 agent 在一个 turn 内能看到当前配置
里的全部 agent（id / display_name / category / tags），既可从 system prompt 的紧凑名册看到，也可
调用只读工具 `agents.list`；目标是否存在只认 `Config.agents` 一个真相源，重启 / 热重载 / 热增删
后一致，配置外或已删 agent fail-closed。2026-12-21 Maintainer 指令「通过 #1034，排 M12」，研判
评论四项勾选：

- Q1 目标校验修法 = A：`Messenger` 注入 `->(id : String) { @config.agents.has_key?(id) }` 回调，
  与 `admit_collaboration` 同源，热重载随 `@config` 换新，不建目录。
- Q2 发现面形态 = C：只读工具 `agents.list` 与 system prompt 紧凑名册两者都做。
- Q3 名册字段 = A：只出 `id` / `display_name` / `category` / `tags`，按 id 排序；不扩
  `AgentConfig`、不返回 `model`。
- Q4 可见性 = A：所有 agent 默认可见全部配置 agent（受 `agent.tools.allow` 裁剪）；front desk
  不开放，维持只留 `session.read`。
- 原提案 Q6 边界：只补 `message_agent` 的发现与校验，不碰 subagent / DSL。

Scribe 落地细化（非新增裁决）：工具结果固定 JSON `{"agents":[…]}`、按 id 升序、字段闭集；
名册 prompt 最多 32 条、整段 ≤ 4 KiB、字段单值截断到 64 个 Unicode 标量；`message_agent`
描述与 `unknown_agent` 文案指向 `agents.list`（不列候选、不改错误码）；管理面 `agents.list`
的四个公共字段与工具共享纯函数，管理面回执形状不变。

边界：不重开 M12 主期三包（#1016–#1018）、M12.2 五包（#1026–#1030）与 M12.3 五包（#1038–#1042）；
M12 标题与 active 主线不改；不改 `message_agent` 投递 / expect_reply / max_hops / 幂等 / 恢复契约；
不改 subagent / DSL / fork 默认只读档；不新增配置键与存储表。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #185 / #186（message_agent 本体与调度 admission） | 已交付 | 作复用基座，不建边；本子期不改投递语义 |
| #714（`Tools::Face.build` 单点装配） | 已交付 | allow 裁剪与前台收窄复用既有实现 |
| 本地多 agent 配置与捕获型 Provider | WP1/WP5 | 重启后直投、热增删、registry-only 负例 |
| 大规模 agent 数的 prompt token 成本 | 未就绪 | 只保证 32 条 / 4 KiB 有界；未实测，不得宣称已验证 |

无跨期前置；与 M12 主期 / M12.2 / M12.3 无共享改动文件依赖，不建跨期边。

## 3. 工作包

### M12.4-WP1 目标校验单源：Messenger 配置真值回调与 Gateway 接线（1–1.5 pd，#1048）

- 目标：`message_agent` 目标存在性只认 `Config.agents`，重启后配置内 agent 可直投，配置外 /
  已删 fail-closed，热重载热增删随新配置生效。
- 范围：`Messenger` 构造改为注入 `target_exists : Proc(String, Bool)`（必填、无 registry 回退），
  `send_message` 用它判存在，不再持有 `AgentRegistry`；Gateway `build_collaboration_messenger`
  注入 `->(id : String) { @config.agents.has_key?(id) }`；`admit_collaboration` 的 config 校验保持
  权威；全仓 `Messenger.new` 调用点迁移；删除 e2e 的手工 `get_or_create`；`MessageAgentTool`
  描述与 `unknown_agent` 文案提示 `agents.list`（不列候选、不改错误码）；投递 / expect_reply /
  max_hops / delivery_id / hop memo 不变；不新增 `sync_config_agents` 生产调用点。
- 交付物：`Messenger` 回调注入与 Gateway 接线、`MessageAgentTool` 文案、迁移后的单测 / e2e spec。
- 依赖：无前置。
- 验收：契约 §8 E1–E3；registry-only 负例、无目录写入与热增删证据。
- 实现记录（2026-12-25，#1048）：`src/orchestration/collaboration/collaboration.cr` 的 `Messenger` 构造改为
  必填 `target_exists : Proc(String, Bool)`（移除 `@registry` 与 `agents/agents` 依赖，改引 `agents/pool`
  取会话键），`send_message` 以 `@target_exists.call(to_agent)` 判存在；`MessageAgentTool` 描述改为提示
  `agents.list`，`unknown_agent`（Permanent）文案改为 `unknown target agent '<id>'; call agents.list for
  available ids`（不枚举候选、错误码不变）。`src/platform/cli/gateway_dispatch.cr`
  `build_collaboration_messenger` 注入 `->(id : String) { @config.agents.has_key?(id) }`（读 Gateway 当前
  `@config`，reload 换引用后下一条发送生效；不调用 `sync_config_agents`）；deliver 回调抽到
  `gateway_collaboration.cr#deliver_collaboration`，`admit_collaboration` 的 config 校验保持唯一权威；同步
  压缩等价屏幕行守住 `gateway_dispatch.cr` ≤400 物理/屏幕行（364/399）。全仓 `Messenger.new` 调用点迁移为
  回调：`spec/agents/collaboration_spec.cr`（含新增 description/unknown_agent/回调单测）、
  `spec/platform/cli/collaboration_delivery_spec.cr`（删除 e2e 手工 `get_or_create("main"/"work")` 并断言
  registry 无实例、无 `SOUL.md`、`queued dm:`）。新增 `spec/platform/cli/collaboration_target_source_spec.cr`
  （2 例：E1 Gateway.new 直投 queued/admission accepted/intent done/无 SOUL；E2 热删拒投、热增可投、
  registry-only ghost 与未创建 phantom 均 unknown_agent 且不写 intent、不建 phantom 目录/SOUL、dm intent
  全 done）。docs：spec 08 §8.1 目标校验单源、spec 13 模块布局、本 WBS 进度/记录；未改提案/示例；
  WP2–WP5 待后续。未验证：真实多账号长期运行、并发 reload 与发送竞态压力、WP2–WP5 内容。

### M12.4-WP2 agents.list 只读名册工具：配置投影、工具面与 allow 裁剪（1.5–2.5 pd，#1049）

- 目标：新增模型可调的只读工具 `agents.list`，按 id 排序返回当前配置的 agent 名册（仅
  id / display_name / category / tags），进默认工具面并受 `agent.tools.allow` 裁剪，front desk
  仍只留 `session.read`。
- 范围：新增 `src/agents/agent_roster.cr` 纯模块（`Entry` 与 `entries(agents)`，不读 registry /
  磁盘 / 会话）；管理面 `agents.list` 的四个公共字段复用纯函数，回执字段与顺序不变；新增
  `src/tools/agents_list_tool.cr`（`Safe` / `Low` / `ReadOnly`，无副作用、无审批、无 ledger），
  注册进 `Tools.default_registry` 基础面（`source=base`）；无参数（非空 args → `invalid_args` /
  Permanent）；结果 JSON 字段闭集、按 id 升序、空配置 `{"agents":[]}`；调用时读
  `Config::CURRENT.get.agents`；`Reception::READ_ONLY_TOOLS` 与 Fork `DEFAULT_READ_ONLY` 不改；
  `tools.list` 标注正确；既有工具 / admin / allow 不回归。
- 交付物：`agent_roster.cr`、`agents_list_tool.cr` 与注册、admin 复用、字段 / 排序 / 空结果 /
  非法参数 / allow 裁剪 / 前台排除 spec。
- 依赖：#1048（WP1）。
- 验收：契约 §8 E4–E5；字段恰四、无 model / avatar / persona / 凭据 / 会话 / skills。
- 实现记录（2026-12-25，#1049）：新增 `src/agents/agent_roster.cr`（`AgentRoster::Entry` 四字段与
  `entries(agents)`，按 id 字典序，tags 防御拷贝，仅读配置哈希、无 IO）与 `src/tools/agents_list_tool.cr`
  （`agents.list`：`Safe`/`Low`/`ReadOnly`，无参数，任何非空/非对象 args 回 `invalid_args`/Permanent；
  每次读 `Config::CURRENT.get.agents`；输出固定 `{"agents":[{"id","display_name","category","tags"}]}`，
  空配置 `{"agents":[]}`）；`executor.cr` 注册进 `Tools.default_registry` 基础面；`face.cr#source_of`
  显式 `agents.list → base`（沿用既有来源词表，`tools.list` 映射 `builtin` / `read_only` / `low`）；
  `Reception::READ_ONLY_TOOLS` 与 `Fork::Capability::DEFAULT_READ_ONLY` 未改；`command_executors_flows.cr`
  `agents_list` 改为消费 `AgentRoster.entries` 生成 id/display_name/category/tags，保留 origin/model/
  avatar/avatar_kind/persona/skills 字段与顺序、需 token 鉴权不变。spec：`spec/agents/agent_roster_spec.cr`
  （3 例：排序/缺省/防御拷贝/空配置/无 registry 依赖）、`spec/tools/agents_list_tool_spec.cr`（6 例：字段闭集与
  无 model/avatar/persona、空配置精确 `{"agents":[]}`、invalid_args/Permanent、元数据与 tools.list 标注、
  allow/前台/READ_ONLY/DEFAULT_READ_ONLY、无 ledger）、`spec/admin/agents_list_roster_spec.cr`（1 例：admin
  回执字段/顺序/形状不变且四字段与 AgentRoster 同值）。docs：spec 08 §8.1、spec 09、spec 13、spec 14、
  本 WBS；未改提案/示例。未验证：真实大规模 agent 配置下的输出规模与调用频率、WP3–WP5 内容。

### M12.4-WP3 system prompt 紧凑名册：有界、稳定、净化与可见性（1–1.5 pd，#1050）

- 目标：每个普通 agent turn 的 system prompt 注入当 turn 配置快照派生的紧凑名册，与
  `agents.list` 同源；仅当生效工具面含 `agents.list` 时出现；有界、稳定、净化。
- 范围：`src/agents/agent_roster.cr` 的 prompt 渲染纯函数（按 id 升序、固定 header、一行一个
  agent、仅四字段、缺省回退 / 省略）；`turn_system_prompt` 在技能索引 / 工具协议之后、前台转介
  之前追加独立段；由 `agent_turn` 起始配置快照与生效工具面 `face.effective` 传入；生效面不含
  `agents.list` 或空名册不注入；最多 32 条（超出 `(+N more; call agents.list)`）、整段 ≤ 4 KiB
  UTF-8、单字段 ≤ 64 Unicode 标量、每行 tags ≤ 8（超出 `+N`）；CR/LF/控制字符替换为空格、trim，
  不得伪造名册行；同快照同生效面字节稳定；热更新后下一 turn 生效；不加配置开关 / DSL。
- 交付物：prompt 渲染纯函数与 `turn_system_prompt` 接线、可见性 / 上限 / 截断 / 净化 / 字节
  稳定 / 热更新 spec。
- 依赖：#1049（WP2）。
- 验收：契约 §8 E6–E8；既有提示词段落与工具面装配不回归。
- 实现记录（2026-12-25，#1050）：`src/agents/agent_roster.cr` 增 `prompt(agents)`（经 `entries(agents)`
  投影后渲染）与 `render_prompt(entries)` 纯函数及 `format_prompt_line`/`sanitize_field`/`truncate_field`：
  固定 header `## Agent roster`、按 id 升序一行一个 `- id=… display_name=… [category=…] [tags=…]`（仅四字段；
  `display_name` 缺省/净化后空回退 id；`category`/`tags` 空省略；tags 超 8 附 ` (+N)`）；最多 32 条且整段
  ≤4096 字节 UTF-8（超量/超预算丢尾行，末行 `(+N more; call agents.list)`，N 为未显示总数）；单字段按
  Unicode 标量截断到 64（63 + `…`）；`scrub` + CR/LF/控制字符/U+2028/U+2029 替空格 + trim，字段值不能
  伪造额外名册行；空名册返回空串；同输入字节稳定。接线：`gateway_turn.cr#agent_turn` 起始捕获
  `config_snapshot = @config`，传给 `gateway_dispatch.cr#build_tool_face(agent_name, agent, config_snapshot)`
  （`Face.build(config: config_snapshot)`，`gateway_mcp_client.cr#build_workflow_mcp_executor` 同传 `@config`）
  与 `gateway_topic.cr#token_trigger_messages(..., config_snapshot, ...)`，再到 `gateway_skills.cr#turn_system_prompt`
  在 `tool_protocol_prompt` 后、前台转介前按 `registry.find("agents.list")` 注入 `AgentRoster.prompt(config.agents)`
  （不读 `Config::CURRENT`）；不改技能索引/工具协议/前台转介文案，不加配置开关/DSL。spec 新增
  `spec/agents/agent_roster_prompt_spec.cr`（6 例：排序/四字段/回退省略/空名册/字节稳定、净化/控制字符/
  非法字节/不可伪造行、64 Unicode 标量与 emoji 边界、tags 8 +N、32 条 + 提示、4 KiB 预算与合法 UTF-8）与
  `spec/platform/cli/roster_prompt_e2e_spec.cr`（5 例：默认 allow 全量含自身+技能/工具/名册顺序、allow 排除与
  仅 allow agents.list 与 front desk 不注入、33 agent 上限提示、同快照字节稳定+reload 下一 turn 新快照、
  provider 阻塞 in-flight reload 仍用旧快照）；docs：spec 08 §8.1、spec 13、spec 14、本 WBS；未改提案/示例。
  本地验证：新增 11 例全过；相关定向 318 例 0 失败（1 pending）；全量 3639 examples 2 failures/2 errors/
  11 pending（仅既有 Windows 基线 tui_cli:131/runner_wp5:37/plugin_lifecycle:216/:360）；format-check OK、
  ameba 1043 inspected 0 failures、check_docs 220 FAIL0 WARN65、verify docs 与 anchors(156/72) 通过、
  release build 11,834,368 字节（`sebas 0.8.0 (5f323faa435e)`）；`dispatch_size_spec` 通过
  （`gateway_dispatch.cr` 365 物理/400 屏幕行 ≤400）。PR CI 结果见 PR 正文。
  未验证：真实大规模 agent 配置的 token 成本与 prompt cache 命中、真实 provider 多轮工具调用下的长期表现、
  WP4 #1051 文档全量回写与 WP5 #1052 独立验收。

### M12.4-WP4 契约与文档回写：spec 08/09/10/13 与 CHANGELOG（0.5–1 pd，#1051）

- 目标：把目标校验单源、`agents.list` 只读名册与 system prompt 紧凑名册写回权威 spec 与 CHANGELOG。
- 范围：`spec/08` §8.1（目标存在性 config 单源、`agents.list`、prompt 名册、allow 裁剪与
  front desk 边界、未知目标提示）、`spec/09`（工具 `agents.list` 与管理面同名同义）、`spec/10`
  （字段闭集、低敏、净化、有界预算）、`spec/13`（`src/agents/agent_roster.cr` 与
  `src/tools/agents_list_tool.cr`）；`CHANGELOG.md` 的 `[Unreleased]`（以 PR 号结尾）；实现偏差
  回写契约。无配置字段变更，不动 `examples/`。
- 交付物：四份 spec 回写、CHANGELOG、必要契约勘误。
- 依赖：#1050（WP3）。
- 验收：契约 §8 E9；`check_docs` FAIL=0；verify docs / anchors 通过；无行号锚 / 死链。

### M12.4-WP5 独立验收：E1–E12、故障注入与 M12 门禁增补（1–1.5 pd，#1052）

- 目标：独立复跑 M12.4 全链，证据并入 `docs/design/review/m12-gate.md` 的 M12.4 段，未实测项
  明确标注。
- 范围：隔离实例（临时 data_dir、真实 Gateway + store / 调度 + 捕获型 Provider）逐项验证
  E1–E12；重启后不手动 `get_or_create` 直投；热增 / 热删 / registry-only / config-only 四种目标；
  `agents.list` 字段闭集、allow 裁剪与 front desk 排除；prompt 名册可见性、32 条 / 4 KiB 上限、
  截断 / 净化 / 字节稳定 / 热更新；故障与负例（配置删目标、非法 args、控制字符、超量 agent）；
  对照组（`message_agent` 投递 / max_hops / expect_reply / 幂等、admin `agents.list`、
  `tools.list`、`session.read`、既有协作与工具面不回归）；标准四条、docs-check、verify docs /
  anchors、三平台 CI。
- 交付物：验收记录、`m12-gate.md` M12.4 段、未验证项清单、发版检查清单。
- 依赖：#1051（WP4）。
- 验收：契约 §8 E1–E12 每项有证据或明确「未验证」；任一 No-Go 项复现即阻断并交回实现方；
  WP5 未过不得打 v0.10.0 tag。
- 实现记录（2026-12-25，#1052）：新增验收夹具 `spec/support/m12_4_acceptance_support.cr` 与验收 spec
  `spec/acceptance/m12_4_roster_e2e_acceptance_spec.cr`（8 例）、`spec/acceptance/m12_4_roster_fault_acceptance_spec.cr`
  （2 例）；隔离真实 Gateway + Store/调度 + Fake SMTP + 捕获型 Provider 复跑 E1–E12，详细证据/未验证项见
  `docs/design/review/m12.4-acceptance.md` 与 `m12-gate.md` §9；未改 `src/`、既有业务 spec、提案或 `examples/`。

## 4. DAG 与开工三闸

```text
#1048（WP1）→ #1049（WP2）→ #1050（WP3）→ #1051（WP4）→ #1052（WP5，v0.10.0 发版）
```

- 全部边使用 GitHub 原生 `blocked_by`；正文「依赖」只作人读核对，Automation 不写 depends_on / kind。
- 五包挂同一 M12.4 期子卡 #1047，#1047 挂 Proposal #1034；父卡只聚合，不能替代依赖边。
- Automation order 为 `[12, 4, n]`，排在 M12 主期 `[12, 0, n]`、M12.2 `[12, 2, n]` 与 M12.3
  `[12, 3, n]` 之后；M12 合计 18 包 / 30–49.5 pd，全程序总量 498.5–794.5 pd / 301 包
  （development-plan 口径）。不改变 active 主线。
- 无跨期前置；#185/#186、#714 已交付作复用基座，不建边。
- 只有 active milestone、WP 前置完成证据与外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；三平台 CI 全过。
- WP5 把 E1–E12 逐项映射到证据并写入 `docs/design/review/m12-gate.md` 的 M12.4 段；允许「未实测」，
  不许编证据；大规模 agent 数 token 成本等未验证项单列。
- v0.10.0 使用 manual minor；M12 清零（主期三包 + M12.2 五包 + M12.3 五包 + M12.4 五包全部通过
  各自验收）后发布，并完成三平台资产、sha256 与裸 ubuntu:24.04 容器冒烟；M12.4-WP5 未过不得打 tag。
- 任一 No-Go 复现即阻断：「配置里的 agent 重启后仍 unknown」「已删 agent 仍可投」「名册泄露
  persona / 凭据 / 会话 / 模型密钥」「allow 排除或 front desk 仍见名册」「system prompt 随 agent
  数无界膨胀」「配置外目标被受理」。

## 6. 风险

- **Prompt 成本**：名册每 turn 注入，32 条 / 4 KiB 上限未在真实大团队配置上实测；上限为落地值，
  可按实测调整，但「必须有界」是契约约束。
- **Prompt cache**：名册按 id 排序、无时间 / 会话字段，同配置字节稳定；任何随会话变化的字段都会
  破坏前缀缓存，须 spec 锁定。
- **字段可控但可能恶意**：display_name 由运维配置，可能含换行 / 控制字符；必须净化并单行渲染。
- **热更新竞态**：turn 起始快照在 reload 后仍保持旧值，下一 turn 才生效；未做并发 reload 压测。
- **未实测**：大规模 agent 数下的 prompt 开销与可读性、`agents.list` 全量结果对长上下文的影响、
  多语言显示名截断后的可读性均未实测，不得宣称已验证。
