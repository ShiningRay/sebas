# development-plan M11 · 全渠道外部对话会话模型与 Agent 会话视图：对话目标隔离、来源元数据与前端展示（9.5–16 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.5 Agent 模板语义](m10-agent-template-semantics.md)
> ｜ [M11.2 AMF 与批量导入](m11-agent-manifest-import.md) ｜ [M11.3 记忆分层](m11-agent-memory-layers.md) ｜ [M11.4 回执通道](m11-workflow-report-channel.md)
> ｜ [M11.5 transcript 全文检索](m11-transcript-full-text-search.md) ｜ [M11.6 动态压缩](m11-compaction-token-trigger.md) ｜ [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[external-conversation-session-model.md](../../proposals/external-conversation-session-model.md)；
> Proposal [#923](https://github.com/ShiningRay/sebas/issues/923) 已 accepted-design 并排入 M11。
> 期子卡 [#926](https://github.com/ShiningRay/sebas/issues/926)。
> 实现进度（2026-12-24）：WP1–WP5 已合入（#927/#928/#929/#930/#931）；WP6 规格文档回写（#932；提案由 Maintainer/Scribe 跟进）；WP7 自动化验收证据汇编（#933，见 [m11-gate.md](../../review/m11-gate.md)），独立 Verifier 终验 / Maintainer 裁决待做。
> 本文件只覆盖 #923 七包；M11 另含子期 M11.2（#161）六包 9.5–16 pd、M11.3（#949）七包 11–18 pd 与 M11.4（#948）五包 4–6 pd、M11.5（#950）六包 9.5–15 pd、M11.6（#951）五包 7–11.5 pd、M11.7（#985）三卡 3.5–6.5 pd、M11.8（#1134）两卡 2–3.5 pd，
> M11 合计 41 包 / 56–92.5 pd。

## 1. 范围与裁决

M11 把「外部聊天工具中的一个对话」建成稳定模型（#923 研判确认的入站缺陷与管理面缺口）：peer 是外部对话的
稳定投递目标而非发送者；Lark 群聊按 `chat_id` 隔离、回复回原群；所有 IM Channel 规范化为统一
`ConversationTarget`；群会话只经显式 Binding 路由到独占 Agent；`sessions.list` 返回结构化来源；面板按
Agent → 账号 → 渠道 → 私聊 / 群聊只读展示。Maintainer 2026-12-19 指令「通过，排M11」，版本目标 v0.9.0
同日经询问确认。

- 群聊独占（Q1=A）：通配 Binding 只匹配 `p2p` / `local` / `unknown`；`group` 会话必须命中显式 `peer` Binding；
  同一 Agent 不得同时是群显式 Binding 与其他任一 Binding 的目标，违反即装载失败（fail-loud）。
- 历史会话（Q2=A）：升级前按发送者键落库的 Lark 群消息留在原会话、投影 `unknown`，不自动回拆。
- 名称（Q3=A）：账号别名取账号配置可选 `display_name`；群名与显示名查平台元数据 + memo 缓存（TTL），
  取不到回退 ID。
- 回复形态（Q4=A）：首版频道级发送，`thread_id` 只随元数据携带，不进会话键与出站。
- 热换（Q5=A）：Binding 热换后不自动迁移 Session，新 Agent 以新键形成新 Session。

非目标：话题 / 线程级 Session 与线程回复、SubChannel、独立 Conversation 表、跨渠道身份关联、显式会话交接、
历史会话自动修复工具、按可见性作用域的记忆、Email 线程隔离、TUI 改造、sebas-web React 面板改造。

边界：

- Q1–Q5 按研判建议项落地，未经 Maintainer 逐项指定；契约 §4.4 的路由与校验口径、§4.5 的字段形状、
  §4.6 的账号别名来源由 Scribe 按提案与研判展开。如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- 通配 Binding 不再匹配群会话是行为变更：迁移指引随 WP6 交付，WP7 复核群消息不被静默丢弃。
- Web 侧只含后端命令与主仓零构建面板（`src/admin/web/static/`）；React 面板在 sebas-web 仓（#853）。
- 新建 milestone M11 · v0.9.0（order 11 / track main），Automation order 取 `[11, 0, n]`；不改变当前 active 主线。
- M11 七包因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #234（Lark 生产接线）、#403（会话生命周期与只读界面） | 已交付 | 复用基座，不建跨期 blocked_by |
| #677 / #680 / #681（M9.1 共享命令服务、只读视图与对话提交） | 已交付 | `Service::Sessions` 单点与只读边界 |
| #924（消息来源元数据，2026-12-19 合入 `bfb5f8b`） | 已交付 | WP1 在其之上收口（对齐字段名、读兼容旧键名）；复用基座，不建跨期 blocked_by |
| M10.2 / M10.3 新渠道（`weixin` / `qqbot` / `dingtalk`） | WP1 开工前核对 | 已合入则纳入 WP1 适配器范围；未合入则其落地后按契约 §4.10 补齐 |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| E.1-20 外部对话真机条件 | WP4 / WP7 真机段前 | Lark 群聊往返与各平台名称查询权限均未实测 |
| sebas-web 独立仓 | WP3 / WP5 落地前核对 | 对 `sessions.list` 回执的消费；本期不改该仓 |

## 3. 工作包

### M11-WP1 入站规范化与 Lark 会话键：统一 ConversationTarget 与全适配器对话目标（1.5–2.5 pd，#927）

- 目标：渠道边界产出统一 `ConversationTarget`；`peer` 即 `conversation_id`，Lark 群聊按 `oc_<chat_id>` 建会话。
- 范围：值对象与 `conversation_type` 四值判定；`InboundMessage.source` 字段名对齐契约并补 `thread_id`
  （#924 已合入，读兼容其写入的旧键名）；Lark ws / callback 读取 `chat_id` / `chat_type`；Telegram 补 `chat.type`、
  发送者与 `message_thread_id`；Slack 带 `user` 与 `thread_ts`；WeCom AIBot 带 `sender_id`、App 回调无会话标识
  标 `unknown`；Email / TUI 只标形态；届时已合入的新渠道按同一值对象输出；peer 形态分类器单点。
- 交付物：`ConversationTarget`、全适配器入站规范化、Lark 群聊会话键、分类器、spec。
- 依赖：无前置。
- 验收：契约 §6 的 E1–E7、E9；对照组（私聊入站、排重与恢复扫描）不回归。

### M11-WP2 群绑定独占与出站回复：路由形态维度与 Loader 校验（1–2 pd，#928）

- 目标：群会话只经显式 Binding 路由到独占 Agent；Lark 群聊回复发回原群。
- 范围：`Routing::Table.resolve` 增加对话形态入参（分值表不动）；`Config::Loader` 群绑定独占校验，
  装载、热更新与 `accounts` / `bindings` 写命令同路径；无显式 Binding 的群会话沿用既有无 Binding 路径，
  审计带对话形态；Lark 出站前缀推导保留并验证；热换不迁移补 spec。
- 交付物：路由形态维度、独占校验、审计、spec。
- 依赖：M11-WP1。
- 验收：契约 §6 的 E8、E10；对照组（私聊 most-specific、fail-closed 审计、扫码建号访问绑定）不回归。

### M11-WP3 管理面来源投影：sessions.list source 与 sessions.read sender（1.5–2.5 pd，#929）

- 目标：`sessions.list.entries[]` 带结构化 `source` 与 `last_message`，`sessions.read` 行带 `sender`。
- 范围：`Service::Sessions` 单点扩投影，IPC 与 HTTP 同形；`SessionKey` 五段键解析；会话级 `conversation_type`
  持久化（`sessions` 可空列，迁移号实现时取）；取值顺序 持久化值 → 分类器 → `unknown`；`last_message`
  截断预览；历史行投影 `unknown`；`sessions.lifecycle` 形状不改。
- 交付物：来源投影、类型持久化与迁移、`last_message`、`sender` 投影、spec。
- 依赖：M11-WP1。
- 验收：契约 §6 的 E11、E12、E15；对照组（过滤表达式、分页、归档回放、旧客户端）不回归。

### M11-WP4 名称元数据：账号 display_name、平台名称查询与 memo 缓存（1.5–2.5 pd，#930）

- 目标：分组标题与发送者名称有可展示名称；取不到回退 ID，查询失败不影响读请求。
- 范围：渠道账号可选 `display_name`（沿用 `agents.<id>.display_name` 先例）；按渠道实现群名 / 显示名查询；
  memo 缓存（TTL 缺省 24 小时，不新建表）；异步刷新、同键合并、失败 10 分钟退避；显示名按需补入 LLM 来源标记的 `sender_name`（未命中回退 ID）。
- 交付物：账号别名、平台名称查询、缓存与刷新、spec。
- 依赖：M11-WP1。
- 验收：契约 §6 的 E13；对照组（账号装载、凭据校验、`accounts.*` 七命令）不回归。

### M11-WP5 面板展示：会话分组视图、来源只读提示与群聊转录发送者（1.5–2.5 pd，#931）

- 目标：零构建面板按 Agent → 账号 → 渠道 → 私聊 / 群聊浏览外部会话，外部会话保持只读。
- 范围：分组视图读 `source` 与 `last_message`；标题回退 `conversation_id`；群聊转录行前缀发送者；
  来源提示；非 tui 会话 composer 禁用不变；分组视图探针；sebas-web 消费只读核对。
- 交付物：分组视图、转录发送者、来源提示、探针、核对结论。
- 依赖：M11-WP3、M11-WP4。
- 验收：契约 §6 的 E14；对照组（三分区、归档回放、分页、tui 会话提交）不回归。

### M11-WP6 契约与文档回写：spec 03/05/06/09 与接入检查表（1–1.5 pd，#932）

- 目标：契约条款落进 spec 与 CHANGELOG；新 Channel 接入有检查表；Binding 行为变更有迁移指引。
- 范围：`spec/05` 新增 §5.11「外部对话目标与接入检查表」（原计划 §5.10，因 M10.2-WP8 已占用而顺延）并对全部渠道逐项对照；`spec/06` §6.1 peer 语义；
  `spec/09` §9.2 来源投影字段；`spec/03` §3.2 路由形态维度与群绑定独占；契约实现偏差回写；CHANGELOG 条目
  含行为变更与迁移指引。
- 交付物：四份 spec 回写、检查表、迁移指引、CHANGELOG。
- 依赖：M11-WP2、M11-WP3。
- 验收：契约 §6 的 E16、E17；`check_docs` FAIL=0；verify docs 与 anchors 通过。

### M11-WP7 独立验收：E1–E17 验收口径、对照组与 v0.9.0 门禁增补（1.5–2.5 pd，#933）

- 目标：对 M11 全链做独立验收，证据并入 `m11-gate.md`。
- 范围：假平台事件驱动入站复跑 E1–E17，HTTP 与 IPC 同形断言，面板走查；存量库升级路径（E15）；
  Binding 行为变更复核；对照组回归；标准四条与三平台 CI；`check_docs` FAIL=0；回写 `spec/14-roadmap.md`
  与 `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m11-gate.md`、未验证项清单、发布检查清单。
- 依赖：M11-WP5、M11-WP6。
- 验收：契约 §6 每条有证据或明确标注「未验证」；「同群多发送者拆成多个 Session」「群回复投到发送者私聊」
  「同一 Agent 同时服务群与私聊」「Web 代发外部渠道消息」任一复现判 No-Go。

## 4. DAG 与开工三闸

```text
#927（WP1）→ #928（WP2）；#927（WP1）→ #929（WP3）；#927（WP1）→ #930（WP4）
{#929, #930} → #931（WP5）；{#928, #929} → #932（WP6）；{#931, #932} → #933（WP7，v0.9.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 七包均挂期子卡 #926，#926 挂 Proposal #923；父卡只聚合，不能替代依赖边。
- WP1–WP4 同改 `src/channels/`、`src/platform/`，WP3 与 WP4 同改 `src/platform/store/` 与 `src/admin/`，
  scope 重叠，按 order 串行认领；不以「无前置」为由并行改动同一批文件。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 七包验收逐项进入 `m11-gate.md`，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「同群多发送者拆成多个 Session」「群回复投到发送者私聊」「同一 Agent 同时服务群与私聊」
  「Web 代发外部渠道消息」复现判 No-Go。
- 真机未跑通不得宣称 Lark 群聊可用、平台名称可取；未实测项进入 §15 风险与 release notes。
- v0.9.0 使用 manual minor；M11 清零（含七包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- 通配 Binding 不再匹配群会话是本期最大兼容风险：依赖通配服务群聊的存量配置需补显式 Binding；
  迁移指引随 WP6 交付，WP7 复核升级后群消息不被静默丢弃且审计可见。
- 平台名称查询依赖应用权限与接口可用性：scope 不足时回退 ID，功能降级不报错；真机未验证前不得宣称可用。
- #924 已合入（`bfb5f8b`），WP1 在其之上改 `src/platform/bus/` 与各适配器入站点；WP1 未合入前其余包不并行改同一批文件。
- 与 M10.2 / M10.3 的新渠道同改 `src/channels/`：按 order 串行；新渠道落地后按契约 §4.10 补齐。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
