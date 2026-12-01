# Fork/Join 分身生命周期：Join 后自动归档 + 归档/休眠/分身会话的只读界面（Proposal）

> 状态：**已定稿**（2026-12-02 Maintainer 裁决 accepted-design，Q1–Q4 全 A 案；排期 M6.7，工作包 #410–#413）。
> 关联：[fork-join-semantics.md](fork-join-semantics.md)（Join 语义矩阵与终态）、[tui-conversational-console.md](tui-conversational-console.md)（TUI 信息架构）、[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)（弱化 Session + 影分身定位）、[spec/09-admin-protocol.md](../spec/09-admin-protocol.md)（管理面命令）。
> 本文职责：定义 fork 分身会话的**生命周期终点**——Join 完成即归档，以及归档/休眠/分身会话在 TUI 中的**只读呈现契约**。实施 WBS 待本文评审通过后追加。
> 证据范围：sessions 表结构与 `archived?`/`archive`/`gc_archived` 已实现（#55，PR #182 合并 76439f04）；JoinWriter 三态写回已实现（#44，PR #152 合并 28ab27c）；对话内 fork 自动 join.report 已实现（#51，PR #177 合并 98d428d4）。本提案**不引入新的数据层机制**，只规定既有机制的接线点与 UI 呈现。

## 1. 问题与核心判断

### 1.1 现状

[fork-join-semantics.md](fork-join-semantics.md) 定义了 fork 的输入契约、Join 语义矩阵、能力衰减、触发权，**但没有定义分身会话的生命周期终点**：

- JoinWriter.write 把结论事务性提交到父会话后，分身会话在 `sessions` 表里仍是 `active` 状态；
- 用户可以向已完成 Join 的分身会话继续发消息，语义上等同于「向一个停在历史快照上的人格提问」；
- TUI 左栏平铺所有 `sessions.list` 结果，分身会话与普通会话混杂显示；
- #55 引入的 `dormant` / `archived` 生命周期**未自动应用到分身会话**——需要人工调用 archive 命令。

### 1.2 核心判断

> **Fork 分身的存在价值完全在于那一次 Join。Join 完成之后，分身的使命即结束，应立即归档，历史可查但不可继续对话。**

这与 [fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md) 的「弱化 Session」定位自洽：

- 用户面对的是**常驻 Agent**，不是「开了一次 fork 会话」；
- 分身是 Agent 的**临时执行单元**，不是用户管理的对象；
- 历史归档后可查（审计、调试、复盘），但不再接受输入。

## 2. 设计原则

1. **使命即终点**：Join 事务提交即归档，无中间态、无「复活」入口。
2. **数据层与 UI 层分离**：归档由后端在 JoinWriter 事务内完成；UI 只做呈现，不参与生命周期决策。
3. **机制零新增**：复用 #55 的 `archived?` 写拦截与 `gc_archived` 导出；不引入新状态值、新表、新命令。
4. **失败与异常可辨**：`settled` / `failed` / `partial` 三态均归档；被 abort / 系统 crash 留下的孤儿分身走既有 dormant → 人工归档路径，不自动归档。
5. **查询不等于对话**：归档会话的 transcript 仍可被 `sessions.read` 读取（GC 后从 `archived_path` JSON 回放），但 `tui.input` / `append_transcript` 拒绝。

## 3. 生命周期契约

### 3.1 状态转移

```text
fork 分身：
  created → running → joining → archived        （Join 完成路径，自动）
  created → running → aborted → dormant         （abort / crash 路径，人工归档）
                                    ↓
                                archived         （人工确认）

普通用户会话（user / 前台接待）：
  active → dormant → archived                    （#55 既有，人工确认）
```

**不引入 `joined` 状态**：与 `archived` 语义重复，违反 YAGNI。

### 3.2 Join 完成即归档

JoinWriter.write 在事务内**同时**完成两件事：

1. 把 JoinReport + memo 行写入父会话（既有逻辑，[来源: 仓库:src/platform/store/store.cr write_join_report]）。
2. 把该 `fork_id` 下所有成员会话的 `status` 置为 `archived`。

实现约束（沿用 #44 教训）：

- **必须在 `Store#write_join_report` 同一事务内**：max_pool_size=1 的 SQLite 连接上 `@db.transaction` 块内调用任何经 `@db` checkout 的 store 方法会池死锁 [来源: 记忆 b0829bbc]；归档动作要以一句 SQL 嵌入该方法，不走通用 transaction 块。
- **归档 SQL 形如**：`UPDATE sessions SET status = 'archived' WHERE fork_id = ? AND kind = 'fork_child' AND status != 'archived'`。
- **不再调用 `lifecycle_store.archive`**：该方法会触发 `session.end` hook 与 compaction 钩子（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:157-198]），分身归档不需要走用户会话的 compaction 路径——分身的「结论」已通过 JoinReport 写入父会话，没有需要压缩的长期上下文。
- **归档不删 transcripts**：与 #55 的 `archive()` 一致，只改状态。`gc_archived` 是独立的人工确认步骤。

### 3.3 终态覆盖

[fork-join-semantics.md §2](fork-join-semantics.md) 定义的 Join 终态（`settled` / `failed` / `partial`）**均触发归档**（Q1=A，2026-12-02 裁决：三终态统一即时归档）：

| Join 终态 | 含义 | 归档 |
|---|---|---|
| `settled` | 所有成员回写成功 | ✅ |
| `failed` | 至少一个成员失败，失败原因已写入 | ✅（分身使命结束，结果是失败，不代表分身要留着） |
| `partial` | 部分成员回写（allSettled 模式） | ✅ |

**不自动归档的情形**：

- 父会话显式 abort 分身（fork 工具 abort 命令，M4.x 待补）；
- gateway crash 留下 running 状态的孤儿分身。

这两种情形走 #55 的 dormant → 人工归档路径：启动时 `mark_dormant` 把超阈值 active 标记为 dormant，由人工确认后 `archive()`。理由：**异常路径不应自动抹掉现场**——人工需要先看清楚再决定。

### 3.4 归档后不可复活

归档分身会话**永久只读**，理由：

- 分身的人格与上下文是 fork 那一刻的快照，「复活」会让快照失真；
- GC 后 transcripts 已导出 JSON 并删 SQLite 行，「复活」要重建 transcript，成本高且易错；
- 「复活」会让用户产生「分身是持久 Agent」的错觉，与影分身定位矛盾。

要延续分身的工作，**必须新 fork**——以当前父会话上下文为新快照，结论已通过 JoinReport 合入父会话，新分身拿到的是合并后的视角。

### 3.5 嵌套 fork 禁止

既有 [M4.3-WP2 一级限制](fork-join-semantics.md)：分身会话无 fork 工具注册入口。本提案不变。

### 3.6 存量回填

功能上线前已完成 Join 的 fork 会话不会被新逻辑覆盖——`JoinWriter#write` 在 `Duplicate` 分支早退，归档只发生在首次写入事务里。若不做回填，库里会残留 `kind='fork_child' AND status='active'` 的僵尸分身，TUI 会继续把它们列在 Fork (running) 区。

处置（2026-12-02 裁决，随 WP1 交付）：一次性把**已 Join 完成但仍 active** 的 fork 会话置为 `archived`。实现形态二选一，须在 PR 中写明选型理由：

1. 迁移脚本（`SchemaMigrator` 迁移列表追加一个数据版本，幂等）；
2. 一次性管理命令（`sessions.archive` 覆盖 `kind='fork_child'` 的存量，运维侧手工执行一次）。

判据：回填后不存在「已完成 Join 且仍 active」的 fork 会话；回填前后计数入 WP1 证据。

## 4. 数据层与查询契约

### 4.1 sessions 表字段

复用既有字段（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:15-18]）：

```crystal
SessionRow(
  session_key : String,     # agent:<父>:internal:fork:<fork_id>:<member_index>
  agent_id : String,        # 父 agent_id
  kind : String,            # "fork_child"（已用于分身）
  fork_id : String?,        # fork 调用 id
  status : String,          # active / dormant / archived
  last_active_at : String,
  created_at : String,
  archived_path : String?,  # gc_archived 导出后写入
)
```

**不新增字段**。分身与父会话的关联通过 `fork_id` + 五段键的 agent 段即可还原。

### 4.2 sessions.list 过滤参数扩展

[spec/09-admin-protocol.md](../spec/09-admin-protocol.md) 的 `sessions.list` 当前返回全部。新增**可选**过滤参数：

```json
{"type": "sessions.list", "status": "active|dormant|archived|*",
 "kind": "user|fork_child|front_desk|*"}
```

- **默认返回 `status IN (active, dormant)`**（Q4=A，2026-12-02 裁决）：`archived` 必须显式传 `status=archived`；不提供 `*` 时不要用隐式全量兜底；
- 显式 `status="*"` 才返回含 archived 的全量，供审计类调用方一次取全；
- 该默认值与现状（`store.session_keys` 返回 transcript 全量去重键）不同——这是**有意的行为变更**，由 WP2 在 spec 中写明并补迁移说明；
- TUI 启动时用 `status=active,dormant&kind=!fork_child` 拉主区列表，用 `status=archived` 拉归档折叠区。

### 4.3 sessions.read 归档回放

[spec/09-admin-protocol.md](../spec/09-admin-protocol.md) 的 `sessions.read` 当前只读 SQLite transcripts。扩展：

- 若 `sessions.archived_path IS NULL`：从 SQLite transcripts 读（既有路径）；
- 若 `sessions.archived_path IS NOT NULL`：从该 JSON 文件读，按 transcript id 升序重建 entries。

约束：

- 回放**只读**，不写 SQLite；
- **回放条目不带 cursor**（Q3=A，2026-12-02 裁决）：`archived_path` 里的 JSON 没有 transcript id，合成游标会污染 TUI 的持久对账游标；归档视图**禁用增量对账**，只做全量只读渲染；
- 归档路径下 `after_cursor` 参数不被接受（传了即 `error_response`），不静默忽略；
- JSON 文件缺失或解析失败时返回 `error_response("archive file missing or corrupted: <path>")`，**不静默返回空**；
- 回放路径需通过 #55 的 `resolve_archive_dir` 同款安全检查（CWE-22/59），不允许越界读。

## 5. TUI 呈现契约

本节是对 [tui-conversational-console.md §6.1](tui-conversational-console.md) 的**增量修订**，不是替换。

### 5.1 左栏会话列表分区

左栏划分为**三个逻辑分区**（视觉上用分隔线与小标题区分）：

```
┌─ Sessions ──────────────────┐
│ Active                      │
│  ▸ main/local/operator      │
│    main/email/foo           │
│    reception/*              │
│                             │
│ Fork (running)              │ ← 运行中的分身（join 未完成）
│    ⑂ main fork:a1b2 #1      │
│    ⑂ main fork:a1b2 #2      │
│                             │
│ ▾ Archived (Ctrl-A 展开)    │ ← 默认折叠
│    main/local/operator-old  │
│    ⑂ main fork:x9y8 #1      │
└─────────────────────────────┘
```

规则：

- **Active 区**：`status IN (active, dormant)` AND `kind != 'fork_child'`。dormant 会话图标改用 `○`，与 active 的 `▸` 区分。
- **Fork (running) 区**：`kind = 'fork_child'` AND `status = 'active'`。分身会话以 `⑂` 前缀 + `fork_id` 短码 + 成员序号呈现。排序按 `created_at` 倒序（最新 fork 在上）。**父会话名称显示在分身之上作为分组小标题**——分身不与其他会话平铺，避免与「弱化 Session」定位冲突。
- **Archived 区**：`status = 'archived'`（含普通会话与分身）。**默认折叠**，`Ctrl-A` 切换展开。折叠时左栏只显示 `▸ Archived (N)` 计数。

### 5.2 选中归档会话的主区

选中归档会话时主区进入**只读模式**：

```
┌─ agent:main:internal:fork:x9y8:1  [ARCHIVED] ────────────────┐
│ Archived at 2026-11-28 14:32 UTC · fork_id=x9y8 · member=1   │
│ Source: /Users/x/.sebas/data/archives/agent_main_..._x9y8_1.json │
│ ─────────────────────────────────────────────────────────── │
│ [user]  帮我看下昨天 cron 跑的结果                            │
│ [agent] 昨天的 cron 全部成功...                                │
│ [tool]  session.read(...)                                    │
│ ─────────────────────────────────────────────────────────── │
│ > [READ-ONLY] This session is archived. Fork a new session   │
│   to continue work.                                          │
└──────────────────────────────────────────────────────────────┘
```

规则：

- **顶部横幅**：会话键 + `[ARCHIVED]` 标签 + 归档时间 + 来源（SQLite / archived_path）。
- **transcript 区**：正常渲染（只读），PgUp/PgDn 翻页。
- **底部输入框**：禁用发送，显示固定提示文案「READ-ONLY：已归档，不可继续对话。要延续工作请新 fork」。
- **`/steer` `/stop` `/flush` 等命令**：在归档会话上**全部拒绝**——这些命令的语义对归档会话无意义，gateway 侧的 `archived?` 拦截是最后防线，TUI 在客户端就禁用入口。
- **跨渠道会话**（email/telegram）的归档呈现与本机 TUI 会话一致。

### 5.3 选中 dormant 会话的主区

dormant 会话**不是只读**——它仍是 active 的语义扩展（14 天未活跃，可被唤醒）。

- **顶部横幅**：`[DORMANT] Last active at <ts>`，灰色文字提示。
- **底部输入框**：**正常可编辑**。用户发送消息即触发 `touch` 将会话状态从 dormant 翻回 active（#55 的 touch 既有行为）。

### 5.4 Fork (running) 分区的特殊规则

运行中的分身：

- **主区可正常查看** transcript（实时增量推送走 §4.1 `transcript.appended`）；
- **底部输入框**：**禁用**——分身不接受用户直接输入（语义上用户应与父会话交互，分身任务由 fork 时的 prompt 决定）；
- **顶部横幅**：`[FORK] fork_id=<id> member=<i>/<N> · parent=<parent_session_key>`，并提供 `Ctrl-P` 跳转到父会话的快捷键。
- **Join 完成瞬间**：TUI 收到 `transcript.appended`（父会话新增 join report 行）时，刷新左栏——分身从 Fork (running) 区**消失**，出现在 Archived 折叠区。如果当前选中的就是这个分身，主区切换到只读模式（§5.2）。

### 5.5 选中归档分身与普通归档会话的差异

| 维度 | 普通归档会话 | 归档分身 |
|---|---|---|
| 顶部横幅来源 | SQLite / archived_path | 同左 |
| 额外字段 | — | fork_id / member_index / parent_session_key |
| 底部提示 | 「要延续工作请重新发起对话」 | 「要延续工作请新 fork（在父会话中）」 |
| `Ctrl-P` 快捷键 | 无 | 跳转到父会话（即使父会话也已归档） |

### 5.6 sessions.ensure 与归档会话

[tui-conversational-console.md §2](tui-conversational-console.md) 的 `sessions.ensure` 已实现「归档会话返回错误」。本提案不变。TUI 客户端在选中归档会话时**不调用** `sessions.ensure`。

## 6. 后端事件扩展

### 6.1 `session.archived`（新增）

触发点：`Store#write_join_report` 事务提交后 / `Lifecycle::Store#archive` 出口。

```json
{"type": "event.session.archived", "ts": "...", "payload": {
  "session_key": "agent:main:internal:fork:x9y8:1",
  "kind": "fork_child",
  "fork_id": "x9y8",
  "archived_path": null,
  "reason": "joined | manual | dormant_expired"
}}
```

- **不在持锁路径上同步 publish**——与 §4.2 的 approval 事件同规则，事务提交后在 Mutex 外发；
- TUI 收到后**立即**刷新左栏分区与（若当前选中）主区模式；
- `archived_path` 在 archive 时刻为 null（GC 才写入），GC 完成时**再发一次** `session.archived`（同 session_key，updated archived_path），TUI 据此把顶部横幅的「来源」从 SQLite 切到文件路径。

### 6.2 与 `transcript.appended` 的关系

- 归档**不产生** transcript 行（归档是状态变更，不是消息）；
- Join report 行写入**父会话** transcript，触发父会话的 `transcript.appended`；分身自己的 transcript 在归档后不再新增。

## 7. 与既有文档的关系

- **[fork-join-semantics.md](fork-join-semantics.md)**：本文是其「分身生命周期」补章，§2 的 Join 语义矩阵是输入，本文 §3 的状态转移是输出。已在 §0 裁断基线表追加 Q10「分身生命周期终点 = Join 完成即归档」。
- **[tui-conversational-console.md](tui-conversational-console.md)**：本文 §5 是对其 §6.1 的增量修订，已在 §6.1 追加指向本文的行。
- **[spec/09-admin-protocol.md](../spec/09-admin-protocol.md)**：§4.2 的 sessions.list 过滤参数、§4.3 的 sessions.read 归档回放、§6.1 的 session.archived 事件已回写该文档的会话行与事件流行。
- **[spec/08-multi-agent.md](../spec/08-multi-agent.md)**：§8.4 的 fork/join 契约摘要已追加生命周期一行。
- **[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)**：本文落实其「弱化 Session」定位中关于分身的部分。

## 8. 非目标

- 不做分身「复活」或「续命」入口；
- 不做归档分身的全文搜索（FTS5 索引随 transcripts 删除而失效；归档 JSON 检索另立卡）；
- 不做用户主动归档**普通会话**的 TUI 入口（#55 已实现 IPC 命令 `sessions.archive`，TUI 侧不在本期暴露按钮）；
- 不做归档分身的批量删除（GC 已是人工确认，不再加 UI 入口）；
- 不做跨 gateway 的归档状态同步（单 gateway 假设，与既有架构一致）。

## 9. 验收（设计评审口径，2026-12-02 已确认）

- [x] Join 完成即归档的状态转移图经评审确认；
- [x] `settled` / `failed` / `partial` 三态均归档的语义经评审确认；
- [x] 归档 SQL 嵌入 `write_join_report` 同事务的实现方式经评审确认（含 max_pool_size=1 池死锁规避）；
- [x] sessions.list 过滤参数与 sessions.read 归档回放的契约经评审确认；
- [x] TUI 三分区（Active / Fork running / Archived 折叠）的呈现契约经评审确认；
- [x] 归档会话只读模式的界面元素（顶部横幅 / 底部禁用输入 / 命令拒绝）经评审确认；
- [x] `session.archived` 事件的载荷与触发点经评审确认；
- [x] 与 fork-join-semantics.md / tui-conversational-console.md / spec/09 的回写点已列明。

## 10. 风险

1. **JoinWriter 事务延长**：归档 SQL 加入 `write_join_report` 会让事务稍长。风险低——单条 UPDATE，按 `fork_id` 索引扫描。但若一次 fork N 很大（≥100），事务时间可能可感知。缓解：M4 分身并发闸默认 3，上限可配但实践中少见大 N；如出现性能问题再考虑批量分批。
2. **归档回放路径安全**：从 `archived_path` 读 JSON 引入文件读路径。必须复用 #55 的 `resolve_archive_dir` 检查，不能因「只读」就跳过 CWE-22/59 校验。
3. **TUI 状态同步竞态**：用户正在分身会话上输入时 Join 完成、归档事件到达——TUI 必须立即禁用输入框，但用户已输入的字符如何处理？规则：**保留已输入内容但不允许发送**，并在主区顶部闪烁提示「此会话已归档」。这是 UI 细节，不影响契约。
4. **fork_id 索引**：`UPDATE sessions SET status='archived' WHERE fork_id = ?` 需要 `fork_id` 索引。#55 已建索引的字段是 `last_active_at`，`fork_id` 索引需确认或补建。

## 11. 后续工作

- 本提案与 [tui-conversational-console.md](tui-conversational-console.md) §6.1.1（归档/休眠/分身只读界面契约）**合并落地**——本文已覆盖该节全部内容。
- **已排期（2026-12-02 Maintainer 裁决）**：归 M6.7，期子卡 #409；工作包如下表。WBS 见 [m6-fork-join-lifecycle.md](../plan/wbs/m6-fork-join-lifecycle.md)。

| WP | 范围 | 估时 | 卡 |
|---|---|---|---|
| WP1 | `write_join_report` 同事务归档 + 存量 fork 会话回填 + spec | 0.75–1.5 pd | #410 |
| WP2 | `sessions.list` 过滤（默认 active+dormant）+ `sessions.read` 归档回放 + spec | 0.5–1 pd | #411 |
| WP3 | `session.archived` 事件 + spec | 0.25–0.5 pd | #412 |
| WP4 | TUI 三分区呈现 + 只读模式 + 端到端验收 | 0.75–1.5 pd | #413 |

- 合计 **2.25–4.5 pd**（原估 1.75–2.25 pd 追加存量回填）。依赖链：#410 → #412；{#411, #412, #268} → #413。
- 与 #268（M6.5-WP5 TUI 会话列表）的关系：WP4 是在既有左栏之上追加三分区，不是新建界面；#268 未完成时 #413 不可开工。
