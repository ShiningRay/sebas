# development-plan M6.6 · 运行性能基线（8–16 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ [M6 主分册](m6-calendar-mirror.md)
> 契约：[runtime-benchmark.md](../../proposals/runtime-benchmark.md)；Proposal [#349](https://github.com/ShiningRay/sebas/issues/349)。
> 定位：M6 新增独立运行基准轨。首批两条场景是 admission 突发与 FakeProvider 端到端（先突发后持续低频），后续包均计入 v0.4.0 完成边界。

## M6.6-WP1 结果契约、运行清单与环境元数据（1–2 pd）

- 范围：版本化 JSON schema、运行配置、生成器、摘要验证器、保留目录与示例；构建和机器元数据、污染状态、最近 5 轮逐事件样本保留约定。
- 交付物：schema/生成器/验证器、单元测试、使用文档、基线摘要目录。
- 依赖：M5.1-WP1 #65（迁移器可用）。
- 验收：合法与非法结构均有测试；commit、tree 状态、构建参数、工具链和环境字段缺失时验证失败；只校验结构与来源，不比较性能数值；不保存真实消息、凭据或完整进程命令行。
- 风险：示例数字被误当实测——示例只含类型占位，不带性能结论。

## M6.6-WP2 批次阶段时间与单调时钟采样（1–2 pd）

- 范围：追加 migration 为 `session_batches` 增加可空 `dispatched_at` / `settled_at`；Queued→Running 与 Running→Done/Failed 在既有 UPDATE/事务中顺带赋值；Running→Queued 清空二者；harness 单调时钟内存采样与 attempt 关联。
- 交付物：schema migration、Store/Scheduler 适配、采样 API、状态迁移与重试 spec。
- 依赖：WP1。
- 验收：无每事件额外 UPDATE；重试不留下 settled_at；恢复重派重写 dispatched_at；墙钟字段不用于精确差值；失败采样显式记录，不伪造零延迟。
- 风险：旧库迁移、陈旧回调和多次 attempt 覆盖——逐路径验证原子性与历史保留。

## M6.6-WP3 持久 admission 突发（1–2 pd）

- 范围：真实 Scheduler/Registry + SQLite；空 dispatch callback；固定消息大小、突发量、会话分布和容量；open-loop 注入、排空与对账。
- 交付物：可复现场景、原始样本、摘要 JSON、正确性断言。
- 依赖：WP2。
- 验收：相同配置可重跑；输出 admission 分位延迟、吞吐、per-session 拒绝、最深队列、drain time；同 event_id 重投不重复；拒绝不执行；结束时输入/批次/成员关系统计一致且无测试遗留 running 批次。
- 风险：测试 generator 自身成为瓶颈——单独报告生成与 admission 段，不混算。

## M6.6-WP4 FakeProvider 端到端突发与持续低频（2–3 pd）

- 范围：真实 Scheduler/Pool/执行体/Store + FakeProvider；零/固定延迟；先突发后持续低频；必要时扩展受控失败；环境采样与摘要。
- 交付物：两种负载场景、正确性对账、固定机器基线运行指南与首轮报告。
- 依赖：WP3。
- 验收：同会话保序、跨会话不串扰、Pool 全局并发上限可证；突发最终排空，持续低频输入/完成速率可分；记录 provider 配置、分位延迟、吞吐、RSS、队列与 SQLite 变化；失败档未实现时标未测，不能假称已支持。
- 风险：把固定 provider 延迟当平台性能——分段报告并保留零延迟对照。

## M6.6-WP5 崩溃恢复成本与正确性（1–2 pd）

- 范围：不同未完成批次/任务历史量下强杀重启；恢复扫描、重派与收敛；幂等副作用。
- 交付物：恢复场景、恢复耗时与正确性报告。
- 依赖：WP4。
- 验收：崩溃点与恢复边界可复现；未完成项可重派，已完成副作用不重复；无重复成员、游离批次或错误 settled_at；恢复成本与历史量关系可比较。
- 风险：把 at-least-once 重派误报为副作用重复——逐场景按幂等契约对账。

## M6.6-WP6 会话容量扫描（1–3 pd）

- 范围：1/10/50/100 会话独立分档，固定每会话消息分布；记录总到达率与执行并发；open-loop 扫描。
- 交付物：容量扩展曲线、拒绝/排队与资源报告。
- 依赖：WP4。
- 验收：每档隔离数据库、预热和最终对账；输入/完成速率、分位延迟、per-session 拒绝、Pool 等待、RSS、drain time 齐全；不将会话数写成并发执行数；不得由单档结果推断容量。
- 风险：共享磁盘或后台负载掩盖拐点——保留环境与污染标记，异常档重跑而非挑选最佳值。

## M6.6-WP7 fork/join 性能基线（1–2 pd）

- 范围：快照、成员派发、并发闸、expectations 判定与 JoinWriter 回写；固定 provider 与不同成员数。
- 交付物：fork/join 分段延迟与完整性报告。
- 依赖：WP4。
- 验收：成员任务/会话键/回写完整，重复 memo 不重复副作用；记录快照、成员执行、汇聚和回写分段；默认只读能力衰减不被 benchmark 绕过。
- 风险：只测成功路径——失败、部分完成与超时须列入场景或明确标未测。

## 完成与发版边界

- WP3+WP4 构成首批交付；WP5–WP7 是已排期的后续包，不是 backlog。
- M6.4-WP1 #86 新增 WP5–WP7 前置，v0.4.0 不得以“首批已完成”跳过三包。
- 本轨不要求日历/TUI/真实渠道/#26 作为代码前置；不改变 active M5，不豁免开工三闸。
- M6 增加 8–16 pd，采用 M6-W10/W11 两个追加相对块；既有周块顺序不压缩，容量溢出只能顺延。
- 工作包：#351 结果契约 → #352 测量点 → #353 admission 突发 → #354 端到端突发/低频；#355 恢复、#356 容量、#357 fork/join 共同依赖 #354；#86 依赖 #355–#357。
