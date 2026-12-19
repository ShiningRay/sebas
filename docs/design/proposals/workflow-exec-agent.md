# Workflow 执行 Agent 契约：`workflow.agent`

> 状态：**accepted-design**（2026-12-11，[#689 裁决](https://github.com/ShiningRay/sebas/issues/689#issuecomment-7609936621)）
> 排期：M9.6（随 v0.6.0 交付，order 9），5 个实现包 7.5–11.5 pd
> 工作包：[m9-workflow-agent.md](../plan/wbs/m9-workflow-agent.md)

## 1. 背景

cron 与 webhook 触发的 workflow 只能以 `main` 身份执行：`hook_session_key(name)` 硬编码
`agent:main:hooks:webhook:<name>`；`cron_loop` 调 `Engine#start` 不传 `ctx_session`，落默认
`agent:main:engine:orchestration`。`Workflow` 记录无 agent 字段。执行身份不是装饰：`Tools::ToolContext`
与 `fork` 的 `parent_agent_id` 都从 `ctx_session` 取。

## 2. 裁决要点

1. 字段：顶层可选 `agent : String?`，缺省 nil 即落 `main`（存量行为不变）。
2. 未知 agent 拒绝装载（fail-closed），只校验存在性。
3. hook 会话键不迁移，新键 `agent:<owner>:hooks:webhook:<name>`。
4. event / account 触发器同派生；派生点只写在 `Engine` 一处。
5. 首期不做 workflow→agent 白名单；安全基线 = agent 自己的 `tools.allow`。

## 3. 字段与解析

```crystal
record Workflow, id : String, description : String, enabled : Bool,
  trigger : Trigger, actions : Array(Action),
  batch : ::Sebas::Sessions::Scheduling::SessionPolicyConfig?,
  agent : String? = nil
```

```yaml
id: digest-daily
agent: scribe        # 可选；省略即 main
trigger: { type: cron, schedule: "0 9 * * *" }
```

- `agent` 去空白后为空串视同 nil（不产生 `agent::` 键）。
- 解析：`Parser` 读 `agent` 键；未知键仍按既有严格规则拒绝。

## 4. 派生点（单一来源）

```crystal
DEFAULT_CTX_SESSION = "agent:main:engine:orchestration"

def ctx_session_for(workflow : DSL::Workflow) : String
  owner = workflow.agent.try(&.strip).presence
  owner ? "agent:#{owner}:engine:orchestration" : DEFAULT_CTX_SESSION
end
```

- `start` / `run_sync` 的 `ctx_session` 参数改 `String? = nil`，内部取 `ctx_session || ctx_session_for(workflow)`。
- `spawn_run` 与 `resume_interrupted` 沿用 payload 里持久化的 `session`（续跑同上下文），不重新派生。
- `fire_webhook` 继续显式传 hook 会话键，优先级高于派生。

## 5. webhook 键

`hook_session_key(name, workflow)`：`owner = workflow.try(&.agent).try(&.strip).presence || "main"`，
返回 `agent:<owner>:hooks:webhook:<name>`。`handle_hook_submission` 把 `hook_workflow(name)` 提前到构造
`session_key` 之前。段形状仍五段，`run_batch_job` 的 channel 段判定不变。

## 6. 校验

`Validator.validate(workflow, agent_names)` 增一条：`workflow.agent` 非空且不在 `agent_names` →
`workflow.<id>.agent: unknown agent '<name>'`，随既有「非法工作流跳过并 fail-logged」口径整条拒绝装载。

## 7. 安全边界

- workflow 声明的 agent 以**该 Agent 自己的** `agents.<id>.tools.allow` 裁剪工具面
  （`Tools::Registry#restrict_to`），不因 workflow 声明而获得额外工具。
- 不引入 `message_agent` 等跨 Agent 调用（`KNOWN_TOOLS` 不变）。
- 只允许声明已存在的 Agent；不存在即装载失败，不静默落回 main。

## 8. 非目标

- workflow→agent 的「允许使用」白名单（另立提案）。
- 跨 Agent 工具提权、运行期切换身份。
- 历史 hook 会话键迁移（不迁移，按 channel 段可查）。
- 改绑定路由（`BindingRule` 与执行身份解耦不变）。

## 9. 验收

- 不写 `agent`：run 的 `ctx_session` 仍为 `agent:main:engine:orchestration`（回归）。
- 写 `agent: scribe`：cron 与 webhook 两条路径的 `ctx_session` agent 段均为 `scribe`。
- 未知 agent：装载失败且错误定位到 `workflow.<id>.agent`；不产生 run。
- hook 键：`agent:<owner>:hooks:webhook:<name>`，五段形状不变。
- event / account 触发同派生；`fork` 的 `parent_agent_id` 随之为 owner。
- `crystal spec` / `make lint` / `make release` 全绿；`check_docs` FAIL=0。

## 10. 风险

| 风险 | 处置 |
|---|---|
| 存量配置误加 agent 导致身份漂移 | 纯增量可选字段；不写即 main，回归 spec 钉死 |
| hook 历史会话键变化 | 不迁移；查询按 channel 段（kind=webhook）仍命中 |
| 声明任意已存在 agent 扩大攻击面 | 工具面按该 agent 的 `tools.allow` 裁剪；白名单留待后续 |
| 派生逻辑分散导致 cron/webhook 不一致 | 派生点只在 `Engine#ctx_session_for` 一处 |
