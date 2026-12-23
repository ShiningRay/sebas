# 对话层斜杠命令集：统一入口、分层命令与跨渠道口径（Proposal）

> 状态：**accepted**（2026-12-10 定稿）；实现排期 M8.6，工作包见
> [plan/wbs/m8-commandset.md](../plan/wbs/m8-commandset.md)。
> Tracking：[Proposal #622](https://github.com/ShiningRay/sebas/issues/622)；
> [裁决评论](https://github.com/ShiningRay/sebas/issues/622#issuecomment-7559333730)。
> 关联：[tui-conversational-console.md](tui-conversational-console.md) §5、
> [session-input-scheduling.md](session-input-scheduling.md) §4.5、
> [busy-interrupt-redirect.md](busy-interrupt-redirect.md)、
> [06-session-memory.md](../spec/06-session-memory.md) §6.3.2。
> 本文职责：定义对话层 `/` 命令的注册表、解析入口、权限与回执口径；不重复定义
> interrupt/redirect 语义（归 busy-interrupt-redirect）。
> 修订记录：2026-12-08 初稿；同日补 A6 别名口径（首版不启用 + 归一化规则）与开放问题 3、7；；2026-12-22 M10.6-WP1 #1102：`/fork` 注册进 SPECS（elevated、SingleLine、全渠道），参数闭集解析单点 `GatewayFork::ForkSlash`（usage/未知 flag/非法值回执口径与本提案 A1–A6 文法一致）；2026-12-23 即时错误回执：无参命令带参数改为用法错误、单行畸形/未知 `/` 命令一律显式回执，归档写命令拒绝也立即回执（不再静默）
> 2026-12-10 Maintainer 裁决 accepted-design 并排期 M8.6，§9 七项裁决结论回写、§11 补工作包；
> 2026-12-20 修订：`/fork` 由 [console-fork-command.md](console-fork-command.md)（#946，M10.6）承载为注册命令——
> 直发豁免审批、父会话固定、异步执行；下文非目标与「明确不做」两处同步，`/join` 仍不做（裁决 Q3=C、Q6=A）。

## 1. 背景与问题

现状只有三条对话层命令：`/steer <text>`、`/stop`、`/flush`，由 gateway 在入站口识别，
TUI 端零解析（实现见 `src/platform/cli/gateway_control.cr`、`gateway_steer.cr`）。四个缺口：

1. **TUI 路径绕过入口短路**：`gateway_dispatch.cr` 的 `schedule_input` 先把 `channel_type == "tui"`
   的消息分流到 `schedule_tui_input`，未经过同函数内 `/steer` 与控制命令的 admission 前短路；
   命令要等批次派发时才在 `process_message` 被识别。每会话同时在途批次 ≤1，活跃 turn 期间
   从 TUI 发的 `/stop` 可能排到 turn 结束之后才执行，回 `no active turn`。现有 spec 只覆盖
   email 路径，无 TUI 控制命令 e2e。
2. **异步渠道无法审批**：L3 审批只有 TUI 模态（`y`/`n`）与 IPC/HTTP 两个入口；email、企微、
   飞书、telegram 用户面对审批请求没有聊天内操作面，只能转去管理面。
3. **无发现性与状态可见性**：没有 `/help`、`/status`，用户不知道有哪些命令，也看不到当前
   turn、待决批次、queued steer、调度策略是否启用 steer。
4. **命令判定与未知命令无口径**：`content.starts_with?("/steer ")` 与整词匹配作用于整段正文；
   email 正文未剥离引用块，回复引用里的 `/stop` 可能误触发；未识别的 `/xxx` 静默当聊天文本
   送 LLM，用户无法区分「命令没生效」与「agent 没理解」。

## 2. 参照：其他 Agent 工具的命令体系

以下来源为 2026-12-08 核实的仓内调研与官方页面，未核实的工具不列。

| 工具 | 与本设计相关的口径 | 来源 |
|---|---|---|
| OpenClaw | gateway 解析消息开头 `/`；独立命令须独占消息 | docs.openclaw.ai/tools/slash-commands |
| OpenClaw | `/new` 归档并新建、`/reset` 原地重置、`/compact` 压缩、`/stop`、`/steer`、`/approve`、`/status`、`/help`、`/commands`、`/btw` | 同上 |
| OpenClaw | `/status` 与快速 `/approve` 可见但不进 agent 上下文；普通命令及回执进 history；`/btw` 不写 transcript | 同上 |
| OpenClaw | `commands.allowFrom` 配置后独占授权，否则用渠道 allowlist；owner-only 再受 `ownerAllowFrom` 门控；危险配置面默认关闭 | 同上 |
| OpenClaw | 未授权外部文本命令静默忽略；官方页未统一说明未知命令处理 | 同上 |
| Hermes | slash admin 列表按 profile 隔离，配置未加载即为空并 fail-closed；`/<skill-name>` 调技能 | docs/design/research/hermes-agent.md |
| Hermes | Bot Chat 的 `/new` 改道为 `/compact`，不 fork | 同上 |
| Claude Code | 本轮官方页抓取失败，不引用其命令清单 | 未核实 |

可借鉴：单一命令注册表驱动帮助与补全、审计与模型上下文分离、三级授权、危险命令默认关闭。
不照搬：OpenClaw 的主机管理面（`/restart`、`/bash`、`/config` 等）与原生按钮交互——sebas 的
配置权威在文件与管理面，email 无按钮能力。

## 3. 目标与非目标

目标：

- 一套命令跨全部渠道同语义、同权限、同回执，服务端唯一实现。
- 修复 TUI 控制命令的时序缺口，并补上 TUI 路径 e2e。
- 聊天内完成审批、状态查看、开新话题三类高频操作。
- 命令判定可预期：不误触发、不静默吞掉拼错的命令。

非目标（首版）：

- `/model`、`/agent`、`/config`、`/restart`：配置与路由权威在配置文件、binding 与管理面，
  聊天层不改配置。
- `/join`：分身的 join 回写语义不适合压缩成一条聊天命令。`/fork` 原在同一裁定下不做，2026-12-20 修订：
  由 [console-fork-command.md](console-fork-command.md)（#946，M10.6）承载为注册命令——直发豁免审批、父会话固定、异步执行。
- `/interrupt`、`/redirect`：语义由 busy-interrupt-redirect.md 承载，本文只预留命令挂接位。
- `/remember`、`/commit`：远期意图由 Commitment 自动捕获与管理面承担。
- 技能动态命令（`/<skill-name>`）：技能面仍在演进，另立 Proposal。

## 4. 架构决策

### A1 解析入口唯一，且在 admission 之前

命令识别收敛为一个 `CommandRegistry.dispatch(message, session_key)`，在 `schedule_input`
内、**TUI 分支分流之前**调用：TUI 分支同样先做命令识别（使用提交记录里冻结的
`session_key`，不重新路由），未命中才走各自 admission。批次派发路径的
`process_message` 识别保留为兜底，正常路径不再依赖它。

理由：命令语义权威在服务端（沿用 TUI 提案 §5.4）；`/stop`、`/flush`、`/steer` 的正确性
依赖「不排在在途批次之后」，这是既有注释已写明、TUI 分支却漏掉的约束。

### A2 命令消息判定（防误触发）

- 无参命令（`/stop`、`/flush`、`/new`、`/status`、`/help`、`/queue`）：整条正文 `strip`
  后精确等于命令名，允许前后空白；多行正文一律不视为命令。带参数的已知无参命令是
  用法错误：立即回 `error: /<name> does not accept arguments（usage: ...）`，不送 LLM。
- 带参命令（`/steer <text>`、`/approve <id>`、`/deny <id>`、`/btw <text>`）：单条消息、
  首行即命令、参数与命令同行；多行正文不视为命令（首版保守，避免引用邮件被当成 steer 注入）。
- email 先做**引用与签名剥离**：丢弃 `>` 开头的引用行、`On ... wrote:` 之后的引用块、
  `-- ` 签名分隔之后的内容；剥离后再按上两条判定。剥离只影响命令判定，普通消息的
  正文仍原样进会话。
- 其余以 `/` 开头但不符合命令文法的文本（名字段内含 `/` 的路径、URL，如 `/etc/hosts`）
  照常作为聊天内容；其余单行 `/` 起首文本均为命令尝试，非法名字回 `unknown command`，
  缺失命令名回 `error: missing command name`，均立即回执且不送 LLM。

### A3 未知命令显式回执，不送 LLM

符合命令文法（`^/[a-z][a-z0-9-]*` 起首的独立消息）但未命中注册表：回执
`unknown command: /xxx（可用 /help 查看）`，不进批次、不送 LLM。

这是**公开行为变更**（现状是一律当聊天文本），**2026-12-10 Maintainer 裁决接受**。理由：静默送
LLM 让拼错的 `/stop` 变成一句聊天，用户以为已停止；显式回执的成本是极少数真想聊 `/xxx`
的用户需换一个写法。

### A4 权限：账号 + 发送者 + 命令三级，提升命令默认关闭

- 普通命令：沿用 binding 命中即可用（与现状 `/stop` 一致）。
- 提升命令（`/approve`、`/deny`，以及 P1 的 `/archive`）：须命中 `gateway.commands.elevated_allow_from`
  白名单，白名单为空 = 提升命令全部拒绝（fail-closed，Hermes 同口径）。未授权时显式回执
  `not authorized`，并写审计日志；不静默忽略。
- 白名单匹配复用 routing 的 channel/account/peer 三段通配，不做第二套模式语言。
- 只读命令（`/help`、`/status`、`/queue`）在归档会话上允许（归档可查不可写）；写命令在归档
  会话与运行中分身会话上一律拒绝。

### A5 回执与审计

- 回执走 `message.send` 回同渠道同 peer，文本单行、纯文本（email 可直接读）。
- 回执只声明「已受理/已请求」，不声明「已生效」（沿用 `/stop` 的 accepted ≠ 生效口径）。
- 每条命令落审计：intent 终态 + 结构化日志（命令名、session、peer、结果），不写流水之外的秘密。
- **首版保持现状**：命令与回执写入 transcript（`/stop` 现状即写 user+agent 两行），因此可能
  进入后续 turn 上下文。对照 OpenClaw「`/status`、`/approve` 不进 agent 上下文」，本设计把
  「控制行不进 history」列为 P1 项（需 history 组装按控制标记过滤，见 §8 WP6），不在首版
  夹带存储与渲染改动。

### A6 注册表即文档

`CommandRegistry` 持有 name / 参数文法 / 一句说明 / 是否提升命令 / 各渠道可用性。`/help`
由注册表渲染；新增 IPC/HTTP 读命令 `commands.list` 暴露同一注册表，供 TUI 补全与未来的
渠道原生命令注册使用。TUI 只消费元数据，仍不解析语义。

**别名（首版不启用，仅定义扩展规则）**：每条命令首版只有一个 canonical 名，不注册别名。
P0 命令面小、email 等渠道无补全，别名只会放大 `/help`、文档与审计的解释成本；单字母短别名
还会扩大 email 误触发面，与 A2 的保守判定冲突。若后续为习惯迁移引入别名（如 `/clear`、
`/compact`、`/side`），规则如下，不再另开 Proposal：

- 注册表增加 `aliases` 字段，canonical 名唯一；解析先把别名归一化到 canonical 再分发。
- `/help` 与 `commands.list` 同时展示别名；审计、日志、回执只记 canonical 名。
- 别名走同一套命令文法与权限判定：提升命令的别名同样过 `elevated_allow_from`，不得成为绕过路径。
- 不注册单字母短别名；别名同样适用 A3 的未知命令回执（未注册的别名 = 未知命令）。

## 5. 命令集

### P0（本 Proposal 实施范围）

| 命令 | 语义 | 回执 | 级别 | 复用 |
|---|---|---|---|---|
| `/help` | 列出当前渠道可用命令与一句说明 | 命令清单 | 读 | 注册表 |
| `/status` | 会话状态：lifecycle、活跃 turn 与 stop 标记、pending 批次/字节、queued steer 数、batch_mode 与 steer 是否启用 | 多行摘要 | 读 | `sessions.lifecycle`、`metrics.scheduling`、`sessions.queue.get`、`TurnRegistry` |
| `/stop` | 现状不变：协作式标记，轮边界生效 | `stop requested for turn <id>` / `no active turn` | 普通 | 已有 |
| `/flush` | 现状不变：封存当前发送者 collecting 桶 | `sealed batch <id>` / `no collecting batch` | 普通 | 已有 |
| `/steer <text>` | 现状不变：纠偏注入或转 queued | `steer accepted` / `steer queued`（单行，裁决 Q4） | 普通 | 已有 |
| `/approve <id>` | 批准一条 pending 审批，by 记为渠道身份 | `approved <id>` / 拒绝原因（过期、已决、未知 id） | 提升 | `approvals.approve` |
| `/deny <id>` | 拒绝一条 pending 审批 | `denied <id>` / 拒绝原因 | 提升 | `approvals.deny` |
| `/new` | 开新话题：立即封存当前 open 话题段（走 IdleSealer 同一条 seal+摘要路径），后续 turn 上下文 = 段摘要前缀 + 新段原文；session_key 不变、转写保留可查 | `sealed segment <id>` / 拒绝原因 | 普通 | `Lifecycle::Store#seal_segment`、`CompactionRunner` |

`/new` 的边界：有活跃 turn 时拒绝并提示先 `/stop`；存在 collecting 桶时先封存（等价隐式
`/flush`）再封段，保证输入顺序不跨段错乱；归档与分身会话拒绝。

`/new` 不照搬 OpenClaw 的「归档并新建 session」：sebas 的归档是 fail-closed 终态，同 peer
归档后再发消息会被写拒绝，聊天内无法恢复。段模型（M4x-TopicSeg）已经是上下文边界——
`turn_history` = 最近 N 段摘要 + open 段原文——因此封段即重置上下文，成本与语义都更贴合。

### P1（另行拆卡，不在首版）

| 命令 | 说明 |
|---|---|
| `/queue` | 待决批次与 queued steer 明细（P0 的 `/status` 只给计数） |
| `/btw <text>` | 只读旁问：一次性 side query，不写 transcript、不建 task、不占批次；须新 SideQuery 路径，不能复用 fork/join（join 必回写、执行串行、快照缺在途 prompt，已核实） |
| `/compact` | 已裁决**不做**（2026-12-10）：只保留 `/new`，不引入近义别名；若将来确需，按 A6 别名规则实现，不开独立命令 |
| `/archive confirm` | 显式归档当前会话（终态、需提升权限与双段确认）；归档后同 peer 不可再写，须在帮助文案写明 |
| 控制行不进 history | history 组装过滤控制命令与回执（A5） |

### 明确不做

`/model`、`/agent`、`/config`、`/restart`、`/join`、`/reset`（由 `/new` 覆盖）、
`/remember`、`/commit`、`/<skill-name>`（`/fork` 自 2026-12-20 起不再在此列，见上「非目标」的修订说明）。

## 6. 配置形状

```yaml
gateway:
  commands:
    enabled: true                 # 总开关；false 时全部命令按普通聊天文本处理（回到现状）
    elevated_allow_from: []       # 提升命令白名单，空 = /approve /deny 全拒
      # - "email:main:boss@example.com"
      # - "tui:local:*"
```

agent 级 overlay 留 P1；首版只有 gateway 一级，避免与 scheduling overlay 体系纠缠。

## 7. 实现规划

| 包 | 内容 | 估时 |
|---|---|---|
| WP1 | `CommandRegistry` + 统一入口（含 TUI 分支前置识别）、A2 判定、A3 未知命令回执、`/help`、`commands.list` 读命令、`/steer` 单行回执 | 1.5–2 pd |
| WP2 | `/status`（只读聚合，含归档会话只读放行） | 0.5–1 pd |
| WP3 | `commands` 配置加载与热更新、白名单匹配、`/approve`、`/deny`、审计 | 1–1.5 pd |
| WP4 | `/new`：seal-now 原语（与 IdleSealer 同路径）、活跃 turn 拒绝、隐式 flush；email 引用剥离 | 1.5–2 pd |
| WP5 | e2e：TUI 活跃 turn 中 `/stop` 生效、email 引用中 `/stop` 不触发、未授权 `/approve` 拒绝、未知命令回执；文档回写 §6.3.2 与 §9 | 1–1.5 pd |
| WP6（P1） | `/queue`、`/btw`、`/archive confirm`、控制行不进 history、TUI 补全 | 另计 |

合计 5.5–8 pd。依赖：无外部依赖，也不以 #160 为前置——话题段封口已随 #539–#542 落地
（`Store#seal_topic_segment`、`Lifecycle::Store#seal_segment`、`IdleSealer` 均在 main），`/new` 直接复用。
摘要质量受 #424（LLMCompactor，已关闭）影响：封段仍生效，验收只查「上下文不再含旧段原文」，不查摘要质量。

## 8. 验收

- TUI 在活跃 turn 期间发 `/stop`，turn 落 `stopped` 终态（新 e2e，覆盖本次修复的缺口）。
- `/flush` 在 TUI 与 email 都不再被 admit 进它要 seal 的桶。
- email 回复引用块里的 `/stop` 不触发；独立命令邮件正常触发。
- 无白名单时 `/approve` 回 `not authorized` 并留审计；配置白名单后审批生效、迟到批准被拒。
- 未知命令回执且不写 transcript、不送 LLM；`/etc/hosts` 之类文本仍按聊天处理。
- `/new` 后下一 turn 的 history 不含旧段原文；活跃 turn 中 `/new` 被拒。
- `crystal spec` 全绿、`make check`、`ruby tools/check_docs.rb` FAIL=0。

## 9. 风险与开放问题

2026-12-10 Maintainer 裁决（accepted-design）：七项逐条结论如下；未列入的细节按
A1–A6 原文执行。

1. **未知命令拦截**（A3）：**接受显式回执**。符合命令文法但未注册的独立消息回
   `unknown command`，不送 LLM、不写 transcript；路径类文本（`/etc/hosts`）照常聊天。
2. **聊天层审批的安全边界**：**白名单 fail-closed 即可**。`elevated_allow_from` 空白名单 =
   `/approve` `/deny` 全拒；命中白名单即放行，不加二次确认；回执与审计只记渠道身份。
3. `/new` 与 `/compact`：**只保留 `/new`**，不引入 `/compact`。别名首版不启用（A6），
   扩展顺序硬约束是 normalize → 权限判定 → 分发。
4. `/steer`：**补单行聊天回执**（`steer accepted` / `steer queued`），与其它命令同口径。
5. 多行带参命令：**首版只支持单行**，email 长纠偏文本的限制保留在 P1 再评估。
6. 「控制行不进 history」：**留 P1**。首版命令与回执照现状进 transcript；若审批回执进
   prompt 出现实际危害，提前 WP6 过滤。
7. 别名：**首版不启用**（A6 口径采纳）。

另裁决：缺口 1（TUI 控制命令绕过 admission 前短路）**不单列缺陷卡**，作为本期首包修复，
并在验收包补 TUI 路径 e2e。

## 10. 备选方案

- **只做 TUI 客户端命令**：否决。违背「命令语义权威在服务端」，且 email 等渠道得不到能力。
- **让 LLM 识别控制意图（工具化）**：否决。控制命令必须确定性、可审计、不依赖模型判断；
  调度契约已明确「普通聊天正文不猜纠偏意图」。
- **复用 fork/join 实现 `/btw`**：已证伪（语义三处冲突），见 §5 P1。
- **只修 TUI 短路、不建命令集**：最省，但审批与状态可见性缺口仍在；可作为裁减范围时的底线。

## 11. 排期与工作包

M8.6 对话层斜杠命令集，五包 6–9 pd，详见 [plan/wbs/m8-commandset.md](../plan/wbs/m8-commandset.md)。
期子卡与工作包编号在 WBS 的「卡片对应」节维护；依赖链 WP1 → WP2 → WP3 → WP4 → WP5，
WP5 为 #144 发版前置。P1 项（`/queue`、`/btw`、`/archive confirm`、控制行过滤、TUI 补全）
不在本期，另行拆卡。
