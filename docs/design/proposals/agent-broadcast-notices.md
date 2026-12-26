# Agent 广播与系统状态通知：notice 会话、事件源、幂等与聚合回执（Proposal）

> 状态：**accepted**（2026-12-21 定稿）；实现进度以期子卡 #1064 为准。
> Tracking：[Proposal #1035](https://github.com/ShiningRay/sebas/issues/1035)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1035#issuecomment-7903237526)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1035#issuecomment-7898828529)。
> 关联：[spec/08](../spec/08-multi-agent.md)（§8.1 协作）、[spec/09](../spec/09-admin-protocol.md)（管理面）、
> [spec/10](../spec/10-security.md)、[spec/11](../spec/11-hot-reload.md)、[spec/13](../spec/13-module-layout.md)。
> WBS：[m12-agent-broadcast-notices.md](../plan/wbs/m12-agent-broadcast-notices.md)。
> 修订记录：2026-12-21 初稿并定稿入排 M12.6；按 Maintainer 指令「通过 #1035，排 M12」及提案 / 研判建议口径；
> 2026-12-26 WP5 实现回写（§5.7，不改变裁决口径）。

## 1. 背景

`message_agent` 已接通，但没有广播：一次只能发一个 agent（`Messenger#send_message` 的
`to_agent : String`），模型循环单发受单 turn 8 次工具轮上限（`MAX_TOOL_ROUNDS = 8`）；
DSL `KNOWN_TOOLS` 不含 `message_agent`；管理面 `COMMANDS` 也没有广播命令。系统状态变化因此到不了
Agent 的上下文。2026-12-21 在 `origin/main` `49487e27` 复核：

- **渠道账号健康**：Supervisor 每 2s 轮询适配器 health，变化时 `bus.publish(Bus::AccountEvent(…,
  "health.<status>"))`；总线消费者只把它转成管理面事件 `account.<kind>` 与 account-trigger workflow
  派发，没有 agent 面向的落点。
- **配置热重载**：`trigger_reload` 只把 accepted / errors / restart_required / degraded 返回给调用者，
  没有事件，也没有通知。
- **管理面 `accounts.status`** 能看 health / token / rate_limit，但只是 admin 命令；LLM 工具面没有对应工具。
- **名册也缺（#1034）**：没有 `agents.list` 工具、system prompt 不注入 agent 列表；但本提案的目标集合
  直接读 `Config.agents.keys` 快照，不硬依赖 #1034。
- **可复用基座**：协作投递已有 `scheduling.admit`、intent 三明治、transcript 执行期落库、
  `replay_unfinished` 与批次执行；notice 走同一套 admission / 恢复，不新开旁路。

本提案补「一次广播、可审计、可重放」的机制，不改 `message_agent` 既有投递 / expect_reply / max_hops 契约。

## 2. 现状与缺口（2026-12-21 基线）

| 事实 | 位置 | 与本契约的差距 |
|---|---|---|
| `message_agent` 单收件人；单 turn 工具轮上限 8；DSL 无 `message_agent` | `src/orchestration/collaboration/collaboration.cr`、`src/agents/runtime.cr`、`src/orchestration/dsl/dsl.cr` | 无广播原语、无聚合回执 |
| Supervisor 的 health 变化发 `Bus::AccountEvent`；消费者只转 admin 事件 + account-trigger 派发 | `src/platform/supervisor/supervisor.cr`、`src/platform/cli/gateway_dispatch.cr` | 无 agent 面向落点 |
| `trigger_reload` 只返回结果给调用者，无事件 | `src/platform/cli/gateway_reload.cr` | 无配置重载通知（v1 不做） |
| 无 `notice` channel / kind；`SessionKey.kind_for` 只有 subagent / collaboration / fork，admin `KINDS` 无 notice | `src/platform/store/session_query_store.cr`、`src/admin/ipc/session_query.cr` | 无通知会话词表 |
| 无 `broadcasts` / `broadcast_deliveries` 表与广播模块 | `src/platform/store/`、`src/orchestration/` | 无持久记录、无幂等、无审计查询 |
| `message_agent` 的 `from_agent` 语义、hop 计数与 `expect_reply` 回投 | `src/orchestration/collaboration/collaboration.cr` | 广播没有 from_agent、不得生成回声链或绕过 max_hops |
| `admin COMMANDS` 无广播 / 通知查询命令 | `src/admin/service/commands.cr` | 需 token 鉴权的写命令与只读查询 |
| 目标集合可从 `Config.agents.keys` 取得；#1034 名册未落地 | `src/platform/config/schema.cr` | 直接读配置快照，不硬依赖 #1034 |

## 3. 裁决记录（2026-12-21）

Maintainer 指令「通过 #1035，排 M12」；研判评论未逐项勾选，按提案与研判建议口径定稿：

| 编号 | 裁决 | 落地口径 |
|---|---|---|
| Q1 | v1 不做 agent 可调用广播工具 | 仅系统组件与管理员（token）可触发；无 `broadcast_agents` / `notices.broadcast` 工具 |
| Q2 | 主动 turn，复用协作投递链路 | 每收方在 notice 会话执行一轮；不做被动收件箱、不做 severity 混合 |
| Q3 | v1 自动源 = 账号健康状态迁移 + 管理员命令 | `config.reload` 与 provider 健康不入 v1 |
| Q4 | 新增 `notice` channel / kind | 每 agent 一个收件箱 `agent:<to>:internal:notice:system`；不复用 collaboration |
| Q5 | 30s 健康合并窗口、60s 每来源冷却、目标上限 100、正文上限 4 KiB | 顶层 `notices` 配置段可配、严格校验、热更新 |
| Q6 | `broadcast_id` 可由调用方提供（缺省生成） | 同 id 重发幂等且只重试未成功目标；无自动重试；部分失败如实入账 |
| Q7 | 目标集合直接读 `Config.agents` 快照 | 不硬依赖 #1034；不读 AgentRegistry |
| Q8 | v1 提供 `notices.list` 只读查询 | IPC/HTTP、需 token；不做 Web/CLI 面板与保留期清理 |
| Q9 | 不与 account-trigger workflow 联动 | 事件 trigger 保持现状，不新增 workflow 触发 |

**Scribe 落地细化（不新增裁决）**：① 顶层 `notices` 配置字段 `enabled`（缺省 true，仅控自动源）、
`health_window_ms`、`source_cooldown_ms`、`max_targets`、`max_body_bytes`；② 管理命令名
`notices.broadcast` / `notices.list`，回执键 `broadcast_id/total/accepted/duplicate/rejected/skipped`；
③ 表名 `broadcasts` / `broadcast_deliveries`，`delivery_id = notice:<broadcast_id>:<agent_id>`；
④ 健康通知 `kind=account.health`、管理员命令 `kind=operator`（可覆盖）、`source` 对应；
⑤ `AccountEvent` 增可选 `previous_kind` 承载旧状态，缺失时按 unknown 处理。

## 4. 目标与非目标

目标：

- 一次广播 = 一条持久记录 + 向发射时配置里的全部 agent 扇出；返回聚合回执（每目标 delivery_id、状态
  accepted / duplicate / rejected / skipped + reason 与总数）。部分失败可见、可审计；同 broadcast_id
  重发幂等。
- 系统可自动发：v1 接账号健康状态迁移（过滤中间态、同 key 合并抖动）与管理员命令（token 鉴权）。
- 每个 agent 有独立通知会话（`agent:<to>:internal:notice:system`，kind=`notice`），通知带来源标记与
  notice / broadcast id；不进主会话；单向、`expect_reply=false`，不生成回声链；不绕过既有 max_hops。
- 防风暴：同 (kind, 主体) 窗口合并、每来源冷却、最大目标数与正文长度上限；被合并的数量写进通知。
- 权限：v1 只允许系统组件与管理员触发；无 agent-facing 工具；任何触发记审计。
- 会话 kind 词表、admin `KINDS`、spec / CHANGELOG 同步；spec 覆盖重启后广播、幂等、部分失败、合并、
  会话隔离。

非目标：

- 不做 agent 可调用广播工具 / DSL 集成；不做被动收件箱或 severity 混合；不做 `config.reload` 与
  provider 健康事件源；不做 Web / CLI 面板与保留期清理；不新增匿名命令。
- 不改 `message_agent` 的投递 / expect_reply / max_hops / delivery_id / hop memo 语义；不改
  account-trigger workflow 行为；不新增渠道账号类型或网络请求。
- 不宣称大团队规模 / 真实 provider 的 token 成本与真实账号 health 抖动已实测。

## 5. 设计

### 5.1 链路与不变量

```text
Config.agents.keys 快照（排序、去重）
  → Notices::Broadcaster.emit(...) → broadcasts + broadcast_deliveries 持久化
  → 每目标 delivery_id = notice:<broadcast_id>:<agent_id>
  → admit_notice(delivery) → scheduling.admit(InputEnvelope source=notice)
  → notice 会话批次（agent:<to>:internal:notice:system）→ agent_turn
  → 聚合回执 accepted / duplicate / rejected / skipped + total
```

1. **广播是持久事实**：一次广播一条 `broadcasts` 行；目标集合取发射时 `Config.agents.keys` 快照
   （排序、去重），不读 AgentRegistry，不随之后配置漂移。
2. **admission 是唯一入口**：每目标走 `scheduling.admit`（source=notice），不绕过调度、不改 binding
   路由；`delivery_id` 确定性派生，重复投递由 event_id 幂等。
3. **notice 会话隔离**：每 agent 一个 `agent:<to>:internal:notice:system` 收件箱（channel_type=notice，
   kind=notice）；不混入主会话或 collaboration 会话。
4. **单向、无回声**：notice 不设可回投的 from_agent，`expect_reply=false`；`collab_hops` 记 0，
   收方后续 `message_agent` 仍从 0→1 正常计数。
5. **部分成功如实记录**：不做全有或全无，不回滚已 accepted 的目标；逐目标状态 + reason 持久化并回执。
6. **只有系统与管理员**：v1 无 agent-facing 工具；`notices.broadcast` / `notices.list` 均需 token；
   account-trigger workflow 与既有 admin account 事件不变。
7. **失败不制造静默丢失**：超限 / 非法参数拒绝并记 WARN（或 400），不静默截断；admission 拒收记
   rejected + reason；未知 / 归档目标记 skipped + reason。
8. **崩溃可恢复**：notice 复用 intent 三明治、调度批次与 `replay_unfinished`；重放不重复 transcript、
   不重复 turn。

### 5.2 广播核心与持久化（M12.6-WP1， #1065）

- 新增 `src/orchestration/notices/` 纯核心：
  - `Broadcast`：`broadcast_id`、`kind`、`severity`（`info` / `warning` / `critical`）、`title?`、`body`、
    `source`、`created_at`、`targets_snapshot`（排序去重的 agent id JSON 数组）。
  - `BroadcastDelivery`：`broadcast_id`、`agent_id`、`delivery_id`、`session_key`、`status`
    （accepted / rejected / skipped）、`reason?`、`batch_id?`、`updated_at`。
  - `BroadcastReceipt`：`broadcast_id`、`total`、`accepted`、`duplicate`、`rejected:[{agent,reason}]`、
    `skipped:[{agent,reason}]`；数组按 agent 排序；`total = accepted + duplicate + rejected + skipped`。
  - 校验：`kind` 短标识、`severity` 三值、`title` ≤ 256、`body` 非空且合法 UTF-8 且
    ≤ `notices.max_body_bytes`、`broadcast_id` 合法；空 / 非法参数 400。
- **表与迁移**（新迁移版本以合入时尾号 +1 为准，不改既有迁移）：
  - `broadcasts(broadcast_id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, kind TEXT NOT NULL,
    severity TEXT NOT NULL, title TEXT, body TEXT NOT NULL, source TEXT NOT NULL, created_at TEXT NOT NULL,
    targets_snapshot TEXT NOT NULL)`；`created_at` 索引。
  - `broadcast_deliveries(broadcast_id TEXT NOT NULL REFERENCES broadcasts(broadcast_id),
    agent_id TEXT NOT NULL, delivery_id TEXT NOT NULL UNIQUE, session_key TEXT NOT NULL,
    status TEXT NOT NULL, reason TEXT, batch_id TEXT, updated_at TEXT NOT NULL,
    PRIMARY KEY (broadcast_id, agent_id))`；`(status)` 或 `(broadcast_id, status)` 索引。
  - store 模块提供写入、按 id 读取、最近列表、按目标更新状态、计数；数据库只存元数据与广播正文
    （管理员可控、≤4 KiB），不写任何凭据。
- **确定性 delivery_id**：`notice:<broadcast_id>:<agent_id>`；同一广播同一目标恒等。首次发射写一行
  广播 + 每个目标一行 delivery，逐目标调用注入的 admission 回调（WP2 提供）。
- **幂等与重试**：同 `broadcast_id` 同指纹重发不新建广播、不改 targets 快照；已 accepted（或已计入
  duplicate）的目标回执计 duplicate 且不再入队，上次 rejected / skipped 的目标重试（成功后更新该行
  为 accepted）；同 id 不同指纹（kind/severity/title/body/source 任一不同）→ 409
  `broadcast_id_conflict`；无自动重试。`broadcast_deliveries` 的 accepted 不因重试回退为 duplicate。
- **部分失败**：逐目标状态独立，不回滚其他已 accepted 目标；回执只反映 admission 结果（accepted
  不代表 LLM 已完成，失败留在 task / intent）；原因闭集：`admission_rejected`（rejected）、
  `unknown_agent` / `session_archived`（skipped）。
- **上限**：`notices.max_targets` / `notices.max_body_bytes` 在发射入口检查；超限拒绝（管理命令 400，
  自动源记 WARN）且不创建广播行、不扇出，不静默截断。

### 5.3 notice 会话与内部投递链路（M12.6-WP2， #1066）

- **channel_type / kind**：新增内部 `notice`；会话键 `agent:<to>:internal:notice:system`
  （`Agents.session_key(to, "internal", "notice", "system")`），每 agent 一个通知收件箱；不复用
  collaboration，不按来源分键。
- **投递载荷**：`channel_type=notice`、`peer=system`、`delivery_id=notice:<broadcast_id>:<agent_id>`、
  `broadcast_id`、`agent_id`、`kind`、`severity`、`title?`、`body`、`source`、`created_at`。正文首行
  `System notice (<kind>/<severity>): <title>`（无标题时省略标题），尾行带
  `[notice: <delivery_id>] [broadcast: <broadcast_id>]` 标记；来源
  `Bus::MessageSource.new("notice", "internal", "system")`；正文与来源字段走既有 UTF-8 / 控制字符清理
  口径，标记边界不可被正文伪造。
- **admission（`admit_notice`）**：目标存在性看 `@config.agents`（不依赖 #1034 / AgentRegistry）；
  `@lifecycle_store.archived?(session_key)` → skipped `session_archived`；未知目标 skipped
  `unknown_agent`；其余按 `Sessions::Scheduling::InputEnvelope`（source=notice、sender=system、policy
  取 `Policy.resolve_session(@config.gateway.session, agent.session)`）调用 `scheduling.admit`；
  accepted 时 `@lifecycle_store.touch(session_key, agent_id, "notice")`。admission 是唯一入口，不走
  binding 路由，不新增渠道账号。
- **批次执行**：`run_batch_job` 识别 channel_type=notice → `run_notice_batch`；逐 input 解码，intent
  三明治（`record_intent(delivery_id, "message", payload)`、`finish_intent`）、transcript 执行期落库
  （按 delivery_id 去重注入）、`task_id = "turn:<delivery_id>"`、`agent_turn(agent_name, agent,
  session_key, task_id: task_id, event_id: delivery_id, collab_hops: 0)`；写 agent 回复、完成 task、
  结束 intent；无 `expect_reply` / 无回投；单目标失败只标记该 intent，不阻断其他目标。
- **重放**：`replay_unfinished` 增加 notice 分支，按 channel_type 分派到 notice 处理（与 collaboration
  同套 intent 三明治 / 去重 / replay 口径）；`scheduling.recover_dispatch` 等既有批次恢复路径不变。
- **词表与查询**：`SessionKey.kind_for` 增 `notice`；`Admin::IPC::SessionFilterParser::KINDS` 增
  `notice`；`Scheduling::RESERVED_SOURCES` 增 `notice`；`sessions.list` 的 kind 过滤接受 `notice`。
- **可复用内部投递**：按 channel_type 泛化 collaboration 的 payload / admission / 批次 / 重放分支，
  不新开一套旁路；`message_agent` 的 expect_reply / max_hops / delivery_id / hop memo 语义不变；通知
  turn 的 `collab_hops=0`，收方后续 `message_agent` 仍 0→1 正常计数。

### 5.4 管理面命令与配置（M12.6-WP3， #1067）

- `Admin::Service::Commands::COMMANDS` 增 `notices.broadcast` / `notices.list`；`ANONYMOUS_READ` 不变
  （两者均需 token）；HTTP `POST /api/v1/notices.broadcast`、`GET /api/v1/notices.list`；IPC 走同一
  `Commands#call`；Gateway 注入 NoticesService（未注入 → 501 unavailable，与既有口径一致）。
- **`notices.broadcast`** 参数闭集：`body` 必填、`severity?`（info|warning|critical，缺省 info）、
  `title?`（≤256）、`kind?`（缺省 `operator`，合法短标识）、`broadcast_id?`（缺省生成）；`source`
  固定 `operator`。返回聚合回执 `{broadcast_id,total,accepted,duplicate,rejected:[{agent,reason}],
  skipped:[{agent,reason}]}`；同 id 同内容重发幂等（只重试未成功目标），不同内容 409 conflict；校验
  失败 400 且不产生广播。
- **`notices.list`**：`limit` 1..200 缺省 50、可选 `broadcast_id`；按 `created_at` 倒序；无
  broadcast_id 返回摘要（broadcast_id、kind、severity、title、source、created_at、总数与各状态计数），
  带 broadcast_id 返回正文与逐目标 deliveries（agent_id、delivery_id、session_key、status、reason、
  batch_id、updated_at）；未知 id 404；只读、不改状态；不返回凭据/密钥。
- **顶层 `notices` 配置（`NoticesConfig`）**：

```yaml
notices:
  enabled: true            # 仅控自动源；管理员命令始终可用
  health_window_ms: 30000  # 1000..300000
  source_cooldown_ms: 60000 # 0..3600000
  max_targets: 100         # 1..1000
  max_body_bytes: 4096     # 256..16384
```

  `YAML::Serializable::Strict` 口径：未知键、错误类型、越界值装载失败并保留旧配置；热更新成功后下一次
  发射 / 合并窗口使用新值，已在途 / 已持久化的广播不受影响；非法候选整体拒绝。
- **管理与安全**：命令日志只记 broadcast_id / kind / 状态计数，不记正文；`notices.list` 需 token；
  `notices.broadcast` 只允许管理员（token），不新增 agent 工具、不改变 `tools.allow`。

### 5.5 账号健康事件源、合并限流与安全边界（M12.6-WP4， #1068）

- **事件字段**：`Bus::AccountEvent` 增可选 `previous_kind : String? = nil`（尾置默认，旧构造与旧 JSON
  兼容）；Supervisor 的 health 转换事件携带前一个状态（首次未知为 nil）；只在 `health.*` 且状态
  ∈ `CONNECT_OK`（online / registered / connected）或 `CONNECT_FAILED`（offline / degraded / stopped /
  kicked）时进入 notice；其它中间态忽略。
- **接入点**：Gateway `consume_bus` 的 `Bus::AccountEvent` 分支在既有 `@ipc.tap.publish("account.…")`
  与 `@triggers.dispatch_event(event)` 之后追加 notice 发射；异常 observe 隔离，不影响既有路径；
  `notices.enabled=false` 时不发射自动源（管理员命令仍可用）；Q9：不联动 workflow trigger，事件 trigger
  保持现状。
- **健康合并器（纯状态机，可注入时钟）**：key = `(channel_type, account_id)`；窗口自首条合格事件起算
  `health_window_ms`；窗口内多条转换合并为一条广播（首条 `previous_kind`、末条状态、transitions
  计数、末条时间；首条 previous 未知记 unknown）；窗口到期由 Gateway 后台 fiber（≤1s 轮询 / 可注入
  时钟）flush；若距上次同 key 发射不足 `source_cooldown_ms` 则顺延；窗口末状态 CONNECT_OK → severity
  info、CONNECT_FAILED → warning；同一 key + 窗口确定性生成 `broadcast_id`（同窗口重放幂等）。
- **通知正文**：结构化字段 channel、account_id、old/new health、transitions、time；只带状态与 id，
  不带 token / 凭据 / 完整配置；正文长度受 `notices.max_body_bytes`；超限或目标超
  `notices.max_targets` 时拒绝并记 WARN，不静默截断；无 `from_agent` / 无 `expect_reply`。
- **可观测**：广播记录与每目标状态落库；管理面 `notices.list` 可查；日志不含正文与凭据。

### 5.6 兼容与迁移边界

- 新表走新迁移版本（以合入时 main 尾号 +1 为准），不改既有迁移；旧库启动按迁移器前推。
- `message_agent`、collaboration、account-trigger workflow、既有 admin `account.*` 事件、`tools.allow`
  与 fork 行为不变；notice 的 admission 直接分支不改 binding 路由。
- `SessionKey.kind_for` 增 `notice`；`sessions.list` 的 kind 过滤接受 `notice`，默认列表语义不变
  （默认不过滤 kind，notice 会话随之可见）。
- `Bus::AccountEvent` 新字段尾置可选，旧构造 / 旧 JSON 兼容；`notices` 配置热更新不需要重启。
- 无 `notice` 渠道账号配置；不新增匿名命令；v1 不做保留期清理（表增长风险见 §9）。

### 5.7 实现回写（M12.6-WP5 #1069，不改变裁决口径）

按 proposal-lifecycle §3.3 对齐已合入实现（WP1–WP4）与本文 §5.1–§5.6；以下差异以本节为准，
裁决 Q1–Q9、E1–E16 与安全边界不变：

- **管理面返回形状（§5.4）**：`notices.list` 无 id 返回
  `{broadcasts:[摘要],notices:[同摘要]}`（两键互为同内容别名）；摘要含
  `broadcast_id/kind/severity/title/source/created_at/total/accepted/rejected/skipped/counts`，
  `counts` 同 `total/accepted/rejected/skipped`，摘要不含正文；带 id 返回顶层广播字段（含 `body`）+
  嵌套 `broadcast` 同对象 + `deliveries`（`agent_id/delivery_id/session_key/status/reason/batch_id/updated_at`）
  + 顶层 `total/accepted/rejected/skipped/counts`；排序固定 `created_at DESC, broadcast_id DESC`。
  持久化投递状态只有 `accepted/rejected/skipped`，故列表计数无 `duplicate`；`duplicate` 只出现在
  `notices.broadcast` 回执（由同 id 重发时已 accepted 目标产生）。
- **管理面校验与错误（§5.4）**：`notices.broadcast` 的 `source` 固定 `operator`，`title` ≤256 字节、
  `body` 非空白且合法 UTF-8 且 ≤ `notices.max_body_bytes` 字节；`kind` 缺省 `operator`、
  匹配 `[a-z][a-z0-9._-]{0,63}`；`broadcast_id` 缺省 `bcast:<24 hex>`、匹配
  `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}`；未知键（信封键 `type`/`id` 豁免）400 且不落广播；
  `notices.list` 的 `broadcast_id` 非空白、`limit` 1..200 缺省 50；未注入 `NoticesService` 时两命令
  回 501 `unavailable`（`not wired`），`Commands` 表征基线 83 条（IPC `CAPABILITIES` 与 HTTP 路由同登记）。
- **通知载荷与持久化（§5.2/§5.3）**：`Delivery` 首行无标题为 `System notice (<kind>/<severity>):`，
  有标题追加 ` <title>`；尾行固定 `[notice: <delivery_id>] [broadcast: <broadcast_id>]`；payload 含
  `expect_reply=false`、不含 `from_agent`；单行字段经 UTF-8 scrub 与 CR/LF/控制字符折为空格并 trim，
  正文经 `InboundSanitize`，固定首尾行在清理后拼装。迁移版本实际合入为
  `NOTICE_SCHEMA_V23`（`broadcasts` / `broadcast_deliveries` 均带 CHECK）；首次建广播在同一事务写入
  广播行与每目标 `rejected/admission_rejected` 占位行，随后逐目标 admission 更新状态；指纹只覆盖
  `kind/severity/title/body/source`（不含 `created_at` 与目标快照）；重发只遍历已存目标快照，
  不追加之后新增的配置 agent。
- **健康自动源细节（§5.5）**：`previous_kind` 归一化：去 `health.` 前缀，空/缺失→
  `unknown`；窗口 `transitions` 计窗内合格事件数（含首条），`old/new` 取窗首 `previous_kind`
  （缺失归一为 unknown）与末条状态，`created_at`/`time` 取末条事件时间；正文 JSON 同时输出
  `old/new` 与 `old_health/new_health` 等价键；`broadcast_id` 为 `bcast:health:<sha256 前 32 hex>`；
  后台 flush 默认 100ms（属性可配，≤1s），wake channel 停止；`enabled=false` 在 observe/flush
  清空未发射窗口；热更新 `health_window_ms` 只对新窗口生效、已有 active 窗口保旧 deadline，
  `source_cooldown_ms` 在下一次冷却判定生效；自动广播目标在 flush/发射时读当前 `Config.agents.keys`
  排序去重快照；超 `max_body_bytes`/`max_targets` 只记 WARN 拒绝，不落广播、不截断。
- **文档回写范围**：同步 `docs/design/spec/08-multi-agent.md`、`09-admin-protocol.md`、
  `10-security.md`、`11-hot-reload.md`、`13-module-layout.md`、`examples/config.example.yaml` 与
  `CHANGELOG.md`；不修改裁决、不改产品源码。

## 6. 契约变更清单（M12.6-WP5， #1069）

- `docs/design/spec/08-multi-agent.md` §8.1：broadcast / notice 模型、notice channel / kind、每 agent
  收件箱、单向无回投、幂等与聚合回执、与 message_agent / max_hops 边界。
- `docs/design/spec/09-admin-protocol.md`：`notices.broadcast` / `notices.list` 参数、回执、token、
  400/404/409、COMMANDS 计数、sessions.list kind=notice。
- `docs/design/spec/10-security.md`：仅系统 + 管理员可触发、无 agent 工具、token 鉴权、限流 / 上限、
  正文不含凭据、日志不记正文、notice 与主会话隔离。
- `docs/design/spec/11-hot-reload.md`：`notices` 配置热更新与 invalid 保旧。
- `docs/design/spec/13-module-layout.md`：新增 `src/orchestration/notices/`、`src/platform/store/notice_store.cr`、
  `src/platform/cli/gateway_notices.cr` 等。
- `examples/config.example.yaml`：`notices` 段与默认值；`CHANGELOG.md` `[Unreleased]` 条目（以 PR 号
  结尾）；实现偏差回写契约。

## 7. 工作包切片（M12.6）

| 包 | 内容 | 估时 | issue |
|---|---|---|---|
| M12.6-WP1 | 广播核心与持久化：broadcasts / broadcast_deliveries、幂等与聚合回执 | 2–3 pd | #1065 |
| M12.6-WP2 | notice 会话与内部投递链路：admission、批次执行与崩溃重放 | 2.5–4 pd | #1066 |
| M12.6-WP3 | 管理面命令与配置：notices.broadcast / notices.list 与 notices 配置热更新 | 1.5–2.5 pd | #1067 |
| M12.6-WP4 | 账号健康事件源、合并限流与安全边界 | 2–3 pd | #1068 |
| M12.6-WP5 | 契约与文档回写：spec 08/09/10/11/13、示例与 CHANGELOG | 0.5–1 pd | #1069 |
| M12.6-WP6 | 独立验收：E1–E16、故障注入与 `m12-gate.md` M12.6 段 | 1.5–2.5 pd | #1070 |

合计 **10–16 pd**；六包挂期子卡 #1064，#1064 挂 Proposal #1035。Automation order 为 `[12, 6, n]`，
排在 M12 主期 `[12, 0, n]`、M12.2 `[12, 2, n]`、M12.3 `[12, 3, n]`、M12.4 `[12, 4, n]` 与 M12.5
`[12, 5, n]` 之后。M12 合计变为 **30 包 / 50.5–81 pd**（含并发 M12.4 与 M12.5 终值）；全程序总量
**519–826 pd / 313 包**（weekly 口径 509–808.5 pd / 303 包）。不改变当前 active 主线与 M12 标题。

依赖（全部原生 `blocked_by`）：WP1(#1065) → WP2(#1066) → WP3(#1067) → WP4(#1068) → WP5(#1069) →
WP6(#1070)；无跨期前置。开工仍须 active milestone、前置完成证据与外部依赖三闸。

## 8. 验收口径（E1–E16）

- **E1（WP1）广播持久化与目标快照**：一次广播写一条 `broadcasts` 行 + 每配置 agent 一条 delivery 行
  （按 id 排序）；targets 快照不随后续配置变化漂移；广播 / 目标关系完整可回读。
- **E2（WP1）幂等与重试**：同 broadcast_id 同内容重发不新建广播、不改快照；已成功目标计 duplicate
  不再入队，rejected / skipped 目标重试；同 id 不同内容 409 `broadcast_id_conflict`；无自动重试、
  无重复 turn。
- **E3（WP1）聚合回执与部分失败**：回执含 broadcast_id、total、accepted、duplicate、rejected、
  skipped（含 agent、reason），数组按 agent 排序；部分成功不回滚；原因闭集符合契约；回执不冒充
  LLM 完成。
- **E4（WP1）迁移与持久性**：新迁移可从旧库前推，旧表 / 旧数据不变；重开库能回读广播与 delivery；
  UNIQUE / 主键约束生效；`broadcasts` / `broadcast_deliveries` 有查询与计数方法。
- **E5（WP2）notice 会话与词表**：会话键 `agent:<to>:internal:notice:system`；channel_type=notice、
  kind=notice；`SessionKey.kind_for` 与 `Admin::IPC::SessionFilterParser::KINDS` 含 notice；`sessions.list`
  可按 kind=notice 过滤；notice 会话与主会话 / collaboration 会话隔离；transcript 来源标记为
  `channel=notice account=internal peer=system`。
- **E6（WP2）单向、无回投、hops 不绕过**：notice 无 from_agent、`expect_reply=false`；不产生回投；
  通知 turn 的 `collab_hops=0`，收方后续 `message_agent` 仍从 0→1 计数，max_hops 语义不回归。
- **E7（WP2）admission、批次与重放**：admit 经 `scheduling.admit` 受理；每目标一轮 turn、同会话保序；
  intent 三明治、transcript 执行期落库、去重注入；崩溃重放不重复 transcript / turn；unknown_agent /
  session_archived 目标 skipped 且不阻塞其他目标。
- **E8（WP3）`notices.broadcast` 命令**：IPC/HTTP 同形；需 token（匿名拒绝）；参数校验（body 必填、
  severity / title / kind / broadcast_id 边界）400；回执形状正确；同 id 幂等与 409 conflict；未注入
  service 返回 501；日志不含正文。
- **E9（WP3）`notices.list` 只读查询**：需 token；limit 1..200、缺省 50；按 created_at 倒序；无
  broadcast_id 返回摘要计数，带 broadcast_id 返回正文与 deliveries；未知 id 404；只读不改状态；
  不返回凭据。
- **E10（WP3）`notices` 配置与热更新**：默认值（enabled=true、30000、60000、100、4096）与边界范围；
  未知键 / 类型 / 越界拒绝并保留旧配置；热更新成功后下一次发射 / 窗口使用新值；`enabled=false`
  仅停自动源，管理员命令仍可用。
- **E11（WP4）账号健康过滤与合并**：只触发 CONNECT_OK / CONNECT_FAILED，中间态不入；同 key 窗口内
  多条转换合并为一条广播（old/new/transitions/time 正确）；`source_cooldown_ms` 生效；窗口由可注入
  时钟验证；broadcast_id 对同窗口确定；末状态决定 severity。
- **E12（WP4）事件源安全与可观测**：通知只带 channel、account_id、old/new health、transitions、time，
  不含 token / 凭据；超限拒绝并记 WARN；既有 admin account 事件与 account-trigger workflow 行为不变；
  notice 异常不影响总线消费；`previous_kind` 旧构造 / 旧 JSON 兼容。
- **E13（WP5）文档回写**：spec 08 / 09 / 10 / 11 / 13、`examples/config.example.yaml` 与 CHANGELOG
  和实现一致；`check_docs` FAIL=0；verify docs / anchors 通过；无行号锚与死链；CHANGELOG 条目以 PR 号
  结尾。
- **E14（WP6）安全与隐私边界**：v1 无 agent 可调用广播工具；notices.broadcast / notices.list 需
  token；notice 与主会话 / collaboration 隔离；日志不记正文；正文 / 来源不可伪造边界；跨目标不串投。
- **E15（WP6）门禁与回归**：标准四条（format-check / spec / lint / release）+ `check_docs.rb` FAIL=0
  + verify docs / anchors；三平台 CI 全过；message_agent / collaboration / account-trigger workflow /
  既有 admin account 事件 / sessions.list 默认过滤 / tools.allow 不回归。
- **E16（WP6）独立验收与门禁证据**：E1–E15 由 WP6 独立复验并逐项写入
  `docs/design/review/m12-gate.md` 的 M12.6 段；未实测项（真实 provider / 账号 health 抖动、大团队
  token 成本、真实 crash 时序等）明确标「未验证」；WP6 未过不得打 v0.10.0 tag。

**No-Go（任一复现即阻断）**：同 broadcast_id 重复投递或重复 turn；notice 落入主会话 / collaboration
会话；agent 可触发广播（v1）；notice turn 可回投或绕过 max_hops；账号健康抖动刷 N 轮或中间态广播；
部分失败被吞或整体回滚；正文 / 日志出现 token 或凭据；既有 account-trigger workflow 行为改变。

## 9. 风险与未验证项

- **默认开启的 token 成本**：`notices.enabled` 缺省 true，一次账号健康广播 = N 个 agent turn；窗口 /
  冷却为落地默认值，未在真实大团队与真实 provider 上实测成本。
- **真实 health 抖动**：不同适配器 health 状态机与平台网络抖动未真机实测；合并 / 冷却参数可能需按
  实测调整。
- **崩溃时 pending 窗口**：合并窗口在内存中，进程崩溃可能丢尚未 flush 的窗口（已 accepted 的广播
  持久化可重放）；不承诺崩溃后补发未 flush 的窗口。
- **存储增长**：v1 不做保留期清理；`broadcasts` / `broadcast_deliveries` 随事件累积，后续按保留策略
  另案。
- **`previous_kind` 兼容**：新增可选字段对旧事件 / 旧 JSON 的兼容需 spec 锁定；首次事件旧状态未知。
- **未实测**：真实 provider / 真实账号 health 抖动、跨平台（Windows）时间与持久化行为、大团队
  fanout 的 token 成本与延迟、真实崩溃时序下 notice replay 的端到端表现。
