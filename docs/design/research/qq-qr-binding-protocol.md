# QQ 扫码绑定协议调研与许可依据（#1124，2026-12-23）

> 背景：Maintainer 指令「网上找一下QQ扫码建智能体的方案并接入」。本文记录网上方案核查、
> 许可边界与协议字段依据，作为 `src/platform/onboarding/qqbot.cr` 的独立实现参考与验收底稿。

## 1. 网上方案核查结论

| 方案 | 形态与许可证 | 是否可随 Sebas 单二进制分发 | 结论 |
|---|---|---|---|
| `@tencent-connect/qqbot-connector`（npm latest 1.2.0，2026-07-07 发布） | 官方扫码 SDK；npm `license: "UNLICENSED"`，包内无 LICENSE 文件，混淆构建 | **否**：UNLICENSED 不可复制/再分发；且依赖 Node>=18 | 不引入、不复制代码、不打包 npm 产物 |
| QQ 开放平台网页「快速搭建 AI 私人 QQ 助理」 | 官方网页流程：手机 QQ 扫码登录网页 → 点击创建机器人 → 拿到 AppID/AppSecret | 不涉及分发 SDK | 平台侧新建仍在网页完成；Sebas 扫码只绑定已有机器人 |
| `@tencent-connect/dsh-qqbot`（腾讯官方 DSH 插件） | **MIT**（Copyright (c) 2026 Tencent Connect）；绑定服务在宿主调 connector | 插件本身 MIT，但其绑定核心仍调上述 UNLICENSED 包 | 仅参考其会话生命周期状态机设计（取消/刷新/不泄露 secret） |
| `deepseek-ai/deepseek-harness` 的 `packages/experimental/im-connector-qq` | **MIT**（Copyright (c) 2026 DeepSeek）；`src/binding.ts` 独立直连平台 HTTP 接口，不依赖 connector 包 | **协议实现可参考**：MIT 允许独立实现与借鉴，保留署名 | 主要协议字段与 AES-256-GCM 格式核对依据 |
| 第三方自研插件（如 `dsh-qqbot-lite`） | 公开宣称零依赖自研手机 QQ 扫码绑定 | 闭源/打包形态不一 | 佐证 `q.qq.com/lite/*` 协议可被外部客户端独立调用 |

QQ 官方公开文档《Agent 接入》（`https://bot.qq.com/wiki/agent-qqbot`）明确「创建机器人、安装 QQ 插件、扫码连接」三步流程，
说明「扫码绑定/连接」是官方对 Agent 客户端公开的接入方式；扫码页默认把未报备来源显示为「第三方机器人」。
官方 README 注明：如需在扫码页展示平台名称或商务合作，可联系 `qq_bot_api@tencent.com`。因此 Sebas 默认 `source` 留空（不冒用 `openclaw` / `dsh-qqbot` 等已报备标识）。

## 2. 协议字段与密码学格式（MIT 交叉核对）

- **创建任务**：`POST https://q.qq.com/lite/create_bind_task`
  - 请求 JSON：`{"key": "<base64 编码的 32 字节随机 key>"}`（每次任务独立随机生成）。
  - 响应 JSON：`{"retcode": 0, "msg": "...", "data": {"task_id": "..."}}`；`retcode != 0` 或缺 `task_id` 视为创建失败。
- **扫码页 URL**：`https://q.qq.com/qqbot/openclaw/connect.html?task_id=<task_id>&source=<source>&_wv=2`（`_wv=2` 是 QQ 内嵌浏览器参数）。
- **轮询结果**：`POST https://q.qq.com/lite/poll_bind_result`，请求 JSON `{"task_id": "..."}`。
  - 成功外层：`retcode == 0`。`data.status` 数字：`1` 等待中，`2` 已绑定，`3` 已过期。
  - `status == 2` 字段：`bot_appid`（字符串或数字）、`bot_encrypt_secret`（base64 字符串）、`user_openid`（扫码用户对该 bot 的 openid，可选）。
  - 密文布局：`base64( IV[12 字节] || ciphertext || auth_tag[16 字节] )`，算法 `aes-256-gcm`，密钥为 begin 阶段的 32 字节 `key`（无 AAD）。
  - 解密后 UTF-8 文本即 AppSecret（非空校验），连同字符串化后的 `app_id` 以精确键集 `{app_id, app_secret}` 交 `Landing` 写 vault 与 `credential_refs`。
- **轮询容错与过期**：官方客户端 2s 轮询；单次 poll 的网络异常 / 非 JSON / `retcode != 0` 视为瞬时错误在下一间隔重试，但因 Sebas 会话有 `expires_at`（10 分钟）与刷新上限（3 次）而不会无限吞错。`status == 3` 返回 `PollStatus::Expired` 结束当前 attempt。

## 3. Sebas 侧映射与安全红线

- 凭据键集 `app_id / app_secret`（`Landing::CREDENTIAL_KEYS["qqbot"]` 既有定义）；`app_id` 同时写 YAML 顶层标量字段（`QqbotAccount#app_id` 是 Loader 强制非空且跨账号唯一的非秘密字段）和 vault `credential_refs.app_id`；`app_secret` 只进 vault（`GatewayAdapter` 从 vault 读 `app_secret`）。
- 顶层 `app_id` 与 refs 通过 `LandingAccount` 载体合并（同钉钉 `LandingAccount` 模式），不修改 `ChannelAccount::CHANNEL_FIELDS` 闭表，避免 setup 手工向导把 `app_id` 作为非秘密字段问两遍。
- 身份与 owner-only：`InboundMessage.peer` 在 `Qqbot` 运行期编码为 `c2c:<user_openid>` / `group:<group_openid>`，故 `Provider#creator` 返回 `"c2c:" + user_openid`；`Landing` 以 `creator` 原样写 `bindings[].peer`，确保扫码者单聊可路由到目标 agent 而外部消息被 owner-only 闸拦截。平台未返回 `user_openid` 时 `creator = nil`，不写 Binding（fail-closed）。
- 密钥与密文不进日志/回执/异常消息/YAML；`create_bind_task` 报错只含 `retcode`；请求 URL 恒由固定常量 `https://q.qq.com` + 固定路径拼接，`state.domain` 仅作白名单校验不作请求主机来源（SSRF 防护）。
- QQ 扫码不实现 `verify`（平台此流程无短信/数字验证码步骤）。

## 4. 第三方许可与署名（MIT）

本实现为独立 Crystal 代码；协议接口与密文格式的理解参考了下列 MIT 许可材料，按 MIT 要求保留版权声明与许可文本：

- `deepseek-ai/deepseek-harness`（`packages/experimental/im-connector-qq/src/binding.ts`）：MIT License, Copyright (c) 2026 DeepSeek。
- `tencent-connect/dsh-qqbot`（`src/setup/binding-service.ts`）：MIT License, Copyright (c) 2026 Tencent Connect。
- 明确未复制、未分发 `@tencent-connect/qqbot-connector`（UNLICENSED）的任何代码。

```text
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## 5. 未验证项（真机走查归 Maintainer / Verifier）

- 手机 QQ 真实扫码确认、`source` 为空时页面是否稳定显示「第三方机器人」及可正常授权。
- 真实 `poll_bind_result` 的字段命名/数字类型与 `bot_encrypt_secret` 在真网环境的一次性解密成功率。
- 绑定后自动写 `c2c:<user_openid>` Binding 下的真实 C2C 单聊往返，以及群聊 @（需另加 `group:` Binding 与群主授权）。
- 官方 `GET /gateway` 返回 WSS 主机是否恒在 `ALLOWED_WSS_HOSTS`（`api.sgroup.qq.com`）内。
