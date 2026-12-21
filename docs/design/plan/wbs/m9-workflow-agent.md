# M9.6 WBS：Workflow 执行 Agent（随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[workflow-exec-agent.md](../../proposals/workflow-exec-agent.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：[#689](https://github.com/ShiningRay/sebas/issues/689)

## 期目标与口径

- **目标**：`workflows/*.yaml` 可选声明 `agent`，cron / webhook / event / account 四条触发路径按它派生执行上下文；
  不写时行为与今天完全一致（落 `main`）；未知 agent 拒绝装载（fail-closed）。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0。
- **周期**：5 个实现包合计 7.5–11.5 pd；与 M9.1–M9.5 共用 M9 周块，按单人容量在 B.2 重排。
- **设计前置**：契约已于 2026-12-11 定稿（[#689 裁决](https://github.com/ShiningRay/sebas/issues/689)）。
- **无管理面前置**：本包不动 `src/admin/`，不依赖 #677；属 orchestration 核心路径。

## 包总览

| 包 | 主题 | 估时 | 前置 |
|---|---|---|---|
| M9.6-WP1 | DSL 字段、Parser 与 Validator 存在性校验 | 2–3 pd | 无 |
| M9.6-WP2 | Engine 单一派生点（`ctx_session_for` + 三处默认值） | 1.5–2.5 pd | WP1 |
| M9.6-WP3 | webhook 会话键按 workflow 派生与提交顺序调整 | 1.5–2 pd | WP1、WP2 |
| M9.6-WP4 | cron / event / account 触发路径与端到端 spec | 2–3 pd | WP2、WP3 |
| M9.6-WP5 | spec §7 与契约文档回写 | 0.5–1 pd | WP4 |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
WP1 ─> WP2 ─> WP3 ─> WP4 ─> WP5
```

## M9.6-WP1 DSL 字段、Parser 与 Validator

- **目标**：`Workflow` 增 `agent : String? = nil`（六参调用零改动）；Parser 读 `agent` 键；
  Validator 对未知 agent 记 `workflow.<id>.agent: unknown agent '<name>'`。
- **范围**：`src/orchestration/dsl/dsl.cr`（record + Parser + Validator）、`spec/orchestration/dsl*`。
- **交付物**：字段、解析、校验错误；空串视同 nil。
- **非目标**：Engine 派生（WP2）；webhook 键（WP3）；disabled/装配状态校验。
- **验收**：合法 / 未知 agent / 缺省三态 spec；尾部默认参保证 `Workflow.new` 六参调用不破；
  `crystal spec`、`make lint`、`make release` 全绿。
- **估时**：2–3 pd。

**交付记录（2026-12-14，#736）**：

- `Workflow` 尾部加 `agent : String? = nil`——六参 `Workflow.new(...)` 调用零改动。
- `Parser.parse_agent`：读顶层 `agent` 键，`strip` 后空串视同缺省。
- `Validator.validate_agent`：`agent` 非空且不在 `agent_names` → 记
  `workflow.<id>.agent: unknown agent '<name>'`，随既有「非法工作流跳过并 fail-logged」
  口径整条拒绝；只校验存在性，disabled/装配状态留运行期。
- `spec/orchestration/dsl_spec.cr` 增 4 例：解析并校验合法、缺省/空串为 nil、未知 agent
  整条拒绝、六参 `Workflow.new` 兼容。
- 验证：该 spec 10 例全绿；全仓 `crystal spec` 除既有
  `spec/tools/command_runner_spec.cr:68`（Windows 环境既有失败，`main` 复现）外 0 failures；
  ameba 675 files 0 issues；`crystal tool format --check` 通过；`--release` 构建通过。

## M9.6-WP2 Engine 单一派生点

- **目标**：`Engine#ctx_session_for` 单一实现；`start` / `run_sync` 的 `ctx_session` 改 `String? = nil`，
  内部 `ctx_session || ctx_session_for(workflow)`；`spawn_run` 与 `resume_interrupted` 沿用 payload 的 session。
- **范围**：`src/orchestration/engine.cr`、`spec/orchestration/engine*`。
- **交付物**：派生方法、默认值变更、显式传参优先。
- **非目标**：webhook 键构造（WP3）。
- **验收**：不写 `agent` 回归仍落 `agent:main:engine:orchestration`；写 `agent: scribe` 落
  `agent:scribe:engine:orchestration`；续跑读 payload 不重算；`fork` 的 `parent_agent_id` 随之。
- **估时**：1.5–2.5 pd。

**交付记录（2026-12-14，#737）**：

- `Engine#ctx_session_for(workflow)`：`agent` 非空 → `agent:<agent>:engine:orchestration`，
  否则 `DEFAULT_CTX_SESSION`（`agent:main:engine:orchestration`），唯一派生点。
- `start` / `run_sync` 的 `ctx_session` 改 `String? = nil`，首行
  `session = ctx_session || ctx_session_for(workflow)`；`spawn_run` 收已解析的会话串；
  `replay` 与 `resume_interrupted` 继续读 payload 的 `session`（历史 run 语义不变）。
- `spec/orchestration/engine_ctx_session_spec.cr` 3 例：缺省落 `agent:main:...`、写
  `agent: scribe` 落 `agent:scribe:...`、显式 `ctx_session:` 覆盖配置（经执行上下文的
  `ToolContext#session_key` 观测）。
- 验证：该 spec + `engine_spec` + `run_replay_spec` 12 例全绿；全仓 `crystal spec` 除既有
  `spec/tools/command_runner_spec.cr:68`（Windows 环境既有失败，`main` 复现）外 0 failures；
  ameba 676 files 0 issues；`crystal tool format --check` 通过；`--release` 构建通过
  （本机 MSYS 无 `make`，等价 `crystal build --release -o bin/sebas.exe src/main.cr`）。

## M9.6-WP3 webhook 会话键

- **目标**：`hook_session_key(name, workflow)` 按 owner 派生；`handle_hook_submission` 先取
  `hook_workflow(name)` 再构造键。
- **范围**：`src/platform/cli/gateway_hooks.cr`、`spec/platform/cli/gateway_hooks*`。
- **交付物**：新键 `agent:<owner>:hooks:webhook:<name>`、调用顺序调整。
- **非目标**：历史键迁移；改五段形状。
- **验收**：写 agent 的 hook 键 agent 段正确；不写仍 `main`；`run_batch_job` 的 channel 段判定不变；
  kind=webhook 查询仍命中。
- **估时**：1.5–2 pd。

**交付记录（2026-12-14，#738）**：

- `GatewayHooks.hook_session_key(name, agent : String? = nil)`：纯函数，agent 段 =
  `agent.presence || "main"`，五段形状 `agent:<owner>:hooks:webhook:<name>` 不变。
- `handle_hook_submission` 先取 `hook_workflow(name)`，再按 `workflow.agent` 派生会话键；
  `run_hooks_batch` 的 channel 段判定（`split(":", 5)[4]`）不受影响。
- `spec/platform/cli/hook_session_key_spec.cr` 3 例：缺省 `main`、写 `agent: scribe`、
  空串视同缺省且五段形状不变；`hooks_e2e_spec` 3 例回归通过（既有 e2e 无会话键断言，
  运行期键由本轮新单测覆盖）。
- 验证：ameba 677 files 0 issues；`crystal tool format --check` 通过；全仓 `crystal spec`
  仅既有 `spec/tools/command_runner_spec.cr:68`（Windows 环境既有失败）1 例；release 构建通过。

## M9.6-WP4 cron / event / account 端到端

- **目标**：`cron_loop` 不传 `ctx_session` 由 Engine 派生；`bus_loop` 的 event/account 触发同样生效；
  端到端 spec 覆盖「写 agent → run 在 owner 上下文」。
- **范围**：`src/orchestration/triggers/triggers.cr`、`spec/orchestration/triggers*`、e2e。
- **交付物**：三条触发路径的派生覆盖、端到端 spec。
- **非目标**：改绑定路由。
- **验收**：cron / event / account 三路径各一条 spec 断言 `ctx_session` agent 段；
  非法 agent 的 workflow 不产生 run。
- **估时**：2–3 pd。
- **交付记录（2026-12-14）**：`triggers.cr` 的 `cron_loop` 与 `bus_loop` 的 event / account
  两个 case 均显式传 `ctx_session: @engine.ctx_session_for(workflow)`——显式传参而非依赖
  Engine 默认派生，避免日后新增触发路径漏派生；webhook 路径沿用 WP3 的
  `fire_webhook(..., ctx_session:)`。新增 `spec/orchestration/triggers_ctx_session_spec.cr`
  4 例：webhook 直接断言 run payload 的 `session`；event / account 经真实 `Bus` +
  `manager.start` 异步跑起来后轮询 `store.task_payload`；cron 用 `register_cron` 把起始时间
  拨到 1 分钟前，按分钟对齐 slot 生成 run id 轮询；第 4 例断言非法 agent 由
  `DSL::Validator.validate` 拒绝（`unknown agent 'ghost'`）。踩坑：`DSL::Trigger` 字段顺序是
  `(type, schedule, source)`，spec 里按 `(type, source, schedule)` 传会静默不匹配、run 永不产生。
  验证：`crystal spec spec/orchestration/triggers_spec.cr spec/orchestration/triggers_ctx_session_spec.cr`
  9 例 0 失败；ameba 678 files 0 issues；`crystal tool format --check` 通过；
  `ruby tools/check_docs.rb` FAIL 0（WARN 58 为既有存档）。

## M9.6-WP5 spec §7 与文档回写

- **目标**：`docs/design/spec/07-orchestration.md` 增 `workflow.agent` 字段与派生规则；契约正文与实现对齐。
- **范围**：`docs/design/spec/07-orchestration.md`、`docs/design/proposals/workflow-exec-agent.md`。
- **交付物**：字段说明、派生规则、安全边界段；WBS 交叉引用。
- **非目标**：其他章节；行号锚（docs 门禁拦截）。
- **验收**：`check_docs` FAIL=0；`verify docs` 改动文件 0 blocker；字段与实现一致。
- **估时**：0.5–1 pd。
- **交付记录（2026-12-14）**：`docs/design/spec/07-orchestration.md` §7.6 增 workflow 字段表
  （含 `agent` 行与 `batch` 行）、执行身份派生规则段（单点 `Engine#ctx_session_for`、四路径、
  hook 键五段、未知 agent 装载拒绝、工具面按 `tools.allow` 裁剪不扩权），`weekly-report`
  示例补 `agent: scribe`；`docs/design/spec/03-core-concepts.md` §3.4 配置树把
  `workflows: [ /* ... */ ]` 展开为带 `agent` 的示例并注明裁剪关系。数字复核：M9.6 五包
  合计 7.5–11.5 pd，M9 期表为 34 包 / 68.5–101 pd（M9.7 入排后口径），WBS 与期表一致；
  文档不写行号锚。门禁：`ruby tools/check_docs.rb` FAIL 0（WARN 58 既有存档）、
  `ruby tools/tests/verify/run.rb docs` 与 `anchors` 退出码 0。
