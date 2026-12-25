# Agent 同僚发现与目标校验：配置真值、agents.list 与 system prompt 名册（Proposal）

> 状态：**accepted**（2026-12-21 定稿）；实现进度以期子卡 #1047 为准。
> Tracking：[Proposal #1034](https://github.com/ShiningRay/sebas/issues/1034)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1034#issuecomment-7902721581)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1034#issuecomment-7898568656)。
> 关联：[spec/08](../spec/08-multi-agent.md)（§8.1 协作）、[spec/09](../spec/09-admin-protocol.md)（管理面）、
> [spec/10](../spec/10-security.md)、[spec/13](../spec/13-module-layout.md)。
> WBS：[m12-agent-roster-discovery.md](../plan/wbs/m12-agent-roster-discovery.md)。
> 修订记录：2026-12-21 初稿并定稿入排 M12.4；按 Maintainer 指令「通过 #1034，排 M12」与研判评论勾选口径。

## 1. 背景

`message_agent` 已接通（#185/#186），但 Agent 无从知道「有哪些同僚」，且目标校验用的
`AgentRegistry` 与配置真相源脱节——重启后已配置的 agent 会被判 unknown。2026-12-21 在
`origin/main` `1c8ab512` 复核：

- **模型侧没有名册**：`turn_system_prompt` 只拼技能索引 + 工具协议 + 前台转介，不注入 agent 列表；
  内置工具面没有 `agents.list`（它只是管理面 IPC/HTTP 命令，LLM turn 调不到）；`message_agent`
  描述不带收件人清单，未知目标只回 `unknown target agent '<id>'`，不列候选。模型能拿到的 id
  只来自用户指令、memory/skills 文本、收到的协作消息署名。
- **目标校验与配置真相源脱节**：`Messenger#send_message` 用 `@registry.get(to_agent)` 判存在，
  而 Gateway 启动时的 `AgentRegistry` 是空内存表、`get` 只查内存 hash，启动/重载没有
  `get_or_create` 调用；投递端 `admit_collaboration` 却看 `@config.agents[to_agent]?`。同一件
  「目标是否存在」有两个真相源，于是重启后配置内 agent 被判 unknown；e2e 只能手工
  `get_or_create("main"/"work")` 才过。
- **可复用件已就位**：`Tools::Face.build` 统一做 `agent.tools.allow` 裁剪与前台收窄；
  `Tool` 已带 `ReplaySemantics` / `Risk` / `SideEffect` 元数据；管理面 `agents.list` 已从
  `Config::CURRENT.get.agents` 读出 id/display_name/category/tags；热重载整体替换 `@config`。

本提案补「发现 + 目标校验」缺口，不重开已关闭的 #184，不改 `message_agent` 既有的投递 /
expect_reply / max_hops 契约。

## 2. 现状与缺口（2026-12-21 基线）

| 事实 | 位置 | 与本契约的差距 |
|---|---|---|
| `turn_system_prompt` 只拼技能索引、工具协议与前台转介，不注入 agent 列表 | `src/platform/cli/gateway_skills.cr` | 模型不知道有哪些同僚 |
| 默认工具面无 `agents.list`；`agents.list` 只是管理面 IPC/HTTP 命令，读 `Config::CURRENT.get.agents` | `src/tools/executor.cr`、`src/admin/service/commands.cr` | LLM turn 拿不到名册 |
| `message_agent` 描述无收件人信息；未知目标只回 `unknown target agent '<id>'`（`unknown_agent`） | `src/orchestration/collaboration/collaboration.cr` | 模型只能从上下文猜 id |
| `Messenger#send_message` 用 `@registry.get(to_agent)` 判存在；Gateway 启动 `AgentRegistry.new(@data_dir / "agents")` 是空内存表，`get` 只查内存 hash；启动/重载无 `get_or_create` | `src/orchestration/collaboration/collaboration.cr`、`src/platform/cli/gateway.cr`、`src/agents/agents.cr` | 重启后配置内 agent 被判 unknown |
| `admit_collaboration` 判 `@config.agents[to_agent]?`；`RegistryDualView#sync_config_agents` 只有 spec 调用 | `src/platform/cli/gateway_collaboration.cr`、`src/agents/agents.cr` | 同一「目标存在」有两个真相源 |
| e2e 必须手工 `get_or_create("main"/"work")` 才能过 | `spec/platform/cli/collaboration_delivery_spec.cr` | 测试掩盖缺口 |
| `Tools::Face.build` 已统一 allow 裁剪与前台收窄；工具元数据已有 Safe/Low/ReadOnly | `src/tools/face.cr`、`src/tools/registry.cr` | 新名册工具应走同一装配，不自建可见性 |
| 热重载整体替换 `@config` | `src/platform/cli/gateway_reload.cr` | 回调闭包可随新配置生效 |

## 3. 裁决记录（2026-12-21）

Maintainer 指令「通过 #1034，排 M12」，按研判评论四项勾选（以下编号同研判评论）：

| 编号 | 裁决 | 落地口径 |
|---|---|---|
| Q1 | 目标校验修法 = A | `Messenger` 注入 `->(id : String) { @config.agents.has_key?(id) }` 回调；与 `admit_collaboration` 同源，热重载随 `@config` 换新，不建目录 |
| Q2 | 发现面形态 = C | 只读工具 `agents.list` 与 system prompt 紧凑名册两者都做 |
| Q3 | 名册字段 = A | 只出 `id` / `display_name` / `category` / `tags`，按 id 排序；不扩 `AgentConfig`、不返回 `model` |
| Q4 | 名册可见性 = A | 所有 agent 默认可见全部配置 agent（受 `agent.tools.allow` 裁剪）；front desk 不开放，仍只留 `session.read` |

原提案 Q6 边界维持：只补 `message_agent` 的发现与校验，不碰 subagent / DSL。

**Scribe 落地细化（不新增裁决）**：① 工具结果固定 JSON `{"agents":[…]}`，按 id 升序、字段闭集；
② 名册 prompt 最多 32 条、整段 ≤ 4 KiB、字段单值截断到 64 个 Unicode 标量（详见 §5.4）；
③ `message_agent` 描述与 `unknown_agent` 文案指向 `agents.list`，不枚举具体候选 id、不改错误码；
④ 管理面 `agents.list` 的四个公共字段与工具共享配置投影纯函数，管理面回执字段不变。

## 4. 目标与非目标

目标：

- 任一 agent 在一个 turn 内能查到当前配置的全部 agent（`id` + 可读名 + `category` / `tags`），
  既可调用只读工具 `agents.list`，也可从 system prompt 的紧凑名册看到。
- 目标是否存在只认 `Config.agents` 一个真相源：重启 / 热重载 / 热增删后行为一致，配置外或
  已删 agent fail-closed 拒投，不再出现「配置有但 registry 无」。
- 名册只读、低敏、受 `agent.tools.allow` 裁剪；不含 persona、凭据、会话、模型密钥等；
  front desk 不开放；不因 agent 数量多而让 system prompt 无界膨胀。
- 文档（§8.1 / §9 / §10 / §13）与 CHANGELOG 同步，spec 覆盖重启后直投、发现与 allow 裁剪。

非目标：

- 不重开 #184，不改 `message_agent` 的投递 / expect_reply / max_hops / 幂等 / 恢复契约；
  不碰 subagent / DSL / fork 默认只读档。
- 不做按 display_name 模糊匹配、不按 agent 归属裁剪、不新增可见性配置；不扩 `AgentConfig`
  （不加 `description` / `model` 名册字段）；不改管理面 `agents.list` 回执形状。
- 不新增配置键、存储表或迁移；不改 `AgentRegistry` 的目录 / SOUL / 模板路径语义。
- 不宣称大团队规模下的 prompt token 成本已经实测。

## 5. 设计

### 5.1 链路与不变量

```text
Config.agents（唯一真相源）
  ├─ Gateway#build_collaboration_messenger → target_exists 回调（读 @config）
  │    → Messenger#send_message 存在校验 → admit_collaboration 的 @config.agents[to]? 复核
  ├─ Agents::AgentRoster.entries(config.agents) → agents.list 工具（默认工具面 → allow 裁剪）
  └─ Agents::AgentRoster 渲染 → turn_system_prompt（仅当生效工具面含 agents.list）
```

1. **目标存在性只认 `Config.agents`**：`AgentRegistry` 不参与存在性判定；发送 / 接收不得
   为了校验而在磁盘创建目录或默认 SOUL.md。
2. **名册只是配置投影**：只读、字段闭集，工具与 prompt 用同一纯函数、同一排序（id 字典序）；
   不含 persona、凭据、会话、模型密钥等。
3. **`agent.tools.allow` 是唯一裁剪入口**：工具被 allow 裁掉或前台收窄掉，prompt 名册也不注入；
   front desk 的 `READ_ONLY_TOOLS` 仍只 `session.read`。
4. **热更新换 `@config` 引用**后，下一次发送与下一次 turn 按新配置；不重建 Messenger，不调用
   `sync_config_agents`。
5. **既有协作契约不动**：投递、`expect_reply`、`max_hops`、`delivery_id`、hop memo 与幂等恢复
   语义保持不变。

### 5.2 目标校验单源（M12.4-WP1， #1048）

- `Messenger` 构造注入 `target_exists : Proc(String, Bool)`（必填，无 `AgentRegistry` 回退），
  `send_message` 以 `@target_exists.call(to_agent)` 判存在；不再持有 `AgentRegistry`。
- `Gateway#build_collaboration_messenger` 注入 `->(id : String) { @config.agents.has_key?(id) }`：
  闭包读 Gateway 的 `@config` 字段，reload 末尾换引用后下一条发送立即生效；不重建 Messenger。
- `admit_collaboration` 的 `@config.agents[to_agent]?` 校验保持最终权威，不改其语义；成功入队
  仍走既有 admission。未知目标：`send_message` 返回 nil → `MessageAgentTool` 仍回
  `unknown_agent` / Permanent，不写 intent、不入队。
- 全仓 `Messenger.new` 调用点（`src/platform/cli/gateway_dispatch.cr` 与
  `spec/agents/collaboration_spec.cr`、`spec/platform/cli/collaboration_delivery_spec.cr` 等）
  一并迁移到回调；删掉 e2e 里为过测手工 `get_or_create("main"/"work")` 的步骤。
- `MessageAgentTool` 描述与 `unknown_agent` 文案提示先调 `agents.list`（例如
  `unknown target agent '<id>'; call agents.list for available ids`），不枚举具体候选 id，
  错误码与 fail-closed 语义不变。
- 不新增 `sync_config_agents` 生产调用点；`AgentRegistry` 仍服务目录 / SOUL / 模板路径，
  `RegistryDualView` 既有 spec 保留。校验路径不创建目录、不写 SOUL.md。

### 5.3 `agents.list` 只读名册工具（M12.4-WP2， #1049）

- 新增纯模块 `src/agents/agent_roster.cr`：`Entry`（`id` / `display_name` / `category` / `tags`）
  与 `entries(agents)`，按 id 字典序；不读 registry、磁盘或会话，不做 IO。管理面 `agents.list`
  的四个公共字段也改由该纯函数生成，回执字段与顺序不变。
- 新增 `src/tools/agents_list_tool.cr`（`AgentsListTool`）：name `agents.list`，描述提示用于
  `message_agent` 的合法 id；`ReplaySemantics::Safe` / `Risk::Low` / `SideEffect::ReadOnly`；
  无副作用、无审批、无 ledger。
- 注册进 `Tools.default_registry` 基础面（`source=base`，不新增 Face source 词表）；因此默认
  工具面可见，再经 `Tools::Face.build` 的 `restrict_to` 按 `agent.tools.allow` 裁剪；前台收窄
  仍只留 `session.read`（`Reception::READ_ONLY_TOOLS` 不改），Fork `DEFAULT_READ_ONLY` 不改。
- 参数闭集：无参数；任何非空 args → `invalid_args` / Permanent。结果 JSON 固定为
  `{"agents":[{"id":…,"display_name":…|null,"category":…|null,"tags":[…]}]}`，字段恰这四个、
  按 id 升序；空配置返回 `{"agents":[]}`；缺省 `display_name`/`category` 为 null，tags 缺省 []。
- 每次调用读调用时配置（`Config::CURRENT.get.agents`，与 admin 同源），不缓存、不读
  `AgentRegistry`；不返回 `model` / `avatar` / `persona` / 凭据 / 会话 / skills。
- `tools.list` 能列出该工具且 source/side_effect/risk 标注正确；既有工具、admin 命令与 allow
  语义不回归。管理面仍是需 token 的管理命令，工具是模型面只读子集，两者不共用执行通道。

### 5.4 system prompt 紧凑名册（M12.4-WP3， #1050）

- 在 `turn_system_prompt` 追加独立名册段（技能索引 / 工具协议之后、前台转介之前）；仅当本 turn
  生效工具面含 `agents.list` 时出现（`face.effective` 判定，等同 allow 裁剪 + 前台收窄）；
  生效面不含 `agents.list` 或名册为空时不注入。
- 数据源：当 turn 起始的配置快照（`agent_turn` 的 `@config`，不重新读 `Config::CURRENT`）的
  `agents`；与 `agents.list` 同用 `AgentRoster.entries`。按 id 升序，固定 header，每行一个 agent；
  `display_name` 缺省回退 id，`category` / `tags` 缺省省略；行内只含这四个字段。
- 有界（Scribe 落地值）：最多 32 条（id 升序前 32），超出末行 `(+N more; call agents.list)`；
  整段 UTF-8 字节 ≤ 4 KiB；单字段（display_name / category / 单 tag）截断到 64 个 Unicode 标量
  并带省略标记；每行 tags 最多 8 个（超出 `+N`）；截断按 Unicode 标量边界，输出合法 UTF-8。
- 净化：CR / LF / 控制字符替换为空格、trim；字段值不得伪造额外名册行或标题，只作数据；
  空显示名回退 id。
- 稳定：同配置快照、同生效面 → 同字节输出（无时间、会话、usage 计数）；热更新后下一 turn 用新
  快照，in-flight turn 不变。
- 不加配置开关 / DSL 字段；不改技能索引、工具协议与前台转介文案。

### 5.5 兼容与热更新边界

- `message_agent` 的入参 / 回执结构、错误码（除文案提示）与投递语义不变；`expect_reply` /
  `max_hops` / delivery_id / 幂等与恢复不回归。
- `AgentRegistry` 目录 / SOUL / 模板路径语义不变；无数据库迁移、无新配置键；`examples/` 不动。
- 管理面 `agents.list` 回执形状不变（仍含 model、avatar、avatar_kind 等）；模型面工具仅四字段子集。
- 热更新：reload 成功后 `@config` 换引用，下一条发送与下一 turn 按新配置；失败 reload 保留旧
  快照，行为不变。无需重建 Messenger，也不调用 `sync_config_agents`。
- 其它 agent / 渠道 / workflow / fork 的既有工具面与 allow 行为不变；front desk 仍只 `session.read`。

## 6. 契约变更清单（M12.4-WP4， #1051）

- `docs/design/spec/08-multi-agent.md` §8.1：目标存在性只认 `Config.agents`（Messenger 回调 +
  `admit_collaboration` 复核）；`agents.list` 只读工具与 prompt 紧凑名册；`agent.tools.allow` 裁剪、
  front desk 不开放、未知目标提示与既有投递契约不变。
- `docs/design/spec/09-admin-protocol.md`：模型工具 `agents.list` 与管理面同名同义、四字段子集；
  管理面回执不变。
- `docs/design/spec/10-security.md`：名册字段闭集与低敏、无 persona/凭据/会话/模型密钥、allow
  裁剪与前台边界、控制字符净化、有界预算。
- `docs/design/spec/13-module-layout.md`：新增 `src/agents/agent_roster.cr` 与
  `src/tools/agents_list_tool.cr`。
- `CHANGELOG.md` 的 `[Unreleased]` 条目（按仓库 marker 口径、以 PR 号结尾）；实现偏差回写契约。
  无配置字段变更，不动 `examples/`。

## 7. 工作包切片（M12.4）

| 包 | 内容 | 估时 | issue |
|---|---|---|---|
| M12.4-WP1 | 目标校验单源：Messenger 配置真值回调与 Gateway 接线 | 1–1.5 pd | #1048 |
| M12.4-WP2 | `agents.list` 只读名册工具：配置投影、工具面与 allow 裁剪 | 1.5–2.5 pd | #1049 |
| M12.4-WP3 | system prompt 紧凑名册：有界、稳定、净化与可见性 | 1–1.5 pd | #1050 |
| M12.4-WP4 | 契约与文档回写：spec 08/09/10/13 与 CHANGELOG | 0.5–1 pd | #1051 |
| M12.4-WP5 | 独立验收：E1–E12、故障注入与 `m12-gate.md` M12.4 段 | 1–1.5 pd | #1052 |

合计 **5–8 pd**；五包挂期子卡 #1047，#1047 挂 Proposal #1034。Automation order 为 `[12, 4, n]`，
排在 M12 主期 `[12, 0, n]`、M12.2 `[12, 2, n]` 与 M12.3 `[12, 3, n]` 之后。M12 合计变为
**18 包 / 30–49.5 pd**；全程序总量（development-plan 口径）**498.5–794.5 pd / 301 包**
（weekly 口径 488.5–777 pd / 291 包）。不改变当前 active 主线与 M12 标题。

依赖（全部原生 `blocked_by`）：WP1(#1048) → WP2(#1049) → WP3(#1050) → WP4(#1051) → WP5(#1052)；
无跨期前置（#185/#186 已交付，作复用基座，不建边）。开工仍须 active milestone、前置完成证据与
外部依赖三闸。

## 8. 验收口径（E1–E12）

- **E1（WP1）重启后直投**：`Gateway.new(config)` 后不手动 `get_or_create`，`message_agent` 发往
  配置内 agent 得 `queued` 且 admission accepted；既有 e2e 手工建实例步骤已删除。
- **E2（WP1）配置单源与热更新**：配置外 id 为 `unknown_agent`（Permanent）、不写 intent；仅
  registry 有而 config 无仍 `unknown_agent`；reload 热增后可投、热删后拒投；`admit_collaboration`
  的 config 校验保持唯一权威；校验路径不建目录 / SOUL.md；不新增 `sync_config_agents` 调用点。
- **E3（WP1）既有协作契约回归**：`max_hops` / `expect_reply` / `delivery_id` / hop memo / 幂等与
  恢复语义不变；`MessageAgentTool` 描述与 `unknown_agent` 文案含 `agents.list` 提示、不列候选 id；
  错误码不变。
- **E4（WP2）`agents.list` 字段闭集与排序**：结果 JSON 顶层仅 `agents`，每项恰为 id /
  display_name / category / tags，按 id 升序；空配置为 `{"agents":[]}`；缺省字段 null / []；
  不含 model / avatar / persona / 凭据 / 会话 / skills。
- **E5（WP2）工具面与 allow 裁剪**：`agents.list` 进默认基础面（`source=base`），
  `Safe` / `Low` / `ReadOnly` 元数据正确；`tools.list` 可见；`tools.allow` 不含时不可见，默认
  `*` 可见；front desk 仍仅 `session.read`；无副作用 / 无 ledger；非空 args → `invalid_args`；
  admin `agents.list` 回执形状不变且与工具共用纯函数。
- **E6（WP3）prompt 名册可见性与内容**：allow 默认时每个 agent 的 system prompt 含按 id 排序的
  名册（含自身），仅四字段；`tools.allow` 不含 `agents.list` 或 front desk 时名册段不出现；空
  名册不注入；既有技能索引 / 工具协议 / 前台转介文案不回归。
- **E7（WP3）有界、截断与净化**：超量 agent 命中 32 条上限并显示 `(+N more; call agents.list)`；
  整段 ≤ 4 KiB；字段截断按 Unicode 标量边界且合法 UTF-8；CR/LF/控制字符不产生额外名册行；
  超长 tags 命中 8 个上限。
- **E8（WP3）稳定性与热更新**：同配置快照、同生效面跨 turn 字节相同；reload 后下一 turn 按新
  配置渲染（新增 / 删除 agent 反映），in-flight turn 不变。
- **E9（WP4）文档回写**：spec 08/09/10/13 与 CHANGELOG 和实现一致；`check_docs` FAIL=0；
  verify docs / anchors 通过；无行号锚与死链；CHANGELOG 条目以 PR 号结尾。
- **E10（WP5）安全与隐私边界**：名册字段闭集不含 persona / 凭据 / 会话 / 模型密钥；配置外与
  已删目标 fail-closed；allow 排除与 front desk 看不到名册；控制字符不能伪造名册行；名册有界。
- **E11（WP5）门禁与回归**：标准四条（format-check / spec / lint / release）+ `check_docs.rb`
  FAIL=0 + verify docs/anchors；三平台 CI 全过；既有 message_agent / tools.allow / admin
  `agents.list` / `tools.list` / `session.read` / 其它工具面不回归。
- **E12（WP5）独立验收与门禁证据**：E1–E11 由 WP5 独立复验并逐项写入
  `docs/design/review/m12-gate.md` 的 M12.4 段；未实测项（大规模 agent 数 token 成本等）明确
  标「未验证」；WP5 未过不得打 v0.10.0 tag。

## 9. 风险与未验证项

- **Prompt 成本**：名册每 turn 注入，32 条 / 4 KiB 上限未在真实大团队配置上实测 token 成本；
  上限为落地值，后续可按实测调整，但「必须有界」是契约约束。
- **Prompt cache**：名册按 id 排序、无时间/会话字段，同配置字节稳定；若实现引入随会话变化
  的字段会破坏前缀缓存，须 spec 锁定。
- **配置字段可控但可能恶意**：display_name 等由运维配置，可能含换行/控制字符；净化与单行
  渲染必须锁定，不能伪造名册行或额外指令。
- **热更新竞态**：turn 起始的快照在 reload 后仍保持旧值；下一 turn 才生效。未做并发 reload
  压测，须在 WP5 验证。
- **未实测**：大规模 agent 数下的 prompt 开销与可读性、`agents.list` 全量结果对长上下文的
  影响、多语言显示名截断后的可读性均未实测，不得宣称已验证。

## 10. 实现回写与落地事实（M12.4-WP1–WP4，#1051，2026-12-25）

本节只记录 #1048/#1049/#1050 已合入实现与 §5.3–§5.5 的落地细化，不改 §3 裁决；与上文有出入处
保留上文，差异列明并报 Coordinator/Maintainer。

- **目标校验单源**：`Messenger` 构造必填 `target_exists : Proc(String, Bool)` 并移除 `AgentRegistry`；
  `send_message` 以回调判存在，Gateway 注入 `->(id : String) { @config.agents.has_key?(id) }`（读当前
  `@config`，reload 换引用后下一条发送生效）；`admit_collaboration` 仍以 `@config.agents[to]?` 为最终
  权威。未知/已删目标返回 nil，`MessageAgentTool` 回 `unknown_agent` / Permanent（描述与文案提示
  `agents.list`，文案为 `unknown target agent '<id>'; call agents.list for available ids`）；校验路径
  不建目录、不写 `SOUL.md`，不调用 `sync_config_agents`；投递、`expect_reply`、`max_hops`、幂等/恢复不变。
- **`agents.list` 工具**：`AgentsListTool` 注册于 `Tools.default_registry` 基础面，`ReplaySemantics::Safe` /
  `Risk::Low` / `SideEffect::ReadOnly`；`face.cr#source_of` 显式映射 `base`，`tools.list` 标注不变；
  每次调用读 `Config::CURRENT.get.agents`，经 `AgentRoster.entries` 按 id 升序投影，结果恒为
  `{"agents":[{"id":…,"display_name":…|null,"category":…|null,"tags":[…]}]}`（空配置 `{"agents":[]}`），
  不含 model/avatar/persona/凭据/会话/skills；参数须为空对象/无参，非对象或非空 args 回
  `invalid_args` / Permanent；默认 `tools.allow=*` 可见，`agent.tools.allow` 可将其排除；前台
  `READ_ONLY_TOOLS` 仍只 `session.read`，Fork `DEFAULT_READ_ONLY` 不变；管理面 `agents.list` 仍走需
  token 管理通道，四字段复用同一 `AgentRoster.entries`，保留原有 `origin`/`model`/`avatar`/
  `avatar_kind`/`persona`/`skills` 等字段与顺序。
- **prompt 紧凑名册落地格式**：固定 header `## Agent roster`；每个显示条目独立一行
  `- id=<id> display_name=<display_name> [category=<category>] [tags=<tag1,tag2,…>]`（仅四字段；
  `category` 为空省略，`tags` 为空省略，`display_name` 缺省或净化后为空回退 id）。超量或超预算丢尾行并
  另起末行 `(+N more; call agents.list)`（N 为未显示总数，含超 32 与预算裁掉的条目）；最多 32 条、
  整段 UTF-8 ≤ 4096 字节；`display_name`/`category`/单 tag 超 64 Unicode 标量时取前 63 + `…`
  （U+2026），每行最多显示 8 个 tag，超出以 ` (+N)` 结尾；`id` 仅净化不截断。字段先 `scrub` 非法
  UTF-8→U+FFFD，CR/LF/控制字符/U+2028/U+2029 替换为空格并 trim；字段值只作数据，不能伪造额外名册行
  或标题。空名册返回空串不注入；同配置快照与同生效面输出字节稳定、无时间/会话/usage。
- **可见性与热更新落地**：`gateway_turn.cr` 在 `agent_turn` 起始捕获 `config_snapshot = @config`，
  传 `build_tool_face`（`Face.build(config: config_snapshot)`）与 `turn_system_prompt`；名册段位于
  技能索引/工具协议之后、前台转介之前，仅当 turn 生效工具面含 `agents.list`
  （`registry.find("agents.list")`，即 allow 裁剪 + 前台收窄后的 `face.effective`）且名册非空时注入，
  名册数据取该配置快照、不重读 `Config::CURRENT`；front desk 不注入名册。热更新成功后下一 turn/下一次发送使用新 `@config`，
  in-flight turn 保持旧快照；reload 失败保留旧快照；不加配置开关/DSL，不改既有技能索引、工具协议、
  前台转介文案。`gateway_mcp_client.cr#build_workflow_mcp_executor` 同传当前 `@config`。
- **偏差/边界**：§5.4 未要求截断 `id`，实现按上仅对 `display_name`/`category`/tag 做 64 标量截断；
  §5.3「非空 args」实现同时拒绝非对象 args；管理面回执保留 model/avatar 等字段是 §5.5 兼容边界，
  不属于模型名册字段闭集。未验证项：大规模 agent 数（>32 / 大字段）的真实 token 成本与 prompt cache
  命中、真实 provider 多轮工具行为；WP5 #1052 独立验收待做。
- **证据**：WP1–WP3 已合入 PR #1258/#1260/#1263（#1048/#1049/#1050）；spec 位于 `spec/agents/`
  （`agent_roster_spec.cr`、`agent_roster_prompt_spec.cr`）、`spec/tools/agents_list_tool_spec.cr`、
  `spec/admin/agents_list_roster_spec.cr`、`spec/platform/cli/`（`collaboration_target_source_spec.cr`、
  `roster_prompt_e2e_spec.cr`）。
