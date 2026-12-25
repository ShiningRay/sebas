# design.md §5 多账号设计（硬需求①）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§4](04-architecture.md) ｜ 下一节：[§6](06-session-memory.md)

## 5. 多账号设计（硬需求①专章：同渠道 N 账号并存）

### 5.1 账号生命周期

每个 Account 由一个**监督 fiber** 全生命周期管理：

```
注册(config) → connecting → online ⇄ backoff(指数退避重连) → disabled(用户停用)
                              │
                              └→ token 刷新失败 N 次 / 凭据失效 → degraded(告警+等待轮换)
```

监督 fiber 职责清单：

1. **连接维持**：长连接心跳 / IDLE 重发（email 每 ≤29 分钟，渠道笔记 c1）；断线指数退避重连（autobot 惯用法 5s→60s）。
2. **token 生命周期**：经 TokenProvider 缓存+临期提前刷新+失效重取（§5.3）。
3. **限流记账**：按 `(账号, 目标)` 维护 token bucket（§5.3.1）。
4. **事件入总线**：所有收到的消息/事件统一封装为带账号上下文的 InboundEvent。
5. **健康上报**：连接状态、token 状态、限流水位，经管理面可查（§9）。

**重复凭据检测**：同渠道同凭据的第二个账号注册时 **park（拒绝启动）而非进程崩溃**（Hermes：duplicate adapter 被 park，gateway 不退出）。

**账号运行态身份**（#844）：监督体内的健康态、重复凭据 parked 集与移除动作一律按复合键 `(channel_type, account_id)` 存取——跨渠道同名账号（如 email 与 lark 各一个 `main`）的健康读写、park 与移除互不串扰；移除账号同时释放其凭据指纹记录，删除后同凭据重注册不会被误 park。

**回复来源账号与热新增上线**（M10.2-WP2 #876，[weixin-qqbot-telegram-channel-onboarding.md](../proposals/weixin-qqbot-telegram-channel-onboarding.md) §7）：

- **回复不串号**：Gateway 三条回复发送路径（turn 终答、控制命令回执、未知命令回执）向 `message.send` 显式传来源 `account_id`——缺 `account` 时出站解析会取同渠道首个注册 adapter，同渠道双账号回复必串号；双账号回归钉死「各账号恰一次自己的回复」。主 turn 的 `message.send` 在解析账号后若与 `MessageSource.from_session_key` 来源 `(channel, account, peer)` 相同则返回 `self_send_blocked`（Permanent、不落 memo、不发送；Runtime 主循环 `ToolContext#auto_deliver_final_reply=true` 生效，gateway 自动投递 ctx 保持 false，异 peer/账号与内部会话键不受限），避免工具消息 + 自动投递终答双条。
- **热新增上线**：`Supervisor#register` 不自动 start 的既有口径保持，新增 `start_account`（单账号显式启动，重复 start 由适配器自守卫幂等）——email 热新增、telegram/messenger 热换新增分支在注册后显式启动；boot 路径仍由 `start_all` 统一启动。
- **世代隔离热换**：凭据轮换走 `replace_account(old, new)`——stop 锚定旧实例对象（迟到的旧代 stop 通知不作用于新实例）→ 摘除按对象身份清账 → 注册新 → 启动新，顺序即契约「停止旧实例 → 注册新实例 → 启动新实例」。
- **ReloadFailed 回执**：onboarding 落地回执新增 `reload`（`applied` / `failed` / `skipped`）与 `reload_errors`——配置已写盘但热更新未接受或适配器装配失败时错误摘要随回执透出，不被 `Receipt#ok?` 吞掉；`ok` 只代表落地（写盘），不宣称账号已上线。
- **owner-only 渠道闸**：非 solo 下无 Binding 的 `weixin` / `qqbot` 外部消息只能审计丢弃，不进前台接待 fallback；显式 `mode: solo` 由用户知情放开该闸（连同群聊路由与独占例外见 §3.5），未绑定消息也直达唯一 agent。
- **入口与文档**（M10.2-WP8 #882，同提案 §4/§6.1/§10）：setup 加 telegram 渠道与 manager bot 一次性配置引导（answers.json 只带 owner_user_id，token 经事务写 vault telegram/__manager__/bot_token）；qqbot 手工路径前置 QQ 开放平台分步说明（无扫码新建表述）；accounts create --qr 三平台同 Landing；NetworkProber 补 qqbot（getAppAccessToken → /gateway 两步）；零构建面板接入 onboarding.begin/poll/verify/cancel 与 reload 三态回执（验证码不回显不保存）。
- **Telegram Managed Bots：manager listener、扫码创建与 token 轮换**（M10.2-WP7 #881，同提案 §4/§6.5/§7）：独立 listener 不进 Registry/Supervisor（独立 token/offset 持久化，崩溃恢复）；attempt 按 manager+owner 单活跃 + managed_bot 去重 + 隔离审计（非 owner/无 attempt/畸形载荷不取 token 不建账号）；claim fail-closed（getManagedBotToken 失败或 child getMe 身份不一致不写半套凭据，成功回填 bot 身份经进程内单点交 vault）；Provider 深链 t.me/newbot/<manager>/<username>?name=（username 仅提示，按 owner 关联）；Landing telegram 登记（bot_token + bot_username）；探测只用 getMe；轮换走 rotate+reload 按 bot identity；CLI 按 Q12=A 提示走 gateway IPC，未运行保留手工路径；真机创建留 WP9。
- **Telegram 账号纳入 accounts 管理面**（2026-12-23）：
  - `AccountsService` 五渠道含 `telegram`；`list/get` 暴露 `bot_username`（非秘密身份，作为 `address` 展示）与 `api_base_url`。
  - `update` 可写字段限 `bot_username` / `api_base_url`；`create` 可带一次性 `bot_token`：仅经认证请求体提交，先写 vault 再落 `credential_refs.bot_token`，Loader 拒绝或写盘失败回滚 vault 快照，成功后触发热更新/重建，回执与日志不回显值；`credentials` / `credential_refs` 载荷仍拒绝。
  - 旧直写 `bot_token` 的首次 rotate 整组迁入 `credential_refs` 并删除 YAML 明文字段；`enable/disable/delete` 走配置开关与热更新。
  - Telegram 重建先摘旧 adapter 再 `register_telegram_adapter(start: true)`。扫码创建仍归 onboarding，不在 accounts 域另开写路径。
- **Telegram 凭据三形态与 manager bot 配置**（M10.2-WP6 #880，同提案 §3/§6.5）：`credential_refs > credentials > 旧 bot_token` 三形态 dual-read（`effective_bot_token`），新写只存 `credential_refs.bot_token`，`token_ref` 仅 deprecated 兼容不猜映射；telegram 并入 `resolve_channel_credentials`；`telegram.manager_bot`（token_ref + owner_user_id）不进 Registry/Binding——配置期静态校验 + 探测期 `ManagerProbe`（getMe can_manage_bots fail-closed）；manager token 不得与账号凭据指针重复；旧 bot_token-only 配置零改动可跑；manager listener 与扫码创建留 WP7。
- **QQ 渠道：配置模型与 WebSocket Gateway 手工凭据路径**（M10.2-WP5 #879，同提案 §3/§6.2(A)/§6.3/§6.4）：`qqbot` 进 `CHANNEL_TYPES`（`app_id` 同渠道唯一、`api_base_url` 白名单 HTTPS、`app_secret` 走 credential_refs）；GatewayAdapter 受监督 fiber——token（白名单校验先行，secret 不外发未验证域名）→ GET /gateway（WSS 返回值只接受官方主机）→ Identify（intents GROUP_AND_C2C）；session_id + last_seq 先落库再确认/发布（qqbot_sessions），重连续传；close code 分流 4004/4010/4013/4014/4914/4915 显式失败、4008/4009 退避；事件 qqbot_events 先落库（event_id UNIQUE 去重，缺 packet.id 派生哈希）→Bus→确认置 1；peer 编码 c2c:/group: 前缀隔离；uint64 字符串保真；出站 C2C/群聊 messages 端点 msg_type=0 + msg_seq + 4000 分片；探测三关失败回「已保存、连接未验证」；生产装配与 onboarding 渠道集合登记 qqbot；WSS 帧口抽象化（替身零网络），真实 WSS 连接与真机往返留 WP9。
- **微信运行时：长轮询、回复上下文、出站与恢复**（M10.2-WP4 #878，同提案 §5.2/§5.3/§7）：每账号受监督 fiber 长轮询 getupdates（35s 超时，空响应心跳）；get_updates_buf 不透明上下文原样回传；单轮写入同事务（原始消息+游标+dispatched=0）→发布 Bus→确认置 1，三类崩溃注入均可恢复不重复；只处理 message_type=1（群聊记 unsupported、未完成 item 跳过）；event_id=weixin:<account>:<message_id>（缺 ID 派生哈希，无则隔离区）；uint64 字符串保真；context_token 经 vault 加密持久化 24h LRU；send_with_context 三一致门（不一致 context_missing 不静默发）；出站 4000 字符分片 + per-chunk outbox 未知态不盲重发；启动 恢复→notifystart→补投→getupdates（notifystart 前出站闸关闭）；停止 abort→drain→notifystop；ret=-14 冷却 degraded、结束不自愈提示重扫；保留 7d/24h/7d、删账号立即清理；媒体回暂不支持。
- **微信配置模型与 iLink 扫码适配器**（M10.2-WP3 #877，同提案 §3/§5.1/§5.3）：`weixin` 进 `CHANNEL_TYPES`（装载期校验 bot_type=3、bot_id 同渠道唯一、api_base_url 白名单 HTTPS、bot_token 走 credential_refs）；iLink Provider 状态映射——scaned 未确认不写凭据、scaned_but_redirect 白名单外 fail-closed 且只切本次轮询主机、binded_redirect 报错提示选择已有账号、confirmed 三字段齐全才进 Landing；二维码只编码 qrcode_img_content URL、local_token_list ≤10 不进日志；本地策略 8 分钟/1 秒/35 秒/3 次刷新；探测用 getconfig 只读握手（失败回执「已保存、连接未验证」）；真机扫码绑定留 WP9。
- **钉钉配置模型、设备授权 Provider 与连接探测**（M10.3-WP1 #887，[dingtalk-channel-onboarding.md](../proposals/dingtalk-channel-onboarding.md) §3–§5/§9）：`dingtalk` 进 `CHANNEL_TYPES`，`DingtalkAccount` 仅 Stream（无 mode/receive）；`client_id` 是非秘密身份字段且同渠道唯一，Loader 拒绝重复账号，`client_id`/`client_secret` 均经 `credential_refs` 指向 vault；`Dingtalk::Provider` 串联 `init(source=openClaw)` → `begin(nonce)` → `poll`（2026-12-23 起 `source` 临时取官方文档已支持的 `openClaw`，回显规范化为 `OPEN_CLAW`；未登记的 `sebas` 实测 URI 不带 source、回落默认页，定制 source 需联系钉钉小二登记），WAITING/SUCCESS/FAIL/EXPIRED 映射现有 PollStatus，SUCCESS 缺任一凭据拒绝写半套，FAIL 的 `fail_reason` 脱敏后进回执 detail，creator 恒 nil，注册端点仅 `oapi.dingtalk.com` HTTPS；Landing 登记 dingtalk、creator=nil 不生成绑定并提示尚待配对；`NetworkProber` 的 dingtalk 分支走 accessToken → users/me → 一次 connections/open 握手（不建长期连接），失败回执「已保存、连接未验证」；入口接线、Stream 运行时与真机验证分别留 M10.3-WP5、WP2、WP6。
- **钉钉 Stream 长连接运行时**（M10.3-WP2 #888，同提案 §6/§8）：`Dingtalk::StreamAdapter` 每账号一条受监督 fiber，每次 start 独立 generation（旧 fiber 的 stop/会话/健康更新不影响新实例）；每次建连 `POST https://api.dingtalk.com/v1.0/gateway/connections/open` 取新 endpoint/ticket，只接受官方 WSS 主机；`SYSTEM` ping 回 `opaque`，`disconnect` 后退避重连并重取 ticket；`CALLBACK` 先落 `dingtalk_inbox`（`event_id` UNIQUE，`msgId` 去重跨重启有效；`sessionWebhook` 只进加密 vault，raw 递归脱敏且非法输入 fail-closed，`dispatched=0`）→ 提交后按帧 `headers.messageId` ACK → 发布 Bus → 置 `dispatched=1`；启动/重连分页补投全部未投递行（同一 `event_id`），并启动/周期清理过期 webhook 与 7 天原始行（清理失败保留标记重试）。入站归一：`conversationType` 1/2 映射 `c2c:`/`group:` peer，群聊仅 `isInAtList=true`；新增 `Common::DingtalkTokenProvider`（accessToken 缓存/提前刷新/失效重取，适配器透传 token 快照）。网关装配、消费者确认钩子与真实往返留后续卡。
- **共享 onboarding 二次验证码与账号字段**（M10.2-WP1 #875，同提案 §4）：`Provider` 新增可选`verify_capable?` / `verify(code, state)`（缺省不支持——lark/wecom poll 永不回新状态），状态机新增`PollStatus::VerificationRequired` 与 `Phase::VerificationRequired`：poll 回该状态暂停自动轮询，管理面 `onboarding.verify(attempt_id, code)`（4–8 位数字；复用 attempt 单活与鉴权；相位闸+互斥预留保证并发提交单次生效）受理后回 polling 续跑，平台判错误码停留复位并计数（attempt 内连错3 次转 `failed` 且不写凭据，5s 提交限速窗口拒收不计数）；CLI setup 同路径从 stdin 读码。验证码只在进程内存校验路径流转，不进日志/回执/配置。`LandingRequest.account_fields`：平台返回的非秘密元数据按渠道白名单（`ACCOUNT_FIELD_KEYS`，lark/wecom 现版空集行为不变）登记后并入账号结构字段，未知键/空值整单拒绝；`Landing.binded_redirect` 提供「本地 token 恰对应一个账号」的幂等判定入口（零/多候选 ambiguous 不猜测身份）。
- **结果对账与幂等写恢复**（M10-WP5 #833，[unattended-recovery.md](../proposals/unattended-recovery.md) §11）：工具可选覆写 `reconcile` 返回 `applied / not_applied / unknown` 三值与脱敏证据——`applied` 记证据并派发新 Attempt 继续（外部按稳定键去重，不双发）；`not_applied` 仅在原重试条件满足（transient 可恢复）时派发重试该动作，不跳过后续；`unknown`/无能力按 Q6 进入 `waiting_user` 不自动重放。`RecoveryDecision` 扩「明确声明幂等（effectful + 稳定键）+ 可恢复错误」开放自动重试（无键 effectful 仍 fail-closed）。对账引用执行时同源展开的幂等键，Attempt 间逐字稳定。

**管理面账号写命令与账号级开关**（M8.8，#846–#849；M8.8-WP5 #850 核验后回写）：账号生命周期增加两个配置级字段与一条管理面写路径——

- `enabled`（账号级开关，缺省 `true`）：`accounts.disable` 置 `false`（适配器协同摘除、`health=disabled`、`bound=false`），`accounts.enable` 置回 `true` 并重建适配器；凭据不完整时 `enable` 报 `precondition_failed`（提示先 `rotate-credential`），重复 enable 幂等返回 `applied=false`。
- `allow_missing_credentials`（Q4，缺省 `false`）：`accounts.create` 建号时强制写入 `true` 且不接受 `credentials`/`credential_refs` 载荷——凭据补齐只走 `rotate-credential`（[10-security.md](10-security.md) §10.2 source-only）。带此标记的账号 Loader 跳过凭据完整性校验（结构校验仍生效），`health=missing` 直到凭据组补齐；旧配置（无此字段、凭据齐全）零改动可加载。
- 生命周期总图：`create`（Q4，`missing`，不启动适配器）→ `rotate-credential` 补齐 → `bound`（按 `enabled` 装配）→ `disable`/`enable` 开关 → `delete`（binding 引用 → `409 conflict_account` 带 `referenced_by`；成功则配置行移除 + 运行态摘除 + 事件环清空，vault 命名空间 `keyring:<channel>/<account_id>/*` 不自动清理并显式警告）。
- 双键身份在写命令中同样成立：`(channel, account_id)` 不可作为可更新字段（更新载荷含身份键/禁改键一律 400），跨渠道同名账号的 rotate/status/delete 互不影响（E2E 实证：email/qa 与 lark/qa 并存互不串扰）。
- 命令形状与错误口径详见 [09-admin-protocol.md](09-admin-protocol.md) §9.2「账号域」。

**渠道枚举**（`channel_type`）：`email` / `wecom` / `lark` / `telegram` / `tui`。前四者对应有外部适配器与凭据的渠道（§5.2 两形态 + 单向出站 webhook）；`tui` 是 M6.5 对话式 TUI 引入的本地渠道（M6.5-WP4 已落地：`src/platform/config/schema.cr` 的 `CHANNEL_TYPES` 已登记 `tui`，`binding.channel: tui` 通过配置校验；适配器在 `src/channels/tui/bridge.cr`）：

- 无外部 adapter、无渠道凭据、无公网端口——传输走本机 NDJSON over IPC（IPC 连接本身的 `hello` 握手 token 不算渠道凭据）（[09-admin-protocol.md](09-admin-protocol.md) §9.1 入口 A）；
- 复用同一条对话链路：binding 路由 → scheduler 持久 admission → pool → agent，审批闸、审计 ledger、崩溃恢复与幂等三件套与其它渠道同构；
- 会话键仍由 `Agents.session_key(agent_id, account_id, channel_type, peer)` 派生，`channel_type="tui"` 不会污染既有渠道的会话命名空间；
- 帧契约见 [09-admin-protocol.md](09-admin-protocol.md) §9.2「TUI 对话」行，设计正文见 [tui-conversational-console.md](../proposals/tui-conversational-console.md)。

### 5.2 接收侧两形态归并

每渠道适配器实现为以下之一（渠道笔记结论速览：接收侧归并为两种形态）：

| 形态 | 适用 | 共性机制 |
|---|---|---|
| **长连接型**（出站连接，免公网） | 企微智能机器人长连接、飞书 WebSocket、IMAP IDLE | 通道建立时已认证+加密；心跳/重连；事件仍须按 id 排重（超时重推） |
| **回调型**（入站 HTTP，需公网） | 企微自建应用回调、飞书 webhook | 验签/解密 + challenge + 排重 + 秒级响应（异步处理） |

- **个人部署优先长连接**（两家官方均为 AI 助手场景提供该形态；渠道笔记设计启示 2）。
- 回调型平台共享**同一个 HTTP 监听器**，按 URL 前缀 `/cb/<channel>/<account_id>/` 路由到对应账号 adapter，各账号用自己的 secret 验签；**无对应 adapter → 404，验签失败 → 401/403（fail-closed）**（Hermes port-binding 型平台接线方式：`/p/<profile>/` 前缀路由模式的移植）。
- 另有第三类**单向出站 webhook**（企微群机器人、飞书自定义机器人）：只有 send，作为低敏通知的轻量出站通道。

### 5.3 TokenProvider 统一抽象

三渠道 token 生命周期同构（渠道笔记：每账号独立 secret → ~2h token → 缓存 + 提前刷新 + 失效重取），统一为一个凭据管理器：

```crystal
abstract class TokenProvider
  # 返回有效 token：缓存命中直返；临期(如剩余<30min)提前刷新；
  # 上游报失效(force 401/错误码)时重取一次并重放请求
  abstract def token : Token        # Token = {value, expires_at}
end
```

渠道差异吸收在子类：

- **企微**：`gettoken(corpid, corpsecret)`，`expires_in` 7200s；有效期内重复获取返回**相同 token**；企微可能**提前使 token 失效**，须实现失效重取；缓存按 `(corpid, agentid/secret)` 区分（渠道笔记 a4）。
- **飞书**：tenant_access_token（Client Credentials），最长 2h 以 `expires_in` 为准勿硬编码；剩余 >30min 重复调用返回同一 token；新版 JWT 格式长度增加，缓存/Header **预留 4KB**（渠道笔记 b3）。
- **Email**：每账号独立 OAuth refresh token；access token 过期时 XOAUTH2 失败→刷新→重认证连接（渠道笔记 c5）。

#### 5.3.1 限流桶（按 `(账号, 目标)` 建桶）

| 渠道 | 限流事实（渠道笔记） |
|---|---|
| 企微应用消息 | 同一成员 **30 次/分钟、1000 次/小时**（超出直接丢弃不下发）；基础频率每企业单 API 1 万次/分 |
| 飞书 | 复合频控任一上限触发即限流（HTTP 429）；发送消息对同一用户/同一群 ≤ **5 次/秒**；官方建议避开整点/半点 |
| Gmail | 单账号 **500 封/日**（触发限流封 1-24 小时） |
| 企微群机器人 | 20 条/分钟；超限 45009，第三方实践建议等 ~65 秒重试 |
| 飞书自定义机器人 | 单租户单机器人 100 次/分钟、5 次/秒 |

实现：每 `(account_id, target)` 一个 token bucket，发送前置检查，超限排队/退避；触发上游限流错误码（如企微 45009、飞书 429/230020）时记录并冷却。

### 5.4 Email 渠道接入方案

**路线裁决（2026-11-26，E.1-4 / #23）**：Gmail 账号**继续走应用专用密码 + IMAP IDLE / SMTP**，不迁 Gmail API。依据：单账号个人规模下 IDLE 满足「秒级到分钟级」到达；切 API 要么上 `watch` 推送（需 GCP 项目 +
OAuth 同意屏 + Pub/Sub 拓扑），要么改用 `history.list` 轮询（仍需 GCP + OAuth，只是免 Pub/Sub），
两条都比现在多一层凭据面与运维；M0 已用真实 Gmail 邮箱跑通收发（#20、PR #230）。Gmail API 作为**存档备选**保留，切换条件见本节末。

**接收**（长连接型，见 §5.2）：

- **IMAP IDLE 常驻**（RFC 2177）：一次 IDLE 只监听一个文件夹（默认 INBOX）；**「发出 IDLE → DONE 收尾完成」全程 ≤29 分钟**，即提前 `29 分钟 − 收尾期限` 主动 `DONE`，收尾时间算在窗口内（RFC 2177 建议；RFC 3501 §5.4 要求服务器 autologout ≥30 分钟）；NAT/中间设备可能掐断空闲 TCP，需应用层心跳与重连；重连后重新 SELECT，UIDVALIDITY 变化须作废旧游标并重建基线。
- **兜底轮询**（与 IDLE 并存）：独立 watchdog 每 **5 分钟**用**短连接**执行 `SELECT` + `UIDNEXT` 比对（必要时 `SEARCH UID <last+1>:*`），有新增即触发一次补收。短连接不复用 IDLE 连接，单账号占用 2 条（IDLE 1 + 轮询 1），在 15 连接上限内；IDLE 正常时轮询只是两条极小命令。
- **假活判定**：一个 IDLE 窗口内（≤29 分钟）未收到任何服务器响应（含 `OK` 收尾）即判连接假活，主动断开重连，不等 TCP 超时。
- **重连退避**：指数退避 **5s → 10s → 20s → 40s → 60s 封顶**，成功 SELECT 后重置；带 ±20% 抖动，避免多账号同拍重连。
- **游标**：首连以 `UIDNEXT - 1` 为基线（历史视为已读）；同 UIDVALIDITY 重连续用游标补收断线窗口；UIDVALIDITY 变化作废旧游标。

**认证**：basic auth 已死——Gmail 2025-03-14 起、Exchange Online 2022-10-01 起、
Outlook.com 2024-09-16 起 IMAP/POP/SMTP 密码登录停用（渠道笔记 c2/c3/c4）。本路线用**应用专用密码**
（Gmail，需账号开启两步验证）；XOAUTH2（`base64("user=<email>\x01auth=Bearer <token>\x01\x01")`）为升级路径，切 Gmail API 时一并启用，本轮不作为必需项。

**主机与端口约束**（当前实现）：`schema` 的 `smtp` 段只有 `port` / `tls`，**没有 `host` 字段**，
适配器把 `account.platform` 同时当 IMAP 与 SMTP 主机（[adapter.cr](../../../src/channels/email/adapter.cr) 的
`@smtp_host = smtp_host || account.platform`）。Gmail 的**规范 SMTP 主机是 `smtp.gmail.com`**，故这里只能依赖非规范组合，实测结果如下：

| 组合 | 结果 |
|---|---|
| `imap.gmail.com` + `465`/`implicit` | 可用但**非规范**：该主机的 465 是 SMTPS，实测全链路收发通过（#20、PR #230）；Google 未承诺此行为，可能随策略变更失效 |
| `imap.gmail.com` + `587`/`starttls` | **不可用**：587 出示 `smtp.gmail.com` 证书，TLS 校验失败（实测） |
| `smtp.gmail.com` 作 platform | 不可用：IMAP 993 连到 `smtp.gmail.com` 失败 |

结论：本轮按「单主机 + 465/implicit」交付，但这是**已知欠账**——正确解是新增 `smtp.host` 字段
（默认回退到 `platform`），Gmail 配 `imap.gmail.com` + `smtp.host: smtp.gmail.com` + `465/implicit`。该改动需同步 `examples/config.example.yaml` 与 loader 校验，列入差距表。

**多账号要点**（渠道笔记 c5）：Gmail 每账号同时 **15 个 IMAP 连接**上限（含全部后台连接——
**来源为第三方引用，渠道笔记标注未验证**）；每账号独立凭据与连接；统一连接池 + 每账号并发上限，避免多组件对同一账号各开多连接。

**已知边界**（如实列）：

- Gmail IMAP IDLE 推送不可靠为社区长期报告，本项目**未实测**（渠道笔记 c1、§15.1.2）；兜底轮询与假活判定即为此设——**两项已于 2026-12-10 补齐（#239）**，指数退避已补齐（2026-12-06）。
- 轮询间隔 5 分钟只在**轮询成功**时成立：IDLE 静默失效且轮询本身失败（网络、认证、服务端异常）期间没有任何到达保证，恢复后按退避重试；5 分钟不是无条件延迟上界。
- 进程重启后游标不持久：首连以 `UIDNEXT - 1` 重建基线，**停机窗口内到达的邮件不补投**（持久化游标与停机补收未实现）。
- 只监听 INBOX；其他文件夹/标签需多连接或轮换。
- 应用专用密码依赖两步验证，Google 账户安全策略可致其失效（#20 实测遇到过一次）。
- 发送限额：500 封/日（超限封 1–24 小时）；第三方 IMAP 客户端另有约 100 封/24h 的更低口径（未逐字核对，渠道笔记 c2）。
- 配置项 `receive` 的 `gmail-api` 值**尚无实现**，loader 已改为 **fail-closed 拒载**（2026-12-10，M8.1-WP7 #240）：报错提示改用 `imap-idle`，不再静默降级；实现 Gmail API 路线时须同时放开该校验。

**设计口径与当前实现的差距**（截至 2026-12-06）：

| 机制 | 设计口径 | 实现状态 |
|---|---|---|
| IDLE 定期重发 | ≤29 分钟 | **已实现（2026-12-10，#239）**：整个 IDLE 窗口由 `idle_poll`（默认 29 分钟）的 deadline 控制，`set_read_timeout` 每次按剩余时间收紧；静默连接不再拖到 30 分钟 |
| IDLE 整体截止时间（idle deadline） | **从发出 IDLE 到完成 `DONE` 收尾的全程 ≤29 分钟**：到 `29 分钟 − 收尾期限`（如 30 秒）即主动 `DONE`，把收尾时间算进窗口 | **已实现（2026-12-10，#239）**：`idle` 用 `Time.instant` 计总时长，`window = idle_poll − idle_finish_timeout` 到点主动 `DONE`；服务器持续发 `* OK` 也不能把窗口拖过 29 分钟 |
| IDLE 收尾（`DONE` 后等标签响应）的独立期限 | **单独的**收尾期限（如 30 秒）：到点未收到标签响应才关连接重连 | **已实现（2026-12-10，#239）**：`finish_idle(tag, finish_timeout)` 有界等待——收到标签响应按原规则重发 IDLE，超时则记 error、置连接不可用、由调用方断开重连，不在原连接重发 |
| 断线补收、跨重连游标、UIDVALIDITY 重建 | 有 | 已实现（PR #230） |
| 兜底轮询 5 分钟 | 有 | **已实现（2026-12-10，#239）**：`poll_loop` 每 `poll_interval`（默认 5 分钟）用短连接比对 `UIDNEXT`，有新邮件才 drain；失败只记 debug，不改 health、不触发退避 |
| 假活判定 | 有 | **已实现（2026-12-10，#239）**：整窗零响应（无 untagged、`DONE` 无 tagged OK）判假活，`health = "backoff"` 后重连；有响应但收尾超时只重连、不退避 |
| 指数退避 5s→60s | 有 | **已实现（2026-12-06，退避部分）**：`ReconnectBackoff` 按 5s→10s→20s→40s→60s 递增、±20% 抖动、`SELECT` 成功后重置；连接/会话失败统一走该退避，日志记录本次实际等待。顺带修复登录被拒时半开连接未关闭的问题（每轮重试泄漏一条 TCP/TLS，撞 Gmail 15 连接上限） |
| SMTP 独立主机配置（`smtp.host`） | 本轮补记 | **已实现（2026-12-10，M8.1-WP7 #240）**：`SmtpConfig#host` 可选，适配器按 `smtp.host → platform` 回退解析；TLS 证书按实际连接主机名校验，`587`/`starttls` 可用 |

以上差距表中 IDLE 侧四项已随 M8.1-WP6（#239，2026-12-10）落地，指数退避已随 E.1-4 回写补记；
SMTP 独立主机配置与 `gmail-api` fail-closed 已随 M8.1-WP7（#240，2026-12-10）落地，差距表全部清零（Gmail API 路线本身仍待单独裁决）。

**切换 Gmail API 的触发条件**（满足任一即重开 E.1-4；第 1、3 条要先补齐上文差距表的三项实现，
否则量不到真实基线）：

1. 真实 Gmail 账号上「IDLE + 兜底轮询」在连续 7×24 内漏收 ≥1 次，或到达延迟 P95 > 5 分钟；
2. 需要低延迟监听 INBOX 之外的文件夹/标签（IDLE 单连接单文件夹，多标签要多连接）；
3. 单个 Gmail 账号的连接数需超过 15（IDLE + 轮询默认 2 条，余量给多文件夹监听与其他组件）；
   多账号并存时按**每账号**计，不因账号数增加而互相挤占；
4. Google 收紧或取消应用专用密码 / IMAP 访问（政策变更或实测不可用）；
5. 需要 Gmail 语义能力（`historyId` 增量同步、`threadId`）或受限 scope 合规要求；
6. GCP 项目与 OAuth 凭据已就绪，边际成本低于维持 IDLE 兜底（`watch` 推送另需 Pub/Sub 拓扑）。

切换时清单（两条子路线二选一，`watch` 推送优先、`history.list` 轮询作降级）：GCP 项目 + OAuth 客户端；
受限 scope 最小集（`gmail.readonly` + `gmail.send`，优先于完整邮箱 `https://mail.google.com/`）；
`watch` 路线另需 Pub/Sub topic + 订阅 + `users.watch` 续期（官方上限 7 天）；refresh token 入 vault；`receive: gmail-api` 接线，并同步放开 loader 的 fail-closed 校验（该拒载已由 #240 先行落地）。

#### 5.4.1 入站正文规范化与 `message.raw` 边界（M12.3-WP1–WP3）

- **email 正文边界**：`content`/转录只放渠道边界解码的可读文本：递归 MIME（深度 16/部件 256）、部件级 CTE/charset 与 RFC 2047；`text/plain` 优先，否则 `extract_html` 提取文本（空不回退 HTML）；附件仅元数据、不内联 base64；正文 ≤16 KiB、清单 ≤64 项、总 ≤24 KiB（UTF-8 边界截断带 `[body truncated: ...]`）；未知 charset/非法字节 scrub U+FFFD + 首行 `[mail charset ...]` 标记，不丢信；其它渠道另案。
- **上限与预检**：`inbound_raw.max_message_bytes` 兼作取信/解析/留存上限；`ImapClient` 先读 `RFC822.SIZE`，超限或缺失绝不发 `BODY.PEEK[]`，只取 FROM/SUBJECT/DATE/MESSAGE-ID/IN-REPLY-TO 生成带 `[mail size precheck]` 的合法 UTF-8 头部占位并照常推进游标/投递（不写原件/索引）。
- **留存提示**：原件默认不落盘；启用后仅当 adapter 在推进游标前成功写出原件，正文末才追加来源生成的 `[mail raw retained: event_id=<id>; use message.raw to read it]`；关闭/超限/写盘失败不出现提示，原件不自动进 Prompt。
- **`message.raw` 边界**：`Tools.default_registry` 基础面可见、普通 agent 按 `tools.allow` 裁剪，前台档/Fork 只读默认不可见；只按 `ToolContext.session_key` 读取当前会话留存：未知/跨会话 `event_id` 为 `not_found`（不泄露存在性），传不同 `session_key` 为 `scope_denied`，关闭/到期/清理后/缺失为 `raw_unavailable`；安全细节见 [§10](10-security.md) §10.9。

### 5.5 企业微信（WeCom）接入方案

**主推：智能机器人（AIBot）长连接**（官方为 AI 助手场景设计；渠道笔记 a2）：
- `cmd=aibot_msg_callback` / `aibot_event_callback`，**明文推送、无需解密、免公网 URL**；多媒体资源每个下载链接对应唯一 `aeskey`（不同于统一 EncodingAESKey）。
- 天然支持一台机器同时维持**多个企业/多个机器人**的连接（渠道笔记 a5）。
- 回复：回调中透传 `headers.req_id` 回复。
- 注意：`from.userid` 创建者非超管时为**加密 userid**，需经应用接口转换。

**备选：自建应用回调**（渠道笔记 a1）：
- 验签：`msg_signature = SHA1(字典序排序(token, timestamp, nonce, encrypt))`。
- 解密：AES-256-CBC；`AESKey = Base64_Decode(EncodingAESKey + "=")`（43 字符→32 字节）；IV 取 AESKey 前 16 字节；PKCS#7 填充至 32 字节倍数；明文布局 `random(16B) + msg_len(4B 大端) + msg + receiveid`。
- **校验 `receiveid`(corpid) 防跨企业回调混串**——多企业账号并存的天然隔离锚点（回调按应用配置 URL，多应用可指向同一端点，按报文应用/机器人标识路由）。
- 时序硬约束：GET 验证 **1 秒内**回显明文；POST **5 秒内**响应否则断开重试（**总共 3 次**）；回调可能重复，按 **msgid 排重**；官方建议「立即应答、业务异步处理」——本平台回调 fiber 只验签+落库+入总线即返回。
- **Crystal 生态事实**：无官方加解密库，需自实现 AES-CBC + SHA1 + Base64（OpenSSL 绑定，工作量可控），并加对称测试（对照官方库向量，渠道笔记 a1/设计启示 5）。

**出站注意**：应用调用服务端 API 的出口公网 IP 必须配**企业可信 IP**（否则 60020）；已认证企业先配可信域名才能配可信 IP；**多账号平台的出口 IP 是共享资源**，IP 变更须同步更新各应用配置（渠道笔记 a6）。

**主动发消息**：`POST /cgi-bin/message/send`，agentid 必填，touser 最多 1000 人（渠道笔记 a7）。智能机器人主动发消息接口本轮调研**未逐页核对**（渠道笔记未验证 #3），实现前需补研。

**生产接线（M8.1-WP2 #232，2026-12-12）**：回调分发与热更新由 §5 之外的管理面完成（`/cb/wecom/<account>`
路由 + `spawn_messenger_channels`/`reapply_wecom_accounts`），本卡补齐三处断点——
① 入站外层是 **XML 密文信封**（`<xml><Encrypt><![CDATA[..]]></Encrypt></xml>`），不能只按 JSON 解析；
② 出站 `send` 实装 `message/send`，`access_token` 由账号 `corpid + secret` 经 `TokenProvider` 换取并缓存，
过期（40014/42001）失效重取、60020（可信 IP 未配）映射为带账号 id 的 typed error（错误串不含 secret）；
③ 配置校验 app-callback 凭据集增 `secret`（装配期 fail-loud），新增可选 `api_base_url`（反代/测试 mock）。
幂等键沿 `SendRequest.idempotency_key` 透传为 `X-Idempotency-Key`。真机联调仍依赖 #21（企业可信 IP/应用配置）。

**限流与排重（核实引用，M8.2-WP2 #144）**：群机器人 webhook 形态单租户单机器人 **20 条/分钟**，
超限报 `45009`（`api freq out of limit`），本地滑动窗口限流 + 触发后约 65 秒再试；应用消息
`message/send` 的精确阈值官方未公开（未核实，实现期以 `45009` 为退避信号）。回调最多重试
**3 次**、重试与并发投递都可能重复，排重键为 **`msgid`**；长连接形态复用同一键
（`wecom:msgid:<account>:<msgid>`），两形态共享去重面。引用：
`docs/design/research/channels-wecom-lark-email.md` 企微条目（官方社区回复与 45009 实践）。

**配置入口与 Loader 同源（#818，2026-12-15；M8.7-WP3 #822 增 `bot_id`）**：`src/platform/setup/channel_accounts.cr` 的援引表
按 `mode` 分流——`app-callback` 要 `corpid/agentid/token/aes_key/secret`；`aibot-longconn` 的凭据组为
`bot_id`/`corpid` 二选一 + `aibot_secret`：扫码新写路径一律落 `bot_id`（企微智能机器人
`query_result` 返回的 `bot_info.botid`，`Landing` 凭据形状精确匹配 `{bot_id, aibot_secret}`），
手工路径仍按 `MODE_CREDENTIALS` 问 `corpid`；`Loader#validate_wecom_account` 对 aibot 形态按组校验
（`bot_id` 或 `corpid` 任一在即过，皆缺报 `credentials.bot_id or corpid is required`），
`Channels::Wecom::AibotLongconnAdapter` 取 bot id 先读 `bot_id`、缺失回落 `corpid`
（凭据指纹随 `bot_id` 变化），旧配置零改动可加载；`credential_refs` 键名随所写凭据走
（扫码账号 `bot_id`、手工账号 `corpid`）。
字段表同理（`MODE_FIELDS`：aibot 形态不问 `callback_path`）。向导只问所选形态的项，
默认值只有 `CHANNEL_DEFAULTS` 一处来源。`ChannelAccount#credential_refs` 仍按凭据全集序列化
（已提供即写出、不按形态裁剪），否则切换 mode 会静默丢引用；「还缺什么」由 `missing` 判定。
两边同源由 `spec/platform/setup/channel_config_spec.cr` 的两种形态联调用例守着——向导产出的
YAML 必须自己过 `Loader.load`。

### 5.6 飞书 / Lark 接入方案

**主推：WebSocket 长连接**（渠道笔记 b1）：
- 只需本机能访问公网，**无需公网 IP/域名/内网穿透**；内置加密与鉴权（无需验签/解密）。
- **硬限制（官方「注意事项」）**：仅支持**企业自建应用**（商店应用只能 Webhook）；收到消息须 **3 秒内**处理完成且不抛异常否则超时重推（按**事件 id** 排重）；**每应用最多 50 个连接**；推送为**集群模式、不支持广播**——同一应用多 client 部署时每条消息只由随机一个 client 收到（单机平台无碍；**横向扩展受限**，见 §15）。
- 3 秒约束同企微回调的应对：回调/长连接 fiber 只做验签+落库+入总线，业务异步处理（与企微「立即应答」同构）。

**备选：Webhook 回调**：URL 校验 challenge；签名校验（推荐）`X-Lark-Signature = sha256(X-Lark-Request-Timestamp + X-Lark-Request-Nonce + encrypt_key + body)`；配 Encrypt Key 后密文推送需解密；不配时仅有明文 Verification Token 比对，官方自评「安全性低」（渠道笔记 b1）。

**多账号要点**：
- **每租户各建一个自建应用**（多组 `app_id/app_secret` 并存，单进程分别取 token）——个人平台多飞书账号的最简路径（渠道笔记 b2）；商店应用（ISV）模式不采用（本轮未展开）。
- **base_url 必须入账号配置**：飞书 `open.feishu.cn` / Lark `open.larksuite.com`，用错报 `1000040351 Incorrect domain name`；**飞书与 Lark 是不同主体运营的独立产品，账号体系完全不互通**（渠道笔记 b4）——渠道类型统一为 `lark`，`platform` 字段区分。

**生产接线（M8.1-WP4 #234，2026-12-12）**：`receive: ws-longconn` 已实装
（`src/channels/lark/ws_longconn.cr`），逐帧按官方 Go SDK 核对：
① 建连前 `POST {domain}/callback/ws/endpoint`（body `AppID`/`AppSecret`）换 `data.URL`(wss) 与
`ClientConfig.PingInterval`（缺省 120s）；**只连下发地址、不跟随重定向**；
② 二进制帧为 protobuf `pbbp2.Frame`（`SeqID`/`LogID`/`service`/`method`/`headers`/`payload`），
控制帧 `type=ping` 回 `pong`，数据帧 `type=event` 处理完回同帧（`biz_rt` + `{"code":200}`）；
③ 入总线即回执（3 秒约束，业务异步），`header.event_id` 排重；
④ 出站 `(account_id, chat_id)` **5 次/秒**令牌桶，`429`/`230020`（频控）指数退避重试，
穷尽后转 typed error（错误串不含 `app_secret`）。
限流依据：飞书「每 API × 每应用 × 每租户」分级频控，L5=1 次/秒、L6=5 次/秒，
机器人对同一用户/同一群 ≤5 次/秒（研究笔记与官方频控页，见 §16 来源）。
配置校验随形态收紧：`platform` 必填，`credentials.app_id` + `app_secret` 必填；
缺凭据的账号在装配期 fail-loud，不静默跳过。

### 5.7 Slack 接入方案（M8.1-WP5 落地，2026-12-12）

长连接型（Socket Mode WSS，出站连接，免公网，与 §5.2 长连接优先一致）；完整设计与恢复语义契约见
[proposals/m8-channel-expansion-slack-telegram.md](../proposals/m8-channel-expansion-slack-telegram.md) §4.1/§4.2。

- **接收**：`apps.connections.open` 换取 WSS endpoint，每账号一条连接；服务端 ping 心跳，断线指数退避 5s→60s。ACK 顺序固定为「先落库 → 再 ACK → 再入总线」，防 ACK 后崩溃丢消息。
- **排重与恢复**：`slack_events(event_id, account_id, envelope_id, raw_payload, dispatched, created_at)`，`event_id` 排重、`envelope_id` 对应 ACK；落库 `dispatched=false`，消费者 `record_intent` 成功后置位。启动扫未确认行按 `created_at` 升序重投，运行期每 60s 扫描重投（与 §5.8 Telegram 同构，不绕过 admission 串行约束）。
- **凭据**：双 token——`app_token`（Socket Mode）与 `bot_token`（Web API），长期凭据无 refresh，
  失效由人工在 api.slack.com 重置；keyring 按 `(channel_type, account_id)` 命名空间存，
  `channels.slack.accounts[]` 校验缺 `bot_token` 即拒绝。
- **出站**：`chat.postMessage`，幂等键 `send:slack:<account_id>:<channel>:<client_msg_id>`（客户端 UUID），
  复用 intent 幂等表；限流按 `(account_id, method, target)` 分 Tier 建桶。发送类 `outcome_unknown` 不自动重放。
- **Binding**：`guild` 层对应 `team_id`，其余层级沿用 §3.4 most-specific；session_key
  `agent:<agent_id>:<account_id>:slack:<peer>`。
- **非目标**：HTTP Request URLs 形态（需公网）；Slack Incoming Webhook 单向出站沿用既有账号 CRUD 机制，不新增抽象。

**适配层扩展点定稿（M8.1-WP1 #235，2026-12-12）**：

- **方法集不变**：`abstract class ChannelAdapter` 的 `start` / `stop` / `send` / `health`
  四个方法足以承载 Socket Mode；出站契约即 `send(peer, content, idempotency_key)`，
  **不引入独立 OutboundMessage 结构**（与 email/企微/飞书同路）。
- **入站字段**：`Bus::InboundMessage` 尾置新增 `team_id`（workspace 归属）与 `ts`
  （消息时间戳，兼作消息定位 ID 与 thread 回复锚点），默认 `nil`——旧适配器五/六参
  构造零改动，旧 intent payload 反序列化零改动；`channel` 由 `peer` 承载（DM 与频道
  均取频道 ID），`message_id` 亦承载 `ts`。
- **来源上下文与会话目标（M11-WP1 #927）**：`Bus::ConversationTarget` 分开渠道/账号、
  对话类型、对话 ID、线程、作者与消息 ID；`to_inbound` 中 `peer` 即 `conversation_id`，
  发送者只作作者。`conversation_type` 闭集 `p2p` / `group` / `local` / `unknown`；
  缺失上下文时 `from_message` 按渠道与 peer 单点分类，未知不猜。`InboundMessage.source`
  统一为 `conversation_type` / `sender_id` / `thread_id` / `subject`（全可选）；写只用新键，
  读旧 `chat_type` / `sender` 兼容并归一到闭集。详见 [§6.1](06-session-memory.md)。
  - 飞书群聊按 `oc_<chat_id>` 建会话、私聊 `ou_<open_id>` 不变；Slack 带 `user` 与
    `thread_ts`，Telegram 带 `chat.type` / `from.id` / `message_thread_id`，企业微信
    AIBot 带 `from.userid`；无会话标识的 App 回调标 `unknown`。各渠道统一经
    `ConversationTarget#to_inbound` 输出。群聊显式绑定独占与路由约束已由 #928 落地（非 solo 生效，solo 例外见 §3.5；提案 §4.4）。
- **命名凭据集**：`SlackAccount < AccountBase` 只提供 `credentials` 与 `credential_refs`
  两个字典，键为 `app_token` / `bot_token`；**不提供单 token 字段**（单 token 假设会
  顶破双 token 形态）。keyring 按 `(channel_type, account_id, name)` 三参存取，装配前
  解析、缺失 fail-closed。
- **配置校验**：`channels.slack.accounts[]` 两键必填（缺键或空串均拒绝）；`slack` 登记
  进 `CHANNEL_TYPES` 后，bindings 的 account 校验与 `account_ids` 与其他渠道同口径。
- **非破坏**：email / 企微 / 飞书适配器零改动（全量 spec 回归）；Slack 适配器本体属
  WP5，装配前发送走 Registry 查无适配器的 fail-loud。

### 5.8 Telegram 接入方案（M3-WP8 落地，2026-11-27）

长连接型（出站 long-poll，免公网，与 §5.2 长连接优先一致）；完整设计与恢复语义契约见
[proposals/m8-channel-expansion-slack-telegram.md](../proposals/m8-channel-expansion-slack-telegram.md) §4.2。

- **接收**：`getUpdates(offset, timeout=50)` 每账号一条 long-poll fiber；`persisted_offset` 落 store（telegram_accounts），重启续接。
- **空闲重置双模**：`last_update_at` 距今 ≥6 天（官方「至少一周」留 1 天边际）或持久位 `reset_mode=true` 进入重置模式——无 offset 拉全集 + 内容指纹排重；退出时 offset 与 reset_mode 同事务。
- **写入顺序纪律**：先落 `telegram_updates`（`dispatched=false`）→ 再推进 offset → 再入总线；`dispatched=true` 由消费者在 `record_intent` 落库后置位（含已有 intent 分支），`admit duplicate` 分支与启动恢复后全量扫描补确认；启动 + 周期双扫描重投未确认行。
- **确定性 event_id**：`tg:<account_id>:<sha256(update_id || ":" || content_fingerprint)>`——update_id 与内容指纹同纳入，重置后 update_id 复用不产生 intent 排重误杀。
- **出站**：`sendMessage` + 双桶限流（per `(account_id, chat_id)` 1 msg/s、全局 30 msg/s）；超长文本按 4096 字符上限切分多条；出站走独立 HTTP client（不与 long-poll 共享）。
- **配置**：`channels.telegram.accounts[]`（`bot_token` 必填、`api_base_url` 可选自建反代——非回环必须 https，bot_token 随请求路径传输不可明文；配置树见提案 §4.1）。
- **非目标**：webhook 形态（需公网）；运行期 `record_intent` 失败恢复依赖调度器 failed 批次重试扩展（独立卡跟踪）。

### 5.9 企微 / 飞书 生产装配现状（M4x-Setup-前置B #561；M8.1-WP3/WP4 #233/#234 补齐长连接，2026-12-12）

§5.5 / §5.6 给出两形态（长连接优先、回调备选）的方案叙述。`#561` 之前「配置校验通过」
与「账号实际绑定」并不等价：`Gateway#spawn_adapters` 只装配 email / telegram / tui，
wecom / lark 账号即使通过 `Loader` 校验也不会进 `ChannelRegistry`，回调面 `/cb/<channel>/<account>`
永远 404。该断点已闭合，当前装配口径（`src/platform/cli/gateway_messengers.cr`）：

- **已装配形态**：wecom `aibot-longconn` → `Channels::Wecom::AibotLongconnAdapter`
  （心跳 30s、断线退避 5s→60s、被踢不重连）；wecom `app-callback` →
  `Channels::Wecom::WecomCallbackAdapter`；lark `ws-longconn` → `Channels::Lark::LarkWsAdapter`
  （endpoint 换 wss、protobuf 帧、ping/pong、事件回执、`event_id` 排重）；
  lark `webhook` → `Channels::Lark::LarkCallbackAdapter`；slack → `SlackChannelAdapter`。
  注册进 `ChannelRegistry` 同时向 `Supervisor` 登记（同凭据已被 park 时只记日志，不重复起）。
- **显式拒绝形态**：只保留尚无适配器的形态（当前为空）；若未来新增未实现的
  `mode`/`receive`，账号**不绑定、不静默跳过**，而是记入 `Gateway#unsupported_channel_forms`
  并 `Log.error` 输出可操作提示。静默绑定一个不会收发消息的适配器比直接报错更糟。
- **热更新**：`apply_config` 后按「旧−新摘除、新−旧或凭据变更重建」对齐（与 telegram 同范式）；
  形态从长连接改为回调后，账号自动从拒绝列表转入绑定，反向则退出注册表并重新标记。
- **回调面**：注册即生效，`/cb/wecom/<account>` 与 `/cb/lark/<account>` 直接可达，
  未注册账号继续 404 fail-closed。

**未覆盖（诚实记录）**：飞书长连接「每应用最多 50 个连接」的横向扩展上限未做配额管理（单机单连接，
见 §15）；`Supervisor#remove_account` 按 `account_id` 删除不分渠道，多渠道同名账号会互相干扰，
是既有缺陷，仍未修。

### 5.10 新渠道入口与运维排障（M10.2-WP8 #882；M10.3-WP5 #891 补 dingtalk 扫码入口）

**入口总表**（三平台，统一走 #823 Landing——不存在第二条写配置/写 vault 的路径；dingtalk/telegram 的扫码会话驻 gateway 进程，CLI 的 `accounts create --qr` 经 onboarding IPC 委托 `GatewayQr`，gateway 未运行时明确提示启动 gateway 或改用手工凭据，不会退回本地 Flow 伪造扫码）：

| 渠道 | setup 向导 | `accounts create --qr` | 面板 | 手工配置 |
|---|---|---|---|---|
| weixin | 渠道表可选，扫码走 iLink Provider | 支持（iLink 扫码，本地 Flow） | begin/poll/verify 可用 | `credential_refs.bot_token`（Loader 强制） |
| qqbot | 渠道表可选 + 接入手册，支持「手工填写凭据 / 扫码绑定已有机器人」（#1124） | 支持（扫码绑定已有机器人，本地 Flow + Landing） | begin/poll/cancel 可用（扫码绑定；面板用 qr_matrix 渲染 SVG 二维码） | `credential_refs.app_id/app_secret` 且顶层 `app_id` 必填 |
| telegram | 渠道表可选 + manager bot 一次性配置引导 | 经 gateway onboarding IPC 扫码（需 gateway 运行与 manager_bot，Q12=A），保留手工 bot_token 路径 | 同左 | `credential_refs.bot_token`（三形态） |
| dingtalk | 渠道表可选（手工凭据 + Stream 接入手册） | 经 gateway onboarding IPC 设备授权扫码（需 gateway 运行） | begin/poll/verify 可用 | `credential_refs.client_id/client_secret` |

**运维排障**（按症状）：

- **微信 ret=-14 / 冷却**：会话转 degraded 并停止自愈，结束时间在回执里提示；冷却结束后重扫即可（§5.4 口径不变）。
- **qqbot 连接验证失败**：探测两步——`getAppAccessToken`（AppID/AppSecret 换 token）与 `GET /gateway`（token 换官方 WSS URL）；任一步失败落地回执即「已保存、连接未验证」。AppID 跨账号重复会被 Loader 拒绝（避免多连接互踢）。
- **telegram manager 未配置**：`channels.telegram.manager_bot`（token_ref + owner_user_id）缺任一项时，`onboarding.begin` 报「需要 manager_bot 配置」，提示走手工 bot_token 路径；gateway 未运行时 CLI 侧提示启动 gateway 或手工凭据（listener 在 gateway 进程）。
- **QQ 扫码与许可闸（#1124 修订）**：QQ 支持扫码绑定已有机器人（`q.qq.com/lite/*` + AES-GCM 解密，依据见提案 §6.2 修订注）；`Landing` 落顶层 `app_id` 与双 `credential_refs`、同 `app_id` 跨账号拒绝、写 `c2c:` 绑定；`UNLICENSED` npm connector 仍不引入/不分发，`source` 默认空值。
- **未验证项回执**：所有渠道的「已保存、连接未验证」回执都来自探测失败（probe 只读、不发消息）；真实往返验收在 M10.2-WP9。
  **M10.3-WP3 #889 钉钉出站**：会话内回复经 sessionWebhook POST（文本/Markdown，errcode 非 0 显式报错）；
  主动发送降级（首版创建物未预置主动发送权限，显式 invalid 不报成功）；send_with_context 上下文闸
  （peer/account 一致性检查 + webhook 过期检查，跨 peer/account 不发到别的会话）。
  **M10.3-WP4 #890 Owner 配对码**：DingtalkPairingStore 持久化（account_id 单活跃、
  bcrypt 码哈希、错码限次与超时失效）+ PairingManager（generate_code 8 字符短码
  + 30 分钟过期 + bind_callback 注入 allowlist 写入——不经 admin service 直接
  依赖避免循环 require）；群聊不参与配对且保持默认关闭；未配对账号 fail-closed。

### 5.11 外部对话目标与接入检查表（M11-WP6 #932；契约 [external-conversation-session-model.md](../proposals/external-conversation-session-model.md) §4.1/§4.2/§4.10）

> 编号说明：提案与 WBS 原按 §5.10 规划；M10.2-WP8 已占用 §5.10，本节内容不变，顺延落在 §5.11。

**值对象 `ConversationTarget`**（运行时值对象，不建表、不落配置）：`channel_type` / `account_id` / `conversation_type`（`p2p` / `group` / `local` / `unknown`，缺失或无法判定一律 `unknown`，不伪装成私聊）/ `conversation_id`（外部对话的稳定投递目标；入站 `peer` 即此值，会话键尾段使用它）/ `thread_id?`（首版只随元数据携带，不进会话键与回复目标）/ `sender_id?`（私聊通常等于 `conversation_id`）/ `message_id?`（渠道侧消息定位 ID）。`InboundMessage.peer` = `conversation_id`；`SourceContext` 写新键 `conversation_type` / `sender_id` / `thread_id` / `subject`（读兼容 #924 旧键 `chat_type` / `sender` 并归一）；来源投影见 [§9.2](09-admin-protocol.md)。判定来源：`p2p` / `group` 取平台事件显式字段；`local` 仅 TUI；`unknown` 为平台未给或无法判定。平台不支持线程时 `thread_id` 为 `null`；任何渠道不得用发送者替代对话目标。

**各渠道规范化与检查表逐项对照**（按 2026-12-24 main `dc8b363` 代码核对；1 对话目标 / 2 发送者 / 3 线程 / 4 出站目标 / 5 标题元数据）：

| 渠道 | `conversation_id` | `conversation_type` 判定 | `sender_id` | `thread_id` | 逐项结论（1–5） |
|---|---|---|---|---|---|
| Lark | p2p `ou_<open_id>`；group `oc_<chat_id>` | `message.chat_type`（p2p / group） | open_id | `null`（线程另案） | 1✓ 2✓ 3 null 4✓（receive_id_type 前缀推导） 5 已接入查询（未真机联调）；sender_name 按需补齐 |
| WeCom AIBot | `chatid` 或 `userid` | `chatid` 存在 → group，否则 p2p | `userid` | `null` | 1✓ 2✓ 3 null 4✓ 5 回退 ID（aibot 帧无昵称、无应用 secret） |
| WeCom App | `chatid`/`chat_id`/`conversationid`/`conversation_id`，缺则 `from` | 上述形态归一；缺失 → unknown | `from`/`fromusername` | `null` | 1✓ 2✓ 3 null 4✓ 5 已接入查询（仅应用回调模式；未真机联调）；群消息形态未实测 |
| Telegram | `chat.id` | `private`→p2p；`group`/`supergroup`/`channel`→group；其他→unknown | user id | `message_thread_id` | 1✓ 2✓ 3✓ 4✓ 5 入站自带昵称 + 已接入查询（未真机联调） |
| Slack | `event.channel` | 前缀 `D`→p2p；`C`/`G`→group | `user` | `thread_ts` | 1✓ 2✓ 3✓ 4✓ 5 已接入查询（未真机联调） |
| Email | `mail.from` | 固定 p2p | `mail.from` | `null`（另案） | 1✓ 2✓ 3 null 4✓（回信原发件人） 5 入站自带显示名（subject 另作来源字段） |
| TUI | 本地 peer | 固定 local | 无 | `null` | 1✓ 2 无 3 null 4✓ 5 不适用 |
| Weixin | `from_user_id` | 固定 p2p | 同对话目标 | `null` | 1✓ 2✓ 3 null 4✓ 5 回退 ID（入站无昵称字段、无查询 API） |
| QQBot | 群聊 `group:<group_openid>`；私聊 `c2c:<user_openid>` | 群事件→group，其余→p2p | author openid/member_openid/id | `null` | 1✓ 2✓ 3 null 4✓ 5 回退 ID（入站无昵称字段、无查询 API） |
| DingTalk | 群聊 `group:<conversationId>`（仅 `isInAtList=true`）；单聊 `c2c:<senderStaffId>` | 群聊→group，单聊→p2p | `senderStaffId` | `null` | 1✓ 2✓ 3 null 4✓（sessionWebhook 回复） 5 入站自带 senderNick（未真机联调） |

**新 Channel 接入检查表（§4.10 五项）**：1) **对话目标**：`conversation_id` 取平台对话标识（群 ID / 频道 ID / chat id），不得取发送者；`conversation_type` 判定来源写明（显式字段优先，分类器兜底只作辅助）。2) **发送者**：`sender_id` 独立携带；私聊可与 `conversation_id` 相同，群聊不得用发送者当对话目标。3) **线程**：`thread_id` 有则带、无则 `null`，不猜测；首版不进会话键与出站（Q4）。4) **出站目标**：回复回到来源对话，出站 `peer` 取会话键尾段 `conversation_id`；投递字段选择规则写明（Lark 按 `oc_`→`chat_id`、`ou_`→`open_id` 选 `receive_id_type`，未识别回退 `chat_id`；Telegram / Slack / WeCom 沿用既有字段；DingTalk 经入站会话的 `sessionWebhook` 回复，不重选目标）。5) **标题元数据**：账号别名取配置 `display_name`；群名 / 用户显示名按渠道查询（Lark / Slack / Telegram / 企业微信应用回调），入站自带显示名的渠道（Email / Telegram / DingTalk）直接写 `source.sender_name`；其余渠道与查询失败回退 ID，查询失败不阻塞读请求，凭据不进缓存与回执；用户显示名在渲染转录时按需补入 LLM 来源标记的 `sender_name`（未命中先回退 ID，见 [spec/06](06-session-memory.md)）。

**E16 配置树对照**：本节不新增 `SubChannel` 配置项、不新增适配器注册维度。配置树仍是 `channels.<channel_type>.accounts[]` 与 `bindings[]`（`src/platform/config/schema.cr` 无 SubChannel 字段；`CHANNELS` / 适配器注册表未增加对话形态维度）；`conversation_type` / `conversation_id` / `thread_id` / `sender_id` 全部是运行时 `ConversationTarget` 与来源元数据，不写进配置。
