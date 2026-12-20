# development-plan M10.2 · 微信、QQ 与 Telegram 渠道接入（25–38.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.3 钉钉渠道](m10-dingtalk.md) ｜ [M10.6 /fork 斜杠指令](m10-console-fork-command.md)
> 契约：[weixin-qqbot-telegram-channel-onboarding.md](../../proposals/weixin-qqbot-telegram-channel-onboarding.md)；
> Proposal [#871](https://github.com/ShiningRay/sebas/issues/871) 已 accepted-design 并排入 M10。
> 期子卡 [#874](https://github.com/ShiningRay/sebas/issues/874)。

## 1. 范围与裁决

M10.2 新增 `weixin` / `qqbot` 两个 Channel，并为已有 `telegram` Channel 增加 Managed Bots
扫码创建；复用 #817 的 onboarding / Landing / vault 与 #692 的账号写命令，不另造配置写入路径。
Maintainer 2026-12-18 裁决「通过，排 M10」，契约 §12 十二项全取研判建议项。

- 范围（Q1=A）：微信先、QQ 随后，两个完整 Channel 都做；不做 onboarding-only。
- QQ 扫码（Q2=A）：未获 Tencent 书面许可前只交付手工 AppID/AppSecret 与开放平台创建指引；
  Crystal 独立实现扫码在获准后另行排期，不在本子期建包。connector 为 `UNLICENSED`，不复制、不分发。
- 验证码（Q3=A）：CLI 与 Web 共用 `onboarding.verify`，验证码只驻进程内存。
- 默认访问（Q4=A）：扫码者单聊 allowlist，群聊默认关闭；无平台创建者标识时不放行任何人。
- 消息范围（Q5=A）：首版只做文本闭环；媒体、语音、流式与按钮后续切片。
- QQ 创建语义（Q6=A）：网页创建 + 绑定已有 Bot；UI 与文档不得宣称 Sebas 内扫码新建。
- QQ 会话（Q7=A）：C2C + 群聊 @ 触发；guild/频道后续。
- 共享前置（Q8=A）：来源 account_id 传递、热更新 start、reload 回执、无 Binding 不落 front desk
  四项纳入本子期验收。
- Telegram（Q9=A / Q10=A / Q11=A / Q12=A）：自托管 manager bot；`credentials/credential_refs`
  兼容旧 `bot_token`；manager 绑定 `owner_user_id` + 每 owner 单活跃 attempt；
  Telegram 扫码要求 gateway 运行，CLI 委托 IPC。

非目标：Sebas 内新建 QQ 机器人、托管 pairing API、`wechat` 别名、媒体/语音/guild、
Node/Python sidecar、第二套账号写机制。

边界（Maintainer 2026-12-19 确认）：

- Web 侧只含后端命令与主仓零构建面板（`src/admin/web/static/`）；React 面板已迁至
  sebas-web（#853），不在本子期。
- 现有 M10-WP1–WP7 名称与卡不动，M10 标题不改。M10.2 的 Automation order 为 `[10, 2, n]`，
  排在无人值守恢复七包 `[10, 0, n]` 之后。
- v0.8.0 仍以 M10 清零为准发版，M10.2 九包因此都是发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #817 扫码 onboarding、#692 账号写命令 | 已交付 | 复用 `Provider` / `Flow` / `Landing` 与 `accounts create --qr`，不建跨期 blocked_by |
| M9 主线（已随 v0.6.0 收尾） | M10 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| E.1-16 微信 iLink 真机资格 | WP3 / WP4 / WP9 真机段前 | 用户侧：可扫码的个人微信与 iLink Bot 身份；`need_verifycode`、redirect、`context_token` 行为未实测 |
| E.1-17 QQ 测试机器人 | WP5 / WP9 真机段前 | 用户侧：AppID/AppSecret、C2C 与群聊 @ 权限；token 主机以测试 Bot 实测后固定白名单 |
| E.1-18 Telegram manager bot | WP7 / WP9 真机段前 | 用户侧：BotFather 建 manager 并开 Bot Management Mode；需科学上网环境（同 E.1-14） |
| QQ connector 书面许可 | 不在本子期 | 获准后另排 Crystal 扫码实现；未获准不实现、不分发 |

## 3. 工作包

### M10.2-WP1 共享 onboarding 扩展：verify 能力与 Landing 账号字段（2–3 pd，#875）

- 目标：不改 lark/wecom 现有行为，为共享 onboarding 增加可选的验证码提交能力，
  并让 Landing 按渠道登记账号元数据字段。
- 范围：`Provider#verify(code)` 与 `VerificationRequired` 状态；CLI 从 stdin 读 4–8 位数字；
  管理面 `onboarding.verify(attempt_id, code)`（复用鉴权与 attempt 单活，限次限速）；
  `LandingRequest.account_fields`、`CREDENTIAL_KEYS` 与重复身份检查按渠道登记；
  `binded_redirect` 的「本地 token 对应唯一账号」判定入口；`begin/poll/cancel` 响应保持兼容。
- 交付物：状态机与 Provider 扩展、verify 命令、Landing 扩展、spec（迁移、复位与限次、跨 attempt 拒绝、不落盘）。
- 依赖：无。
- 验收：lark/wecom 既有 spec 零改动通过；验证码不出现在日志、回执、answers.json 或配置；
  错误验证码达上限转 `failed` 且不写凭据；`src/` 改动均声明对应 `spec/`。

### M10.2-WP2 运行时共享前置：来源账号、热更新启停、reload 回执与 ingress 兜底（2–3.5 pd，#876）

- 目标：修复四项会被多渠道多账号放大的既有缺口，使「新增账号实际上线、回复回到来源账号、
  reload 失败可见、无 Binding 消息不串台」成为可验收事实。
- 范围：`Gateway#process_message` 向 `message.send` 显式传来源 `account_id`；
  热更新按「停止旧实例 → 注册新实例 → 启动新实例」执行，`start/stop` 幂等，旧 generation 的
  stop 不作用于新实例；落地回执新增 `ReloadFailed` 并保留 reload 错误摘要，不被 `Receipt#ok?` 吞掉；
  ingress 对无 Binding 的 `weixin` / `qqbot` 消息审计丢弃，不进入 front desk fallback。
- 交付物：来源账号传递与双账号回归、热更新启停修复、`ReloadFailed` 回执、ingress 兜底与 spec。
- 依赖：无。
- 验收：热新增账号后新 adapter 处于运行态且健康可见；同渠道两账号各收各的回复；
  reload 被拒或装配失败时回执不是 `accepted`；无 Binding 消息不触发 Agent。

### M10.2-WP3 微信配置模型与 iLink 扫码适配器（3–4.5 pd，#877）

- 目标：`weixin` 可加载、可校验，并能经 iLink 扫码绑定取得 `ilink_bot_id` / `bot_token` / `baseurl`。
- 范围：`WeixinAccount`（`bot_type` 固定 3、`bot_id`、固定 HTTPS 主机的 `api_base_url`、
  走 `credential_refs` 的 `bot_token`、同一 `ilink_bot_id` 单账号）；`CHANNEL_TYPES` 与 Loader 校验；
  iLink Provider 与契约 §5.1 状态映射；二维码编码 `qrcode_img_content` 的 URL，
  `local_token_list` 最多 10 个且不出日志；本地策略 8 分钟 / 1 秒 / 35 秒 / 刷新 3 次；
  redirect 只允许腾讯域名 HTTPS 白名单、fail-closed 且不写入账号；`binded_redirect` 幂等；
  `getconfig` 探测。
- 交付物：配置模型、Loader 校验、iLink 适配器、探测与 spec（状态映射、白名单拒绝、刷新上限、
  凭据缺字段、重复 bot id 拒绝）。
- 依赖：M10.2-WP1。
- 验收：模拟服务覆盖 §5.1 全部状态；非白名单 redirect 不发请求；刷新耗尽转 `expired` 不写 vault；
  探测失败回执「已保存、连接未验证」。真实扫码留 WP9。

### M10.2-WP4 微信运行时：长轮询、回复上下文、出站与恢复（4–6 pd，#878）

- 目标：微信文本消息完成「入站 → 路由 → Agent → 出站 → 恢复」闭环，崩溃后不丢不重。
- 范围：受监督 fiber 调 `getupdates`（35 秒超时，`get_updates_buf` 原样回传，空响应为心跳）；
  单轮写入顺序「同事务存原始消息、新 buf、`dispatched=false` → 发布 Bus → 确认后置 true」；
  `event_id = weixin:<account_id>:<message_id>` 及缺 ID 派生与隔离；uint64 字符串保真；
  只处理 `message_type=1`，`group_id` 记 unsupported；per-message `context_token` 加密持久化 + TTL；
  `ChannelAdapter#send_with_context(event_id, peer, account_id, …)`，不一致返回 `context_missing`；
  `sendmessage` 与 4000 字符分片 per-chunk outbox；启动与停止顺序；`ret=-14` 冷却、
  health=degraded、`reauthorization_required`；保留策略与删除账号清理；媒体只回「暂不支持」。
- 交付物：`src/channels/weixin/` 适配器、schema 迁移与仓储、`send_with_context` 扩展、
  恢复与故障注入 spec。
- 依赖：M10.2-WP2、M10.2-WP3。
- 验收：三类落库窗口注入均可恢复且不重复处理；`notifystart` 成功前不驱动出站；
  跨 peer 或跨账号发送返回 `context_missing`；秘密不进 Bus JSON 与 session_inputs。真实往返留 WP9。

### M10.2-WP5 QQ 渠道：配置、WebSocket 运行时与手工凭据路径（4–6 pd，#879）

- 目标：`qqbot` 以手工 AppID/AppSecret 接入，C2C 与群聊 @ 的文本消息闭环可跑、可恢复。
- 范围：`QqbotAccount`（`app_id` / `app_secret` 走 `credential_refs`，同一 `app_id` 单账号）；
  token 主机用测试 Bot 确认后固定白名单，失败不跨主机回退；`/gateway` 只接受官方 WSS 主机；
  OpCode 10 / 2 / 1 / 11 / 6 / 7 / 9，intents 只开 `GROUP_AND_C2C`，处理
  `C2C_MESSAGE_CREATE` 与 `GROUP_AT_MESSAGE_CREATE`；持久化 `session_id` 与最后已处理 `s`；
  不可盲重连错误码转显式失败，4008/4009 退避；`event_id = qqbot:<account_id>:<packet.id>` 及缺 id 派生；
  出站 `/v2/users/{openid}/messages` 与 `/v2/groups/{group_openid}/messages`（`msg_type=0`、`msg_seq`、
  回复带 `msg_id`）；`peer` 编码 `c2c:` / `group:`；`send_with_context`；探测以 Identify 收到 `READY` 为准。
- 交付物：配置模型、QQ adapter、持久化、探测与 spec（OpCode 状态机、Resume、错误码分流、去重、
  peer 编码、出站形状）。
- 依赖：M10.2-WP2。
- 验收：凭据缺字段与重复 `app_id` 装载期被拒；secret 不发往未验证主机；重连后先重放未投递消息；
  不可盲重连码不自动重试。真实 C2C 与群聊 @ 往返留 WP9。

### M10.2-WP6 Telegram 凭据模型与 manager bot 配置（1.5–2.5 pd，#880）

- 目标：为 `telegram` 引入命名凭据与 `credential_refs`，并让自托管 manager bot 可配置、可校验。
- 范围：`TelegramAccount` 新增 `credentials` / `credential_refs` 与可选 `bot_username`，
  读取优先级 `credential_refs > credentials > 旧 bot_token`；`token_ref` 仅 deprecated 兼容；
  装配前解析并入 `resolve_channel_credentials`；`telegram.manager_bot`（`token_ref`、`owner_user_id`，
  不进入 Registry/Binding）；`getMe` 校验 `can_manage_bots=true`，manager token 不得与账号 token 相同。
- 交付物：schema 与 Loader 改动、dual-read 迁移、manager 配置校验与 spec。
- 依赖：无。
- 验收：三形态均可加载且优先级正确，旧配置零改动可跑；manager 无管理权限、token 重复、
  `owner_user_id` 缺失时配置期报错；与 #848 的 source-only 轮换约定不冲突。

### M10.2-WP7 Telegram Managed Bots：manager listener、扫码创建与 token 轮换（3–4.5 pd，#881）

- 目标：一次 `/start` 配对后，用户扫 `t.me/newbot` 深链即可创建子 Bot，Sebas 自动取 token、
  落 vault、建账号并探测。
- 范围：独立 manager listener（不注册 Registry/Supervisor，独立 token 与 offset）；
  `begin` 生成建议 username 与深链（不写日志）；attempt 按 `manager_account_id + owner_user_id`
  持久化、每 owner 单活跃、只接受同 owner update；`getManagedBotToken` 后以 child token `getMe`
  校验 id；Landing 以 bot id/username 作 immutable identity；token 轮换走 rotate + reload；
  取消/过期、错误账号、无或多 attempt 的 update 进入隔离；扫码要求 gateway 运行，CLI 委托 IPC。
- 交付物：listener、Managed Bots Provider、attempt 仓储、Landing/probe 接线、token 轮换与 spec。
- 依赖：M10.2-WP1、M10.2-WP2、M10.2-WP6。
- 验收：非 owner 确认创建被忽略并审计；迟到 update 不建账号；identity 不一致不写凭据；
  轮换后按 bot identity 更新 vault 并热重载；gateway 未运行时手工路径可用。真实创建留 WP9。

### M10.2-WP8 入口与文档：setup、accounts create --qr、面板与运维排障（2.5–4 pd，#882）

- 目标：三个平台的扫码与手工入口、创建指引和文档齐备，用户不必读源码即可接入与排障。
- 范围：setup 渠道表新增微信与 QQ，Telegram 增加扫码分支与 manager 一次性配置引导；
  QQ「打开开放平台」链接与分步说明（只讲网页创建 + 绑定）；`accounts create --qr` 支持三平台并走同一
  Landing；零构建面板接入 `onboarding.verify` 与 `ReloadFailed`；`NetworkProber` 扩展；
  示例配置与运维排障文档；回写 `spec/05-multi-account.md`、`spec/09-admin-protocol.md`、
  `spec/10-security.md`。
- 交付物：setup 分支、CLI 扩展、面板改动、示例配置、文档回写与 spec。
- 依赖：M10.2-WP4、M10.2-WP5、M10.2-WP7。
- 验收：三平台入口共用同一 Landing；CLI 与面板的 verify 行为一致；
  文档与 UI 不出现「扫码新建 QQ 机器人」；回执与面板不回显秘密。真实入口走查留 WP9。

### M10.2-WP9 独立验收：故障注入、多账号、真机与 v0.8.0 门禁增补（3–4.5 pd，#883）

- 目标：对 M10.2 全链做独立验收，把证据并入 `m10-gate.md`，形成 v0.8.0 的渠道验收段。
- 范围：故障注入（微信三类落库窗口、`ret=-14` 冷却、QQ 断线与 Resume、manager 崩溃恢复）；
  多账号不串号与热更新启停；真机（微信扫码绑定含验证码 / redirect / 过期 / 取消 / `binded_redirect`
  与文本往返，QQ 一次 C2C 与一次群聊 @ 往返，Telegram 从 manager 引导到扫码创建与收发）；
  默认访问策略实测；SBOM 不含 `UNLICENSED` connector 且 MIT 声明完整；标准四条与三平台 CI；
  回写 `spec/14-roadmap.md`、`spec/15-risks.md` 与未验证项清单。
- 交付物：端到端与故障注入证据、真机记录、`m10-gate.md` 渠道段、文档回写、发布检查清单。
- 依赖：M10.2-WP8。
- 验收：契约 §10 十三项逐项有证据或明确标注「未验证」；M10.2-WP9 未过不得打 v0.8.0 tag。

## 4. DAG 与开工三闸

```text
#875（WP1）→ #877（WP3）；{#876（WP2）, #877} → #878（WP4）；#876 → #879（WP5）
{#875, #876, #880（WP6）} → #881（WP7）；{#878, #879, #881} → #882（WP8）→ #883（WP9，v0.8.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 九包均挂期子卡 #874，#874 挂 Proposal #871；父卡只聚合，不能替代依赖边。
- 只依赖本 milestone 内的包，不引入跨期回依赖；#817 与 #692 已交付，作复用基座。
- M10 排在 M9 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。
  WP1 / WP2 / WP6 无本期前置，不代表可越过 M8/M9 提前开工。

## 5. 期级门禁与发版

- 九包验收逐项进入 `m10-gate.md` 的 M10.2 段，契约 §10 十三项每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一秘密进入日志/回执/配置、无 Binding 消息进入 front desk、多账号串号、未知态盲重发，
  均判 No-Go。
- 真机未跑通的平台不得宣称可用；未实测项进入 §15 风险与 release notes。
- v0.8.0 使用 manual minor；M10 清零（含 M10.2 九包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- 微信 iLink 与 QQ 扫码端点可能灰度、限流或变更；`need_verifycode`、redirect、`context_token`
  与 baseurl 行为均未真机验证，WP3 / WP4 需按实况补齐。
- Telegram Managed Bots 契约来自官方引用摘录、SDK 类型与 Hermes 实现的交叉核实，未用真实 manager bot 验证。
- QQ token 主机在官方文档与 SDK 之间存在差异，未用测试 Bot 确认前不得上线。
- 长轮询与 WSS 的持久化、去重与恢复是新增自研面，三类落库窗口的故障注入必须锁住。
- WP8 / WP9 与 M10-WP7 同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；
  在途 M8 卡占用 `docs/design/spec/` 时 `claim` 报 scope 重叠，属并行限制而非元数据错误。
- 在途 M8.7-WP5（#825）持有 `src/platform/onboarding/` 等租约 scope；M8 未收口前 M10.2 不得提前开工。
