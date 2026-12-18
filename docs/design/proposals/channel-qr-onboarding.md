# 渠道扫码建 Bot：统一 onboarding、设备授权与凭据落地（Proposal）

> 状态：**accepted**（2026-12-15 定稿）；实现排期 M8.7，工作包见
> [plan/wbs/m8-onboarding.md](../plan/wbs/m8-onboarding.md)。
> Tracking：[Proposal #817](https://github.com/ShiningRay/sebas/issues/817)；
> [裁决评论](https://github.com/ShiningRay/sebas/issues/817#issuecomment-7726031962)；
> [研判与五项裁决](https://github.com/ShiningRay/sebas/issues/817#issuecomment-7725514466)。
> 关联：[interactive-setup.md](interactive-setup.md) §9（外部渠道向导扩展）、
> [accounts 写命令族 #692](https://github.com/ShiningRay/sebas/issues/692)、
> [spec/05-multi-account.md](../spec/05-multi-account.md) §5.5/§5.6、
> [spec/10-security.md](../spec/10-security.md)。
> 依据调研：[research/im-qr-bot-onboarding.md](../research/im-qr-bot-onboarding.md)。
> 本文职责：定义扫码接入的状态机、平台适配器契约、凭据落地与安全边界；
> 不重复定义 setup 事务与 vault 语义（归 interactive-setup 与 spec §10）。
> 修订记录：2026-12-15 初稿并定稿（accepted-design，排期 M8.7）；
> 2026-12-19 补钉钉与个人微信另立 Proposal 的指引（小改，不改变本期范围）。

## 1. 背景与问题

新渠道接入靠手抄凭据。`sebas setup` 的渠道步骤（`src/platform/setup/channel_accounts.cr`）
对每类渠道逐项询问凭据；`channels.<type>.accounts[].credentials` 在校验期要求必填项齐全
（`src/platform/config/loader.cr` 的 `validate_*_account`）。这条路径有三个问题：

1. **凭据靠人抄**：飞书要 App ID + App Secret，企微 app-callback 要 corpid/agentid/token/aes_key/secret；
   中间还要去开发者后台建应用、开能力、订阅事件。抄错一处或漏订阅一个事件，到运行期才暴露。
2. **形态与凭据表错位**：企微 `mode: aibot-longconn` 要 `corpid` + `aibot_secret`
   （`src/platform/config/loader.cr` 的 `validate_wecom_account`），而 setup 的
   `CHANNEL_CREDENTIALS["wecom"]` 仍是 app-callback 四件套；`ChannelAccount` 拒绝未知凭据名
   （`src/platform/setup/channel_accounts.cr` 的构造校验），aibot 的凭据无处可填。
3. **凭据表本身已漂移**：M8.1-WP2 给 app-callback 加了第 5 个必填 `secret`，
   `CHANNEL_CREDENTIALS["wecom"]` 没跟着扩，向导「凭空少问一项」，写出的配置自过不了 Loader。
   该缺陷按裁决 Q5=A 单独开 bug 卡先修（见 §11），不在本提案的工作包内。

平台侧已有扫码通道（本轮只读探测 + 三方源码核实，见调研文档）：

- **飞书**：官方设备授权（RFC 8628），`POST https://accounts.feishu.cn/oauth/v1/app/registration`
  的 `action=init/begin/poll`；扫码授权后返回 `client_id`（App ID）与 `client_secret`（App Secret）。
- **企业微信**：`GET https://work.weixin.qq.com/ai/qc/generate?source=&plat=` 取 `scode` 与 `auth_url`，
  `GET /ai/qc/query_result?scode=` 成功后返回 `bot_info.botid` 与 `bot_info.secret`（智能机器人）。
- 钉钉（Stream Mode）与个人微信（iLink）也有同类通道，但 Sebas 尚无这两个渠道适配器：
  `CHANNEL_TYPES` 只有 `email/wecom/lark/telegram/slack/tui`，扫码建完只会得到一个连不上的账号；
  两者后分别由 [#873](https://github.com/ShiningRay/sebas/issues/873) 与
  [#871](https://github.com/ShiningRay/sebas/issues/871) 另立渠道 Proposal。

## 2. 目标与非目标

目标：

- `sebas setup` 的渠道步骤提供「扫码创建」：终端显示二维码与链接，用户扫码确认后自动拿凭据、
  写入 vault、写账号配置、探测连接，失败有明确回执且不留半态。
- 首期覆盖 **飞书 + 企业微信智能机器人**；手工填凭据路径保持可用，不因新增路径而降级。
- 同一个 onboarding 内核同时服务 `sebas setup` 与 `sebas accounts create --qr`（裁决 Q2=B），
  两者复用同一 service 与同一套校验，不出现第二条写配置路径。
- 设备码与凭据不外泄：不进 answers.json、不打印、不落日志、不进终端重放。
- 过期、拒绝、超时、取消、网络错误都有可读回执；取消或失败不留下 vault 条目或半写配置。

非目标：

- 不做钉钉与个人微信渠道（另立渠道 Proposal，先补适配器：钉钉见
  [dingtalk-channel-onboarding.md](dingtalk-channel-onboarding.md)，
  个人微信见 [weixin-qqbot-telegram-channel-onboarding.md](weixin-qqbot-telegram-channel-onboarding.md)）。
- 不做 Web 管理台扫码入口（#650 落地后复用同一设备流，不在本期）。
- 不做浏览器 OAuth、不做图形安装器、不做凭据云同步。
- 不改 setup 的 Provider/Model/Agent/Binding 四步，不改其事务与回滚语义。

## 3. 核心设计

### 3.1 统一 onboarding 状态机

```text
begin → qr_ready → polling → (slow_down | domain_switch) → authorized
      → credential_store → config_commit → probe → done
                            ↘ cancelled / expired / denied / failed
```

契约：

- **单活**：同一进程同时只允许一个 onboarding attempt；新 attempt 开始即取消旧的（含中止其轮询）。
- **attempt 身份**：`begin` 生成 attempt id，后续 `poll`/`cancel` 必须携带同一 id；不属于当前
  attempt 的 device code 一律拒绝，避免并发 `sebas setup` 互相吃掉结果（研判评论 §三.1 的硬约束）。
- **过期与刷新**：平台给出 `expires_in` 与 `interval`；到期前刷新二维码（最多 3 次，与 Hermes 的
  `wx` 实现同口径），超过上限转 `expired`。
- **节流**：`slow_down` 按平台要求加大间隔（飞书 +5s），不做固定 1 秒硬轮询。
- **取消**：`cancel` 幂等；取消后不得再写 vault 或配置。
- **域切换**：飞书扫码人若属 Lark 租户（`user_info.tenant_brand == "lark"`），轮询端点整体切到
  `accounts.larksuite.com`，且只切一次。
- **禁止「看起来成功」**：凭据写入后必须探测连接；探测失败时配置可留、但回执必须是
  「已保存、连接未验证」，不得报成功。

### 3.2 平台适配器契约

每个平台实现三个纯 HTTP 动作，由状态机驱动；适配器不碰配置与 vault：

```crystal
module Onboarding
  abstract class Provider
    abstract def begin(ctx : AttemptCtx) : BeginResult     # {verification_url, expires_at, interval, domain}
    abstract def poll(state : PollState) : PollOutcome     # waiting / slow_down / domain_switch / authorized / expired / denied
    abstract def credentials(result : Authorized) : Hash(String, String)
  end
end
```

- **飞书**（`lark`）：`begin` 传 `archetype=PersonalAgent`、`auth_method=client_secret`、
  `request_user_info=open_id`；二维码 URL 追加来源标识与 `createOnly=true`（只允许新建，
  避免误改已有应用）；`addons` 预置 lark 适配器实际需要的租户 scope、事件与回调
  （事件 `im.message.receive_v1`；回调 `card.action.trigger`；scope 以 `src/channels/lark/` 现用能力为准，
  在实现卡里逐条列出，不在此凭空扩范围）。成功后 `credentials` = `{app_id, app_secret}`，
  `platform` 按 `tenant_brand` 取 `feishu.cn`/`larksuite.com`，账号写 `receive: ws-longconn`。
- **企业微信**（`wecom`）：`begin` 用 `generate?source=sebas&plat=<os: 1/2/3>`；`poll` 用
  `query_result?scode=`；成功后 `credentials` = `{bot_id, aibot_secret}`（裁决 Q3=A 新增 `bot_id`；
  `corpid` 保留为读回退），账号写 `mode: aibot-longconn`。
- 端点白名单写死在适配器内（只允许上述 HTTPS 主机），不复用用户可配的 base URL；
  自建反代需求走既有 `api_base_url` 字段，与本 onboarding 无关。

### 3.3 凭据与配置落地

沿用 #560 的引用口径：YAML 只写 `keyring:<channel>/<account>/<name>` 指针，真值进 vault。

顺序（每步失败即停，不跳步）：

1. `credentials` 校验形状（非空、无多余键）→ 生成 `credential_refs` 映射。
2. **先写 vault**，再写配置：写配置失败时按引用回滚已写条目（与 setup 事务的
   「vault → 配置 → persona 逆序回滚」同向）。
3. 写配置走 setup 事务的原子替换与基线守卫，经既有热更新管线返回 `accepted / restart_required`。
4. 探测：飞书用 tenant_access_token + bot info；企微用 aibot 长连接握手或等价探测。
   探测结果写进回执，不写进配置。

新增 `bot_id` 的兼容读路径：企微 aibot 适配器取 bot id 时先读 `bot_id`，缺失回落 `corpid`；
Loader 对 `mode: aibot-longconn` 接受 `bot_id` 或 `corpid` 任一（二者皆缺才报错）；
新写路径一律写 `bot_id`。旧配置零改动可用。

### 3.4 默认访问策略（裁决 Q4=A）

扫码新建的账号默认：

- 单聊只允许扫码者本人（飞书用扫码返回的 `open_id`；企微按平台返回的创建者标识；
  平台未返回时**不放行任何人**并提示手工配置，不降级为「全开放」）。
- 群聊默认关闭，需显式配置后开放。
- 扫码者不自动成为管理员，也不自动获得提升命令权限。

### 3.5 入口

- `sebas setup`：在渠道步骤内按渠道提供「扫码创建 / 手工填写」二选一；扫码分支复用
  Detect → Channel → Review → Commit 的既有框架，插入 §3.1 子状态机，不扩成超长问卷。
- `sebas accounts create --qr`：与 setup 共用 §3.1 内核与 §3.3 落地服务；命令形状已随 #692
  定稿（[accounts-admin-write.md](accounts-admin-write.md) §7），入口由 M8.8-WP4（#849）承接。

## 4. 二维码渲染

现状：`shard.yml` 无任何 QR 依赖，`shard.lock` 也没有。

取舍（定稿口径）：

- **不引入第三方 QR shard**。理由：供应链面 + 新平台编译风险，而扫码建 Bot 只需要
  把一段 URL 编成 QR 矩阵，属可自证的纯算法。
- 实现自带的最小 QR 编码器（byte mode + 纠错等级 L/M + 自动版本选择），放
  `src/platform/onboarding/qr.cr`，配独立 spec（含版本/纠错/边界用例与已知测试向量）。
- 渲染：终端按半块字符（`▀`/`▄`/`█`）两行一字输出，保留静区；同时**始终打印可点击 URL**，
  二维码渲染失败不阻断流程（用户可复制 URL 到手机打开）。
- 非 TTY 或 `--non-interactive`：不渲染二维码，回执给 URL 并明确说明需人工完成扫码，
  不静默卡住。

## 5. 安全与失败语义

- 设备码、secret 只存在进程内存；回执与日志按既有脱敏口径处理（不含 secret、完整凭据指纹、原始异常体）。
- 端点固定 HTTPS；复用现有传输守卫；不跟随重定向到非白名单主机。
- 平台返回的凭据缺字段即判失败，不写入半套凭据。
- 同一 app/bot 只允许一条长连接：账号已存在且凭据指纹相同时提示「已存在」并结束；
  不同源但同 app_id 时拒绝写入并提示先删除旧账号（避免互踢）。
- 取消与失败路径不回滚用户已有配置：只回滚本次 attempt 自己写入的内容。

## 6. 验收口径

- 扫码全链路（终端二维码 → 手机扫码 → 自动写配置 → 探测）在飞书与企微各跑通一次，录屏或逐步骤记录入证。
- 手工填凭据路径回归通过：既有 email/wecom/lark/slack 配置生成与校验不变。
- 取消、过期、拒绝、网络中断、探测失败五条失败路径各自有可复现用例，且不留下 vault 条目或半写配置。
- `bot_id` 新字段与 `corpid` 回落双路径都有 spec；旧配置零改动可加载。
- 默认访问策略有 spec：未返回创建者标识时不放行任何人。
- `crystal spec`、`crystal tool format --check`、ameba 0 issues、`make release` 三平台绿；
  `ruby tools/check_docs.rb` FAIL=0。

## 7. 风险

- 企微/钉钉/微信的扫码端点是依赖 `source` 标识与灰度的生态接入端点，无公开通用 API 文档，
  可能变动或被限流；飞书有官方 SDK 文档，风险最低。
- 飞书扫码页可能要求租户管理员发布/审批；企微创建智能机器人可能只有管理员可操作。
  权限不足时必须给可读回执，不得伪装成功。
- 自带 QR 编码器是新增的自研面，必须配测试向量；编码错误会导致「扫不出」，属高感知缺陷。
- 平台返回的创建者标识形状未在真实扫码中验证（本轮未扫码），可能需要按平台补齐。

## 8. 与 #692 的关系

裁决 Q2=B：本期同时提供 `sebas setup` 扫码与 `sebas accounts create --qr`，并推动 #692
（账号写命令族）定稿。2026-12-16 #692 accepted-design，边界如下：

- #692 契约见 [accounts-admin-write.md](accounts-admin-write.md)：负责命令族整体形状
  （`status/create/update/delete/enable/disable/rotate-credential`）、管理面 service 落点与 vault 凭据落点。
- 本提案负责 `create --qr` 的扫码分支与 onboarding 内核；`sebas setup` 分支已随 #823 交付，
  `accounts create --qr` 顺延部分由 M8.8-WP4（#849）承接并复用同一套账号写入原语。
- 命令的鉴权、回执、幂等形状跟 #692；不并行造两套写路径。

## 9. 未验证

- 四个平台的端点只在扫描前握手上做过只读探测（飞书 `init/begin`、企微 `generate`），
  **没有任何平台完成真实扫码授权**；创建后 `addons` 是否如期生效需真机复核。
- 企微扫码返回的创建者标识、以及 `bot_info` 在异常路径下的字段缺失行为未实测。
- 飞书租户管理员的发布/审批是否为必经步骤，取决于租户配置，未实测。

## 10. 工作包与排期

见 [plan/wbs/m8-onboarding.md](../plan/wbs/m8-onboarding.md)：M8.7 五包（含期子卡）；原依赖 `#692` 定稿与 Q5 的 bug 卡修复均已解除（#692 于 2026-12-16 accepted-design；#818 已修）。`accounts create --qr` 后续入口由 [m8-accounts-admin.md](../plan/wbs/m8-accounts-admin.md) 的 M8.8-WP4（#849）承接。
