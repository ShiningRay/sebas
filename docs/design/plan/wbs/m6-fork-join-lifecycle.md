# development-plan M6.7 · 分身生命周期归档与只读界面（2.5–5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ [M6 主分册](m6-calendar-mirror.md) ｜ [M6.6 基准](m6-runtime-benchmark.md)
> 契约：[fork-join-lifecycle.md](../../proposals/fork-join-lifecycle.md)；Proposal [#403](https://github.com/ShiningRay/sebas/issues/403)。
> 期子卡：[#409](https://github.com/ShiningRay/sebas/issues/409)。2026-12-02 Maintainer 裁决 accepted-design 并排期 M6，Q1–Q4 全取 A 案；同日 review 追加 WP1 的「分身会话行写入点」，WP1 估时由 0.75–1.5 上调为 1–2 pd。

## 定位

Join 完成即归档：分身的存在价值只在一次 Join，归档历史可查但不可继续对话。四包不新增表、状态值或命令——复用 #55 的 `archived?` / `archive` / `gc_archived` 与 `Lifecycle#touch`、#44 的 `write_join_report` 事务、#51 的自动 join.report。

**必须补的现状缺口**：分身在 `Executor#run` 只写 `tasks` 与 transcripts，**不写 `sessions` 行**（[来源: 仓库:src/orchestration/fork/executor.cr:114-121]）；`sessions` 的唯一写入点是 `Lifecycle::Store#touch`（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:67]），现有调用方一律传 `"user"`。缺这一行，WP1 的归档 `UPDATE` 与回填都命中 0 行，验收会在空集上通过。

## M6.7-WP1 分身会话行写入点 + 同事务归档 + 存量回填（1–2 pd）

- 范围（三段，按依赖顺序）：
  1. **写入点**：`Executor#run` 成员登记处（`create_task` 之后、首个成员 fiber 启动前）对每个声明成员调
     `touch(session_key, parent_agent_id, "fork_child", fork_id)`；`fork_id` 与 `expectations.fork_id` 同值。
     `Executor` 构造新增带默认值的可空 `lifecycle : Lifecycle::Store?`（nil 跳过并记 warn，既有 spec 不变）；
     三个生产构造点（`src/tools/fork_tool.cr`、`src/platform/cli/gateway_dispatch.cr`、`src/orchestration/engine.cr`）
     补齐注入链路，实例由 `gateway.cr` 装配处的 `@lifecycle_store` 提供。写入失败不阻断 fork（记 warn，与 gateway 侧 touch 口径一致）。
  2. **归档**：`Store#write_join_report` 事务内先按成员会话键补行（`INSERT ... ON CONFLICT(session_key) DO NOTHING`，`status='archived'`），再追加
     `UPDATE sessions SET status='archived' WHERE fork_id=? AND kind='fork_child' AND status!='archived'`——补行使 `touch` 失败或 `lifecycle` 为 nil 的分身也能被归档，不再命中零行；
     不调用 `Lifecycle#archive`（避免 `session.end` hook 与 compaction）；存储终态 `settled`（含 `result=failed`）/ `expired` / `cancelled` 全覆盖；
     确认或补建 `fork_id` 索引。
  3. **存量回填**：先补行（`tasks.kind='fork_child'` 而在 `sessions` 无对应行的成员任务，按写入点补 `touch`），再补归档——只归档**已提交 Join 报告**的 fork，判据为 `memos` 存在键 `join:<fork_id>:written`（报告行与 memo 同事务，有 memo 即报告已落地）。两段均幂等。
- 交付物：写入点接线 + 归档语句 + 索引变更（如有）+ 回填 + spec。
- 依赖：无代码级前置（#44/#51/#55 均已 completed）。
- 验收：
  - 不变式：存在 `tasks.kind='fork_child'` 成员任务 ⇒ 存在对应 `sessions` 行（`kind='fork_child'`、`fork_id` 一致）；spec 直接断言；
  - 归档与 join.report 行同事务原子可见；中途失败整体回滚；`Duplicate` 早退不重复写；
  - 回填计数（前后各记一次，写入证据）：`C1 = COUNT(*) FROM tasks WHERE kind='fork_child'`；
    `C2 = COUNT(*) FROM sessions WHERE kind='fork_child'`；`C3` = 「已提交 Join 报告（`memos` 含 `join:<fork_id>:written`）且仍非 archived 的 fork 会话数」（含 `active` 与 `dormant`）。
    判据 `C2_after = C1`、`C3_after = 0`、`C2_after >= C2_before`。
- 风险：`max_pool_size=1` 池死锁——归档必须是同一方法体里的一句 SQL，不能改写成通用 transaction 块；`Executor` 拆分注入须保 nil 路径不改变既有 spec 行为。
- 卡：[#410](https://github.com/ShiningRay/sebas/issues/410)

## M6.7-WP2 sessions.list 过滤 + sessions.read 归档回放（0.5–1 pd）

- 范围：
  - `sessions.list` 增 `status` / `kind` 过滤，两者接受逗号分隔列表或 JSON 数组，`*` 表示不限，`!<value>` 表示排除；
    **默认 `status=["active","dormant"]`、`kind` 不限**（Q4=A，变更现状）；非法元素 `error_response` 拒绝；
  - `sessions.read` 在 `archived_path` 非空时读 JSON 全量回放，**按数组原序**（不按 `created_at` 重排，归档文件无 transcript id），
    **不带 cursor**（Q3=A），档案缺失/损坏返回显式错误，路径复用 `resolve_archive_dir` 的 CWE-22/59 校验。
- 交付物：过滤参数 + 归档回放 + spec。
- 依赖：与 WP1 无代码依赖，但同改 `src/platform/store/`，并行会撞 scope 预算。
- 验收：缺省不含 archived；`status=archived` 只返归档；`kind=!fork_child` 排除分身；`status=active,dormant&kind=!fork_child` 返回主区集合；
  GC 后回放保序且不含 cursor；缺失文件显式报错；越界路径被拒。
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

- 范围：左栏三分区（Active / Fork〔running + dormant 两组〕/ Archived 默认折叠 `Ctrl-A`）；归档主区只读（横幅 + 禁用输入 + 命令全拒）；
  Fork 区两类分身均禁输入、`Ctrl-P` 跳父会话；dormant 分身可见且横幅标 `[FORK·DORMANT]`（不标 active / archived）；
  普通 dormant 会话可输入（`touch` 刷新活跃时间但不改 `status`）；收到 `session.archived` 立即重排分区；手动验收落 `m6-gate.md`。
- 交付物：三分区与只读模式 + spec + 手动验收证据。
- 依赖：WP2（#411）、WP3（#412）、M6.5-WP5（#268）——三分区是在既有左栏上追加，不新建界面。
- 验收：三分区可见且 Archived 折叠计数正确；归档三项只读要素齐备；Fork 区 dormant 组可见且只读；普通 dormant 可发送且行为与 `touch` 现状一致（不翻回 active）；
  Join 完成瞬间分区迁移且选中态转只读。
- 风险：用户正在输入时归档到达——保留已输入内容但不允许发送，横幅提示。
- 卡：[#413](https://github.com/ShiningRay/sebas/issues/413)

## 依赖链与排期口径

```text
#410 → #412
{#411, #412, #268} → #413
```

- 四包均随 v0.4.0；不提前开工、不压缩 M6.0–M6.6 既有块；v0.4.0 tag 排在本期验收之后，落 M6-W14 独立发版块。
- 期门禁：调度四条 + `ruby tools/check_docs.rb` FAIL=0；WP4 另需端到端手动验收证据。
- 周块安排：M6-W12（WP1、WP2，自然工作量 1.5–3 pd）与 M6-W13（WP3、WP4，自然工作量 1–2 pd），两块各承接上块溢出后按 5 pd 容量顺延；tag 单独占 M6-W14。实际顺延由 B.2 整体重排时确定。
