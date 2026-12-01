# development-plan M6.7 · 分身生命周期归档与只读界面（2.25–4.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ [M6 主分册](m6-calendar-mirror.md) ｜ [M6.6 基准](m6-runtime-benchmark.md)
> 契约：[fork-join-lifecycle.md](../../proposals/fork-join-lifecycle.md)；Proposal [#403](https://github.com/ShiningRay/sebas/issues/403)。
> 期子卡：[#409](https://github.com/ShiningRay/sebas/issues/409)。2026-12-02 Maintainer 裁决 accepted-design 并排期 M6，Q1–Q4 全取 A 案。

## 定位

Join 完成即归档：分身的存在价值只在一次 Join，归档历史可查但不可继续对话。四包只做接线，不新增数据层机制——复用 #55 的 `archived?` / `archive` / `gc_archived`、#44 的 `write_join_report` 事务、#51 的自动 join.report。

## M6.7-WP1 write_join_report 同事务归档 + 存量回填（0.75–1.5 pd）

- 范围：`Store#write_join_report` 事务内追加 `UPDATE sessions SET status='archived' WHERE fork_id=? AND kind='fork_child' AND status!='archived'`；不调用 `Lifecycle#archive`（避免 `session.end` hook 与 compaction）；三终态均归档；确认或补建 `fork_id` 索引；一次性回填已完成 Join 的存量 fork 会话。
- 交付物：归档语句 + 索引变更（如有）+ 回填 + spec。
- 依赖：无代码级前置（#44/#51/#55 均已 completed）。
- 验收：归档与 join.report 行同事务原子可见；中途失败整体回滚；`Duplicate` 早退不重复写；回填后无「已完成 Join 且仍 active」的 fork 会话。
- 风险：`max_pool_size=1` 池死锁——归档必须是同一方法体里的一句 SQL，不能改写成通用 transaction 块。
- 卡：[#410](https://github.com/ShiningRay/sebas/issues/410)

## M6.7-WP2 sessions.list 过滤 + sessions.read 归档回放（0.5–1 pd）

- 范围：`sessions.list` 增 `status` / `kind` 过滤，**默认只返回 active + dormant**（Q4=A，变更现状）；`sessions.read` 在 `archived_path` 非空时读 JSON 全量回放，**不带 cursor**（Q3=A），档案缺失/损坏返回显式错误，路径复用 `resolve_archive_dir` 的 CWE-22/59 校验。
- 交付物：过滤参数 + 归档回放 + spec。
- 依赖：与 WP1 无代码依赖，但同改 `src/platform/store/`，并行会撞 scope 预算。
- 验收：缺省不含 archived；`status=archived` 只返归档；GC 后回放顺序正确且不含 cursor；缺失文件显式报错；越界路径被拒。
- 风险：默认值变更影响既有调用方——PR 必须写明行为变更并补迁移说明。
- 卡：[#411](https://github.com/ShiningRay/sebas/issues/411)

## M6.7-WP3 session.archived 事件（0.25–0.5 pd）

- 范围：新增 `event.session.archived`，载荷 `{session_key, kind, fork_id, archived_path, reason}`；触发点为 Join 事务提交后与 `archive` 出口；**不在持锁路径 publish**；GC 完成后再发一次带 `archived_path` 的事件。
- 交付物：事件发布点 + spec。
- 依赖：WP1（#410）——归档写点在本卡接线。
- 验收：事件字段与 sessions 表一致；持锁路径无 publish；人工归档与 dormant 过期均发事件；GC 后二次事件。
- 风险：事件双发（归档 + GC）需靠 `archived_path` 区分，消费端必须幂等。
- 卡：[#412](https://github.com/ShiningRay/sebas/issues/412)

## M6.7-WP4 TUI 三分区呈现 + 只读模式 + 端到端验收（0.75–1.5 pd）

- 范围：左栏三分区（Active / Fork running / Archived 默认折叠 `Ctrl-A`）；归档主区只读（横幅 + 禁用输入 + 命令全拒）；dormant 可输入；Fork running 禁输入、`Ctrl-P` 跳父会话；收到 `session.archived` 立即重排分区；手动验收落 `m6-gate.md`。
- 交付物：三分区与只读模式 + spec + 手动验收证据。
- 依赖：WP2（#411）、WP3（#412）、M6.5-WP5（#268）——三分区是在既有左栏上追加，不新建界面。
- 验收：三分区可见且 Archived 折叠计数正确；归档三项只读要素齐备；dormant 可发送并翻回 active；Join 完成瞬间分区迁移且选中态转只读。
- 风险：用户正在输入时归档到达——保留已输入内容但不允许发送，横幅提示。
- 卡：[#413](https://github.com/ShiningRay/sebas/issues/413)

## 依赖链与排期口径

```text
#410 → #412
{#411, #412, #268} → #413
```

- 四包均随 v0.4.0；不提前开工、不压缩 M6.0–M6.6 既有块。
- 期门禁：调度四条 + `ruby tools/check_docs.rb` FAIL=0；WP4 另需端到端手动验收证据。
- 周块安排：M6-W12（WP1、WP2）+ M6-W13（WP3、WP4），4.5 pd 上限 ≤5 pd 容量；实际顺延由 B.2 整体重排时确定。
