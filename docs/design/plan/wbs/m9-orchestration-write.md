# M9.2 WBS：编排写命令（v0.7.0）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[orchestration-write-commands.md](../../proposals/orchestration-write-commands.md)
> 里程碑：M9 · v0.7.0（order 9，track main）｜ 提案 issue：[#693](https://github.com/ShiningRay/sebas/issues/693)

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
