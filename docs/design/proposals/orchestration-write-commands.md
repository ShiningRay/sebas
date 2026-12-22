# 编排写命令：workflows.* 与 runs.cancel / replay

> 导航：[提案索引](../README.md) ｜ [WBS M9.2](../plan/wbs/m9-orchestration-write.md) ｜ 提案 issue：[#693](https://github.com/ShiningRay/sebas/issues/693)
> 状态：**accepted**（2026-12-11 定稿）。排期 M9（M9.2，4 个实现包 9.5–14 pd），裁决见
> [#693 裁决评论](https://github.com/ShiningRay/sebas/issues/693#issuecomment-7605277369)。
> 修订记录：2026-12-11 初稿并定稿（Q1–Q6 按候选 A）；2026-12-13 §3.2 `workflows.list`
> 按本契约落地（M9.2-WP1 #708），形状未变；2026-12-19 加后续指引。
> 后续：落地后的八处边界缺口由 [#899 workflow 写命令闭环](workflow-write-consistency.md) 接续
> （accepted，M10.4）；其契约 §5 列出对本文件的修订清单，随 M10.4-WP5 折回。
> 2026-12-19 收尾修订：文中「读命令匿名 / 匿名可读」是定稿时口径，已随 2026-12-16 Maintainer 收紧裁决（#853）废止——
> HTTP 仅 `sessions.list` 匿名，其余读命令一律要求 token；正文保留定稿表述，现行口径以 [09-admin-protocol.md](../spec/09-admin-protocol.md) §9.3 为准。

## 1. 问题与现状

spec §9.2 早已声明编排写命令，`src/` 里零实现：

- `workflows.list / create / update / delete / enable` 与 `runs.cancel / replay` 在 `src/` 无任何命中；
  IPC 路由只接 `runs.list` / `runs.get`。
- workflow 的唯一事实源是 `data_dir/workflows/*.yaml`：`GatewayHooks#load_workflows` 在启动期读目录、
  逐文件 parse + validate、失败按 fail-logged 跳过，`Engine#register` 只写内存表；`load_workflows`
  全仓唯一调用点是网关启动路径。`Engine` 没有 unregister，`TriggerManager` 的 `@webhook_names`
  只增不删、`wake_schedules` 对账只停用不删行。
- `config.reload` 只跑 `apply_config`（密钥/配置/插件面），**不含 workflow 重载**，因此不存在可复用的
  热重载管线；workflow 热重载是新建能力。
- `runs.list` 走 `store.unfinished_intents`（`intents.status IN ('pending','dispatched')`），已终态 run
  一律不可见，replay 的目标 run 因此没有发现入口。
- 人工中止已有先例：`/stop` 走 `Store#stop_task` 写 `status='stopped'`（注释定义为人工中止，
  与 failed/done 区分），但**不写 ledger**；run 是 `tasks` 表中 `kind='run'` 的行。
- 审批面尚未装配：`Action.approval_mode` 是死字段，`Engine#execute_phases` 不读它，
  `ToolContext` 的 approvals 为 nil，L3 工具在无审批装配时 fail-closed；`Approvals::Center`
  存在但未接入 engine。
- 同族缺口：`accounts.*` 写命令同样零实现（[#692](https://github.com/ShiningRay/sebas/issues/692)）。

## 2. 裁决（2026-12-11）

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | `runs.cancel` 语义 | **A** 协作式为主：置取消标记，动作边界停在最近 checkpoint，终态 `stopped`；另设显式 `force:true` 第二档，走 `record_run_outcome_unknown` |
| Q2 | 取消终态词 | **A** 复用 `stopped`；ledger 记 `run.cancel_requested` 与 `run.cancelled` 两个事件 |
| Q3 | `enabled` 真源 | **A** YAML 的 `enabled` 是唯一真源，`wake_schedules` 全部派生（重跑对账） |
| Q4 | 删除有待运行 run 的 workflow | **A** 拒绝删除，回执列出在途 run，提示先 `runs.cancel` |
| Q5 | replay 身份 | **A** 沿用原 run 冻结的 `ctx_session`；ledger 另记操作者 |
| Q6 | `workflows.list` 对账 | **A** 返回 `loaded[]` 与 `skipped[{file, reason}]` |

## 3. 契约

### 3.1 写命令通则

所有写命令为**认证命令**（hello 带 token，HTTP 带 Bearer）。读命令口径随 2026-12-16
Maintainer 收紧裁决（#853）：仅 `sessions.list` 匿名（控制台连接探针），其余一律要 token
（M10.4-WP5 #908 订正，原「读命令保持现状匿名」已废止）。

| 项 | 口径 |
|---|---|
| 入参 | JSON 对象；未知字段 `invalid_argument` 拒绝 |
| 成功 | `ok_response`，载荷 `{...}` |
| 失败 | `error_response`，`code ∈ invalid_argument / conflict / not_found / precondition_failed / internal` |
| 审计 | ledger 追加 `workflow.*` / `run.*` 事件，带操作者可辨识标识与时间戳 |
| 幂等 | `create` 同 id 冲突即 `conflict`；`cancel` 对已终态 run 返回当前状态（no-op） |

ledger 事件族：`workflow.created / updated / deleted / enabled / reload_failed / not_loaded`、
`run.cancel_requested / cancelled / forced`、`run.replay_requested / replay_started`。

### 3.2 `workflows.list`（只读，含对账）

返回两段：

- `workflows[]`：`id / description / enabled / trigger{type,schedule,source} / actions_count / revision`。
  `revision` 是该 YAML 文件内容的 sha256，供 `update` 做乐观锁。
- `directory` 四段语义（M10.4-WP4 #907 订正，原两段 `{loaded, skipped}` 表达反了）：
  - `loaded: [id...]`——引擎已注册且目录条目 `Loaded`，与 `workflows[]` 的 id 集合一致；
  - `pending: [{file, id, revision}...]`——目录条目 `Loaded` 但引擎未注册（「手写文件为什么没生效」）；
  - `retained: [{file, id, reason}...]`——引擎已注册但条目非 `Loaded` 或文件已不在目录
    （「文件坏了 hook 为什么还在跑」）；
  - `skipped: [{file, reason}...]`——目录里未能装载的文件，`reason` 取词表：
    `disabled / parse_error / invalid / duplicate_id / unreadable`。

### 3.3 `workflows.create`

入参 `{source}`，`source` 是 YAML 源文本（与手写同形，可 diff、可 review）。

1. 写前校验走 `WorkflowDirectory.classify`（M10.4-WP1 #904：与装载扫描同序 parse →
   enabled → 冒号 → validator 单一真源）；任一错误立即 `invalid_argument`，附错误列表，
   **不落盘**。含冒号的 webhook `trigger.source` 在此拦截。
2. `id` 以 YAML 内字段为准，不信任文件名；写前现扫目录查重（M10.4-WP2 #905）：
   存在 `workflow.id == id` 的条目即 `conflict`，载荷带 `file`（不论状态、不论文件名）。
3. 写 `<data_dir>/workflows/<id>.yaml.tmp`（同目录、fsync）→ `rename` 到目标名。
4. 触发 §3.7 的 workflow 重载后**写后对账**（M10.4-WP2 #905）：目标条目 `Loaded` 且已注册
   且 revision 等于本次写入内容的 sha256 才回执 `ok_response`；`DuplicateId` 回
   `conflict` 并带 `conflicts_with`；其余回 `internal` 500。失败处置：删除本次写入的
   新文件（此前不存在、从未注册，删除即恢复原状）。

### 3.4 `workflows.update`

入参 `{id, source, if_revision?}`。

- YAML 内的 `id` 必须等于入参 `id`，否则 `invalid_argument`；改 id 请用 delete + create。
- `if_revision` 给出时与当前文件 sha256 比对，不一致 `conflict`（并发写保护）。
- 写前校验与写后对账同 create；读写路径走 `file_for(id)`（M10.4-WP3 #906：现扫目录按
  `workflow.id == id` 定位实际文件，异名手写文件管得到）；对账失败回执并**保留文件**
  （「重载失败不回滚」的既定取舍），ledger 记 `workflow.not_loaded`。

### 3.5 `workflows.delete`

入参 `{id}`。

1. 目标文件存在（M10.4-WP3 #906 订正，原「文件存在且已装载」让禁用与被跳过的文件删不掉）；
   不存在回 `not_found`。`file_for(id)` 定位实际文件。
2. 查询该 workflow 的非终态 run（`tasks.kind='run'` 且 `status` 非 done/failed/stopped/cancelled
   且 id 前缀 `run:<id>:`）；非空 → `conflict`，载荷带 `run_ids[]`（Q4）。
3. 删除 YAML 文件 → 重载：注销注册表条目（含「保留旧注册」者）、移除 `@webhook_names`、
   停用对应 `sched:cron:` 行（保留行与历史，与现对账口径一致）；未注册者无事可做。
4. ledger `workflow.deleted`，载荷带 `was_loaded : Bool`（M10.4-WP3 #906）供审计区分。

### 3.6 `workflows.enable`

入参 `{id, enabled: bool}`；`workflows.disable` 不单列命令（spec 只有 `enable`，语义由布尔参数承载）。

- 只改 `enabled` 字段，其余字段值保留（serde 重排不保证字节一致，`revision` 必然变化）。
- 读写路径走 `file_for(id)`（M10.4-WP3 #906）；写后对账同 create，失败回执并保留文件
  （M10.4-WP2 #905）。启用时经 `load_from_registry` 重建 cron 行，禁用时由对账停用
  `sched:cron:` 行（Q3：YAML 是唯一真源，不提供独立写 `wake_schedules` 的入口）。
- 删除/禁用是运行期生效，不等待重启。

### 3.7 workflow 热重载（新建能力）

`WorkflowReloader` 负责「目录 → 注册表 + 触发面」的一次全量对账：

1. 扫描 `data_dir/workflows/*.yaml`，逐文件判定（`WorkflowDirectory.classify`：parse →
   enabled → 冒号 → validator）；单文件失败**保留旧注册**并计入 `skipped`，不中断其余文件。
2. 与 `Engine.workflows` 与 `TriggerManager.@webhook_names` 做三段 diff：新增注册、更新替换、
   消失注销；随后调用既有的 `load_from_registry` 做 cron 对账。
3. `rename` 与重载之间没有事务边界：rename 后进程崩溃，文件已是新内容、内存是旧内容，
   重启后自然一致。运行期重载失败（IO/竞态）回执 `internal` + ledger `workflow.reload_failed`，
   **不回滚文件**——回滚会引入第三份事实，提示用 `config.reload` 或重启收口。
4. 重载只作用于 workflow 面，不跑 `apply_config` 的其余步骤（密钥/插件面不受影响）。
5. `Report` 增加 `entries`（本次扫描的全量条目，M10.4-WP2 #905）——写命令的**写后对账**
   以落点为准：条目 `Loaded` 且已注册、或 `Disabled` 且未注册，且 revision 等于本次写入
   内容的 sha256，才算成功；`DuplicateId` 回 `conflict` 带 `conflicts_with`；其余回
   `internal` 500 并由调用方记 ledger `workflow.not_loaded`
   （载荷 `{workflow_id, event, file, reason}`）。

### 3.8 `runs.list` 状态过滤

入参 `{state?}`：`unfinished`（默认，保持现有行为）| `terminal` | `all`。

- `unfinished`：现状 `unfinished_intents`。
- `terminal` / `all`：新增按 `tasks.kind='run'` 的查询，返回 `{run_id, status, updated_at}`；
  `all` 为两段并集，按 `updated_at` 倒序。
- 终态词集合：`done / failed / stopped / cancelled / interrupted`（`interrupted` 视为待恢复，
  在 `terminal` 中单列 `status`）。

### 3.9 `runs.cancel`

入参 `{run_id, force?: bool}`。

协作式（默认，Q1 A）：

1. run 不存在 → `not_found`；已终态 → `ok_response` 返回当前状态（no-op，幂等）。
2. 登记内存取消标记（不新增列/表，Q2 A），ledger `run.cancel_requested`。
3. 执行循环在每个动作开始前检查标记；命中则不再执行后续动作，当前动作允许跑完
   （不可逆动作不半途打断）。
4. 落终态：`stop_task(run_id)` 写 `status='stopped'`，ledger `run.cancelled`；
   intent 保持 `dispatched`，由 run 终态单独表达中止。

强制档（`force: true`）：

- 直接按 `RunRecovery` 的 fail-closed 路径标 `outcome_unknown`（`record_run_outcome_unknown`），
  ledger `run.cancel_forced`，回执里明写「相位副作用未知，需 RunRecovery 复核」。
- 只在协作式迟迟不停（长动作）时由人显式触发，不作为默认。

跨进程边界：取消标记是进程内状态，重启后由 `resume_interrupted` 的恢复裁决收口；
另一进程持有的 run 不受本进程标记影响（lease 语义不变）。

### 3.10 `runs.replay`

入参 `{run_id}`。语义是「按账本重放已经终态的 run，副作用不重复」，不是「无条件再发一遍」。

前置：

- 原 run 必须终态；`outcome_unknown` → `precondition_failed`，须先由 `RunRecovery` 裁决。
- 原 run 的动作集里，任何 `replay="effectful"` 的动作必须带非空 `idempotency_key`；
  否则 `precondition_failed`（重放会让副作用重复，如发信发两遍）。

执行：

1. 生成新 run id `run:<workflow>:<event_id>:replay:<n>`，`n` 为该 run 的 replay 计数（从 1 递增）。
   新 run 的 payload 记 `{workflow, session, replay_of, attempt}`，会话沿用原 run 冻结的
   `ctx_session`（Q5）。
2. 新建 tasks 行与 intent，`spawn_run` 走原执行路径，`from_phase=0`——重放是**重跑整个 run**；
   已完成的动作不靠 memo 跳过，副作用的唯一防线是 `idempotency_key`（`message.send` 的键按
   event 派生，同 event 重放同键，不会发第二封）。
3. ledger `run.replay_requested`（含操作者）与 `run.replay_started`；重放 run 自身的事件沿用
   现有 `run.*` / `action.*` 族，通过新 run id 区分。

同一 run 连续两次 replay：attempt 递增，副作用仍按幂等键去重；safe 动作重复执行无害。

### 3.11 认证、审计与最小权限

- 写命令一律认证；读命令仅 `sessions.list` 匿名（2026-12-16 收紧裁决 #853，M10.4-WP5 #908
  订正；其余读命令一律要 token，fail-closed）。
- 审计落 ledger，不新建表；操作者标识取命令发起方（IPC hello 的客户端标识 / HTTP token 名），
  记入载荷。
- 本期**不接 approvals**：`Approvals::Center` 尚未装配进 engine，`approval_mode` 是死字段；
  写 workflow 的风险由「DSL 白名单 + 校验拒绝非法内容 + 不可逆动作强制幂等键 + 全量审计」控制。
  审批接线作为独立缺口记 §6，不在本契约内假装已实现。

## 4. 非目标

- 不把 workflow 迁到 SQLite；目录 YAML 仍是唯一事实源。
- 不实现 `accounts.*` 写命令（[#692](https://github.com/ShiningRay/sebas/issues/692)）。
- 不实现 `workflow.agent` 字段与执行上下文派生（[#689](https://github.com/ShiningRay/sebas/issues/689)）；
  本契约的 create/update 对未知顶层字段按 `invalid_argument` 拒绝，不静默丢弃。
- 不改 TUI 渲染与既有 IPC 协议；HTTP 只新增同名路由。
- 不新增数据库表或列。

## 5. 与相关提案的关系

- **#692（账号写命令族）**：同一套写纪律。本契约 §3.1 通则与 §3.7 的「临时文件 → 校验 → 生效 →
  审计」抽成可复用的写计划对象，由 #692 复用；两边不各写一套骨架。
- **#689（workflow.agent）**：字段语义与校验归 #689；本契约不定义，透传也不做，
  等其落地后在 update 的允许字段里增补。
- **#690/#676（M9.1 Web 管理台）**：写命令走 M9.1 建立的共享命令服务层，IPC 与 HTTP 共用一份实现。

## 6. 风险与开放问题

1. **rename 与内存重载之间无事务**：崩溃窗口内文件新、内存旧，靠重启收敛；运行期失败只回执，
   不自动回滚（回滚会制造第二事实源）。
2. **并发写同一文件**：最后 rename 者胜；`if_revision` 乐观锁只降低窗口，不消除。
3. **cancel 标记断电即失**：重启后由 `resume_interrupted` 恢复裁决；强杀档可能产 `outcome_unknown`。
4. **replay 与 memo 的关系**：本契约让重放绕开 memo（新 run id、新键空间），副作用安全完全押在
   `idempotency_key`；因此「effectful 动作无幂等键即拒绝重放」是硬前置，实现不得放宽。
5. **删除是否要软删除**：本期硬删 + 审计；需要找回走文件备份或 git，不做归档目录。
6. **`workflows.list` 的 skipped 原因词表**需与实现同步维护，避免回执出现自由文本。

## 7. 验收

- 七个命令在 IPC 与 HTTP 同名可用，响应形状一致；写命令无 token 401。
- `create`/`update` 的非法 YAML 不落盘、不改内存，错误列表可读。
- 删除/禁用后 cron 行与 webhook 名在运行期即时失效（不重启）。
- `runs.cancel` 中止后终态为 `stopped` 且 ledger 有两个事件；在途动作跑完，不半途中断。
- `runs.replay` 同一 run 重放两次，`message.send` 的幂等键相同、不产生两份外发；
  `outcome_unknown` 的 run 被拒绝重放并给出原因。
- 文档口径与实现一致：ledger 事件名、错误码、字段名以本契约与 `09-admin-protocol.md` 为准。

## 8. 排期

M9.2，4 个实现包 9.5–14 pd，拆包与依赖见 [m9-orchestration-write.md](../plan/wbs/m9-orchestration-write.md)。
