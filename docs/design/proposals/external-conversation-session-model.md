# 全渠道外部对话会话模型与 Agent 会话视图：对话目标隔离、来源元数据与前端展示（Proposal）

> 状态：**accepted**（2026-12-19 定稿）；实现进度：WP1–WP5 已合入（#927/#928/#929/#930/#931），WP6 文档回写（#932），WP7 独立验收待做；期子卡 #926。
> Tracking：[Proposal #923](https://github.com/ShiningRay/sebas/issues/923)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/923#issuecomment-7867959418)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/923#issuecomment-7866592000)。
> 关联：[#234](https://github.com/ShiningRay/sebas/issues/234) Lark 生产接线、
> [#403](https://github.com/ShiningRay/sebas/issues/403) 会话生命周期与只读界面、
> [#650](https://github.com/ShiningRay/sebas/issues/650) Web Agent 管理台、
> [#160](https://github.com/ShiningRay/sebas/issues/160) 话题段；
> [PR #924](https://github.com/ShiningRay/sebas/pull/924) 消息来源元数据（2026-12-19 合入 main `bfb5f8b`，作 WP1 收口基线）；
> [spec/05](../spec/05-multi-account.md) §5.6、[spec/06](../spec/06-session-memory.md) §6.1、
> [spec/09](../spec/09-admin-protocol.md) §9.2、[proposal-lifecycle.md](../process/proposal-lifecycle.md)、
> [M11 WBS](../plan/wbs/m11-external-conversations.md)。
> 本文职责：定义「外部对话」的身份模型（对话目标、发送者、线程）、各渠道入站规范化规则、
> 群聊独占的 Binding 语义、管理面来源投影与面板只读展示。
> 话题/线程回复语义、跨渠道身份关联、显式会话交接、按可见性作用域的记忆不在本文。
> 修订记录：2026-12-19 定稿并排入 M11（v0.9.0；Q1–Q5 取研判建议项，§7 落卡号，§8 转裁决记录）。2026-12-24 M11-WP6 #932 实现回写：补 Telegram `channel`→group、Weixin/QQBot/DingTalk 规范化口径；平台名称查询已接入范围（Lark / Slack / Telegram，未真机联调）；面板落地与 sebas-web 待跟进；spec/05 编号避让为 §5.11；§5/§6/§10 补实现状态；不改已裁决行为。

## 1. 背景

#923 指出：Sebas 已有五段会话键 `agent:<agent_id>:<account_id>:<channel_type>:<peer>`，
但「外部聊天工具中的一个对话」从未被稳定建模。Lark 接入把**发送者**当成**对话目标**：
同一用户进两个群落入同一 Session，同群多个发送者各成 Session，回复发到发送者私聊而不是原群。
管理面只给原始 `session_key`，面板无法按「飞书·工作 / 项目群 / 张三私聊」浏览，
群聊转录显示不了「谁说的」。共同缺口在 Bus：`InboundMessage` 没有统一的对话类型、
对话 ID、发送者与线程字段。

2026-12-19 Maintainer 指令「通过，排M11」，版本目标 v0.9.0 同日确认。本契约据此定稿。

## 2. 现状与差距（2026-12-19 main `4ae3110` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| 入站事件只有 `channel_type` / `account_id` / `peer` / `content` 与 `message_id` / `team_id` / `ts` | `src/platform/bus/bus.cr`（`InboundMessage`） | 无 `conversation_type` / `sender_id` / `thread_id` |
| 会话键唯一构造点；gateway 两处用 `message.peer` 拼键 | `src/agents/pool.cr`（`session_key`）、`src/platform/cli/gateway.cr`、`src/platform/cli/gateway_dispatch.cr` | peer 即发送者时，键随发送者而非对话 |
| Lark ws / callback 入站 `peer = sender.open_id`，未读 `message.chat_id` / `chat_type` | `src/channels/lark/ws_longconn.cr`、`src/channels/lark/callback.cr` | 群聊串会话、按发送者拆会话 |
| Lark 出站 `receive_id_type` 按 `oc_` / `ou_` / `on_` 前缀推导 | `src/channels/lark/outbound.cr` | 入站 peer 恒为 `ou_` 时回复必投私聊 |
| 路由纯函数按 `(channel, account, peer)` most-specific，`peer` 通配匹配任意目标 | `src/routing/binding.cr`（`Routing::Table.resolve`） | 群与私聊可落到同一 Agent |
| WeCom AIBot `peer = chatid \|\| userid`；App 回调 `peer = from` | `src/channels/wecom/aibot_longconn.cr`、`src/channels/wecom/app_callback.cr` | AIBot 已隔离但发送者不上 Bus；回调无会话标识时不显式标记 |
| Telegram 只取 `chat.id` / `message_id` / 正文 | `src/channels/telegram/bot_api.cr`（`Update`、`parse_update`） | 无 `chat.type`、发送者、`message_thread_id` |
| Slack `user` 落 `slack_events` 但不进 Bus；`thread_ts` 未读 | `src/channels/slack/socket_mode.cr`、`src/platform/store/slack_store.cr` | 转录无作者；线程无法表达 |
| Email `peer = mail.from`；TUI 本地 peer | `src/channels/email/adapter.cr`、`src/platform/cli/tui_bindings.cr` | 非 IM / 本地，语义不与 IM 混用即可 |
| `sessions.list.entries[]` 只有 `session_key` / `agent_id` / `kind` / `status` / `last_active_at` / `archived_path` | `src/admin/service/sessions.cr`（`entry_json`） | 无结构化来源；前端只能拆键 |
| `sessions` 表无对话维度；`transcripts` 行只有 `role` / `content` / `created_at` | `src/platform/store/store.cr`、`src/sessions/lifecycle/lifecycle.cr` | 会话级类型与行级发送者无落点 |
| 面板 Sessions 三分区直接渲染原始键，转录只打印 `content`；非 tui 会话 composer 禁用 | `src/admin/web/static/app.js` | 无分组、无标题、无发送者；只读已成立 |
| 全仓无 SubChannel 概念 | 检索零命中 | 与提案一致，不引入 |
| #924（已合入 `bfb5f8b`）：`InboundMessage.source`（`chat_type` / `sender` / `subject`）、`transcripts.source` v20、LLM 首行来源标记 | `src/platform/bus/message_source.cr`、`src/agents/transcript_messages.cr` | 字段名与提案不一致；未改会话键、未投影到 `sessions.list`；WP1 在其之上收口 |

## 3. 目标与非目标

目标：

- 一个 Agent 对应多个外部对话 Session；每个外部对话按账号、渠道、对话目标隔离。
- 所有 IM Channel 把平台消息规范化为统一 `ConversationTarget`；发送者只作消息作者元数据。
- 群会话只经显式 Binding 路由到独占 Agent（Q1）；群聊回复发回原对话。
- `sessions.list` 返回结构化来源，面板不拆 `session_key`；群聊转录可显示发送者。
- 外部渠道会话在 Web 保持只读。

非目标：

- 话题 / 线程级 Session 与线程回复（Q4）：`thread_id` 只随元数据携带，不进会话键。
- SubChannel、独立 Conversation 表、跨渠道身份关联（`open_id` / 邮箱 / Slack user ID 不互认）。
- 显式会话交接与 Binding 热换迁移（Q5）；历史错误会话的自动回拆或迁移工具（Q2）。
- 按会话 / 可见性作用域的记忆设计；Email 线程隔离；TUI 改造。
- sebas-web 仓 React 面板的改造（另仓跟进，见 §4.7）。

## 4. 设计

### 4.1 ConversationTarget 值对象

渠道边界产出的值对象，入站解析、出站投递与管理面投影共用；不是持久实体，不建表。

| 字段 | 类型 | 含义 |
|---|---|---|
| `channel_type` | String | 沿用现有渠道类型（`lark` / `wecom` / `telegram` / `slack` …） |
| `account_id` | String | 来源账号 |
| `conversation_type` | `p2p` / `group` / `local` / `unknown` | 对话形态 |
| `conversation_id` | String | 外部对话的稳定投递目标；入站 `peer` 即此值 |
| `thread_id` | String? | 平台话题 / 线程标识；首版只携带，不进会话键（Q4） |
| `sender_id` | String? | 消息作者；私聊通常等于 `conversation_id` |
| `message_id` | String? | 渠道侧消息定位 ID |

- 判定来源：`p2p` / `group` 取平台事件显式字段（§4.2）；`local` 为 TUI 固定值；
  `unknown` 为平台未给或无法判定。
- 平台不支持线程时 `thread_id` 显式为 `null`；任何渠道不得用发送者替代对话目标。
- 与 `InboundMessage` 的关系：`peer` 即 `conversation_id`；#924 引入的 `source` 上下文承载其余字段，
  字段名按本表统一——`chat_type` → `conversation_type`、`sender` → `sender_id`，`subject` 保留给 email。
  `transcripts.source` 落库 JSON 写新键名；#924 已合入，其写入的存量（旧键名）由 WP1 读路径兼容。

### 4.2 peer 语义与各渠道规范化

peer 是**外部对话的稳定投递目标**，不再默认是发送者。会话键形状不变：
`agent:<agent_id>:<account_id>:<channel_type>:<conversation_id>`。

| 渠道 | `conversation_id` | `conversation_type` 判定 | 变更 |
|---|---|---|---|
| Lark | p2p：`ou_<open_id>`；group：`oc_<chat_id>`（`message.chat_id`） | `message.chat_type`（`p2p` / `group`） | **群聊键改按 `chat_id`**；私聊键不变 |
| WeCom AIBot | group：`chatid`；p2p：`userid` | `chatid` 存在即 group | 键不变；`sender_id = from.userid` |
| WeCom App 回调 | 回调带会话标识则用之；否则 `from` | 有会话标识按形态；否则 `unknown` | 显式标记 `unknown`，不静默按发送者建群会话 |
| Telegram | `chat.id` | `chat.type`：`private` → p2p；`group` / `supergroup` / `channel` → group；其他 → unknown | 键不变；补 `sender_id`、`thread_id = message_thread_id` |
| Slack | `event.channel` | 频道 ID 前缀：`D` → p2p；`C` / `G` → group | 键不变；补 `sender_id = user`、`thread_id = thread_ts` |
| Email | `mail.from` | `p2p`（按发件人隔离） | 非 IM，键不变；线程隔离另案 |
| TUI | 本地 peer | `local` | 不变 |
| Weixin | `from_user_id` | 固定 `p2p` | 新渠道首版即非 sender-as-peer；键不变 |
| QQBot | 群聊 `group:<group_openid>`；私聊 `c2c:<user_openid>` | 群事件 → `group`，其余 → `p2p` | 新渠道首版即非 sender-as-peer；前缀避免群/私聊撞车 |
| DingTalk | 群聊 `group:<conversationId>`（仅 `isInAtList=true`）；单聊 `c2c:<senderStaffId>` | 群聊 → `group`，单聊 → `p2p` | 新渠道首版即规范化；群聊仅收 @ 机器人的消息 |

- 入站解析单点：每个适配器从平台事件同时解析对话信息与发送者，产出 `ConversationTarget`；
  Routing、Session 与出站只消费规范化结果。
- Binding 的 most-specific 规则不变（`src/routing/binding.cr` 的分值表不动），只增加对话形态维度（§4.4）。
- 新 Channel（含 M10.2 / M10.3 的 `weixin` / `qqbot` / `dingtalk`）从首版即实现本节，
  不得再复制 sender-as-peer。

### 4.3 出站投递目标

- 回复目标即来源对话：出站 `peer` 取会话键的 `conversation_id`，不取发送者。
- Lark `receive_id_type` 首版保留前缀推导：peer 已是对话目标，`oc_` ↔ `chat_id`、`ou_` ↔ `open_id`
  一一对应，推导不再误投；未识别前缀回退 `chat_id` 的兜底保留。适配器 `send(peer, content)` 接口不改。
- 群回复首版频道级发送（Q4）：不带线程锚点、不 @ 发送者；话题 / 线程回复另案。
- Telegram / Slack / WeCom 出站字段不变；`thread_id` 首版不进出站请求。

### 4.4 Binding 与群聊独占（Q1=A）

- 路由增加对话形态入参：`peer` 通配（`*`）的 Binding 只匹配 `p2p` / `local` / `unknown`；
  `group` 会话必须命中显式 `peer` Binding（`peer` = `conversation_id`）。
- 群绑定独占：同一 Agent 不能同时是「群会话显式 Binding」与「其他任一 Binding
  （任意渠道、任意账号、通配或私聊 peer）」的目标。校验落 `Config::Loader` 单一判据，
  装载、热更新与 `accounts` / `bindings` 写命令同路径；违反即配置装载失败（fail-loud），不静默降级。
- 落地口径（#928）：群形态以 `ConversationTarget.classify(channel, peer)` 的 `group` 为准；
  `p2p` / `local` / `unknown` 不触发独占。Loader 对同一 Agent 的显式群绑定与其他任何 Binding
  报出含双方下标与目标的冲突错误；显式群绑定之间也互斥。路由解析对 `group` 跳过通配 peer，
  仅命中显式 peer，未命中时不走通配，仍沿用无 Binding 路径。管理面写绑定补齐
  `weixin` / `qqbot` / `dingtalk` 账号索引，写命令与热更新同样经过上述 Loader 校验。
- 群会话无显式 Binding：沿用届时无 Binding 路径（前台接待或丢弃 + 审计），不新增路径。
- 需要同一人格兼服私聊与群聊：以模板实例化独立 Agent（M10.5）；本期不提供混用开关。

### 4.5 管理面来源投影

`sessions.list.entries[]` 增量增加 `source` 与 `last_message`，旧字段不变；IPC 与 HTTP 同形，
`Service::Sessions` 单点（`sessions.lifecycle` 形状不改）：

```json
{
  "session_key": "agent:ops:work:lark:oc_project_group",
  "source": {
    "channel_type": "lark",
    "account_id": "work",
    "account_name": "工作飞书",
    "conversation_type": "group",
    "conversation_id": "oc_project_group",
    "thread_id": null,
    "title": "项目群"
  },
  "last_message": { "preview": "文件已上传", "sender_id": "ou_alice", "at": "2026-12-19T10:00:00Z" }
}
```

- 来源三元组由五段键解析（扩展 `SessionKey` 既有模块）；非外部会话
  （`internal` / `hooks` / subagent / fork / collaboration）`source` 为 `null`。
- `conversation_type` 取值顺序：会话行持久化值（首次 `touch` 时取自入站 `ConversationTarget`）→
  渠道 peer 形态分类器（Lark `oc_` / `ou_`，Slack `D` / `C` / `G`，Telegram 负数 / 正数 chat id）→
  `unknown`。
- `title` 为平台名称（§4.6），未取到为 `null`，前端回退显示 `conversation_id`；
  `account_name` 取账号 `display_name`，未配置回退 `account_id`。
- `last_message` 取最近一条转录行的截断预览（≤120 字符）、发送者与时刻；无转录行为 `null`。
- `sessions.read.entries[]` 的行带来源时投影 `sender: {id, display_name}`；`display_name` 无缓存为 `null`。
- 缺失即 `null` 或 `unknown`，不把「未暴露」伪装成空值或私聊。

### 4.6 名称元数据与缓存（Q3=A）

- 三类名称：账号别名取账号配置可选 `display_name`（沿用 `agents.<id>.display_name` 纯展示字段先例：
  可省、`Loader` 校验、`accounts.list` 回执返回、写命令可改）；群名与用户显示名查平台元数据。
- 平台查询按渠道实现，凭据用账号自身凭据；接口、字段与所需权限实现期核对，未实测不得宣称可用。
- 缓存复用 memo 键值存储，键含渠道 / 账号 / 对话或用户 ID，值含名称与取回时刻；TTL 缺省 24 小时。
  不新建表。
- 刷新异步：读到未缓存或过期条目时后台刷新，不阻塞读请求，同键并发合并；查询失败按 10 分钟退避，
  期间直接回退 ID。
- 显示名只用于管理面展示，不进 LLM 消息（LLM 来源标记仍只用 ID）；凭据不进缓存、回执与日志。
- **实现回写（M11-WP4 #930）**：已接入 Lark（群信息 / 通讯录用户）、Slack（`conversations.info` / `users.info`）、Telegram（`getChat`）三个渠道的名称查询，按官方接口文档实现、**未真机联调**，所需权限以平台应用配置为准；其余渠道与查询失败回退 ID，不宣称可用。缓存键 `name:v1:<channel>:<account>:<kind>:<id>`（值仅 `{name, fetched_at}`），失败退避标记 `name-fail:v1:...`，均复用 `memos` 表。

### 4.7 面板展示与只读边界

- 主仓零构建面板（`src/admin/web/static/`）Sessions 面在既有三分区之外提供分组视图：
  Agent → 账号 → 渠道 → 私聊 / 群聊。行内显示标题（回退 `conversation_id`）、最后消息摘要、
  最后活跃时间与状态；原始会话键放行内详情。
- 群聊转录行前缀发送者显示名（回退 `sender_id`）；Agent 消息保留 Agent 身份。
- 外部会话行显示来源提示（如「来自 飞书·工作，Web 只读，请前往原渠道回复」）。
- 只读：非 tui 会话 composer 禁用与对话提交面（M9.1-WP5）不变；Web 不代发任何平台消息。
- 全局 Sessions 三分区保留为运维、搜索与归档入口。TUI 本期不改。
- React 面板在 sebas-web 独立仓（#853），不在本期；`source` 契约落地后由该仓跟进。
- **实现回写（M11-WP5 #931）**：主仓零构建面板已按本节实现分组视图、来源只读提示、群聊发送者前缀与只读边界；`sebas-web` 仓 @ `562a309` 仍按旧字段消费（`source` / `last_message` / `sender` 未声明或读取，增量字段被忽略且兼容），分组视图 / 来源提示 / 发送者前缀待该仓单独跟进；只读核对记录见 [review/m11-wp5-sebas-web-consumption.md](../review/m11-wp5-sebas-web-consumption.md)。

### 4.8 记忆与隐私边界

- Transcript、话题段、调度队列继续按 Session 隔离。
- Agent 人格与长期记忆是 Agent 级：同一 Agent 的多个私聊默认共享长期记忆（现状）。
- 群会话 Agent 独占（§4.4），群聊转录的巩固只作用于该 Agent；在可见性作用域记忆定稿前，
  不存在「同一 Agent 同时服务私聊与群聊」的合法配置。
- 群成员不得经群会话间接读到私聊记忆——由独占规则在配置层保证，不依赖提示词。

### 4.9 兼容与迁移

- 键兼容：Lark 私聊 `ou_` 键、Telegram `chat.id`、Slack channel、WeCom AIBot `chatid` / `userid`
  键全部不变，无数据迁移。
- 历史会话（Q2=A）：升级前按发送者键落库的 Lark 群消息留在原会话，不合并、不迁移、
  不提供自动修复；这些行无对话目标事实，投影为 `unknown`。升级后同一群以 `oc_<chat_id>` 开新会话。
- WeCom App 回调无会话标识：键维持 `from`，形态 `unknown`。
- Binding 行为变更：通配不再匹配群会话。存量配置若依赖通配 Binding 服务群聊，升级后群消息按无 Binding
  处理；release notes 明示，迁移指引为每个群补显式 Binding 并指向独立 Agent。
- **迁移指引（M11-WP6 #932）**：为存量群补显式 `peer` Binding（`peer` = `conversation_id`，如 Lark `oc_<chat_id>`），并指向一个独立 Agent（该 Agent 不得同时有群显式 Binding 与其他任何 Binding）；通配 Binding 不再匹配 `group`。详见 `CHANGELOG.md` `[Unreleased]` 条目。
- Binding 热换与人工交接（Q5=A）：不自动迁移 Session；新 Agent 以新键形成新 Session
  （现状即如此，补 spec 锁定）。
- API：`entries[]` 只增字段；旧客户端忽略 `source` / `last_message` 即可。

### 4.10 新 Channel 接入检查表

每个 IM Channel 接入或改动入站时逐项对照，未实现不得按已支持会话形态宣传：

1. 对话目标：`conversation_id` 取平台对话标识而非发送者，`conversation_type` 判定来源写明。
2. 发送者：`sender_id` 独立携带，私聊可与 `conversation_id` 相同。
3. 线程：`thread_id` 有则带、无则 `null`，不猜测。
4. 出站目标：回复回来源对话，投递字段选择规则写明。
5. 标题元数据：群名 / 显示名查询接口与权限，取不到回退 ID。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）；**2026-12-24 M11-WP6 #932 已回写以下各节**：

| 位置 | 变更 |
|---|---|
| `spec/05-multi-account.md` | 新增 §5.11「外部对话目标与接入检查表」：值对象、各渠道规范化表、检查表五项（原计划 §5.10，因 M10.2-WP8 已占用而顺延，内容不变） |
| `spec/06-session-memory.md` §6.1 | 会话键 peer 语义改述为对话目标；历史会话口径 |
| `spec/09-admin-protocol.md` §9.2 | `sessions.list` 的 `source` / `last_message` 与 `sessions.read` 的 `sender` |
| `spec/03-core-concepts.md` §3.2 | 路由规则补对话形态维度与群绑定独占 |
| `CHANGELOG.md` | `[Unreleased]` 条目，含 Binding 行为变更与迁移指引 |

## 6. 验收口径

> 实现状态（2026-12-24）：WP1–WP5 已合入（#927/#928/#929/#930/#931）；WP6 为本文档回写（#932）；WP7 独立验收待做。以下 E1–E17 是验收口径，不因文档回写而宣称已由 WP7 通过；未实测项见 §10。

每条可在隔离实例复现（本地 HTTP 桩 / 假平台事件），HTTP 与 IPC 用同一服务层断言：

- E1 届时 main 上全部 IM Channel 输出统一 `ConversationTarget`（对话类型、对话 ID、发送者、可选线程）；
  不支持线程的平台 `thread_id: null`。
- E2 同一发送者出现在两个 Lark 群 → 两个 Session（键尾分别为 `oc_A` / `oc_B`）。
- E3 同一 Lark 群内两个发送者 → 共用一个 Session，转录各行带各自 `sender_id`。
- E4 同一 Telegram chat 内多个发送者共用一个 Session；不同 chat 隔离。
- E5 同一 Slack channel 内多个发送者共用一个 Session；`thread_ts` 随元数据携带且不进键。
- E6 WeCom AIBot 群聊按 `chatid` 共用 Session、私聊按用户隔离；App 回调无会话标识时
  `conversation_type: unknown`。
- E7 同一 `conversation_id` 在两个账号下仍是两个 Session。
- E8 Lark 群聊回复发回原群：`receive_id_type=chat_id`、`receive_id=oc_…`，不投发送者私聊。
- E9 存量 Lark 私聊键、Telegram / Slack / WeCom AIBot 键不变；升级前后同一私聊会话延续同一键。
- E10 群绑定独占：通配 Binding 不匹配 `group`；同一 Agent 混绑群与私聊 → 装载失败；
  经 `accounts` / `bindings` 写命令与热更新同样被拒。
- E11 `sessions.list.entries[].source` IPC 与 HTTP 同形，前端无需拆 `session_key`；
  非外部会话 `source: null`。
- E12 群聊转录可显示发送者：`sessions.read` 行带 `sender`，显示名缺失回退 ID。
- E13 名称缓存：命中给名称；未命中或过期回退 ID；查询失败不阻塞读请求；凭据不进缓存与回执。
- E14 Web 查看外部渠道会话保持只读：composer 禁用，对话提交面不扩大。
- E15 历史会话：升级前的 Lark 群消息留在原会话、投影 `unknown`、无自动合并。
- E16 不新增 SubChannel 配置项或适配器注册维度。
- E17 接入检查表五项落 `spec/05`，现有渠道逐项对照有结论。
- 对照组：私聊路由与会话键不回归；email / TUI 不回归；`sessions.lifecycle` 形状不变；
  旧客户端读 `entries[]` 不破。

## 7. 工作包切片（M11）

2026-12-19 排入新建 milestone M11 · v0.9.0，期子卡 #926；
WBS 见 [m11-external-conversations.md](../plan/wbs/m11-external-conversations.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 入站规范化与 Lark 会话键：值对象、全适配器输出目标、peer 形态分类器 | 1.5–2.5 pd | #927 |
| WP2 | 群绑定独占与出站回复：路由形态维度、Loader 校验、回复回原群 | 1–2 pd | #928 |
| WP3 | 管理面来源投影：`sessions.list` `source` / `last_message`、`sessions.read` `sender`、会话级类型持久化 | 1.5–2.5 pd | #929 |
| WP4 | 名称元数据：账号 `display_name`、平台名称查询与 memo 缓存 | 1.5–2.5 pd | #930 |
| WP5 | 面板展示：分组视图、来源提示、群聊转录发送者；sebas-web 消费核对 | 1.5–2.5 pd | #931 |
| WP6 | 契约与文档回写：spec 03 / 05 / 06 / 09、接入检查表、迁移指引 | 1–1.5 pd | #932 |
| WP7 | 独立验收：E1–E17、对照组与 v0.9.0 门禁增补 | 1.5–2.5 pd | #933 |

合计 9.5–16 pd。WP1 → WP2；WP1 → WP3；WP1 → WP4；{WP3, WP4} → WP5；{WP2, WP3} → WP6；
{WP5, WP6} → WP7，GitHub 原生 `blocked_by`。挂 milestone 不代表可提前开工，仍由 active milestone
与开工三闸决定。

## 8. 裁决记录

2026-12-19 Maintainer 指令「通过，排M11」，判 accepted-design；版本目标 v0.9.0 同日经询问确认。
Q1–Q5 取研判建议项，五项未经 Maintainer 逐项指定，按整体通过取建议项。§4.4 的路由与校验口径、
§4.5 的字段形状、§4.6 的账号别名来源由 Scribe 按提案与研判展开，属建议项的落地细化而非新增裁决；
如需改动在裁决评论下追加说明，Scribe 据此修订。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 群聊长期记忆策略 | A：首版强制群聊绑定独立 Agent；作用域记忆另案 |
| Q2 | 历史错误会话 | A：标记 legacy/unknown，不自动回拆，不承诺历史修复 |
| Q3 | 名称来源与刷新 | A：平台元数据查询 + 本地缓存（TTL），取不到回退 ID |
| Q4 | 群回复与线程 | A：首版频道级发送；话题 / 线程另案 |
| Q5 | 热换后的 Session 归属 | A：不自动迁移，新 Agent 形成新 Session |

## 9. 风险与兼容性

- **Binding 行为变更**是本期最大兼容风险：通配不再匹配群会话，依赖通配服务群聊的存量配置需补显式
  Binding。release notes 与迁移指引随 WP6 交付；WP7 以「升级后群消息不被静默丢弃且审计可见」复核。
- 平台名称查询依赖应用权限：scope 不足时全部回退 ID，功能降级但不报错；
  真机未验证前文档不得宣称名称可取。
- WeCom App 回调是否投递群消息未经实测；契约只要求无会话标识时标记 `unknown`，
  不对其形态下结论。
- #924 已合入（`bfb5f8b`），与 WP1 同改 `src/platform/bus/` 与各适配器入站点：WP1 在其之上收口
  （对齐字段名、读兼容旧键名），不推倒重写；WP1 未合入前其余包不并行改同一批文件。
- `sessions.list` 回执增大（`source` / `last_message`）：`last_message` 只取一条截断预览，
  列表查询增加一次相关子查询；会话量受单实例规模约束。
- 与 M10.2 / M10.3 的新渠道同改 `src/channels/`：按 order 串行；新渠道落地后按 §4.10 补齐。

## 10. 未验证与来源

- 代码事实核实：2026-12-19，macOS arm64，origin/main `4ae3110`；源码阅读。#924 事实初取自 PR 分支
  `22c2ebe`，合入后按 main `bfb5f8b` 复核一致。
- 实现进度（2026-12-24）：WP1–WP5 已合入；WP6 文档回写本卡；WP7 独立验收待做。
- 未实测 / 未完成：平台名称查询仅 Lark / Slack / Telegram 实现且未真机联调，其余渠道回退 ID；Lark 群聊真机往返、WeCom App 回调群消息形态、Telegram 论坛话题事件、Lark 线程（`thread_id` 当前 null）未实测；sebas-web React 面板尚未消费 `source` / `last_message` / `sender` 与分组视图（只读核对见 [review/m11-wp5-sebas-web-consumption.md](../review/m11-wp5-sebas-web-consumption.md)）；WP7 按 §6 复跑 E1–E17。
- 源码依据：`src/platform/bus/bus.cr`、`src/agents/pool.cr`、`src/routing/binding.cr`、
  `src/platform/cli/gateway.cr`、`src/platform/cli/gateway_dispatch.cr`、
  `src/channels/{lark,wecom,telegram,slack,email}/`、`src/admin/service/sessions.cr`、
  `src/admin/http/server.cr`、`src/admin/ipc/admin_commands.cr`、`src/sessions/lifecycle/lifecycle.cr`、
  `src/platform/store/{store,session_query_store,slack_store}.cr`、`src/admin/web/static/app.js`。
