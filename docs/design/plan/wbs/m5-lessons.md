# development-plan M5.5 · Lesson 经验档案与规则固化（4–6 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M5](m5-commitments.md) ｜ 下一节：[M6](m6-calendar-mirror.md)
> 契约：[lesson-experience-archive.md](../../proposals/lesson-experience-archive.md)；Proposal [#366](https://github.com/ShiningRay/sebas/issues/366)。
> 定位：M5 追加的流程与文档治理轨。只建人工可执行的 Lesson 流程，不做自动复盘、自动计数或门禁。

## M5.5-WP1 Lesson 标签、模板与人工试点（1 pd）

- 目标：让 `lesson` 与三个状态标签、正文模板真正可建卡，且不会被 `claim` 认领。
- 范围：创建 `lesson`、`lesson:codified`、`lesson:revised`、`lesson:retired` 标签（脚本化、幂等）；新增 Lesson issue 表单（字段对齐契约 §3–§4）；用 `kind:manual` 建至少一条真实试点 Lesson 并回读验证选卡排除。
- 交付物：标签脚本更新 + issue 模板 + 一条试点 Lesson + 排除证据。
- 依赖：无。
- 验收：`claim` 对试点 Lesson 返回拒绝（kind=manual 路径），`plan` 不列其为候选；标签重复执行幂等；模板必填字段与契约一致。
- 风险：若创建原生 `Lesson` 类型需网页操作，不纳入本包；不得假装 API 已支持。

## M5.5-WP2 docs 落点清单与 LESSONS 只读索引（1–2 pd）

- 目标：让规则有明确归宿，索引只做检索，不承载有效规则。
- 范围：`docs/design/process/lessons.md` 定义四类落点（process 文档 / AGENTS.md / CONTRIBUTING.md / 机器检查）与选择判据；`LESSONS.md` 只读索引（标题、状态、规则链接、最近更新）；索引生成或校验脚本（可选，单文件内完成）；明确不回写设计正文。
- 交付物：落点清单、索引、校验脚本（如需）、文档索引登记。
- 依赖：WP1。
- 验收：任一 `lesson:codified` 条目必须有可解析的规则链接；索引不复制规则正文；`docs-check` 与 `verify docs` 通过。
- 风险：索引易退化为第二份状态源——索引状态仅从标签派生，不手工双写。

## M5.5-WP3 独立案例判例模板与评审口径（1 pd）

- 目标：把 Q3 的独立性判据变成可引用的判例，避免点赞式计数。
- 范围：判例模板（环境 / 路径 / 失效条件三选一，附证据要求）；反例成立时的缩小范围与撤销流程；晋升检查清单（含 Q5 四类严重例外与 B 兜底）；Scribe/Triager/Maintainer 的分工接线。
- 交付物：`docs/design/process/lessons.md` 判例与清单章节 + 角色文档链接（不重写角色正文）。
- 依赖：WP2。
- 验收：模板三类差异各有正例与反例；晋升清单覆盖三种触发条件与「支持数不能压过有效反例」；角色文档仅加指针且无死链。
- 风险：流程写重会重演 Evidence 复杂度——只做清单与模板，不引入状态机。

## M5.5-WP4 规则 PR 回写示例与端到端演练（1–2 pd）

- 目标：用一条真实 Lesson 走完「案例 → 反例 → 规则 PR → 状态标签」全链，证明流程不是纸面设计。
- 范围：选一条已有真实教训（例如 `verify merge` 对 Proposal 的 closing/completed 误报，或 `accept-proposal` 超时回读纪律）建 Lesson；提最小规则 PR 落到现有落点；合并后打 `lesson:codified` 并更新索引。
- 交付物：Lesson issue、规则 PR、索引更新与回读证据。
- 依赖：WP3。
- 验收：规则 PR 有案例与验证链接；合并后索引指向真实 main 行文；Lesson 保持 open 作档案；若选 `verify merge` 工具缺陷，则规则 PR 不伪装替代工具修复，Bug 另卡。
- 风险：示例若被选成工具缺陷，容易把 Lesson 当修复替代——验收明确要求分开。

## 完成与发版边界

- 四包全部进入 v0.3.0 完成边界；不改变 M5 原有代码范围。
- 不引入自动复盘、自动计数、完成硬门禁或夜间任务。
- 与 #313/#315 的关系：复用其「复盘证据不进门禁」与 kind 单源结论；本轨不改选卡代码。
- 若试点证明 `kind:lesson` 必要，另开 Proposal 增量，不在本轨偷偷改 `selection.rb` / `cli.rb` / `model.rb`。
