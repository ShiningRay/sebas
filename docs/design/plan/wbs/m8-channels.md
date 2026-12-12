# development-plan M8 · 渠道补齐与 MCP 协议支持（53–87.5 pd，含 M8.3 与 M8.4）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M7](m7-projection.md)

### M8 · 渠道补齐与 MCP 协议支持——估时合计 53–87.5 pd（2026-11-23 追加，2026-11-26 重定范围，2026-12-02 纳入 MCP，2026-12-03 纳入命令执行，v0.6.0）

> 依据：[proposals/m8-channel-expansion-slack-telegram.md](../../proposals/m8-channel-expansion-slack-telegram.md) 与 [proposals/mcp-protocol-support.md](../../proposals/mcp-protocol-support.md)（本文档只做工作包、依赖、估时与验收；**不新造设计决策**——语义有变更回写提案与 design.md，不在本计划内定）。
> **2026-12-02 范围调整（Maintainer 裁决）**：MCP Proposal #456 accepted-design，新增 M8.3 九包 **24–40 pd**；M8 扩为 19 包 / **44–73.5 pd**，v0.6.0 发版须等 M8.3 全部验收。
> **2026-12-03 范围调整（Maintainer 裁决）**：命令执行 Proposal #493 accepted-design（Q1=B argv + shell 双模，Q2–Q6 取 A），新增 M8.4 四包 **9–14 pd**；M8 扩为 **23 包 / 53–87.5 pd**，v0.6.0 发版须等 M8.4 全部验收。
> **2026-11-26 范围调整（Maintainer 裁决）**：①企业微信、飞书相关功能与任务迁入本 milestone——M1-WP4/WP5 只交过协议层与 spec，生产装配从未发生（`spawn_adapters` 仅遍历 email），真实账号集成验收一直挂 E.1 未闭环；②Telegram 相关任务迁出至 milestone `M3 · Telegram 渠道补位`（见 [m3-collab-plugins.md](m3-collab-plugins.md) 追加包 M3-WP7/WP8）。期名由「渠道扩展」改为「渠道补齐」。
> 期定位：把 Email 之外的三个渠道补到「生产可跑 + 真机验过」：企微自建回调、企微 AIBot 长连接、飞书 WS 长连接，外加新渠道 Slack。适配层复用 §5 的「账号生命周期监督 fiber + TokenProvider + 限流桶 + 接收形态归并」骨架，不引入新原语。
> 期门禁：标准四条（`make format-check` + `make spec` + `make lint` + `make release`）。M8.0-WP1 为纯文档包豁免命令门禁（评审通过即可）；其余 WP 不豁免。
> 开工三闸：在 active milestone 内 / WP 依赖前置已有完成证据 / 外部依赖就绪（E.1 见下）。

**外部依赖（E.1）**：

| 编号 | 依赖项 | 就绪时点 | 说明 |
|---|---|---|---|
| #21 | 企微测试企业 + 应用/机器人 + 可信 IP（含出口 IP 固定） | M8.1-WP2/WP3 真机段前 | 用户侧动作；可信 IP 需已认证企业 + 可信域名先行 |
| #22 | 飞书自建应用（至少 2 个，多账号验收用） | M8.1-WP4 真机段前 | 用户侧动作；WS 形态仅自建应用可用 |
| E.1#13 | Slack workspace + Slack App（Socket Mode enabled）×2 | M8.1-WP5 开工前 | 用户侧动作；见 [risks.md](../risks.md) E.1#13 |
| E.1#14 | 科学上网环境（CI 不需要，仅本地实测需要） | Slack 验收前 | Slack 公网端点国内不可达；E.1#14 |
| E.1#15 | 官方 Python/TypeScript MCP SDK、本地 stdio / Streamable HTTP 测试 server、OAuth 测试授权服务器 | M8.3-WP1 spike 前 | 协议 fixture 与互操作验收；CI 使用固定版本与本地 mock |

---

**M8.0-WP1 提案评审与回写定稿**（0.5–1 pd）
- 目标：提案 [m8-channel-expansion-slack-telegram.md](../../proposals/m8-channel-expansion-slack-telegram.md) 评审修订并回写 design.md。
- 范围：评审 §2 候选矩阵、§3 首期范围、§4 设计要点、§5 风险；回写 [spec/02-goals-non-goals.md](../../spec/02-goals-non-goals.md) §2.1 渠道清单、[spec/05-multi-account.md](../../spec/05-multi-account.md) §5 追加 §5.7 Slack 接入方案、[spec/14-roadmap.md](../../spec/14-roadmap.md) 追加 M5–M8 行（与 M5/M6/M7 同步回写，避免再次欠账）。
- 交付物：提案定稿版 + 三处 spec 修订。
- 依赖：无。
- 验收：评审通过；§14 含 M8 期验收条目；`ruby tools/check_docs.rb` FAIL=0。
- 风险：评审若推翻首期范围（如改首批为 Discord），后续 WP 链整体调整——估时按下限单轮计。[推演]

**M8.1-WP1 ChannelAdapter 抽象层核对与最小扩展点定稿**（0.5–1 pd；对应 #235）
- 目标：确认 Slack 接入所需的扩展点；**不重写抽象**，只补必要字段。Telegram 侧的同类核对已随 Telegram 迁至 M3-WP7，本包只处理双 token 形态。
- 范围：核对 `abstract class ChannelAdapter` 的方法集（`start` / `stop` / `send` / `health`）；核对入站/出站字段是否覆盖 Slack 的 `team_id/channel/ts`；若缺则补字段（新字段必须非破坏，旧适配器零改动通过）；配置 schema 加 `channels.slack.accounts[]` 校验规则。
- 交付物：扩展点设计稿 + spec 校验规则 + 现有 email/wecom/lark 适配器回归通过证据。
- 依赖：M8.0-WP1。
- 验收：`crystal spec` 全绿（含旧三渠道回归）；新配置 schema 拒绝缺 `bot_token` 的 Slack 账号。
- 风险：M1 抽象若已假定「每渠道至多一个 token 类型」，Slack 的 `app_token + bot_token` 双 token 会顶破假设——扩展点必须支持命名凭据集（map of tokens），不能沿用单 token 字段。[推演]

**M8.1-WP2 企微自建应用回调生产接线**（3–5 pd；对应 #232）
- 目标：让 `WecomCallbackAdapter` 真正跑在 gateway 里。M1-WP4 的 `crypto.cr` + `app_callback.cr` 与 6 个 spec 已在库，但生产装配从未发生。
- 范围（装配与路由）：`spawn_adapters` 装配 `app-callback` 账号，`apply_config` 账号增删分支按 `CHANNEL_TYPES` 处理 wecom；`/cb/wecom/<account_id>` 路由与 `callback_path` 对齐（与 lark 共用一套规则）。
- 范围（出站与解析）：注入 `WecomTokenProvider`；`send` 实装 `POST /cgi-bin/message/send`（`agentid` 必填、`touser` ≤1000、幂等键透传）；回调体外层报文按 XML 取 `encrypt`（保留 JSON 兼容不破坏既有 spec）；`errcode=60020` 转 typed error 并显式上报。
- 交付物：装配 + 路由 + token + send + XML 解析 + 热更新，五项各带 spec。
- 依赖：M8.1-WP1（共用适配层扩展点）。
- 验收：配置含 app-callback 账号时启动后 registry 可查到；`POST /cb/wecom/<account>` 走完验签→解密→receiveid→msgid 排重→入总线，重复投递 200 但不二投；mock server 断言 `message/send` 请求体含 `agentid`；`60020` 转 typed error 且日志脱敏；运行中加/删账号不重启生效。真机段（依赖 #21）单列：URL 验证 1 秒回显、POST 5 秒内响应、跨企业密文 403；未实测时卡面列「未实测」。
- 风险：回调体是 XML 而现实现按 JSON 解析——真机会落通用 rescue 的 500；本包须先以真机抓包确认再改。[推演]
- 交付记录（2026-12-12，#232）：装配/路由/热更新由 #561 先行落地（`gateway_messengers.cr`、`/cb/<channel>/<account>`），
  本包补齐 XML 密文信封解析、`message/send` 出站（TokenProvider 注入、`agentid`、幂等键透传、
  60020/40014/42001 处理）、配置 `secret` 必填与可选 `api_base_url`；spec 6 例。真机段（URL 验证 1 秒、
  POST 5 秒、跨企业 403）依赖 #21，**未实测**。

**M8.1-WP3 企微 AIBot 长连接主路**（3–5 pd，含开工首日核对 0.5–1 pd；对应 #233）
- 目标：`cmd=aibot_msg_callback` / `cmd=aibot_event_callback` 出站长连接接收，回透传 `headers.req_id`。
- 范围（核对）：**开工首日逐页核对 AIBot 官方接口**（握手帧、心跳、`cmd` 分发、回复帧、主动发消息），产出 10 行 demo 并回写 [spec/15-risks.md](../../spec/15-risks.md) 未验证 #1。
- 范围（实现）：`src/channels/wecom/aibot_longconn.cr` 建连/心跳/退避 5s→60s/凭据指纹 park；`cmd` 分发入 `InboundMessage`（peer 取 `chatid`，`from.userid` 为加密值时经应用接口转换）；多媒体按消息内 `aeskey` 下载；`msgid` 排重落 store memo；`spawn_adapters` 按 `mode: aibot-longconn` 装配且与 app-callback 互斥。
- 交付物：核对报告 + 长连接适配器 + mock WSS spec + 真机报告。
- 依赖：M8.1-WP2（共用装配点、路由、排重 memo、TokenProvider 注入点，先落一套再扩展）。
- 验收：mock WSS 单账号入总线且会话键含 account 维度；两账号同 peer 不串扰；心跳超时按 5s→60s 退避重连且不重放已消费消息；回复帧字段齐全。真机段（依赖 #21 + 机器人）单列。
- 风险：**AIBot 主动发消息 API 官方页未逐页核对**（§15.1 未验证 #1）——若形态与调研不符，按原口径把回调备选升级为主路，估时内含不扩期；本包范围相应收窄为「核对结论 + 风险回写」。
- 交付记录（2026-12-12，#233）：协议帧已按官方 Node SDK 源码逐项核对（订阅 `aibot_subscribe`、
  心跳 `ping` + 2 次无回执判死、回调 `aibot_msg_callback`、事件 `aibot_event_callback`
  （`disconnected_event` 被踢下线不重连）、回复 `aibot_respond_msg` 透传 `req_id`、主动
  `aibot_send_msg`、素材上传）；`src/channels/wecom/aibot_longconn.cr` 落建连/退避 5s→60s 封顶/
  `msgid` memo 排重/`req_id` 5 分钟 TTL/errcode typed error；`gateway_messengers.cr` 按
  `mode: aibot-longconn` 装配（与 app-callback 按账号互斥）；mock WSS spec 5 例
  （认证帧、入总线、重连不重放、回复透传 + errcode、被踢不重连）全绿。真机段（#21）**未实测**；
  多媒体下载、`from.userid` 加密值转换、主动发送频控未实现。

**M8.1-WP4 飞书/Lark 生产接线**（4–6 pd，含 WS 帧协议核对；对应 #234）
- 目标：WS 长连接主路 + `LarkCallbackAdapter` 装配 + 出站实装。
- 范围（接收）：`src/channels/lark/ws_longconn.cr` 逐帧对照官方 SDK 核对后实现（事件 id 排重、3 秒处理、单应用 ≤50 连接、`base_url` 取账号 `platform`，混用报 `1000040351`）；`spawn_adapters` 按 `receive` 装配 WS 或 webhook。
- 范围（出站与装配）：`im/v1/messages` + token bucket（`(account_id, chat_id)` 5 次/秒）+ `230020` 退避；注入 `LarkTokenProvider`（现有实现无调用者）；Header 预留 4KB（§15.2.19）；账号增删走 `CHANNEL_TYPES`。
- 交付物：WS 适配器 + 装配 + 出站 + mock 双账号 spec + 真机报告。
- 依赖：M8.1-WP1。
- 验收：mock WS 下两账号（`feishu.cn` / `larksuite.com` 各一）事件各自入会话不串扰；重复 `event_id` 不二投；入总线即返回（3 秒约束）；mock `im/v1/messages` 断言 tenant token header 与请求体；运行中加 lark 账号不重启生效。真机段（依赖 #22）单列。
- 风险：WS 帧协议细节依赖官方 SDK 对照，若 Crystal 侧无可用 WS 客户端需退化为 webhook 备选，估时不变但真机验收依赖公网 URL。[推演]
- 交付记录（2026-12-12，#234）：协议按官方 Go SDK（`ws/`）逐项核对——建连
  `POST {domain}/callback/ws/endpoint`（响应 `URL` + `ClientConfig`）、二进制帧
  `pbbp2.Frame`（protobuf：seq/log/service/method/headers/payload）、method 0 控制帧
  （`type=ping` 回 `pong`）、method 1 数据帧（`type=event` 排重后入总线，回同帧
  `{"code":200}` 与 `biz_rt`）、握手失败经 `Handshake-Status` 头；`src/channels/lark/ws_longconn.cr`
  落 `Pbbp2` 编解码、`WsEndpoint.fetch`、`LarkWsAdapter`（5s→60s 退避、心跳、event_id
  memo 排重先写后投、回执回写）；`src/channels/lark/outbound.cr` 落 `im/v1/messages`
  出站（Bearer tenant token、`(account_id, peer)` 5 次/秒桶、230020/429 退避重试、
  typed error）；`gateway_messengers.cr` 的 lark 装配按 `receive` 分 `ws-longconn`/`webhook`，
  出站共用 `LarkOutbound`（`app_id`/`app_secret` 注入 `LarkTokenProvider`）；mock spec 6 例
  （帧编解码、ping/pong 与 event 回执排重、双账号不串扰、出站头与请求体、230020/429 退避、
  限流桶）全绿。真机段（#22）**未实测**；单应用 ≤50 连接计数、平台混用
  `1000040351` 检测、非文本 `msg_type` 未实现。

**M8.1-WP5 Slack 适配器：Socket Mode 接收 + Web API 发送**（3–4.5 pd；对应 #141）
- 目标：跑通 Slack 多账号收发。
- 范围：
  - `src/channels/slack/` 目录：adapter.cr / socket_mode.cr / web_api.cr / markdown.cr；
  - Socket Mode 连接：`apps.connections.open` 换 WSS endpoint → 建立 WebSocket → 收 `events_api` envelope → **先落库（含 envelope 原文与 `event_id` 唯一索引）→ 再按 `envelope_id` 发 ACK → 再入总线**（沿用 §5.2「回调 fiber 只验签+落库+入总线」纪律；顺序修正原因：若 ACK 早于落库，进程在 ACK 后、落库前崩溃会静默丢消息——Slack 已收到确认不再重推，本地无记录）；
  - **ACK 后崩溃恢复**：`slack_events` 表（`event_id, account_id, envelope_id, raw_payload, dispatched, created_at`）——落库时 `dispatched=false`，入总线后消费者 `record_intent` 成功回调置 `dispatched=true`；启动时扫 `dispatched=false` 行经 `Bus#publish` 重投（走正常 admission → dispatch 流程，不绕过会话调度器的串行约束）；
  - 排重：`event_id` 唯一索引；
  - 发送：`chat.postMessage` + token bucket（按 `(account_id, method, channel)` 建桶，Slack Tier 2 起步 ~1 msg/s）；
  - TokenProvider 退化为「从 keyring 读取缓存」（无 refresh）；
  - 限流 429 响应处理：读 `Retry-After` 头退避；
  - 多账号：每账号一连接一 fiber，配置增删走 §11 热更新（不重写热更新机制，直接复用）。
- 交付物：Slack 适配器 + 接收/发送 spec（用 vcr/webmock 风格 fixture）+ 单账号本地实测报告。
- 依赖：M8.1-WP1；E.1#13（Slack workspace + App）；E.1#14（科学上网，验收依赖）。
- 验收：
  - 两账号同时 online，互不串扰（A 收的 message 不会进 B 的 session）；
  - 同账号同 `event_id` 重推被排重；
  - 发送触发 429 后按 `Retry-After` 退避，不丢消息；
  - 进程强杀重启后 offset 恢复，未 ACK 的 envelope 重推可被消费；
  - **ACK 后、入总线前强杀进程**：用 fault-injection 在 ACK 帧发出后立即 `kill -9`，重启后从持久化记录恢复该事件并入总线（不依赖 Slack 重推，因为 Slack 已收到 ACK）——验证「先落库再 ACK」顺序真的挡住了静默丢失窗口。
- 风险：Crystal `HTTP::WebSocket` 客户端长连接稳定性——若发现 keepalive 不足，退化为「心跳超时后主动断线重连」。[推演]
- **交付记录（2026-12-12，#141）**：
  - 落点：`src/channels/slack/{adapter,socket_mode,web_api,markdown}.cr`；存储 `src/platform/store/slack_store.cr` + 迁移 v18（`slack_accounts`/`slack_events`，`dispatched` 索引）；装配 `gateway_messengers.cr` 的 `register_slack_adapter`/`reapply_slack_accounts`（缺双 token 走显式拒绝）；`SlackAccount` 增可选 `api_base_url`。
  - 顺序：`handle_events_api` 内 `persist_slack_event`（`event_id` 主键）→ `transport.ack(envelope_id)` → `Bus#publish` → `mark_slack_event_dispatched`；ACK 前不投递。启动 `recover_pending` 扫 `dispatched=0` 重投（覆盖 ACK 后被杀窗口）。
  - 排重与过滤：同 `event_id` 重投只 ACK 不二次入总线；`bot_id`/`subtype` 消息只 ACK 不落库；非消息事件照常 ACK。
  - 出站：`chat.postMessage` Bearer bot token，`(account, channel)` 1 msg/s 桶，429 读 `Retry-After` 冷却后重试一次；Markdown→mrkdwn（粗体/链接/删除线，围栏内不转）；>39000 字符切分。
  - 连接：`apps.connections.open` 只接受 `wss://`；`hello`/`disconnect` 状态处理；断线 `backoff` 重连。
  - spec：`slack_socket_mode_spec.cr` 4 例（顺序、重投排重、机器人只 ACK、恢复扫描）、`slack_web_api_spec.cr` 4 例（头/表单、429 重试、错误码、1 msg/s 节流）、`slack_markdown_spec.cr` 2 例、`slack_events_spec.cr` 1 例、`messenger_wiring_spec.cr` Slack 绑定 1 例；`spec/channels/ + spec/platform/store/ + wiring` 共 202 examples 0 failures；ameba 620 文件 0 issues；`format --check` 干净。
  - **未实测**：真实 Slack workspace 双账号联调（E.1#13/#14）、真机 kill -9 fault injection（本机 Windows 以重建客户端 + 恢复扫描替代验证，未对真实进程下杀手）。

**M8.1-WP6 email IMAP IDLE 健壮性**（2–3 pd；对应 #239；**指数退避已交付，#239 余四项**）
- 目标：把 [spec/05-multi-account.md](../../spec/05-multi-account.md) §5.4 差距表里 IDLE 侧的 5 项补齐，让 E.1-4 的「继续应用专用密码」裁决有真实兜底。
- **进度（2026-12-06）**：5 项中的**指数退避**已随 #570 合并 `ff380f2` 交付（`ReconnectBackoff` + 三类连接泄漏修复 + 6 例 spec）；#239 保持 open，余下 deadline / 收尾期限 / 假活判定 / 兜底轮询四项未做。
- 范围：
  - **IDLE 整体 deadline**：「发出 IDLE → DONE 收尾完成」全程 ≤29 分钟，到 `min(idle_poll, 29 分钟) − 收尾期限` 主动 `DONE`（`idle_poll` 构造参数保留可配置，但不得把 29 分钟上界顶开）；
  - **收尾期限**：与 deadline 分离的独立有界期限（默认 30s）；期限到点未收到标签响应则断开重连，**不在原连接重发 IDLE**；`abort_idle` 的 `rescue ::Exception` 不再静默吞异常；
  - **假活判定**：一个 IDLE 窗口内零响应（含 `OK` 收尾）即断连重连，不等 TCP 超时；
  - **兜底轮询**：独立 watchdog 每 5 分钟用短连接 `SELECT` + 比对 `UIDNEXT`（必要时 `SEARCH UID <last+1>:*`），有新增触发一次补收；短连接不复用 IDLE 连接；
  - ~~**指数退避**：5s → 10s → 20s → 40s → 60s 封顶，±20% 抖动，成功 `SELECT` 后重置。~~ **已完成**（2026-12-06 随 #570 合并 `ff380f2`）。
- 交付物：`src/channels/email/` 与 `imap_client.cr` 改造 + 5 类时序 spec（deadline / 收尾期限 / 假活 / 轮询 / 退避）。退避一份已交（`spec/channels/email_backoff_spec.cr` 5 例 + `email_spec.cr` 的 logout 收尾 1 例）。
- 依赖：无前置（改动全在 email 适配器内部，不依赖 M8.1-WP1 扩展点）。
- 验收：fake server 场景逐条断言上界（deadline 窗口内必退出、收尾期限到点必断连、轮询 ≤5 分钟触发且不重复投递、退避递增至 60s 封顶并在成功后重置）；既有 email 用例零回退；`crystal spec` / `crystal tool format --check` / `ameba` 全绿。**退避项已过**（#570：1028 examples 0 failures、ameba 339 files 0 issues、三平台 CI 绿）。
- 风险：fake IMAP server 现以短读超时轮询 DONE，加 deadline 后需同步改测试夹具；真实 Gmail 长稳仍无法在 CI 覆盖（§15.1.2 未实测）。[推演]

**M8.1-WP7 email 配置域收口**（1–2 pd；对应 #240）
- 目标：补 `smtp.host` 独立主机字段，并为 `receive: gmail-api` 补 fail-closed 校验。
- 范围：
  - `SmtpConfig` 增加可选 `host`，缺省回退 `account.platform`（既有配置零改动可加载）；`EmailChannelAdapter` 的 `@smtp_host` 取 `smtp.host || platform`；
  - `starttls` / `implicit` 都按实际连接主机名校验证书，不因回退放宽；
  - `examples/config.example.yaml` 与 §3.4 示例给出 Gmail 的 `imap.gmail.com` + `smtp.host: smtp.gmail.com` 组合；
  - `receive: gmail-api` 在实现前由 loader 拒绝并提示改 `imap-idle`（该路线零实现，放行只会让配置者误以为已切换成功）。
- 交付物：`schema.cr` / `loader.cr` / `adapter.cr` 改动 + 示例配置 + 「示例配置可被 loader 通过」的 spec。
- 依赖：无前置。
- 验收：无 `host` 时行为与现状一致；配 `host` 时 SMTP 拨号连 `host`；`starttls` 主机名不匹配以 typed error 失败；`receive: gmail-api` 被拒绝并有可操作提示；`crystal spec` / format / ameba 全绿。
- 风险：`smtp.host` 新增字段要确认不破坏现网 `config.yaml`（gitignored，需人工回归一次真实邮箱）。[推演]

**M8.2-WP1 管理面与运维闭环**（1.5–2 pd；对应 #143）
- 目标：WeCom/Lark/Slack 账号纳入 TUI/HTTP 双入口管理。
- 范围：`accounts.create/list/disable/enable/rotate-credential` 对四渠道生效；健康上报（连接状态、最近 event 时刻、限流水位）经管理面可查（沿用 §5.1 第 5 项职责）；`sebas channels probe` 自检命令。
- 交付物：管理面命令 + spec + TUI 截图。
- 依赖：M8.1-WP2、M8.1-WP4、M8.1-WP5。
- 验收：`sebas accounts list` 输出四渠道账号状态；`sebas accounts disable <id>` 后该账号 fiber 优雅停止；`sebas channels probe` 报告可达性。
- 风险：TUI 现有代码若硬编码渠道枚举需要逐一展开——必须改为遍历 adapter registry。[推演]
- **交付记录（2026-12-12，#143）**：
  - 落点：`src/admin/accounts_admin.cr`（`AccountsAdmin`：entries/probe/disable/enable/rotate，渠道遍历 `CHANNELS`）、`src/platform/cli/accounts_command.cr`（`sebas accounts {list,probe,disable,enable,rotate-credential}`，目标口径 `<channel>/<account_id>`，有 gateway 走 TUI IPC、无 gateway 时 list 退化为配置视图）、`src/platform/cli/gateway_accounts_admin.cr`（装配与 IPC/HTTP 分发）。
  - 语义：disable 先 `registry.remove` 再 `supervisor.remove_account`（stop 在锁外），health 报 `disabled`；enable 经注入 `rebuild` 重建适配器；rotate 写 `Vault` 后按渠道更新子类凭据再重建；probe 输出 `disabled / not bound / unhealthy` 的 typed error。
  - 入口：IPC 5 命令（写命令走 authenticated_response），HTTP `GET accounts.list|channels.probe`、`POST accounts.disable|enable|rotate-credential`（未装配 501）；TUI 用同一 `AccountsAdmin` 注入。
  - setup：`CHANNEL_KINDS` 增 `slack` 并加凭据字段，向导改为遍历该常量（不再硬编码三渠道）。
  - 健康数据：gateway dispatch 记录每条入站事件时刻，`accounts list` 的 `last_event` 取自该表；健康探针走适配器 `health`。
  - 证据：accounts/wiring 共 22 例 0 fail，ameba 626 files 0 failures，format 通过。

**M8.2-WP2 文档、示例与发布准备**（1.5–2.5 pd；对应 #144）
- 目标：让用户能照着文档接入 WeCom / Lark / Slack 账号。
- 范围：
  - README 渠道矩阵补齐；
  - `docs/examples/` 新增 `wecom-callback.yaml` / `lark-bot.yaml` / `slack-bot.yaml` 示例配置；
  - `docs/design/spec/05-multi-account.md` §5.7 Slack 写作落档（M8.0-WP1 是占位，此包填实）；§5.5/§5.6 补齐生产接线后的实际行为；
  - 限流数字、接收形态、排重字段的核实引用补全；
  - 版本号同步：`shard.yml` + `src/version.cr` → v0.6.0。
- 交付物：文档 + 示例 + 版本号修订。
- 依赖：M8.2-WP1、M8.1-WP3、M8.1-WP6、M8.1-WP7。
  - M8.1-WP3：期级验收要求「企微 AIBot 长连接跑通」。**例外**：若走期级验收的「降级例外」并经 Maintainer 书面裁决，则 v0.6.0 允许以回调形态发版，但须同时满足三条——裁决记录写入 gate 文档（`plan/schedule/` 下的 gate 文件或 issue 评论均可，须含日期与结论）、gate 记「长连接未实现」为显式未验证项、release notes 注明该渠道为回调形态。
  - M8.1-WP6 / WP7：期级验收同样含 email 两条主线，且 M8 的里程碑口径是「清零后打 tag」——发布包若不等这两包，会出现「版本号已升、发布准备已完成，但期级验收项未过」。
  - 管理面包 M8.2-WP1 保持原依赖（管理面覆盖企微/飞书/Slack 账号，不涉及 email 两包）。
- 验收：`ruby tools/check_docs.rb` FAIL=0；新用户按 README 配置示例即可启动；`make release` 全绿。
- 风险：文档与代码漂移——发布前 Verifier 逐条对照示例配置字段名与代码 schema。[推演]

**交付记录（2026-12-12，M8.2-WP2 #144）**
- README：Features 补 Slack/Telegram 与 MCP；新增「Channel matrix」表（渠道 × 接收形态 × 必填凭据 × 示例文件），
  Configuration 段指向矩阵与 `examples/mcp/README.md`；Architecture 目录树补 `slack`/`telegram` 与 `mcp/`。
- 示例：仓库实际示例目录是根 `examples/`（原计划写的 `docs/examples/` 不存在），新增
  `examples/wecom-callback.yaml`（app-callback 五凭据）、`examples/lark-bot.yaml`（ws-longconn + platform）、
  `examples/slack-bot.yaml`（双 token），均为可直接 `sebas gateway --config` 的完整最小配置。
- spec 05：§5.5 补「限流与排重（核实引用）」——群机器人 20 条/分、45009、~65s 重试、`msgid` 排重；
  §5.6 补「生产接线（M8.1-WP4 #234）」——endpoint 换 wss、protobuf 帧、ping/pong、事件回执、
  `event_id` 排重、出站 5 次/秒 + 429/230020 退避；§5.9 由「长连接尚无适配器实现」改写为
  「五形态全部已装配 + 显式拒绝列表当前为空」，未覆盖项如实保留（50 连接上限、Supervisor 同名账号缺陷）。
- 版本：`shard.yml` 与 `src/version.cr` 同步 `0.6.0`。
- 说明：Slack 方案 §5.7 的填实与扩展点定稿已随 #235 落地，本包只做交叉引用核对，不重复改写。

---

## M8.3 MCP 协议支持

完整工作包、依赖与验收见 [m8-mcp.md](m8-mcp.md)。M8.3 含九包：协议 spike、协议核心、stdio Client、Streamable HTTP Client、OAuth 2.1、工具桥接、resources/prompts、Server Facade、硬化与三平台验收。

## M8.4 本地命令执行

完整工作包、依赖与验收见 [m8-command.md](m8-command.md)。M8.4 含四包：配置面与 hardline 双闸、命令执行器与进程治理、审批接线与工具面装配、三平台验收与文档回写。

## M8.5 进程视图与受控终止

六包 8–12 pd（期子卡 #586，子包 #587–#592；capacity 口径见 [weekly.md](../../plan/schedule/weekly.md)），分册见 [m8-processes.md](m8-processes.md)。#587（进程登记表与受控终止）、#588（`command.exec` 来源接入）、#589（插件 runner 来源接入）、#590（MCP stdio 来源接入）与 #591（TUI 进程面板）已交付：契约见 [09-admin-protocol.md](../../spec/09-admin-protocol.md) §9.2「进程域」与 TUI 进程分区小节，证据见 [m8-gate.md](../../review/m8-gate.md)「M8.5-WP1」「M8.5-WP2」「M8.5-WP3」「M8.5-WP4」「M8.5-WP5」；活动级 `idle|busy` 与进程级 `running|terminating` 两维语义见 mcp 提案 §7.2 实施注（#590）。

## M8.6 对话层斜杠命令集

完整工作包、依赖与验收见 [m8-commandset.md](m8-commandset.md)。M8.6 含五包：命令注册表与统一入口、`/status`、配置与聊天内审批、`/new` 与引用剥离、e2e 与文档回写；契约 [chat-slash-commands.md](../../proposals/chat-slash-commands.md)，Proposal #622 已 accepted-design。

- 估时：**24–40 pd**。
- 依赖：M8.3-WP1 → WP2 → {WP3, WP4 → WP5} → WP6 → WP7 → WP8 → WP9。
- 发版：M8.2-WP2（#144）增加 M8.3-WP9 为前置；MCP 验收未过不得打 v0.6.0 tag。
- 安全：默认 Effectful/High/NetWrite；远端 annotation 不提权；stdio 不是沙箱；秘密只走 vault token_ref。

## 期级验收主线（M8）

- 同渠道 N 账号并存：WeCom 2 账号 / Lark 2 账号 / Slack 2 账号分别验，互不串扰（继承 M1 期级验收主线）。
- 长连接形态覆盖：企微 AIBot 长连接 + 飞书 WS 长连接 + Slack Socket Mode 都跑通，无新增公网 IP 依赖。
  - **降级例外**（须 Maintainer 书面裁决，不由实现者自行判定）：
    - 触发条件：M8.1-WP3 的 AIBot 形态经开工首日核对确认不可用（官方 API 与调研不符且无法按回调备选实现），或 M8.1-WP4 的飞书 WS 在 Crystal 侧无可用客户端。
    - 处理：对应渠道允许以「回调 / webhook 形态」通过本期验收，但 gate 文档必须记「长连接未实现」为显式未验证项。
    - 边界：该渠道不得计入「长连接覆盖」主线的通过数；降级只决定门禁口径，不改本行验收文字的适用范围。
    - 与发版的关系：经裁决的降级**不阻塞 v0.6.0 发版**，但须满足 §M8.2-WP2「依赖」列的三个附带条件（裁决记录入 gate、gate 记未验证项、release notes 注明形态）。
- TokenProvider 抽象未破坏：现有临期刷新路径回归通过。
- 配置热更新覆盖新渠道：运行中增/删/改账号不需重启（当前实现仅 email，四渠道均需补齐）。
- email IDLE 健壮性：IDLE 全程（含 `DONE` 收尾）≤29 分钟、收尾期限到点断连重连、假活判定、兜底轮询 ≤5 分钟、指数退避 5s→60s 封顶（M8.1-WP6 / #239）。
- email 配置域：`smtp.host` 独立主机生效且无 `host` 时行为不变；`receive: gmail-api` 不再静默降级（M8.1-WP7 / #240）。
- MCP：Client/Server 双向互通，tools/resources/prompts 受控；OAuth 2.1、进程树、热更新与三平台验收通过。
- 标准四条全绿 + `ruby tools/check_docs.rb` FAIL=0。

## DAG

```
M8.0-WP1 ──> M8.1-WP1 ──┬──> M8.1-WP2 (企微回调) ──> M8.1-WP3 (企微 AIBot) ──┐
                        ├──> M8.1-WP4 (飞书 WS) ──┐                          │
                        └──> M8.1-WP5 (Slack) ────┤                          │
                                                 └──> M8.2-WP1 ─────────────┤
                                                                             │
                                             M8.2-WP2 <─────────────────────┘
#21 ─────────────────────> M8.1-WP2 / WP3 真机段
#22 ─────────────────────> M8.1-WP4 真机段
E.1#13 / E.1#14 ─────────> M8.1-WP5
M8.1-WP6 (email IDLE) ──── 独立，无前置
M8.1-WP7 (email 配置) ──── 独立，无前置

M8.3: WP1 → WP2 → {WP3, WP4 → WP5} → WP6 → WP7 → WP8 → WP9
M8.3-WP9 ──> M8.2-WP2（发版）
```

边义：`{M8.1-WP2, M8.1-WP4, M8.1-WP5} → M8.2-WP1`；`{M8.2-WP1, M8.1-WP3, M8.1-WP6, M8.1-WP7, M8.3-WP9} → M8.2-WP2`。

发布包 M8.2-WP2 依赖 `M8.2-WP1` **与** `M8.1-WP3`：期级验收要求企微 AIBot 长连接跑通，而 M8.2-WP1 的依赖链不含 WP3，若不显式加边，v0.6.0 会在 AIBot 缺席时完成发布准备。

跨期依赖：M8 开工需 M5–M7 主线已收尾（v0.5.0 已发），且 M4x 并行轨无阻断。Telegram 两张卡已迁至 M3 轨道，不再属本图。

## 估时合计

| 包 | 下限 | 上限 |
|---|---|---|
| M8.0-WP1 | 0.5 | 1 |
| M8.1-WP1 | 0.5 | 1 |
| M8.1-WP2 企微回调 | 3 | 5 |
| M8.1-WP3 企微 AIBot | 3 | 5 |
| M8.1-WP4 飞书 WS | 4 | 6 |
| M8.1-WP5 Slack | 3 | 4.5 |
| M8.1-WP6 email IDLE | 2 | 3 |
| M8.1-WP7 email 配置 | 1 | 2 |
| M8.2-WP1 | 1.5 | 2 |
| M8.2-WP2 | 1.5 | 2.5 |
| M8.3-WP1–WP9 | 24 | 40 |
| **包内合计** | **44** | **72** |
| **对外口径（含上限 1.5 pd 缓冲）** | **44** | **73.5** |

**卡片对应（2026-12-02 复核）**：M8.0-WP1 → #139（`kind=design`，Scribe 执行）；M8.1-WP1 → #235；M8.1-WP2 → #232；M8.1-WP3 → #233；M8.1-WP4 → #234；M8.1-WP5 → #141；M8.1-WP6 → #239；M8.1-WP7 → #240；M8.2-WP1 → #143；M8.2-WP2 → #144；M8.3 期子卡 → #461，M8.3-WP1–WP9 → #462–#470。19 个工作包 + 1 张 M8.3 期子卡均带 Automation 块；工作包与 #144 的原生 blocked_by 已按 DAG 建立并回读。

**估时复算**：原表（Slack + Telegram 两渠道）10.0–15.0 pd；迁出 Telegram（2.5–3.5 pd）剩 7.5–11.5 pd；迁入企微回调 + AIBot + 飞书（10–16 pd）后为 17–27 pd。

2026-11-26 追加 email 两包（3–5 pd，源于 E.1-4 Gmail 路线裁决后的实现缺口复核）后逐包复算：

- 下限：0.5+0.5+3+3+4+3+2+1+1.5+1.5 = **20**
- 上限：1+1+5+5+6+4.5+3+2+2+2.5 = **32**
- 对外口径 **53–87.5 pd** = 下限不另加缓冲、上限再加 1.5 pd 缓冲（评审、真机段、MCP 互操作与三平台命令执行的不确定性集中在上限侧）

## 版本计划

- milestone：`M8 · v0.6.0 渠道补齐与 MCP 协议支持`
- 期序：主线第 8 期（order: 8）
- 排期：原 W48–W51（4 周）估算随范围变化失效，**待重排**
- 发版：manual minor（`workflow_dispatch` 输入 `minor`），三平台资产 + sha256 + 裸 ubuntu:24.04 容器冒烟
