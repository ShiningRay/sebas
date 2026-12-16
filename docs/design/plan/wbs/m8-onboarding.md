# development-plan M8.7 · 渠道扫码建 Bot（7.5–12.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M8.6 对话层命令](m8-commandset.md) ｜ [M8.5 进程视图](m8-processes.md)
> 契约：[channel-qr-onboarding.md](../../proposals/channel-qr-onboarding.md)；
> Proposal [#817](https://github.com/ShiningRay/sebas/issues/817) 已 accepted-design 并排入 M8。

## 1. 范围与裁决

M8.7 把「扫码建 Bot」做成 setup 与管理面共用的一条 onboarding 内核，首期覆盖已有渠道。

- 范围：飞书（设备授权）与企微智能机器人（扫码建机器人）；钉钉 Stream Mode、个人微信 iLink
  不在本期（缺渠道适配器），另立渠道 Proposal。
- 入口（裁决 Q2=B）：`sebas setup` 渠道步骤的「扫码创建」分支与 `sebas accounts create --qr`
  同期做，两者复用同一内核与同一落地服务；命令整体形状随 #692 定稿。
- 凭据（裁决 Q3=A）：企微新增 `bot_id` 承载扫码返回的 botid，`corpid` 保留为读回退。
- 访问（裁决 Q4=A）：扫码新建账号默认只允许扫码者本人单聊；群聊默认关闭；扫码者不自动成为管理员。
- 关联缺陷（裁决 Q5=A）：setup 的 wecom 凭据表缺 `secret`、aibot 凭据表缺失的既有缺陷
  单独开 bug 卡先修，不属于本子期工作包。

非目标：钉钉/个人微信渠道、Web 管理台扫码入口（#650 之后复用同一设备流）、浏览器 OAuth、凭据云同步、
setup 的 Provider/Model/Agent/Binding 四步改造。

## 2. 外部依赖

| 编号 | 依赖项 | 就绪时点 | 说明 |
|---|---|---|---|
| #692（已解除） | 账号写命令族定稿（`create --qr` 的形状、落点、鉴权与回执） | 2026-12-16 accepted-design | `accounts create --qr` 顺延部分由 M8.8-WP4（#849）承接；本子期 WP4 只交 setup 分支 |
| #21 | 企微测试企业 + 可创建智能机器人的管理员账号 | WP3 真机段前 | 用户侧动作；与既有 E.1-2 同源 |
| #22 | 飞书自建应用权限（管理员可扫码创建/发布） | WP2 真机段前 | 用户侧动作；与既有 E.1-3 同源 |

## 3. 工作包

### M8.7-WP1 onboarding 内核与二维码编码（2–3 pd）

- 目标：定义并实现与平台无关的状态机、attempt 单活、过期刷新、取消与节流，以及不依赖第三方 shard 的 QR 编码与终端渲染。
- 范围：`src/platform/onboarding/state.cr`（attempt 状态机：`begin → qr_ready → polling →
  authorized → credential_store → config_commit → probe → done`，含 `cancelled/expired/denied/failed`；
  attempt id 与 `poll`/`cancel` 绑定，跨 attempt 的 device code 拒绝）；`src/platform/onboarding/qr.cr`
  （byte mode、纠错 L/M、自动版本、半块字符渲染、静区）；非 TTY 与 `--non-interactive` 回 URL 不渲染。
- 交付物：状态机 + QR 编码器 + spec（状态迁移矩阵、并发 attempt 拒绝、过期刷新上限 3 次、取消幂等、
  QR 已知向量与边界版本）。
- 依赖：无本期前置。
- 验收：两个并发 attempt 时旧 attempt 的 device code 被拒；`slow_down` 增大间隔；取消后不再有任何写入；
  QR 输出的每个版本都能被手机相机识别（用固定向量 + 至少 3 个真实 URL 长度档实测）。

- **交付记录（2026-12-15，#820）**：
  - 状态机 `src/platform/onboarding/state.cr`：`Phase` 十一态（`qr_ready`/`polling`/`authorized`/
    `credential_store`/`config_commit`/`probe`/`done` + `cancelled`/`expired`/`denied`/`failed`），
    `Attempt` 承载 `id/phase/interval/next_poll_at/expires_at/refresh_count/domain`，
    `Session` 保证单活并按 id 拒绝跨 attempt 的 `poll`/`cancel`（`StaleAttemptError`）。
    `slow_down` 取平台 `interval_delta`，缺省兜底 `DEFAULT_SLOW_DOWN_DELTA = 5` 秒；
    `DomainSwitch` 二次触发抛 `InvalidTransitionError`；`refresh!` 超过 `MAX_REFRESHES = 3` 抛
    `RefreshLimitError`；`cancel` 幂等，终态后 `advance` 抛错。
  - QR 编码器 `src/platform/onboarding/qr.cr`：byte mode、`EcLevel::{L,M,Q,H}` 表、版本 1–40
    容量表自动选版、RS 分块与交织、BCH 格式/版本位、8 种掩码按四条惩罚分择优、半块字符渲染
    （`render(matrix, margin: 4)`）。纯 Crystal 实现，不引第三方 shard。
  - 非交互降级：`Onboarding.interactive_output?(tty, non_interactive)` 与
    `non_interactive_notice(url, platform)` —— 非 TTY 或带 `--non-interactive` 时只输出 URL 并写明
    「未渲染二维码」，不阻塞等待。
  - 对拍与实测：`spec/fixtures/qr_reference.json` 来自 node `qrcode` 的参考矩阵，逐位比较通过；
    另外用 jsQR 对飞书/企微授权 URL、短 v3 载荷、中文 UTF-8 内容四个样本实解码成功。
  - 门禁：`crystal spec spec/platform/onboarding/` 29 例 0 失败；ameba 0 issues；`crystal tool format
    --check` 通过；`ruby tools/check_docs.rb` FAIL 0。全仓 `crystal spec` 2215 例中
    `spec/tools/command_runner_spec.cr:68` 在 Windows 上失败，该例在本分支基线 `33ae261` 上同样失败，
    与本包无关。

### M8.7-WP2 飞书设备授权适配器（2–3 pd）

- 目标：`begin/poll` 走官方设备授权，`addons` 预置 lark 适配器实际需要的 scope、事件与回调。
- 范围：`src/platform/onboarding/feishu.cr`（`accounts.feishu.cn` / `accounts.larksuite.com`；
  `action=init/begin/poll`；`archetype=PersonalAgent`、`auth_method=client_secret`、
  `request_user_info=open_id`；URL 追加来源标识与 `createOnly=true`；`addons`（gzip+base64url）
  按 `src/channels/lark/` 现用能力列出租户 scope、事件 `im.message.receive_v1`、回调 `card.action.trigger`；
  `tenant_brand` 驱动域切换且只切一次）。
- 交付物：适配器、`addons` 编码器、spec（伪造 registration 服务的协议级用例：pending/slow_down/
  denied/expired/域切换/凭据缺字段）。
- 依赖：M8.7-WP1。
- 验收：模拟服务端覆盖六条状态路径；`addons` 解压后与期望 JSON 逐字段相等；
  真实扫码一次（依赖 #22），扫码后 App ID/Secret 可换到 tenant_access_token 并读到 bot info。

- **交付记录（2026-12-15，#821）**：
  - 契约 `src/platform/onboarding/provider.cr`：`PollState(domain, device_code)`、抽象类 `Provider`
    （`platform` / `begin_authorization(now)` / `poll(state)` / `credentials`）、
    `CredentialMissingError`；其余结果类型复用 WP1 的 `BeginResult`/`PollOutcome`/`PollStatus`。
  - 飞书适配器 `src/platform/onboarding/feishu.cr`：
    `FEISHU_ACCOUNTS = "https://accounts.feishu.cn"`、
    `LARK_ACCOUNTS = "https://accounts.larksuite.com"`、`ALLOWED_HOSTS` 写死，
    构造与轮询两处校验主机，越界抛 `EndpointNotAllowedError`（不联网、不回退）。
    `begin_authorization` 向 `/oauth/v1/app/registration` 发
    `action=begin` + `archetype=PersonalAgent` + `auth_method=client_secret` +
    `request_user_info=open_id` + `createOnly=true` + `from/source/tp=sebas` + `addons`，
    并在 `verification_uri_complete` 上补 `from`/`source`（不覆盖既有值）。
    `poll` 映射 `authorization_pending → Waiting`、`slow_down → SlowDown`（取平台 `interval` 增量）、
    `access_denied → Denied`、`expired_token → Expired`；成功回 `Authorized` 并记
    `{app_id: client_id, app_secret: client_secret}`。`tenant_brand="lark"` 且凭据缺失时
    只切一次域到 larksuite（`DomainSwitch`），再次缺凭据或凭据字段不全一律抛
    `CredentialMissingError`；非 Lark 租户成功时平台标为 `larksuite.com`。
    `addons` 用 gzip + base64url（无 padding），默认租户 scope
    `["im:message:send_as_bot", "im:message"]`、事件 `im.message.receive_v1`、回调
    `card.action.trigger`；`Addons.decode` 供逐字段比对。
  - spec `spec/platform/onboarding/feishu_spec.cr`：`FakeTransport` 回放预置响应并记录表单，
    覆盖白名单拒绝/轮询域越界、begin 九字段与 URL 来源标识、缺 `device_code`、非 2xx、
    poll 六条状态路径、凭据缺失与切域一次、`addons` 编码往返与 JSON 形状、三个纯函数，
    末尾另有状态机联调（`begin → pending → slow_down` 间隔 5→10 → `authorized` →
    `advance` 到 `CredentialStore`）共 20 例。
  - 门禁：`crystal spec spec/platform/onboarding/` 49 例 0 失败（含 WP1 的 29 例）；
    ameba 0 issues；`crystal tool format --check` 通过；`ruby tools/check_docs.rb` FAIL 0。
    全仓 `crystal spec` 2235 例：`spec/tools/command_runner_spec.cr:68` 在 Windows 上失败
    （基线 `33ae261` 已有，与本包无关）；`spec/sebas_spec.cr:30` 因本次运行 PATH 缺 `git`
    报 `File::NotFoundError`，把 `git` 加入 PATH 后该文件 7 例 0 失败。
    真实扫码（依赖 #22）未做，属真机验收段。

### M8.7-WP3 企微智能机器人扫码适配器与 `bot_id` 字段（2–3 pd）

- 目标：`generate/query_result` 扫码建机器人；凭据形状改成 `bot_id` + `aibot_secret` 并兼容旧 `corpid`。
- 范围：`src/platform/onboarding/wecom.cr`（`work.weixin.qq.com/ai/qc/generate?source=sebas&plat=<os>`、
  `query_result?scode=`；`success` 才取 `bot_info.botid`/`secret`，缺字段判失败）；
  `src/platform/config/schema.cr` 与 `loader.cr` 的 aibot 校验接受 `bot_id` 或 `corpid`；
  `src/channels/wecom/aibot_longconn.cr` 取 bot id 时先读 `bot_id` 再回落 `corpid`。
- 交付物：适配器、字段兼容改动、spec（新字段、旧配置回落、平台异常状态、重复扫码同 app 互斥）。
- 依赖：M8.7-WP1。
- 验收：只写 `bot_id` 的配置可加载；只写 `corpid` 的旧配置零改动可加载且适配器取到同一 bot id；
  真实扫码一次（依赖 #21），建出的机器人与 `sebas` 双向收发各一次。

- **交付记录（2026-12-15，#822）**：
  - 适配器 `src/platform/onboarding/wecom.cr`：`ACCOUNTS_BASE = "https://work.weixin.qq.com"`、
    `ALLOWED_HOSTS` 写死，构造与轮询两处校验，越界抛 `EndpointNotAllowedError` 且不发请求；
    `begin_authorization` 走 `/ai/qc/generate?source=sebas&plat=<1|2|3>`（按编译平台选 mac/win/linux，
    缺省 `expires_in=300`、`interval=3`），取 `data.scode` 与 `data.auth_url`，缺任一判
    `RegistrationError`；`poll` 走 `/ai/qc/query_result?scode=...`，`success` 才从
    `data.bot_info.botid/secret` 取凭据并映射 `Authorized`，缺字段抛 `CredentialMissingError`
    且不写凭据；`expired`/`timeout` → `Expired`、`fail` → `Denied`、其余状态 → `Waiting`；
    `errcode` 非 0 或非 2xx 判 `RegistrationError`。凭据形状 `{bot_id, aibot_secret}`。
  - `Transport` 抽象类默认 `HttpTransport`，spec 用 `WecomFakeTransport` 回放响应并记录 URL，
    不联网覆盖各条路径。
  - 兼容读路径：`loader.cr` 的 aibot 校验接受 `bot_id` 或 `corpid` 任一（皆缺报
    `credentials.bot_id or corpid is required`）；`aibot_longconn.cr` 的 `bot_id` 先读
    `bot_id`、缺失回落 `corpid`、再回落账号 id，`credential_fingerprint` 随 `bot_id` 变化。
  - spec：`wecom_spec.cr` 21 例（白名单、generate 字段与 URL、异常状态路径、缺字段、errcode、
    非 2xx、纯函数、状态机联调、重复扫码互斥）；`wecom_aibot_credentials_spec.cr` 6 例
    （bot_id 单写、旧 corpid 零改动、引用、缺两字段、缺 secret、空串）；
    `wecom_aibot_spec.cr` 增 1 例（bot_id 优先于 corpid）。
  - 门禁：`crystal spec spec/platform/onboarding/wecom_spec.cr
    spec/platform/config/wecom_aibot_credentials_spec.cr spec/channels/wecom_aibot_spec.cr`
    33 例 0 失败；ameba 689 inspected 0 issues；`crystal tool format --check` 通过；
    `ruby tools/check_docs.rb` FAIL 0。全仓 `crystal spec` 2263 例中仅
    `spec/tools/command_runner_spec.cr:68` 失败（Windows 基线既有，WP1 已记录）。
    真实扫码（依赖 #21）未做，属真机验收段。

### M8.7-WP4 落地服务与两条入口（1.5–2.5 pd）

- 目标：把凭据写入、配置原子提交、探测与回执接起来，setup 与 `accounts create --qr` 共用同一服务。
- 范围：`src/platform/onboarding/landing.cr`（凭据形状校验 → 生成 `credential_refs` → 先写 vault →
  写配置（复用 `Setup::Transaction` 的原子替换与基线守卫）→ 失败按引用回滚 → 探测 → 回执
  `accepted/restart_required/unverified`）；`src/platform/setup/wizard.cr` 渠道步骤插入「扫码创建/手工填写」
  分支；`src/platform/cli/accounts_command.cr` 增 `create --qr`（形状随 #692）。
- 交付物：落地服务、setup 分支、`accounts create --qr`、spec（vault 写失败回滚、配置提交失败回滚、
  探测失败回执为未验证、重复账号拒绝）。
- 依赖：M8.7-WP1；2026-12-16 更新：#692 已 accepted-design，本卡只交 setup 分支，
  `accounts create --qr` 后续由 M8.8-WP4（#849）承接。
- 验收：vault 写失败后无残留条目、配置未变；配置提交失败后已写 vault 条目被回滚；
  探测失败时回执含「已保存、连接未验证」；同一 app_id 已存在时拒绝并提示先删除。

- **交付记录（2026-12-16，#823）**：
  - 落地服务 `src/platform/onboarding/landing.cr`：`Landing#land(LandingRequest) : Receipt` 永不抛；
    校验渠道 ∈ {lark, wecom}、凭据键集精确匹配（lark `{app_id, app_secret}`、wecom
    `{bot_id, aibot_secret}`）、lark platform ∈ {feishu.cn, larksuite.com}、agent_id 非空；
    `ReceiptStatus` 五态 `Accepted/Unverified/Duplicate/Rejected/Failed`，`Receipt#ok?` 接受
    未验证与重复，`#summary_line` 供 CLI 打印。
    - 重复：同 id 且凭据全等 → `Duplicate`；同 id 不同凭据、或同 `app_id`（lark）/
      `bot_id|corpid`（wecom）已绑在其他账号 → `Rejected` 并提示先删除旧账号（避免长连接互踢）。
    - 合并：`Setup::Document#merge_landing`（拆出 `merge_channel_account`），`Setup::AccessBinding`
      写入 bindings；`creator` 缺失时不写绑定并在 notes 提示「平台未返回创建者标识…不会放行任何发送者」。
    - 写入：先写 vault（每条 `reload!` + digest 校验 + 记录 previous），再原子 `write_atomic` 发布配置；
      失败 `rollback_vault` 恢复旧值/删除新值；`Baseline#config_changed?/vault_changed?` 复用；
      探测异常转 `ProbeResult.failed`；探测失败回执 `Unverified` 文案含「已保存、连接未验证」。
  - 流程 `src/platform/onboarding/flow.cr`：`Flow#run` 驱动 `Session` 状态机
    （begin → 交互 QR/非交互提示 → poll_loop：到期刷新上限 3 次、slow_down 按增量、cancel 幂等）；
    `FlowResult` 带 attempt/credentials/platform/creator/device_code/detail。
  - 探测 `src/platform/onboarding/probe.cr`：`Prober` 抽象 + `NetworkProber`
    （飞书 POST `/auth/v3/tenant_access_token/internal`；企微 WSS
    `wss://openws.work.weixin.qq.com` `aibot_subscribe` ack，5s 超时）。
  - 向导 `src/platform/setup/wizard.cr`：`QR_CHANNELS = {"wecom","lark"}` 的「手工填写/扫码创建」选择；
    扫码分支经 `Flow` 产 `LandingRequest` 存入 `qr_landings`（同 id 覆盖去重），不写文件；
    构造可注入 `qr_provider_factory` 供 spec 离线驱动。
  - CLI `src/platform/cli/setup_command.cr`：setup 提交事务 ready 后逐条 `Landing#land` 落扫码账号，
    任一 `!ok?` 返回 1 并提示；`accounts create --qr` 因 #692（proposal:needs-design）未定稿顺延，
    本卡只交 setup 分支。
  - spec：`flow_spec.cr` 6 例（交互/非交互渲染、slow_down、刷新 3 次过期、denied、取消）；
    `landing_spec.cr` 11 例（lark/wecom 成功、探测失败文案、无创建者不放行、重复、冲突、同 app 拒绝、
    缺凭据、非法渠道、配置发布失败回滚、vault 写失败回滚）；`wizard_spec.cr` 增 1 例（扫码分支只登记不写盘）。
  - 门禁：`spec/platform/onboarding spec/platform/setup spec/platform/cli` 374 例 0 失败
    （1 pending 为既有 gateway 真杀进程用例）；ameba 694 inspected 0 issues；
    `crystal tool format --check` 通过；`ruby tools/check_docs.rb` FAIL 0；
    全仓 `crystal spec`（PATH 带 Ruby）2281 例仅 `spec/tools/command_runner_spec.cr:68`
    失败（Windows 基线既有，同 #821/#822 记录），0 errors。真实扫码（#21）与端到端未做，
    属 WP5 真机验收段。

### M8.7-WP5 端到端验收、安全核验与文档回写（1–2 pd）

- 目标：两平台各跑通一次真实扫码全链路，核验安全与默认访问口径，回写文档与证据。
- 范围：飞书、企微各一次「终端二维码 → 手机扫码 → 自动写配置 → 探测成功」；
  五条失败路径（取消/过期/拒绝/网络中断/探测失败）逐条复现并留证；
  默认访问策略实测（未返回创建者标识时不放行任何人）；
  文档回写：`spec/05-multi-account.md`（`bot_id` 与 aibot 凭据表）、`spec/09-admin-protocol.md`
  （`accounts create --qr` 命令形状，随 #692）、`spec/10-security.md`（设备码与端点白名单口径）、
  `spec/14-roadmap.md` M8 行、`docs/design/README.md` 提案索引。
- 交付物：端到端记录、五条失败路径证据、文档回写 diff、`m8-gate.md` 证据段。
- 依赖：M8.7-WP2、M8.7-WP3、M8.7-WP4。
- 验收：两平台真实扫码各成功一次；五条失败路径全部有可复现记录且无残留；
  `crystal spec`、`crystal tool format --check`、ameba 0 issues、`make release` 三平台绿；
  `ruby tools/check_docs.rb` FAIL=0。

## 4. 开工闸与发版前置

- M8.7-WP1 无本期前置；WP2、WP3 等 WP1；WP4 等 WP1；WP5 等 WP2/WP3/WP4。
- 外部：#22 于 WP2 真机段前就绪；#21 于 WP3 真机段前就绪；#692 已于 2026-12-16 accepted-design，`accounts create --qr` 顺延部分由 M8.8-WP4（#849）承接。
- 硬约束：设备码与 secret 不得进 answers.json、日志、回执或终端重放；端点白名单写死；
  取消与失败路径不得留下半态；探测失败不得报成功；默认访问策略不得在缺创建者标识时降级为全开放；
  `bot_id` 与 `corpid` 双路径必须都过 spec。
- 发版：`#144` 增加 M8.7-WP5 为发版前置；真机未跑通时不得宣称扫码接入可用。

## 5. 风险

- 企微扫码端点是依赖 `source` 标识与灰度的生态接入端点，无公开通用 API 文档，可能变动或被限流。
- 飞书扫码页可能要求租户管理员发布/审批；企微创建智能机器人可能只有管理员可操作。
- 自带 QR 编码器是新增自研面，编码错误会直接表现为「扫不出」，必须以测试向量锁住。
- 平台返回的创建者标识形状未在真实扫码中验证，WP5 需要按实况补齐。
