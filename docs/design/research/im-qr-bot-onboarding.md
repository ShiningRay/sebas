# IM 扫码建 Bot 调研：飞书 / 钉钉 / 企业微信 / 微信

- 调研日期：2026-12-15
- 方法：逐读 Hermes Agent 官方插件、OpenClaw 官方仓库扩展与 dsh-im 5.14.1 源码；
  对四个平台的注册端点做了不扫码的只读探测（init / begin / generate），未完成真实扫码授权。
- 结论速览：四家实现都不"造号"，而是向平台侧注册，由平台托管扫码页完成应用/机器人创建，
  再把凭据回传给本机。飞书是官方 RFC 8628 设备授权（有 SDK 文档）；钉钉同为设备授权；
  企微、微信是平台生态接入端点，扫码即建（绑定）机器人。dsh-im 把四条流程统一为
  `provision.begin/poll/verify/cancel` 的宿主态状态机。

---

## 0. 通用流程

1. 本机后端调用平台注册端点，拿 `device_code`（或 `scode`）与一条验证 URL（`verification_uri_complete` / `auth_url`）。
2. 本机把 URL 渲染成二维码（终端 ASCII 或设置页图片），用户用对应 App 扫码。
3. 平台托管页里由用户确认创建/授权（可选新建应用、选已有应用、预置权限）。
4. 本机轮询注册端点，平台返回凭据（app_id/app_secret、client_id/client_secret、botid/secret、bot_token）。
5. 凭据落入 secret store，再建立长连接（WebSocket / Stream / 长轮询）。

全流程本机不填管理员密码，二维码里只有平台 URL 与一次性设备码。

## 1. 飞书 / Lark（官方设备授权，RFC 8628）

- 端点：`POST https://accounts.feishu.cn/oauth/v1/app/registration`（Lark 用 `accounts.larksuite.com`）。
- 三步：
  - `action=init`：返回 `supported_auth_methods`（实测飞书为 `["client_secret"]`，Lark 另有 `private_key_jwt_local_keypair`）。
  - `action=begin&archetype=PersonalAgent&auth_method=client_secret&request_user_info=open_id`：
    返回 `device_code`、`user_code`、`verification_uri(_complete)`（`open.feishu.cn/page/launcher?user_code=...`）、`interval`、`expires_in`（实测 3600 秒、间隔 5 秒）。
  - `action=poll&device_code=...`：`authorization_pending` / `slow_down` / `access_denied` / `expired_token`，成功返回 `client_id`、`client_secret`、`user_info.open_id`、`tenant_brand`。
    轮询态按 RFC 8628 走非 2xx＋error body（2026-12-18 真机实证：未授权 poll → HTTP 400＋`{"error":"authorization_pending","error_description":"","code":20094}`；`init`/`begin` 均 200）。
- 扫码页支持：新建应用或选已有应用；`addons`（gzip+base64url 的 scopes/events/callbacks）预置权限、`createOnly` 禁止选已有应用、`appId` 改为增量更新已有应用、`appPreset` 预填名称/头像/描述、`from`/`source`/`tp` 为调用方标识。
- 现成 SDK：`@larksuiteoapi/node-sdk`（1.61.1+）的 `registerApp`，返回 `client_id` / `client_secret`，支持 `onQRCodeReady`、`onStatusChange`、`appPreset`、`addons`、`createOnly`、`appId`。
- Hermes：官方 feishu 插件 `adapter.py` 自己实现了 init/begin/poll（`from=hermes&tp=hermes`），扫码后默认 WebSocket 长连接。
- OpenClaw：核心扩展 `extensions/feishu/src/app-registration.ts` + `setup-surface.ts` 实现同一流程，
  入口 `openclaw channels login --channel feishu`；扫码后把 DM 权限锁到扫码者的 open_id（`dmPolicy: allowlist`）。
- dsh-im：直接用 `lark.registerApp`，`createOnly: true`、`appPreset`（名称带 `{user}`）、
  `addons.preset: false` 并显式列出租户 scopes、事件 `im.message.receive_v1`、回调 `card.action.trigger`；
  权限补全走 `appId` + 增量 addons 的再扫码流程。
- 参考：[飞书一键创建应用（NodeJS）](https://open.feishu.cn/document/mcp_open_tools/integrating-agents-with-feishu/scan-to-create-an-app-in-one-click-nodejs)。

## 2. 钉钉（设备授权 + Stream Mode）

- 端点：`https://oapi.dingtalk.com/app/registration/{init,begin,poll}`。
- 三步：
  - `init` `{source}` → `nonce`（实测 `expires_in=300`）。
  - `begin` `{nonce}` → `device_code`、`user_code`、`verification_uri(_complete)`（`open-dev.dingtalk.com/openapp/registration/openClaw?user_code=...`，`expires_in=7200`、`interval=2`）。
  - `poll` `{device_code}` → `status` 为 `WAITING` / `SUCCESS` / `FAIL` / `EXPIRED`，`SUCCESS` 返回 `client_id`、`client_secret`（即应用的 Client ID / Client Secret），后续走钉钉 Stream Mode 长连接。
- `source` 是渠道调用方标识：OpenClaw 官方钉钉连接器默认 `DING_DWS_CLAW`（可用 `DINGTALK_REGISTRATION_SOURCE` 覆盖），Hermes 的 Labs 插件默认 `openClaw`，dsh-im 用 `DING_DWS_CLAW`。
- Hermes：Labs 插件 `dingtalk/dingtalk_auth.py` 实现同一流程，扫码页显示 OpenClaw 品牌页（Hermes 输出里明示）。
- OpenClaw：官方渠道目录没有钉钉；钉钉官方另有 `DingTalk-Real-AI/dingtalk-openclaw-connector` 插件，`src/device-auth.ts` 实现同一设备授权。

## 3. 企业微信（扫码创建智能机器人）

- 端点：`GET https://work.weixin.qq.com/ai/qc/generate?source=<标识>&plat=<1mac|2win|3linux>` → `data.scode`、`data.auth_url`；`GET /ai/qc/query_result?scode=...` → `data.status`（`success` / `expired` / `timeout` / `fail`），成功返回 `data.bot_info.botid` 与 `data.bot_info.secret`。
- 扫码页文案是"一键创建智能机器人"；创建的是企微智能机器人（WebSocket 长连接），不是自建应用，也不是群 webhook 机器人。
- Hermes：Labs 插件 `wecom/adapter.py` 的 `qr_scan_for_bot_info`，`source=hermes`，轮询间隔 3 秒、总时长 5 分钟。
- dsh-im：`WecomQrAuth` 用 `source=deepseek-harness`，按系统取 `plat`，成功回传 botid/secret 后落 secret store。
- OpenClaw：渠道为腾讯官方外部插件 `@wecom/wecom-openclaw-plugin`；扫码流程在腾讯的 `@wecom/wecom-openclaw-cli` 内（`source=wecom-cli`，同两个端点），插件本体不直接调这两个端点。
- 参考：[企业微信 AI 机器人官方文档](https://open.work.weixin.qq.com/help?doc_id=21657)。

## 4. 微信（腾讯 iLink Bot API，扫码绑定）

- 端点：`POST https://ilinkai.weixin.qq.com/ilink/bot/get_bot_qrcode?bot_type=3`（`body: { local_token_list }`，最多 10 个本机已有 token）→ `qrcode`（一次性令牌）与 `qrcode_img_content`（`liteapp.weixin.qq.com/q/...` 的扫码 URL，二维码要编码后者而非裸 hex）；`GET ilink/bot/get_qrcode_status?qrcode=...` 轮询。
- 状态机（比飞书更复杂）：`wait`、`scaned`、`confirmed`、`expired`、`scaned_but_redirect`（换 host 继续轮询）、`need_verifycode`（要输入微信弹出的数字）、`verify_code_blocked`、`binded_redirect`（已绑定过）。
- `confirmed` 后返回 `ilink_bot_id`、`bot_token`、`baseurl`、`ilink_user_id`；之后是 `getupdates` 长轮询收发消息。
- 语义是"用微信扫码把一个 iLink 机器人身份绑定到本机"，机器人身份形如 `...@im.bot`，普通微信群通常不投递消息。它不创建应用，也没有可见的开发者后台后台应用。
- Hermes：官方 weixin 插件 `qr_login`（`bot_type=3`，480 秒超时，刷新最多 3 次）。
- OpenClaw：腾讯官方外部插件 `@tencent-weixin/openclaw-weixin`，`openclaw channels login --channel openclaw-weixin` 触发扫码，`login-qr.js` 用同一组端点（`DEFAULT_ILINK_BOT_TYPE="3"`）。
- dsh-im：`weixin-api.mjs` 用同一组端点，并支持 `provision.verify` 提交 4-8 位验证码、处理 `scaned_but_redirect`。

## 5. 三家实现对照

| 渠道 | Hermes Agent | OpenClaw | dsh-im |
| --- | --- | --- | --- |
| 飞书 | 官方插件自写 device flow | 核心扩展自写 device flow，扫码后锁 DM 到 owner | 调 lark SDK `registerApp` + `addons` 预置权限 |
| 钉钉 | Labs 插件，`source=openClaw` | 无官方渠道；钉钉官方外部插件同流程 | 自写 device flow，`source=DING_DWS_CLAW` |
| 企业微信 | Labs 插件 `source=hermes` | 腾讯官方外部插件 + 腾讯 CLI 扫码 | 自写 `qc` 流程，`source=deepseek-harness` |
| 微信 | 官方插件 iLink 扫码 | 腾讯官方外部插件 iLink 扫码 | 自写 iLink 扫码，支持二次验证码 |

共同点：都只当"轮询客户端"，二维码由平台托管页消费；都处理过期刷新与域名切换；都把回传凭据当最终产物。

dsh-im 的工程差异：

- 宿主态状态机：每个渠道控制器持 `attemptId`、`state`（`starting`/`pending`/`scanned`/`authorizing`/`creating`/`connecting`/`failed`/`expired`/`cancelled`）、`expiresAt`、`pollInterval`；一次只允许一个活跃 attempt。
- 前后端分离：RPC 只有 `provision.begin`/`poll`/`verify`/`cancel`，device_code 与 secret 不出宿主进程；二维码图片在宿主侧用 `qrcode` 生成 data URL 下发给设置页。
- 错误分层：`qr.begin`、`qr.encode`、`qr.poll`、`qr.verify`、`credential.save` 等阶段 + 脱敏后的公开错误码。
- 凭据：只存 `secretRef`，secret 走 DSH credential store；一个渠道支持多 bot、每个 bot 独立工作区/模型/会话绑定。
- 默认访问策略：扫码新建的飞书、QQ 机器人默认允许所有人（与 OpenClaw 锁 owner 的取向不同）。

## 5.1 其他产品化接入：无问芯穹 AgentWorks

[AgentWorks 飞书接入文档](https://docs.infini-ai.com/agent-works/use/feishu-channel.html) 的"扫码创建"是飞书同一设备授权的产品化：
管理员在飞书侧扫码，选择新建应用或使用已有应用，流程默认申请通讯录（部门/用户/邮箱/工号等）权限；
授权成功后渠道账号自动上线。文档还强调一个 App ID 只对应一个启用的渠道账号，避免重复连接。

## 6. 对 Sebas 的启示

- 需要更正旧结论：飞书、钉钉、企微都有可用的扫码建 Bot 通道，微信 iLink 是扫码绑定机器人身份；这些是平台"生态接入"端点，不是公开的通用开放 API，`source` 标识与灰度决定可用性。
- 最标准、最稳的是飞书：RFC 8628 + 官方 SDK 文档 + 可预置权限；钉钉三接口也很轻；企微一个 GET 取码 + 一个 GET 取结果更轻；微信只做绑定语义，别当建应用。
- 若 Sebas 要接：抽象一层 onboarding（`begin/poll/verify/cancel` + 过期/取消/单活），平台适配器只实现各家的取码与轮询；凭据进现有 keys/credential 层；新 bot 的默认访问策略必须显式选择。

## 未验证

- 未用真实管理员账号完成一次扫码授权；凭据返回形状与后续长连接来自源码与公开文档，探测只验证了端点可达与 init/begin/generate 响应。
- 钉钉与企微的注册端点没有查到公开的 API 文档页；`source` 是否有白名单、灰度限制未验证。
- OpenClaw 企业微信的扫码触发点只在腾讯 CLI 包里核实到实现，未在 OpenClaw 流程中实跑。
- 微信 iLink 的 `need_verifycode` 二次验证只在源码中看到处理逻辑，未实测。
