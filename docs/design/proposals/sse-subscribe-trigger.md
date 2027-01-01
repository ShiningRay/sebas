# SSE 订阅触发器：`trigger.type: sse` 把 HTTP 事件流持续唤起目标 Agent（Proposal）

> 状态：**accepted**（2027-01-01 定稿）；实现进度以 M13.5 期子卡 [#1323](https://github.com/ShiningRay/sebas/issues/1323) 为准。
> Tracking：[Proposal #1314](https://github.com/ShiningRay/sebas/issues/1314)；期子卡 [#1323](https://github.com/ShiningRay/sebas/issues/1323)。
> 工作包：WP1 [#1324](https://github.com/ShiningRay/sebas/issues/1324)、WP2 [#1325](https://github.com/ShiningRay/sebas/issues/1325)、WP3 [#1326](https://github.com/ShiningRay/sebas/issues/1326)、
> WP4 [#1327](https://github.com/ShiningRay/sebas/issues/1327)、WP5 [#1328](https://github.com/ShiningRay/sebas/issues/1328)。
> 裁决：[accepted-design 与 Q1–Q8](https://github.com/ShiningRay/sebas/issues/1314#issuecomment-8268910255)｜[Triager 研判](https://github.com/ShiningRay/sebas/issues/1314#issuecomment-8265555067)。
> 关联：[编排 spec](../spec/07-orchestration.md)、[会话与记忆](../spec/06-session-memory.md)、[管理面协议](../spec/09-admin-protocol.md)、
> [workflow agent.turn](workflow-agent-turn.md)（#1246，本案 WP4 扩其 `input` 键）、[工作流执行身份](workflow-exec-agent.md)（#689）、
> [webhook 入站安全](webhook-ingress-security.md)（#1003，凭据先例）、[MCP 能力面](mcp-client-wiring.md)（#456，`DestinationGuard` 先例）；
> 姊妹提案 [#1313](https://github.com/ShiningRay/sebas/issues/1313) 文件 tail 触发器（待研判，若通过须对齐本案共用件，见 §3）。
> WBS：[m13-sse-subscribe-trigger.md](../plan/wbs/m13-sse-subscribe-trigger.md)。
> 修订记录：2027-01-01 初稿。Maintainer 指令「通过 #1314，排 M13」；研判三项须裁项与 Q1–Q8 按建议项定稿。

## 1. 背景与事实边界

本契约只写代码与配置事实。源码引用一律用文件路径 + 类/方法名与文档 `§节号`，不写行号锚。
基线：定稿时 `origin/main` `e5cee131`。

### 1.1 现状链路

- **触发器只有四类**：`src/orchestration/dsl/dsl.cr` 的 `DSL::Parser` 白名单只有 `cron` / `event` / `webhook` / `account`，
  `Trigger` record 为 `(type, schedule, source, security)`。`src/orchestration/triggers/triggers.cr` 的 `TriggerManager#load_from_registry`
  只对 `cron`（登记 `wake_schedules` 行）与 `webhook`（内存名集合）做装载；`event` / `account` 由宿主总线消费循环内联调 `dispatch_event`。
- **触发正文到不了 workflow 动作**：webhook 正文经 `InputEnvelope` → `scheduling.admit` 落 `session_inputs`
  （`src/platform/cli/gateway_hooks.cr` 的 `handle_hook_submission`），`run_hooks_batch` 逐事件调
  `TriggerManager#fire_webhook(name, content, event_id, …)`，但 `fire_webhook` 的 `payload` 形参从未转交 `Engine#start`；
  `src/orchestration/engine.cr` 的 `Engine#action_args` 只展开 `idempotency_key` 里的 `${trigger.event_id}`。
- **`agent.turn` v1 只收静态 `prompt`**：[workflow-agent-turn.md](workflow-agent-turn.md) §2.2 把「触发正文拼入 prompt」列为非目标（Q5）；
  M13.2 五包 #1274–#1278 定稿时全部未开工。
- **批次消费只有三个内部分支**：`src/platform/cli/gateway_dispatch.cr` 的 `run_batch_job` 只特判 `hooks`（五段键第 3 段）、
  `collaboration` 与 `notice`（第 4 段），其余走 `run_dispatch_batch`。
- **三处闭集必须随新触发类型扩展**：`src/sessions/scheduling/envelope.cr` 的 `RESERVED_SOURCES`
  （`reminder work webhook collaboration steer notice`，M12.5 另增 `cli`）；`src/orchestration/run_end_compaction.cr` 的
  `UNATTENDED_TRIGGERS`（`cron event webhook account`）与 `HOOK_SESSION_KEY`；`src/platform/store/session_query_store.cr` 的
  `SessionKey.kind_for` / `INTERNAL_ACCOUNTS`（hooks 会话今天落 `kind=user`、`source_parts` 为 nil）。

### 1.2 仓库内既有 SSE 读取为什么不能复用

- `src/providers/http_stream.cr` 的 `each_sse_data` 只认 `data:` 行（注释明写跳过 `event:` 与注释行），为 LLM 流式分片而写。
- `src/mcp/transport/streamable_http_client.cr` 的 `read_sse` 是单请求有界读取（单事件 1 MiB / 1000 事件 / 120 s 三重上限），
  按空行分事件后交给 JSON-RPC 解析，读完即关，不是长连接。
- `src/admin/http/server.cr` 的 `serve_sse` 是服务端下发，方向相反。
- `shard.yml` 无 SSE / EventSource 依赖；须用标准库 `HTTP::Client`。#465 落地时的实证教训：`HTTP::Client#exec` 非 block 形式拿不到
  `body_io`，流式读必须用 block 形式。

### 1.3 可复用先例

- 长连接生命周期：`src/channels/lark/ws_longconn.cr` 的 `run_loop` / `next_backoff` / 健康三态；
  `src/channels/dingtalk/stream_longconn.cr` 的 `RunGeneration`（`attach_session` / `close_session` / `finish`）保证旧连接不再投递。
- 网段与 scheme 护栏：`src/mcp/transport/destination_guard.cr` 的 `DestinationGuard`（默认拒私网 / 回环 / 链路本地，不跟随 3xx）；
  `src/providers/models.cr` 的 `Transport.guard(uri, allow_insecure_http)`（默认拒远程明文，回环明文不受此限）。
- 凭据：`src/platform/keys/hook_secret_store.cr` 的 `HookSecretStore`（vault 命名空间 `hooks/<name>/secret`）；
  `src/platform/cli/mcp_token_command.cr` 的 `sebas mcp token set|delete|status`（stdin 读入，不回显明文）。
- 投递骨架：webhook 的 `InputEnvelope` → `scheduling.admit` → `run_batch_job` 分支 → `engine.start`；
  `src/sessions/scheduling/policy.cr` 的容量缺省 `DEFAULT_MAX_PENDING_BATCHES = 32`、`DEFAULT_MAX_PENDING_BYTES = 262144`。
- 存储：`src/platform/store/schema_migrations.cr` 的版本化迁移（`PRAGMA user_version`，整版本事务）；
  `Store#memo_insert?` / `memo_get` 的 first-write-wins memo。

## 2. 目标与非目标

### 2.1 目标

- workflow 声明 `trigger.type: sse` + `source`（绝对 http(s) URL）即可让网关作为 SSE 客户端持续订阅；每条事件（可按 `event:` 名过滤）
  对应一个 run，经 admission 与 webhook 同一条消费骨架投递。
- 断线按指数退避重连；服务端给 `id:` 且 `resume: true` 时重连带 `Last-Event-ID`，重放事件按 `id:` 去重不重复 run。
- `agent.turn` 增可选 `input` 键，把事件正文以 `<untrusted_trigger_input>` 包裹附在 `prompt` 后送入回合；sse / webhook / event 三类触发统一受益。
- 凭据不进 YAML：`auth.type: bearer` 的 token 只存 vault；`workflows.list` 载荷与日志对 URL query 脱敏。
- 工作流热重载：新增 / 删除 / 停用 / 改指纹即时建断连；不含 sse 触发器的 workflow 与现有四类触发零变化。

### 2.2 非目标

- WebSocket 触发器；通用 `${trigger.*}` 插值；合并 `src/providers/http_stream.cr` 与 `src/mcp/transport/streamable_http_client.cr` 的既有 SSE 读取器。
- `triggers.status` 管理命令；新增 `sessions.kind`；多个 workflow 共享同一 URL 的连接。
- 显式 `workflow.batch` 下把整批正文拼入 `input`（v1 只读本 run 的 `trigger_event_id` 对应 memo，见 §7.2）。
- 改 `run_hooks_batch` 显式 batch 分支占 Pool worker 轮询的存量逻辑（#1246 §2.2 非目标）；为 #1313 预建 `file` 分支（只保证分派点可扩展）。
- 服务端不给 `id:` 时的恰好一次交付（见 §5.3 交付语义）。

## 3. 裁决记录

Maintainer 2027-01-01 指令「通过 #1314，排 M13」。裁决评论见文首；研判评论指出三项须裁（Q3 / Q2 / 与 #1313 共用件归属），
其余按建议默认收敛。定稿口径：

| 项 | 定稿口径 | 取值来源说明 |
|---|---|---|
| Q1 DSL 形态 | A：`trigger.type: sse` + `source`（绝对 URL）+ 嵌套 `sse` 子段；`Trigger` record 新增 `sse : TriggerSse?` 一个字段 | 采纳研判建议，未经 Maintainer 逐项指定 |
| Q2 凭据形态 | A 为主：bearer token 只存 vault 命名空间 `triggers/sse/<wf_id>/token`，YAML 只写 `auth.type`；`?token=` 进 URL 不禁止，但 `workflows.list` 载荷 `trigger.source` 与全部日志对 query 强制脱敏；`workflows.get` 是编辑真源，原样返回 | 研判须裁项，采纳其建议 A 为主、C 不禁止但脱敏 |
| Q3 目标网段 | A：复用 `DestinationGuard` 默认拒私网 / 回环 / 链路本地且不跟随 3xx；`allow_private: true` 显式放行；远程明文 http 另须 `allow_insecure_http: true`，回环明文不受此限 | 研判须裁项，采纳其建议 A |
| Q4 投递车道与背压 | admission 车道；容量满时断开连接、退避后带 `Last-Event-ID` 重连让服务端重放，服务端无 `id:` 时 warn 计数 | 采纳研判建议 |
| Q5 payload 信封 | JSON `{event, id, data}`；`sse.payload: data` 可选只给 `data` | 采纳研判建议 |
| Q6 与 #1313 共用件归属 | 本案先落地：建 `trigger_cursors` 表、定会话键族 `agent:<owner>:triggers:<type>:<wf_id>`、`agent.turn` `input` 键与 memo 旁路只排一次归本案 WP4；#1313 若后续通过须对齐、不再重排 WP4 | 研判须裁项，采纳其「先落地者建、后者对齐」 |
| Q7 可观测性 | v1 只打 info / warn 日志 + `runs.list`；不加 `triggers.status` | 采纳研判建议 |
| Q8 交付语义 | 有 `id:` 且 `resume: true` 时至少一次 + 去重；无 `id:` 时至多一次；不承诺恰好一次。`idle_timeout` 缺省 90 s；`retry:` 夹在 `[initial, max]` | 采纳研判建议，按提案原文写 |
| 排期 | 纳入 M13 · v0.11.0 子期 M13.5；Automation order `[13, 5, n]`，排在 M13 主期与 M13.1–M13.4 之后；active 主线不变 | Maintainer 指令 |

研判带来的三处口径纠正（只修事实描述）：`run_batch_job` 是三分支（hooks / collaboration / notice），triggers 分支照 notice 分支形态新增；
`src/orchestration/workflow_directory.cr` 的禁冒号规则只对 webhook 生效，不套到 sse 的 URL `source`，`event_id` 仍不嵌 URL；
`each_sse_data` 连 `event:` 都不解析，不能直接复用。

## 4. DSL 与装载期校验（WP1）

### 4.1 `trigger.type: sse` 与 `source`

- `DSL::Parser` 白名单加 `sse`；`source` 必填，须为绝对 `http` / `https` URL：有 scheme、host，可带端口与路径；
  拒绝 userinfo（`user:pass@`）与 fragment。`WorkflowDirectory.classify` 的冒号规则保持只对 webhook 生效。
- `Trigger` record 新增 `sse : TriggerSse? = nil`，在解析 `security` 的同位置经 `TriggerSseConfig.parse` 得到；非 sse 触发器声明 `sse` 段即拒绝。

### 4.2 `sse` 子段键闭集

| 键 | 类型 / 范围 | 缺省 | 说明 |
|---|---|---|---|
| `events` | 字符串数组，元素非空 | 全部 | 只订阅这些 `event:` 名；无 `event:` 字段的事件按空串匹配（需显式列 `""` 才收） |
| `auth` | 映射，键闭集 `type` | `type: none` | `type` 闭集 `none` / `bearer`；bearer 时 token 只从 vault 读（§6.4） |
| `headers` | 字符串映射 | 空 | 非敏感静态请求头；键不区分大小写拒 `Authorization`（凭据只走 `auth`） |
| `reconnect` | 映射，键闭集 `initial` / `max`，时长 100 ms–10 min 且 `initial <= max` | `1s` / `60s` | 指数退避区间 |
| `idle_timeout` | 时长 1 s–30 min | `90s` | 无任何字节（含注释行）即判死 |
| `max_event_bytes` | 整数 1024–1048576 | `65536` | 单事件累计字节上限；硬上限 1 MiB 与 MCP 单事件同口径 |
| `resume` | 布尔 | `true` | 重连是否带 `Last-Event-ID`（服务端给 `id:` 时生效） |
| `payload` | 闭集 `envelope` / `data` | `envelope` | 投递正文形态（§6.3） |
| `allow_private` | 布尔 | `false` | 放行私网 / 回环 / 链路本地目标（§4.3） |
| `allow_insecure_http` | 布尔 | `false` | 放行远程明文 http（§4.3） |

时长写法与 `recovery.deadline_seconds` 的数值口径不同：`sse` 段统一接受带单位字符串（`500ms` / `1s` / `2m`），
装载期换算为 `Time::Span`。未知键、错误类型、越界值在装载期拒绝并定位 `workflow.<id>.trigger.sse.<field>`；
装载、`workflows.create` / `workflows.update` 写命令与热重载三路径同口径。`enabled: false` 的 workflow 不校验 `sse` 段（沿用 disabled 先于校验）。

### 4.3 目标网段与 scheme 护栏

- 装载期用 `DestinationGuard.parse_url(source)` 判定目标是否私网 / 回环 / 链路本地；命中且未声明 `allow_private: true` 即拒绝。
- 远程明文 `http` 须 `allow_insecure_http: true`；回环明文不受此限（口径同 `Transport.guard`）。只校验不建连。
- 建连时不跟随 3xx（§5.2）；DNS 解析后的地址复检由 WP2 在拨号前调用 `DestinationGuard.resolve_dial_address` 完成。

### 4.4 订阅指纹

`TriggerSse#fingerprint(workflow_id)`：对 `(source 去 query/fragment, headers 规范化排序, auth.type, events 排序)` 做 SHA-256。
WP3 对账重载以指纹判断「订阅是否变化」；`reconnect` / `idle_timeout` / `max_event_bytes` 等运行参数变化同样改变指纹（整体重建订阅），v1 不做原地热改。

### 4.5 列表脱敏

`src/admin/service/workflows.cr` 的 `workflows.list` 载荷对 `type: sse` 的 `trigger.source` 去掉 query 与 fragment（保留 scheme / host / path）；
其他触发器类型不变。`workflows.get` 返回源文原样（编辑真源，`if_revision` 基线不变）。

## 5. SSE 解析器与订阅器（WP2）

### 5.1 `SseParser`

新文件 `src/orchestration/triggers/sse_parser.cr`，纯状态机：喂入一行，产出零或一事件。规则按 WHATWG：

- 行尾 `\r\n` / `\n` / `\r` 三种；字段 `event:` / `data:` / `id:` / `retry:`，冒号后可跟一个空格；`:` 开头为注释行，只作活跃信号。
- 多条 `data:` 以 `\n` 拼接；空行派发当前事件；`id:` 含 NULL 则忽略该 `id`；`retry:` 非数字忽略，否则为毫秒。
- 流结束时未派发的残余（无空行收尾）不派发。
- 单事件累计字节超 `max_event_bytes`：整条丢弃并计数、打 warn，后续事件继续（不截断派发，避免半条 JSON 进 Agent）。
- 非 UTF-8 字节替换 U+FFFD；`data` 含 NUL 字节的事件跳过并计数（与 #1011 指出的「静默丢弃」教训同口径：丢弃必须计数并可见）。

### 5.2 `SseSubscriber` 生命周期

新文件 `src/orchestration/triggers/sse_subscriber.cr`，每订阅一个实例、一个读循环 fiber；对 Engine / Store / Gateway 零依赖，
外部能力经注入的 `Proc` 接入（WP3 装配，spec 用进程内假源）：

| 注入 | 签名 | 职责 |
|---|---|---|
| `token_provider` | `Proc(String?)` | `auth.type: bearer` 时取 token；取不到不建连 |
| `dedup` | `Proc(String, Bool)` | 以 `sse:<wf_id>:<server_id>` 判重（memo first-write-wins） |
| `cursor` | `Proc(String?, Nil)` | 回写服务端 `id:` 到 `trigger_cursors` |
| `generation` | `Proc(Int32)` | 取本订阅下一次连接代次 `gen`（持久化、单调递增） |
| `deliver` | `Proc(SseEvent, Symbol)` | 投递到 admission；返回 `:accepted` 或 `:capacity_exceeded` |

- 建连：`HTTP::Client#exec` 用 block 形式取 `body_io`；请求头 `Accept: text/event-stream`、`Cache-Control: no-cache`、
  `TriggerSse.headers`；`resume` 且有游标时带 `Last-Event-ID`；bearer 时 `Authorization: Bearer <token>`。`read_timeout` 取 `idle_timeout`。
  不跟随 3xx；非 2xx 响应按断线处理并 warn（状态码与去 query 的 URL，不记响应体）。
- 读循环：`body_io` 逐行喂 `SseParser`；每条事件先按 `events` 过滤，再 `dedup`，再 `deliver`；`deliver` 返回 `:capacity_exceeded`
  即主动断开（§5.4）。
- 断线：`ensure` 关闭 IO；`retry:` 采纳并夹在 `[reconnect.initial, reconnect.max]`；退避 `{current*2, max}.min` 加 `[0, current)` 随机抖动；
  收到首字节后退避重置为 `initial`。
- 空闲：`idle_timeout` 内无任何字节（注释心跳也算活跃）即判死，按断线处理。
- 停止与代次：`stop` 置停止标志并关闭当前 IO；每次建连前经 `generation` 取新代次并 `attach`，旧代次的残留帧与回调一律丢弃
  （仿钉钉 `RunGeneration`）。健康三态 `offline` / `connecting` / `online`。

### 5.3 事件标识、续传与去重

- `event_id = sse:<wf_id>:<gen>:<seq>`，`seq` 为该连接内单调序号；不嵌 URL（与 webhook `source` 禁冒号同因）。run id 形如
  `run:<wf_id>:sse:<wf_id>:<gen>:<seq>`。`gen` 由 `trigger_cursors.generation` 持久化，重启后续增，不与停机前的 `event_id` 撞车。
- 服务端 `id:` 写入 `trigger_cursors`（`id = 'sse:<wf_id>'`、`kind = 'last_event_id'`）；重连带 `Last-Event-ID`。
  服务端重放同 `id:` 的事件经 `dedup` 丢弃，不产生第二个 run。
- 交付语义：有 `id:` 且 `resume: true` 时至少一次 + 去重；无 `id:` 时断线窗口内的事件至多一次（丢失段 warn 计数）。不承诺恰好一次。

### 5.4 上限与背压

- `deliver` 返回 `:capacity_exceeded`（admission 容量满，缺省 32 批 / 256 KiB）时：订阅器主动断开当前连接，退避后带 `Last-Event-ID` 重连，
  让服务端重放未消费段；服务端无 `id:` 时这段事件丢失并 warn 计数。不选择阻塞读（TCP 反压会殃及共享流上的其他订阅者），
  也不选择丢最新（无人可见的至多一次）。
- 单事件上限见 §5.1；全局并发订阅数上限 16（§6.5）。

## 6. 投递接线、游标表、凭据与对账重载（WP3）

### 6.1 `trigger_cursors` 表

版本化迁移新增：`id TEXT PRIMARY KEY`、`kind TEXT NOT NULL`、`cursor TEXT`、`generation INTEGER NOT NULL DEFAULT 0`、`updated_at TEXT NOT NULL`。
新文件 `src/platform/store/trigger_cursor_store.cr` 提供 `upsert / get / delete`，经 `Store` 暴露。该表与 #1313 共用（本案先建，列名以此为准）。

### 6.2 会话键与三处闭集

- `src/orchestration/run_session.cr` 新增 `RunSession.triggers(workflow, config, type)`：五段键 `agent:<owner>:triggers:<type>:<wf_id>`，
  owner 走既有 `agent_id(workflow, config)`，solo 经 `lock_owner` 锁到唯一 agent。
- `UNATTENDED_TRIGGERS` 加 `sse`；`internal_session?` 增 `TRIGGER_SESSION_KEY = /\Aagent:[^:]+:triggers:[a-z]+:[^:]+\z/`，
  使 M11.7 run 终态封口对新键形适用。
- `RESERVED_SOURCES` 加 `sse`；`INTERNAL_ACCOUNTS` 加 `triggers`（`kind_for` 按 hooks 同口径落 `user`，`source_parts` 为 nil；不新增 `sessions.kind`）。

### 6.3 `run_batch_job` triggers 分支、payload 信封与 memo 旁路

- `run_batch_job` 增 `elsif session_key.split(":")[2]? == "triggers"`，交新文件 `src/platform/cli/gateway_triggers.cr` 的
  `run_trigger_source_batch`：按第 4 段类型分派，v1 只实现 `sse`；未知类型 fail-closed（记 error，批次内全部 `finish_intent failed`）。
- 逐事件：`record_intent` → `engine.start(workflow, event_id, ctx_session: session_key)` → `finish_intent`；显式 `workflow.batch` 时合成一 run，
  批次收口交给 `scheduling.batch_done`，不复制 `run_hooks_batch` 占 Pool worker 轮询的分支。
- payload 信封：`payload: envelope` 时为 JSON `{"event": "<event: 名或空>", "id": "<服务端 id 或空>", "data": "<拼接后的 data>"}`；
  `payload: data` 时仅 `data` 原文。`InputEnvelope.new(event_id, session_key, "sse", "subscribe", 0, received_at, nil, payload, policy_snapshot)`。
- 触发正文旁路：投递车道在 `engine.start` 前以 `memo_insert("trigger_payload:<event_id>", body)` 落 memo（已存在不覆盖）——
  sse 分支、webhook 逐事件路径（`run_hooks_batch` 缺省分支）、event 路径（`dispatch_event` 的 `InboundMessage` 分支，正文取 `event.content`）三处同口径，供 §7 消费。

### 6.4 凭据

新文件 `src/platform/keys/trigger_secret_store.cr`（仿 `HookSecretStore`：`CHANNEL = "triggers/sse"`、`FIELD = "token"`，
`get / current / exists? / set / delete`）；新文件 `src/platform/cli/trigger_token_command.cr`（仿 `mcp_token_command.cr`）：
`sebas triggers token set|delete|status sse/<wf_id>/token`，stdin 读入、不回显明文；在 `src/platform/cli/cli.cr` 注册子命令。
`auth.type: bearer` 而 vault 无 token：不建连、warn、健康 `offline`，不回退匿名。

### 6.5 对账重载与资源上限

`TriggerManager#load_from_registry` 增 `when "sse"`：按 §4.4 指纹对账——新增 / 指纹变化即 `stop` 旧订阅并按新指纹建 `SseSubscriber`；
消失 / 停用即 `stop` 并删游标。`WorkflowReloader.reload` 已调 `triggers.reload!`，写命令与手改文件自动覆盖。
全局并发订阅数上限 16，超出装载期拒绝并定位 workflow。

### 6.6 脱敏

订阅器与对账日志只记去 query 的 URL（scheme / host / path）、workflow id、`gen`、状态码与计数；不记 query、`Authorization`、事件正文。

## 7. `agent.turn` 可选 `input` 键与触发正文 memo 读取（WP4）

### 7.1 键校验

`validate_actions` 对 `agent.turn` 的 `args` 键闭集由 `{prompt}` 扩为 `{prompt, input}`。`input` 可选，存在时须为非空字符串、
UTF-8 `bytesize <= 12288`、且包含字面量 `${trigger.content}`（v1 只认这一个占位，其它 `${...}` 拒绝）；与 `prompt` 同在时
`prompt.bytesize + input.bytesize <= 16384`。错误前缀沿用 `workflow.<id>.actions[<action_id>]`。

### 7.2 memo 读取与包裹

`Engine#execute_phases` 的 `agent.turn` 分支在组 `AgentTurnRequest.prompt` 时，若 action 声明 `input`：以本次 `idempotency_scope`
（trigger_event_id）读 `memo_get("trigger_payload:<event_id>")`；取到则把 `input` 模板中的 `${trigger.content}` 替换为正文后，
整段 `input` 以 `<untrusted_trigger_input>` / `</untrusted_trigger_input>` 包裹，接在 `prompt` 之后（中间空一行）。
显式 `workflow.batch` 下只读本 run `trigger_event_id`（首个事件）对应的 memo。`AgentTurnRequest` 与 runner 签名不变。

### 7.3 截断与 fail-closed

- 替换后的 `input` 超过 12288 字节时，把 `${trigger.content}` 替换得到的正文截到余量并在包裹内末尾标注 `[truncated]`；
  保证 `prompt` + 包裹后的 `input` 总字节 ≤ 16384。
- 取不到 memo（无正文的触发类型、memo 过期）→ `code = "trigger_payload_missing"`、`category = Permanent`，走既有 `action_failed`，
  run `failed`，不调 provider，不静默送空正文。
- 不带 `input` 的 workflow：解析、校验、执行路径、memo 与封口与 M13.2 契约逐字节一致。

### 7.4 与 M13.2 契约的关系

本节是对 [workflow-agent-turn.md](workflow-agent-turn.md) §2.2 非目标（Q5）与 §4.1 键闭集的扩展，由 #1314 裁决授权；
WP4 在同一 PR 回写该文档 §2.2 / §4.1 并追加修订记录行（小改走 PR）。`user` transcript 标记、判重、终答 memo、重放与取消收口全部沿用 M13.2 WP2。

## 8. 契约回写与文档（WP5）

WP5 在验收通过后统一回写：

- `docs/design/spec/07-orchestration.md`：§7.1 触发源清单加 SSE 订阅；§7.6 `trigger` 行加 `sse`（子段键闭集、缺省、护栏、`event_id` 形状、会话键）与示例 YAML；
  `agent.turn` 补 `input` 键与不可信包裹口径。
- `docs/design/spec/06-session-memory.md`：M11.7 适用判定补 `agent:<owner>:triggers:<type>:<wf_id>` 键形。
- `docs/design/spec/13-module-layout.md`：登记 `sse_parser.cr` / `sse_subscriber.cr` / `gateway_triggers.cr` / `trigger_cursor_store.cr` /
  `trigger_secret_store.cr` / `trigger_token_command.cr` / `trigger_sse.cr`。
- `docs/design/spec/09-admin-protocol.md`：注明 `workflows.list` 对 sse `source` 的 query 脱敏；`docs/skills/sebas-cli/SKILL.md` 补 `sebas triggers token` 用法。
- `docs/design/spec/14-roadmap.md` 与 `CHANGELOG.md` `[Unreleased]` 按 PR 回写；证据归 `docs/design/review/m13-gate.md` 的 M13.5 段
  （若该文件尚未由 M13 主期建立，按 `m12-gate.md` 体例新建）。
- Proposal #1313 留一条共用件口径回链评论（表名、列名、会话键族、WP4 归属），不改其状态。

## 9. 验收口径

全部用临时端口、进程内 `HTTP::Server` 假 SSE 源、脚本化 Provider 与假渠道适配器确定性测试，不依赖外部网络。
覆盖分工：WP1 → E1–E4；WP2 → E5–E9；WP3 → E10–E13；WP4 → E14–E15；WP5 → E16 并独立复核 E1–E15。

- **E1（合法解析）**：含 `type: sse` + https `source` + 合法 `sse` 子段的 workflow 通过 `Parser` + `Validator`；`TriggerSse` 字段逐一等于声明值，缺省值表成立。
- **E2（反例拒绝）**：非 URL / 非 http(s) / 相对 `source`、含 userinfo 或 fragment、未知 `sse` 键、越界 `reconnect` / `idle_timeout` / `max_event_bytes`、
  `auth.type` 非闭集、`events` 非字符串数组、`headers` 含 `Authorization`、私网 / 回环目标未声明 `allow_private`、远程明文未声明 `allow_insecure_http`、
  非 sse 触发器声明 `sse` 段——均在装载期拒绝并定位 `workflow.<id>.trigger.sse.<field>`；写命令与热重载同口径。
- **E3（脱敏）**：`workflows.list` 载荷 `trigger.source` 去掉 query 与 fragment，其他触发器不变；`workflows.get` 源文原样；日志不含 query 与 `Authorization`。
- **E4（冒号口径）**：含端口 / 协议冒号的 sse `source` 不被 `WorkflowDirectory.classify` 冒号规则拒绝；webhook 规则不变。
- **E5（解析器）**：三种行尾、多行 `data:` 拼接、`event:` / `id:` / `retry:` 字段、注释行不派发、`id:` 含 NULL 忽略、空行派发、流结束残余不派发，纯函数 spec 逐条。
- **E6（有界与编码）**：单事件超 `max_event_bytes` 整条丢弃 + 计数 + warn，后续事件继续；非 UTF-8 替换 U+FFFD；含 NUL 的 `data` 跳过并计数。
- **E7（建连与读取）**：假源断言请求头含 `Accept: text/event-stream`、`Cache-Control: no-cache`、有游标时 `Last-Event-ID`、bearer 时 `Authorization`、
  静态 `headers`；事件按序产出；非 2xx 按断线处理。
- **E8（断线、退避与续传）**：服务端关闭连接后按 `reconnect.initial` 起指数退避（夹到 `max`，带抖动）重连；`retry:` 采纳并夹在 `[initial, max]`；
  重连带 `Last-Event-ID`；重放同 `id:` 的事件不重复投递。
- **E9（空闲与停止）**：注释心跳不判死；`idle_timeout` 内无任何字节判死重连；`stop` 后读循环有限时间内退出且不再投递；旧代次帧丢弃；健康三态正确。
- **E10（游标表与会话键）**：迁移幂等；`RunSession.triggers` 派生 `agent:<owner>:triggers:sse:<wf_id>`（solo 锁 owner）；`UNATTENDED_TRIGGERS` 含 `sse`、
  `internal_session?` 认新键形；`kind_for` 落 `user` 且 `source_parts` 为 nil。
- **E11（投递链路）**：事件经 `scheduling.admit` 落 `session_inputs`（`source=sse`、`sender=subscribe`），`run_batch_job` 走 triggers 分支逐事件 `engine.start`，
  run id 形如 `run:<wf>:sse:<wf>:<gen>:<seq>`；同 `event_id` 重投不重跑；显式 `batch` 合成一 run；payload 信封与 `payload: data` 两形态正确；
  未知触发类型 fail-closed。
- **E12（凭据 CLI 与对账重载）**：`sebas triggers token set|delete|status` 写读删 vault 且不回显明文；新增 / 删除 / 停用 / 指纹变化的订阅即时建断连；
  超过 16 个订阅装载期拒绝；缺 token 不建连不回退匿名。
- **E13（背压）**：admission 容量满 → 断连、退避、带 `Last-Event-ID` 重连；服务端有 `id:` 时事件不丢不重；无 `id:` 时丢失段 warn 计数。
- **E14（`input` 键校验与 memo 旁路）**：`input` 合法 / 非法矩阵在 Validator 定位到 action；sse / webhook / event 三路在 `engine.start` 前写入
  `trigger_payload:<event_id>` memo（first-write-wins）。
- **E15（包裹、截断与 fail-closed）**：`user` transcript 的 prompt 含 `<untrusted_trigger_input>` 包裹正文；替换后超 12288 字节截断并标注 `[truncated]`，
  `prompt` + `input` ≤ 16384；缺 memo 时 run `failed`、code `trigger_payload_missing`、不调 provider；不带 `input` 的对照组与 M13.2 E1–E16 全部保持通过。
- **E16（端到端与门禁）**：真实 `WorkflowDirectory` 装载 → `TriggerManager` 建连假源 → 事件经 admission → triggers 分支 → `engine.start` → `agent.turn` 带 `input`
  → `user` transcript 含包裹正文 → 终态封口非 `empty_segment` → `report.on: [done]` 时假渠道收到 `${run.reply}`；故障注入覆盖 E8 / E9 / E13 场景；
  对照组（不含 sse 触发器的 cron / webhook / 纯工具 workflow）行为零变化；`check_docs.rb` FAIL=0、verify docs/anchors 通过、标准四条通过。

## 10. 工作包切片（M13.5）

| 卡 | 编号 | 类型 | order | 估时 | 直接原生 `blocked_by` |
|---|---|---|---|---|---|
| 期子卡 | #1323 | `kind:tracking`（Task） | `[13, 5, 0]` | 不计 | 无（父挂 Proposal #1314） |
| M13.5-WP1 | #1324 | `work_package`（Feature） | `[13, 5, 1]` | 1–1.5 pd | #1274（跨期文件冲突前置，同改 `dsl.cr`） |
| M13.5-WP2 | #1325 | `work_package`（Feature） | `[13, 5, 2]` | 2–3 pd | #1324 |
| M13.5-WP3 | #1326 | `work_package`（Feature） | `[13, 5, 3]` | 1.5–2 pd | #1324、#1325、#1274、#1276（后两条跨期文件冲突前置） |
| M13.5-WP4 | #1327 | `work_package`（Feature） | `[13, 5, 4]` | 1–1.5 pd | #1324、#1274、#1275、#1276（语义前置：`agent.turn` 本体） |
| M13.5-WP5 | #1328 | `work_package`（Feature） | `[13, 5, 5]` | 1–1.5 pd | #1324、#1325、#1326、#1327 |

合计 5 个实现工作包，6.5–9.5 pd。全部挂 milestone `M13 · v0.11.0 主程序自动更新与受控重启`（milestone #12，order 13 / track main）；
期子卡 #1323 为 Proposal #1314 的 sub-issue，五张 WP 为 #1323 的 sub-issues；原生 `blocked_by` 与卡面「依赖」双向一致。
WP3 与 WP4 scope 不相交可并行；两者都依赖 M13.2 的 #1274，WP4 另依赖 #1275 / #1276（语义前置），WP3 另依赖 #1276（同改 Gateway 接线文件）。
M13.5 整体排在 M13.1–M13.4 之后，不构成排期倒挂。

## 11. 风险与未验证

- **未实测声明**：本契约为定稿与排期产物，未实现任何 `src/` 代码；标准库 `HTTP::Client` 对长连接 SSE 在三平台的 chunked 读取行为、
  `read_timeout` 对逐行读的作用粒度、代理后的半开连接表现、Windows 下的拨号地址复检均为基于源码控制流的推演，须由 WP2 / WP5 的 spec 实测证实。
- **交付语义依赖服务端**：无 `id:` 的 SSE 源在断线窗口内会丢事件，只能计数告警；容量满断连背压同样依赖服务端支持 `Last-Event-ID` 重放。
- **提示注入**：事件正文是不可信输入；`<untrusted_trigger_input>` 包裹 + `tools.allow` 衰减 + 无人值守审批默认 deny 是三道防线，
  但 v1 不承诺模型一定不被注入；`events` 过滤可在源头收窄进入 Agent 的内容。
- **SSRF 口径的两面**：默认拒私网会让内网 SSE 源必须显式 `allow_private: true`；这与 MCP 口径一致，但比很多内网用法多一步声明。
- **`input` 截断**：事件正文可到 64 KiB 而 `input` 上限 12288 字节，超限部分被截断并标注；需要全文的场景应把正文落 `memory.save` 或走插件，而不是放宽上限。
- **并发合计重算**：若其他入排 PR 同时改 `development-plan.md` 或 `wbs/README.md` 总计行，合并前须基于最新 `origin/main` 合并重算总计与包数。
