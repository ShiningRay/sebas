# 微信、QQ 与 Telegram 渠道：扫码绑定/创建 Bot、统一接入与运行时适配（Proposal）

> 状态：**accepted**（2026-12-18 Maintainer 裁决「通过，排 M10」，2026-12-19 定稿入排）；
> 实现进度以 [#871](https://github.com/ShiningRay/sebas/issues/871) 与期子卡 [#874](https://github.com/ShiningRay/sebas/issues/874) 为准。
> Tracking：[Proposal #871](https://github.com/ShiningRay/sebas/issues/871)。
> 关联：[#817 渠道扫码](channel-qr-onboarding.md)、[#692 账号写命令](accounts-admin-write.md)、
> [spec/05 多账号](../spec/05-multi-account.md)、[spec/09 管理协议](../spec/09-admin-protocol.md)、
> [spec/10 安全](../spec/10-security.md)。
> 依据调研：[weixin-qqbot-telegram-channel-research.md](../research/weixin-qqbot-telegram-channel-research.md)、
> [IM 扫码调研](../research/im-qr-bot-onboarding.md)。
> 本文职责：定义 `weixin` / `qqbot` 新 Channel、Telegram Managed Bots、扫码契约与运行时恢复语义；
> 复用 #817 的 onboarding / Landing，不另造配置写入路径。
> 修订记录：2026-12-18 初稿；2026-12-18 增补 Telegram Managed Bots；2026-12-19 定稿（§11 对齐 M10.2 九包，§12 十二项全取研判建议项，§2 与 §6.2 落实 Q2=A）。

## 1. 背景与边界

#817 已交付飞书与企微的扫码 onboarding。`CHANNEL_TYPES` 已有
`email/wecom/lark/telegram/slack/tui`，但个人微信与 QQ 既无配置模型，也无运行时适配器；
Telegram 已有 long-poll 适配器，却仍只能手工填 bot token。只加扫码 provider 会再次产生
「凭据已保存、账号连不上」的半成品。

四个平台的扫码语义不同，必须分开表述：

| 平台 | 扫码动作 | 是否在 Sebas 内新建 Bot | 接收形态 | 官方实现依据 |
|---|---|---|---|---|
| 微信个人号 | 微信扫码确认，把 iLink 机器人身份绑定到本机 | 否 | `getupdates` HTTP 长轮询 | `@tencent-weixin/openclaw-weixin`，MIT |
| QQ | 手机 QQ 扫码，选择已有机器人并授权 | 否；新建在 QQ 开放平台网页完成 | WebSocket Gateway | `@tencent-connect/qqbot-nodejs`，MIT |
| Telegram | 扫描 `t.me/newbot/<manager>/<username>` 深链并确认 | 是；创建由 manager bot 代管的子 Bot | 既有 `getUpdates` long-poll | Bot API 9.6 Managed Bots；当前 10.5 |

QQ 另有 `@tencent-connect/qqbot-connector` 扫码 SDK，但包声明为 `UNLICENSED`，且只提供
Node.js 入口。Sebas 是 Crystal 单二进制，不能把该包复制、打包或默认引入 Node sidecar。
本提案因此把 QQ 扫码的合规与交付形态列为独立裁决项；未获准前只承诺手工凭据与创建指引。

## 2. 目标与非目标

目标：

- 新增 canonical channel type `weixin` 与 `qqbot`，支持同渠道 N 账号、显式 Binding、热更新、
  账号状态、重复凭据 park 与现有 `message.send` 出站。
- 为已有 `telegram` Channel 增加 Managed Bots 扫码创建：一次配置 manager bot 后，用户扫描深链
  即可创建子 Bot，Sebas 自动取 token、落 vault、建账号并探测；手工 token 路径保持可用。
- 微信提供 iLink 扫码绑定；QQ 提供开放平台创建指引与扫码绑定已有机器人。两条路径都保留
  手工凭据入口，不用扫码替代手动排障。
- 复用 #817 的 `Provider` / `Flow` / `Landing` / vault / `accounts create --qr` / setup / Web
  入口，只扩展必要的验证码与平台元数据能力。
- 扫码新账号默认仅允许扫码者单聊，群聊默认关闭；平台未返回可信创建者标识时不自动放行任何人。
- 文本消息完成「入站 → 路由 → Agent → 出站 → 恢复」闭环；失败必须显式回执，不伪装成功。

非目标：

- 不在 Sebas 内新建 QQ 机器人，不绕过 QQ 开放平台的主体认证与审核。
- 不默认运营托管 manager bot / pairing API；自托管 manager bot 为默认方案，托管服务作为后续选项。
- 不把个人微信等同于企业微信；`weixin` 与 `wecom` 是两条独立渠道。
- 不做媒体、语音、文件、流式输出、按钮交互、QQ guild/频道复杂路由；首版文本闭环后再切片。
- 不默认引入 Node/Python sidecar，不改变 Crystal 单二进制与三平台发布约束；Q2 的 B 若被选中
  视为对该约束的显式修订。
- 不改 Provider/Model/Agent 配置，不新增第二套账号写机制。
- 不在本期实现 QQ 扫码 connector：裁决 Q2=A，取得 Tencent 书面许可后另行排期。

## 3. 拟议配置与账号模型

channel type 只在配置与 Binding 中使用 `weixin` / `qqbot` / `telegram`；UI 显示「微信 / QQ / Telegram」。不引入
`wechat` 别名，避免同一账号出现两个 Binding 命名空间。
平台侧的 Bot 在 Sebas 中落为 Channel Account，不新增独立 Bot 配置对象；Agent 与 Binding 沿用现有模型。

```yaml
channels:
  weixin:
    accounts:
      - id: personal
        bot_type: 3
        bot_id: "...@im.bot"
        api_base_url: https://ilinkai.weixin.qq.com
        credential_refs:
          bot_token: keyring:weixin/personal/bot_token
  qqbot:
    accounts:
      - id: main
        credential_refs:
          app_id: keyring:qqbot/main/app_id
          app_secret: keyring:qqbot/main/app_secret
  telegram:
    manager_bot:
      token_ref: keyring:telegram/__manager__/bot_token
      owner_user_id: 123456789
    accounts:
      - id: main
        bot_username: sebas_main_bot
        credential_refs:
          bot_token: keyring:telegram/main/bot_token
```

字段契约：

- `WeixinAccount`：`bot_type` 固定为 3；`bot_id` 是非秘密身份字段；`api_base_url` 只接受固定
  HTTPS 主机；`bot_token` 是必需秘密。媒体 CDN 首版不接入。
- `QqbotAccount`：`app_id` / `app_secret` 为必需凭据；`api_base_url` 仅供测试反代。生产主机在
  实现期用测试 Bot 确认后固定白名单，不凭文档与 SDK 的差异自动回退。
- `TelegramAccount` 拟新增 `credentials` / `credential_refs` 与可选 `bot_username`；读取优先级为 `credential_refs > credentials > 旧 bot_token`。`token_ref` 仅保留 deprecated 兼容，不猜映射；新写只存 `credential_refs.bot_token`。
- `telegram.manager_bot` 保存 `token_ref` 与 `owner_user_id`，不进入 Registry/Binding；manager token 只进 vault且不得与 child token 相同。
- `LandingRequest.account_fields` 是内部扩展点，只把平台返回的非秘密元数据映射到显式账号字段；
  它不作为用户 YAML 的任意透传口，secret 仍只进 vault。
- 账号 `id` 沿用现有正则；同一 `ilink_bot_id` / `app_id` 只允许绑定一个账号，避免多连接互踢。
- `session_key` 仍为 `agent:<agent_id>:<account_id>:<channel_type>:<peer>`，不新增维度。

## 4. 共享 onboarding 扩展

现有 `Provider` 只有 `begin_authorization/poll/credentials`，`Flow` 与 AdminService 只有
`begin/poll/cancel`。微信需要二次验证码，QQ 需要刷新与取消；拟做向后兼容扩展：

```text
begin → qr_ready → polling → verification_required → verify → polling
       → authorized → credential_store → config_commit → probe → done
       ↘ cancelled / expired / denied / failed
```

- 新增可选 `Provider#verify(code)`；未实现该能力的平台保持现有行为。
- 新增 `PollStatus::VerificationRequired` 与 `Phase::VerificationRequired`。验证码只驻进程内存，
  不写日志、回执、answers.json、浏览器 localStorage 或配置。
- CLI 从 stdin 读取 4–8 位数字；Web 新增 `onboarding.verify(attempt_id, code)`，复用现有
  鉴权与 attempt 单活限制。错误验证码按平台返回复位，连续失败达上限转 `failed`。
- `onboarding.begin/poll/cancel` 的现有响应保持兼容；新状态只在支持验证码的渠道出现。
- `binded_redirect` 不产生新凭据，也不返回 bot/user 身份。仅当本次发送的本地 token 恰好对应
  一个账号时返回 `Duplicate`；否则失败并提示选择已有账号，禁止猜测身份或覆盖 vault。
- 平台 redirect 只允许 HTTPS、无用户信息、无自定义端口，主机须匹配腾讯域名白名单；未知主机
  fail-closed，不跟随任意 URL。

Landing 拟扩展 `LandingRequest.account_fields`，并在 `CREDENTIAL_KEYS` / 重复身份检查 / 原子写入中
按渠道登记。`lark/wecom` 的默认值与既有 spec 不变。

Web 落地回执拟新增 `ReloadFailed`：配置已写盘但热更新未接受或适配器装配失败。该状态不是成功，
不得被 `Receipt#ok?` 吞掉；回执必须保留 reload 的错误摘要，并提示用户修复后重试。仅写盘成功不能
宣称账号已上线。

## 5. 微信 `weixin` 设计

### 5.1 扫码绑定状态映射

| iLink 状态 | Sebas 处理 |
|---|---|
| `wait` / `scaned` | `polling`；`scaned` 只表示已扫码，未确认仍不得写凭据 |
| `need_verifycode` | `verification_required`，提示输入手机微信显示的数字 |
| `verify_code_blocked` | 失败；可重新 begin，不无限重试 |
| `scaned_but_redirect` | 校验 `redirect_host` 后切换轮询域，只允许白名单主机 |
| `binded_redirect` | 按 §4 的幂等规则返回 `Duplicate` 或失败 |
| `confirmed` | 校验 `ilink_bot_id` / `bot_token` / `baseurl` 后进入 Landing |
| `expired` | 按现有最多 3 次刷新；耗尽转 `expired` |

二维码必须编码 `qrcode_img_content` 返回的 URL，不编码裸 `qrcode` hex。`local_token_list` 最多带
10 个本地已有 token，且不得在日志中输出。

iLink 不返回 `expires_in/interval`。Sebas 侧拟采用 8 分钟 attempt 总时限、1 秒轮询节奏、35 秒
长轮询超时与初始二维码后最多 3 次刷新；这些是本地策略，不是平台承诺。CLI 与 Web 必须共用
同一刷新计数；Web Session 保存 `BeginResult`，刷新后返回新 URL/matrix。

`redirect_host` 只改变本次扫码轮询主机，不得写入账号；`confirmed.baseurl` 才是运行期
`api_base_url`。两者分开校验、分开存储。

### 5.2 长轮询与持久化

运行时每账号一个受监督 fiber，调用 `POST /ilink/bot/getupdates`，客户端超时 35 秒；
服务端返回的 `longpolling_timeout_ms` 用于下一轮。空响应是正常心跳，不是失败。

`get_updates_buf` 是不透明完整上下文，不是单调 offset；首次传空串，之后原样回传。

单轮写入顺序：

1. 在同一 SQLite 事务中保存原始消息、新 `get_updates_buf` 与 `dispatched=false`。
2. 提交后再发布到 Bus；消费者确认后置 `dispatched=true`。
3. 启动与运行期扫描未投递行重放；不得在落库前确认游标。

消息契约：

- 只处理 `message_type=1` 且已完成的有效用户消息；跳过 `message_type=2` 的 Bot 自发消息与
  未完成 item。
- `event_id = weixin:<account_id>:<message_id>`；缺少 ID 时用 account、peer、`create_time_ms`、
  `seq`、item ID 与规范化原文共同派生哈希。仍无稳定身份时进入隔离区并报错，不能仅按内容去重。
- `message_id` / `msg_id` / `svr_id` 按 uint64 字符串保真解析，禁止经浮点数或有符号整数截断。
- `peer = from_user_id`，首版仅单聊；出现 `group_id` 时明确忽略并记录 unsupported，不冒充群聊。
- 每条入站消息的 `context_token` 按 event 加密持久化并设置 TTL；直接回复必须携带该消息的
  token/run_id，不能取「同用户最新 token」。缺失时出站返回 `context_missing`，不得静默发送。

### 5.3 出站与探测

- 出站调用 `POST /ilink/bot/sendmessage`，使用确定性 `client_id` 复用现有幂等键；
  `message_type=2`、`message_state=2`，文本放入 `item_list[0].text_item.text`。
- `InboundMessage` 保持现有 JSON 形状，秘密不进入 Bus/session_inputs。拟扩展
  `ChannelAdapter#send_with_context(event_id, peer, account_id, ...)`；adapter 按 event_id 从加密
  inbox 取回 `context_token` / `run_id`，replay 走同一路径。
- 回复上下文只在目标 peer 与来源 peer、account 均一致时附加；跨 peer 或跨账号发送返回
  `context_missing`，不得复用当前消息的授权上下文。
- 文本按保守 4000 字符分片，保留换行与代码围栏；新增 per-chunk outbox，键为
  `(idempotency_key, chunk_index)`，稳定 client_id 由两者派生。服务端去重语义未确认前只承诺
  至少一次 + 未知态不盲重发，不宣称 exactly-once。
- 落地探测优先用 `getconfig`（扫码者 user_id）或等价只读握手；该探测尚未真机验证，失败回执为
  「已保存、连接未验证」，不得报 accepted。`notifystart/notifystop` 会改变服务端会话，不能当 probe。
- 不自动下载媒体，不把 CDN URL 交给模型；首版只保留文本与「收到媒体，暂不支持」提示。

### 5.4 默认访问

扫码返回的 `ilink_user_id` 作为单聊 allowlist；未返回时不生成 Binding，账号保持不可用并提示
手工配置。此时 ingress 必须禁止 `weixin` 消息落入 front desk fallback；无 Binding 的外部消息
只能审计丢弃，不能借前台接待绕过 owner-only。扫码者不自动成为管理员，群聊不自动开放。

## 6. QQ 与 Telegram 设计
### 6.1 创建与绑定分开

QQ 开放平台的「快速登录创建机器人」在网页完成：登录、创建机器人、完善主体认证，再通过手机
QQ 扫码把已有机器人绑定到 Agent。Sebas 的 UI 提供「打开 QQ 开放平台」链接与步骤说明；扫码
连接只选择已有机器人并取回 `appId/appSecret`。若产品要求 Sebas 内一键新建，必须先取得 QQ
官方创建 API 或 source 白名单，否则不做该承诺。

### 6.2 扫码绑定协议与许可闸（2026-12-23 修订：#1124）
> **2026-12-23 修订（Maintainer 指令「网上找一下QQ扫码建智能体的方案并接入」，#1124）**：调整原 Q2=A「未获书面许可前
> 本期只交付手工凭据」——交付 Crystal 独立实现的 QQ **扫码绑定已有机器人**（平台侧新建仍在网页），setup、
> `accounts create --qr`、Web `onboarding.*` 三入口统一走 `Landing`。官方 npm 包 `@tencent-connect/qqbot-connector`
> （latest 1.2.0）仍为 `UNLICENSED`（无 LICENSE），继续遵守**不引入、不复制、不打包、不进发布物**红线；协议与密文格式
> 依据 MIT 许可实现交叉核对后独立编写（`deepseek-ai/deepseek-harness` MIT Copyright (c) 2026 DeepSeek；
> `tencent-connect/dsh-qqbot` MIT Copyright (c) 2026 Tencent Connect），许可文本与字段依据见
> [qq-qr-binding-protocol.md](../research/qq-qr-binding-protocol.md)。官方公开文档 `https://bot.qq.com/wiki/agent-qqbot`
> 已将「扫码连接」列为公开接入方式。

平台 HTTP 协议骨架（`status` 为数字枚举，订正早期草稿的 `COMPLETED` 字符串写法）：

1. `POST https://q.qq.com/lite/create_bind_task`，body `{"key": base64(32B随机key)}`；`retcode == 0` 且 `data.task_id` 非空才继续，否则永久失败（报错不带 `key`）。每次 begin 重生成 `key` 并清旧凭据与 creator。
2. 二维码 URL 为 `https://q.qq.com/qqbot/openclaw/connect.html?task_id=<task_id>&source=<source>&_wv=2`。`source` 缺省空串（扫码页显示「第三方机器人」），可注入但限 `[A-Za-z0-9_-]{0,32}`；自有品牌须 QQ 确认（`qq_bot_api@tencent.com`），不冒用 `openclaw` / `dsh-qqbot` 标识。
3. `POST https://q.qq.com/lite/poll_bind_result`，body `{"task_id": task_id}`；`retcode == 0` 时读 `data.status`：
   `1` 等待（`Waiting`）、`3` 过期（`Expired`）、`2` 已绑定——取 `bot_appid`（字符串或数字转字符串）与
   `bot_encrypt_secret`（base64 的 `12B IV || 密文 || 16B tag`），用本次 `key` 做 AES-256-GCM 解密得 `app_secret`；
   凭据键集精确为 `app_id / app_secret`；`user_openid` 非空时 `creator = c2c:<user_openid>`（同运行期入站 peer 编码），
   由 Landing 写单聊 owner-only Binding。
4. 轮询的传输异常、非 JSON、非零 `retcode` 按瞬时失败回 `Waiting` 同间隔重试（受本地 TTL 收口不无限吞错）；解密截断/认证失败/缺字段/空 secret 为永久失败，不写半套凭据。请求 URL 恒由固定 `BIND_BASE` 常量拼接（不随入参主机漂移），轮询域主机做白名单 fail-closed。
5. 本地策略（不是平台承诺）：单二维码 TTL 10 分钟（`expires_in=600`）、轮询间隔 2s、本地到期刷新沿用 `Attempt::MAX_REFRESHES`（3 次）；平台提前 `status=3` 则当前 attempt 转 Expired 由用户重开。QQ 不支持验证码（`verify_capable?` 缺省 false）。

落地与防串号：`Landing#build_account` 的 `qqbot` 分支经 `LandingAccount` 写顶层 `app_id` 字段与双 `credential_refs`（避开 `ChannelAccount::CHANNEL_FIELDS` 闭表，避免 setup 手工向导把 `app_id` 问两遍），同时写 vault；`check_existing` 把 `qqbot` 纳入 `app_id` 跨账号查重（同 AppID 挂别的账号即 `Rejected`）。平台未返回 `user_openid` 时不写 Binding，owner-only 闸继续拒绝外部消息进 front desk。

### 6.3 WebSocket 运行时

- 获取 access token：官方文档列出 `api.bot.qq.com`，SDK 1.1.0 实际默认 `bots.qq.com`。
  实现前须用测试 Bot 确认并固定主机白名单，禁止失败时把 secret 自动发往未验证域名。
- `GET /gateway`（官方文档另列 `/gateway/bot`）获取 WSS URL、建议 shard 数与
  `session_start_limit`；只接受官方 WSS 主机。
- 首版 intents 只开 `GROUP_AND_C2C`（`1 << 25`），处理 `C2C_MESSAGE_CREATE` 与
  `GROUP_AT_MESSAGE_CREATE`。`GROUP_MESSAGE_CREATE` 的权限与 intent 未核实，首版不启用。
- 实现 OpCode `10 Hello`、`2 Identify`、`1 Heartbeat`、`11 ACK`、`6 Resume`、`7 Reconnect`、
  `9 Invalid Session`；持久化 `session_id` 与最后已处理 `s`。
- `event_id = qqbot:<account_id>:<packet.id>`；缺 id 时用事件类型、author、target、message id、
  timestamp 与规范化 payload 共同派生。仍无稳定身份时隔离并报错，不按内容静默去重。
- 4004/4010/4013/4014/4914/4915 等不可盲重连错误转显式失败；4008/4009 按官方建议退避。
- 出站：C2C `POST /v2/users/{openid}/messages`，群聊 `POST /v2/groups/{group_openid}/messages`；
  首版 `msg_type=0` 纯文本，带 `msg_seq`，回复带 `msg_id`。
- `peer` 编码为 `c2c:<user_openid>` / `group:<group_openid>`，保留会话 scope，避免同值 ID 串聊。
- 复用 `send_with_context(event_id, peer, account_id, ...)`，adapter 从加密 inbox 取回 `msg_id`；
  目标 peer/account 不一致时不附加上下文。定时/主动投递不带回复上下文。文本按实测上限分片，
  未确认前采用保守 4000 字符上限。
- 群聊默认只响应 @机器人；主动群消息权限由 QQ 群主控制，Sebas 不绕过平台权限。

### 6.4 探测与默认访问

探测用 token + 已验证的 gateway 端点 + 一次 WSS Identify，收到 `READY` 才算连接验证通过。扫码返回的
`user_openid` 作为 C2C allowlist；未返回时不自动放行。群聊默认关闭，需显式 Binding 与群主授权。
同样禁止无 Binding 的 `qqbot` 消息进入 front desk fallback。

### 6.5 Telegram Managed Bots
Telegram Bot API 9.6 引入 Managed Bots，当前 10.5 仍支持。默认自托管 manager bot，不运营托管 pairing API。
- 用户用 @BotFather 创建 manager bot 并开启 Bot Management Mode；token 写入 `telegram.manager_bot.token_ref`，`getMe` 验证 `can_manage_bots=true`；通过一次 `/start` 配对记录 `owner_user_id`。
- `begin` 生成建议 username/显示名与 `t.me/newbot/<manager>/<username>?name=...` 深链；用户确认后独立 listener 收到 `Update.managed_bot`。
- 用 manager token 调 `getManagedBotToken(user.id)`，以 child token 调 `getMe` 校验 id 等于 `update.bot.id`，可设 access settings 限制 owner，再交 Landing/探测。
- 深链无 request id 且属能力链接：attempt 按 `manager_account_id + owner_user_id` 持久化，每 owner 单活跃；只接受同 owner update，username 仅作提示。取消/过期、错误账号与无/多 attempt 的 update 进入隔离，不建账号；链接不写日志。
- 复用现有 Telegram适配器；独立 listener 不注册 Registry/Supervisor，订阅 `message/managed_bot`，仅处理 `/start` 与受管更新，使用独立 token/offset。Landing 以 bot id/username 作 immutable identity；token 轮换走 rotate+reload，不按 token 判重。

## 7. 持久化、恢复与热更新
拟新增按渠道隔离的表/字段：

| 渠道 | 持久内容 | 用途 |
|---|---|---|
| `weixin` | `get_updates_buf`、原始消息、`dispatched`、加密 `context_token`、TTL | 游标恢复、去重、回复上下文 |
| `weixin` | per-chunk outbox、稳定 client_id、发送状态 | 分片崩溃恢复与未知态保护 |
| `qqbot` | `session_id`、`last_seq`、原始 envelope、`dispatched` | Resume、去重、崩溃恢复 |
| `telegram` | manager offset、attempt、已处理 `managed_bot`、子 Bot token 版本 | 去重、关联、轮换、崩溃恢复 |

共同约束：

- 先落库再确认/发布；Bus 发布成功不等于处理完成，消费者确认后置 `dispatched=true`。
- 重放使用同一 `event_id`，经既有 intent 幂等与 turn 复用路径，不绕过会话串行约束。
- 回复上下文按 event 持久化，`InboundMessage` 不新增秘密字段；adapter 仅通过 event_id 从加密
  inbox 读取。秘密不得序列化进 session_inputs、Bus JSON、hook 或 transcript。
- 适配器 `start/stop` 必须幂等；热更新按「停止旧实例 → 注册新实例 → 启动新实例」执行。
- 当前 `Supervisor#register` 不自动 start，热新增路径只 register；本提案验收必须覆盖修复或显式
  补齐启动调用，并用真机/集成测试证明新账号上线。
- 当前 `Gateway#process_message` 未把来源 `account_id` 传给 `message.send`，多账号会取首个 adapter；
  本提案必须改为显式传来源账号，并加双账号回归，防止回复串号。
- 当前 Web onboarding 丢弃 reload 的 accepted/errors；本提案必须把 `ReloadFailed` 显式回传，
  区分「配置已保存」与「运行态已生效」。
- 账号删除/停用时清理该渠道 cursor、context token 与 outbox；旧 generation 的 stop 通知不得
  作用到新实例。
- 微信启动顺序为恢复 cursor/context/outbox → `notifystart` → 补投 inbox/outbox → `getupdates`；
  `notifystart` 成功前不得驱动 Agent 出站。停止顺序为 abort 在途长轮询 → 有界 drain →
  `notifystop`。配置未变时复用 monitor，变更时停旧起新。
- 本地保留策略：原始 inbox/envelope 保留 7 天，context token 自最后使用起 24 小时，终态 outbox
  保留 7 天，未决 outbox 不清；删除账号立即清理。仓库当前无统一 raw payload retention 实现，
  上述为新渠道的明确默认值。

## 8. 安全边界

- secret、设备码、验证码、context token 不进入日志、错误回执、配置明文或浏览器持久存储。
- 所有平台端点固定 HTTPS；redirect、WSS URL、CDN URL 都做主机白名单与 SSRF 校验。
- 原始 envelope 可能含个人数据，按 §7 的本地保留策略清理；日志只留账号、状态码与脱敏 ID。
- 微信 `local_token_list` 会把最多 10 个原始 token POST 到固定 iLink 主机；只允许官方 HTTPS、
  禁重定向、禁日志与异常正文。context token 的加密 key 由 OS keyring/vault 托管，避免每消息
  重写整个 vault。
- 验证码按 attempt 限次与速率限制；失败不清除用户已有账号，只回滚本次 attempt 的写入。
- 不自动跟随平台返回的任意媒体 URL，不执行平台文本中的命令，不把消息内容当配置指令。
- QQ connector 许可审查记录与来源指针入研究文档；未批准前不复制代码、不打包 npm 产物。
- 若参考或翻译 MIT SDK 代码，保留版权与许可声明，并纳入 SBOM / THIRD_PARTY_NOTICES。

## 9. 失败矩阵

| 场景 | 预期结果 |
|---|---|
| 二维码过期 | 最多刷新 3 次；耗尽转 `expired`，不写 vault |
| 用户拒绝 / 取消 | `denied/cancelled`；不写配置，不影响已有账号 |
| 微信验证码错误 | 停留 `verification_required` 并提示重输；达上限转 `failed` |
| 微信 redirect 主机非法 | fail-closed，不发起请求 |
| `binded_redirect` 身份不唯一 | 失败并提示选择已有账号，不覆盖凭据 |
| 平台凭据缺字段 | 拒绝 Landing，不写半套凭据 |
| 配置写入失败 | 按引用回滚本次 vault 条目，保留用户原配置 |
| 探测失败 | 配置可保留，回执 `Unverified`，不得报成功 |
| 热更新被拒 / 装配失败 | 配置可保留，回执 `ReloadFailed`，不得报 accepted 或已上线 |
| 长轮询超时 / WSS 断线 | 指数退避；恢复后先重放本地未投递消息 |
| 微信 `ret=-14` | 入站/出站暂停并持久化冷却，health=degraded；冷却结束转 `reauthorization_required`，停止自愈并提示重扫 |
| 热更新新增账号 | 新 adapter 实际 start，健康状态可见 |
| 多账号回复 | 使用入站来源 account_id，不落到同渠道首个账号 |
| 无 Binding 的微信/QQ 消息 | 审计丢弃，不进入 front desk fallback |
| Telegram manager 未配置 / 无管理权限 | 扫码不可用，提示一次性配置；手工路径仍可用 |
| Telegram 扫码超时 / 取消 / 用户名被改 | 不写配置；迟到 update 不建账号，改名仍关联当前 attempt |
| Telegram 非 owner 账号确认创建 | 忽略并审计，不取 token、不建账号 |
| Telegram token 获取失败 / 轮换 | 不写半套凭据；按 bot identity 更新 vault 并热重载，失败显式回执 |

## 10. 验收口径

- [ ] `weixin` / `qqbot` 配置可加载，缺凭据、非法 base URL、重复 app/bot id 均有 spec。
- [ ] 微信真实扫码绑定成功；验证码、redirect、过期、取消、`binded_redirect` 各有可复现证据。
- [ ] QQ 按裁决选项交付扫码或手工路径；UI 明确「网页创建 + 扫码绑定」，不宣称扫码新建。
- [ ] QQ token 主机、intents 权限、C2C/群聊被动回复与 `msg_id` 传递有真机或协议 fixture 证据。
- [ ] Telegram 旧 bot_token、credentials、credential_refs 三形态可读；真实完成 manager 引导、扫码创建、child identity 校验、落 token/账号、探测与收发；owner/错误账号/取消/轮换有 fixture。
- [ ] 微信 `getupdates` 与 QQ WebSocket 各完成一次真实文本往返，并验证多账号不串号。
- [ ] 落库前崩溃、落库后未发布、发布后未确认三类故障注入均可恢复且不重复处理。
- [ ] 热更新新增/删除/轮换凭据后，适配器启停与健康状态符合 §7。
- [ ] reload 拒绝与装配失败返回 `ReloadFailed`；无 Binding 的微信/QQ 消息不落入 front desk。
- [ ] 扫码者单聊 allowlist、群聊默认关闭、创建者缺失时 fail-closed 有 spec。
- [ ] `crystal spec`、`crystal tool format --check`、ameba 0 issues、三平台 release build、
      `ruby tools/check_docs.rb` FAIL=0、`verify docs` 通过。
- [ ] 未使用真实凭据完成真机验证的条目明确标注「未验证」，不以源码阅读代替运行证据。
- [ ] 发布物 SBOM 不含 `UNLICENSED` connector；MIT 参考代码的许可声明完整。

## 11. 工作包切片（M10.2，2026-12-19 入排）

1. **M10.2-WP1 共享 onboarding 扩展**（#875，2–3 pd）：`Provider#verify`、`VerificationRequired` 状态、`onboarding.verify` 命令、Landing `account_fields` 与按渠道登记。
2. **M10.2-WP2 运行时共享前置**（#876，2–3.5 pd）：来源 account_id 传递、热更新 start/stop、`ReloadFailed` 回执、无 Binding 不落 front desk。
3. **M10.2-WP3 微信配置与 iLink 扫码适配器**（#877，3–4.5 pd）：`WeixinAccount`、Loader 校验、状态映射、redirect 白名单、探测。
4. **M10.2-WP4 微信运行时**（#878，4–6 pd）：`getupdates` 长轮询、inbox 与 `get_updates_buf`、`context_token`、`send_with_context`、分片 outbox、恢复与 `-14` 冷却。
5. **M10.2-WP5 QQ 渠道**（#879，4–6 pd）：`QqbotAccount`、token 与 WSS adapter、C2C/群聊 @ 文本、持久化与探测；手工凭据路径。
6. **M10.2-WP6 Telegram 凭据模型与 manager 配置**（#880，1.5–2.5 pd）：`credentials/credential_refs` dual-read、`manager_bot` 配置与校验。
7. **M10.2-WP7 Telegram Managed Bots**（#881，3–4.5 pd）：独立 manager listener、provider、attempt 持久化、Landing/probe、token 轮换。
8. **M10.2-WP8 入口与文档**（#882，2.5–4 pd）：setup、`accounts create --qr`、零构建面板、示例配置与运维排障。
9. **M10.2-WP9 独立验收**（#883，3–4.5 pd）：故障注入、多账号、热更新、三平台真机与门禁。

依赖：WP1 → WP3；{WP2, WP3} → WP4；WP2 → WP5；{WP1, WP2, WP6} → WP7；{WP4, WP5, WP7} → WP8 → WP9（均为原生 `blocked_by`）。
WBS 见 [m10-channel-onboarding.md](../plan/wbs/m10-channel-onboarding.md)，期子卡 [#874](https://github.com/ShiningRay/sebas/issues/874)。

## 12. 裁决项（2026-12-18 Maintainer 全部裁决，均取下表所列项）

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 是否同时交付两个完整 Channel？ | A：微信先、QQ 随后；不做 onboarding-only |
| Q2 | QQ 扫码许可与形态？ | A（2026-12-23 经 #1124 Maintainer 指令修订）：交付 Crystal 独立实现的扫码绑定已有机器人；依据 MIT 实现核对协议，UNLICENSED npm connector 仍不引入/不复制/不分发，source 默认空值（详见 §6.2 修订注） |
| Q3 | 微信验证码入口？ | A：CLI + Web 共用 `onboarding.verify` |
| Q4 | 默认访问策略？ | A：扫码者单聊 + 群聊默认关闭，延续 #817 |
| Q5 | 首版消息范围？ | A：只做文本，媒体后续切片 |
| Q6 | QQ 创建语义？ | A：网页创建 + 扫码绑定已有 Bot |
| Q7 | QQ 会话范围？ | A：C2C + 群聊 @；guild/频道后续 |
| Q8 | 共享前置缺陷是否纳入本提案？ | A：纳入，否则多账号与热更新验收不成立 |
| Q9 | Telegram manager bot 形态？ | A：自托管 manager bot；B：Sebas 托管 manager + pairing API；C：暂只手工 |
| Q10 | Telegram 凭据模型？ | A：新增 `credentials/credential_refs`，兼容旧 `bot_token/token_ref` |
| Q11 | Managed Bot 关联规则？ | A：manager 绑定 owner_user_id + 单活跃 attempt，只接受同 owner update |
| Q12 | CLI 与 gateway 的 listener 边界？ | A：Telegram 扫码要求 gateway 运行，CLI 委托 IPC；B：本进程 session listener + 跨进程锁 |

## 13. 未验证与来源

- 本轮读取了官方 npm 包源码与官方文档，未使用真实微信/QQ 账号扫码，未建立真实长连接。
- 微信 `need_verifycode`、redirect 主机、`context_token` TTL 与 baseurl 行为来自官方插件源码，
  需真机复核。
- QQ connector 的 `source` 白名单、品牌展示、灰度与反滥用限制未验证；许可闸未解除前不实现分发。
- QQ C2C/群聊权限、主动消息与全量群消息依赖群主和平台配置，不能由 Sebas 单方面打开。
- Telegram 官方页面本轮连接超时；Managed Bots 契约由官方引用摘录、SDK 类型与 Hermes 实现交叉核实。尚未用真实 manager bot 验证创建、取 token 与轮换。
- 来源：[QQ Agent 接入](https://bot.q.qq.com/wiki/agent-qqbot/)、[QQ WebSocket 协议](https://bot.q.qq.com/wiki/develop/api-v2/dev-prepare/interface-framework/reference.html)、[OpenClaw 微信渠道](https://docs.openclaw.ai/zh-CN/channels/wechat.md)、
  [Telegram Bot API](https://core.telegram.org/bots/api)、[微信 iLink 协议规范](https://mp.weixin.qq.com/s?__biz=MzI3NjQyOTQ2Mg==&mid=2247494174&idx=1&sn=c919c20b585017798d1032aaf811cf66)、
  [Telegram Managed Bots](https://core.telegram.org/bots/features#managed-bots) 与 [Hermes Managed Bot 实现](https://github.com/NousResearch/hermes-agent/blob/8a5e9b214b719b2278c7af0c6261a72f68db54af/hermes_cli/telegram_managed_bot.py)。
