# development-plan B.1 依赖 DAG（无环）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[B](README.md) ｜ 下一节：[B.2](weekly.md)

### B.1 依赖 DAG（无环）

```text
M0: WP1 → WP2 → {WP3, WP4} → WP5 → {WP6, WP7} → WP8
M1: WP1 → WP2 → WP3 → {WP4, WP5} → WP6
    WP1 → {WP7, WP9}        （凭据/HTTP 与渠道并行）
    WP2+WP7 → WP8            （热更新依赖监督体+keyring）
M2: WP1 → WP2 → {WP3, WP5} → {WP4, WP6}
M3: WP1 → {WP2, WP3} ； WP1 → WP4 → WP5 → WP6（WP5 另依赖 M2-WP2/M1-WP9；WP6 另依赖 M1-WP8）
    追加（2026-11-26，Telegram 补位由 M8 迁入）：WP7 → WP8
M4: WP0-1 → WP0-2 → WP1-1 → WP1-2 → WP1-3 → WP1-4 → WP1-5
    M4.2: WP2-1 → {WP2-2, WP2-4}；WP2-2 → WP2-3
    M4.3: WP3-1 → {WP3-2, WP3-3}
    M4.4: WP4-1 → {WP4-2, WP4-3}；{WP4-2, WP4-3} → WP4-4
    （期门禁为边界：M4.0→M4.1→M4.2→M4.3→M4.4 串行）
M5: WP0-1 → WP0-2 → WP1-1 → WP1-2 → WP1-3 → WP1-4
    M5.0-WP3（#274 路径包）独立；M5.5: WP1 → WP2 → WP3 → WP4 → M5.4-WP1 tag
    M5.4-WP1 依赖 WP3-4 + M5.0-WP3 + M5.5-WP4
    M5.2: {WP1-3, WP1-4} → WP2-1 → {WP2-3, WP2-4}；{WP2-1, WP2-3} → WP2-2
    M5.3: WP2-1 → WP3-1 → WP3-2；{WP1-3, WP1-4} → WP3-3；WP3-1~WP3-3 → WP3-4
    （期门禁为边界：M5.0→M5.1→M5.2→M5.3→M5.4 串行）
M6: WP0-1 → WP1-1 → WP1-2
    M6.2: 三 provider 各自 WP1-2 → {WP2-1, WP2-2, WP2-3}（彼此无依赖）
    M6.3: {WP2-1, WP2-2, WP2-3} → WP3-1 → WP3-2 → WP4-1
    M6.5: WP1 → {WP2, WP3, WP4}；{WP2, WP4} → WP5 → WP6；{WP5, WP6} → WP7 → WP4-1
    M6.6: WP1 → WP2 → WP3 → WP4 → {WP5, WP6, WP7} → M6.4-WP1
    M6.7: WP1 → WP3；{WP2, WP3, M6.5-WP5} → WP4
    （期门禁为边界：M6.0→M6.1→M6.2→M6.3→M6.4 串行；M6.5/M6.6 不替代各自依赖）
M7: WP0-1 → WP1-1 → WP1-2 → WP2-1
M8: WP0-1 → WP1-1 → {WP1-2, WP1-4, WP1-5}；WP1-2 → WP1-3；{WP1-2, WP1-4, WP1-5} → WP2-1 → WP2-2
```

自查：全部边单向、无回边、无跨期回依赖（M2–M8 包仅依赖本期或前期包），**无环**；M4 期边界串行、期内依赖详 A 节 M4 各包「依赖」字段；M5–M8 期内依赖详各 WBS 文件的「依赖」字段。

2026-11-26 追加边口径（与 GitHub 原生 blocked_by 逐条核对）：

- M3 追加包：`WP7 → WP8`（#140 → #142）。
- M8 抽象层与装配链：`M8.0-WP1 → M8.1-WP1 → {M8.1-WP2, M8.1-WP4, M8.1-WP5}`（#139 → #235 → #232 / #234 / #141）；`M8.1-WP2 → M8.1-WP3`（#232 → #233）。
- M8 管理面：`{M8.1-WP2, M8.1-WP4, M8.1-WP5} → M8.2-WP1`（#232/#234/#141 → #143）。
- M8 发布面：`{M8.2-WP1, M8.1-WP3, M8.1-WP6, M8.1-WP7} → M8.2-WP2`（#143 + #233 + #239 + #240 → #144）。
  发布包须待企微 AIBot 与 email 两包的期级验收项都跑通，否则 v0.6.0 会在验收项缺席时完成发布准备。
- M8 email 两包：#239 / #240 自身无前置，且不入 M8.2-WP1 前序（管理面不涉及 email）。

2026-12-02 追加 M6.7（#403）：四包只做接线，不新增表或状态值，但需补一处既有缺口。

- 缺口：分身在 `Executor#run` 只写 `tasks` 与 transcripts，不写 `sessions` 行，归档 `UPDATE` 与回填会命中 0 行。
- 修法：WP1 在成员登记处调 `Lifecycle#touch(session_key, parent_agent_id, "fork_child", fork_id)`（该方法是 `sessions` 唯一写入点，[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:67]）。
- 边：#410 → #412；{#411, #412, #268} → #413。
- 界面：WP4 在 #268（M6.5-WP5 TUI 会话列表）之上追加三分区，不新建界面。
- 发版：v0.4.0 tag 由 M6-W11 移入 M6-W14（独立发版块），排在 M6.7 验收与 M6-W10–W13 溢出承接之后。

详见 [m6-fork-join-lifecycle.md](../wbs/m6-fork-join-lifecycle.md)。

2026-11-30 追加 M6.6（#349）：WP1 仅依赖 M5.1-WP1 #65 的迁移器；WP1→WP2→WP3→WP4；WP5/WP6/WP7 共同依赖 WP4，三者可并行，但全部进入 M6.4-WP1 #86 的发版前置。详见 [m6-runtime-benchmark.md](../wbs/m6-runtime-benchmark.md)。

M8 的企微/飞书/Slack 包只依赖本期 WP1，不引入跨期回依赖。[推演]

**跨期长边（唯一三条，均为前置期已完成件）**：M5.0-WP2「design.md §14 追加 M5–M7 行」依赖 M4.0-WP2（#40）先合入同一 §14 区域——若不串行，两次改同表必冲突；M5.2-WP2 依赖调度轨 E.1#8；M7.0-WP1 依赖 M6 门禁。三条边方向均为「后指向先」，不构成环。[推演]

**口径注（S1 修正）**：B.1 图为**排期顺序口径**（表达可并行块与开工次序）；**硬依赖以各 WP「依赖」字段为准**——图与字段存在三处边宽严不一（M0-WP3 图列 WP2 后序而字段仅依赖 WP1；M0-WP5 图含 WP4 前序而字段为 WP2+WP3；M1-WP8 图未画 WP1 直连而字段含 WP1），均为「图严于字段」方向的排期保守，不构成环，**冲突时以字段口径为权威**。[推演]
