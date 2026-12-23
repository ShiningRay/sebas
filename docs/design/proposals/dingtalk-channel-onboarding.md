# 钉钉渠道：扫码创建机器人与 Stream Mode 运行时适配（Proposal）

> 状态：**accepted**（2026-12-19 Maintainer 指令「通过，排 M10」）；实现排期 M10.3，工作包见
> [plan/wbs/m10-dingtalk.md](../plan/wbs/m10-dingtalk.md)。
> 实现进度以 [Proposal #873](https://github.com/ShiningRay/sebas/issues/873) 与期子卡
> [#886](https://github.com/ShiningRay/sebas/issues/886) 为准。
> [裁决评论](https://github.com/ShiningRay/sebas/issues/873#issuecomment-7851144368) ｜
> [研判评论](https://github.com/ShiningRay/sebas/issues/873#issuecomment-7848366138)。
> 关联：[channel-qr-onboarding.md](channel-qr-onboarding.md)（共享 onboarding、Landing 与默认访问）、
> [weixin-qqbot-telegram-channel-onboarding.md](weixin-qqbot-telegram-channel-onboarding.md)
> （M10.2 的共享前置与 `send_with_context`）、[accounts-admin-write.md](accounts-admin-write.md)
> （账号与绑定写命令）、[spec/05 多账号](../spec/05-multi-account.md)、[spec/10 安全](../spec/10-security.md)。
> 依据调研：[research/im-qr-bot-onboarding.md](../research/im-qr-bot-onboarding.md) §2。
> 本文职责：定义 `dingtalk` Channel 的扫码 Provider、账号模型、Stream 长连接运行时、出站、owner 配对
> 与恢复语义；共享状态机、落地服务与 vault 语义不重复定义。
> 修订记录：2026-12-19 初稿并定稿（accepted-design，排期 M10.3）；Q1、Q3、Q9 按提案建议项落地，
> 未经 Maintainer 逐项指定，见 §14。

## 1. 背景与边界

#817 已交付飞书与企业微信的扫码 onboarding，并在设计文档 §2 明写「不做钉钉…另立渠道 Proposal」。
本提案承接该约定：`CHANNEL_TYPES` 没有 `dingtalk`，扫码入口只认 `wecom` / `lark`，运行时也没有
Stream 长连接适配器。只加扫码 Provider 会重演「凭据已保存、账号连不上」的半成品，因此渠道运行时
与 onboarding 同期交付。

钉钉的两个平台事实决定了设计形状：

| 事实 | 对设计的影响 |
|---|---|
| 扫码注册是设备授权式三接口，与 `Onboarding::Provider` 契约一一对应 | 不扩状态机，不需要 #871 提出的 `verify` 能力 |
| `poll` 成功回包不含扫码人身份 | 落地时拿不到创建者，需另行解决「谁是本人」，见 §7.3 |
| 接收可用 Stream Mode，不需要公网入口 | 与 lark / 企微长连接同形态，单机部署友好 |

## 2. 目标与非目标

目标：

- 新增 canonical channel type `dingtalk`，UI 显示「钉钉」；同渠道 N 账号、显式 Binding、热更新、
  账号状态（含 token 快照）与现有 `message.send` 出站。
- `sebas setup` 渠道步骤与 `sebas accounts create --qr` 为钉钉提供「扫码创建 / 手工填写」二选一，
  两者复用 #817 的状态机、落地服务、vault 与 QR 渲染。
- 首版完成文本与 Markdown 的「入站 → 路由 → Agent → 出站 → 恢复」闭环；失败显式回执。
- nonce、设备码、Client Secret、token、`sessionWebhook` 与配对码不落日志、配置明文或回执；
  取消、过期、拒绝、探测失败都有可读回执且不留半态。

非目标：

- 不做 HTTP 回调模式、AI Card 流式输出、媒体、钉钉文档 / 待办 / 日程等平台工具。
- 不运营任何托管服务；不做「首条单聊即 owner」。
- 不新增第二套配置或绑定写入路径。
- sebas-web 仓的 React 面板不在本期（另卡）；本期 Web 侧只含后端命令与主仓零构建面板。

## 3. 平台事实

以下均为 2026-12-19 的只读探测与官方连接器源码阅读（`DingTalk-Real-AI/dingtalk-openclaw-connector`，MIT），
没有完成真实扫码授权。

### 3.1 扫码注册三接口

| 步骤 | 请求 | 返回 |
|---|---|---|
| init | `POST https://oapi.dingtalk.com/app/registration/init`，body `{source}` | `nonce`，`expires_in=300` |
| begin | `POST …/app/registration/begin`，body `{nonce}` | `device_code`、`user_code`、`verification_uri_complete`，`expires_in=7200`、`interval=2` |
| poll | `POST …/app/registration/poll`，body `{device_code}` | `status` 取 `WAITING` / `SUCCESS` / `FAIL`（带 `fail_reason`）/ `EXPIRED`；`SUCCESS` 回 `client_id`、`client_secret` |

### 3.2 `source` 与扫码页

`source` 是调用方标识。未登记取值（实测 `sebas`）在 `init` / `begin` 均返回 `errcode=0`，但
`verification_uri` 不带 `source`，回落默认页 `open-dev.dingtalk.com/openapp/registration/openClaw`；
已登记取值（`DING_DWS_CLAW`、`openClaw` 规范化为 `OPEN_CLAW`）才回显。该页是单页应用，未渲染，
品牌文案未核实。

### 3.3 Stream Mode 协议

- 建连：`POST https://api.dingtalk.com/v1.0/gateway/connections/open`，body 含 `clientId`、`clientSecret`
  与 `subscriptions`（机器人消息为 topic `/v1.0/im/bot/messages/get`、type `CALLBACK`），返回 WebSocket
  `endpoint` 与 `ticket`；`ticket` 90 秒有效且只能建一条连接。
- 推送 type 为 `SYSTEM` / `EVENT` / `CALLBACK`，须按 `messageId` 回 ACK；机器人消息是 fire-and-forget，
  平台不重推。
- `SYSTEM` 推送：`ping` 回 `opaque`；`disconnect` 后服务端 10 秒断开，客户端需重连。
- 同一应用的多条连接之间，平台随机分发消息；单聊全量推送，群聊只推 @机器人 的消息。
- 回调 data 含 `conversationId`、`conversationType`（`1` 单聊、`2` 群聊）、`senderStaffId`、
  `senderCorpId`、`chatbotUserId`、`robotCode`、`msgId`、`msgtype`、`sessionWebhook`、
  `sessionWebhookExpiredTime`、`isInAtList`。

### 3.4 token 与探测

取 token：`POST https://api.dingtalk.com/v1.0/oauth2/accessToken`（`appKey` / `appSecret`），返回
`accessToken` 与 `expireIn`。凭据探测是取 token 后 `GET /v1.0/contact/users/me`
（头 `x-acs-dingtalk-access-token`）。会话内回复可用 `sessionWebhook` 加同一 token 头。主动发送接口
的官方页面未抓到正文，字段与限流留实现卡核对。

## 4. Onboarding 适配器

`Onboarding::Dingtalk::Provider` 实现 #817 的三个动作，适配器不碰配置与 vault：

- `begin_authorization` 串联 `init` 与 `begin`；nonce 只驻适配器内存，不进回执。
- `poll` 映射：`WAITING → Waiting`、`SUCCESS → Authorized`、`FAIL → Denied`（`fail_reason` 进 detail）、
  `EXPIRED → Expired`。轮询节奏与过期取平台返回的 `interval` 与 `expires_in`；刷新上限沿用状态机的 3 次。
- `credentials` 为 `{client_id, client_secret}`；`creator` 为 nil。
- 端点白名单写死 `oapi.dingtalk.com`，非白名单主机 fail-closed，不复用用户可配的 base URL。
- 二维码编码 `verification_uri_complete`，与 #817 的 QR 渲染共用。
- `source` 原裁决 Q1=A 取 `sebas`；2026-12-23 官方文档公开后确认定制 source 需联系钉钉小二登记，
  未登记的 `sebas` 实测 URI 不带 source、回落默认 `openClaw` 页，故先临时取官方已支持值
  `openClaw`（回显规范化为 `OPEN_CLAW`）。扫码页能否走通与组织权限仍在 M10.3-WP6 真机确认，
  走不通或需自有品牌时转向钉钉来源登记，手工凭据路径始终可用。

## 5. 配置与账号模型

```yaml
channels:
  dingtalk:
    accounts:
      - id: main
        credential_refs:
          client_id: keyring:dingtalk/main/client_id
          client_secret: keyring:dingtalk/main/client_secret
```

字段契约：

- 凭据键集 `{client_id, client_secret}`，与 lark 的 `{app_id, app_secret}` 同形；真值进 vault，
  YAML 只写 `keyring:` 引用。
- 同一 `client_id` 只允许一个账号：平台在多条连接之间随机分发消息，重复账号会让消息被分摊
  （裁决 Q7）；Loader 拒绝，Landing 按既有重复身份检查拒绝并提示先删除旧账号。
- 不设接收模式字段（裁决 Q4=A，仅 Stream）；`session_key` 仍为
  `agent:<agent_id>:<account_id>:dingtalk:<peer>`，不新增维度。

## 6. Stream 长连接运行时

`src/channels/dingtalk/` 的布局与 lark 对齐：`dingtalk.cr`（装配）、`stream_longconn.cr`（长连接）、
`outbound.cr`（出站）。

- 每账号一个受监督 fiber。每次建连先取新的 `endpoint` 与 `ticket`，再连 WebSocket；`endpoint` 主机
  须属官方域，否则拒绝建连。
- 消息先落库再确认：同一事务保存原始消息、`msgId`、会话与发送者字段、加密的 `sessionWebhook`
  与过期时间、`dispatched=false`；提交后按 `messageId` 回 ACK；再发布 Bus，消费者确认后置
  `dispatched=true`。平台不重推，ACK 不得早于落库。
- `event_id = dingtalk:<account_id>:<msgId>`；`msgId` 去重在进程重启后仍有效。
- 入站归一：`conversationType` 为 `1` 时 `peer` 取 `senderStaffId`，为 `2` 时取 `conversationId`
  且只处理 @机器人 的消息；两种 `peer` 加不同前缀，避免同值 ID 串聊。
- `SYSTEM` 的 `ping` 回 `opaque`；`disconnect` 后退避重连并重新取 ticket。
- token 复用 `Common::TokenProvider`，新增钉钉实现；账号状态含 token 快照。
- 启动顺序：恢复未投递 inbox → 建连 → 补投；停止顺序：停止接收 → 有界 drain → 关闭连接。
- `start/stop` 幂等与热更新启停依赖 M10.2-WP2；同 `client_id` 运行期只保留一条连接。

## 7. 出站、默认访问与配对

### 7.1 出站

- 会话内回复走该消息自带的 `sessionWebhook` 加 token 头。回复上下文按 event 持久化在加密 inbox，
  经 M10.2-WP4 的 `ChannelAdapter#send_with_context(event_id, peer, account_id, …)` 取回；
  目标 peer 或 account 与来源不一致、或 webhook 已过期时不附加上下文，不得发到别的会话。
- 主动发送走官方机器人发消息接口，字段、权限与限流在实现卡内核对。创建物未预置主动发送权限时
  （裁决 Q2）首版只支持会话内回复，并在回执中说明，不得报成功。
- 首版只做文本与 Markdown（裁决 Q5=A）。

### 7.2 默认访问

- 单聊默认只允许本人；群聊默认关闭，需显式配置后开放；群聊只响应 @机器人（裁决 Q6）。
- 本人身份不来自平台：`poll` 不回扫码人，落地时不生成访问绑定，账号处于未配对（§7.3）。
- 未配对账号的任何消息都 fail-closed：审计丢弃，不进入 front desk fallback，不触发 Agent。

### 7.3 Owner 配对码（裁决 Q3=B）

落地回执之后进入配对：

1. 生成一次性配对码并在终端显示：随机、单次使用、限时、每账号同时只有一个有效配对；
   码与其哈希均不进日志。
2. 首个在单聊里发出正确配对码的 `senderStaffId` 绑为该账号单聊 allowlist 的本人。
3. 绑定写入复用 #692 的账号与绑定写命令及其热更新，不形成第二条写配置路径。
4. 错码限次与限速；超限或超时后配对失效，需经管理面命令重新生成（形状在实现卡内定，
   CLI 与零构建面板后端同源）。

配对只决定单聊 allowlist，不赋予管理员或提升命令权限；群聊不参与配对。

## 8. 持久化、恢复与热更新

| 内容 | 用途 |
|---|---|
| 钉钉 inbox：`msgId`、会话与发送者字段、加密 `sessionWebhook` 与过期时间、`dispatched` | 去重、回复上下文、崩溃恢复 |
| 配对记录：账号、码的哈希、过期时间、状态与错码计数 | 配对限次、超时与重发 |

- 重放使用同一 `event_id`，经既有 intent 幂等与 turn 复用路径，不绕过会话串行约束。
- 本地保留策略：原始 inbox 7 天，`sessionWebhook` 条目随平台过期时间清理；删除账号立即清理。
- 账号删除或停用时，旧 generation 的 stop 通知不得作用到新实例。

## 9. 入口与文档

- `QR_CHANNELS` 与 `accounts_qr.cr`、`probe.cr`、`admin/service/onboarding.cr` 三处按渠道分支加
  `dingtalk`；setup 的 `CHANNEL_CREDENTIALS["dingtalk"]`。
- `Landing` 与 `NetworkProber` 接入钉钉：取 token → `GET /v1.0/contact/users/me` → 一次 Stream
  建连握手；握手只证明凭据与建连可用，不建立长期连接。
- 落地回执提示「尚未配对」并展示配对码与使用说明；手工凭据路径同样可配对。
- `spec/05-multi-account.md` 增钉钉接入小节；`spec/09`、`spec/10` 同步。

## 10. 安全边界

- nonce、设备码、Client Secret、token、`sessionWebhook` 与配对码只驻进程内存或加密存储；
  不进日志、错误回执、配置明文、浏览器持久存储或 Bus JSON。
- 固定 HTTPS 端点：注册 `oapi.dingtalk.com`，运行时 `api.dingtalk.com`；`endpoint` 主机白名单；
  不跟随重定向到非白名单主机。
- 平台返回的凭据缺字段即判失败，不写半套凭据；取消与失败只回滚本次 attempt 自己写入的内容。
- 配对码不可预测、不可重放；错码有上限；配对过程留审计但不留码。
- 不执行平台文本中的命令，不把消息内容当配置指令。

## 11. 失败矩阵

| 场景 | 预期结果 |
|---|---|
| 二维码过期 | 刷新上限沿用状态机；耗尽转 `expired`，不写 vault |
| 用户拒绝 / 取消 | `denied` / `cancelled`；不写配置，不影响已有账号 |
| `FAIL` 带 `fail_reason` | 回执含原因摘要，不含秘密；可重新 begin |
| 凭据缺字段 | 拒绝 Landing，不写半套凭据 |
| 扫码页走不通或显示他方品牌 | 记录实测结果，转向来源登记；手工凭据路径可用 |
| 探测失败 | 配置可保留，回执 `Unverified`，不得报成功 |
| 热更新被拒 / 装配失败 | 回执 `ReloadFailed`（M10.2-WP2），不得报已上线 |
| 建连前被杀 / 落库后未发布 / 发布后未确认 | 均可恢复且不重复处理 |
| `disconnect` / 连接断开 | 退避重连并重新取 ticket；恢复后先重放未投递消息 |
| 同 `client_id` 第二个账号 | Loader 与 Landing 均拒绝 |
| 未配对账号收到任何消息 | 审计丢弃，不触发 Agent |
| 配对码错误或超时 | 限次后失效，需重新生成；旧码不可再用 |
| `sessionWebhook` 过期 | 回执说明，改走主动发送或提示重新发起 |
| 主动发送权限未预置 | 降级为会话内回复，回执说明，不报成功 |

## 12. 验收口径

- [ ] `dingtalk` 配置可加载；缺凭据与重复 `client_id` 均有 spec。
- [ ] 真实扫码创建一次，记录 `source=sebas` 的扫码页能否走通及其品牌显示。
- [ ] 单聊与群聊 @ 各完成一次文本往返，另有一次 Markdown 往返；多账号不串号。
- [ ] 配对码绑定一次成功；配对前不放行任何人；错码限次与超时有可复现证据。
- [ ] 建连前被杀、落库后未发布、发布后未确认、`disconnect` 重连、重启后去重均有故障注入证据。
- [ ] 创建物的预置权限、是否需管理员审批或发布、主动发送是否可用有实测记录。
- [ ] nonce、设备码、Client Secret、token、`sessionWebhook` 与配对码不出现在日志、回执或配置。
- [ ] `crystal spec`、`crystal tool format --check`、ameba 0 issues、三平台 release build、
      `ruby tools/check_docs.rb` FAIL=0、`verify docs` 通过。
- [ ] 未使用真实凭据完成的条目明确标注「未验证」，不以源码阅读代替运行证据。

## 13. 工作包切片（M10.3，2026-12-19 入排）

1. **M10.3-WP1 Onboarding Provider、配置模型与探测**（#887，2.5–4 pd）：Provider、`DingtalkAccount`、Loader 校验、Landing 登记、探测。
2. **M10.3-WP2 Stream 长连接运行时**（#888，3.5–5.5 pd）：建连、`SYSTEM` / `CALLBACK` 处理、inbox 与 ACK 顺序、去重重放、TokenProvider。
3. **M10.3-WP3 出站**（#889，2–3.5 pd）：`sessionWebhook` 回复、`send_with_context` 取回、主动发送或降级。
4. **M10.3-WP4 Owner 配对码**（#890，1.5–2.5 pd）：配对状态、ingress 配对分支、绑定写入、生成与重发命令。
5. **M10.3-WP5 入口与文档**（#891，1.5–2.5 pd）：setup、`accounts create --qr`、零构建面板、spec 回写。
6. **M10.3-WP6 独立验收**（#892，2–3 pd）：真机、故障注入、安全核验与门禁增补。

依赖：#875（M10.2-WP1）→ WP1；WP1 与 #876（M10.2-WP2）→ WP2；WP2 与 #878（M10.2-WP4）→ WP3；
WP2 → WP4；WP1、WP3、WP4 → WP5 → WP6（均为原生 `blocked_by`）。

## 14. 裁决项

Maintainer 2026-12-19 指令「通过，排 M10」。Q1–Q10 取提案正文所列建议项；研判评论提请逐项拍板的
Q1、Q3、Q9 未另行指定，同样按提案建议落地，Maintainer 如需改动在裁决评论下追加说明。

| 编号 | 问题 | 落地口径 |
|---|---|---|
| Q1 | `source` 与扫码页品牌 | A：`source=sebas`；走不通或显示他方品牌时转来源登记，保留手工凭据降级 |
| Q2 | 创建物的能力边界 | 主动发送权限未预置时首版退到 `sessionWebhook` 回复 |
| Q3 | 默认访问策略 | B：一次性配对码，首个发出该码的单聊 `senderStaffId` 绑为本人 |
| Q4 | 接收模式 | A：仅 Stream Mode |
| Q5 | 首版消息范围 | A：文本 + Markdown |
| Q6 | 群聊 | 仅 @ 触发且默认关闭，显式配置后开放 |
| Q7 | 重复凭据 | 同 `client_id` 拒绝多账号，运行期单连接 |
| Q8 | 入口范围 | CLI 两入口同期；sebas-web 面板另卡 |
| Q9 | 与 #871 的先后 | M10.3 排在 M10.2 之后，复用其共享前置 |
| Q10 | 排期 | 纳入 M10 子期 M10.3，六包 13–21 pd；v0.8.0 仍以 M10 清零为准发版 |

## 15. 未验证与来源

- 本轮只做了未扫码的只读探测与源码阅读，没有完成真实扫码授权；`SUCCESS` 回包的完整字段未实测。
- `source=sebas` 的扫码页能否走通、页面显示谁的品牌未核实；注册端点无公开 API 文档页，
  可能灰度、限流或变更。
- 创建物的预置权限、是否需组织管理员审批或发布、可见范围与主动发送权限均未实测。
- 主动发送接口的字段与限流以官方文档为准，官方页面本轮未抓到正文。
- Stream 推送的 field 对应关系以[官方协议描述](https://open-dingtalk.github.io/developerpedia/docs/learn/stream/protocol)
  为准，在 M10.3-WP2 的 spec 中锁定；协议参照为
  [钉钉官方 OpenClaw 连接器](https://github.com/DingTalk-Real-AI/dingtalk-openclaw-connector)（MIT）。
