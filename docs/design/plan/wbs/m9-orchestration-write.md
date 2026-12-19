# M9.2 WBS：编排写命令（随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[orchestration-write-commands.md](../../proposals/orchestration-write-commands.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：[#693](https://github.com/ShiningRay/sebas/issues/693)

## 期目标与口径

- **目标**：把 spec §9.2 已声明、`src/` 零实现的编排写命令补齐——`workflows.list/create/update/
  delete/enable` 与 `runs.cancel/replay`，外加 `runs.list` 的状态过滤；workflow 仍以
  `data_dir/workflows/*.yaml` 为唯一事实源，写命令产出与手写 YAML 同形。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0。
- **周期**：4 个实现包合计 9.5–14 pd；与 M9.1 共用 M9 周块，周块按单人容量在 B.2 重排。
- **设计前置**：契约已于 2026-12-11 定稿（[#693 裁决](https://github.com/ShiningRay/sebas/issues/693#issuecomment-7605277369)）。
- **共享前置**：四个包都以 M9.1-WP1（共享命令服务，[#677](https://github.com/ShiningRay/sebas/issues/677)）
  为前置——写命令只有一份实现，IPC 与 HTTP 共用。

## 包总览

| 包 | 主题 | kind | 估时 | 前置 |
|---|---|---|---|---|
| M9.2-WP1 | workflows.list 与装载对账 | — | 1–1.5 pd | M9.1-WP1 |
| M9.2-WP2 | workflow 写管线与热重载 | — | 4–6 pd | M9.1-WP1、M9.2-WP1 |
| M9.2-WP3 | runs.cancel | — | 2–3 pd | M9.1-WP1 |
| M9.2-WP4 | runs.replay 与 runs.list 状态过滤 | — | 2.5–3.5 pd | M9.1-WP1、M9.2-WP3 |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
M9.1-WP1 ─┬─> M9.2-WP1 ─> M9.2-WP2
          └─> M9.2-WP3 ─> M9.2-WP4
```

## M9.2-WP1 workflows.list 与装载对账

- **目标**：只读命令先落地，顺带把「目录文件 vs 已装载」的差集暴露出来（Q6），为后续写命令提供
  同一份装载视图。
- **范围**：`src/admin/service/`（新增 workflows 域方法）、`src/admin/ipc/` 与 `src/admin/http/` 接线、
  `src/orchestration/` 装载信息读取（不写盘）。
- **交付物**：`workflows.list` 两段载荷（`workflows[]` 与 `directory{loaded,skipped}`）、
  `skipped.reason` 词表、`revision`（文件 sha256）。
- **非目标**：任何写命令；不引入目录监听或后台轮询。
- **验收**：非法 YAML 出现在 `skipped` 且 `reason` 可读；`revision` 与该文件内容 hash 一致；
  IPC 与 HTTP 返回形状一致；读命令保持匿名。
- **估时**：1–1.5 pd。

## M9.2-WP2 workflow 写管线与热重载

- **目标**：落地 `workflows.create/update/delete/enable` 与 §3.7 的 `WorkflowReloader`——
  「临时文件 → parse/validate → rename → 重载」四步，失败不落盘；让删除/禁用/改型在运行期即时生效。
- **范围**：`src/orchestration/`（Engine 注销、TriggerManager webhook 名重建与 cron 对账）、
  `src/platform/cli/gateway_hooks.cr`（装载复用）、`src/admin/service/`、`src/admin/ipc/`、
  `src/admin/http/`、ledger 事件。
- **交付物**：写命令四件、`WorkflowReloader`、Engine 注册表增量对账、`sched:cron:` 行与
  `@webhook_names` 的注销路径、`workflow.*` ledger 事件、`if_revision` 乐观锁。
- **非目标**：Deep rename 的原子化（文件系统不提供）；软删除；`workflow.agent` 字段（#689）。
- **验收**：非法内容不落盘且错误列表可读；`create` 重名 `conflict`；`delete` 遇到在途 run
  返回 `conflict` 并列出 run id；禁用后 cron 行即时停用、webhook 名即时失效（不重启）；
  重载失败时回执 `internal` 并记 `workflow.reload_failed`。
- **估时**：4–6 pd。

## M9.2-WP3 runs.cancel

- **目标**：协作式取消为主 + `force` 第二档（Q1/Q2）：动作边界检查取消标记，终态 `stopped`，
  ledger 记 `run.cancel_requested` / `run.cancelled`（强制档 `run.cancel_forced`）。
- **范围**：`src/orchestration/engine.cr`（执行循环检查点）、`runs_view.cr`、`src/admin/service/`、
  两种传输接线、`store` 既有 `stop_task` / `record_run_outcome_unknown` 复用。
- **交付物**：取消标记注册表、动作边界检查、终态落库与 ledger 事件、对已终态 run 的幂等回执。
- **非目标**：中断正在执行的动作；跨进程取消（lease 语义不变）；新增状态或列。
- **验收**：取消后不再开始新动作、当前动作跑完；终态 `stopped`；重复取消 no-op；
  `force:true` 走 `outcome_unknown` 且回执明写副作用未知；已终态 run 返回当前状态。
- **估时**：2–3 pd。

## M9.2-WP4 runs.replay 与 runs.list 状态过滤

- **目标**：让已终态 run 可被发现（`state` 过滤）并可重放（新 attempt、幂等键去重）。
- **范围**：`src/orchestration/`（replay attempt 生成与执行入口）、`store`（按 `tasks.kind='run'`
  的终态查询）、`runs_view.cr`、`src/admin/service/`、两种传输接线。
- **交付物**：`runs.list {state}` 三档、`runs.replay` 前置校验（终态、`effectful` 动作必须带
  `idempotency_key`、`outcome_unknown` 拒绝）、attempt 递增与 run id 形状、ledger 两事件。
- **非目标**：重放中途的 partial replay（本期整 run 重跑）；修改 `RunRecovery` 的裁决规则。
- **验收**：同一 run 重放两次不产生两份 `message.send`（同幂等键）；`outcome_unknown` 被拒并
  给出原因；无幂等键的 effectful 动作被拒；`state=all` 能列出已终态 run。
- **估时**：2.5–3.5 pd。

## 交付记录

### M9.2-WP1 workflows.list 与装载对账（#708，2026-12-13）

- 新增 `src/orchestration/workflow_directory.cr`：`Status`（Loaded/Disabled/ParseError/Invalid/
  DuplicateId/Unreadable，`reason` 与契约词表一一对应）与 `scan(dir, agent_ids)`——单次判定
  六种结果，返回 `Entry{file, status, workflow, revision, errors}`；`revision` 为文件内容 sha256，
  `unreadable` 无 revision。目录不存在返回空数组（无 workflow 部署时行为不变）。
- 网关装载改为复用同一判定：`GatewayHooks#load_workflows` 由 `scan` 驱动，Loaded 才 `register`，
  其余按状态 log（warn/error），不再有第二套 parse/validate 口径。
- 新增 `src/admin/service/workflows.cr`：`Workflows.list(data_dir, agent_ids, registered_ids?)`
  返回两段载荷；`registered_ids` 由网关注入（`Engine#workflows.keys`），未注入时取扫描
  Loaded 集合，保证只读传输与测试场景自洽。`workflows[]` 只列已装载的 id，`directory.loaded`
  始终是扫描真值——两者可不同，正是对账要暴露的差集。
- 接线：`Commands` 增 `workflows.list`（读命令，匿名）、`workflow_ids_getter` setter 与分派；
  IPC `dispatch` 并入读命令分支；HTTP `COMMAND_ROUTES` 增 `GET /api/v1/workflows.list`；
  网关装配在 `load_workflows(@engine)` 之后注入 `->{ @engine.workflows.keys }`。
- 契约回写：`09-admin-protocol.md` §9.3 命令表 13 → 14 条。
- 验证：`spec/admin/workflows_list_spec.cr` 五例（六种判定与 revision=sha256、两段载荷与
  reason 词表、`registered_ids` 只过滤 `workflows[]`、命令服务可识别且读命令匿名、目录不存在空态）；
  `spec/admin/service_spec.cr` 新增双传输例（同一用例起 IPC 与 HTTP，断言
  `workflows.list` 载荷逐字段相等、`directory.loaded` 为 `["spec-flow"]`）；
  `spec/admin/` + gateway + DSL 合计 331 examples, 0 failures。全量门禁见 PR。
- 未做（本包范围外）：写命令与热重载（WP2）、`runs.cancel`（WP3）、`runs.replay`（WP4）。

### M9.2-WP2 workflow 写管线与热重载（#709，2026-12-13）

- 新增 `src/orchestration/reload/workflow_reloader.cr`：一次全量对账——`WorkflowDirectory.scan`
  结果经 `classify` 分成「可装载 / 基线 revision / 文件映射 / skipped / retained」，
  与 `Engine#workflows` 做三段 diff（新增注册、revision 变化替换、消失注销），随后
  `TriggerManager#reload!` 重建触发面。
  - 单文件失败**保留旧注册**：文件仍在但 parse/validate 失败时只计入 `skipped`；
    显式 `enabled: false` 属禁用语义，照常注销并停用 `sched:cron:` 行。
  - `Report{added, updated, removed, skipped, failed}` 作为回执与日志口径；
    `failed` 只在重载自身异常（IO/竞态）时出现，不回滚已 rename 的文件。
- `Engine#unregister`（消失注销）、`TriggerManager#reload!`（清空 `@webhook_names` 后按注册表
  重建，workflow 删除/改型后旧 webhook 名即时失效；cron 行沿用既有 stale 对账停用）。
- 新增 `src/admin/service/workflow_writer.cr`：四写命令共用一条写盘管线——
  `parse_workflow` + `Validator.validate`（失败不落盘）→ 同目录 `.tmp` 写入并 `flush/fsync`
  → `rename` → `reload`。
  - `create`：id 取 YAML 字段；文件或注册表已有同 id → `conflict`；成功 201。
  - `update`：源内 id 必须等于入参（改 id 走 delete + create）；`if_revision` 与当前文件
    sha256 不一致 → `conflict`。
  - `delete`：文件不存在或未装载 → `not_found`；`Store#unfinished_runs_for` 非空 →
    `conflict` 且载荷带 `run_ids[]`。
  - `enable`：YAML 唯一真源，重写 `enabled` 字段后走同一管线；启用/禁用即时生效。
  - 重载失败回执 `internal`（500）并记 `workflow.reload_failed`，文件不回滚；成功路径记
    `workflow.created/updated/deleted/enabled/disabled`（ledger task id `workflow:<id>`）。
- 接线：`Commands` 四命令进 `COMMANDS` 与 `AUTH_REQUIRED`（写命令要 token）、`workflow_writer`
  setter 与分派；HTTP `COMMAND_ROUTES` 增四条 POST；网关 `wire_workflow_writer` 装配
  重载器与写命令，agent 白名单取 `Config::CURRENT`（热更新可见）。
- 验证：`spec/orchestration/workflow_write_spec.cr` 十例——create 落盘并启用 cron 行、非法内容
  400 且不落盘、重名 409、`if_revision` 409/匹配替换、源内 id 不符 400、在途 run 409 列 run id
  且清障后可删（文件消失、注册注销、cron 行停用）、webhook 名删除即时失效、禁用/启用往返、
  解析失败保留旧注册、重载失败 500 不回滚并记 `workflow.reload_failed`；
  `spec/orchestration/workflow_write_spec.cr` 十例全绿，`ameba` 0 issues，`format --check` 通过。
- 未做（本包范围外）：`runs.cancel`（WP3）、`runs.replay` 与状态过滤（WP4）、软删除、
  `workflow.agent` 字段（#689）、Deep rename 原子化。

### M9.2-WP3 runs.cancel（#710，2026-12-13）

- 新增 `src/orchestration/run_cancellations.cr`：进程内取消标记（`Set` + `Mutex`，不新增库列/表）。
  `request` 返回是否新登记（重复请求幂等）、`cancelled?` 供执行循环查询、终态后 `clear` 防泄漏。
- `Engine` 增 `cancellations` 命名参数与 getter（缺省自建，既有构造方行为不变）：
  `execute_phases` 在每个动作开始前查标记，命中即 `stop_cancelled_run`——清标记、`stop_task`
  落 `stopped`（result 带 `phase`）、ledger `run.cancelled`，intent 保持 `dispatched`；
  正常跑完也清标记。取消只拦「后续动作」，当前动作跑完（不可逆动作不半途打断）。
- 新增 `src/admin/service/run_cancel_writer.cr`：`cancel(run_id, force)`——不存在 404；
  已终态（done/failed/stopped/cancelled）幂等回当前状态、不登记不记账；协作式为登记标记 +
  ledger `run.cancel_requested`，回执 `cancel_requested` 并说明「当前动作跑完、下一动作边界停」；
  `force:true` 走 `RunRecovery.unknown_result` → `record_run_outcome_unknown`（状态保持 running，
  交 RunRecovery 裁决）+ ledger `run.cancel_forced`，回执 `outcome_unknown` 明写「相位副作用
  未知，需 RunRecovery 复核」；标记失败回 409。
- 接线：`Commands` 增 `runs.cancel`（`AUTH_REQUIRED` 写命令）与 `run_cancel_writer` setter；
  HTTP `COMMAND_ROUTES` 增 `POST /api/v1/runs.cancel`；网关在构造引擎前建共享
  `RunCancellations` 实例（`cancellations:` 传入 Engine），`wire_run_cancel` 装配命令面。
- 验证：`spec/orchestration/run_cancel_spec.cr` 五例——动作中登记取消后下一动作不开始、
  终态 `stopped`、ledger 有 `run.cancelled`、标记被清理；执行前已登记则零动作直接 stopped；
  404 与已终态幂等；协作取消登记并只记一次账；force 标 `outcome_unknown` 且回执明写副作用未知。
  相关域 `spec/orchestration/{run_cancel,engine,workflow_write}_spec.cr` + `spec/admin/`
  合计 331 examples, 0 failures；`ameba` 652 files 0 issues；`format --check` 通过；
  `check_docs.rb` FAIL 0。
- 未做（本包范围外）：中断正在执行的动作（进程内无可抢占点）、跨进程取消；
  `runs.replay` 与 `runs.list` 状态过滤（WP4）。

### M9.2-WP4 runs.replay 与 runs.list 状态过滤（#711，2026-12-13）

- `RunsView` 增 `state` 三档：`unfinished`（缺省，沿用 intent 对账口径，只列未结 intent）、
  `terminal`（`tasks.kind='run'` 且状态属 done/failed/stopped/cancelled/interrupted）、
  `all`（两者合并）。终态档返回 `{run_id, status, updated_at}`，按 `updated_at` 倒序；
  词表进 `STATES`/`DEFAULT_STATE`，非法值 HTTP 400、IPC `error_response`，`RunsView#list`
  自身也抛 `ArgumentError`（谁先到都拦）。
- `Store` 增 `RunRow` 与 `terminal_runs`/`all_runs`：按 `tasks.kind='run'` 查状态，终态词表
  收敛为常量 `TERMINAL_RUN_STATUSES`（含 `cancelled`/`interrupted`）。
- `Engine#replay(workflow, run_id, replay_of, attempt, trigger_event_id, ctx_session)`：
  新 run id 形状 `run:<workflow>:<event>:replay:<attempt>`，payload 记 `replay_of`/`attempt`，
  走 `record_intent → create_task → spawn_run`。**幂等键作用域取原触发**：`action_args` 把
  `${trigger.event_id}` 展开成原事件的 `trigger_scope_for(原 id)`，非 effectful 动作第二次
  重放命中已完成键时直接复用上次 run（幂等）；effectful 动作的键必须在 workflow 里显式写
  `idempotency_key`，由 writer 前置拦下。
- 新增 `src/admin/service/run_replay_writer.cr`：前置校验顺序固定——不存在 404；
  `outcome_unknown` 412（交 RunRecovery 裁决，重放会叠加副作用）；非终态 409（「requires a
  terminal run」）；状态 `interrupted` 409（恢复路径先收口）；workflow 未注册 412；
  effectful 动作缺 `idempotency_key` 412 并列出动作列表。attempt 由既有 `:replay:` intent
  数递增（重启后仍准确）；ledger 记 `run.replay_requested`（含 `replay_run_id`/`attempt`/
  `operator`）与 `run.replay_started`（含 `replay_of`/`attempt`），回执
  `{run_id, replay_of, attempt, status:"started"}`。
- 接线：`Commands` 增 `runs.replay`（`AUTH_REQUIRED` 写命令）与 `run_replay_writer` setter；
  IPC `runs.list` 透传 `state` 字段并校验；HTTP `runs.list` 读 `?state=` 非法 400、
  `COMMAND_ROUTES` 增 `POST /api/v1/runs.replay`；网关 `wire_runs_view`（`RunsView` 同时注入
  IPC 与 HTTP）与 `wire_run_replay`（共享 `Engine` + ledger lambda）装配。
- 验证：`spec/orchestration/run_replay_spec.cr` 五例——非终态 409 / `outcome_unknown` 412 /
  effectful 缺键 412 / 同一 run 重放两次：两次 run id `:replay:1`、`:replay:2` 均 done、
  `message.send` 只发生一次（幂等键 `notify:evt-1`）且 ledger 两事件齐全 / 列表三档与非法
  state 抛错。`spec/orchestration/{run_replay,runs_view,workflow_write,run_cancel}_spec.cr`
  合计 18 examples, 0 failures；`runs_view_spec` 补 HTTP `?state=terminal` 200（`updated_at`
  非空）、`?state=bogus` 400 与 IPC 带/不带 state 两例。全量门禁：`crystal spec` 2072
  examples 0 failures 0 errors（11 pending 为既有真机/平台跳过）、`ameba` 654 files 0 issues、
  `format --check` 通过、`check_docs.rb` FAIL 0；§9.3 命令表同步为 21 条并补 `runs.list`
  state 与 `runs.replay` 前置条件。
- 未做（本包范围外）：中断正在执行的 run 后重放（`interrupted` 先交恢复收口）；跨进程
  重放；重放中途的 partial replay（整 run 重跑）。
