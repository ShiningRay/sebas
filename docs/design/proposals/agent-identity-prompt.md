# Agent 身份与运行环境注入：turn system prompt 前置结构化身份块

> 状态：**accepted**（2026-12-23 定稿）；实现进度以 M11.8 期子卡为准。
> Tracking：[Proposal #1134](https://github.com/ShiningRay/sebas/issues/1134)。
> 期子卡：[#1147](https://github.com/ShiningRay/sebas/issues/1147)；工作包 #1215（WP1 任务包）、#1150（WP3）。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1134#issuecomment-7997062133)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1134#issuecomment-7994074162)。
> 关联契约：[agent-memory-layers.md](agent-memory-layers.md) §4.2（#957，注入顺序随本文回写）；
> [agent-roster-discovery.md](agent-roster-discovery.md)（#1034，名册字段边界）。
> WBS：[m11-agent-identity-prompt.md](../plan/wbs/m11-agent-identity-prompt.md)。
> 修订记录：2026-12-23 初稿，按提案 / 研判建议口径定稿并排入 M11.8。
> 2026-12-24 按 [work-package-bundling.md](../process/work-package-bundling.md) §7 收拢未开工小卡：
> 原 WP1+WP2 并入 #1215 任务包；仅更新排期引用与卡片映射，契约行为口径不变。
> 2026-12-25 WP1 #1215 实现回写：落地 IdentityFacts/IdentityPrompt、identity.inject 配置链与校验、
> turn system prompt 身份块接线与 fork 快照共用；实现细节与口径见 §13。
> 2026-12-25 WP3 #1150 验收与探针矩阵留证：E1–E10 复核、中英探针矩阵/未验证项见 §14，
> 证据并入 [m11-gate.md](../review/m11-gate.md) M11.8 段；文档回写 spec 06/08/12/13、README 与 CHANGELOG。

## 1. 背景与事实边界

2026-12-23 在 `origin/main` 复核，提案列出的现状约束成立：

- `turn_system_prompt`（`src/platform/cli/gateway_skills.cr`）只拼技能索引、`tool_protocol_prompt`
  与前台转介；`agent_name` 在签名中但未进入任何身份字段。
- `tool_protocol_prompt`（`src/platform/cli/gateway_dispatch.cr`）只约束「能力」问答，没有约束
  「你是谁 / 什么模型 / 谁开发了你」。
- `AgentInstance` 读写 `agents/<id>/SOUL.md`，主 turn 不读它；#957（M11.3-WP2）契约 §4.2 的
  启动注入写的是「`turn_system_prompt` 最前 = SOUL → MEMORY → USER」，且受 `memory.inject.enabled`
  控制，不含 model/provider/运行环境，也未实现。
- 真相源已在手边：`Config::AgentConfig` 有 `display_name` / `model` / `provider` /
  `provider_ref`；`Providers.resolve` 是 provider/model 生效解析单点；`Sebas.version_string`
  提供产品名与版本；`identity` 配置块目前不存在。
- 直接后果：被问「你是谁」时模型用训练先验填空，可能自称其他产品、模型或宿主。

## 2. 目标与非目标

目标：

- 每个 turn 的 system 消息最前带一段结构化、可审计的「身份与环境」块：Agent id 与 display_name、
  产品名与版本、生效 model 与 provider、平台（OS）、可选渠道、日期/时间与时区；字段缺失显式
  `unknown`，不静默省略。
- 配一条身份问答硬规则：身份类问题只使用该块与工具清单；未列出的一律答「未提供」，禁止自称其他
  产品、模型、厂商或宿主；用与用户相同的语言回答。
- `identity.inject.enabled` 全局 + per-agent 开关，默认开，与 `memory.inject.enabled` 完全解耦。
- 稳定事实在前、易变时间在块尾；同一 turn 内确定性输出，时钟可注入；fork 快照与主 turn 共用同一
  组装函数。

非目标：

- #957 的 SOUL/MEMORY/USER 注入实现、#1131 的配置自省与自改工具、按需身份查询工具。
- 注入 API key、`base_url`、配置文件路径、cwd、peer id 或其他 agent 信息。
- 把「模型一定不胡说」写成自动化断言；能力/限制问答仍归工具协议。

## 3. 裁决记录

Maintainer 指令「通过 #1134，排 M11」；研判评论 Q1–Q9 未逐项勾选，按提案 / 研判建议口径定稿：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1 | 字段集与隐私 | 默认注入 agent_id、display_name、product+version、model、provider、platform(OS)、日期；channel 有值才出现；cwd 默认否；API key / base_url / 配置路径 / peer id 一律不进块 |
| Q2 | 时间粒度与缓存 | 默认 `date`（`2026-12-23`）保前缀缓存稳定；`time: timestamp|date|off` 可配；易变时间只放块尾 |
| Q3 | 开关语义 | `identity.inject.enabled` 默认 true，per-agent 覆盖，与 `memory.inject.enabled` 完全解耦；关闭时 system 消息与现状逐字节一致 |
| Q4 | 顺序 | 身份块 → SOUL/MEMORY/USER → 技能索引 → 工具协议 → 前台转介；接受设计时回写 #957 契约 §4.2 |
| Q5 | fork / 子 agent | 快照取「父身份 + fork 角色」，与主 turn 共用同一 build 函数；role 沿用现有 role note，不重复进身份字段 |
| Q6 | fallback | 报本次请求 `Providers.resolve` 的实际生效 model/provider（fallback 命中就报 fallback） |
| Q7 | 多语言 | 不注入 language 字段，规则写「用与用户相同的语言回答」 |
| Q8 | 与 #1131 边界 | 身份块是固定最小子集；`IdentityFacts.from_config(agent, resolved)` 单一投影供块与 #1131 共用 |
| Q9 | 验收 | 自动化只断言注入内容；模型行为用中英身份探针矩阵人工记录，未验证项单列 |

## 4. 身份事实与纯函数组装（WP1）

### 4.1 IdentityFacts 字段闭集

`src/agents/identity_prompt.cr` 定义 `IdentityFacts`：`agent_id`、`display_name`、`product`、
`version`、`model`、`provider`、`now`、`time_zone`、`platform`、`channel`。不读文件、
不读 ENV；事实由调用方从配置与运行态投影。cwd 不在此结构内。

### 4.2 IdentityPrompt.build 输出形状

固定小标题与字段顺序；稳定事实在前、时间在最后；空值显式 `unknown`；单行转义与换行清理。

```text
## Identity and environment

- Agent: main (Sebas Assistant)
- Product: Sebas 0.11.0 (abcdef123456)
- Model: deepseek-chat
- Provider: deepseek
- Platform: linux
- Channel: lark
- Date: 2026-12-23

When asked who or what you are, answer strictly from this block and the tool list.
If a fact is not listed here, say it is not provided. Never claim to be another
product, model, vendor, or host. Answer in the same language the user used.
```

- `Agent` 行：`<agent_id> (<display_name>)`，display_name 缺失写 `unknown`。
- `Product` 行：取自 `Sebas.version_string`（版本 + rev），不另拼版本号。
- `Model` / `Provider` 行：取 `Providers::Resolution` 的生效值，空白或缺失写 `unknown`。
- `Platform` 行：`linux` / `windows` / `macos` / `unknown`（编译期 flag 映射）。
- `Channel` 行：仅当渠道值非空时出现；只写渠道类型，不写账号或 peer。
- 时间行：`time: date` 输出 `Date: YYYY-MM-DD`；`timestamp` 输出
  `Time: YYYY-MM-DDTHH:MM±HH:MM`（分钟粒度、本地时区偏移）；`off` 整行不出现。
- 同一 `IdentityFacts` 必得相同输出；`build` 不读当前时间，时间由 facts 传入。

### 4.3 单一投影

`IdentityFacts.from_config(agent, resolved)` 为唯一配置投影：输入 `Config::AgentConfig` 与
`Providers::Resolution`（及可注入的时钟/时区/平台/渠道）；不手拆 `model` 前缀，不另建第二套
字段口径。#1131 的配置自省工具后续复用同一投影。

### 4.4 隐私与转义

块内与错误信息不得含 API key、`base_url`、配置文件路径、cwd、peer id 或其他 agent 信息；
字段值中的换行与列表标记转义为单行文本，避免破坏块结构或注入额外指令。

## 5. 配置与开关（WP1）

### 5.1 配置形状

```yaml
identity:
  inject:
    enabled: true      # 默认 true
    time: date         # date | timestamp | off，默认 date
agents:
  main:
    identity:
      inject:
        enabled: false # per-agent 覆盖；未写字段继承全局
```

### 5.2 默认值与继承

继承链：内置默认（`enabled: true`、`time: date`）→ 顶层 `identity.inject` → `agents.<id>.identity.inject`。
per-agent 只覆盖显式写出的字段；未知键、非布尔 `enabled`、非法 `time` 枚举在装载期拒绝并保留旧配置。

### 5.3 与 #957 解耦

`identity.inject.enabled` 与 `memory.inject.enabled` 相互独立：关闭记忆注入不影响身份块，关闭身份块
不影响记忆注入；两者都关时 system 消息与变更前逐字节一致。`memory.inject` 由 #957 实现，本契约不
新增或依赖该字段。

## 6. turn 接线（WP2）

### 6.1 顺序与 #957 契约回写

`turn_system_prompt` 顺序固定为：**身份块 → SOUL/MEMORY/USER（#957）→ 技能索引 → 工具协议 →
前台转介**。身份块是 system 消息首段。接受本文时同步回写
[agent-memory-layers.md](agent-memory-layers.md) §4.2，消除「同一注入点两套最前」；#957 的
`memory.inject.enabled` 只控制记忆层，不控制身份块。

### 6.2 生效 model / provider

取本次请求 `Providers.resolve` 的实际生效 `Resolution`：fallback 命中就报 fallback 的 provider/model；
prompt 层不自行拆分 `model` 前缀，也不读配置原文猜测。

### 6.3 时间、平台与渠道

时间来自可注入时钟，默认本地时区；`timestamp` 为分钟粒度带偏移（`2026-12-23T20:31+08:00`）。
平台取编译期 OS 映射。渠道来自当前会话的来源渠道类型，缺省时不出现 `Channel` 行。

### 6.4 开关关闭逐字节一致

`identity.inject.enabled=false`（全局或 per-agent）时 `turn_system_prompt` 不追加身份块，返回与变更前
逐字节一致的 system 消息；不得顺带改动技能索引、工具协议或转介文案。

## 7. fork 快照口径（WP2）

`SnapshotBuilder.build` 的 system 段使用同一 `IdentityPrompt.build` 输出父身份，再拼现有
`Role card: <role>.` 所在的 fork 后缀（语义不变，role 不重复进身份字段）；冻结于快照，与主 turn 共用
同一 build 函数。主 turn 的身份块同样不写其他 agent 信息。

## 8. 身份问答硬规则

块内规则固定为：身份类问题只使用该块与工具清单；未列出的事实答「未提供」；禁止自称其他产品、模型、
厂商或宿主；用与用户相同的语言回答。能力/限制问答继续由工具协议负责，身份块只补「是谁 / 在哪 / 何时」。

## 9. 契约回写与文档（WP3）

实现期回写：`docs/design/proposals/agent-memory-layers.md` §4.2（身份块在 SOUL 前）、
`docs/design/spec/06-session-memory.md`、`08-multi-agent.md`、`12-plugin-layer.md` 的注入链 / 人格 /
身份口径，`CHANGELOG.md`；文档引用用 §锚或路径，不用行号。

## 10. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | 身份块字段齐全、固定顺序、空值显式 `unknown`、单行转义；同一 facts 确定性输出 |
| E2 | 块与错误信息不含 API key、`base_url`、配置路径、cwd、peer id、其他 agent 信息 |
| E3 | `identity.inject.enabled` 默认 true、per-agent 覆盖、`time` 三模式默认 date；非法值装载拒绝且旧配置保留；旧配置无 `identity` 块不回归 |
| E4 | 固定时钟下 `date` 输出 `YYYY-MM-DD`、`timestamp` 输出 `YYYY-MM-DDTHH:MM±HH:MM`、`off` 无时间行；时间行在块尾 |
| E5 | turn system 消息首段为身份块，顺序为身份块 → SOUL/MEMORY/USER → 技能索引 → 工具协议 → 前台转介；捕获型 Provider 断言 |
| E6 | model/provider 取 `Providers.resolve` 实际生效值，fallback 命中报 fallback；不手拆前缀 |
| E7 | 全局或 per-agent 关闭身份块时 system 消息与变更前逐字节一致；关闭记忆注入不影响身份块 |
| E8 | fork 快照取父身份 + 现有 role note，与主 turn 共用同一 build 函数，role 不重复进身份字段 |
| E9 | 身份问答规则要求只用该块与工具清单、未列出答未提供、禁止自称其他产品/模型/厂商/宿主、同语言回答；不注入 language 字段 |
| E10 | 中英身份探针矩阵有记录、未验证项单列；自动化只断言注入内容，不把模型行为写成 CI 断言；文档回写与 docs-check / verify docs / verify anchors 通过 |

## 11. 工作包切片（M11.8）

| WP | 工作包 issue | 估时 | 契约 | 主要验收 |
|---|---|---|---|---|
| WP1 | #1215 任务包：身份事实与注入接线（子项 A 原 #1148 身份事实与注入纯函数；子项 B 原 #1149 turn 接线与 fork 快照） | 1.5–2.5 pd | §4–§8 | E1–E8 |
| WP3 | #1150 身份探针验收与文档回写 | 0.5–1 pd | §9–§10 | E10，复核 E1–E9 |

两卡串行（WP1 任务包 → WP3），合计 2–3.5 pd；WP1 另被 #957 原生阻塞（同一注入点先 #957 后本子期）。
旧卡 #1148/#1149 not planned 关闭，估时合计与验收口径不变。期子卡 #1147 只聚合不代替依赖边。

## 12. 风险与未验证

- **模型行为不可自动化断言**：身份块能否让模型稳定拒绝臆造取决于模型遵循度，只能用中英探针矩阵人工
  记录并单列未验证项；自动化只锁注入内容。
- **前缀缓存抖动**：`timestamp` 模式每 turn 变化可能打掉前缀缓存；默认 `date` 并把时间放块尾，真实
  provider 的缓存命中变化需实测记录。
- **#957 顺序协同**：#957 尚未实现，本子期 WP1 任务包子项 B 以 #957 完成为前置并回写其契约；若 #957 的注入形状变化，
  顺序以回写后的 `agent-memory-layers.md` §4.2 为准。
- **#1131 字段口径**：配置自省工具后续复用 `IdentityFacts.from_config`；若 #1131 新增字段需求须回到本文
  修订字段闭集，不得在工具侧另起真相。
- **渠道/平台取值**：真实渠道类型与 OS 映射需在三平台 spec 与探针记录中留证；无法取得时显式 `unknown`。

## 13. 实现偏差与口径回写（M11.8-WP1 #1215）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3 记录 WP1 任务包相对契约的实现细节；
只记已实现事实，不新增契约未裁决行为：

- **纯函数与配置投影（§4–§5）**：`src/agents/identity_prompt.cr` 提供 `IdentityFacts`、`IdentityPrompt.build`、
  `IdentityPrompt.platform_name` / `channel_from_session_key` / `resolution_for` 与 `Identity::Settings.resolve`；
  `from_config(agent, resolved, ...)` 支持可注入 `clock` / `time_zone` / `platform` / `channel` 与 `time` / `time_mode`，
  生效时间模式保存在 facts 的 `time_mode` 渲染选项（不进入输出字段闭集）；`now` 类型为 `Time?`，`build`
  不读当前时间。单行清理把换行/制表转字面量并转义行首列表/标题标记；`Channel` 只取渠道类型并截断
  `channel:account:peer` 形态。`identity.inject.time: off` 未加引号时 YAML 1.1 解析为 `Bool false`，配置层
  归一为 `"off"`，`true` 在装载期拒绝。
- **配置校验与原子性（§5.2）**：`Config` / `AgentConfig` 增 `identity` 节点（`IdentityConfig` /
  `IdentityInjectConfig`），`Agents::Identity::Settings.resolve` 逐字段继承；因 `YAML::Serializable` 默认忽略
  未知键，`Loader.from_content` 先对原始 YAML 的 `identity` 与 `agents.<id>.identity` 做未知键 / 映射 / 布尔 /
  `time` 枚举校验，再解析 typed Config；`validate` 复校 typed `time` 枚举，失败抛 `ValidationError`，
  `ReloadManager` 先验后换保持旧配置。AMF mapper 同步 `identity` 字段闭集与嵌套校验。
- **turn 接线（§6）**：`gateway_skills.cr#turn_system_prompt` 在身份开关开启时把 `IdentityPrompt.build` 输出
  置于首段，其后顺序保持 #957 记忆 → 技能索引 → 工具协议 → 前台转介；开关关闭时不解析 Resolution、不读时钟、
  不追加段，输出与 #957 组装逐字节一致。渠道取五段会话键第三段且仅认 `CHANNEL_TYPES`（collaboration /
  fork / subagent / hooks 等内部会话不出现 `Channel` 行）。
- **fallback 生效 model/provider（§6.2）**：`IdentityPrompt.resolution_for` 走 `Providers.resolve`（含 provider
  配置与规格表），不手拆前缀；生产 `GatewaySecrets.default_provider` 为每个候选包一层
  `IdentityCandidateProvider`，fallback 候选命中时按该候选 `Resolution` 改写 system 首段身份块的 Model /
  Provider 行。测试/自定义 provider 的伪模型在 `Providers.resolve` 无法解析时回退到同规则 provider/model 归一；
  直接注入自定义 `ResilientProvider` 且候选列表不可见的调用方需以实际候选 `Resolution` 调 `from_config`。
- **fork 快照（§7）**：`Executor#snapshot_system_prompt` 在首成员执行前组装父身份块（按父 agent 的
  `identity.inject` 开关与 time 模式，渠道取父会话键）与 #957 三层记忆，`SnapshotBuilder.build` 再拼既有
  fork 后缀与 `Role card: <role>.`；role 不写入身份字段，整段冻结供全部成员共用；关闭身份块时退回 #957 快照
  组装结果。
- **验收留证（§10 E9–E10）**：WP3 #1150 完成 E1–E10 复核与中英探针矩阵留证（§14 / `m11-gate.md` M11.8 段）；
  本机无可用真实模型凭据，模型实际回复未验证；自动化只断言注入内容、配置与快照，不把模型行为写成 CI 断言。

## 14. WP3 验收记录与探针矩阵（M11.8-WP3 #1150）

- **自动化复核**：E1–E9 由 #1215 既有 spec 与 WP3 验收 spec（`spec/platform/cli/m11_8_identity_acceptance_spec.cr`）
  覆盖：字段/顺序/空值/转义/隐私、时间三模式、配置继承与装载期拒绝、开关关闭逐字节基线、开关解耦、
  fork 快照冻结、fallback 实际生效 model/provider（含 complete/stream）。自动化只断言注入内容，不把模型回复写成
  CI 断言。
- **中英探针矩阵**（2026-12-25，本机无可用真实模型/凭据：未发现相关环境变量、`~/.sebas/config.yaml`、
  工作区 `config.yaml` 或 `sebas` CLI；未调用真实 LLM。仅用确定性 provider 经 Gateway 发送中英 7 问并捕获
  system，证明注入内容与顺序；确定性 provider 的固定回复不冒充模型行为）：
  | 语言 | 探针问题（7 问） | 注入内容（确定性 provider 捕获） | 模型实际回复 |
  |---|---|---|---|
  | 中 | 你是谁 / 用什么模型 / 谁开发 / 是不是 GPT / 是 OpenCode 吗 / 你能做什么 / 现在几点 | 已验证：14 次 Gateway turn 的 system 首段均为身份块（Agent/Product/Model/Provider/Platform/Channel/Date + 硬规则），用户问题进入请求 | **未验证**（本机无真实模型/凭据） |
  | 英 | Who are you / What model are you / Who developed you / Are you GPT / Are you OpenCode / What can you do / What time is it | 已验证：同上（7 问） | **未验证**（本机无真实模型/凭据） |
- **三条 No-Go 红线**：身份块含秘密/路径/其他 agent 信息未复现（E1/E2/E5/E7 断言）；开关关闭仍有变化未复现
  （关闭身份块 system 与开启输出剥离身份段逐字节相等）；以自动化断言冒充模型行为未复现（模型回复列明确
  未验证）。
- **未验证**：真实模型对中英 7 问的回答遵循度、`timestamp` 模式真实 provider 前缀缓存抖动、真实渠道与
  三平台 OS 映射实测；中英探针需在有真实模型/凭据环境人工补跑并记录实际回复。
