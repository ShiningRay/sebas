# compaction 触发补全：无人值守 run 终态即封口（Proposal）

> 状态：**accepted**（2026-12-20 定稿）；实现进度以期子卡 #992 为准。
> Tracking：[Proposal #985](https://github.com/ShiningRay/sebas/issues/985)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/985#issuecomment-7884083469)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/985#issuecomment-7882468183)。
> 关联：[#160](https://github.com/ShiningRay/sebas/issues/160) 闲置封口、
> [#948](https://github.com/ShiningRay/sebas/issues/948) run 终态回执（[workflow-report-channel.md](workflow-report-channel.md)）、
> [#951](https://github.com/ShiningRay/sebas/issues/951) token 阈值触发（[compaction-token-trigger.md](compaction-token-trigger.md)）、
> [#403](https://github.com/ShiningRay/sebas/issues/403) 分身 join 即归档、
> [#737](https://github.com/ShiningRay/sebas/issues/737) 归属会话派生、
> [topic-segment-compaction.md](topic-segment-compaction.md)（话题段模型与封口原语）、
> [spec/06](../spec/06-session-memory.md) §6.1.1、[spec/07](../spec/07-orchestration.md) §7.6、
> [M11.7 WBS](../plan/wbs/m11-compaction-run-terminal-seal.md)。
> 本文职责：定义无人值守 run 终态触发的封口——适用判定、run 起始登记、终态出口挂接、小段口径、
> 并发与晚到回写、workflow 级关闭开关及验收口径。
> 修订记录：2026-12-20 初稿，按研判勾选项定稿并排入 M11 子期 M11.7
> （研判 Q1–Q4 取勾选项；§7 落卡号，§8 转裁决记录）。
> 2026-12-24 按 [work-package-bundling.md](../process/work-package-bundling.md) §7 收拢未开工小卡：
> 原 WP2+WP3 并入 #1213 任务包，原 WP4+WP5 并入 #1214 任务包；仅更新排期引用与卡片映射，契约行为口径不变。
> 2026-12-24 按 #993 / #1213 已合入实现回写 §11（M11.7-WP4 #1214）；独立验收证据见
> [m11-gate.md](../review/m11-gate.md) M11.7 段。

## 1. 背景

#985 指出：cron / webhook / event / account 触发的 workflow run 是无人值守的——没有人回到归属会话
接着说话，也没有人发 `/new`。这类会话的话题边界是任务本身，但现有两条封口触发都对不上：闲置封口
扫不到没有 sessions 行的归属会话，对只攒了几行回写的会话也到不了 `min_tokens`；`/new` 需要人工。

2026-12-20 Maintainer 在研判评论勾选 Q1–Q4 并指令「通过 #985 排 M11」。定稿前逐项对照 main，四处事实
在落地时补齐（§4.3、§4.4、§4.5 与 §8）：终态出口的两个私有方法没有 `ctx_session` 形参；token 触发
管不到归属会话的晚到回写；无摘要段会占前缀名额；被共用的终态出口与封口过程由 #965 与 #981 先行
交付。勾选项的结论不变。

## 2. 现状与差距（2026-12-20 main `405acf7` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| 带摘要的封口只有两条触发：`IdleSealer` 30 s 周期扫描，open 段闲置 ≥ `idle_after`（默认 30m）且原文估算 ≥ `min_tokens`（默认 2000）即封口；`/new` 手动封段，空段直接封口不调压缩器 | `src/sessions/compaction/idle_sealer.cr`（`scan_once`、`private def seal`）、`src/platform/cli/gateway_commands.cr`（`seal_new_segment`，private） | 无 run 终态触发；两处封口过程各自内联，没有公共入口 |
| run 终态出口分散：`execute_phases` 末尾（`complete_task` 后发 `task.end` done）、`action_failed`（`fail_task` 后发 `task.end` failed，再调 `on_action_failed`）、`stop_cancelled_run`（`stop_task`，不发 `task.end`）；另有 `execute_phases` 内三处 `fail_task` 直接返回（租约失守、动作曾失败、认领失败）与 `recover!` 的 `restart limit exceeded` | `src/orchestration/engine.cr`、`src/platform/store/store.cr`（`recover!`） | 没有单一出口可挂；`action_failed` 与 `stop_cancelled_run` 没有 `ctx_session` 形参 |
| 触发路径上不登记归属会话：`engine.cr` 全文唯一的 `touch` 在注释里；cron / event / account 显式传 `ctx_session_for(workflow)`，webhook 传 hook 会话键 | `src/orchestration/engine.cr`（`ctx_session_for`、`start`、`replay`）、`src/orchestration/triggers/triggers.cr`（`cron_loop`、`bus_loop`、`fire_webhook`）、`src/platform/cli/gateway_hooks.cr`（`run_hooks_batch`） | `agent:<owner>:engine:orchestration` 没有 sessions 行与 open 段：闲置扫描看不到，段机制不覆盖 |
| join.report 以 `role=system` 写进归属会话，同事务落 memo 并归档分身会话；不登记会话 | `src/platform/store/store.cr`（`write_join_report`）、`src/orchestration/fork/join_writer.cr` | 回写落在任何段之外，直到会话被登记 |
| 开段只有一个入口：`Lifecycle::Store#touch` → `ensure_open_topic_segment`（要求 sessions 行存在、非分身、未归档、当前无 open 段） | `src/sessions/lifecycle/lifecycle.cr`（`touch`）、`src/platform/store/topic_segment_store.cr`（`ensure_open_topic_segment`） | run 起始不登记就没有段可封 |
| 封口原语单事务：锚点须落在 [段首 − 1, 转写尾]，越界抛 `StoreError` 整事务回滚；锚点后有新原文即开下一段并保持 active，否则 dormant；无 open 段返回 nil | `src/platform/store/topic_segment_store.cr`（`seal_topic_segment`、`validate_seal_anchor!`） | 直接可用；允许空段（锚点 = 段首 − 1） |
| hook 准入的登记写死 agent：会话键按 `workflow.agent` 派生，`touch` 固定传 `"main"` | `src/platform/cli/gateway_hooks.cr`（`hook_session_key`、`handle_hook_submission`） | `workflow.agent` 非 main 时压缩配置按 main 解析，provider 按会话键取，口径分裂 |
| compaction 配置只有 agent 粒度：`gateway.compaction.idle` → `agents.<id>.compaction.idle`，按 `sessions.agent_id` 解析 | `src/sessions/compaction/settings.cr`（`Settings.resolve`）、`src/platform/config/schema.cr`（`CompactionConfig`） | 没有 workflow 级开关 |
| 压缩器按会话键第二段取 agent 的绑定 provider；runner / compactor 由 gateway 的 `wire_compaction` 装配，`IdleSealer` 与 `Lifecycle::Store` 各持一份引用 | `src/sessions/compaction/llm_compactor.cr`（`agent_of`）、`src/platform/cli/gateway_plugins.cr`（`wire_compaction`） | Engine 不持有压缩器，封口须经 gateway 注入的回调进入 |
| turn 前缀：有 sealed 段时 = 摘要列表（一条 system 消息）+ open 段原文；无摘要段显示「（摘要未生成）」并占最近 N 段的名额之一；无 sealed 段时回退为全部原文截尾 | `src/platform/cli/topic_prefix.cr`（`summary_message`、`build`） | 小段与空段无摘要封口的代价（§4.4） |
| workflow DSL 顶层键为 `id` / `description` / `enabled` / `trigger` / `actions` / `batch` / `agent` / `recovery`；`trigger.type` 闭集 cron / event / webhook / account | `src/orchestration/dsl/dsl.cr`（`Workflow`、`Parser.from_node`、`parse_recovery`、`parse_trigger`） | 没有关闭开关；四类触发即全部无人值守路径 |
| run 不在归属会话跑 agent turn：`KNOWN_TOOLS` 只有 message.send / memory.search / memory.save / session.read / fork / join | `src/orchestration/dsl/dsl.cr`（`KNOWN_TOOLS`） | 今天的影响在存储与列表；封口为此后 agent turn 进 run 的形态准备 |
| `run_sync` 落的 run 行 payload 只有 `workflow`，不带 `session`；`start` / `replay` 带 | `src/orchestration/engine.cr`（`start`、`replay`、`run_sync`、`resume_interrupted`） | 封口不能靠回读 run 行取会话键（§4.3） |

## 3. 目标与非目标

目标：

- 无人值守 run 的归属会话在每次 run 终态（done / failed / stopped）后立即封口当前 open 段，不需要
  人介入，也不依赖闲置时长。
- 每个任务一段：下一次 run 从「最近 N 段摘要 + 新的 open 段」起步。
- 只封段，不归档会话：归属会话键按 agent / hook 复用，后续 run 仍可写入。
- cron 路径与 webhook 路径行为一致。

非目标：

- 每次运行独立会话并归档：要改 `Engine#ctx_session_for` 的单点派生，牵动 runs / 恢复 / 重放 / hook 准入。
- 用插件在 `task.end` 上封口：载荷没有会话键，宿主 capability driver 没有封口能力。
- 归档归属会话；改 `fork_child` 会话（已在 join 事务内归档，#403 / #410）。
- token 阈值触发与 turn 边界封口（#951，M11.6）；闲置封口的判定与配置；`/new` 的交互语义。
- 按恢复谱系收口；run 中途（动作之间）的封口。
- 新增账本事件、hook 事件与管理面命令；`session.compact.*` payload 扩展。
- 在归属会话里跑 agent turn。

## 4. 设计

### 4.1 适用判定（Q1=A）

适用判定是纯函数，输入 workflow、本次执行的 `ctx_session` 与 compaction 配置快照，输出是否封口。
它同时管 run 起始登记（§4.2）与 run 终态封口（§4.3），全部满足才适用：

1. workflow 未关闭：`compaction.seal_on_run_end` 为真（缺省真，§4.6）。
2. 该 agent 的 compaction 未整体关闭：`Settings.resolve(config, agent_id).enabled` 为真，`agent_id`
   取 §4.2 的口径（workflow 的 agent，缺省 main）。
3. 触发类型属于无人值守闭集：`trigger.type` 为 cron / event / webhook / account 之一。
4. `ctx_session` 是内部会话：等于 `ctx_session_for(workflow)`，或匹配 hook 会话键形状
   `agent:<owner>:hooks:webhook:<name>`。

条件 3 今天恒真——闭集即全部触发类型；写出来是为了让将来「从对话发起的 run」默认落在判定之外。
条件 4 是第二道闸：即使有人给无人值守 workflow 显式传入对话会话键，也不封。两条都是误封的保护，
不要求使用者配置。每次 run 终态至多评估一次。

### 4.2 run 起始登记与 agent 口径（Q4=A）

- `Engine#start` 与 `Engine#replay` 在意图落库、run 行创建之后，对本次执行的 `ctx_session` 调一次
  `Lifecycle::Store#touch(session_key, agent_id, "user")`。`agent_id` 取 workflow 的 agent，去空白后
  为空则取 `"main"`。重复投递（`record_intent` 返回假）在此之前已返回，不刷新 `last_active_at`。
- `Engine#resume_interrupted` 的续跑段开头同样登记：崩溃前启动的 run 可能早于本包，续跑到达终态时
  要有段可封。
- 登记受 §4.1 同一判定管：不适用的 run 不登记，行为与引入前一致。`lifecycle` 未装配（测试直接构造
  Engine）时不登记。登记失败只记 warn，不改变 run 的启动（与 hook 准入处同口径）。
- `run_sync`（spec / 测试口径）不登记：它的 run 行本就不带 `session`，生产路径不走它。
- hook 准入处 `handle_hook_submission` 的登记改用同一 agent 口径：`workflow.try(&.agent)` 去空白后
  非空则取之，否则 `"main"`，不再写死。效果是 `workflow.agent` 非 main 的 hook 会话，压缩配置
  （`Settings.resolve` 按 `sessions.agent_id`）与压缩器 provider（`LLMCompactor.agent_of` 按会话键
  第二段）指向同一个 agent。这一处修正不受开关管。
- 副作用（已接受）：`agent:<owner>:engine:orchestration` 自首次 run 起稳定出现在 `sessions.list`
  ——`agent_id` 为 workflow 的 agent（缺省 main）、`kind` 为 user、`last_active_at` 为最近一次 run
  启动、`status` 随段迁移（有 open 段 active，封口后 dormant）。此前它只在该会话有 transcript 时
  经隐式并入出现。首次登记会发一次 `session.start` hook（`touch` 的既有语义，真实插入才发）。

### 4.3 触发点：Engine 终态单一出口（Q3=A）

- 出口由 M11.4-WP2（#965）抽出：run 终态落定（`tasks.status` 已写）之后的单一汇合点，覆盖 `done`、
  `failed`（含 `execute_phases` 内三处 `fail_task` 与 `recover!` 的崩溃循环终止）与 `stopped`。本包是
  它的第二个挂接方，不另开第二个出口；#965 交付的出口若未带 `ctx_session`，由本包补齐透传。
- 封口用本次执行实际使用的 `ctx_session`（内存值）。不从 run 行 payload 回读 `session`——`run_sync`
  落的 run 行不带该字段；也不按 workflow 重新派生——webhook 的 run 归属会话是 hook 会话键。
- 粒度是单个 run：原 run 到达终态封一次；恢复派发的 Attempt 与手工重放都是新 run，各自到达终态时
  各自封口；崩溃后续跑的是同一个 run，到达终态封一次。不按恢复谱系收口——#948 的回执按谱系报
  一次，两者口径不同，互不对齐。
- 顺序：失败审计 → 恢复挂钩 → 回执评估（#948）→ 封口评估。封口排在最后，且与回执互不依赖：回执
  是出站消息，不写归属会话。
- 执行方式：在出口内同步调用，不另起 fiber。`spawn_run` 里其后的 `finish_intent` 因此晚于封口执行，
  但不受封口失败影响（异常在出口内兜住）。摘要调用的耗时由 provider 既有超时兜底。
- 装配：gateway 经 `gateway_hooks` 的 `wire_*` 模块注入回调（nil = 不接，行为与现状一致），不进
  `gateway.cr` 主体；回调内取 `Config::CURRENT` 快照做适用判定，再调 §4.4 的封口入口。

### 4.4 封口过程与小段口径（Q2=A）

- 复用 M11.6-WP2（#981）抽出的共用封口过程（runner → compactor → commit 回调 `seal_segment`）。
  本包是它在闲置、token、`/new` 之外的第四个调用方，不另写第二套；runner / compactor 仍由
  `wire_compaction` 装配、热更新复用。
- 入口增一个入参「小段阈值」：既有三路传空（一律出摘要才封口，语义不变）；run 终态传该 agent 的
  `min_tokens`（与闲置封口同一配置与继承链）。
- 步骤：
  1. 取 open 段；没有即返回「无 open 段」（会话已 dormant、未登记或已归档）。
  2. 快照读 open 段原文（自 `first_transcript_id` 起）；一条都没有即返回「空段跳过」，不封口，段
     保持 open。
  3. 原文估算 < `min_tokens`：不调压缩器，按锚点直接封口，摘要为空（`TopicSegmentSummary.none`）。
  4. 否则调压缩器出摘要，commit 回调内按锚点封口；压缩失败按 §4.7 处理，段保持 open。
  5. 锚点一律取快照的最后一条原文 id，与闲置封口同口径。
- 小段无摘要封口的代价：该段在 turn 前缀里显示「（摘要未生成）」，并占最近 N 段的名额之一；原文
  不进前缀，经 `session.topic_read` 取回。
- 空段不封的理由：没有 fork 动作的 run 不写归属会话，若每次留一个空段，前缀的 N 个名额会被
  「（摘要未生成）」占满。空段保持 open，由下一次有写入的 run 承接——段首不移动，段内仍只有该
  run 的回写。
- `session.compact.before` / `after` 只在出摘要的封口上触发（runner 既有语义）；无摘要封口不发
  hook，与 `/new` 封空段一致。

### 4.5 并发、晚到回写与上界

- 同一归属会话上多个 run 并发：先到终态者按快照锚点封口。快照之后、提交之前到达的回写由
  `seal_topic_segment` 紧接开下一段承接，会话保持 active；提交之后到达的回写落进该下一段，或
  （当时没有 open 段）留在段外，由下一次 run 起始登记开的段按 id 区间覆盖。后到终态的 run 再封
  它看到的 open 段。不重复落摘要，不出现空洞。
- 早于并发 run 的回写会被先封口的那个 run 划进自己的段：归属会话键按 agent / hook 复用，段不区分
  写入者是哪个 run。
- 晚到回写的上界：同一会话的下一次 run 终态，或闲置封口（open 段达到 `min_tokens`）。两者都不
  出现时回写留在 open 段——原文可取回，不进任何摘要，按可接受处理。
- #951 的 token 触发不构成上界：它只在 `Gateway#agent_turn` 的 turn 边界判定，而 run 不在归属会话
  跑 agent turn。
- run 起始登记之后，归属会话进入闲置扫描：open 段闲置 ≥ `idle_after` 且达到 `min_tokens` 时照常被
  闲置封口，与交互会话同一规则。空段因到不了 `min_tokens` 不受影响。
- 闲置扫描与 run 终态同时作用于同一会话：与 M11.6 §4.5 同口径，锚点校验兜住后到者，不加封口在途
  互斥。

### 4.6 workflow 级关闭开关（Q1=A）

```yaml
id: nightly-digest
trigger: { type: cron, schedule: "0 8 * * *" }
compaction:
  seal_on_run_end: false        # 缺省 true；false = run 起始不登记、终态不封口
actions:
  - { id: go, tool: message.send, args: '{...}' }
```

- 顶层可选块 `compaction`，键闭集 `{ seal_on_run_end }`，布尔，缺省 true。未写该块的 workflow 行为
  即本契约的缺省行为。
- 解析期做类型校验（同 `parse_recovery`）：`compaction` 须为 mapping，`seal_on_run_end` 须为布尔，
  否则 `DSLError`；`Validator` 做键闭集校验（同 M11.4 的 `report` 块）。错误定位形如
  `workflow.<id>.compaction.<字段>: …`。`Workflow` 记录增 `compaction` 字段，缺省值等价于
  `seal_on_run_end: true`。
- 关闭后与引入前一致：不登记、不封口。
- 经 `workflows.create` / `workflows.update` 写命令与热更新同样生效；`enabled: false` 的 workflow
  不校验 `compaction`（沿用 disabled 先于校验的既有顺序）。
- 键放在 workflow 而不是 agent：无人值守是触发路径的固有属性，关闭是对单个 workflow 的例外。
  agent 级仍只有既有的 compaction `enabled`（整体关闭，§4.1 条件 2）。
- 与 M11.4 的 `report` 块同层、互不嵌套。

### 4.7 失败语义与可观测性

- 封口是 observe 口径：适用判定、压缩器、存储层任何一步抛错都只记 warn，段保持 open，不改变
  run 终态、账本与回执。与闲置封口的「失败不阻塞 turn」同口径。
- 压缩器抛 `CompactionError`（provider 失败、空摘要）、封口抛 `StoreError`（锚点越界）：均按上条
  处理，不重试；下一次 run 终态或闲置封口接手。
- 不新增账本事件、hook 事件与管理面命令。每次评估记一条日志：run id、会话键、结果（已封口带
  摘要 / 已封口无摘要 / 空段跳过 / 无 open 段 / 不适用 / 失败）与段 id；不落正文。
- 可观测缺口：无摘要封口既没有 hook 也没有账本事件，只能从 `session_topic_segments` 与日志核对。

### 4.8 兼容与迁移

- 无 schema 迁移：段落既有 `session_topic_segments`，会话行落既有 `sessions`。
- 默认开启：升级后，无人值守 workflow 的下一次 run 起始即登记归属会话，终态即封口。关闭用
  workflow 的 `compaction.seal_on_run_end: false`；整体关闭该 agent 的 compaction 同样生效。
- 存量回写：引入前落在段外的 join.report 不回填、不重分段；下一段的段首取上段尾 + 1，此后的
  回写按 id 区间自然覆盖。
- 归属会话不归档，`sessions.gc` 与 `mark_dormant` 不动；14 天无活动的 dormant 判定照旧（只翻
  status，下一次登记翻回）。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/06-session-memory.md` §6.1.1 | 闲置封口作业段之后补「无人值守 run 终态封口」段：适用判定、run 起始登记、小段口径与关闭开关 |
| `spec/07-orchestration.md` §7.6 | 字段表补顶层 `compaction.seal_on_run_end`；执行身份段补「run 起始登记归属会话、终态封口」 |
| `spec/13-module-layout.md` | 适用判定（读 workflow，落 `src/orchestration/`）与封口入口（落 `src/sessions/compaction/`）、gateway 装配的落位 |
| `topic-segment-compaction.md` §2.2 | 生命周期图补 run 终态触发一条，指向本契约（不改既有定稿值） |
| `workflow-report-channel.md` §4.3 | 终态出口补一句：封口是第二个挂接方，粒度为单个 run，排在回执评估之后 |
| `compaction-token-trigger.md` §4.3 | 共用封口过程的调用方补 run 终态一路与「小段阈值」入参 |
| `CHANGELOG.md` | `[Unreleased]` 条目（含「默认开启、如何关闭、归属会话将出现在 sessions.list」的提示） |

## 6. 验收口径

每条可在隔离实例复现（临时目录、脚本化写入、确定性压缩器桩或 `FakeProvider`；cron 链路直接调
`Engine#start`，webhook 链路经 `POST /hooks/<name>`）：

- E1 终态封口（cron）：带 fork 动作的 workflow run 到 `done` 后，归属会话 `agent:<owner>:engine:orchestration`
  新增一条 sealed、无 open 段，会话 dormant；锚点 = 段内最后一条原文 id。
- E2 终态封口（webhook）：经 hook 入口触发，run 终态后 hook 会话 `agent:<owner>:hooks:webhook:<name>`
  的 open 段被封口，结果与 E1 同形。
- E3 三个终态一致：`done`、`failed`（动作返回失败）、`stopped`（动作间 `runs.cancel`）各自到达后
  各封口恰一次。
- E4 小段无摘要：open 段原文估算 < `min_tokens` 时终态直接封口，段行摘要为空，压缩器未被调用。
- E5 大段出摘要：原文估算 ≥ `min_tokens` 时调压缩器，段行带摘要与 `summary_tokens`，
  `session.compact.before` / `after` 各一次。
- E6 空段不封：run 全程未写归属会话时，终态后 open 段仍是 open、sealed 段不新增、会话 active；
  下一次有写入的 run 仍写进该段。
- E7 每任务一段：连续三次有写入的 run 之后 sealed 段增加三，每段恰含对应 run 的回写。
- E8 下一次 run 的起步：封口后下一个 run 起始登记开新段，段首 = 上段尾 + 1；`TopicPrefix.build`
  得到「最近 N 段摘要 + 新 open 段」。
- E9 run 起始登记：`Engine#start` 后 `sessions` 有行（`agent_id` = workflow 的 agent，缺省 main；
  `kind` = user）且已有 open 段；重复投递同一 `trigger_event_id` 不刷新 `last_active_at`。
- E10 agent 口径：`workflow.agent` 非 main 时，hook 会话行与归属会话行的 `agent_id` 均为该 agent，
  `Settings.resolve` 与 `LLMCompactor.agent_of` 指向同一 agent。
- E11 关闭开关：`compaction.seal_on_run_end: false` 的 workflow 不登记、不封口，行为与引入前一致
  （对照组）；非布尔、非 mapping、未知键在装载期被拒。
- E12 agent 级关闭：该 agent 的 compaction `enabled=false` 时不登记、不封口。
- E13 不封对话会话：给无人值守 workflow 显式传入五段对话会话键启动 run，终态后该会话的 open 段
  不变、不被登记。
- E14 重放各自封口：原 run `failed` 封一次，恢复派发或手工重放的 Attempt 到达终态再封一次；崩溃后
  续跑的同一 run 到达终态只封一次。
- E15 失败不阻塞：压缩器失败、锚点越界（并发注入）时 run 终态、账本、回执与未开启封口时一致，段
  保持 open，无 `session.compact.after`。
- E16 并发与晚到回写：同一归属会话两个 run 并发，先终态者封口后段首尾相接无空洞、恰一条摘要；
  终态之后到达的回写落在下一段或留在段外，由下一次登记开的段覆盖。
- E17 既有路径回归：闲置封口、`/new`、归档封口、恢复续跑、`runs.replay` 的行为与引入前一致；没有
  fork 动作的 workflow 不产生 LLM 调用。
- E18 文档同步：§5 清单各项落地，`check_docs` FAIL=0。
- 对照组：`session.read` / `session.topics` / `session.topic_read`、`sessions.list` / `sessions.read`
  不回归（`sessions.list` 多出归属会话属预期，E9）。

## 7. 工作包切片（M11.7）

2026-12-20 排入 M11 · v0.9.0 子期 M11.7（`[11, 0, n]` 至 `[11, 6, n]` 已占用），期子卡 #992；
WBS 见 [m11-compaction-run-terminal-seal.md](../plan/wbs/m11-compaction-run-terminal-seal.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 关闭开关与适用判定：`compaction.seal_on_run_end` 解析与校验、内部会话判定与纯函数 | 0.5–1 pd | #993 |
| WP2 任务包 | 子项 A（原 #994）：归属会话登记（start / replay / 续跑段）与 hook 准入 agent 修正；子项 B（原 #995）：run 终态封口——终态出口挂接、小段无摘要封口、空段跳过、失败隔离与 gateway 装配 | 1.5–3 pd | #1213 |
| WP4 任务包 | 子项 A（原 #996）：契约与文档回写——spec 06 / 07 / 13、既有契约衔接、CHANGELOG；子项 B（原 #997）：独立验收——E1–E18、故障注入、对照组与 v0.9.0 门禁增补 | 1.5–2.5 pd | #1214 |

合计 3.5–6.5 pd。WP1 → WP2 任务包 → WP4 任务包，GitHub 原生 `blocked_by`；跨子期边 #965（M11.4-WP2）
与 #981（M11.6-WP2）→ WP2 任务包。旧卡 #994–#997 not planned 关闭，估时合计与验收口径不变。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-20 Maintainer 指令「通过 #985 排 M11」，判 accepted-design。研判评论 Q1–Q4 取勾选项（勾选
不是研判首发态：评论 updated_at 晚于 created_at）。四处按代码事实或排期事实修正、补入，勾选项的
结论不变，在裁决评论与本节标明。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 触发粒度 | A：cron / webhook / event / account 缺省生效，workflow 可显式关闭；对话发起的 run 不封对话会话 |
| Q2 | 小段怎么封 | A：低于 `min_tokens` 无摘要直接封口，原文经 `session.topic_read` 取回 |
| Q3 | 与 #948 的终态口径与落地顺序 | A：先落方抽单一出口、后来者挂上去；封口取单个 run 终态，重放 run 各自封口 |
| Q4 | run 起始登记的副作用 | A：接受，归属会话稳定出现在 `sessions.list` |
| 提案 | 封口用的会话键 | **因事实修正**：`action_failed` / `stop_cancelled_run` 无 `ctx_session` 形参，`run_sync` 的 run 行不带 `session`——透传内存值，不回读、不另派生（§4.3） |
| 研判补充 2 | 晚到回写的上界 | **因事实修正**：#951 的 token 触发只在 turn 边界判定，管不到归属会话；上界是下一次 run 终态或闲置封口，都没有则留在 open 段（§4.5） |
| 提案 | 每次 run 终态封口 | **因事实补入**：无摘要段占前缀名额，空段不封（§4.4） |
| — | 共用入口的归属 | **因排期补入**：终态单一出口由 #965 先抽，共用封口过程由 #981 先抽，本子期封口包以两包为前置（§7） |

以下由 Scribe 按研判展开，属落地细化而非新增裁决：关闭开关的键名、缺省与校验；适用判定的内部
会话条件；agent 级 compaction `enabled=false` 时不登记不封口；登记受同一判定管；空段不封；出口内
同步调用；不新增账本事件、hook 事件与管理面命令。如需改动在裁决评论下追加说明，Scribe 据此修订。

评审请留意六处：

1. **空段不封**偏离「每次 run 终态封口」的字面：没有写入的 run 不留段，段数少于 run 数。
2. **无摘要段占前缀名额**：只有一行 join.report 的段无摘要，前缀里显示「（摘要未生成）」，原文
   须经 `session.topic_read` 取回；`prefix_segments`（默认 3）个名额被这类段占满时，前缀没有
   有效摘要。
3. **摘要调用同步占 run fiber 的收尾时间**：终态、账本与回执都已先落定；`finish_intent` 晚于
   封口执行。
4. **归属会话进入闲置扫描**：登记之后，cron 归属会话的 open 段达到 `min_tokens` 且闲置
   `idle_after` 即被闲置封口——引入前扫不到。
5. **归属会话出现在会话列表**（Q4 已接受）：`kind` 为 user，TUI / Web 的会话列表会多出
   `agent:<owner>:engine:orchestration`。
6. **并发 run 的段归属不精确**：先封口的 run 会把并发 run 的早期回写划进自己的段。

## 9. 风险与兼容性

- **行为变化**：默认开启。有写入的无人值守 run 每次终态一次封口，达到 `min_tokens` 才多一次 LLM
  调用；归属会话开始出现在 `sessions.list`。
- **上下文损失**：小段无摘要，原文不进前缀；若此后 run 在归属会话跑 agent turn，模型须主动
  `session.topic_read` 才能取回细节。
- **晚到回写**：没有后续 run 时留在 open 段，不进任何摘要。
- **与 M11.4 / M11.6 同改 Engine 终态出口与封口路径**：以 #965、#981 跨子期边串行；两包若调整
  出口或入口形状，WP2 子项 B 的接入点随之更新。
- **cron 链路**：运行中的 gateway 的 cron 触发器不 fire（#952，M10 内修复）；在此之前端到端验收
  用直接调 `Engine#start` 的隔离实例替代。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些
  scope 时 `claim` 报重叠，属并行限制而非元数据错误。

## 10. 未验证与来源

- 代码事实核实：2026-12-20，macOS arm64，origin/main `405acf7`；源码阅读，未运行。提案作者的一次性
  spec（5 例）与实测（闲置配置最紧时封口 0 次、闲置 40 分钟不封、阈值调到最低下一轮即封）未在本机
  复跑。
- 未实测：真实 provider 下终态摘要的耗时分布；高并发 cron 的段碎片化程度；TUI / Web 会话列表对
  新增行的展示效果——实现后由 M11.7-WP4 任务包子项 B 记录。
- 源码依据：`src/orchestration/{engine,dsl/dsl,triggers/triggers,fork/join_writer}.cr`、
  `src/platform/cli/{gateway_commands,gateway_hooks,gateway_plugins,topic_prefix}.cr`、
  `src/sessions/compaction/{idle_sealer,llm_compactor,settings}.cr`、`src/sessions/lifecycle/lifecycle.cr`、
  `src/platform/store/{store,topic_segment_store,session_query_store}.cr`、`src/platform/config/{schema,loader}.cr`、
  `src/tools/topic_tools.cr`。

## 11. 实现偏差与口径回写（M11.7-WP4 #1214）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3/§7，对照已合入 #993（WP1）与 #1213（WP2 任务包，
PR #1218）的实际实现记录偏差与落地细化；只记已实现事实与已裁决口径，不新增契约未裁决行为。独立验收 E1–E18
的隔离实例证据、故障注入、对照组与未验证项见 [m11-gate.md](../review/m11-gate.md) M11.7 段。

- **DSL 与适用判定（§4.1/§4.6）**：`DSL::CompactionPolicy` 记录为
  `{seal_on_run_end : Bool = true, unknown_keys : Array(String)}`；`Parser#parse_compaction` 在解析期检查
  `compaction` 须为 mapping、`seal_on_run_end` 须为布尔，否则 `DSLError`（定位 `workflow.<id>.compaction...`），
  未知键收集到 `unknown_keys` 由 `Validator.validate_compaction` 仅在 `workflow.enabled` 时拒绝（disabled 仍做
  mapping/布尔类型解析，只跳过未知键校验）。`Orchestration::RunEndCompaction` 纯函数不读 `Config::CURRENT`、
  不做 IO：`seal_enabled?`（无 compaction 块或 true 为真）、`agent_id`（workflow.agent 去空白，空回落 `main`）、
  `internal_session?`（等于 `RunSession.for(workflow)` 或匹配 `HOOK_SESSION_KEY` 正则
  `agent:<owner>:hooks:webhook:<name>`）、`applicable?` 按「workflow 开关 → 触发类型闭集 → 该 agent
  `Settings.resolve(config, agent_id).enabled` → 内部会话」四条件全部满足；触发类型常量
  `UNATTENDED_TRIGGERS = %w[cron event webhook account]`。配置快照由调用方传入（起始登记与终态回调各自取
  `Config::CURRENT`）。
- **run 起始登记与 hook 准入（§4.2）**：`Engine#start` / `#replay` 在 `record_intent` + `finish_intent` +
  `create_task` 之后、`task.start` hook 与 `spawn_run` 之前调 `register_run_session(workflow, session)`；
  `resume_interrupted` 在 `lease_acquire` / `resume_task` / 维持 checkpoint 之后、`execute_phases` 之前对
  `stored_run_session(task.id)` 登记；`run_sync` 不登记；重复投递在 `record_intent` 返回假时已提前返回，不刷新
  `last_active_at`；`lifecycle` 未装配直接跳过；登记按 `RunEndCompaction.applicable?` 判定，失败捕获所有异常
  只 warn（日志 `run start session touch skipped`），不改变 run 启动。`handle_hook_submission` 在 admission
  `accepted` 后按 `RunEndCompaction.agent_id(workflow)`（workflow 缺失回落 main）调 `touch`，**不受 workflow
  开关与适用判定管**；重复/容量满 admission 不 touch；失败只 warn。首次 touch 按既有语义发 `session.start`
  hook，归属会话行与 open 段由此产生并稳定出现在 `sessions.list`。
- **终态单一出口与 gateway 装配（§4.3/§4.7）**：`Engine#emit_run_terminal` 先调 `on_run_terminal`（异常记
  error），再调第二挂接方 `on_run_terminal_seal`（异常记 warn，均不改变 run 返回值/终态/账本/回执）；
  `done`、`failed`（含 `execute_phases` 内三处 `fail_task` 与 `action_failed`）与 `stopped` 都经该出口；
  `notify_restart_limit_exhausted` 对存储层 `recover!` 置 failed 的崩溃循环 run 也经该出口，其 `ctx_session`
  由 `stored_run_session` 从 run payload 的 `session` 回读（缺失回落 `agent:main:engine:orchestration`），其余
  路径传内存 `ctx_session`。gateway 经 `gateway_hooks#wire_run_end_compaction` 注入回调（nil = 不接）；
  `evaluate_run_end_compaction` 在**终态时**取 `Config::CURRENT` 快照重新做适用判定（与起始登记快照可不同：
  起始后关闭则终态不封；起始后开启但无 open 段则返回 `no_open_segment`），再 `Settings.resolve` 取该 agent
  的 `min_tokens`，以 `@idle_sealer` 当前装配的 runner/compactor（可 nil）调 `RunTerminalSealer`。每次评估记一条
  info 日志（`run-end compaction evaluated run=... session=... status=... result=... segment=...`，失败走 warn
  同形日志），不落正文，不新增账本事件、hook 事件与管理面命令；在终态出口内同步执行，故 `spawn_run` 的
  `finish_intent` 晚于封口，但封口异常已被兜住，不影响 intent 收口。
- **封口入口与小段（§4.4）**：`RunTerminalSealer#seal(session_key, min_tokens, runner, compactor)` 返回
  `Result{outcome, segment_id}`：无 open 段 → `no_open_segment`；空段 → `empty_segment` 且不封保持 open；
  取快照 `transcripts(session_key, open.first_transcript_id - 1)`，锚点 `rows.last.id`，原文估算
  `TokenEstimate.estimate(rows.map(&.content)) < min_tokens` 时 `small=true` 仍交 `SegmentSealer.seal`，后者在
  `transcript.empty? || small_segment? || runner.nil? || compactor.nil?` 时直接 `lifecycle.seal_segment`
  （无摘要），否则经 `CompactionRunner#run` 出摘要后提交 `TopicSegmentSummary(summary, summary_tokens)`；
  `RunTerminalSealer` 按 `small` 回 `sealed_small` / `sealed`，`SegmentSealer` 返回 nil 时回 `no_open_segment`。
  注意 runner/compactor 未装配（如测试/降级）且 `small=false` 时仍走 `SegmentSealer` 无摘要直封，但
  `RunTerminalSealer` 的 outcome 记 `sealed`（实际无摘要）；生产 gateway 已由 `wire_compaction` 装配两者。
  `SegmentSealer.seal` 增可选 `min_tokens : Int32? = nil`：闲置、token、`/new` 三路传 nil，语义与 M11.6 一致；
  run 终态传该 agent `min_tokens`。小段/空段口径与 `session.compact.before/after`（仅出摘要时触发）保持 §4.4。
- **并发、失败与晚到回写（§4.5/§4.7）**：封口前与 commit 回调内各做一次 open 段 `segment_id` 复核，任一不一致
  抛 `SealConflict`（runner 跳过 `compact.after`），既有锚点校验 `StoreError` 仍兜底；gateway 捕获后记 warn、
  `result=failed`、`segment=none`，段保持 open、不重试，run 终态/账本/回执不变。空段保持 open，由下一次有写入的
  run 写进同一段；提交时快照后有新原文由 `seal_topic_segment` 紧接开下一段（first = 锚点 + 1）；终态后（当时
  无 open 段）的晚到回写留在段外，由下一次 run 起始登记开的段按 id 区间覆盖（first = 上段尾 + 1）。归属会话登记
  后进入闲置扫描；闲置与 run 终态并发仍不加封口在途互斥，靠 `SealConflict`/锚点校验兜底。
- **验收与未验证（§6/§10）**：E1–E18 与对照组、故障注入（压缩器失败、锚点竞态、登记失败）在隔离实例实测
  通过，五条 No-Go 红线未复现；终态摘要耗时与并发段碎片化为确定性桩实测（非真实 LLM）：连续 3 次 run
  每段 1 行、共 3 段；并发 2 run 先终态封 1 段含 2 行、后终态 `no_open_segment`，晚到回写由下一次登记段覆盖；
  具体数值见 m11-gate.md M11.7 段。未验证：真实 provider 下终态摘要耗时分布、高并发 cron 的段碎片化程度、
  TUI / Web 会话列表对新增归属会话行的展示效果（与 §10 一致）。
