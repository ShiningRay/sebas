# development-plan M11.7 · compaction 触发补全：无人值守 run 终态即封口（3.5–6.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M11 全渠道外部对话](m11-external-conversations.md) ｜ [M11.4 回执通道](m11-workflow-report-channel.md)
> ｜ [M11.6 动态压缩](m11-compaction-token-trigger.md)
> 契约：[compaction-run-terminal-seal.md](../../proposals/compaction-run-terminal-seal.md)；
> Proposal [#985](https://github.com/ShiningRay/sebas/issues/985) 已 accepted-design 并排入 M11。
> 期子卡 992。
> 2026-12-24 按 [work-package-bundling.md](../../process/work-package-bundling.md) §7 收拢未开工小卡：
> 原 WP2+WP3 并入 #1213 任务包，原 WP4+WP5 并入 #1214 任务包；旧卡 #994–#997 not planned 关闭。
> 实现进度（2026-12-24）：WP1 #993（PR #1175）与 WP2 任务包 #1213（PR #1218）已合入；WP4 任务包 #1214
> （PR #1221）完成契约与文档回写、隔离实例 E1–E18 验收（证据见 [m11-gate.md](../../review/m11-gate.md) M11.7 段）；
> 三卡合计 3.5–6.5 pd 不变。

## 1. 范围与裁决

M11.7 补上无人值守 run 的封口触发：cron / webhook / event / account 触发的 run 没有人回到归属会话
说话，也没有人发 `/new`；归属会话没有 sessions 行，闲置扫描看不到，话题边界对不上任务边界。
本子期让归属会话在每次 run 终态（done / failed / stopped）后立即封口当前 open 段。
Maintainer 2026-12-20 在研判评论勾选 Q1–Q4 并指令「通过 #985 排 M11」。

- 触发粒度（Q1=A）：四条无人值守路径缺省生效，workflow 可显式关闭；对话发起的 run 不封对话会话
  （契约 §4.1、§4.6）。
- 小段口径（Q2=A）：低于 `min_tokens` 的段无摘要直接封口，原文经 `session.topic_read` 取回
  （契约 §4.4）。
- 终态口径与落地顺序（Q3=A）：先落方把 Engine 终态汇合点抽成单一出口，后来者挂上去；封口按单个
  run 终态，重放 run 各自封口（契约 §4.3）。
- 登记副作用（Q4=A）：接受 run 起始登记，归属会话稳定出现在 `sessions.list`（契约 §4.2）。

因代码事实或排期事实修正、补入四处（勾选项的结论不变，契约 §8）：封口用的会话键取本次执行的
`ctx_session` 内存值；#951 的 token 触发管不到归属会话的晚到回写；无摘要段占前缀名额，空段不封；
终态单一出口与共用封口过程由 #965、#981 先行交付。

非目标：每次运行独立会话并归档；插件在 `task.end` 上封口；归档归属会话与改 `fork_child`；token
阈值触发与 turn 边界封口（M11.6）；按恢复谱系收口；新增账本事件、hook 事件与管理面命令；在
归属会话里跑 agent turn。

边界：

- 关闭开关的键名与缺省、适用判定的内部会话条件、agent 级 compaction `enabled=false` 时不登记不
  封口、空段不封、出口内同步调用，均由 Scribe 按研判展开（契约 §8），属落地细化而非新增裁决。
  如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- 只封段，不归档：封口走既有 `seal_topic_segment` 原子锚点，摘要只落段行。
- 现有 M11-WP1–WP7（#923）、M11.2 六包（#161）、M11.3 七包（#949）、M11.4 五包（#948）、M11.5
  六包（#950）与 M11.6 五包（#951）名称、卡不动，M11 标题不改。M11.7 的 Automation order 取
  `[11, 7, n]`，排在 `[11, 0, n]` 至 `[11, 6, n]` 之后；不改变当前 active 主线。
- M11.7 三卡因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #965（M11.4-WP2 Engine 终态回执） | M11.7-WP2 开工前 | 原生 `blocked_by`；终态单一出口由该包抽出，封口是第二个挂接方；出口未带 `ctx_session` 时由 WP2 子项 B 补齐 |
| #981（M11.6-WP2 turn 边界触发与封口） | M11.7-WP2 开工前 | 原生 `blocked_by`；共用封口过程由该包抽出，WP2 子项 B 增「小段阈值」入参并作第四个调用方 |
| `IdleSealer`（#540）、`/new` 封段（#541 / #542）与 `LLMCompactor`（#424） | 已交付 | 封口原语与压缩器原样复用，不建边 |
| 归属会话派生（#737 / #739）与 hook 准入贯通（#738） | 已交付 | run 起始登记的落点，不建边 |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| 外部依赖 | 无 | 验收用隔离实例、临时目录、脚本化写入与确定性压缩器桩 |

#965 与 #981 均未开工。两包若调整终态出口或封口入口的形状，WP2 子项 B 的接入点随之更新。cron 触发器在
运行中的 gateway 不 fire（#952，M10 内）：M11 成为 active 主线前 M10 须清零，本子期开工时该修复
已落地；在此之前端到端验收用直接调 `Engine#start` 的隔离实例替代（[risks.md](../risks.md) E.1-25）。

## 3. 工作包

### M11.7-WP1 关闭开关与适用判定：workflow 级 `compaction.seal_on_run_end`、内部会话判定与纯函数（0.5–1 pd，993）

- 目标：单个 workflow 可显式关闭；「是否封口」只有一处判定。
- 范围：`DSL::Parser` 增顶层可选块 `compaction`（键闭集 `seal_on_run_end`，布尔，缺省 true），
  类型校验同 `parse_recovery`、键闭集校验同 M11.4 的 `report` 块，错误定位
  `workflow.<id>.compaction.<字段>`；`Workflow` 记录增 `compaction` 字段；适用判定纯函数（输入
  workflow、`ctx_session`、compaction 配置快照；四条件见契约 §4.1——未关闭、agent 级 compaction
  `enabled`、触发类型属无人值守闭集、`ctx_session` 为内部归属会话或 hook 会话键）；写命令
  （`WorkflowWriter`）与热更新路径同口径生效。
- 交付物：DSL 解析与校验、`Workflow` 字段、适用判定、spec。
- 依赖：无本期前置。
- 验收：契约 §6 的 E11（关闭与非法值）、E12、E13（判定侧）。

### M11.7-WP2 任务包：run 起始登记与终态封口（1.5–3 pd，#1213）

- 子项 A（原 #994）：归属会话登记与 hook 准入 agent 口径。
  - 目标：run 到达终态时一定有 sessions 行与 open 段；hook 会话的压缩配置与 provider 指向同一个 agent。
  - 范围：`Engine#start` / `#replay` 在 run 行创建后、`Engine#resume_interrupted` 在续跑段开头，对本次
    执行的 `ctx_session` 调 `Lifecycle::Store#touch(session_key, agent_id, "user")`，`agent_id` 取
    workflow 的 agent（缺省 main）；受 WP1 的适用判定管，重复投递不登记，`lifecycle` 未装配不登记，
    失败只记 warn；`run_sync` 不登记；`handle_hook_submission` 的登记改按 `workflow.agent` 取 agent，
    不再写死 `"main"`。
  - 交付物：三处登记、hook 准入 agent 修正、spec。
  - 验收：契约 §6 的 E9、E10、E11（登记侧）、E12、E13（登记侧）。
- 子项 B（原 #995）：run 终态封口。
  - 目标：无人值守 run 的归属会话在 run 终态后立即封口；失败不改变 run 终态、账本与回执。
  - 范围：挂接 #965 抽出的 Engine 终态单一出口（第二个挂接方，排在回执评估之后；出口缺
    `ctx_session` 时补齐透传，取内存值不回读 run 行）；共用封口过程增「小段阈值」入参，既有三路
    传空、run 终态传该 agent 的 `min_tokens`；五步见契约 §4.4——无 open 段返回、空段跳过、低于阈值
    无摘要直接封口、否则出摘要后按快照锚点封口；粒度为单个 run，重放 run 各自封口；适用判定、
    压缩器、存储层任一步抛错只记 warn、段保持 open、不重试；gateway 经 `gateway_hooks` 的 `wire_*`
    模块注入回调，nil = 不接；每次评估记一条日志（run id、会话键、结果、段 id）。
  - 交付物：终态挂接、封口入口入参、gateway 装配、spec。
  - 验收：契约 §6 的 E1–E8、E13–E17；故障注入：压缩器失败、锚点竞态（并发 run）、登记缺失时的终态。
- 依赖：#993（M11.7-WP1）、#965（M11.4-WP2）、#981（M11.6-WP2）。子项 A 以 WP1 为闸，子项 B 以
  子项 A 与 #965、#981 为前置；子项间依赖内化，不单列原生边。
- 估时：1.5–3 pd（子项 A 0.5–1 + 子项 B 1–2）。
- Automation scope：`src/sessions/compaction/`、`src/orchestration/`、`src/platform/cli/`、
  `spec/sessions/`、`spec/orchestration/`、`spec/platform/cli/`、`docs/`。

### M11.7-WP4 任务包：契约与文档回写、独立验收（1.5–2.5 pd，#1214）

- 子项 A（原 #996）：契约与文档回写。
  - 目标：run 终态封口落进 spec；实现偏差回写契约；三份既有契约的引用与现状一致。
  - 范围：`spec/06-session-memory.md` §6.1.1 补「无人值守 run 终态封口」段；`spec/07-orchestration.md`
    §7.6 字段表与执行身份段；`spec/13-module-layout.md` 落位；`topic-segment-compaction.md` §2.2
    生命周期图补 run 终态触发一条（不改既有定稿值）；`workflow-report-channel.md` §4.3 与
    `compaction-token-trigger.md` §4.3 的衔接句；契约实现偏差回写；`docs/design/README.md` 状态；
    CHANGELOG 条目（含「默认开启、如何关闭、归属会话将出现在 sessions.list」的提示）。
  - 交付物：spec 回写、衔接句、CHANGELOG。
  - 验收：契约 §6 的 E18；`check_docs` FAIL=0；verify docs 与 anchors 通过。
- 子项 B（原 #997）：独立验收 E1–E18。
  - 目标：对 M11.7 全链做独立验收，证据并入 `m11-gate.md`。
  - 范围：隔离实例按契约 §6 复跑 E1–E18（临时目录、脚本化写入、确定性压缩器桩或 `FakeProvider`；
    cron 链路直接调 `Engine#start`，webhook 链路经 `POST /hooks/<name>`）；故障注入（压缩器失败、
    锚点竞态、终态前登记失败）；对照组回归（闲置封口、`/new`、归档封口、恢复续跑、`runs.replay`、
    `session.read` / `session.topics` / `session.topic_read`、`sessions.list` / `sessions.read`）；记录
    终态摘要耗时与并发段碎片化；标准四条与两平台 CI；`check_docs` FAIL=0；回写 `spec/14-roadmap.md`
    与 `docs/design/plan/`；未验证项清单。
  - 交付物：验收记录、`m11-gate.md` 的 M11.7 段、未验证项清单、发布检查清单。
  - 验收：契约 §6 每条有证据或明确标注「未验证」；任一「对话会话被封口」「封口失败改变 run 终态、
    账本或回执」「无写入的 run 留下空段」「关闭开关后仍登记或封口」「workflow.agent 非 main 的 hook
    会话压缩配置与 provider 指向不同 agent」复现判 No-Go；五条 No-Go 红线逐一结论。
- 依赖：#1213（M11.7-WP2 任务包）。子项 A 以 run 终态封口落地为前置，子项 B 以子项 A 为前置；
  子项间依赖内化，不单列原生边。
- 估时：1.5–2.5 pd（子项 A 0.5–1 + 子项 B 1–1.5）。
- Automation scope：`spec/`、`docs/`、`CHANGELOG.md`。

## 4. DAG 与开工三闸

```text
#993（WP1）→ #1213（WP2 任务包）→ #1214（WP4 任务包，v0.9.0 发版）
跨子期边：#965（M11.4-WP2）→ #1213（WP2 子项 B）；#981（M11.6-WP2）→ #1213（WP2 子项 B）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 三卡均挂期子卡 992，期子卡挂 Proposal #985；父卡只聚合，不能替代依赖边。
- 跨子期边指向同 milestone 的先行子期，方向后指向前，不构成回依赖；#965 与 #981 未清零前 WP2
  子项 B（及其后继）不可认领。WP1 与 WP2 子项 A 不受跨子期边约束。
- WP1 与 WP2 同改 `src/orchestration/`，WP2 子项 B 与 WP1 同改 `src/platform/cli/`，按依赖串行认领。
  M11.4-WP1（#964）与 WP1 同改 `dsl.cr` 的 `Workflow` 记录，M11.4-WP2（#965）与 WP2 同改
  `engine.cr`，按 order 串行、不并行改同一批文件。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 三卡验收逐项进入 `m11-gate.md` 的 M11.7 段（独立验收由 WP4 任务包子项 B 承担），契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「对话会话被封口」「封口失败改变 run 终态、账本或回执」「无写入的 run 留下空段」「关闭开关
  后仍登记或封口」「workflow.agent 非 main 的 hook 会话压缩配置与 provider 指向不同 agent」复现
  判 No-Go。
- 终态摘要耗时与并发段碎片化只按实测记录说话；未实测项进入 §15 风险与 release notes。
- v0.9.0 使用 manual minor；M11 清零（含 M11.7 三卡）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **空段不封与无摘要段**：段数少于 run 数；只有一行 join.report 的段无摘要，前缀里显示
  「（摘要未生成）」并占最近 N 段的名额之一（契约 §8 评审要点 1、2）。
- **归属会话进入闲置扫描与会话列表**：登记之后，cron 归属会话按既有规则被闲置封口，并以 `kind`
  user 出现在 `sessions.list`（契约 §8 评审要点 4、5）。
- **摘要调用同步占 run fiber 的收尾时间**：终态、账本与回执已先落定，以 E15 锁定失败不影响终态。
- **与 M11.4 / M11.6 同改终态出口与封口路径**：以 #965、#981 跨子期边串行，不并行改同一批文件。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些
  scope 时 `claim` 报重叠，属并行限制而非元数据错误。
