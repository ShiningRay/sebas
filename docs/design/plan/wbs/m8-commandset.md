# development-plan M8.6 · 对话层斜杠命令集（6–9 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M8.5 进程视图](m8-channels.md) ｜ [M8.4 命令执行](m8-command.md) ｜ [M8.3 MCP](m8-mcp.md)
> 契约：[chat-slash-commands.md](../../proposals/chat-slash-commands.md)；Proposal [#622](https://github.com/ShiningRay/sebas/issues/622) 已 accepted-design 并排入 M8。

## 1. 范围与裁决

M8.6 把对话层 `/` 命令收敛为服务端唯一入口，并补齐跨渠道发现性、状态与审批面。

- 入口：`CommandRegistry.dispatch(message, session_key)` 在 `schedule_input` 内、TUI 分支分流**之前**调用；
  TUI 用提交记录里冻结的 `session_key` 做识别，未命中才走 admission。批次派发路径保留识别做兜底。
- 判定（A2）：无参命令整条 `strip` 精确匹配；带参命令只支持单行、参数与命令同行；email 先剥离
  引用块（`>` 行、`On ... wrote:` 块）与签名分隔（`-- `）再判定；剥离只影响命令判定。
- 未知命令（A3，2026-12-10 裁决）：符合文法（`^/[a-z][a-z0-9-]*` 起首的独立消息）但未注册，
  回 `unknown command: /xxx（可用 /help 查看）`，不进批次、不送 LLM、不写 transcript；
  `/etc/hosts` 类文本照常聊天。
- 权限（A4，裁决 Q2）：普通命令沿用 binding 命中；提升命令（`/approve` `/deny`）须命中
  `gateway.commands.elevated_allow_from`，空白名单 = 全拒（fail-closed）；匹配复用 routing 的
  channel/account/peer 三段通配，不做第二套模式语言；未授权回 `not authorized` 并写审计。
  只读命令在归档会话放行；写命令在归档与运行中分身会话拒绝。
- 回执（A5、裁决 Q4）：走 `message.send` 回同渠道同 peer，单行纯文本；只声明「已受理/已请求」。
  首版命令与回执照现状进 transcript；「控制行不进 history」留 P1（裁决 Q6）。
- 注册表（A6、裁决 3/7）：`CommandRegistry` 持有 name / 参数文法 / 一句说明 / 是否提升 / 渠道可用性；
  `/help` 与 IPC 读命令 `commands.list` 由同一注册表渲染。**首版不注册任何别名**；后续扩展的硬顺序是
  normalize → 权限判定 → 分发，`/compact` 不做（只保留 `/new`）。
- 缺口 1（裁决）：TUI 绕过 admission 前短路**不单列缺陷卡**，由 M8.6-WP1 修复，WP5 补 TUI 路径 e2e。

非目标：`/model` `/agent` `/config` `/restart` `/fork` `/join` `/reset` `/remember` `/commit` `/<skill-name>`；
P1 的 `/queue` `/btw` `/archive confirm`、控制行过滤与 TUI 补全。

## 2. 外部依赖

无外部账号或服务依赖。`/new` 的摘要质量受 #424（LLMCompactor）影响，但 #424 已随 M7 关闭；
占位压缩器下封段仍生效，验收只查「上下文不再含旧段原文」，不查摘要质量。

## 3. 工作包

### M8.6-WP1 命令注册表、统一入口与判定（1.5–2 pd）

- 目标：把命令识别收到唯一入口，先修 TUI 时序缺口，再落地判定文法与未知命令回执。
- 范围：新增 `src/platform/cli/command_registry.cr`（注册表 + 文法 + canonical 归一化位）；
  `schedule_input` 在 TUI 分支**之前**调用 `CommandRegistry.dispatch`，TUI 分支用 `submission.session_key`；
  改造 `gateway_control.cr` 的 `control_command?` / `handle_control_commands` 走注册表；
  A2 判定（整条精确匹配、带参单行、多行不视为命令）；A3 未知命令回执；
  `/help` 由注册表渲染；`/steer` 补 `steer accepted` / `steer queued` 单行回执；
  `src/admin/ipc/server.cr#dispatch` 新增读命令 `commands.list`（匿名，只读元数据）。
- 交付物：注册表与入口改造、`commands.list`、`/help`、`/steer` 回执、TUI 与 email 双路径 spec。
- 依赖：无本期前置。
- 验收：TUI 活跃 turn 中 `/stop` 在 turn 边界生效（不再排到 turn 结束后回 `no active turn`）；
  `/flush` 在 TUI 与 email 都不被 admit 进它要 seal 的桶；多行正文不触发命令；
  `/etc/hosts` 走聊天；未知 `/xxx` 回执且不写 transcript、不进批次；
  `commands.list` 与 `/help` 输出同源；既有 `control_commands_spec` 零回归。
- 风险：TUI 分支前置识别要处理「提交记录缺失/损坏」的两条既有降级路径，不能把命令识别塞在
  `tui_submission` 读取之前，否则 `session_key` 来源不成立。

**实施证据（2026-12-12）**：`spec/platform/cli/command_registry_spec.cr` 12 例、
`spec/platform/cli/command_dispatch_spec.cr` 5 例（TUI 活跃 turn `/stop` 落停止终态、
TUI `/flush` 不被 admit、email 未知命令回执且不写 transcript、`/help` 回执、多行与
`/etc/hosts` 走聊天、`commands.list` 与 `/help` 同源）；既有 `control_commands_spec`
5 例零回归；`gateway.cr` 399 行守住 400 行闸。入口落点
`src/platform/cli/{command_registry,gateway_commands,gateway_tui}.cr`。

### M8.6-WP2 `/status` 只读聚合（0.5–1 pd）

- 目标：给用户一条可复制的会话状态摘要。
- 范围：聚合 `sessions.lifecycle`、`TurnRegistry`（活跃 turn 与 stop 标记）、
  `metrics.scheduling`（pending 批次/字节）、queued steer 数、`batch_mode` 与 steer 开关；
  归档会话只读放行；输出单条多行纯文本回执。
- 交付物：`/status` handler 与 spec（活跃/空闲/归档三态）。
- 依赖：M8.6-WP1。
- 验收：无活跃 turn 与活跃 turn 两种状态的字段齐全；归档会话可用；不写 transcript 之外的存储；
  不把输出内容打进结构化日志。
- 风险：`metrics.scheduling` 是内存计数器，多进程场景需说明只反映本进程。

**实施证据（2026-12-12）**：`spec/platform/cli/status_command_spec.cr` 4 例（空闲字段齐全、
活跃 turn + stop 标记、debounce pending 负载、归档只读放行且 `/stop` 仍被拒）；
`CommandRegistry::Spec` 增 `read_only`（/help、/status），归档门放行只读命令；
`reply_control_receipt` 在归档会话只发回执不写 transcript；输出多行纯文本，结构化日志
只记命令名/session/结果。handler 落点 `src/platform/cli/gateway_commands.cr`。

### M8.6-WP3 配置、白名单与聊天内审批（1–1.5 pd）

- 目标：让异步渠道能在聊天内决策审批，且默认拒绝。
- 范围：`GatewayConfig` 增加 `commands` 子块（`enabled` 缺省 true、`elevated_allow_from` 缺省空数组），
  schema 与 Loader 校验、热更新（下一条命令生效）；白名单匹配复用 routing 三段通配；
  `/approve <id>` `/deny <id>` 接 `Approvals::Center#approve/deny`，by 记渠道身份；
  过期/已决/未知 id 显式拒绝；未授权回 `not authorized` 并写审计；
  `enabled: false` 时全部命令按普通聊天文本处理（回到现状）。
- 交付物：配置 schema 与校验、白名单匹配、两个 handler、审计与 spec。
- 依赖：M8.6-WP2。
- 验收：空白名单下 `/approve` 回 `not authorized` 且有审计行；配白名单后批准生效；
  迟到批准（已过期/已决）被拒且回执说明原因；`enabled: false` 时 `/stop` 按聊天处理；
  热更新后下一条命令用新白名单；未授权命令不产生审批副作用。
- 风险：白名单匹配若自造一套 glob 语义，会与 routing 的 most-specific 口径分叉；必须复用同一实现。

**实施证据（2026-12-12）**：`spec/platform/cli/command_approval_spec.cr` 5 例（空白名单
`not authorized` 且 pending 保留、白名单内 approve/deny 生效且 `by` 为渠道身份、未知/已决/
过期三类回执、`commands.enabled=false` 时 `/stop` 走聊天、非法白名单条目 Loader 拒绝）；
白名单经 `Routing::Table.resolve` 复用三段通配；空白名单 fail-closed 不产生审批请求；
配置热更新沿用 `gateway_reload.cr` 的 `@config` 替换，下一条命令读新值。handler 落点
`src/platform/cli/gateway_commands.cr`，schema 在 `src/platform/config/{schema,loader}.cr`。

### M8.6-WP4 `/new` 封段与 email 引用剥离（1.5–2 pd）

- 目标：聊天内开新话题，且回复邮件里的引用不误触发命令。
- 范围：`/new` 走 `Lifecycle::Store#seal_segment` + `CompactionRunner`（与 IdleSealer 同一 seal+摘要路径），
  先按 `last_transcript_id` 取锚点；有活跃 turn 时拒绝并提示先 `/stop`；存在 collecting 桶时先隐式
  `/flush` 再封段；归档与运行中分身会话拒绝；回执 `sealed segment <id>`；
  email 入站命令判定前剥离引用块与签名（只影响判定）。
- 交付物：`/new` handler、seal-now 原语接线、email 剥离函数与 spec。
- 依赖：M8.6-WP3。
- 验收：`/new` 后下一 turn 的 history 不含旧段原文；活跃 turn 中 `/new` 被拒；
  有 collecting 桶时先封存再封段（顺序断言）；email 回复引用块里的 `/stop` 不触发、独立命令邮件正常触发；
  剥离后普通消息正文原样入会话。
- 风险：锚点若用当前转写尾而非快照尾，会把未进摘要的消息封进已封段（#554 核验 m1 的同一坑）。
- 实施证据（2026-12-12）：`CommandRegistry` 增 `new` 条目与 `strip_email_quote_junk`
  （`>` 行 / `On ... wrote:` 之后 / `-- ` 签名之后，仅用于判定）；`gateway_commands.cr`
  `#dispatch_chat_command` 对 email 先剥离再 parse，`#handle_new_command` 依次：归档拒绝 →
  fork 拒绝 → 活跃 turn 拒绝 → 隐式 `flush_current_bucket` → 快照锚点
  `last_transcript_id` 与 `open.first_transcript_id` 之后的转写 → `CompactionRunner.run`
  交 `Lifecycle::Store#seal_segment`（空段不花 LLM；压缩失败/锚点越界回执显式 `new failed`）。
  spec `spec/platform/cli/new_command_spec.cr` 5 例：封段摘要落段行且不写转写、封口后 dormant、
  下条原文开新段首 id=封口锚点+1；email 引用中的 `/stop` 不触发且正文原样；活跃 turn 拒绝；
  collecting 桶以 `flush` 原因先封存；归档/fork 拒绝。`command_registry_spec` /
  `command_dispatch_spec` 的 canonical 列表同步加 `new`。

### M8.6-WP5 e2e 与文档回写（1–1.5 pd）

- 目标：闭合 M8.6 并给出可复核证据，作为 #144 发版前置。
- 范围：TUI 活跃 turn 中 `/stop` 生效、email 引用中 `/stop` 不触发、未授权 `/approve` 拒绝、
  未知命令回执四条 e2e；回写 `spec/06-session-memory.md` §6.3.2 与 §9；
  `tui-conversational-console.md` §5.4 与 `session-input-scheduling.md` §4.5 的入口口径同步；
  证据并入 `docs/design/review/m8-gate.md`。
- 交付物：e2e 用例、文档回写、gate 证据段。
- 依赖：M8.6-WP4。
- 验收：`crystal spec` / `make check` / `ruby tools/check_docs.rb` FAIL=0；
  四条 e2e 各有失败路径的负例；文档与 main 行为一致，不留「待实施」措辞。
- 风险：TUI e2e 依赖 #267 的入站通道；若 TUI 适配器未装配，只能测到 gateway 入口层，须如实标注。

## 4. DAG

```text
M8.6-WP1 → M8.6-WP2 → M8.6-WP3 → M8.6-WP4 → M8.6-WP5 → M8.2-WP2（发版）
```

发布包 M8.2-WP2（#144）增加 M8.6-WP5 为前置；命令集验收未过不得打 v0.6.0 tag。

## 5. 估时合计

| 包 | 下限 | 上限 |
|---|---|---|
| M8.6-WP1 | 1.5 | 2 |
| M8.6-WP2 | 0.5 | 1 |
| M8.6-WP3 | 1 | 1.5 |
| M8.6-WP4 | 1.5 | 2 |
| M8.6-WP5 | 1 | 1.5 |
| **合计** | **5.5** | **8** |

M8 原 29 包 / 61–99.5 pd，加 M8.6 5.5–8 pd，扩为 **34 包 / 66.5–107.5 pd**。

## 6. 卡片对应

| 包 | Issue |
|---|---|
| M8.6 期子卡 | [#651](https://github.com/ShiningRay/sebas/issues/651) |
| M8.6-WP1 | [#653](https://github.com/ShiningRay/sebas/issues/653) |
| M8.6-WP2 | [#654](https://github.com/ShiningRay/sebas/issues/654) |
| M8.6-WP3 | [#655](https://github.com/ShiningRay/sebas/issues/655) |
| M8.6-WP4 | [#656](https://github.com/ShiningRay/sebas/issues/656) |
| M8.6-WP5 | [#657](https://github.com/ShiningRay/sebas/issues/657) |

五张工作包均为 M8 milestone / Todo / ShiningRay / type=Feature；期子卡 `kind:tracking`，工作包无 kind label。
原生 `blocked_by` 已按 §4 DAG 建立并回读（#653 → #654 → #655 → #656 → #657）；#144 增加 #657 为发版前置；
sub-issue 已回读：#651 → {#653–#657}、#138 → #651。五卡 `check_card_metadata` 全 ok=true。
