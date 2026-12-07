# 对话式 TUI：TUI 作为新 channel 接入完整对话链路（Proposal）

> 状态：**accepted**（2026-12-03 定稿，accepted-design）；2026-11-27 Maintainer 裁决路线 A（TUI 作为新 channel）并扩入 M6，理由见 §2/§3。
> Tracking：[#263](https://github.com/ShiningRay/sebas/issues/263)（WP 子卡 #264–#270；提案定稿 [#507](https://github.com/ShiningRay/sebas/issues/507)）。
> 修订记录：2026-11-27 立项（PR #271）；2026-12-03 定稿并追加 §11 契约回写记录（#507）。
> 本文职责：定义对话式 TUI 的**契约**——架构定位、通道协议、UI 信息架构、后端事件扩展、控制命令入口、与既有调度/审批/审计纪律的关系。实施 WBS 见 [plan/wbs/m6-calendar-mirror.md](../plan/wbs/m6-calendar-mirror.md) M6.5 段。

## 1. 背景与动机

Sebas 当前的用户可见入口：

| 入口 | 形态 | 能否与 agent 对话 |
|---|---|---|
| CLI（`sebas gateway/version/crashwrite`） | 进程控制 | 否 |
| HTTP Admin（`/api/v1/*`） | JSON API | 否（无消息提交路由） |
| IPC Admin（`sessions.read/events.subscribe/...`） | NDJSON | 否（无消息提交命令） |
| TUI（`src/admin/tui/app.cr`） | 事件流监视器 | 否（无输入框，未接入 CLI） |
| Email channel | IMAP/SMTP | **是（唯一对话入口）** |

问题：

1. **本地无对话入口**——开发者想「跟 agent 说一句话」必须配真实邮箱（IMAP/SMTP/App Password），门槛过高；
2. **TUI 只读**——现有 `src/admin/tui/app.cr` 只打印事件流，连输入框都没有，且未挂到 `sebas` 子命令；
3. **多账号编排的对话体验未被验证**——email 是异步渠道，无法直观验证 debounce/steer/审批的实时交互。

目标用户（Maintainer 2026-11-27 裁决）：**本机操作者 + 远程终端用户两者都要**——本地开发自测 + 作为首个「非邮箱」对话渠道验证多账号编排。

## 2. 架构定位：TUI 作为新 channel（Maintainer 裁决路线 A）

新增 `channel_type="tui"` 的 channel，TUI 进程通过 IPC 与 gateway 通信。gateway 侧注册一个 `TuiChannelAdapter`（落地形态允许内联为 IPC server 内的 TuiBridge），职责：

- **入站**：IPC 收到 `tui.input {session_key, peer, content}` 帧后，服务端校验目标确为选中 TUI 会话，再包装为 `Bus::InboundMessage(channel_type: "tui", account_id: "local", peer: peer, content: content)` 推 bus → 走完整 Router → Scheduler → Pool → AgentRuntime；
- **出站**：agent 调 `message.send` → `TuiChannelAdapter.send(peer, content)` → IPC 推 `tui.output {peer, content}` 帧 → TUI 渲染。

```
┌──────┐  tui.input   ┌──────────────┐  InboundMessage  ┌─────┐  ┌─────────┐
│ TUI  │ ───────────► │ TuiChannel   │ ───────────────► │ Bus │─►│ Router  │
│Process│              │ Adapter      │                  │     │  │ Sched   │
│      │ ◄─────────── │ (gateway 内) │ ◄─────────────── │     │◄─│ Pool    │
└──────┘  tui.output  └──────────────┘   message.send    └─────┘  └─────────┘
```

**关键纪律**：TUI 与 email/telegram/slack **完全对等**，复用：

- binding 路由（`Routing::BindingRule` 增加 `channel: tui` 维度）；
- 持久 admission（`Scheduler.admit` 的 SQLite 事务）；
- debounce/steer（session-input-scheduling.md 全部语义）；
- L3 审批闸（`Approvals::Center`）；
- 审计 ledger（`store.ledger`）；
- 崩溃恢复（`store.recover!` + `Recovery.recover_stale`）；
- 幂等三件套（intents + memo + ledger）。

**零配置启动**：`sebas tui` 不要求任何 `channel: tui` binding（#571）。gateway 默认装配 TUI 渠道——本地渠道、无网络、无凭据，`channels.tui` 显式声明仍合法且行为不变。`sebas tui` 按序解析本机 `tui/local/<peer>` 的缺省 agent：显式 binding（`channel: tui`）> 名为 `main` 的 agent > 唯一 agent；多 agent 且无 `main` 时报错并列出候选与 `sebas tui --agent <id>` 用法，不静默挑一个；`--agent <id>` 只打开该 agent 的会话。目标 agent 不存在或配置无效时显示配置引导，**不创建空会话**。解析逻辑单点实现在 `TuiBindings`，CLI 启动、`tui.input`、`sessions.ensure` 共用同一份判定。

**首个会话预登记**：binding 有效但会话列表没有该 peer 的 TUI 会话时，TUI 在发送第一条消息前调用认证写命令 `sessions.ensure {session_key, peer}`，契约如下：

- 服务端校验 `session_key` 五段与帧内 `peer` 一致，且 agent 属于当前配置（存在显式 binding 时须与之一致），然后调用 `Sessions::Lifecycle::Store#touch` 将 active 会话 upsert 到 `sessions` 表。
- TUI 启动时调 `agents.list`，为每个 agent 预登记 `agent:<id>:local:tui:<peer>`；预登记失败只降级该条并在状态行说明，不阻断界面。
- 该操作只预登记生命周期，不写 transcript、不创建 intent、不触发 agent turn。
- `sessions.list` 合并 `sessions` 表与既有 transcript 会话键并去重，因此空历史会话也能列出、选中并满足 §3.1 的输入契约。
- `sessions.ensure` 只支持 `local:tui` 目标，重复调用幂等，归档会话返回错误；不借它预建其他渠道会话。

## 3. IPC 协议扩展

在 `src/admin/ipc/protocol.cr` 的帧类型命名空间追加两类：

### 3.1 `tui.input`（TUI → gateway，写命令，需认证）

```json
{"type": "tui.input", "id": "...", "client_submission_id": "tui-operator-00042", "session_key": "agent:main:local:tui:operator", "peer": "operator", "content": "帮我看下昨天 cron 跑的结果"}
```

- `session_key`：**必填**，取 TUI 当前选中会话，服务端按以下规则校验：
  - `account_id="local"`、`channel_type="tui"`，且 `peer` 段等于帧内 `peer`；
  - `agent` 段等于按 `tui/local/peer` 实时解析出的 binding agent；
  - 失败返回 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。binding 热换导致旧选中会话与新 agent 不一致时同样拒绝，TUI 提示重新选择/预登记会话；
  - email/telegram 等会话只读，不能借 TUI 输入框跨渠道发言。
- `peer`：TUI 侧用户标识，默认 `"operator"`，多 TUI 实例可各起 peer 隔离会话；`session_key` 与 `peer` 同时发送是为显式绑定当前选中项，不是任选会话的旁路；
- `content`：原始输入文本；
- `client_submission_id`：客户端生成并持久保存的幂等键，同一 TUI peer 内唯一；服务端派生 `event_id="tui:<peer>:<client_submission_id>"`，并在 `ok_response`、`tui.admission` 和查询结果中回显该键。`tui.submissions.get {peer, client_submission_id}` 可在未收到 `event_id` 时找回提交。断线重发沿用原键与原文：已存在记录时返回同一 event_id 和当前状态，不再次入 bus；同键不同文返回 `client_submission_conflict`，不合并不同输入；
- 响应：同步 `ok_response` 只表示**已入 bus**，附 `event_id` 与 `client_submission_id`；它不是 admission 成功回执。最终接受/拒绝经 `tui.admission` 推送（含 `event_id/client_submission_id/session_key/status/reason`）通知原请求连接；容量满 / 归档会话都在此给出可见终态。无 binding 在校验时同步返回 `error_response`，不入 bus。binding 仍按 `tui/local/peer` 解析 agent，`session_key` 不用于绕过路由指定 agent。

**跨 bus 的会话归属**：`tui.input` 校验通过后，gateway 在 `tui_submissions` 表持久化提交，固定 `event_id + client_submission_id + session_key + peer + content + status + reason`；bus 只携带 event_id 引用。消费端按记录中的固定 `session_key` admission，**不得再次按新 binding 改投其他 agent**。状态机为 `pending → admitted | duplicate | rejected`，另以 `recovery_required` 表示无法安全重放的异常提交；每次状态迁移持久化后才发布对应事件。

**崩溃恢复与查询终态**：

- gateway 启动时在 bus 消费启动前扫描 `tui_submissions.status=pending`，按创建顺序将 event_id 重新投入专用 TUI 提交队列，再统一 admission；重放始终使用记录中的固定 session_key，不重新路由。
- admission 与提交状态迁移使用同一持久事务；`session_inputs.event_id` 唯一约束负责去重。已 admitted/duplicate 的提交不重放；pending 重放若发现同 event_id 已有输入则原子转 duplicate，不创建第二个 agent turn。
- 恢复后向该 peer 的在线连接补发 `tui.admission`；不在线也可由 `tui.submissions.get` 按客户端幂等键或 event_id 读取 `pending/admitted/duplicate/rejected/recovery_required` 及 reason。`pending` 表示已持久接受、等待 admission，不是丢失或无终态。
- 记录损坏、session_key 非法或无法安全重放时原子转 `recovery_required` 并给出 reason，发布 `tui.admission(status=rejected, reason=recovery_required)`；不自动改投、不反复重试。TUI 显示失败并让用户显式重发（新 client_submission_id）。

这一语义沿用调度契约的「admission 前完成路由，在途批次不随 binding 热换改归属」：校验完成即冻结该输入的选中会话，binding 热换只影响之后的新输入。接受、重复、容量拒绝和归档拒绝均发布 `tui.admission` 终态到原 peer/连接；进程崩溃无法返回同步终态时，TUI 以持久 `client_submission_id`（或已收到的 event_id）查询上述提交状态，避免把「已入 bus」误报成「已投递给所选 agent」。

### 3.2 `tui.output`（gateway → TUI，推送帧）

```json
{"type": "tui.output", "peer": "operator", "content": "昨天的 cron 全部成功...", "event_id": "..."}
```

- 经 `EventTap.publish` 扇出到所有订阅了 `events.subscribe` 且 caps 含 `tui.subscribe` 的连接；
- 新增 capability：`tui.subscribe`（`IPC::CAPABILITIES` 追加）。

### 3.3 会话订阅复用 `events.subscribe`

TUI 的对话流增量更新走 `transcript.appended` 事件（见 §4.1），与 `tui.output` 的区别：

- `tui.output`：出站消息的**发送动作**事件（adapter.send 触发）；
- `transcript.appended`：**transcript 落库**事件（任何来源的 user/agent/tool 行）。

TUI 主区对话流订阅 `transcript.appended`；`tui.output` 主要用于跨 TUI 实例的同步（可选订阅）。

## 4. 后端事件扩展

### 4.1 `transcript.appended`（新增）

触发点：`Store#append_transcript` 成功提交后。

```json
{"type": "event.transcript.appended", "ts": "...", "payload": {
  "session_key": "agent:main:local:tui:operator",
  "cursor": 42,
  "role": "user|agent|tool",
  "content": "...",
  "created_at": "..."
}}
```

- `cursor` 直接取 `transcripts.id`（SQLite `INTEGER PRIMARY KEY AUTOINCREMENT`）；它是**提交后可查询、严格递增的持久游标**，不是 IPC 连接内的临时计数。`Store#append_transcript` 返回该行 id，DB 提交后再发布事件；`sessions.read` 的 entries 同步返回 `cursor`（对应 transcript id），支持 `after_cursor` 只取 `id > after_cursor` 的行并按 id 升序返回；
- 经 `@ipc.tap.publish(Admin::IPC.event_line("transcript.appended", ...))` 广播；
- **间隙检测**：TUI 为每个会话保存 `last_cursor`。首次加载、重连或切换会话时以 `sessions.read` 全量对账；增量帧仅当 `cursor > last_cursor` 时处理。收到 `cursor > last_cursor + 1` 不直接断言丢帧——其他会话的 transcript 也消耗全局 id——而是调 `sessions.read(session_key, after_cursor=last_cursor)` 补齐该会话缺段，再更新游标；
- **静默丢失最后一条事件**：不能依赖后续帧触发检测。TUI 每次发送/收到本会话输入回执后、周期性（建议 5 秒）以及 IPC 重连后都做轻量对账：`sessions.read(after_cursor=last_cursor)`，有新增行则按序补渲染；若客户端只看到部分旧历史，直接全量 `sessions.read` 后按 cursor 去重重绘。事件只是提示，SQLite transcript 才是权威；
- EventTap 满则丢弃策略不变。上述「持久游标 + 主动对账」只恢复 **transcript 状态**，覆盖 transcript 事件的队列丢弃、断线和最后一条静默丢失；审批待决状态按 §4.2 独立对账。

### 4.2 `approval.requested` / `approval.decided`（新增）

触发点：`Orchestration::Approvals::Center#request` 入口 / `#decide` 出口。

```json
{"type": "event.approval.requested", "ts": "...", "payload": {
  "id": "...", "tool": "...", "args_summary": "...", "run_id": "...", "deadline": "..."
}}
```

- **不得在持锁路径上同步 publish**——`Approvals::Center` 内部 Mutex 区域外发事件；
- TUI 收到 `approval.requested` 弹模态卡片，`y`/`n` 决策 → 已有 `approvals.approve/deny` 命令；
- **审批对账独立于 transcript**：TUI 启动、IPC 重连及与 transcript 同周期的 5 秒对账时都调用只读 `approvals.pending`，以服务端待决队列替换本地审批卡片集；新出现的 id 弹卡，已显示但不在 pending 中的 id 立即移除。`approval.requested/decided` 仅用于降低延迟，不作为可靠送达保证，队列丢弃或断线不会遗留永久等待的不可见审批。

## 5. 控制命令入口

### 5.1 `/steer`（复用）

已有 `GatewaySteer#handle_steer_command`（src/platform/cli/gateway_steer.cr）。TUI 输入框 `/steer <text>` → 走 `tui.input` 帧，content 原样带 `/steer ` 前缀 → gateway 现有路径接管，**TUI 不做本地解析**。

### 5.2 `/stop`（本期最小实现，Maintainer 裁决）

- 入口：`gateway.process_message` 在 `handle_steer_command` 之前增加 `handle_stop_command`；
- 语义：session 当前活跃 turn 标记终态 `stopped`（`TurnRegistry` 注入中断标记，下一次工具启动边界或 provider 调用前生效）；
- 回执：`ok_response` 附 `turn_id` + `status: stopped`；无活跃 turn 时返回 `error_response("no active turn")`；
- **与 busy-interrupt-redirect.md 的关系**：本期只落最小 `/stop`（无 redirect、无协作式工具取消、无 correction_key 去重）。完整 interrupt/redirect 语义留给那张卡。文档须写明偏差口径。

### 5.3 `/flush`（新增）

- 入口：`gateway.process_message` 增加 `handle_flush_command`；
- 语义：调 `Scheduler.flush_current_bucket(session_key, sender)`——按 session-input-scheduling.md §4.5「只 seal 当前发送者/来源有权限操作的 collecting batch」；
- 回执：`ok_response` 附 `sealed_batch_id` 或 `error_response("no collecting batch")`；
- `Scheduler#flush_all_buckets` 已存在但无入口，本包新增**单桶 flush** 方法（不接受「flush 全部」作为用户命令——越权风险）。

### 5.4 命令解析位置

**TUI 端零解析**：所有 `/xxx` 命令原样作为 `tui.input` 的 content 发送，由 gateway 在 `process_message` 入口统一识别。理由：

- 命令语义权威在服务端（与 email/telegram 同口径——记忆 1fbef2bf：当前所有聊天文本一律直送 LLM，本包首次引入对话层斜杠指令，必须双渠道同步生效）；
- TUI 只是渲染层，未来加新命令不改 TUI 前端。

## 6. UI 信息架构

```
┌─ Sebas TUI ──────────────────────────────────────────────────┐
│ Sessions (Tab 切换)      │ agent:main:local:tui:operator     │
│  ▸ main/local/operator   │ ──────────────────────────────── │
│    main/email/foo        │ [user]  帮我看下昨天 cron 跑的结果 │
│    reception/*           │ [agent] 昨天的 cron 全部成功...    │
│    telegram/bar          │ [tool]  session.read(...)         │
│                          │ [agent] 需要我继续做什么吗？        │
│ ────────────────────────│ ──────────────────────────────── │
│ Events (Ctrl-E 展开)     │ > _                               │
│  batch.sealed...         │                                   │
└──────────────────────────┴───────────────────────────────────┘
```

### 6.1 布局

- **左栏会话列表**（宽度自适应 18–36 列，取总宽的 28%，可 `Tab` 隐藏）：从 `sessions.list` / `sessions.lifecycle` 拉取，按 `last_active_at` 倒序；选中切换主区。
  自适应口径见 §6.3：左栏 ≥18 列、主区 ≥22 列，故**最小可用宽度 41 列**；低于该值时不做残缺分栏，整帧只给一行提示。
  分区与归档只读呈现见 [fork-join-lifecycle.md §5](fork-join-lifecycle.md)（M6.7）：Active / Fork（running + dormant）/ Archived 三分区；
  Fork 区两类分身均只读，归档与 dormant 的横幅与输入禁用规则以该节为准。启动时按 §2 解析缺省 agent 并经 `sessions.ensure` 预登记后选中；agent 不存在则显示配置引导。
- **左栏实现口径**（M7.3 #430 起）：左栏是 **Agent 列表**（状态聚合 + 选中），会话列表降为 Agent Tab 内的分区；分区/归档语义仍循上述 fork-join 节。
- **New Agent 向导**（`Ctrl-N`，M7.3-WP6 #434）：两步模态——选模板（`templates.list` 即 agents 目录，含已有 Agent 即克隆其目录）→ 填 ID 与可选字段；ID 小写字母/数字/连字符、1–64，冲突即时提示；成功后自动选中新 Agent 并切 Agent Tab。
- **主区对话流**：从 `sessions.read` 拉历史 transcript（首屏最近 50 行，向上滚动分页）；新消息通过 `transcript.appended` 事件增量推送。
- **底部输入框**（高 3 行）：仅对选中的 `agent:*:local:tui:*` 会话可编辑，发送时带该 `session_key`；选中 email/telegram 等会话时显示「只读：不能从 TUI 向其他渠道会话发言」，禁用发送。Enter 发送；`/steer` `/stop` `/flush` 由服务端解析；`Ctrl-C` 清空当前输入，`q`（输入框空时）退出 TUI。
- **审批弹层**：模态卡片覆盖主区，显示 tool/args_summary/deadline，`y` 批准 / `n` 拒绝 / `Esc` 稍后决策。
- **事件流尾栏**：默认折叠，`Ctrl-E` 展开看最近 N 条 `batch.*` / `steer.*` / `account.*` 事件。

### 6.2 终端渲染层选型

> 本节取代前稿的「自写渲染层」选型结论。M7.8-WP1（#580）已落地为新口径，此后以代码为准：

- 终端底座换成 [termisu](https://github.com/omarluq/termisu) 0.7.0（MIT、零传递依赖）：raw 模式、alt-screen、
  尺寸与 SIGWINCH 事件、bracketed paste、鼠标模式、输入解析都由它接管，不再自写 `stty`/`SetConsoleMode`。
- 自写部分收敛为 **backdrop 适配层**（`src/admin/tui/backdrop/`）：`Screen` 抽象 + `TerminalScreen`（真终端）
  与 `HeadlessScreen`（注入 IO，spec 与 `sebas tui | cat` 走这条），以及渲染落地、语义键表。
- 宽度口径唯一：`Termisu::UnicodeWidth.grapheme_width`，**逐字素簇**调用；ambiguous 宽度固定按 1 列，不做终端探测。
- 无 TERM / `TERM=dumb` / 非 TTY 一律降级为无头后端，不构造 termisu（`Terminfo.new` 在 POSIX 上会抛错）。
- 备选方案（crystal_tui、ratatui FFI）不再评估；Crysterm 仍因 AGPL 排除（记忆 cab59f2d）。

### 6.3 widget 层与配色（M7.8-WP2 / #581）

渲染拆成 widget 层，`Render` 只留门面（`lines` / `rich` / `cursor_position` / 宽度工具）：

- widget：`Layout`（尺寸分配）、`SessionList`、`Transcript`、`InputBox`、`StatusBar`、`ApprovalDialog`、`TabBar`（留位）。
- 所有 widget 只往**字符网格**（`Widget::Grid`）写，边框与内边距按一套规范描边；不再按显示列切片拼字符串，
  宽字素被边框压到时抹掉其左半格，不留半个汉字。
- 配色走语义色 `Tone`（Border / Selected / Readonly / Approval / Error / Muted / Accent），由 backdrop 决定是否上色：
  非 TTY 与 `TERM=dumb` 下发终端默认色，输出不含任何 SGR。
- 尺寸分配：标题 1 行 + 正文（总高 − 标题 − 输入框 3 行 − 状态行）+ 输入框 3 行 + 状态行 1 行；
  左栏宽 18–36（28%），主区 = 总宽 − 左栏 − 1 列分栏线。审批卡片在正文区内居中叠加，不盖输入框与状态行。

### 6.4 transcript markdown 渲染与规则法高亮（M7.8-WP3 / #582）

本节推翻本节前稿「不做 markdown 渲染」的取舍（理由：助手回复本身就是 markdown，字面显示可读性太差）：

- 只覆盖 `agent`（assistant）角色，其余角色（user / system / tool 输出）保持字面，避免把用户原文当语法解释。
- 解析与渲染分离：`Markdown.to_blocks` 是纯函数（标题 / 段落 / 列表 / 围栏代码块 / 行内粗斜体），
  `Markdown.render(blocks, width, prefix, hanging)` 才产出 `Backdrop::Line`，便于单测与宽度断言。
- 覆盖范围刻意收窄：表格、任务列表、HTML、引用块一律按字面输出，不引入 GFM parser shard。
- 高亮用规则法（关键字 / 字符串 / 注释 / 数字），不引 tokenizer：关键字 Accent、字符串 Approval、
  注释 Muted、数字 Selected；未闭合引号按字面到行尾。
- 宽字素仍走 `UnicodeWidth.grapheme_width` 逐簇累加；折行按显示列，续行按标记宽度悬挂缩进（`hanging`）。
- 代码块**不折行**：超宽按显示列截断并补 `…`，避免破坏缩进语义；语言名单独占一行。
- 字形（粗 / 斜体）经 `Backdrop::Emphasis` 传到 `Grid`，最终进 `Termisu::Attribute`；
  关色模式下 SGR 计数必须为 0（含字形），由 `Screen#colorize(false)` 兜底。

### 6.5 输入层：括号粘贴、SGR 鼠标与修饰键（M7.8-WP4 / #583）

本节推翻本节前稿「不做 mouse 支持」的取舍（理由：左栏会话与审批卡是最需要一次点中的位置）：

- 解码分两条路，同一套语义：真实终端走 `Termisu::Input`（fd 绑定），注入 IO 走 `Backdrop::KeyDecoder`
  （字节级），两者都归一成 `Backdrop::InputEvent = KeyEvent | PasteEvent | MouseEvent`。
- 括号粘贴：`ESC[200~` 进入粘贴态，之后字节原样累积到 `ESC[201~`，整段作为**一个** `PasteEvent` 交给
  `App.sanitize_paste`（CRLF/CR 归一成 LF，丢掉其余控制字符），因此多行粘贴不会拆成逐行 Enter。
  上限 `MAX_PASTE_SIZE = 1 MiB`，超限按已收内容截断。
- 鼠标：只启用 SGR 扩展（`ESC[<b;x;yM/m`）；滚轮翻 transcript（每次 3 行），左键点审批卡按钮
  （批准 / 拒绝 / 稍后）、点左栏会话（`SessionList.slots` 与 `ApprovalDialog.rect` 是渲染与命中的唯一口径），
  拖拽选区与自定义键位不在本期。
- 键位表：`KeyDecoder` 先切出 CSI 参数字段再查表，不再用「第一个终结字节」推断，kitty 键盘协议序列
  （如 `ESC[99;5u`）整体消费为 `Unknown`，不会吞掉后续按键；修饰键由 `ESC[1;5A` 这类参数解析成
  `Input::Modifier` 并随 `KeyEvent` 传递，`Alt+字符` 与单独 `Escape` 由「ESC 后是否跟随可打印字符」区分。
- E2E 不进三平台矩阵：`spec/support/tui_input/probe.cr` 把 stdin 字节解码成行文本，`spec/support/tui_input/e2e.cr`
  用 `Termisu::Testing` 的伪终端驱动它；PTY 只在 Linux/macOS 可用，Windows 覆盖由
  `spec/admin/tui/input_spec.cr` 的字节级用例承担。

### 6.6 承载 M7.3 三 Tab / M7.5 指标栏 / #511 进程分区（M7.8-WP5 / #584）

用 `Widget::Chrome`（骨架，不含业务语义）验证底座可同屏承载三类布局，结论是**不需重写底座**：

- 三 Tab 一行：`▸Agent │ Today │ Commitments`，由 `TabBar` 渲染，激活项加 `▸`；最窄形态 29 列。
- 指标栏一行，横跨整宽，位置在对话区与输入区之间（与 §9.1 一致），默认占位 `ctx n/a | ttft n/a | tok/s n/a | cache n/a`。
- 进程分区占左栏下部三分之一（最多 3 行），折叠只留 `▸ Processes (N)`，展开逐行 `来源 名称 归属 时长`；
  与左栏会话列表共用 `Layout.sidebar_width`，不越过分栏线。
- **最小可用宽度 48 列** = 左栏最窄 `SIDEBAR_MIN` 18 + 分栏线 1 + Tab 条最窄 `TAB_STRIP_MIN` 29，
  指标栏因横跨整宽不参与此式；低于 48 列整帧只给一行可读提示，不做残缺分区。
  该值高于仅对话视图的 `MIN_USABLE_WIDTH` 41，是接入三 Tab 后的新下限。

## 7. 非目标

> 本节两条已被 M7.8 推翻，保留原文只为留痕：**「不做 markdown 渲染」**由 §6.4 取代（M7.8-WP3 / #582），
> **「不做 mouse 支持」**由 §6.5 取代（M7.8-WP4 / #583）。下面列出现行非目标。

- 不做 Web UI（复用 HTTP API，另立卡）；
- 不做多窗口/分屏；
- 不做富文本全量渲染（表格 / 任务列表 / HTML / 引用块按字面，见 §6.4）；
- 不做拖拽选区、自定义键位（鼠标点击见 §6.5）；
- 不动 busy interrupt/redirect 语义（另有 [busy-interrupt-redirect.md](busy-interrupt-redirect.md) proposal）；
- 不做 `/stop` 的完整 interrupt 语义（本期只最小实现，见 §5.2）；
- 不做从 TUI 向 email/telegram 等其他渠道会话代发消息（那些会话只读；跨渠道发言须另立带身份与授权契约的提案）；
- 不做 TUI 多用户认证（首版本机回环 + IPC token，与现有管理面同口径）。

## 8. 验收（设计评审口径）

- [ ] 路线 A 的 channel 抽象与 IPC 协议扩展经评审确认；
- [ ] `transcript.appended` / `approval.requested/decided` 事件契约明确；
- [ ] `/stop` 最小实现与 busy-interrupt-redirect.md 的等价/偏差口径写明；
- [ ] `/flush` 单桶语义明确（不做 flush_all）；
- [ ] TUI 端零命令解析的设计经评审确认；
- [ ] 端到端验收清单（WBS M6.5-WP7）评审通过。

> 勾选时点在 M6.5-WP7 端到端手动验收（WBS 明写「提案 §8 逐项打勾」）；本卡只做设计定稿，不预勾。

## 9. 与既有文档的关系

- **调度契约**：[session-input-scheduling.md](session-input-scheduling.md) §4.5 控制通道——本包首次落地 `/stop` `/flush` 用户入口；
- **busy interrupt/redirect**：[busy-interrupt-redirect.md](busy-interrupt-redirect.md)——本包 `/stop` 是最小实现，不动该 proposal 的 interrupt/redirect 语义；
- **管理面协议**：[spec/09-admin-protocol.md](../spec/09-admin-protocol.md) §9.2 契约表——本包新增 `tui.input` / `tui.submissions.get` / `tui.admission` / `tui.output` / `transcript.appended` / `approval.requested|decided` 帧与 caps `tui.subscribe`，回写状态见 §11；
- **渠道抽象**：[spec/05-multi-account.md](../spec/05-multi-account.md) §5.1——`channel_type=tui` 已纳入渠道枚举，回写状态见 §11；
- **路线图**：[spec/14-roadmap.md](../spec/14-roadmap.md)——M6 期验收条目已含「对话式 TUI 全链路」，回写状态见 §11。

## 10. 风险

1. **Transcript 事件粒度**：高频事件可能撑爆 tap 订阅者队列——TUI 端以 transcript id 为持久游标，主动对账并整段重拉，不把事件流当权威（见 §4.1）；
2. **审批事件源**：`Approvals::Center#request` 是同步等待决策——事件推送必须在 Mutex 外发，避免阻塞决策路径；
3. **会话列表规模**：`sessions.list` 全量返回，量大时需分页——本期先全量拉 + 客户端排序，量级失控再优化；
4. **TUI 与 gateway 同机假设**：IPC 明文 TCP 只允许回环绑定，远程场景需 SSH 端口转发——文档写明；
5. **M6 范围扩充的连锁影响**：M6 原估 20–34 pd，加 6–9 pd 后 26–43 pd，发版节奏后延——development-plan.md / roadmap / milestone 描述同步改写。

## 11. 契约回写记录

2026-12-03 定稿（accepted-design，[#507](https://github.com/ShiningRay/sebas/issues/507)）。§9 列出的三处「需回写」逐条核对，落点均在 main：

- **管理面协议 §9.2**（[09-admin-protocol.md](../spec/09-admin-protocol.md)）：已回写「TUI 对话（M6.5）」行。实际落位帧比本节初稿更完整——`tui.input`、`tui.submissions.get`、`tui.admission`、`tui.output`、`transcript.appended`、`approval.requested/decided`；同节末 caps 追加 `tui.subscribe`。
- **渠道抽象 §5.1**（[05-multi-account.md](../spec/05-multi-account.md)）：已回写「渠道枚举（`channel_type`）」段，枚举为 `email` / `wecom` / `lark` / `telegram` / `tui`，并标明 `tui` 的「M6.5 待实现」边界（落地前 `CHANNEL_TYPES` 未登记，配置校验按 `not a known channel` 拒绝）。
- **路线图 M6 验收**（[14-roadmap.md](../spec/14-roadmap.md)）：现行 M6 展开表含 M6.5 行。验收 = `sebas tui` 会话列表 → 对话 → 审批 → 控制命令全链路通过；发版前置含 M6.5-WP7 端到端手动验收。该验收条目最早随立项 PR #271 写入，2026-12-02 随 PR #415（#403 排期）重排为现行展开表形态。

回写经由三次文档 PR 落地：09 §9.2 与 14 验收条目随立项 PR #271；14 展开表重排随 PR #415；05 §5.1 随 M6.5-WP1 契约回写 PR #506（#264）。提案正文的状态定稿受 [proposal-lifecycle.md §7.1](../process/proposal-lifecycle.md) 的 Proposal 文档作者门禁约束（仅 Maintainer/Scribe 白名单），按 #507 由 Maintainer 署名完成。

偏差登记：本节 §3.1 的幂等找回（`tui.submissions.get`）与最终态推送（`tui.admission`）在原 §9 三处回写项中未单列，但已随 09 §9.2 一并落库；正文与 spec 一致，不另立缺口。
