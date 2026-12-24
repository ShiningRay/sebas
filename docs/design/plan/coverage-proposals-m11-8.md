# development-plan D. 提案 §→WP 映射分册：M11.8（D.1.38）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md)
> ｜ 所属：[D 覆盖矩阵](coverage.md) ｜ 前一分册：[D.1.37](coverage-proposals-m13.md) ｜ 下一节：[E](risks.md)
>
> 2026-12-23 把 M11.8 提案映射拆到本分册。小节号顺延 D.1.38；16 章 → WP 总表与开放问题仍在
> [coverage.md](coverage.md)。

### D.1.38 Agent 身份与运行环境注入提案 §→WP 映射（#1134，2026-12-23 accepted-design）

| [agent-identity-prompt.md](../proposals/agent-identity-prompt.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M11.8 全包；M11.8-WP3 复核非目标与裁决口径 |
| §4 身份事实与纯函数组装 / §5 配置与开关 | M11.8-WP1 任务包子项 A（#1215，原 #1148） |
| §6 turn 接线 / §7 fork 快照口径 / §8 身份问答硬规则 | M11.8-WP1 任务包子项 B（#1215，原 #1149） |
| §9 契约回写与文档 / §10 验收口径（E1–E10） | M11.8-WP1 任务包各自范围；M11.8-WP3（#1150）核验与 m11-gate |
| §11 工作包切片 / §12 风险与未验证 | 期子卡 #1147 与 M11.8-WP1 任务包（#1215）+ WP3（#1150）；WP3 回写实测段 |
