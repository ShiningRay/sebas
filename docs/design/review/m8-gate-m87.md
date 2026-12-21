# M8.7 门禁证据 · 扫码 onboarding（#820–#825）

> 拆分自 [m8-gate.md](m8-gate.md)（体量口径，scribe.md §文档拆分原则）；M8.7 期级判定、门禁调度与总未实测清单仍在 m8-gate.md 主文件。

## M8.7 扫码 onboarding 验收（#820–#825，2026-12-19）

契约：[channel-qr-onboarding.md](../proposals/channel-qr-onboarding.md) §5/§6；各包交付记录见
[plan/wbs/m8-onboarding.md](../plan/wbs/m8-onboarding.md)。WP5 只做验收、安全核验与文档回写，不改 `src/`。

### 各包交付一览（证据随包并入 WBS 交付记录）

| 包 | issue | PR | 交付要点 | spec 证据 |
| --- | --- | --- | --- | --- |
| M8.7-WP1 | #820 | #838 | 状态机十一态、attempt 单活、取消幂等、自带 QR 编码器（与 node `qrcode` 参考向量差分） | `spec/platform/onboarding/state_spec.cr`、`qr_spec.cr`（29 例） |
| M8.7-WP2 | #821 | #839 | 飞书设备授权适配器（白名单、RFC 8628 六态、域切换一次、addons gzip+base64url） | `feishu_spec.cr`（20 例） |
| M8.7-WP3 | #822 | #840 | 企微智能机器人适配器 + `bot_id` 新字段与 `corpid` 读回退 | `wecom_spec.cr` 21 例、`wecom_aibot_credentials_spec.cr` 6 例、`wecom_aibot_spec.cr` +1 例 |
| M8.7-WP4 | #823 | #841 | Landing 落地服务（先 vault 后配置、回滚、五态回执、探测）+ setup 扫码分支 + Flow | `flow_spec.cr` 6 例、`landing_spec.cr` 11 例、`wizard_spec.cr` +1 例；CLI `accounts create --qr` 由 #849（PR #862）、admin `onboarding.begin/poll/cancel` 由 #867（PR #868）补齐 |

### WP5 机器侧核验（2026-12-19，Windows 11 本机；feishu/wecom 均走真实网络）

驱动与原始日志在本机 gitignored `.sebas-agent/evidence-825/`（不入库）；本表为结论，复现口径见 PR #825 描述。
替代段均如实标注：探测失败用例的「扫码授权段」用脚本化 Provider 回放 Authorized（真实授权须真机扫码），
凭据为驱动生成的假值，探测走真实平台端点；网络中断用例在 2 次真实 poll 后注入传输层故障
（本机无管理员权限/容器环境，无法安全制造真实断链），故障路径与真实断链共用同一 `poll_once` rescue 语义。

| 验收项 | 判定 | 证据 |
| --- | --- | --- |
| 端点白名单 | 通过 | 8/8 拒绝：lark/wecom 对 `evil.example.com`、伪装域、跨平台域均构造期抛 `EndpointNotAllowedError`；poll 域越界在请求前拒绝（feishu.cr/wecom.cr 双处校验） |
| answers.json 禁止秘密 | 通过 | 真实解析：含 `secret` 键的 answers 被拒（`secrets must not appear in answers`）；`credential_refs` 豁免且仅收 `keyring:` 值 |
| 探测失败 | 通过 | 真实探测：飞书 `tenant_access_token` 假凭据 → `code=10003`；企微 WSS `aibot_subscribe` 假凭据 → `errcode=853000`。回执 `Unverified`「已保存、连接未验证」、exit 0；配置仅 `keyring:` 引用（0 明文）、vault 密文扫描无敏感明文 |
| 默认访问策略 | 通过 | `creator=nil` → 不写绑定 + 提示「不会放行任何发送者」；`creator=open_id` → binding `peer=创建者`。企微现版不解析创建者标识 → 恒 deny-all（见未实测第 3 条）；群聊 `chatid` ≠ 创建者 `open_id`，路由无匹配即丢弃 + 审计（§10.1 首行） |
| 失败路径·取消 | 通过 | 两平台真实 begin + 3/4 轮真实 poll 后 cancel → `Cancelled`、凭据空、运行目录逐文件哈希零变化 |
| 失败路径·过期 | 通过（两平台真实） | wecom 400 次真实 poll（约 20 分钟）→ `Expired`「二维码已过期且刷新达上限」（刷新 3 次耗尽）；lark 2880 次真实 poll（约 2.4 小时，平台单轮 `expires_in` 明显长于企微，同样走完 4 轮刷新周期）→ 同一终态。两平台均零残留、设备码不落盘 |
| 失败路径·网络中断 | 通过（注入标注） | 两平台真实 begin + 2 次真实 poll 后注入 IO 错误 → `Failed`、零残留、设备码不落盘 |
| 失败路径·拒绝 | spec 级通过，真机未复现 | `flow_spec` denied 终态、`feishu_spec` `access_denied`、`wecom_spec` `fail→Denied`、admin `onboarding_service_spec` denied 即收会话；真机点「拒绝」未留证，Maintainer 2026-12-19 按现有证据收口（未实测第 2 条） |
| 安全核验 | 通过（含一项口径澄清） | 飞书 `device_code` 全程内存——真实流程全部终端输出中出现 0 次（`verification_url` 仅含 `user_code`）；企微 `scode` 为**二维码载荷内嵌参数**（`…/ai/qc/c?s=<scode>`），终端/管理台展示该 URL 属协议必需——日志、回执、异常消息、answers 均不含（实测 URL 外全部 CLEAN）；重放面口径回写 `10-security.md` §10.5 |
| 全量门禁 | 通过 | `crystal spec` 2375 examples 0 failures 0 errors 11 pending（random seed 22848）；`crystal tool format --check` 通过；ameba 708 inspected 0 failures；`ruby tools/check_docs.rb` FAIL 0（WARN 58，均为既有）；release 本机 Windows 构建通过，三平台以 PR CI 为准 |

### 真机补测（2026-12-19，Maintainer，macOS 本机）

`accounts create --qr` 真机扫码，`tee` 逐步留痕，日志附件见 issue #825 评论（lark-scan.log / wecom-scan.log）：

- 飞书（01:15 UTC）：终端渲染二维码 → 手机扫码「授权成功。feishu.cn」→「扫码落地 lark/qr-scan-e2e：
  accepted：账号已写入并探测通过」。
- 企微（01:17 UTC）：终端渲染二维码（载荷含内嵌 `scode`，§10.5 协议必需展示件）→「授权成功。wecom」→
  「扫码落地 wecom/qr-scan-e2e：accepted：账号已写入并探测通过」→ 回执再现「平台未返回创建者标识…
  不会放行任何发送者」（deny-all 口径真机再证，登记位②）。
- 日志秘密核验：飞书 `device_code` 不出现在日志（仅 `user_code`）；企微 `scode` 仅出现在二维码载荷 URL；
  `aibot_secret` 等秘密全程未出现——与 §10.5 口径一致。

验收行「两平台真实扫码各成功一次，全程录屏或逐步记录」以满足（逐步记录）；「五条失败路径」中
取消/过期/网络中断/探测失败四条见上表，拒绝路径真机未复现（见本节未实测第 2 条）。

### 文档回写（本卡 diff）

- `05-multi-account.md` §5.5：aibot 凭据表改为 `bot_id`/`corpid` 二选一 + `aibot_secret`，扫码路径落 `bot_id`、
  手工路径问 `corpid`、Loader 组校验与适配器回落口径。
- `09-admin-protocol.md`：`accounts create --qr` 与 `onboarding.*` 的「终端输出不含设备码」精化为
  「日志/回执/异常不含；`verification_url` 本身按协议展示，企微内嵌 `scode`」，链 §10.5。
- `10-security.md` 新增 §10.5：设备码生命周期（两平台差异）、凭据落地顺序与形状、answers 禁秘密、
  失败零残留、默认访问 fail-closed。
- `14-roadmap.md` M8 行：M8.7 子句加交付与证据锚（本节）。
- `docs/design/README.md` 提案索引：`channel-qr-onboarding.md` 行已于提案合入时登记，本卡核对无变更。

### 登记位（超出本卡范围，不动 `src/`）

- **企微瞬态错误终态化**：expire 首次复现在第 92 次 poll 以 `Failed` 终止（当时未捕获 detail），同日重跑
  400 次 poll 正常到达 `Expired`。疑似平台侧单次非 2xx/errcode 被 `wecom.cr` 的
  「errcode 非 0 即 `RegistrationError`」映射为终态，缺瞬态重试容差。位置：`src/platform/onboarding/wecom.cr`
  poll 映射；代价：偶发网络抖动会把整个扫码会话打死；建议：区分可重试 errcode（如系统繁忙）映射 `Waiting`
  并设重试上限。归 Maintainer 裁决是否开卡。
- **企微创建者标识未接入**：`Wecom::Provider` 恒不设 `creator`（默认 nil），扫码建群/单聊默认全拒。
  **真机已观察**（2026-12-18/19 两平台扫码）：企微落地回执即出现「平台未返回创建者标识…不会放行任何
  发送者」，与 `wecom.cr` 协议注释一致（`query_result` 仅回 `bot_info.botid/secret`，协议无创建者字段）；
  现行兜底=手工配 `bindings`（peer=企微成员 userid，可从网关 audit 日志抄取，热生效）。
  `query_result` 原文是否存在未文档化的创建者字段仍未证伪——补测时一并核对；若证实有，另开卡补映射。

### 未实测（诚实记录）

1. ~~两平台真实扫码补测~~ **已补**（2026-12-19，Maintainer 真机 `accounts create --qr`，`tee` 逐步留痕，
   日志附件见 issue #825 评论）：两平台各一次「终端二维码 → 手机扫码 → 自动写配置 → 探测成功」，
   企微回执再现 deny-all 口径——证据并入上文「真机补测」小节。
2. **拒绝路径真机**：未复现。补测仅覆盖两平台成功链路，扫码点「拒绝」的端到端留证未取得；
   spec 四处已覆盖（见上表「失败路径·拒绝」行），Maintainer 2026-12-19 按现有证据收口。
3. **企微 `bot_info` 创建者字段**：真机扫码（12-18/19）已证实落地回执为「平台未返回创建者标识」、
   协议注释无该字段（登记位②）；`query_result` 原文抓包核对仍未做，未文档化字段未证伪。
4. **企微 `query_result` 第三方持有 scode 行为**：仅持 `s` 的第三方在他人授权后能否取到凭据，平台侧行为未实测；
   文档已按 §10.5 如实标注重放面。
5. ~~飞书真实等待过期~~ **已补**（2026-12-19）：lark 2880 次真实 poll（约 2.4 小时）真实到达 `Expired`
   （刷新 3 次耗尽），零残留、device_code 全程内存（真实输出出现 0 次）——证据并入上表「失败路径·过期」行。

