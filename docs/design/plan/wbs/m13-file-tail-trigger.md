# development-plan M13.6 · 文件 tail 触发器：`trigger.type: file` 像 `tail -F` 一样持续唤起 Agent（4.5–6 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M13 主期](m13-self-update.md) ｜ [M13.1](m13-context-inspector.md) ｜ [M13.2](m13-workflow-agent-turn.md) ｜ [M13.3](m13-thinking-config.md) ｜ [M13.4](m13-file-tools.md) ｜ [M13.5](m13-sse-subscribe-trigger.md)
> 契约：[file-tail-trigger.md](../../proposals/file-tail-trigger.md)；Proposal [#1313](https://github.com/ShiningRay/sebas/issues/1313) accepted-design；
> 期子卡：[#1330](https://github.com/ShiningRay/sebas/issues/1330)；工作包 #1331–#1334。

## 1. 范围与裁决

M13 子期 M13.6，Automation order `[13, 6, n]`，排在 M13 主期 `[13, 0, n]` 与 M13.1–M13.5 之后；
四个实现工作包合计 4.5–6 pd（WP1 → WP2 → WP3 → WP4）；期子卡 #1330（`kind:tracking`）不计实现包数或 pd。
不改变当前 active 主线（仍为 M11），M13 标题与 `order: 13` / `track: main` 不变；v0.11.0 发版须等 M13 清零并过 m13-gate。

- Q1：`trigger.type: file` + `source`（绝对路径）+ 嵌套 `tail` 子段；`Trigger` record 新增 `tail : TriggerTail?` 一个字段，为 `mode: watch` 留位。
- Q2：投递走 admission；容量满时暂停读取、恢复后从游标继续（文件持久，不丢不重）；不复制 `run_hooks_batch` 占 Pool worker 的分支。
- Q3：正文进 Agent 走 `agent.turn` `input` 键 + memo 旁路，归 M13.5-WP4（#1327）不重排；本案只在 file 分派分支写 memo。
- Q4：`from` 缺省 `end`，`persisted` 无游标报错，停机积压超 `max_backlog_bytes` 跳 EOF 并告警。
- Q5：新增配置 `triggers.file_roots` 允许根列表，声明即 fail-closed 白名单；未配置时只拒 `SEBAS_HOME` 目录与非常规文件；
  文件不存在首次 info、之后只在 `gen` 变化时 warn。
- Q6：v1 只打 info / warn 日志 + `runs.list`，不加 `triggers.status`。
- Q7：按 M13.5 契约 §7.1 口径（`input` ≤ 12288、`prompt` + `input` ≤ 16384），`tail.max_bytes` 缺省 12288 与之对齐。
- 共用件归属：对齐 M13.5（`trigger_cursors` 表与列名、会话键族、triggers 分派点、三处闭集扩展方式），按 #1314 裁决「先落地者建、后者对齐」。

非目标：`mode: watch`、FIFO / 管道跟随、多 workflow 共享游标、通用 `${trigger.*}` 插值、`triggers.status` 命令、新增 `sessions.kind`、重构 M13.4 共享路径策略。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #1324（M13.5-WP1） | WP1 开工前 | 同改 `src/orchestration/dsl/dsl.cr`，并提供 `TriggerSse` 子段形态先例；跨子期文件冲突前置；原生 `blocked_by` |
| #1274（M13.2-WP1） | WP1 开工前 | 同改 `src/orchestration/dsl/dsl.cr`；跨期文件冲突前置；原生 `blocked_by` |
| #1291（M13.4-WP1） | WP1 开工前 | 同改 config schema / loader，并提供共享路径策略 `WorkspacePath` 供复用；跨期文件冲突前置兼复用；原生 `blocked_by` |
| #1326（M13.5-WP3） | WP3 开工前 | 语义前置：`trigger_cursors` 表与 store、`run_trigger_source_batch` 分派点、`RESERVED_SOURCES` / `UNATTENDED_TRIGGERS` 扩展方式；同改 `triggers.cr` / `gateway_triggers.cr`；原生 `blocked_by` |
| #1327（M13.5-WP4） | WP4 开工前 | 端到端语义前置：`agent.turn` `input` 键读 `trigger_payload:<event_id>` memo；原生 `blocked_by` |
| #1328（M13.5-WP5） | WP4 开工前 | 同改 `m13-gate.md` / `14-roadmap.md` / `07-orchestration.md` / `13-module-layout.md` 与 CHANGELOG；跨子期文件冲突前置；原生 `blocked_by` |
| #1331 → #1332 → #1333 → #1334 | 按 DAG | 本子期前序 WP，原生 `blocked_by` 见 §4 |

`Automation.external` 为空。外部实测见 [risks.md](../risks.md) E.1-42，不写 `Automation.external`。
所有前置均写 GitHub 原生 `blocked_by` 并回读；正文「依赖」只是人读镜像。

## 3. 工作包

### M13.6-WP1 DSL `trigger.type: file`、`TriggerTail` 校验、`triggers.file_roots` 与路径策略（1–1.5 pd，#1331）

- 目标：白名单加 `file`，`source` 为绝对路径且不套冒号规则，新增 `TriggerTail` 子段与装载期校验（键闭集、范围、`from` 闭集），
  新增配置 `triggers.file_roots` 与 fail-closed 路径策略 `TailPathPolicy`，给出订阅指纹。
- 范围：`src/orchestration/dsl/dsl.cr`、新 `src/orchestration/dsl/trigger_tail.cr`、新 `src/orchestration/triggers/file_path_policy.cr`、
  `src/platform/config/schema.cr` / `loader.cr`（`TriggersConfig` 与 `validate_triggers`）、`src/orchestration/workflow_directory.cr`（冒号规则回归断言）；
  spec `spec/orchestration/trigger_tail_spec.cr`、`file_path_policy_spec.cr`、`spec/platform/config/triggers_config_spec.cr` 与既有 dsl / security spec 更新。
- 交付物：解析与校验、强类型投影、配置与路径策略、指纹、契约 §4 落地段注记。
- 依赖：跨子期 / 跨期文件冲突前置 #1324、#1274、#1291（均原生 `blocked_by`，`order [13, 6, 1]`）。
- 验收：契约 §9 E1–E4。
- Automation scope：`src/orchestration/dsl/`、`src/orchestration/triggers/file_path_policy.cr`、`src/orchestration/workflow_directory.cr`、
  `src/platform/config/schema.cr`、`src/platform/config/loader.cr`、`spec/orchestration/`、`spec/platform/config/`、契约文档。

### M13.6-WP2 `TailFollower` 纯增量读取器（1.5–2.5 pd，#1332）

- 目标：纯增量读取器——只派发完整行、攒批切分、超长单行截断标注、截断与轮转检测（`gen` 递增、按路径重开）、文件不存在与再现、`from` 三态、
  积压跳 EOF、NUL 跳过与 U+FFFD 替换、有界读取；对 Engine / Store / Gateway 零依赖、不起 fiber。
- 范围：新 `src/orchestration/triggers/tail.cr`（`TailFollower`、`TailEvent`、`TailCursor`）；spec `spec/orchestration/triggers/tail_follower_spec.cr`（临时文件）。
- 交付物：读取器与值对象、临时文件 spec、契约 §5.1 / §5.3 读取侧规则的落地段注记。
- 依赖：M13.6-WP1（#1331），`order [13, 6, 2]`。
- 验收：契约 §9 E5–E8。
- Automation scope：`src/orchestration/triggers/tail.cr`、`spec/orchestration/`、契约文档。

### M13.6-WP3 `tail_loop` 投递接线、游标、对账重载与暂停背压（1–1.5 pd，#1333）

- 目标：单个 `tail_loop` 按节拍轮询全部登记项（`file_watcher` 只作唤醒提示），复用 M13.5 的 `trigger_cursors` 表与分派点，
  经 admission 逐事件 `engine.start` 并写 memo；`TriggerManager` 对账重载、打开期路径复检、`file_roots` 热更新、并发上限 32 与容量满暂停背压。
- 范围：`src/orchestration/triggers/triggers.cr`（`tail_loop`、`when "file"` 对账）、`src/platform/cli/gateway_triggers.cr`（file 分派与 memo）、
  `src/sessions/scheduling/envelope.cr`（`RESERVED_SOURCES`）、`src/orchestration/run_end_compaction.cr`（`UNATTENDED_TRIGGERS`）、
  `src/platform/store/trigger_cursor_store.cr`（如需按 `kind` 批量读取）；对应 spec。
- 交付物：循环与 watcher 提示、file 分派与 memo 旁路、游标读写、对账重载与 `file_roots` 热更新、并发上限与背压、契约 §5.2 / §6 落地段注记。
- 依赖：M13.6-WP1（#1331）、M13.6-WP2（#1332）、M13.5-WP3（#1326，语义前置兼同文件；均原生 `blocked_by`，`order [13, 6, 3]`）。
- 验收：契约 §9 E9–E13。
- Automation scope：见卡面（orchestration / sessions / store / cli 的具体文件与对应 spec 目录、契约文档）。

### M13.6-WP4 端到端与故障注入独立验收、spec 回写与 m13-gate 增补（1–1.5 pd，#1334）

- 目标：真实 Validator + Engine + Gateway 装配 + 脚本化 Provider + 临时文件覆盖 E1–E14 与故障注入矩阵；回写 spec / roadmap / CHANGELOG 与 m13-gate 证据；
  复核与 M13.5 共用件的口径已按契约对齐并在 #1314 留回链评论。
- 范围：新 `spec/orchestration/file_tail_trigger_e2e_spec.cr`、`file_tail_trigger_fault_spec.cr`、`spec/platform/cli/file_tail_trigger_wiring_spec.cr`；
  `docs/design/spec/03-core-concepts.md`、`07-orchestration.md`、`11-hot-reload.md`、`13-module-layout.md`、`14-roadmap.md`、
  `docs/design/review/m13-gate.md` M13.6 段、`CHANGELOG.md`。
- 交付物：端到端与故障注入 spec、文档回写、m13-gate M13.6 段、契约实测状态标注、#1314 回链评论链接。
- 依赖：M13.6-WP1–WP3（#1331–#1333）、M13.5-WP4（#1327，端到端语义前置）、M13.5-WP5（#1328，同改文档与 gate；均原生 `blocked_by`，`order [13, 6, 4]`）。
- 验收：契约 §9 E14 并独立复核 E1–E13；`check_docs.rb` FAIL=0；标准四条、verify docs/anchors、两平台 CI 全过；WP4 未过不得打 v0.11.0 tag。
- Automation scope：三个 spec 文件、五份文档、`CHANGELOG.md`。

## 4. DAG 与开工三闸

```text
#1331（WP1）→ #1332（WP2）→ #1333（WP3）→ #1334（WP4）
#1324 / #1274 / #1291 ────────────────→ #1331
#1326 ────────────────────────────────→ #1333
#1327 / #1328 ────────────────────────→ #1334
```

- 全部前置均为 GitHub 原生 `blocked_by`（经专用端点写入并回读）；正文「## 依赖」只作人读镜像。
- 期子卡 #1330 挂 Proposal #1313（sub-issue），四张 WP 挂 #1330（sub-issue）；#1313 不挂 WP 前置。
- 只有 active milestone（当前为 M11，之后依次 M12、M13）、前置完成证据、外部依赖三项均满足才可认领；
  本文件不指令 Implementer 开工，也不改变 active 主线。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑 `ruby tools/check_docs.rb` FAIL=0、
  verify docs 与 anchors；两平台 CI 全过（macOS 腿暂停期间口径）。
- 含 `src/` 改动的 WP PR 须同时改 `spec/` 与 `docs/`（各 WP scope 已预置契约文档路径，实现者只需回写本包落地段，
  不得靠虚假「无行为变更」豁免）。
- WP4 把 E1–E14 逐项映射到证据并写入 `docs/design/review/m13-gate.md` 的 M13.6 段；允许明确「未实测」，不许编证据；
  v0.11.0 发版仍须等 M13 全部子期清零。
- No-Go：`file_roots` 声明后越界路径仍被跟随；`SEBAS_HOME` 内文件或 FIFO / 目录被跟随；重投同 `event_id` 产生第二个 run；
  删除 / 停用 workflow 后仍投递；容量满时丢事件；`input` 缺 memo 仍调 provider；不含 file 触发器的 workflow 行为变化；未过 WP4。

## 6. 风险

- **文件系统行为未实测**：`file_watcher` 对单文件追加在三平台的事件、Windows 文件身份与原子替换后的跟随、网络文件系统上的轮询可见性均为推演（E.1-42），
  WP2 / WP4 须用临时文件覆盖并把平台差异如实记录。
- **至少一次的代价**：读取与游标提交之间崩溃会重投同段内容，由 intent 去重兜底；`effectful` 动作不自动重放（#1246 口径）。
- **路径策略默认放行**：`file_roots` 未配置时放行 `SEBAS_HOME` 外任何常规文件，日志内容不可信；提示注入防线是 `input` 包裹 + `tools.allow` 衰减 + 无人值守审批默认 deny。
- **依赖未落地件**：共享路径策略（#1291）、`trigger_cursors` 与分派点（#1326）、`input` 键（#1327）均未实现，接口调整时本案按合并后的真实签名适配。
- **与 M13.5 的文件冲突**：WP3 与 #1326 同改 `triggers.cr` / `gateway_triggers.cr`，WP4 与 #1328 同改 gate / roadmap / spec，均以原生 `blocked_by` 串行化。
