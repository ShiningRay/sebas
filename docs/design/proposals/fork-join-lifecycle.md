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
3. **机制零新增**：复用 #55 的 `archived?` 写拦截与 `gc_archived` 导出；不引入新状态值、新表、新命令。**但需补一处接线缺口**——分身创建时未写 `sessions` 行，见 §3.2.1，这不是新机制而是把既有 `Lifecycle#touch` 接到 fork 路径上。
4. **失败与异常可辨**：Join 的全部存储终态（`settled` 含 `result=failed`、`expired`、`cancelled`）均归档；被 abort / 系统 crash 留下的孤儿分身走既有 dormant → 人工归档路径，不自动归档。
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
- **归档前先补行**：同一事务内先对每个成员会话键执行 `INSERT INTO sessions (..., status) VALUES (..., 'archived') ON CONFLICT(session_key) DO NOTHING`，再执行上面那句 `UPDATE`。补行把 `touch` 失败（含 `lifecycle` 为 nil）的缺口一次性补齐，`UPDATE` 只把已存在的 `active` / `dormant` 行改为 `archived`。会话键按 `JoinWriter#member_session_key` 同构反推。
- **`fork_id` 传入方式**：`write_join_report` 现有签名是 `(session_key, content, memo_key, memo_value)`（[来源: 仓库:src/platform/store/store.cr:736]），不含 `fork_id`；WP1 增加一个 `fork_id : String` 形参，由 `JoinWriter#write` 传入 `row.fork_id`（该行本就是按 fork 读出的）。不采用「从 `memo_key` 反解」——那是字符串耦合，键格式一改就静默失效。
- **不再调用 `lifecycle_store.archive`**：该方法会触发 `session.end` hook 与 compaction 钩子（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:157-198]），分身归档不需要走用户会话的 compaction 路径——分身的「结论」已通过 JoinReport 写入父会话，没有需要压缩的长期上下文。
- **归档不删 transcripts**：与 #55 的 `archive()` 一致，只改状态。`gc_archived` 是独立的人工确认步骤。

### 3.2.1 分身会话行的写入点（现状缺口）

现状两侧：

- 写侧缺口：分身在 `Executor#run` 的成员登记处只调 `create_task(..., "fork_child", ...)` 并生成会话键，**不写 `sessions` 行**（[来源: 仓库:src/orchestration/fork/executor.cr:114-121]）。
- 唯一写入口：`sessions` 表只由 `Lifecycle::Store#touch` 写入（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:67]）——两段式 upsert：先 `INSERT … ON CONFLICT DO NOTHING`，冲突时只更新 `last_active_at / agent_id / kind / fork_id`，**`status` 不回退**。现有 `touch` 调用方一律传 `"user"`（`gateway_dispatch.cr`、`gateway_hooks.cr`、`gateway_collaboration.cr`）。

若不在 WP1 补这一写入，§3.2 的归档 `UPDATE … WHERE fork_id = ? AND kind = 'fork_child'` 恒命中 0 行，§3.6 回填也无对象，WP1 会在空集上「通过」。

写入点契约（WP1）：

- **位置**：`Executor#run` 成员登记处——`create_task` 之后、首个成员 fiber 启动之前，对每个声明成员执行 `touch(session_key, parent_agent_id, "fork_child", fork_id)`。
- **`fork_id` 取值**：与 `expectations.fork_id` 同值（`fork:<8 位短码>`，[来源: 仓库:src/orchestration/fork/executor.cr:79]），保证 §3.2 归档 SQL 与 §3.6 回填按同一键命中。
- **复用而非新增**：只调 `Lifecycle::Store#touch`，不新增 SQL、不新增表、不新增状态值。`status` 不回退语义顺带保证归档后即使再 touch 也不会翻回 `active`。
- **依赖注入**：`Executor` 构造新增**带默认值**的可空 `lifecycle : Lifecycle::Store?`（nil 时跳过写入并记 warn，既有直接构造 Executor 的 spec 行为不变）。
  三处生产构造点补齐注入链路，均由 gateway 装配处提供实例：
  - `src/platform/cli/gateway_dispatch.cr`（`handle_fork_command`）直接用 gateway 的 `@lifecycle_store`；
  - `src/orchestration/engine.cr`（DSL fork 动作）与 `src/tools/fork_tool.cr`（对话内 fork）新增可空参数，由 `gateway.cr` 的装配处传入同一 `@lifecycle_store`。
- **失败不阻断 fork**：写入异常记 warn 后继续（与 gateway 侧 touch 口径一致）。缺口不靠 `touch` 重试，而由 §3.2 的「归档事务内先补行」兜底：Join 提交时成员会话行必然存在，`touch` 只负责提前建立行与刷新活跃时间。
- **不变式**：`tasks.kind='fork_child'` 的成员任务存在 ⇒ 对应 `sessions` 行存在（`kind='fork_child'` 且 `fork_id` 一致）。正常注入时由 `touch` 建立；`lifecycle` 为 nil 或 `touch` 失败时由 §3.2 归档事务补行兜底，Join 提交后必然成立。WP1 spec 分别断言两条路径。

### 3.3 终态覆盖

[fork-join-semantics.md §2](fork-join-semantics.md) 定义的 Join 终态**均触发归档**（Q1=A，2026-12-02 裁决：存储终态统一即时归档）。归档条件按 `expectations.status` 的实际存储值表述；`failed` 是 `result` 折叠值、`partial` 是成员终态标注，二者都不是 `expectations.status` 的取值（[来源: 仓库:src/orchestration/fork/join_writer.cr:17、67、81-85]）：

| 存储状态（`expectations.status`） | `result` / 成员终态 | 含义 | 归档条件与动作 |
|---|---|---|---|
| `settled` | `result=settled` 或模式串（`any` / `allSettled` 成功） | 汇聚完成且成员全部（或任一首个成功）回写 | 归档 |
| `settled` | `result=failed`（`all` 模式至少一个成员失败） | 汇聚完成但结果是失败 | **仍归档**——分身使命已结束，失败结论已写入父会话，留活分身只会产生「失败分身可继续追问」的错觉 |
| `expired` | `settled_count` 记录已到终态成员数；报告带 `partial` 标注 | deadline 到期 | 归档——未完成成员已尽力取消，结论以 `partial` 标注回写 |
| `cancelled` | `result` 为空或取消原因 | 父会话显式取消 | 归档——取消即终点，未发生的副作用不应留待后续追问 |

`partial` **不是存储状态**，只是回写报告里「部分成员未达终态」的标注（由 `members[].state` 承载），因此不作为筛选条件；WP1 的归档 SQL 不按终态值过滤，只按 `fork_id + kind` 命中（见 §3.2），从而三种存储终态天然全覆盖。

**不自动归档的情形**（保持原状：走 dormant → 人工归档）：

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

功能上线前已完成 Join 的 fork 会话不会被新逻辑覆盖——`JoinWriter#write` 在 `Duplicate` 分支早退，归档只发生在首次写入事务里。若不做回填，库里会残留 `kind='fork_child'` 且未归档的僵尸分身（`active` 或 `dormant`），TUI 会继续把它们列在 Fork 区 running / dormant 组。

处置（2026-12-02 裁决，随 WP1 交付）：一次性把**已提交 Join 报告但仍未归档**的 fork 会话置为 `archived`（含 `active` 与 `dormant` 两种未归档状态）。回填分两段，均须幂等：

1. **补行**：扫描 `tasks.kind='fork_child'` 且其成员会话键在 `sessions` 表无行的成员任务，按 §3.2.1 的写入点补 `touch(session_key, parent_agent_id, "fork_child", fork_id)`。成员会话键由 `member_task_id = <fork_id>:<member_index>` 反推（[来源: 仓库:src/orchestration/fork/join_writer.cr:214-219]），父 agent 段取父会话键首段。
2. **补归档**：只对**已提交 Join 报告**的 fork 执行归档——判据是 `memos` 表存在键 `join:<fork_id>:written`（[来源: 仓库:src/orchestration/fork/join_writer.cr:31-37]，报告行与 memo 同事务原子提交，有 memo ⇒ 报告已落地）。SQL：`UPDATE sessions SET status='archived' WHERE kind='fork_child' AND status!='archived' AND EXISTS (SELECT 1 FROM memos WHERE key = 'join:' || sessions.fork_id || ':written')`。

   不按 `expectations.status` 归档——它只记录判定状态，报告可能因 `JoinWriter#write` 未被调用或事务回滚而缺失；以 memo 为判据可避免「归档了但父会话看不到结论」的半状态。

实现形态二选一，须在 PR 中写明选型理由：

1. 迁移脚本（`SchemaMigrator` 迁移列表追加一个数据版本，幂等）；
2. 一次性管理命令（`sessions.archive` 覆盖 `kind='fork_child'` 的存量，运维侧手工执行一次）。

**可计数验收口径**（回填前后各记一次，写入 WP1 证据）：

- `C1 = SELECT COUNT(*) FROM tasks WHERE kind='fork_child'`（成员任务数，回填前后不变）；
- `C2 = SELECT COUNT(*) FROM sessions WHERE kind='fork_child'`（分身会话行数，回填后应等于 C1 的成员任务数）；
- `C3 = SELECT COUNT(*) FROM sessions s WHERE s.kind='fork_child' AND s.status != 'archived' AND EXISTS (SELECT 1 FROM memos m WHERE m.key = 'join:' || s.fork_id || ':written')`（已提交 Join 报告但仍未归档的 fork 会话数，含 `active` 与 `dormant`；回填后必须为 0）。

即：`C2_after = C1`、`C3_after = 0`，且 `C2_after >= C2_before`。三个数都写进 WP1 证据，不接受「抽查若干条正确」这类不可复核的表述。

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

[spec/09-admin-protocol.md](../spec/09-admin-protocol.md) 的 `sessions.list` 当前返回全部（`store.session_keys` 的 transcript 去重键）。新增**可选**过滤参数，语法与 TUI 音量一致：

```json
{"type": "sessions.list",
 "status": ["active", "dormant"],
 "kind": "!fork_child"}
```

- **`status`**：逗号分隔列表或 JSON 数组；元素取 `active` / `dormant` / `archived`；`"*"` 表示不限。缺省等价于 `["active", "dormant"]`（Q4=A，2026-12-02 裁决）：`archived` 必须显式列出；不传时不要用隐式全量兜底。
- **`kind`**：逗号分隔列表或 JSON 数组；元素取 `user` / `fork_child`，`"*"` 表示不限；前缀 `!` 表示排除（如 `!fork_child`，等价于「非分身」）。当前 `sessions.kind` 实际存储值只有 `user` 与 `fork_child`（前台接待 `admit_to_front_desk` 也写 `"user"`，[来源: 仓库:src/platform/cli/gateway_dispatch.cr:78]），`front_desk` 作为独立 kind 不在本提案引入——若后续要独立取值，须单独裁决并按本语法加枚举。
- `status="*"` 与 `kind="*"` 同时给出才返回含 archived 的全量，供审计类调用方一次取全。
- 非法元素（未知状态名、空列表、`!` 后无值）一律 `error_response` 拒绝，不静默忽略或退回默认值。
- 该默认值与现状（`store.session_keys` 返回 transcript 全量去重键）不同——这是**有意的行为变更**，由 WP2 在 spec 中写明并补迁移说明。
- TUI 取数按上表三分区，全部可由本语法表达：主区 `status=active,dormant&kind=!fork_child`；Fork running 区 `status=active&kind=fork_child`；Fork 休眠/异常区 `status=dormant&kind=fork_child`（§5.1）；归档折叠区 `status=archived`。

### 4.3 sessions.read 归档回放

[spec/09-admin-protocol.md](../spec/09-admin-protocol.md) 的 `sessions.read` 当前只读 SQLite transcripts。扩展：

- 若 `sessions.archived_path IS NULL`：从 SQLite transcripts 读（既有路径，`ORDER BY id`）；
- 若 `sessions.archived_path IS NOT NULL`：从该 JSON 文件读，**按数组原序**重建 entries，不重排。

回放顺序的依据（WP2 实现约束）：

- 归档 JSON 是数组，每项只有 `created_at` / `role` / `content`（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:255-265]），**没有 transcript id**；
- 该数组由 `gc_archived` 在导出时按 `@store.transcripts(session_key)`（`ORDER BY id`）逐条写入，**数组下标即原始 transcript 顺序**，因此回放直接保序读取即可，不需要也不允许二次排序；
- `created_at` 只有秒级精度（`store.cr` 的 `now` 用 `Time.utc.to_rfc3339` 无小数秒），同一秒内多条无法用时间戳区分，**不得以 `created_at` 排序**；
- 归档格式**不需要调整**；若将来归档 JSON 需要增列，只允许追加字段（如 `id`），不得改数组语义——一旦改为对象包裹 `{entries: [...]}`，需同步升级回放与 GC 两侧并保留旧格式读取。

约束：

- 回放**只读**，不写 SQLite；
- **回放条目不带 cursor**（Q3=A，2026-12-02 裁决）：`archived_path` 里的 JSON 没有 transcript id，合成游标会污染 TUI 的持久对账游标；归档视图**禁用增量对账**，只做全量只读渲染；
- 归档路径下 `after_cursor` 参数不被接受（传了即 `error_response`），不静默忽略；
- JSON 文件缺失或解析失败时返回 `error_response("archive file missing or corrupted: <path>")`，**不静默返回空**；
- 回放路径需通过 #55 的 `resolve_archive_dir` 同款安全检查（CWE-22/59），不允许越界读。

## 5. TUI 呈现契约

本节是对 [tui-conversational-console.md §6.1](tui-conversational-console.md) 的**增量修订**，不是替换。

### 5.1 左栏会话列表分区

左栏划分为**三个逻辑分区**（视觉上用分隔线与小标题区分）；Fork 区内再分 running / dormant 两组：

```
┌─ Sessions ──────────────────┐
│ Active                      │
│  ▸ main/local/operator      │
│    main/email/foo           │
│    reception/*              │
│                             │
│ Fork                        │ ← 分身：running 在前，dormant 在后
│  ⑂ main fork:a1b2 #1        │   running（join 未完成）
│  ⑂ main fork:a1b2 #2        │
│  ◌ main fork:c3d4 #1        │   dormant（abort / crash，待人工归档）
│                             │
│ ▾ Archived (Ctrl-A 展开)    │ ← 默认折叠
│    main/local/operator-old  │
│    ⑂ main fork:x9y8 #1      │
└─────────────────────────────┘
```

规则：

- **Active 区**：`status IN (active, dormant)` AND `kind != 'fork_child'`。dormant 会话图标改用 `○`，与 active 的 `▸` 区分。
- **Fork 区**：`kind = 'fork_child'` AND `status IN ('active', 'dormant')`，区内按状态分组：
  - running 组（`status='active'`）在上、dormant 组（`status='dormant'`）在下，组内按 `created_at` 倒序（最新 fork 在上）；
  - 前缀 `⑂` 表示 running、`◌` 表示 dormant，后接 `fork_id` 短码与成员序号；
  - **父会话名称显示在分组之上作为小标题**——分身不与其他会话平铺，避免与「弱化 Session」定位冲突；
  - dormant 分身必须在此可见：它既不是 active 也还没 archived，缺这一组就会在左栏彻底消失，而 abort / crash 后用户要能查看现场再决定是否归档。
- **Archived 区**：`status = 'archived'`（含普通会话与分身）。**默认折叠**，`Ctrl-A` 切换展开。折叠时左栏只显示 `▸ Archived (N)` 计数。

> **实施注（M7.3 #430/#431）**：左栏顶层已改为 Agent 列表，本节三分区落到 **Agent Tab 内的 Session 列表**；筛选口径、⑂/◌ 前缀、父会话小标题与 `Ctrl-A` 折叠语义不变，只是容器从「全局左栏」变成「当前 Agent 的会话」。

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

dormant 会话**不是只读**——它仍是 active 的语义扩展（14 天未活跃，但仍可收发消息）。**dormant 分身例外**：它来自 abort / crash，按 §3.1 状态图只有 `dormant → archived`（人工确认）一条出路，不允许翻回 active。

普通 dormant 会话的唤醒口径（**决策：不引入 `dormant → active` 转换**）：`touch` 只刷新 `last_active_at / agent_id / kind / fork_id`，不写 `status`（[来源: 仓库:src/sessions/lifecycle/lifecycle.cr:72-78]），全仓亦无该转换路径，故本提案不声称发消息即唤醒。若后续要加，只对 `kind != 'fork_child'` 且 `status='dormant'` 的行转换，并同步修订 §3.2.1 与归档幂等性；该改动归 #55。

普通 dormant 会话：

- **顶部横幅**：`[DORMANT] Last active at <ts>`，灰色文字提示。
- **底部输入框**：**正常可编辑**；发送消息会触发 `touch` 刷新活跃时间，但**不改变 `status`**（见本节首段口径）。会话仍显示为 dormant，`dormant → active` 的转换不在本提案范围。

dormant 分身（`kind='fork_child' AND status='dormant'`）：

- **可见入口**：左栏 Fork 区 dormant 组（§5.1），不并入 Active 区、也不提前进 Archived 区；
- **顶部横幅**：`[FORK·DORMANT] fork_id=<id> member=<i>/<N> · parent=<parent_session_key>`，附「join 未完成（abort/crash），现场只读」；
- **主区**：可正常查看 transcript（只读），`Ctrl-P` 跳父会话；
- **底部输入框**：**禁用**，提示「该分身未完成 Join，现场只读；确认后可人工归档（`sessions.archive`），要延续工作请在父会话新 fork」；
- **状态标注**：横幅与左栏都用 `◌` 标注 dormant，**不得显示为 active 或 archived**；归档成功后由 `session.archived` 事件驱动迁入 Archived 折叠区。

### 5.4 Fork 区分身的特殊规则

Fork 区内两类分身（running / dormant）共用规则，差异单列：

- **主区可正常查看** transcript（实时增量推送走 §4.1 `transcript.appended`）；
- **顶部横幅**：running 显示 `[FORK] fork_id=<id> member=<i>/<N> · parent=<parent_session_key>`；dormant 显示 `[FORK·DORMANT]` 同字段（不标 `[ARCHIVED]`，避免与真正归档混淆）；
- **底部输入框**：两类均**禁用**——分身不接受用户直接输入（语义上用户应与父会话交互，分身任务由 fork 时的 prompt 决定）；dormant 分身的处置见 §5.3；
- **`Ctrl-P`**：两类均可用，跳转父会话（即使父会话已归档）；
- **Join 完成瞬间**：TUI 收到 `session.archived`（分身自身）或父会话 `transcript.appended`（join report 行）时刷新左栏——分身从 Fork 区**消失**，出现在 Archived 折叠区。如果当前选中的就是这个分身，主区切换到只读模式（§5.2）。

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
- [x] 归档覆盖全部存储终态（`settled` 含 `result=failed`、`expired`、`cancelled`）的语义经评审确认；`partial` 只是标注、不作为筛选条件；
- [x] 归档 SQL 嵌入 `write_join_report` 同事务的实现方式经评审确认（含 max_pool_size=1 池死锁规避）；
- [x] 分身会话行写入点（`Executor#run` 调 `Lifecycle#touch`）与回填的计数口径经评审确认（2026-12-02 review 修订）；
- [x] sessions.list 过滤语法（`status` / `kind` 列表与 `!` 排除）与 sessions.read 归档回放的契约经评审确认；
- [x] TUI 三分区（Active / Fork〔running + dormant〕/ Archived 折叠）的呈现契约经评审确认，dormant 分身可见且只读；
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
| WP1 | 分身会话行写入点（`Executor` 调 `Lifecycle#touch`）+ `write_join_report` 同事务归档 + 存量回填（补行 + 补归档）+ spec | 1–2 pd | #410 |
| WP2 | `sessions.list` 过滤（`status` 列表 + `kind` / `!` 排除，默认 active+dormant）+ `sessions.read` 归档回放 + spec | 0.5–1 pd | #411 |
| WP3 | `session.archived` 事件 + spec | 0.25–0.5 pd | #412 |
| WP4 | TUI 三分区呈现（Fork 区含 dormant 组）+ 只读模式 + 端到端验收 | 0.75–1.5 pd | #413 |

- 合计 **2.5–5 pd**（初估 1.75–2.25 pd；追加存量回填到 2.25–4.5 pd；2026-12-02 review 追加「分身会话行写入点」后重估为 2.5–5 pd）。依赖链：#410 → #412；{#411, #412, #268} → #413。
- 与 #268（M6.5-WP5 TUI 会话列表）的关系：WP4 是在既有左栏之上追加三分区，不是新建界面；#268 未完成时 #413 不可开工。
