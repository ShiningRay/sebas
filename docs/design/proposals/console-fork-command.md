# 控制台 `/fork` 斜杠指令：对话层命令直发 fork（Proposal）

> 状态：**accepted**（2026-12-20 定稿）；实现进度以期子卡 #986 为准。
> 落地：WP1 #1102 9b9152a（fork 斜杠注册、参数闭集解析、fork_id 取号单点与执行器注入）、WP2 斜杠全链（判定顺序 归档→授权→参数→会话态→受理、fork_child/在途 turn/归档三闸、spawn 异步派发 parent_task_id=slash-fork、直发豁免审批、派发异常 fork failed 回执）随 M10.6-WP2 #1103 合并；WP3 契约回写、WP4 独立验收进行中。；修订（实现一致性，M10.6-WP3 #1104）：provider 预构建在派发同步段（factory 异常进 rescue 链，失败回执可达；成员 fiber 内异常由 Executor 吞为成员 failed，不产生 fork failed——§2.6「派发阶段」以此口径为准）；E9 真机断言以「无 expectation 落库」锁定派发被拒（email 出站在 spawn fiber 内到达时序不稳定，不以 smtp 断言）
> Tracking：[Proposal #946](https://github.com/ShiningRay/sebas/issues/946)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/946#issuecomment-7882424370)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/946#issuecomment-7879128335)。
> 关联：[chat-slash-commands.md](chat-slash-commands.md)（对话层命令框架，本提案的宿主机制；其「明确不做
> `/fork`」一条由本契约修订，见 §2.7）、[fork-join-semantics.md](fork-join-semantics.md)（Join 语义矩阵）、
> [fork-join-lifecycle.md](fork-join-lifecycle.md)（Join 即归档与只读界面）、
> [fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)（影分身定位）、
> [tui-conversational-console.md](tui-conversational-console.md)、[web-agent-console.md](web-agent-console.md)、
> [spec/08](../spec/08-multi-agent.md)、[spec/09](../spec/09-admin-protocol.md)、
> [M10.6 WBS](../plan/wbs/m10-console-fork-command.md)。
> 本文职责：定义 `/fork` 的注册元数据、参数解析、准入、父会话映射、审批口径、执行模型与受理回执。
> Join 语义矩阵、分身生命周期、审批中心内部机制不在本文。
> 修订记录：2026-12-20 初稿（PR #945）；同日按研判勾选项定稿并排入 M10 子期 M10.6
> （研判 Q1–Q6 取勾选项；§5 落卡号，§7 转裁决记录）。

## 1. 背景

### 1.1 现状：fork 的发起路径与各自的门槛

| 路径 | 入口 | 鉴权 / 审批 | 缺口 |
|---|---|---|---|
| 对话协议块 | 用户诱导模型输出含 `tool/args` 的 JSON 围栏块，`ToolCallParser` 解析后走 fork 工具 | fork 工具 `SideEffect::Irreversible` → L3 审批门 | 门槛高：须把协议块原文喂给模型，模型常口头承诺不实际调 |
| Web 表单 | sebas-web「分身·合并」tab 直发管理命令 `fork` | HTTP 管理 token；该路径全程不调 `approvals.request`，没有 L3 门 | 脱离会话流：表单与正在聊天的会话分处两个界面 |
| curl / IPC | 管理命令 `fork`（IPC 与 HTTP 同命令表） | token / 本地 IPC；同上，没有 L3 门 | 面向脚本，非交互 |

对话层命令框架（#622，M8.6）已交付注册表驱动的八条斜杠命令
（`src/platform/cli/command_registry.cr`），含 A2 判定文法、A3 未知命令回执与提升命令白名单
`gateway.commands.elevated_allow_from`（fail-closed）。fork 不在其列。

### 1.2 缺口归纳

1. 会话里没有直发 fork 的指令路径，控制台会话（TUI / Web console）也没有。
2. 管理命令 `fork` 的缺省父会话是 `agent:main:internal:main:fork-cli`（`src/platform/cli/gateway_fork.cr`）——
   从某会话直发若不显式指定父会话，join 结论会写进错误的父会话。
3. 用户为发起一次 fork 需要掌握协议块写法或离开会话去表单页。

### 1.3 核心判断

- `/fork` 是对话层命令注册表对既有 fork 执行管线的一条新注册：判定、鉴权与回执走服务端唯一入口的既有机制
  （A1 / A2 / A3），handler 把当前会话键与解析后的参数交给与管理命令同一条执行路径。
- 管线只改一处：`fork_id` 的生成前移到受理时，`Executor#run` 接受预生成的 id、未传时仍自生成。
- 命令处理跑在总线唯一的消费 fiber 上（`src/platform/cli/gateway_dispatch.cr`），同步跑 fork 会停住全部渠道
  入站，所以 fork 的执行必须离开该 fiber。
- 定位：发起一次受管控的编排——入口降门槛；授权不降级（白名单），审批按裁决豁免（§2.4）。

## 2. 契约

### 2.1 注册元数据（`CommandRegistry::Spec`）

| 字段 | 值 | 理由 |
|---|---|---|
| name | `fork` | |
| usage | `/fork <task> [--count N] [--mode all\|any\|allSettled] [--deadline 秒] [--role R]` | 参数闭集见 §2.2，不提供 `--parent` |
| summary | 在当前会话发起一次 fork 编排，join 结论回写本会话 | |
| elevated | true | 与 `/approve` `/deny` 同一白名单闸，fail-closed |
| arity | SingleLine | 多行正文不判为命令（A2 既有文法） |
| read_only | false | 派发分身、写 join.report |
| channels | 空数组（全渠道） | 准入由白名单按渠道 / 账号管控（Q1=A） |

`/help` 与 `commands.list` 由 A6「注册表即文档」自动带出，无独立维护点。

### 2.2 参数解析（Q5=A）

- `task` 必填；缺省值同管理命令：`count=1`、`mode=allSettled`、`deadline=3600`。
- `--count N`：正整数，超过分身并发闸整体拒绝（既有行为）；`--mode` 闭集 `all` / `any` / `allSettled`
  （没有 `firstSuccess`，首成功语义对应 `any`）；`--deadline` 为秒数；`--role` 为分身角色名。
- 不提供 `--parent`（Q2=B）：出现即按未知参数回执。`--window` / `--tools` / `--files` 是管理命令专有，不进斜杠面。
- 未知 flag 或非法值 → 回执报未知参数并列出合法闭集，不发起。
- 无参 `/fork` → 回 usage 提示，不发起；端侧展开表单是后续增强，不在服务端唯一入口原则内。

### 2.3 父会话映射（Q2=B）

- 父会话固定为命令所在会话的 `session_key`，不提供覆盖；不落 `fork-cli` 缺省父。
- join.report 与快照语义随既有管线作用于该父会话，不改。

### 2.4 准入与审批（Q1=A、Q3=C）

- 准入：`gateway.commands.elevated_allow_from` 白名单，与 `/approve` `/deny` 同一闸，空 = 全拒；未授权回执
  `not authorized: /fork requires gateway.commands.elevated_allow_from`，不派发、不落任务，记审计日志。
- 审批：**直发豁免**。handler 不调用 `approvals.request`，受理后成员直接派发。这与管理命令路径的既有事实一致
  （该路径全程不调 `approvals.request`），与对话协议块路径（fork 工具 Irreversible → L3）从此不同档；
  分身内工具回路的 unattended deny 语义不变。
- 提案正文「授权与审批不降级」按裁决修订为：授权不降级，审批豁免。CHANGELOG 须明示。

### 2.5 会话态闸（Q4=A）

- 归档会话：拒绝（非只读命令，归档可查不可写）。
- `fork_child` 会话：拒绝，回执 `fork rejected: fork sessions are read-only`。
- 父会话有在途 turn：拒绝，回执提示落定后再发或先 `/stop`，不排队、不延后——在途发起会使快照缺在途 prompt。

### 2.6 执行模型与回执（Q6=A）

判定全部同步完成、不执行 fork，顺序固定：归档 → 授权 → 参数 → 会话态 → 受理。

受理三步，顺序固定：

1. 生成 `fork_id`（格式与执行器自生成的相同，取号函数单点）。
2. 回受理回执并把该事件的 intent 收口为 done。回执单行：
   `fork accepted: <fork_id> members=<N> mode=<mode> deadline=<秒>s parent=<session_key>`。
3. `spawn` 独立 fiber 执行 fork：与管理命令同一条执行路径（`Executor#run`），`parent_task_id` 记
   `slash-fork` 以区分来源，agent 与技能文本取 `main` 的配置（同管理命令现状）；`fork_id` 经参数注入。

后续：

- 终态：join.report 由既有 JoinWriter 回写父会话（即当前会话）的 transcript，下一 turn 进入上下文；
  不额外触发父会话 turn。受理后父会话可继续对话。
- 受理后失败：fiber 内派发阶段抛异常 → `Log.error` 并向同一会话补发单行失败回执
  `fork failed: <fork_id> (<原因>)`；已建的 expectation 按既有口径到期判 expired。
- 重启：在途 fork 的处置沿用既有口径，不新增恢复逻辑。
- 转录：命令行与回执按既有控制命令口径落 transcript（user / agent 两行）；受理回执落库后才 spawn，
  分身快照末尾因此含这两行。

### 2.7 与 chat-slash-commands.md 的关系

[chat-slash-commands.md](chat-slash-commands.md) 把 `/fork`、`/join` 列在非目标与「明确不做」，理由是分身有审批门
与 join 回写语义，不适合压缩成一条聊天命令。本契约按裁决修订该条：`/fork` 改为注册命令——审批门按 §2.4 豁免，
join 回写固定落当前会话，执行离开总线消费 fiber；`/join` 仍不做。修订记录已写回该文档两处。

### 2.8 非目标

- 不改 A1–A6 判定文法、权限模型与注册表结构。
- 不改 fork / join 语义矩阵、JoinWriter、生命周期归档；不做分身复活与 fork 取消。
- 不做 `/join` 斜杠（join 随 fork 终态自动触发；手动 join 保留管理面表单）。
- 不做跨 agent 直发（执行主体恒为 `main` agent 配置）；不做受理后的父会话阻塞或占位。
- sebas-web `ForksPage` 表单页不动。

## 3. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `chat-slash-commands.md` | 非目标与「明确不做」两处的 `/fork` 修订记录（定稿时已回写，见 §2.7） |
| `spec/08-multi-agent.md` | fork 发起路径补 `/fork` 一条：直发、豁免审批、异步执行、父会话固定 |
| `spec/09-admin-protocol.md` | 命令清单补 `/fork`（对话层命令，不是管理命令） |
| `spec/13-module-layout.md` | handler 与取号函数的落位 |
| `CHANGELOG.md` | `[Unreleased]` 条目（含「`/fork` 直发不经 L3 审批，准入只靠白名单」的提示） |

## 4. 验收口径

每条可在隔离实例复现（临时目录、脚本化写入、确定性 provider 桩）：

- E1 受理与回写：控制台会话发 `/fork 复查账本 --count 2` → 立刻回受理回执（含 `fork_id` 与父会话键，父会话键
  = 当前会话）→ 成员派发 → join.report 回写当前会话；`fork-cli` 父会话无新行。
- E2 准入：白名单为空或不命中 → `not authorized`，不派发、不落任务，留审计日志。
- E3 审批豁免：从受理到终态 `approvals.pending_requests` 无新项；对照组——同一会话走对话协议块路径仍产生
  pending 审批。
- E4 会话态闸：在途 turn 时拒绝且不产生任务；`fork_child` 会话拒绝；归档会话拒绝。
- E5 参数：无参 → usage；`--mode firstSuccess` 与 `--parent X` → 未知参数回执并列出合法闭集；`--count 0` 与
  超并发闸 → 拒绝；四种情形均不发起。
- E6 不阻塞总线：受理回执先于任何成员终态返回；fork 成员的 provider 调用挂起期间，另一渠道的入站消息照常
  被 admission。
- E7 A2 文法：多行正文（含 `/fork` 字样）不判为命令，照常进批次。
- E8 注册表即文档：`/help` 与 `commands.list` 列出 `/fork`。
- E9 受理后失败：派发阶段注入异常 → 会话收到失败回执，网关进程与总线消费不受影响。
- E10 对照组：Web 表单与 IPC / HTTP 管理命令 `fork` 的行为与缺省父不变；`fork_id` 未注入时执行器自生成；
  既有八命令全量 spec 不回归。

## 5. 工作包切片（M10.6）

2026-12-20 排入 M10 · v0.8.0 子期 M10.6（`[10, 0, n]` 至 `[10, 5, n]` 已占用），期子卡 #986；
WBS 见 [m10-console-fork-command.md](../plan/wbs/m10-console-fork-command.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 受理骨架：`/fork` 注册、参数闭集解析、`fork_id` 生成前移 | 1–1.5 pd | #987 |
| WP2 | 准入、会话态闸与异步派发：白名单、在途 turn / fork_child / 归档拒绝、父会话固定、spawn、受理与失败回执 | 1–2 pd | #988 |
| WP3 | 契约与文档回写：spec 08 / 09 / 13、CHANGELOG | 0.5–1 pd | #989 |
| WP4 | 独立验收：E1–E10、对照组与 v0.8.0 门禁增补 | 1–1.5 pd | #990 |

合计 4–6 pd。WP1 → WP2 → WP3 → WP4，GitHub 原生 `blocked_by`；无跨子期边。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 6. 风险与兼容性

- **越权面**：准入只靠 `elevated_allow_from`；白名单配置过宽即等于开放直发。CHANGELOG 与 spec 明示。
- **行为变化**：`/help` 多一条命令；此前发 `/fork` 会得到 A3 未知命令回执，现在会被判定为命令。
- **长时任务与总线**：fork 离开消费 fiber 后，受理期间只占一次同步判定；成员并发仍受既有并发闸约束。
- **与 M11.6（#951）的交集**：受理回执落 transcript 两行后才 spawn，边界封口的触发判定会把它们计入估算；
  无功能耦合，不建边。

## 7. 裁决记录

2026-12-20 Maintainer 指令「通过 #946 排 M10」，判 accepted-design。研判评论 Q1–Q6 取勾选项（勾选不是研判
首发态：评论 updated_at 晚于 created_at）；Q2 与 Q3 未取研判推荐项，按勾选项落地。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 渠道范围 | A：全渠道，准入由 `elevated_allow_from` 白名单管控 |
| Q2 | 父会话映射 | B：固定当前会话，不提供 `--parent` 覆盖 |
| Q3 | 审批落点 | C：直发豁免审批。与提案正文「授权与审批不降级」不同——授权不降级，审批豁免 |
| Q4 | 在途 turn | A：拒绝发起，不排队 |
| Q5 | 无参 `/fork` | A：回 usage 提示 |
| Q6 | 阻塞模型 | A：spawn 独立 fiber，立刻回受理回执，`fork_id` 生成前移 |
| 提案 | 「L3 审批照走」 | **因事实修正**：管理命令路径全程不调 `approvals.request`，该前提不成立（§2.4） |
| 提案 | 「受理回执含 fork_id」 | **因事实修正**：`fork_id` 原在 `Executor#run` 内生成，须前移到受理时（§2.6） |
| 提案 | 「管线零改动」 | **因事实修正**：同步执行会停住总线消费 fiber，执行须离开该 fiber（§2.6） |
| — | chat-slash-commands.md | **按指令修订**：其「明确不做 `/fork`」一条不再适用，`/join` 仍不做（§2.7） |

以下由 Scribe 按研判展开，属落地细化而非新增裁决：判定顺序；受理三步与回执文案；`parent_task_id` 记
`slash-fork`；受理后失败补发回执；不额外触发父会话 turn；`--window` / `--tools` / `--files` 不进斜杠面。
如需改动在裁决评论下追加说明，Scribe 据此修订。

评审请留意三处：

1. **直发豁免审批**：白名单内的任何身份都可不经 L3 发起 fork，长时编排（默认 deadline 3600 s）因此对白名单
   身份全开；分身工具回路仍是 unattended deny。
2. **对已接受设计的修订**：chat-slash-commands.md 的非目标被改写一条，按「通过」指令推定确认。
3. **受理回执与终态分离**：用户先看到 `fork accepted`，结论要等 join.report 回写并在下一轮才进入上下文；
   受理后的派发失败只有一条失败回执。

## 8. 未验证与来源

- 代码事实核实：2026-12-20，macOS arm64，origin/main `d017450`；源码阅读，未运行。
- 草稿期的 fork 真机链路（对话协议块 → L3 审批 → join.report 回写）：fork:e27f64ce / fork:9fbdc326
  （2026-12-20，Web 控制台 operator 会话），只覆盖协议块路径。
- 未实测：`/fork` 在 email / IM 渠道的回执可达性；受理后派发失败的用户可见性；成员 provider 挂起期间其他
  渠道的入站延迟——实现后由 M10.6-WP4 记录。
- 源码依据：`src/platform/cli/{command_registry,gateway_commands,gateway_control,gateway_dispatch,gateway_fork}.cr`、
  `src/orchestration/fork/{executor,expectations,snapshot_builder,join_writer}.cr`、`src/tools/fork_tool.cr`、
  `src/tools/executor.cr`、`src/admin/service/commands.cr`。
