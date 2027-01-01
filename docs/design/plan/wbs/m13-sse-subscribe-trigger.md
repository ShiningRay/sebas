# development-plan M13.5 · SSE 订阅触发器：`trigger.type: sse` 持续唤起 Agent（6.5–9.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M13 主期](m13-self-update.md) ｜ [M13.1](m13-context-inspector.md) ｜ [M13.2](m13-workflow-agent-turn.md) ｜ [M13.3](m13-thinking-config.md) ｜ [M13.4](m13-file-tools.md)
> 契约：[sse-subscribe-trigger.md](../../proposals/sse-subscribe-trigger.md)；Proposal [#1314](https://github.com/ShiningRay/sebas/issues/1314) accepted-design；
> 期子卡：[#1323](https://github.com/ShiningRay/sebas/issues/1323)；工作包 #1324–#1328。

## 1. 范围与裁决

M13 子期 M13.5，Automation order `[13, 5, n]`，排在 M13 主期 `[13, 0, n]` 与 M13.1–M13.4 之后；
五个实现工作包合计 6.5–9.5 pd（WP1 → WP2 → WP3；WP4 与 WP3 可并行；WP5 收口）；期子卡 #1323（`kind:tracking`）不计实现包数或 pd。
不改变当前 active 主线（仍为 M11），M13 标题与 `order: 13` / `track: main` 不变；v0.11.0 发版须等 M13 清零并过 m13-gate。

- Q1：`trigger.type: sse` + `source`（绝对 http(s) URL）+ 嵌套 `sse` 子段；`Trigger` record 新增 `sse : TriggerSse?` 一个字段。
- Q2：bearer token 只存 vault 命名空间 `triggers/sse/<wf_id>/token`，YAML 只写 `auth.type`；`?token=` 进 URL 不禁止，
  但 `workflows.list` 载荷与日志对 query 强制脱敏（`workflows.get` 为编辑真源原样）。
- Q3：复用 MCP `DestinationGuard` 默认拒私网 / 回环 / 链路本地且不跟随 3xx，`allow_private: true` 显式放行；
  远程明文 http 另须 `allow_insecure_http: true`，回环明文不受此限。
- Q4：投递走 admission；容量满时断开连接、退避后带 `Last-Event-ID` 重连让服务端重放，无 `id:` 时 warn 计数。
- Q5：payload 为 JSON 信封 `{event, id, data}`；`sse.payload: data` 可选只给 `data`。
- Q6：与 #1313 的共用件由本案先建（`trigger_cursors` 表、会话键族 `agent:<owner>:triggers:<type>:<wf_id>`、
  `agent.turn` `input` 键与 memo 旁路），#1313 若后续通过须对齐、不再重排 WP4。
- Q7：v1 只打 info / warn 日志 + `runs.list`，不加 `triggers.status`。
- Q8：有 `id:` 且 `resume: true` 时至少一次 + 去重，无 `id:` 时至多一次，不承诺恰好一次；`idle_timeout` 缺省 90 s，`retry:` 夹在 `[initial, max]`。

非目标：WebSocket 触发器、通用 `${trigger.*}` 插值、合并三处既有 SSE 读取器、`triggers.status` 命令、新增 `sessions.kind`、共享同一 URL 的连接。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #1274（M13.2-WP1） | WP1 / WP3 / WP4 开工前 | WP1、WP4 同改 `src/orchestration/dsl/dsl.cr`；WP3 同改 `src/orchestration/run_session.cr`；对 WP4 另是语义前置（`agent.turn` 白名单与键闭集本体）；原生 `blocked_by` |
| #1275（M13.2-WP2） | WP4 开工前 | 语义前置：Engine `agent.turn` 分支与 `AgentTurnRequest`；原生 `blocked_by` |
| #1276（M13.2-WP3） | WP3 / WP4 开工前 | WP3 同改 `src/platform/cli/gateway_dispatch.cr` 与 Gateway 接线文件（文件冲突前置）；WP4 语义前置（runner 写 `user` transcript 的 prompt 来源）；原生 `blocked_by` |
| #1324 → #1325 → #1326 | 按 DAG | 本子期前序 WP，原生 `blocked_by` 见 §4 |
| #1324 → #1327 | 按 DAG | WP4 与 WP3 并行，共用 WP1 产物；原生 `blocked_by` 见 §4 |

`Automation.external` 为空。外部实测见 [risks.md](../risks.md) E.1-41，不写 `Automation.external`。
所有前置均写 GitHub 原生 `blocked_by` 并回读；正文「依赖」只是人读镜像。

## 3. 工作包

### M13.5-WP1 DSL `trigger.type: sse` 与 `TriggerSse` 校验（1–1.5 pd，#1324）

- 目标：白名单加 `sse`，`source` 为绝对 http(s) URL，新增强类型 `TriggerSse` 子段与装载期校验（键闭集、范围、
  目标网段与 scheme 护栏、凭据形态），给出订阅指纹；`workflows.list` 载荷对 URL query 脱敏。
- 范围：`src/orchestration/dsl/dsl.cr`（白名单、`Trigger` record 加字段）、新 `src/orchestration/dsl/trigger_sse.cr`
  （`TriggerSse` 与 `TriggerSseConfig.parse/validate`，仿 `trigger_security.cr`；护栏复用 `DestinationGuard.parse_url`）、
  `src/orchestration/workflow_directory.cr`（冒号规则回归断言）、`src/admin/service/workflows.cr`（列表脱敏）、
  spec `spec/orchestration/trigger_sse_spec.cr` 与既有 dsl / security / workflows_list spec 更新。
- 交付物：解析与校验、强类型投影、护栏与指纹、列表脱敏、契约 §4 落地段注记。
- 依赖：跨期文件冲突前置 #1274（原生 `blocked_by`，`order [13, 5, 1]`）。
- 验收：契约 §9 E1–E4。
- Automation scope：`src/orchestration/dsl/`、`src/orchestration/workflow_directory.cr`、`src/admin/service/workflows.cr`、
  `spec/orchestration/`、`spec/admin/`、契约文档。

### M13.5-WP2 `SseParser` 与 `SseSubscriber`（2–3 pd，#1325）

- 目标：纯函数解析器与长连接订阅器——WHATWG 切事件、标准库 `HTTP::Client` block 形式流式建连、`Last-Event-ID` 续传、
  `id:` 去重、指数退避重连、空闲判死、单事件上限与停止；对 Engine / Store / Gateway 零依赖，外部能力经注入 `Proc` 接入。
- 范围：新 `src/orchestration/triggers/sse_parser.cr`、新 `src/orchestration/triggers/sse_subscriber.cr`；
  spec `spec/orchestration/triggers/sse_parser_spec.cr`、`sse_subscriber_spec.cr`（进程内 `HTTP::Server` 假源）。
- 交付物：解析器、订阅器与注入接口（`token_provider` / `dedup` / `cursor` / `generation` / `deliver`）、假源 spec、契约 §5 落地段注记。
- 依赖：M13.5-WP1（#1324），`order [13, 5, 2]`。
- 验收：契约 §9 E5–E9。
- Automation scope：两个新文件、`spec/orchestration/`、契约文档。

### M13.5-WP3 投递接线、`trigger_cursors`、凭据 CLI、对账重载与背压（1.5–2 pd，#1326）

- 目标：把订阅器接进网关——游标表、归属会话键、三处闭集扩展、`run_batch_job` triggers 分支逐事件 `engine.start`、
  触发正文 memo 旁路（sse / webhook / event 三路）、vault 凭据与 CLI、`TriggerManager` 对账重载与并发上限、容量满断连背压、日志脱敏。
- 范围：`schema_migrations.cr` 与新 `trigger_cursor_store.cr`；`run_session.cr` / `run_end_compaction.cr` / `envelope.cr` /
  `session_query_store.cr` 的闭集扩展；新 `gateway_triggers.cr` 与 `gateway_dispatch.cr` 分支；`gateway_hooks.cr` 与 `triggers.cr` 的 memo 旁路；
  新 `trigger_secret_store.cr` 与 `trigger_token_command.cr`（`cli.cr` 注册）；对应 spec。
- 交付物：游标表与 store、会话键派生与闭集扩展、triggers 分支与装配、memo 旁路、凭据 store 与 CLI、对账重载与上限、日志脱敏、契约 §6 落地段注记。
- 依赖：M13.5-WP1（#1324）、M13.5-WP2（#1325）、跨期文件冲突前置 #1274、#1276（均原生 `blocked_by`，`order [13, 5, 3]`）。
- 验收：契约 §9 E10–E13。
- Automation scope：见卡面（store / keys / cli / orchestration / sessions 的具体文件与对应 spec 目录、契约文档）。

### M13.5-WP4 `agent.turn` 可选 `input` 键与触发正文 memo 读取（1–1.5 pd，#1327）

- 目标：`agent.turn` 的 `args` 增可选 `input`（含 `${trigger.content}` 占位），执行时从 `trigger_payload:<event_id>` memo 取正文，
  以 `<untrusted_trigger_input>` 包裹附在 `prompt` 之后；缺 memo fail-closed；不带 `input` 时与 M13.2 契约逐字节一致。
- 范围：`src/orchestration/dsl/dsl.cr`（`validate_actions` 键闭集）、`src/orchestration/engine.cr`（`agent.turn` 分支读 memo、包裹与截断）；
  spec 新增 `spec/orchestration/agent_turn_input_spec.cr`；回写 `workflow-agent-turn.md` §2.2 / §4.1 并追加修订记录。
- 交付物：`input` 键校验、memo 读取与包裹、截断与 fail-closed、对照 spec、两份契约文档回写。
- 依赖：M13.5-WP1（#1324，同改 `dsl.cr`）、M13.2 的 #1274 / #1275 / #1276（语义前置；均原生 `blocked_by`，`order [13, 5, 4]`）。
- 验收：契约 §9 E14–E15。
- Automation scope：`src/orchestration/dsl/dsl.cr`、`src/orchestration/engine.cr`、`spec/orchestration/`、两份契约文档。

### M13.5-WP5 端到端与故障注入独立验收、spec / skill 回写与 m13-gate 增补（1–1.5 pd，#1328）

- 目标：真实 Validator + Engine + Gateway 装配 + 脚本化 Provider + 进程内假 SSE 源覆盖 E1–E16 与故障注入矩阵；
  回写 spec / skill / roadmap / CHANGELOG 与 m13-gate 证据；复核与 #1313 共用件的口径已按契约落地并留回链评论。
- 范围：新 `spec/orchestration/sse_trigger_e2e_spec.cr`、`sse_trigger_fault_spec.cr`、`spec/platform/cli/sse_trigger_wiring_spec.cr`；
  `docs/design/spec/07-orchestration.md`、`06-session-memory.md`、`09-admin-protocol.md`、`13-module-layout.md`、`14-roadmap.md`、
  `docs/skills/sebas-cli/SKILL.md`、`docs/design/review/m13-gate.md` M13.5 段、`CHANGELOG.md`。
- 交付物：端到端与故障注入 spec、文档回写、m13-gate M13.5 段、契约实测状态标注、#1313 回链评论链接。
- 依赖：M13.5-WP1–WP4（#1324–#1327，均原生 `blocked_by`，`order [13, 5, 5]`）。
- 验收：契约 §9 E16 并独立复核 E1–E15；`check_docs.rb` FAIL=0；标准四条、verify docs/anchors、两平台 CI 全过；WP5 未过不得打 v0.11.0 tag。
- Automation scope：三个 spec 文件、六份文档、`CHANGELOG.md`。

## 4. DAG 与开工三闸

```text
#1324（WP1）→ #1325（WP2）→ #1326（WP3）──────────────┐
#1324（WP1）→ #1327（WP4）─────────────────────────────┤
                                                      ▼
                                              #1328（WP5）
#1274 ─→ #1324 / #1326 / #1327     #1276 ─→ #1326 / #1327     #1275 ─→ #1327
```

- 全部前置均为 GitHub 原生 `blocked_by`（经专用端点写入并回读）；正文「## 依赖」只作人读镜像。
- 期子卡 #1323 挂 Proposal #1314（sub-issue），五张 WP 挂 #1323（sub-issue）；#1314 不挂 WP 前置。
- 只有 active milestone（当前为 M11，之后依次 M12、M13）、前置完成证据、外部依赖三项均满足才可认领；
  本文件不指令 Implementer 开工，也不改变 active 主线。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑 `ruby tools/check_docs.rb` FAIL=0、
  verify docs 与 anchors；两平台 CI 全过（macOS 腿暂停期间口径）。
- 含 `src/` 改动的 WP PR 须同时改 `spec/` 与 `docs/`（各 WP scope 已预置契约文档路径，实现者只需回写本包落地段，
  不得靠虚假「无行为变更」豁免）。
- WP5 把 E1–E16 逐项映射到证据并写入 `docs/design/review/m13-gate.md` 的 M13.5 段；允许明确「未实测」，不许编证据；
  v0.11.0 发版仍须等 M13 全部子期清零。
- No-Go：私网 / 远程明文目标未声明即建连；凭据出现在 YAML、日志或 `workflows.list` 载荷；重放同 `id:` 产生第二个 run；
  `stop` 或删除 workflow 后仍投递；`input` 缺 memo 仍调 provider；不带 `input` 的 `agent.turn` 行为变化；既有四类触发零变化回归失败；未过 WP5。

## 6. 风险

- **长连接读取行为未实测**：标准库 `HTTP::Client` 对 SSE 的 chunked 读取、`read_timeout` 粒度、代理后半开连接均为推演（E.1-41），
  WP2 须用假源覆盖并把三平台差异如实记录。
- **交付语义依赖服务端**：无 `id:` 的源断线窗口内丢事件、容量满断连后无法重放，只能计数告警；契约不承诺恰好一次。
- **提示注入**：事件正文不可信，包裹 + `tools.allow` 衰减 + 无人值守审批默认 deny 是三道防线，不承诺模型不被注入。
- **与 #1313 的对齐成本**：共用件由本案定名；#1313 若通过须改其草案的 `tails` 键族等口径，WP5 留回链评论但不替其裁决。
- **`input` 截断**：事件正文可到 64 KiB 而 `input` 上限 12288 字节，超限截断并标注；需要全文的场景应落 `memory.save` 或走插件。
