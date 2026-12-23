# development-plan M10.3 · 钉钉渠道：扫码创建机器人与 Stream Mode 运行时（13–21 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.2 渠道接入](m10-channel-onboarding.md) ｜ [M10.6 /fork 斜杠指令](m10-console-fork-command.md)
> 契约：[dingtalk-channel-onboarding.md](../../proposals/dingtalk-channel-onboarding.md)；
> Proposal [#873](https://github.com/ShiningRay/sebas/issues/873) 已 accepted-design 并排入 M10。
> 期子卡 [#886](https://github.com/ShiningRay/sebas/issues/886)。

## 1. 范围与裁决

M10.3 新增 `dingtalk` Channel：扫码创建机器人或手工填写 Client ID / Client Secret，接收形态为 Stream
长连接。复用 #817 的状态机、落地服务、vault 与 QR 渲染，以及 M10.2 的共享前置，不另造配置写入路径。
Maintainer 2026-12-19 指令「通过，排 M10」；Q1–Q10 取提案正文所列建议项。

- 来源（Q1=A）：原定 `source=sebas`，落到默认托管页；2026-12-23 官方文档公开后先临时改取已支持值
  `openClaw`（未登记的 `sebas` 不携带 source，同样回落默认页）；真机扫码若走不通或需自有品牌，
  转向钉钉来源登记，并保留手工凭据降级。
- 能力边界（Q2）：创建物的主动发送权限未预置时，首版退到 `sessionWebhook` 会话内回复。
- 默认访问（Q3=B）：落地后终端显示一次性配对码，首个发出该码的单聊 `senderStaffId` 绑为本人；
  配对完成前不放行任何人。
- 接收模式（Q4=A）：仅 Stream Mode。消息范围（Q5=A）：文本 + Markdown。
- 群聊（Q6）：仅 @ 触发且默认关闭。重复凭据（Q7）：同 `client_id` 拒绝多账号，运行期单连接。
- 入口（Q8）：`sebas setup` 与 `accounts create --qr` 同期；sebas-web 面板另卡。
- 先后（Q9）：排在 M10.2（#871）之后，复用 M10.2-WP1、WP2、WP4，钉钉只实现 Provider、自身运行时、
  配对与入口。

非目标：HTTP 回调模式、AI Card 流式、媒体与钉钉平台工具、「首条单聊即 owner」、托管服务、
第二套配置或绑定写入路径。

边界：

- Q1、Q3、Q9 按提案建议项落地，未经 Maintainer 逐项指定；如需改动在裁决评论下追加说明，
  Scribe 据此修订本文件与工作包。
- Web 侧只含后端命令与主仓零构建面板（`src/admin/web/static/`）；React 面板在 sebas-web 仓（#853）。
- 现有 M10-WP1–WP7 与 M10.2 九包名称、卡不动，M10 标题不改。M10.3 的 Automation order 为 `[10, 3, n]`，
  排在无人值守恢复七包 `[10, 0, n]` 与 M10.2 九包 `[10, 2, n]` 之后。
- v0.8.0 仍以 M10 清零为准发版，M10.3 六包因此都是发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #875（M10.2-WP1） | WP1 开工前 | Landing 按渠道登记与账号字段扩展，钉钉在其上登记 |
| #876（M10.2-WP2） | WP2 开工前 | 来源 account_id 传递、热更新启停、`ReloadFailed` 回执、ingress 兜底 |
| #878（M10.2-WP4） | WP3 开工前 | `ChannelAdapter#send_with_context` 与加密 inbox 取回复上下文 |
| #817 扫码 onboarding、#692 账号写命令 | 已交付 | 复用状态机、Landing 与绑定写命令，不建跨期 blocked_by |
| M9 主线（已随 v0.6.0 收尾） | M10 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| E.1-19 钉钉真机条件 | WP1 / WP6 真机段前 | 用户侧：钉钉组织内可扫码创建机器人的账号；扫码页品牌与创建物权限均未实测 |

## 3. 工作包

### M10.3-WP1 钉钉 Onboarding Provider、配置模型与探测（2.5–4 pd，#887）

- 目标：`dingtalk` 可经扫码或手工凭据接入，落地后能取 token 并完成 Stream 建连握手探测。
- 范围：`Onboarding::Dingtalk::Provider`（`init` + `begin` 串联，nonce 只驻内存；四种状态映射到现有
  PollStatus；`creator` 为 nil）；端点白名单 `oapi.dingtalk.com`；`DingtalkAccount`（`{client_id, client_secret}`
  走 `credential_refs`，同 `client_id` 单账号，不设接收模式字段）；`CHANNEL_TYPES` 与 Loader 校验；
  在 M10.2-WP1 之上接入 Landing；探测取 token → `GET /v1.0/contact/users/me` → 一次 `connections/open` 握手。
- 交付物：Provider、配置模型、Loader 校验、Landing 登记、探测与 spec。
- 依赖：#875（M10.2-WP1）。
- 验收：四种状态与缺字段、非 2xx 均有 spec；白名单外主机不发请求；凭据缺字段不写半套凭据；
  手工配置可加载，重复 `client_id` 装载期被拒；探测失败回执「已保存、连接未验证」。

### M10.3-WP2 钉钉 Stream 长连接运行时（3.5–5.5 pd，#888）

- 目标：每账号一条受监督的 Stream 长连接，消息可靠入站；断线、`disconnect` 与重启后不丢不重。
- 范围：每次建连先 `connections/open` 取新 `endpoint` 与一次性 `ticket`，只接受官方 WSS 主机；
  `SYSTEM` 的 `ping` / `disconnect` 处理与退避重连；`CALLBACK` 先落 inbox 再按 `messageId` 回 ACK，
  发布 Bus 后置 `dispatched=true`；`event_id = dingtalk:<account_id>:<msgId>` 去重与重启重放；
  入站归一（单聊取 `senderStaffId`，群聊取 `conversationId` 且只处理 @机器人）；token 复用
  `Common::TokenProvider`；`start/stop` 幂等。
- 交付物：`src/channels/dingtalk/` 的 Stream 适配器、inbox schema 迁移与仓储、TokenProvider 实现与 spec。
- 依赖：M10.3-WP1；#876（M10.2-WP2）。
- 验收：三类落库窗口注入均可恢复且不重复处理；`disconnect` 后用新 ticket 重连；非官方主机拒绝建连；
  群聊非 @ 消息不触发 Agent；`sessionWebhook` 与 token 不进日志与 Bus JSON。

### M10.3-WP3 钉钉出站：会话内回复与主动发送（2–3.5 pd，#889）

- 目标：Agent 回复能回到来源会话。
- 范围：复用 `send_with_context` 从加密 inbox 取回 `sessionWebhook` 与过期时间，带 token 头回复；
  peer 或 account 不一致、webhook 过期时不附加上下文；主动发送走官方机器人发消息接口，
  字段与限流实现期核对，权限未预置时降级为会话内回复；文本与 Markdown。
- 交付物：`outbound.cr`、上下文取回、主动发送实现或降级与 spec。
- 依赖：M10.3-WP2；#878（M10.2-WP4）。
- 验收：单聊与群聊 @ 各能回复到来源会话；跨 peer、跨账号不落到别的会话；主动发送不可用时降级且不报成功。

### M10.3-WP4 Owner 配对码（1.5–2.5 pd，#890）

- 目标：平台不返回扫码人身份时，让落地账号把第一个持有配对码的人安全地绑为本人。
- 范围：未配对即 fail-closed；一次性配对码（随机、单次、限时、每账号一个有效配对，终端显示，
  码与哈希不进日志）；首个在单聊发出正确码的 `senderStaffId` 绑为本人，绑定写入复用 #692 的
  账号与绑定写命令及其热更新；错码限次限速，超限或超时失效；重发生成走管理面命令。
- 交付物：配对状态与持久化、ingress 配对分支、绑定写入接线、生成与重发命令与 spec。
- 依赖：M10.3-WP2。
- 验收：配对前任何发送者触发不了 Agent；正确码绑定后仅本人单聊可用；错码达上限失效；
  同一码不能二次使用；绑定经既有热更新生效。

### M10.3-WP5 入口与文档：setup、accounts create --qr、面板与运维排障（1.5–2.5 pd，#891）

- 目标：钉钉的扫码与手工入口、配对指引和文档齐备。
- 范围：`QR_CHANNELS` 与 `accounts_qr.cr`、`probe.cr`、`admin/service/onboarding.cr` 三处分支加 `dingtalk`；
  setup 的 `CHANNEL_CREDENTIALS["dingtalk"]`；`accounts create --qr` 走同一 Landing；落地回执提示尚未配对
  并展示配对码；零构建面板渠道列表；`NetworkProber` 扩展；示例配置与运维排障文档；回写
  `spec/05-multi-account.md`、`spec/09-admin-protocol.md`、`spec/10-security.md`。
- 交付物：setup 与 CLI 扩展、面板改动、示例配置、文档回写与 spec。
- 依赖：M10.3-WP1、M10.3-WP3、M10.3-WP4。
- 验收：两入口共用同一 Landing 与同一配对路径；真机确认前文档不宣称扫码页显示 Sebas 品牌；
  回执与面板不回显秘密。

### M10.3-WP6 独立验收：真机、故障注入与 v0.8.0 门禁增补（2–3 pd，#892）

- 目标：对 M10.3 全链做独立验收，把证据并入 `m10-gate.md`。
- 范围：真机扫码一次（含 `source=sebas` 扫码页结论）、单聊与群聊 @ 文本往返、配对绑定、Markdown；
  创建物能力边界实测；故障注入（三类落库窗口、`disconnect` 重连、重启后去重、配对错码限次与超时）；
  安全核验；标准四条与三平台 CI；回写 `spec/14-roadmap.md`、`spec/15-risks.md` 与未验证项清单。
- 交付物：真机记录、故障注入证据、`m10-gate.md` M10.3 段、文档回写、发布检查清单。
- 依赖：M10.3-WP5。
- 验收：契约 §12 逐项有证据或明确标注「未验证」；真机未跑通不得宣称钉钉渠道可用；
  秘密落盘、未配对放行、多账号串号、重启后重复处理均判 No-Go。

## 4. DAG 与开工三闸

```text
#875（M10.2-WP1）→ #887（WP1）；{#887, #876（M10.2-WP2）} → #888（WP2）→ {#889（WP3）← #878（M10.2-WP4）, #890（WP4）}
{#887, #889, #890} → #891（WP5）→ #892（WP6，v0.8.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 六包均挂期子卡 #886，#886 挂 Proposal #873；父卡只聚合，不能替代依赖边。
- 三条跨子期边指向同一 milestone 内的 M10.2 工作包，不构成跨期回依赖；#817 与 #692 已交付，作复用基座。
- M10 排在 M9 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。
  WP1 以 #875 为前置，不代表可越过 M8/M9 提前开工。

## 5. 期级门禁与发版

- 六包验收逐项进入 `m10-gate.md` 的 M10.3 段，契约 §12 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一秘密或配对码进入日志/回执/配置、未配对放行、非白名单主机建连、多账号串号、
  落库前 ACK，均判 No-Go。
- 真机未跑通不得宣称钉钉渠道可用；未实测项进入 §15 风险与 release notes。
- v0.8.0 使用 manual minor；M10 清零（含 M10.3 六包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- 注册端点无公开 API 文档页，可能灰度、限流或变更；`source=sebas` 的扫码页能否走通与品牌显示未实测。
- 创建物的预置权限、管理员审批与主动发送权限未实测，首版可能只能会话内回复。
- Stream 推送 fire-and-forget，落库前崩溃会丢消息；ACK 顺序与重启重放是最高风险路径。
- 配对码是新增的安全敏感面，码的随机性、限次与一次性必须由 spec 锁住。
- 与 M10.2 的 WP8 / WP9 同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；
  在途 M8 卡占用这些 scope 时 `claim` 报重叠，属并行限制而非元数据错误。
