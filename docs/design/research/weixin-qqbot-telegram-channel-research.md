# 微信、QQ 与 Telegram 渠道调研：扫码绑定/创建、运行时协议与 Sebas 集成约束

- 调研日期：2026-12-18
- 方法：读取官方 npm 包源码、Telegram 官方页面引用与 SDK 类型、Hermes 实现及 Sebas 当前源码；
  未使用真实账号扫码，未建立真实长连接。Telegram 官方页面本轮连接超时。
- 证据分级：**包元数据/源码**、**官方文档**、**仓库源码**、**未实测** 分开标注。
- 结论：微信可做 iLink 扫码绑定与 HTTP 长轮询；QQ 可做官方 WebSocket 渠道，但扫码 connector 的
  `UNLICENSED` 许可与「只绑定已有 Bot」语义必须先裁决；Telegram 已正式支持 Managed Bots 扫码创建。

## 1. 微信官方插件核验

### 1.1 包与许可

- 包：`@tencent-weixin/openclaw-weixin@2.4.10`
- 许可：MIT；作者字段为 Tencent。
- 运行时要求：Node.js >= 22.13.0，peer 为 OpenClaw >= 2026.5.12。
- `ilink_appid`：`bot`。
- 结论：可作为协议与行为参考；Sebas 不引入 Node 运行时，按 MIT 许可独立实现 Crystal 适配器。

### 1.2 扫码绑定

官方插件 `src/auth/login-qr.ts`：

- `POST https://ilinkai.weixin.qq.com/ilink/bot/get_bot_qrcode?bot_type=3`
- body：`{ "local_token_list": [...] }`，最多取本地最新 10 个 token。
- 返回：`qrcode`（轮询令牌）与 `qrcode_img_content`（用户应扫描/打开的 URL）。
- `GET /ilink/bot/get_qrcode_status?qrcode=...`，可选 `verify_code`。
- 状态：`wait`、`scaned`、`confirmed`、`expired`、`scaned_but_redirect`、
  `need_verifycode`、`verify_code_blocked`、`binded_redirect`。
- `confirmed` 返回：`bot_token`、`ilink_bot_id`、`baseurl`、`ilink_user_id`。
- `scaned_but_redirect` 返回 `redirect_host`；插件切换为 `https://<redirect_host>`。
- 插件把 `binded_redirect` 视为「已连接过」；Sebas 必须在身份不唯一时失败，不能直接复用猜测账号。
- 二维码刷新上限 3 次；状态轮询客户端超时 35 秒；整体登录 TTL 5 分钟，等待默认 8 分钟。

安全差异：插件会打印二维码 URL 与部分调试信息；Sebas 只保留非秘密 URL，token/qrcode/user id 均脱敏。

### 1.3 运行时 API

官方插件 `src/api/api.ts` / `src/api/types.ts`：

- 业务基座：`https://ilinkai.weixin.qq.com`
- 媒体 CDN：`https://novac2c.cdn.weixin.qq.com/c2c`
- 通用头：`Content-Type: application/json`、`AuthorizationType: ilink_bot_token`、
  `Authorization: Bearer <bot_token>`、`X-WECHAT-UIN`（随机 uint32 的十进制 base64）、
  `iLink-App-Id`、`iLink-App-ClientVersion`。
- 接收：`POST /ilink/bot/getupdates`，body 带 `get_updates_buf` 与 `base_info`。
- 发送：`POST /ilink/bot/sendmessage`，body 为 `{msg: {...}, base_info: {...}}`。
- 其他端点：`getconfig`、`sendtyping`、`getuploadurl`、`msg/notifystart`、`msg/notifystop`。

消息类型常量：

| 值 | 含义 |
|---|---|
| `message_type=1` | 用户消息 |
| `message_type=2` | Bot 自发消息，接收侧应跳过 |
| `message_state=2` | FINISH |
| `item type=1` | 文本 |
| `item type=2/3/4/5` | 图片/语音/文件/视频 |

`message_id`、`msg_id`、`svr_id` 在 wire 上是 uint64；官方插件用自定义 JSON 扫描把它们保留为字符串。
Sebas 必须同样避免精度丢失。

### 1.4 游标与回复上下文

- `getupdates` 返回新 `get_updates_buf` 与可选 `longpolling_timeout_ms`；buf 是不透明完整上下文，
  不是单调 offset。
- 每条入站消息带 `context_token`；直接回复必须回显该消息的 token，不能取同用户最新 token。
- 官方插件把 context token 按 `(account, user)` 保存在内存与磁盘 JSON，未加密。
- 同一用户连续两条消息时，Sebas 不应把 token 放进 `InboundMessage` JSON；应由 adapter 通过
  event_id 从加密 inbox 取回 token/run_id，避免 Bus/session_inputs 落明文。
- Sebas 现有 vault 可保护长期凭据；context token 也属授权上下文，拟加密持久化并设 TTL。
- 官方 monitor 先保存 cursor 再逐条处理，存在崩溃跳消息风险；Sebas 应同事务写 cursor、全部
  inbox 行与 context token，再发布 Bus。
- `ret=-14` / `errcode=-14` 表示 session timeout；没有独立 refresh token，需要重新扫码。
  冷却结束应转 `reauthorization_required`，不能自动恢复。
- 普通微信群通常不是该 Bot 的交付面；官方插件把入站统一为 direct。Sebas 首版只承诺单聊。

### 1.5 未实测

- 真实扫码、`need_verifycode`、redirect 主机、`binded_redirect`、session timeout。
- `baseurl` 是否可能出现非 `weixin.qq.com` 主机，以及 CDN 的实际权限范围。
- context token 的准确 TTL、失效后的主动消息能力。

## 2. QQ 官方文档与 SDK 核验

### 2.1 创建与绑定语义

官方 [QQ Agent 接入](https://bot.q.qq.com/wiki/agent-qqbot/)：

- 登录 QQ 开放平台并创建机器人；快速登录创建服务在网页/手机 QQ 完成。
- 安装 Agent 插件后，用手机 QQ 扫码**连接已有机器人**，或手工填 AppID/AppSecret。
- 第三方 Agent 扫码 SDK 在控制台展示二维码，扫码后返回机器人 AppID 与 AppSecret。
- 默认扫码页显示「第三方机器人」；展示平台品牌或商务合作需联系 QQ 团队。

结论：QQ 扫码不是「在 Sebas 内新建机器人」。产品文案必须区分创建与绑定。

### 2.2 扫码 connector

- 包：`@tencent-connect/qqbot-connector@1.2.0`
- 许可：`UNLICENSED`；Node.js >= 18.0.0。
- 官方文档明确提供 `qrConnect` / `startQrConnect`，但未授予 Sebas 再分发该包的权利。

源码 `dist/esm/qqbot-session.js` / `qr-connect.js`：

1. `POST https://q.qq.com/lite/create_bind_task`，body 为随机 32 字节 base64 `key`。
2. 返回 `data.task_id`；二维码 URL：
   `https://q.qq.com/qqbot/openclaw/connect.html?task_id=<id>&source=<source>&_wv=2`。
3. `POST https://q.qq.com/lite/poll_bind_result`，body `{task_id}`。
4. 状态：`NONE=0`、`PENDING=1`、`COMPLETED=2`、`EXPIRED=3`。
5. `COMPLETED` 返回 `bot_appid`、`bot_encrypt_secret`、`user_openid`。
6. `bot_encrypt_secret` 以 `key` 为 AES-256-GCM key 解密；nonce 取密文前 12 字节，tag 取后 16 字节。
7. 过期后自动重新创建任务；当前成功结果数组长度固定为 1。

SDK 轮询间隔 2 秒，没有总时限与刷新上限；网络/轮询业务错误会被吞掉继续等待。Sebas 必须区分
瞬时与永久错误，并自行设定总时限，不能把 SDK 的无限刷新当作平台契约。

合规选项：

| 选项 | 优点 | 代价/风险 |
|---|---|---|
| A. Crystal 独立实现 | 保持单二进制；不复制 SDK 代码 | 需 Tencent/法务确认协议可使用；端点可能灰度 |
| B. Node sidecar | 直接使用官方 SDK | 增加运行时与分发面；`UNLICENSED` 仍可能禁止捆绑 |
| C. 手工凭据 + 创建指引 | 无 connector 分发风险 | 不满足 QQ 扫码绑定目标 |

建议 A，未获准前落地 C。不得把 connector 源码复制进 Crystal 仓库。

### 2.3 QQ 运行时 SDK

- 包：`@tencent-connect/qqbot-nodejs@1.1.0`
- 许可：MIT；Node.js >= 20。
- Token：官方文档列出 `POST https://api.bot.qq.com/app/getAppAccessToken`，SDK 1.1.0 实际默认
  `https://bots.qq.com/app/getAppAccessToken`；body `{appId, clientSecret}`。两端点差异需真机确认，
  未确认前不得自动跨主机回退。
- Gateway：SDK 用 `GET /gateway`，官方文档另列 `/gateway/bot`，返回 WSS URL。
- 鉴权头：`Authorization: QQBot <access_token>`。
- Intents：`GROUP_AND_C2C = 1 << 25`；guild/频道与 interaction 另有独立位。
- 事件：`C2C_MESSAGE_CREATE`、`GROUP_AT_MESSAGE_CREATE`、`GROUP_MESSAGE_CREATE`。
- OpCode：`0 Dispatch`、`1 Heartbeat`、`2 Identify`、`6 Resume`、`7 Reconnect`、
  `9 Invalid Session`、`10 Hello`、`11 Heartbeat ACK`。
- 出站路由：
  - C2C：`POST /v2/users/{openid}/messages`
  - 群聊：`POST /v2/groups/{group_openid}/messages`
- 纯文本：`msg_type=0`、`content`、`msg_seq`；回复可带 `msg_id`。
- `peer` 应编码为 `c2c:<openid>` / `group:<group_openid>`；被动回复需要把入站 `msg_id` 透传到
  adapter，当前 `ChannelAdapter#send` 尚无该上下文。
- 官方 SDK 默认 intents 包含 guild/interaction；Sebas 首版应只申请 GROUP_AND_C2C，遵循最小权限。
- `GROUP_MESSAGE_CREATE` 在 SDK 有映射，但官方 Intents 表未列；首版只处理 `GROUP_AT_MESSAGE_CREATE`。

### 2.4 QQ 未实测

- 真实 AppID/AppSecret 获取 token、Gateway Identify、C2C/群聊收发。
- 扫码 `source` 白名单、品牌展示、限流与反滥用策略。
- 群主授权、主动消息、全量群消息权限的实际生效范围。

## 3. Telegram Managed Bots 核验

### 3.1 官方能力

- Bot API 9.6（2026-04-03）引入 Managed Bots；当前 Bot API 10.5（2026-11-22）仍保留。
- manager bot 需在 @BotFather Mini App 开启 **Bot Management Mode**；`getMe` 返回
  `can_manage_bots=true`。
- 深链：`https://t.me/newbot/<manager_bot>/<suggested_username>?name=<suggested_name>`；
  用户可修改建议名与 username，确认后创建子 Bot。
- manager 收到 `Update.managed_bot`（`ManagedBotUpdated {user, bot}`）；调用
  `getManagedBotToken(user_id)` 返回子 Bot token 字符串。
- `replaceManagedBotToken(user_id)` 会使旧 token 失效并返回新 token。
- Bot API 10.0 起可用 `setManagedBotAccessSettings(user_id, is_access_restricted, added_user_ids)`
  限制子 Bot 仅 owner 与最多 10 个额外用户访问。
- `KeyboardButtonRequestManagedBot` 是聊天内替代入口，但返回同样没有 request id。
- Bot API 10.5 起也可用 `setMySettings(can_manage_bots=true)` 开启管理能力；`getMe` 返回
  `BotFullInfo`，`can_manage_bots` 位于其中。

官方页面：<https://core.telegram.org/bots/api-changelog>、<https://core.telegram.org/bots/features#managed-bots>、
<https://core.telegram.org/bots/api>。本轮直接连接超时；上述字段由官方引用摘录、telego/aiogram 类型与
Hermes 源码交叉核实。

### 3.2 Hermes 实现

Hermes `hermes_cli/telegram_managed_bot.py`（commit `8a5e9b2`）：

- 生成建议 username 与 `t.me/newbot` 深链，终端打印 QR。
- 使用 Nous 托管 manager bot `HermesSetupBot` 与 Cloudflare pairing API：
  `POST /pair {nonce}` 注册，`GET /pair/{nonce}` 轮询 token。
- manager bot 收到创建 update 后取 token 并写入 pairing API；CLI 90–180 秒超时。
- 该实现证明流程可行，但依赖托管服务，不适合 Sebas 默认的单二进制本机交付。
- 其样例只向 pairing API POST `{nonce}`，未提交 suggested_username；深链又不含 nonce，注释中的
  「按 username 查 nonce」关联链不闭合。Sebas 不照抄该关联方式。

### 3.3 自托管方案与关联难题

深链没有 request id，`ManagedBotUpdated` 只有 creator 与 bot。Sebas 拟采用：

1. manager bot 通过一次 `/start` 配对记录 `owner_user_id`；attempt 持久化键为
   `manager_account_id + owner_user_id`，每 owner 同时只有一个活跃 attempt。
2. 只接受 `ManagedBotUpdated.user.id == owner_user_id` 的 update；username 仅作提示与二次校验。
3. cancel/expired 后迟到 update、错误账号与无/多 attempt 的 update 进入隔离，不自动建账号。
4. manager listener 与普通 Telegram adapter 使用不同 token/offset，且不注册 Registry/Supervisor。
5. 深链不含 token 但可创建受管 Bot，属能力链接：短 TTL、不写日志、不分享；首个 update 后立即失效。
6. 收到 update 后先 `getManagedBotToken(user.id)`，再用 child token `getMe` 校验 id 等于
   `update.bot.id`，最后设 access restricted、写 vault、建账号并启动 adapter。
7. 同一 manager token 只允许一个 poller leader，避免并发 `getUpdates` 409；CLI/Web 的 listener
   生命周期边界需 Maintainer 裁决。

托管 manager + pairing API 可作为后续选项，但会增加 token 托管、隐私、可用性与服务运维边界，
不能作为本机单二进制默认依赖。

### 3.4 Seba 改造点

- `TelegramAccount` 新增 `credentials/credential_refs` 与可选 `bot_username`；旧 `bot_token/token_ref`
  兼容读取，新扫码只写 vault 引用。
- 新增 `telegram.manager_bot.token_ref` 与 `owner_user_id`，manager bot 不作为普通路由账号。
- manager token 不得同时出现在普通 `accounts[]`，否则两个 getUpdates 循环会互吃 update。
- 扩展 BotApi/Update 解析 `managed_bot`，实现 `getManagedBotToken`、`replaceManagedBotToken`、
  access settings 与 `getMe.can_manage_bots` 校验；在通用「非消息丢弃」前分流。
- 新增独立 `ManagedBotListener + ManagedBotInbox` 与 onboarding provider；不复用 LongPoll/telegram_updates。
- Landing 以 child bot id/username 作 immutable identity；token 轮换走 rotate+reload，不按 token 判重。
- probe 只用 child token 调 `getMe`，禁止 `getUpdates` 抢 child adapter 更新流。
- AccountsService、setup、rebuild 与热更新补 Telegram；新增/rotate 后必须真正 start。
- manager offset、attempt、已处理 update 与 token 版本持久化；表不存 token。

### 3.5 未实测

- 真实 manager bot 的 Bot Management Mode、深链创建、`getManagedBotToken` 与 access settings。
- 无 request id 时多用户/旧链接/并发创建的精确行为与速率限制。
- token 轮换 update 的交付次数、顺序与失败重试语义。
- owner 变化时 `getManagedBotToken` 应传新 owner 还是原 creator，文档描述有歧义。
- 第三方库对参数名有 `user_id` / `bot_id` 分歧；实现前须核官方 9.6 语义。
- 旧 Telegram 客户端对 `t.me/newbot` 的展示、每账号创建上限与实际限流。

## 4. Sebas 当前集成事实

以下均为 2026-12-18 仓库源码核实：

- `src/platform/config/schema.cr`：`CHANNEL_TYPES` 无 `weixin` / `qqbot`；账号壳层由宏生成。
- `src/platform/onboarding/provider.cr`：只有 begin/poll/credentials，无 verify。
- `src/platform/onboarding/state.cr`：无 `verification_required` 阶段。
- `src/admin/service/onboarding.cr`：只支持 `lark/wecom` 与 begin/poll/cancel。
- `src/platform/onboarding/landing.cr`：只支持 `lark/wecom`，凭据键集固定，无非秘密 `account_fields`。
- `src/platform/onboarding/probe.cr`：只有飞书与企微探测。
- `src/channels/telegram/bot_api.cr`：只有 getUpdates/sendMessage，未解析 `managed_bot`。
- `src/channels/telegram/long_poll.cr`：非 message update 会直接 dispatched，`managed_bot` 当前被静默丢弃。
- `src/platform/config/schema.cr`：TelegramAccount 仍要求直接 `bot_token`，`token_ref` 无运行期解析。
- `src/admin/service/accounts_pipeline.cr` / `accounts.cr` / `gateway_accounts_admin.cr`：账号管理面排除 Telegram。
- `src/platform/cli/gateway_telegram.cr`：热更新只增删，不重建 token/api_base_url 变化。
- `src/platform/cli/gateway_messengers.cr`：只装配 wecom/lark/slack；新渠道需同时接入启动与热更新。
- `src/platform/store/`：Telegram/Slack 有事件落库与恢复模式，可复用；微信游标/context token、QQ session/seq 需新增。
- `src/platform/cli/gateway.cr`：`process_message` 构造 `message.send` 参数时未传来源 `account_id`。
- `src/tools/executor.cr` 与 `src/channels/registry.cr`：account 省略时取同渠道首个 adapter；
  多账号渠道会串号，必须在微信/QQ 多账号验收前修复。
- `src/admin/service/onboarding.cr`：Landing 成功后调用 reload，但 `LandOutcome` 丢弃 reload 的
  accepted/errors；Web 可能把「已写盘但未热生效」报成成功。
- `src/platform/cli/gateway_dispatch.cr`：无 Binding 消息在配置 front desk 时会进入前台接待；
  微信/QQ 的 owner-only 策略不能只靠不写 Binding，必须增加 ingress 拒绝。
- `src/platform/supervisor/supervisor.cr`：`register` 不自动 start；`start_all` 才启动。
- `src/platform/cli/gateway_reload.cr`：热新增路径只 register；新渠道必须显式解决启动语义并加回归。

## 5. 对照与建议

| 维度 | 微信 `weixin` | QQ `qqbot` | Telegram |
|---|---|---|---|
| 扫码语义 | 绑定 iLink 身份 | 绑定已有机器人 | 创建 manager 代管的子 Bot |
| 新建 Bot | 不在 Sebas 内完成 | 开放平台网页完成 | 深链确认创建 |
| 运行时 | HTTP 长轮询 | WebSocket | 既有 getUpdates long-poll |
| 官方实现许可 | MIT | connector `UNLICENSED`；runtime MIT | 官方 Bot API，无第三方 SDK 依赖 |
| 额外交互 | 可能需要数字验证码 | 无验证码；过期刷新 | 一次 manager bot 引导 |
| 首版会话 | 单聊 | C2C + 群聊 @ | DM + 群聊 @ |
| 主要恢复状态 | `get_updates_buf` + context token | `session_id` + `last_seq` | update offset + token 版本 |
| 主要风险 | 协议灰度、context token、redirect | 许可、source、平台权限、Resume | manager 引导、无 request id、轮换 |

建议实施顺序：

1. 先修来源 account_id 与热更新 start/stop，否则多账号渠道从第一天就不正确。
2. 扩展共享 onboarding verify 与 Landing account_fields。
3. 微信先落地，验证扫码、长轮询、context token 与恢复。
4. QQ 运行时与许可研判并行；扫码在许可闸通过前不进入分发实现。
5. Telegram 复用既有适配器，先补凭据模型与 manager listener，再接扫码 provider。

## 6. 来源

- [QQ Agent 接入](https://bot.q.qq.com/wiki/agent-qqbot/)
- [QQ WebSocket 方式](https://bot.q.qq.com/wiki/develop/api-v2/dev-prepare/event-emit/websocket.html)
- [QQ 使用 WebSocket 接入](https://bot.q.qq.com/wiki/develop/api-v2/dev-prepare/interface-framework/reference.html)
- [微信 iLink Bot API 通信协议规范](https://mp.weixin.qq.com/s?__biz=MzI3NjQyOTQ2Mg==&mid=2247494174&idx=1&sn=c919c20b585017798d1032aaf811cf66)
- [OpenClaw 微信渠道](https://docs.openclaw.ai/zh-CN/channels/wechat.md)
- npm：`@tencent-weixin/openclaw-weixin@2.4.10`、`@tencent-connect/qqbot-connector@1.2.0`、
  `@tencent-connect/qqbot-nodejs@1.1.0`
- [Telegram Bot API](https://core.telegram.org/bots/api)、
  [Managed Bots](https://core.telegram.org/bots/features#managed-bots)、
  [Hermes Managed Bot 源码](https://github.com/NousResearch/hermes-agent/blob/8a5e9b214b719b2278c7af0c6261a72f68db54af/hermes_cli/telegram_managed_bot.py)
- [Telegram Managed Bots 官方引用摘录](https://github.com/Latand/delegatus/blob/e87017cfd54ec1f69a6dd56a80e1286b13959879/docs/research/celestia-clone-creation.md)
