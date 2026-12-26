# development-plan M13.1 · 上下文检查器：内容与逐段来源检视、preview/observed 与 sessions.context（5–7.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M13 主期](m13-self-update.md) ｜ [M12.10 段视图](m12-session-segment-view.md)
> 契约：[context-inspector.md](../../proposals/context-inspector.md)；
> Proposal [#1254](https://github.com/ShiningRay/sebas/issues/1254) 已 accepted-design，原排 M12 后由 Maintainer 改裁「改到m13」入 M13.1。
> 期子卡：[#1269](https://github.com/ShiningRay/sebas/issues/1269)；工作包 #1270–#1272。

## 1. 范围与裁决

M13 子期 M13.1，Automation order `[13, 1, n]`，排在 M13 主期 `[13, 0, n]` 之后；三个实现包串行，合计 5–7.5 pd；
期子卡 #1269（`kind:tracking`）不计实现包数或 pd。不改变当前 active 主线（仍为 M11），M13 milestone 标题与
`order: 13` / `track: main` 不变；v0.11.0 发版须等 M13（含 M13.1）清零并过门禁。

- Q1=A：`preview` 零副作用重建 + `observed` 实发请求快照双视角，分 WP1–WP3 交付；WP1+WP2 合入即可先用 preview。
- Q2=A：`observed` 存进程内有界内存 ring buffer，默认开启（每会话 8 次 / 全局 300 次 / 单请求 512 KiB），
  FIFO 淘汰计 `dropped_count`，不落盘、重启清空；配置链 `gateway.context_inspect.capture.*`。
- Q3=A：仅运维者管理面 `sessions.context`（IPC 与 `GET /api/v1/sessions.context` 同形），`anonymous: false`
  强制 token 鉴权、不进匿名白名单、不注册为 Agent 工具。
- Q4=B：`observed` 下对 `llm.request.before` 链做只读逐订阅者 trace，不改 `gate` 链式替换、memo 或预算语义；
  `preview` 不执行插件。
- 研判两处纠正采纳：system 来源闭集含 `roster` 与 `inbound_drops`（后者与 `skill_index_notice` 一样有写副作用，
  必须拆纯函数）；命令 manifest 基线以合并时 `origin/main` 最新条数 +1（`4d3c1efd` 基线为 80 条）。

非目标：改真实 turn prompt 文本或压缩触发规则、改 `gate` 替换/memo 语义、`observed` 落盘持久化、
可重放审计（归 #159-WP4 #1157）、暴露给 Agent 工具或匿名读取、主仓内实现 `sebas-web` 前端代码。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| 话题段/原文查询、`TokenTrigger.evaluate`、`TokenEstimate`、`TranscriptMessages`、`SelfConfigView` 来源层口径 | 已交付 | 只读复用；不建边 |
| `Commands::REGISTRY` 单源注册与 `anonymous` 鉴权字段 | 已交付 | `CommandDefinition` 自动派生 `/api/v1/sessions.context` 且默认 `anonymous: false`；不建边 |
| #1270（M13.1-WP1） | WP2 开工前 | WP2 依赖其 preview 投影器；原生 `blocked_by` |
| #1271（M13.1-WP2） | WP3 开工前 | WP3 在其 `sessions.context` 上开放 `observed`；原生 `blocked_by` |
| #1144（M13-WP4 `update` 命令） | WP2 开工前 | 同改管理命令注册与 `commands_manifest_spec.cr` 基线；跨期原生 `blocked_by` |
| #1168（M12.10-WP1 `sessions.segments` 命令） | WP2 开工前 | 同改管理命令注册与 `commands_manifest_spec.cr` 基线；跨期原生 `blocked_by` |
| `ShiningRay/sebas-web` 前端卡/PR | 独立仓跟踪 | 前端在独立仓另立卡/PR 留证；不阻塞主仓三包闭环、不入主仓 `Automation.scope` |

外部与未实测风险见 [risks.md](../risks.md) E.1-37，不写 `Automation.external`。

## 3. 工作包

### M13.1-WP1 无副作用纯组装抽取与 preview 上下文投影器：来源闭集、parts 区间、excluded 与 wire 视图（2–3 pd，#1270）

- 目标：抽取真实 turn 与 preview 共用的纯组装层（消除预览写副作用），交付 `preview` 投影器、
  `parts[]` 来源区间、`excluded[]`、`token_trigger` 纯函数预检与 OpenAI/Anthropic `wire` 投影。
- 范围：`turn_system_prompt` 抽分段 `SystemPart` 纯函数（含 `roster` 与 `inbound_drops` 段）；
  `skill_index_notice` 拆纯计算与 `seen` 提交；`inbound_drops_prompt` 拆只读查询、`format_inbound_drops` 与
  `mark_inbound_drops_notified` 提交；`agent_turn` 的 `config_snapshot` 传入身份/记忆注入与 `token_trigger`
  的 `Settings.resolve`；`Memory::Injection` 增 `assemble_detailed`（`assemble` 委托且输出字节不变）；
  `TopicPrefix` 拆返回 `TopicSegment` 与 `TranscriptRow` 的选择纯函数；新目录（`src/agents/context_inspect/`）
  实现 `preview` 投影（17 值 `origin_kind` 闭集、`parts[]`、`segments[]`、`excluded[]`、`summary`、`compaction`）
  与 `wire` 投影（`source_indices`）。
- 交付物：纯组装模块、`preview` 与 `wire` 投影器、副作用拆分重构、纯函数单测与逐字节对照/零副作用 spec。
- 依赖：无（原生 `blocked_by` 为空）。
- 验收：契约 §10 的 E1–E7（零副作用覆盖 `skill_index_seen` 与 `inbound_drops.notified_at`、插件调用计数与 hook budget；
  逐字节对照覆盖技能索引三态与 drops 有无两态）。
- Automation scope：`src/agents/`、`src/platform/cli/`、`spec/agents/`、`spec/platform/`、`docs/`。

### M13.1-WP2 sessions.context 管理面命令与鉴权接线：IPC/HTTP 同形、manifest 基线与审计边界（1–1.5 pd，#1271）

- 目标：将 `preview` 投影器接入 `sessions.context` 管理面命令（IPC 与 HTTP 同形、强制 token 鉴权），
  同步命令 manifest 基线并保证日志/审计无正文。完成后即可使用 `preview`。
- 范围：`src/admin/service/` 下 service 与 handler 并注册进 `Commands::REGISTRY`；`anonymous: false` 与匿名白名单核对；
  入参校验（`session_key`、`mode` 闭集、`include_content`、`max_chars_per_item`、`include_excluded`、
  `simulate_incoming_text` ≤4000 字符；preview 拒收 `request_id`；WP2 阶段 `mode=observed` 显式回
  `mode_not_supported` 不静默降级）；响应按契约 §4/§7 输出并支持 `max_chars_per_item` 截断标注；
  日志与账本只记元数据不含正文；Agent 各工具表不变式；`spec/admin/commands_manifest_spec.cr` 按最新基线 +1。
- 交付物：`sessions.context` 命令与 handler、注册与权限接线、正反例 spec、manifest 基线更新与 CHANGELOG/spec 09 回写。
- 依赖：#1270（本期 WP1）、#1144（M13-WP4）、#1168（M12.10-WP1），全部为原生 `blocked_by`。
- 验收：契约 §10 的 E10（鉴权/参数/日志/工具面/manifest）与 IPC/HTTP 同形、E1–E5 经命令返回不回归。
- Automation scope：`src/admin/`、`src/agents/`、`spec/admin/`、`spec/agents/`、`docs/`。

### M13.1-WP3 observed 实发请求捕获、插件链只读 trace 与独立验收收口（2–3 pd，#1272）

- 目标：开放 `observed` 快照（含 Q4=B 插件链 trace 与 ring buffer 配置链），完成 E1–E10 全量验收与文档证据收口。
- 范围：`request_id` 生成上提至 `llm_request` 并与 `RequestMetrics::Tracker` 共用；`llm_request` 内 `effective`
  确定后挂接可选 `context_capture` 回调并在完成后回填 `status` 与 `usage`；`SystemPart` 区间透传与轮内来源标签直记；
  内存 ring buffer（默认 8/会话、300 全局、512 KiB/请求上限，FIFO 与 `dropped_count`）与
  `gateway.context_inspect.capture` 配置链 loader 校验；`HookDispatcher` 可选只读 trace 回调（默认 nil，
  不改 `memo`/`budget`/`interpret`/`deny` 短路语义，trace 异常只 warn）；`sessions.context` 开放 `observed`
  并支持 `request_id` 定位与 `requests[]` 索引；契约回写 spec 06/09/10/13、CHANGELOG 与 `m13-gate.md` M13.1 段。
- 交付物：`observed` 捕获与 ring buffer 与配置链、只读 trace、`sessions.context` `observed` 分支、E1–E10 spec、文档与证据回写。
- 依赖：#1271（本期 WP2），原生 `blocked_by`。
- 验收：契约 §10 的 E8–E9 并复核 E1–E7、E10 全量；WP3 未过不得打 v0.11.0 tag。
- Automation scope：`src/agents/`、`src/plugins/`、`src/platform/cli/`、`src/platform/config/`、
  `spec/agents/`、`spec/plugins/`、`spec/platform/`、`docs/`。

## 4. DAG 与开工三闸

```text
#1270（M13.1-WP1）→ #1271（M13.1-WP2）→ #1272（M13.1-WP3，M13.1 收口）
#1144（M13-WP4 update 命令）→ #1271（同改命令注册与 manifest 基线）
#1168（M12.10-WP1 sessions.segments 命令）→ #1271（同改命令注册与 manifest 基线）
```

- 全部边均写入 GitHub 原生 `blocked_by` 并回读核对；各 WP 正文 `## 依赖` 小节与原生边逐号一致。
- 期子卡 #1269 挂 Proposal #1254（sub-issue），三张 WP 挂期子卡 #1269（sub-issue）；父卡只聚合不替代依赖边。
- `Automation.order` 分别为 `[13, 1, 1]`、`[13, 1, 2]`、`[13, 1, 3]`（期子卡 `[13, 1, 0]`）。
- 当前 active 主线 milestone 仍为 M11：本期卡虽已置 `status=Todo` 并挂 M13 milestone，仍须等 M13 成为可开工范围
  且全部原生前置完成证据齐备后方可被 Coordinator 认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与 No-Go 判据

- 标准四条 + `ruby tools/check_docs.rb` FAIL=0（无新增 WARN）+ `verify docs` / `verify anchors` + 两平台 CI 全绿。
- E1–E10 逐项映射证据进入 `docs/design/review/m13-gate.md` 的 M13.1 段；允许明确写「未实测」，不许编证据。
- 任一以下复现判 No-Go：preview 写入任何状态或触发真实封口 / preview 执行了插件 gate；system 漏 `roster` 或
  `inbound_drops` 段导致与真实首轮不逐字节一致；`sessions.context` 匿名可读或进入 Agent 工具面；日志或账本写入
  上下文正文；`mode=observed` 未就绪时被静默降级为 `preview`；ring buffer 超上限未计 `dropped_count` 或落盘持久化；
  只读 trace 改变 `gate` 的 memo、预算、deny 短路或 payload 替换结果。

## 6. 风险

- **跨期命令基线并发**：除 #1144 与 #1168 外，若再有其他在途卡新增管理命令，WP2 在合并前仍须 rebase 到最新
  `origin/main` 重算 `commands_manifest_spec.cr` 基线（正文按「合并时最新值 +1」约束，不写死 80）。
- **system prompt 演进**：后续子期若在 `turn_system_prompt` 增加新段，WP1 开工与 PR 合并前都须按当时源码
  核对分段闭集并同步 `parts[].kind`（保持既有 17 值 `messages[].origin_kind` 闭集或按契约版本升级规则扩展）。
- **ring buffer 内存与长上下文**：300 次全局上限与 512 KiB 单请求上限下理论峰值内存与 GC 压力需以 spec 压测确认，
  超出预期时如实记入 m13-gate 未实测/风险段而非放宽上限。
- **跨仓前端**：`sebas-web` 展示面板不在本仓三包内；主仓交付后仅以命令 JSON 契约为准回链，不宣称 Web 面板已可用。
