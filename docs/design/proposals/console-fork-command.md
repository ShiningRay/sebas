# 控制台 `/fork` 斜杠指令：对话层命令直发 fork（Proposal）

> 状态：**draft**（2026-12-20 初稿，待研判）。
> Tracking：[Proposal #946](https://github.com/ShiningRay/sebas/issues/946)。
> 关联：[chat-slash-commands.md](chat-slash-commands.md)（对话层命令框架，本提案的宿主机制）、
> [fork-join-semantics.md](fork-join-semantics.md)（Join 语义矩阵）、
> [fork-join-lifecycle.md](fork-join-lifecycle.md)（Join 即归档与只读界面）、
> [fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)（影分身定位）、
> [tui-conversational-console.md](tui-conversational-console.md)（对话式 TUI）、
> [web-agent-console.md](web-agent-console.md)（Web 控制台）、
> [spec/08-multi-agent.md](../spec/08-multi-agent.md)、[spec/09-admin-protocol.md](../spec/09-admin-protocol.md)。
> 本文职责：定义 `/fork` 命令的**注册元数据、参数解析、鉴权、父会话映射与受理回执**契约。
> Join 语义矩阵、分身生命周期、审批中心内部机制不在本文。
> 修订记录：2026-12-20 初稿。

## 1. 背景

### 1.1 现状：fork 的发起路径与各自的门槛

| 路径 | 入口 | 鉴权/审批 | 缺口 |
|---|---|---|---|
| 对话协议块 | 用户诱导模型输出含 `tool/args` 的 JSON 围栏块，`ToolCallParser` 解析后走 fork 工具 | L3 审批门在派发前 | 门槛高：须把协议块原文喂给模型，模型常口头承诺不实际调 |
| Web 表单 | sebas-web「分身·合并」tab 直发管理命令 `fork` | HTTP 管理 token | 脱离会话流：表单与正在聊天的会话分处两个界面 |
| curl / IPC | 管理命令 `fork`（IPC 与 HTTP 同命令表） | token / 本地 IPC | 面向脚本，非交互 |

同时，对话层命令框架（#622 accepted，M8.6）已交付注册表驱动的斜杠命令：
`/help /status /new /stop /flush /steer /approve /deny`（[来源: 仓库:src/platform/cli/command_registry.cr:87-96]），
含 A2 判定文法、A3 未知命令回执、提升命令白名单 `gateway.commands.elevated_allow_from`
（fail-closed，[来源: 仓库:src/platform/cli/gateway_commands.cr:240-244]）。
fork 不在其列——**框架已在，缺的只是 `/fork` 这一条注册与 handler**。

### 1.2 缺口归纳

1. 控制台会话（TUI / Web console，渠道 `tui`）里没有直发 fork 的指令路径；
2. 管理命令 `fork` 的缺省父会话是 `agent:main:internal:main:fork-cli`
   （[来源: 仓库:src/platform/cli/gateway_fork.cr:58]）——从某会话直发若不显式指定父会话，
   join 结论会写进错误的父会话；
3. 用户为发起一次 fork 需要掌握协议块写法或离开会话去表单页。

### 1.3 语义约束：`/fork` 不是 `/btw`

fork 是会话级编排原语，三处语义决定它不能被做成「并行问一句」的轻量指令：
① join 结论**必回写**父会话（JoinWriter）；② 派发后父会话**串行阻塞**等 join 终态；
③ 分身快照抓的是发起时点的父会话对话状态。`/fork` 的定位因此是：
**发起一次受管控的编排**——入口降门槛，授权与审批不降级。

### 1.4 核心判断

> `/fork` 是对话层命令注册表对既有 fork 执行管线的一条新注册：
> 服务端唯一入口解析与鉴权（A1/A2/A3 既有机制），handler 把「当前会话键 +
> 解析参数」交给与 Web 表单、curl 同一条 `fork` 执行路径。后端执行管线零改动。

## 2. 契约

### 2.1 注册元数据（CommandRegistry::Spec）

| 字段 | 值 | 理由 |
|---|---|---|
| name | `fork` | |
| usage | `/fork <task> [--count N] [--mode all\|any\|allSettled] [--deadline 秒] [--role R] [--parent SESSION_KEY]` | 参数闭集与管理命令对齐 |
| summary | 在当前会话发起一次 fork 编排，join 结论回写本会话 | |
| elevated | **true** | 与 `/approve /deny` 同一白名单闸 `elevated_allow_from`，fail-closed |
| arity | SingleLine | 多行正文不判为命令（A2 既有文法） |
| read_only | false | |
| channels | 空数组（全渠道） | 准入由 elevated 白名单按渠道/账号管控，渠道侧无特化语义（Q1） |

`/help` 与 `commands.list` 由 A6「注册表即文档」自动带出，零额外工作。

### 2.2 参数解析

- `task` 必填；缺省值同管理命令：`count=1`、`mode=allSettled`（[来源: 仓库:src/tools/fork_tool.cr:36]）、`deadline=3600`；
- `count` 超分身并发闸整体拒绝（[来源: 仓库:src/platform/cli/gateway_fork.cr:55]，既有行为）；
- 未知 flag / 非法值（如 `--mode firstSuccess`）→ 回执报未知参数并列出合法闭集，**不发起**；
- 无参 `/fork` → 回 usage 提示（Q5：端侧展开表单为后续增强，不做在服务端唯一入口原则里）。

### 2.3 父会话映射（本提案的核心语义点）

- **缺省父会话 = 命令所在会话的 session_key**，端侧无感注入；
  绝不落到 `fork-cli` 缺省父（[来源: 仓库:src/platform/cli/gateway_fork.cr:58]）；
- 显式 `--parent SESSION_KEY` 允许覆盖（管理需要），受理回执明示实际父会话（Q2）；
- join.report 与阻塞语义随既有管线作用于该父会话，不改。

### 2.4 鉴权与审批

- 准入：`elevated_allow_from` 白名单，与 `/approve /deny` 同一闸，空 = 全拒（既有机制）；
- 派发：handler 走管理命令同一条执行路径（`Commands#fork` → `handle_fork_command`，
  [来源: 仓库:src/admin/service/commands.cr:154]），Executor 内建 approvals 中心
  （[来源: 仓库:src/platform/cli/gateway_fork.cr:23-26]）——与 fork 工具路径同一 L3 审批闸，
  本提案不新增也不豁免（Q3）。

### 2.5 在途 turn 闸

父会话有未落定 turn（模型正在回复）时拒绝发起，回执「本会话正在回复中，落定后再发起 fork」
——在途发起会使快照缺在途 prompt（已知语义冲突）。不排队、不自动延后（Q4）。

### 2.6 受理回执与跟踪

- 受理回执：`fork_id`、`count`、`mode`、`deadline`、父会话键、审批状态；命令行与回执的
  转录口径沿用既有八命令现状，不新增机制；
- 后续跟踪沿用既有只读面：TUI 详情页分身 tab、Web「分身·合并」tab；join.report 照旧回写父会话；
- sebas-web `ForksPage` 表单页保留不动（无会话上下文的管理入口），与 `/fork` 同走一条执行路径。

### 2.7 非目标

- 不改 A1–A6 判定文法、权限模型与注册表结构；
- 不改 fork/join 语义矩阵、JoinWriter、生命周期归档；
- 不做 `/join` 斜杠（join 随 fork 终态自动触发；手动 join 保留管理面表单）；
- 不做分身复活与 fork 取消（既有 dormant/人工路径不变）；
- 不做跨 agent 直发（fork 的执行主体恒为 main agent 配置，同管理命令现状）。

## 3. 裁决点（各带建议，定稿时 §7 落记录）

| # | 问题 | 建议 |
|---|---|---|
| Q1 | 渠道范围：A=全渠道（白名单按渠道/账号管控）；B=仅控制台渠道（`channels: ["tui"]`） | A——准入闸已 fail-closed，fork 语义不因渠道变化 |
| Q2 | 父会话：A=固定当前会话；B=缺省当前会话 + 显式 `--parent` 覆盖（回执明示） | B——保留管理灵活性，误用面由回执明示兜底 |
| Q3 | L3 审批：A=维持既有审批闸（零改动）；B=直发豁免审批 | A——fork 工具与管理路径同风险档，豁免无对价 |
| Q4 | 在途 turn：A=拒绝；B=按 steer 队列语义延后发起 | A——延后使快照时点不确定，成本高收益低 |
| Q5 | 无参 `/fork`：A=usage 回执；B=端侧展开表单 dialog | A——服务端唯一入口原则；端侧增强另行小改 |

## 4. 验收口径

- E1 控制台会话（TUI / Web console）发 `/fork 复查账本 --count 2` → 受理回执含 `fork:<id>`
  与父会话键（= 当前会话）→ L3 审批卡（既有）→ 批准 → fork_child 派发 →
  join.report 回写**当前会话**（不是 `fork-cli` 父）；
- E2 `elevated_allow_from` 为空或不命中 → `not authorized` 回执，不派发、不落任务；
- E3 父会话在途 turn 时发 `/fork` → 拒绝回执，不产生任务；
- E4 `/fork` 无参 → usage 回执，不产生任务；`--mode firstSuccess` → 未知参数回执并列出合法闭集；
- E5 多行正文（含 `/fork` 字样）→ 按 A2 不判为命令，照常进批次；
- E6 `/help` 与 `commands.list` 自动列出 `/fork`（A6 同源，无独立维护点）；
- E7 `--mode any` 全员失败 → deadline 后 expired，join.report 如实落父会话；
- E8 对照组：对话协议块路径、Web 表单页、既有八命令全量 spec 不回归。

## 5. 工作包切片（建议 1.5–2.5 pd）

| WP | 内容 | pd |
|---|---|---|
| WP1 | 注册与 handler：`Spec` 注册（elevated/SingleLine）+ 参数解析（含未知参数回执）+ 父会话注入 + 接既有执行路径与受理回执 | 0.5–1 |
| WP2 | 在途 turn 闸与回执文案：在途检测、拒绝/usage/未知参数三态文案 | 0.5 |
| WP3 | spec 与文档回写：`spec/09`（命令未入 09 前仅对话层文档）、chat-slash-commands 修订记录、双端控制台文档；双端 spec 覆盖 | 0.5 |

排期不预挂，由 Maintainer 在裁决时定（建议并入控制台/Fork 相关活动期，避免单开小期）。

## 6. 实测证据与环境

- 命令注册表现状与文法：[来源: 仓库:src/platform/cli/command_registry.cr:87-96]、
  A2 判定与 Unknown 不进批次（command_registry.cr 头注）；
- 提升命令白名单 fail-closed：[来源: 仓库:src/platform/cli/gateway_commands.cr:240-244]；
- fork 管理命令表：[来源: 仓库:src/admin/service/commands.cr:154]；HTTP 路由：
  [来源: 仓库:src/admin/http/server.cr:203]；IPC handler 装配：
  [来源: 仓库:src/platform/cli/gateway.cr:184]、[来源: 仓库:src/admin/ipc/server.cr:377]；
- 命令实现（同步回执 members 状态；approvals 注入 Executor）：
  [来源: 仓库:src/platform/cli/gateway_fork.cr:14]；缺省父会话：
  [来源: 仓库:src/platform/cli/gateway_fork.cr:58]；并发闸：
  [来源: 仓库:src/platform/cli/gateway_fork.cr:55]；
- mode 闭集 `all/any/allSettled`（无 `firstSuccess`）：
  [来源: 仓库:src/orchestration/fork/expectations.cr:18]；fork 工具缺省 allSettled：
  [来源: 仓库:src/tools/fork_tool.cr:36]；
- TUI 无独立命令分发器：`src/admin/tui/` 全树无斜杠路由，对话输入走 `channels/tui` 适配器
  入网关（2026-12-20 全树 grep）；
- fork 真机链路（协议块 → L3 审批 → join.report 回写）：fork:e27f64ce / fork:9fbdc326
  （2026-12-20，Web 控制台 operator 会话）；
- 环境：macOS，主检出 origin/main（fb11e21），Crystal 1.22.3 口径未变。

## 7. 裁决记录

（待定稿：Q1–Q5 各项取舍与理由、Tracking issue 裁决评论链接、排期落点由 Maintainer 回填。）
