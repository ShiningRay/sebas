# development-plan M12.3 · email 入站正文规范化：MIME 解码、原件留存与 message.raw（9–15 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 MCP 能力面接入收尾](m12-mcp-client-wiring.md) ｜ [M12.2 webhook 公网暴露安全加固](m12-webhook-ingress-security.md)
> 契约：[email-inbound-normalization.md](../../proposals/email-inbound-normalization.md)；
> Proposal [#1011](https://github.com/ShiningRay/sebas/issues/1011) 于 2026-12-21 accepted-design 并排入 M12.3。
> 期子卡 #1037。
> 实现进度（2026-12-25）：WP1 #1038（PR #1229）完成纯 Crystal MIME 解析/正文渲染、charset 转码探针与来源
> sender_name；WP2 #1039 完成 `inbound_raw` 配置/v24 迁移/文件生命周期/适配器留存/`message.raw` 工具与
> 台账/隔离（E7–E10）；WP3 #1040 完成 RFC822.SIZE 预检/头部占位、v25 清理 sweep 与墓碑/孤儿回收、
> 入站 scrub、`inbound_drops` 表/下一轮一次性提示与 `inbound.drops.list` 管理命令（E11–E13）；WP4–WP5 待开工。
> 更新（2026-12-25）：WP4 #1041（PR #1257）文档/示例/CHANGELOG 回写已合入；WP5 #1042 独立验收完成
> 隔离实例 acceptance spec（`spec/acceptance/m12_3_email_e2e_acceptance_spec.cr` 7 例 +
> `m12_3_email_fault_acceptance_spec.cr` 3 例）、E1–E16 矩阵、故障注入、No-Go 七条与未验证清单
> （`m12-gate.md` §8、`m12.3-acceptance.md`）；本地全量 3628 examples 仅既有 Windows 基线 4 项；独立 Verifier 终验与
> Maintainer Go/No-Go 待做。

## 1. 范围与裁决

M12.3 把 email 入站从「传输层原件进正文」补成「渠道边界产出解码后的可读文本 + 原件按需留存 + 只读取用」：
递归 MIME 树、部件级 CTE/charset、RFC 2047 主题与显示名、无 text/plain 时 HTML 提取文本、附件清单；
MIME 原件默认不落盘，opt-in 后按 event_id 留存；`message.raw` 仅当前会话只读；超限/非 UTF-8 不再静默
丢信，丢弃可查且下一轮提示一次。2026-12-21 Maintainer 指令「按推荐方案拆卡并排期」，Q1–Q9 取推荐口径：

- Q1 原件留存默认关闭（opt-in）；启用后单封 25 MiB、保留 30 天、目录 0700 / 文件 0600、启动与周期清理。
- Q2 `message.raw` 只读当前会话，不加入 `Reception::READ_ONLY_TOOLS`；前台档与只读子任务默认不可用。
- Q3 输出合法 UTF-8；失败 scrub 并首行标记；不抛异常；Iconv 只作实现选项，Windows 先探针或平台分支。
- Q4 自写 `src/channels/email/mime.cr`（纯 Crystal）；v1 不引第三方 shard。
- Q5 与 #927 先后串行：#927 先合入；五包均以原生 `blocked_by` 指 #927，不并行改共享文件。
- Q6 与 #923/#927 边界：只在 `ParsedMail` 暴露 `Message-ID` / `In-Reply-To` / `References`，线程与会话键不动。
- Q7 多模态首期不做：附件只列元数据、按需解到本地文件，不进 Prompt。
- Q8 存量转录不回填，只对新入站生效。
- Q9 飞书等同类问题只写设计原则，另案处理，不纳入本期实现。

Scribe 落地细化（非新增裁决）：配置段 `inbound_raw`（顶层 `enabled/max_message_bytes/retain_days`）；
文件名为 `sha256(event_id)`（规避 Windows 非法 `:`）；`message.raw` 因附件解出写本地派生文件，按仓库副作用
四口径声明 `SideEffect::FileWrite` + `self_records_effects?`（仅实际解出记一笔），修正草案的「全 ReadOnly」。

边界：不重开 M12 主期三包（#1016–#1018）与 M12.2 五包（#1026–#1030）；M12 标题与 active 主线不改；
本子期五包只依赖本子期前序与 #927，不修改既有 MCP/webhook 行为。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #927（M11-WP1 入站规范化与 Lark 会话键） | M12.3 各包开工前 | 2026-12-21 仍 OPEN；scope 含 `src/channels/`、`src/platform/bus/` 等，声明合入前其他包不并行改同一批文件。五包均原生 blocked_by #927 |
| #923（M11 proposal） | 已 accepted-design | 线程/会话目标契约归它；本子期只暴露邮件头，不改线程 |
| 既有 HTML 提取器 | 已交付 | `Tools::Web::Extractor.extract_html` 复用，不建边 |
| 本地合成 MIME 样本 / IMAP fixture | WP1/WP3/WP5 | 不使用真实邮箱；样本从 #1011 研判十类负样本扩为回归 fixture |
| 真实 IMAP 服务、真实邮件语料、Windows charset 链 | 未就绪 | 可开发可验收合成样本；未实测只标未验证，不得冒充真实兼容性 |

## 3. 工作包

### M12.3-WP1 MIME 解析与正文渲染：结构解码、charset、RFC 2047 与附件清单（2.5–4 pd，#1038）

- 目标：email 入站经纯 Crystal 解析器产出解码后的可读文本与合法 UTF-8；异常/坏部件不抛异常。
- 范围：新增 `src/channels/email/mime.cr`：头字段大小写不敏感与折叠续行、参数化 boundary、递归 multipart
  树（深度 16 / 部件 256 上限）、`alternative`/`related`/`mixed` 正文选择、RFC 2047、部件级 CTE
  （base64/QP/7bit/8bit/binary）、charset 归一与转码（UTF-8/ASCII/Latin-1/Windows-1252 原生；GB2312/GBK→
  GB18030、Big5、Shift_JIS 等走探针/平台转码）、scrub + 首行标记、`ParsedMail` 字段、HTML 回退
  `Extractor.extract_html`（空不回落原始 HTML）、正文 ≤16 KiB、附件清单 ≤64 项、总长 ≤24 KiB；
  `SourceContext.subject`/新增可选 `sender_name` 与来源标记（#927 后的字段名）；`Message-ID` /
  `In-Reply-To` / `References` 仅暴露在 `ParsedMail`。`ImapClient#parse_message` 接入新解析器。
- 交付物：`mime.cr`、`ParsedMail` 与渲染器、ImapClient 接入、来源上下文增量、#1011 十类样本与坏样本 spec。
- 依赖：#927（跨期原生 blocked_by）；本子期无前置。
- 验收：契约 §8 E1–E6；既有纯文本邮件、非 email 来源上下文、会话键不回归。

### M12.3-WP2 原件留存与 `message.raw`：`inbound_raw`、文件生命周期与按需取用（3–5 pd，#1039）

- 目标：原件留存默认关、启用后按 event_id 原子落盘；只读 `message.raw` 仅当前会话按需取用。
- 范围：顶层 `inbound_raw` 配置（enabled 缺省 false；max_message_bytes 26_214_400，合法 1–64 MiB；
  retain_days 30，合法 1–365；Strict 装载校验）；新迁移建 `inbound_raw` 表与 `(session_key, received_at)`
  索引；`<data_dir>/inbound_raw/<sha256(event_id)>.eml`（目录 0700/文件 0600、原子写），写入游标前、
  admission accepted 时建索引（含前台路径），rejected/duplicate 不建行；写盘失败不阻断解码正文；
  仅成功留存时正文附提示；启动/热更新/账号新建/轮换路径传入同一配置快照；`src/tools/message_raw_tool.cr`
  注册进 `Tools.default_registry`，支持清单、结构、`part` 分页（offset/max_chars 上限）与 `attachment`
  解出，输出 `[UNTRUSTED_MAIL_RAW ...]` 边界；当前会话检查、`session_key` 越权 `scope_denied`、foreign
  与不存在同为 `not_found`；不进 `Reception::READ_ONLY_TOOLS`；`SideEffect::FileWrite`+自记账仅附件解出。
- 交付物：配置与校验、schema 迁移与存储方法、adapter 写盘/索引、`message.raw` 与注册、权限/路径/台账 spec。
- 依赖：#1038（WP1）、#927。
- 验收：契约 §8 E7–E10；默认关闭零文件零行、权限/哈希/索引回读、跨会话与前台档负例、附件不穿越且不
  回 base64、`session.read` 与既有工具不回归。
- 实现记录（2026-12-25，#1039）：新增 `src/platform/config/inbound_raw_config.cr`（`InboundRawConfig` /
  `InboundRawConfigValidation`；`enabled` 默认 false、`max_message_bytes` 26_214_400/1..67108864、
  `retain_days` 30/1..365；原始 YAML 未知键/类型/范围与 typed 校验；热更新失败保旧）与 `schema.cr` 顶层
  `inbound_raw` 字段、`loader.cr` 接入。`src/platform/store/inbound_raw_store.cr` 增 v24
  `INBOUND_RAW_SCHEMA_V24`（`inbound_raw` 表 `(session_key,received_at)` 索引）、`InboundRawFiles`
  （`<data_dir>/inbound_raw/<sha256(event_id)>.eml` 0700/0600 同目录 temp+fsync+rename、相对路径与附件名
  净化/attachments 目录限制、附件 0600）与 `Store` 索引/文件入口（`record_inbound_raw` 仅文件存在时
  `INSERT OR IGNORE` 幂等、`inbound_raw_for_session` 倒序）。`mime.cr` 增 `inspect_document` 原件视图
  （附件解码字节、部件树摘要、html/text 回退），`imap_client.cr` `MailSummary` 尾置 `raw`；
  `EmailChannelAdapter` 增 `inbound_raw` 快照（启动/热更新/账号新建与轮换四路径同一对象，Gateway 变更后
  更新已运行 adapter）、event_id 派生后推进游标前写 raw、写盘失败仅 warn 不阻断正文/游标、仅成功留存
  在正文末附 `event_id`+`message.raw` 提示；Gateway 普通与前台 admission accepted 后
  `record_inbound_raw`，duplicate/rejected/无文件不建行。新增 `src/tools/message_raw_tool.cr` 注册进
  `Tools.default_registry` 基础面（无参清单≤50/结构/part 分页 offset≥0 max_chars 1..8000 默认 4000/
  附件按序号或文件名解出；恒包 `[UNTRUSTED_MAIL_RAW ...]` 并转义伪造边界；仅 `ctx.session_key` 查询，
  foreign/unknown 同为 `not_found`、`session_key` 越权 `scope_denied`、关闭/过期/缺失/损坏/越界 path
  为 `raw_unavailable`、无 part/附件为 `part_unavailable`；`ReplaySemantics::Safe`/`Risk::Low`/
  `SideEffect::FileWrite`/`self_records_effects?`，仅附件解出记一笔 `FileWrite`；不进
  `Reception::READ_ONLY_TOOLS` 与 Fork 默认只读档）。spec：`inbound_raw_config_spec.cr`（4 例）、
  `inbound_raw_store_spec.cr`（5 例 v23→v24/文件权限/路径拒绝/索引幂等/附件）、
  `email_raw_retention_spec.cr`（4 例 关闭零文件零行/启用提示与哈希回读/写盘失败不阻断/超限与快照热换）、
  `message_raw_tool_spec.cr`（6 例 结构清单跨会话/分页边界与转义/附件与台账/过期缺失越界/50 上限/E10
  工具面）、`gateway_inbound_raw_spec.cr`（3 例 启动热更新账号新建轮换快照/普通+前台索引与重复幂等/
  rejected 不写）。文档回写 `spec/03`、`spec/13`、`spec/14` 与本 WBS；未验证：真实 IMAP/真实语料、
  三平台文件权限与长期行为、WP3 sweep/预检/scrub/丢弃（#1040）、WP4 文档全量（#1041）与 WP5 独立验收（#1042）。

### M12.3-WP3 体积预检、清理与丢弃可观测：RFC822.SIZE、保留期 sweep 与 inbound drops（1.5–2.5 pd，#1040）

- 目标：超限邮件只取头部不整封读入；留存到期清理；入站非法 UTF-8 不抛异常；email 丢弃可查且提示一次。
- 范围：`ImapClient` 在 `BODY.PEEK[]` 前用 `RFC822.SIZE` 预检，超过 `max_message_bytes`（无论 enabled）
  只取 `HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)` 并复用 WP1 头解码产出合法 UTF-8 头部
  占位、仍推进游标与投递，不发整封 FETCH；`RFC822.SIZE` 缺失保守处理；启动+周期（1h）`sweep` 删过期
  `inbound_raw` 行/`.eml`/attachments，清孤儿与残留 `.part`，缺失文件记告警；入站统一 sanitize
  （content/source.subject/sender_name，U+FFFD scrub）覆盖 schedule/前台 admission/process_message，
  `strip_email_quote_junk` 不再因非法 UTF-8 抛错；迁移建 `inbound_drops` 表，email `no_binding` 与
  `admission_rejected` 写记录，`agent_turn` 向同会话下一轮系统提示附一次（标 `notified_at`）；
  管理命令 `inbound.drops.list`（Service/IPC/HTTP，token 必需，limit/session_key 过滤，不含正文）。
- 交付物：预检与头部占位、sweep、sanitize 接线、`inbound_drops` 存储/提示/管理命令与故障注入 spec。
- 依赖：#1039（WP2）、#927。
- 验收：契约 §8 E11–E13；上限内/合法输入/已 accepted 与其它渠道行为不变；`message.raw` 对已清理项
  返回 `raw_unavailable`；命令与日志无正文或秘密。
- 实现记录（2026-12-25，#1040）：`ImapClient` 新增 `max_message_bytes` 与 `RFC822.SIZE` 预检：超限只取
  `BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)]` 复用 WP1 头解码构造合法 UTF-8 头部占位
  （含原大小/上限/正文与附件未下载说明，raw=nil），缺 `RFC822.SIZE` 保守走头部占位、不发 `BODY.PEEK[]`；
  adapter 连接/轮询传入当前 `inbound_raw.max_message_bytes` 快照。`src/platform/store/inbound_raw_sweep.cr`
  新增 `Store#sweep(now, retain_days, orphan_age)`：到期行删 `.eml`/attachments/索引行并写
  `inbound_raw_tombstones`（`message.raw` 对已清理项返回 `raw_unavailable`；未知/跨会话仍 `not_found`）、
  缺文件告警并清行、无索引孤儿 `.eml`/附件目录（mtime>24h）与 `.part`/`.tmp` 清理、失败隔离与计数日志；
  Gateway 在 `run` 启动时同步 sweep、周期默认 1h（`inbound_raw_sweep_interval`）并在 shutdown 停止。
  `src/platform/bus/inbound_sanitize.cr` + `InboundSanitize.message` 对 content/source.subject/source.sender_name
  scrub（合法字节不变），Bus#publish、schedule_input、前台 admission、process_message、transcript 写入与
  `CommandRegistry.strip_email_quote_junk/parse` 全链接入。`src/platform/store/inbound_drops_store.cr` 增 v25
  `inbound_drops` 表与 `(session_key,notified_at)` 索引、`record/inbound_drops/unnotified/mark_notified`；
  `gateway_inbound_drops.cr` 仅 email 写 `no_binding`/`admission_rejected`（含前台 rejected），
  `GatewaySkills#turn_system_prompt` 附当前会话未通知 drops 并置 `notified_at`（一次、其它会话不可见、
  不进 transcript）。`src/admin/service/inbound_drops.cr` + handler/executor 注册 `inbound.drops.list`
  （GET、需 token、非匿名、limit 1..200 缺省 50、可选 session_key、只返回元数据；IPC CAPABILITIES 与
  HTTP 同源，基线 80 条）。spec：`email_precheck_spec.cr`（4 例 超限只头部/上限内与边界/缺 SIZE 保守/
  adapter 占位与不落盘）、`inbound_raw_sweep_spec.cr`（4 例 到期/孤儿/失败隔离/清理后 raw_unavailable）、
  `inbound_drops_store_spec.cr`（2 例 v25 迁移/读写通知）、`inbound_sanitize_spec.cr`（3 例 字段/bus/命令
  scrub 与合法不变）、`gateway_inbound_drops_spec.cr`（4 例 no_binding/accepted/duplicate/其它渠道与
  rejected/前台/下一轮一次提示/启动周期 sweep）、`inbound_drops_command_spec.cr`（2 例 服务/Filters/IPC+HTTP）。
  未实测：真实 IMAP 与真实邮件语料、三平台权限/长期 sweep、WP4 全量文档（#1041）与 WP5 独立验收（#1042）。

### M12.3-WP4 契约与文档回写：spec 05/06/09/10/13、示例与 CHANGELOG（0.5–1 pd，#1041）

- 目标：把入站规范化、原件留存、`message.raw`、丢弃可观测与管理命令写回权威 spec、示例与 CHANGELOG。
- 范围：`spec/05`（email 入站解码与规范化）、`spec/06`（转录正文 vs 原件、来源 sender_name）、
  `spec/09`（`inbound.drops.list` 与工具面）、`spec/10`（opt-in 留存、0700/0600、保留 30 天、不可信输出、
  会话隔离）、`spec/13`（mime.cr、message_raw_tool.cr、存储）；`examples/` 配置；CHANGELOG Unreleased；
  实现偏差回写契约。
- 交付物：五份 spec 回写、示例配置、CHANGELOG、必要契约勘误。
- 依赖：#1040（WP3）、#927。
- 验收：契约 §8 E16 文档面；`check_docs` FAIL=0；verify docs 与 anchors 通过；无行号锚/失效链接。

### M12.3-WP5 独立验收：E1–E16 验收、故障注入与 M12 门禁增补（1.5–2.5 pd，#1042）

- 目标：独立复跑 M12.3 全链，证据并入 `m12-gate.md` M12.3 段，未实测项明确标注。
- 范围：隔离实例（临时 data_dir、真实 Gateway + store/调度 + 捕获型 Provider、本地 MIME/IMAP fixture）
  逐项验证 E1–E16；十类 #1011 样本与畸形/深度/charset/大邮件；故障注入（raw 写失败、权限、半写 `.part`、
  缺失文件、过期未 sweep、附件路径穿越、admission rejected、提示只出现一次、跨会话）；对照组
  （纯文本邮件、其它渠道、`session.read`、`tools.allow`、调度/命令、MCP/webhook 不回归）；标准四条、
  docs-check、verify docs/anchors、三平台 CI。
- 交付物：验收记录、`m12-gate.md` M12.3 段、未验证项清单、发版检查清单。
- 依赖：#1041（WP4）、#927。
- 验收：契约 §8 E1–E16 每项有证据或明确「未验证」；任一 No-Go 项复现即阻断并交回实现方；WP5 未过，
  不得打 v0.10.0 tag。
- 实现记录（2026-12-25，#1042）：新增 `spec/support/m12_3_acceptance_support.cr`（隔离临时目录/真实
  Gateway+store+调度+捕获 Provider/`PrecheckImap` fixture，settle 清理）与
  `spec/acceptance/m12_3_email_e2e_acceptance_spec.cr`（7 例：E1–E5 十类 #1011 样本+畸形/深度/部件数/
  未知 charset/非法字节/空正文/空 HTML、E1–E6 Gateway→Provider 十类样本链、E7/E8 配置默认/边界/热更新
  快照与原件落盘索引、E9/E10/E14 `message.raw` 动作/隔离/护栏/工具面/台账、E12/E13 scrub/drops/提示一次/
  跨会话、E13 管理面 IPC/HTTP 同源、E11 RFC822.SIZE 预检三路径）、
  `spec/acceptance/m12_3_email_fault_acceptance_spec.cr`（3 例：E8/E14 raw 写失败/半写/缺失/过期/墓碑/
  路径穿越/失败隔离/vault 隔离；E13 普通+前台 admission capped；E15 对照组）。未改 `src/`/既有业务
  spec 逻辑/提案/示例；文档新增 `docs/design/review/m12.3-acceptance.md`、`m12-gate.md` §8、
  `gates.md` 状态与本 WBS；`CHANGELOG.md` 条目。本地验收+相关定向 63 examples 0 failures；全量
  `3628 examples, 2 failures, 2 errors, 11 pending`（仅既有 Windows 基线 4 项）；format/ameba 1041/check_docs/verify docs/anchors/release 与 PR CI 结果见
  `m12.3-acceptance.md` §3。未验证：真实 IMAP/真实邮件语料、Windows 发行包 charset 链长期稳定性、
  OS ACL/磁盘满、大邮件/高并发性能、macOS（暂停）；独立 Verifier 终验与 v0.10.0 tag 未做。

## 4. DAG 与开工三闸

```text
#1038（WP1）→ #1039（WP2）→ #1040（WP3）→ #1041（WP4）→ #1042（WP5，v0.10.0 发版）
跨期前置：#927（M11-WP1）→ {#1038, #1039, #1040, #1041, #1042}
```

- 全部边使用 GitHub 原生 `blocked_by`；正文「依赖」只作人读核对，Automation 不写 depends_on/kind。
- 五包挂同一 M12.3 期子卡 #1037，#1037 挂 Proposal #1011；父卡只聚合，不能替代依赖边。
- Automation order 为 `[12, 3, n]`，排在 M12 主期 `[12, 0, n]` 与 M12.2 `[12, 2, n]` 之后；M12 合计
  13 包 / 25–41.5 pd，全程序总量 493.5–786.5 pd / 296 包（development-plan 口径）。不改变 active 主线。
- #927 尚未合入；五包均被其阻塞，先 #927 后 M12.3，不并行改 `src/channels/`、`src/platform/bus/` 等共享面。
- 只有 active milestone、WP 前置完成证据与外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；三平台 CI 全过。
- WP5 把 E1–E16 逐项映射到证据并写入 `docs/design/review/m12-gate.md` 的 M12.3 段；允许「未实测」，
  不许编证据；真实 IMAP 服务、真实邮件语料、Windows charset 分支未验证项单列。
- v0.10.0 使用 manual minor；M12 清零（主期三包 + M12.2 五包 + M12.3 五包全部通过各自验收）后发布，
  并完成三平台资产、sha256 与裸 ubuntu:24.04 容器冒烟；M12.3-WP5 未过不得打 tag。
- 任一 No-Go 复现即阻断：「raw MIME 原样进正文」「>32 KiB 或非 UTF-8 邮件静默消失」「默认配置落原件」
  「前台档/其它会话可调 message.raw」「附件路径穿越或把 base64 回进 Prompt」「清理后仍可读」「丢弃无记录」。

## 6. 风险

- **Windows charset**：Crystal 1.22.3 的 `String#encode` 在 Windows 走 `LibIconv`（`iconv-2.dll`），
  当前发行包未带该 DLL；WP1 先加三平台探针并按结果选实现，否则只准 scrub + 标记，不得声称已支持。
- **真实语料**：样本为合成；真实邮箱的畸形 MIME、罕见 charset、超大/多附件与超时未实测，进未验证清单。
- **IMAP 差异**：`RFC822.SIZE` / HEADER.FIELDS 在真实服务上的返回未测；缺失时保守处理且不得无界读入。
- **隐私**：raw 含验证码、账单与附件；默认关闭、30 天、0600/0700；“删除”不承诺介质级擦除。
- **迁移编号**：契约以 v21 为基线；若期间有他包合入新迁移，应用下一个版本且不改既有迁移语句。
- **性能**：25 MiB 单封解析/转码可能占用单账号 fiber；尚无真实规模压测，性能指标不当作已验证。
- **Q9 边界**：飞书等渠道同类问题只写原则、另案；不得用本子期结论宣称全渠道已规范化。
