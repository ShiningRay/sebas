# development-plan M12.7 · 上下文管理可插拔：ContextBuilder 与 SessionCompactor（11–19 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 主期](m12-mcp-client-wiring.md) ｜ [插件层契约](../../spec/12-plugin-layer.md)
> 契约：[pluggable-context-management.md](../../proposals/pluggable-context-management.md)；
> Proposal [#159](https://github.com/ShiningRay/sebas/issues/159) 已 accepted-design 并排入 M12.7。
> 期子卡：[#1153](https://github.com/ShiningRay/sebas/issues/1153)；工作包 #1154–#1158。

## 1. 范围与裁决

M12 子期 M12.7，Automation order `[12, 7, n]`，排在 M12.6 之后；五个实现包串行，合计 11–19 pd；
期子卡不计实现包数或 pd。不改变当前 active 主线，v0.10.0 发版须等 M12 清零。

- Q1=A：ContextBuilder 同步纯函数 + 有界 capability 检索（宿主限定调用次数/超时/缓存），turn 首轮与
  每次 ReAct 迭代前在预算内重算，ReAct 中间消息由宿主作为不可删输入传入。
- Q2=A：宿主统一估算 token（CJK 按 1 token/字、其余约 4 字符 1 token），插件只建议、宿主最终校验，
  不新增 provider schema 字段。
- Q3=A：默认 fail-closed 拒绝该 turn 并写结构化错误与审计；可显式配置 `on_error: builtin` 回退且
  回退在响应与审计可见。
- Q4=A：规范化上下文按 turn 落审计记录（消息引用+摘要 hash+插件版本快照），重放复用快照不重调插件
  或检索；system/身份/审批/安全段由宿主强制注入且不可删。

非目标：改造 M3 插件沙箱/runner 基础能力、用 observe hook 冒充可替换压缩器、放开
`llm.request.before` 任意替换 messages、动态 skill 改写或原始渠道包改写、任意系统提示替换、
自由 claim 接管 Agent 回复、新增 provider tokenizer/context_window 字段。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| §12 插件运行时（manifest provides/capability/runner/watchdog） | 已交付 | 扩展点声明与派发复用基座；不建边 |
| `Providers.resolve` 与现有启发式 token 估算 | 已交付 | 宿主统一估算的复用口径；不建边 |
| #1215（M11.8-WP1 任务包：身份事实与注入接线） | WP3 开工前 | 同改 turn 上下文组装面，先 M11.8 后 M12.7；原生 blocked_by |
| 示例策略验证语料 | WP5 验收前 | 「摘要+最近消息+FTS5 检索」效果人工记录，不要求公网服务 |

## 3. 工作包

### M12.7-WP1 契约基线与配置/清单选择：ContextBuilder/SessionCompactor 类型、context 配置与 manifest provides 互斥（2–3 pd，#1154）

- 目标：两个显式扩展点契约类型与 `context.builder/compactor` 配置选择落地，manifest provides 与
  capability 联动，互斥唯一 active，热更新失败原子性；`llm.request.before` 边界回写。
- 范围：`ContextBuilder` / `SessionCompactor` 类型与错误码；`context` 配置块 schema/loader
  （`builder`/`compactor`/`on_error`/`budget_tokens`，全局 + per-agent 继承）；manifest provides
  识别与授权；互斥选择与热更新快照；spec 06/12 回写。
- 交付物：契约类型、配置 schema/loader、manifest provides 校验、互斥与热更新 spec、配置样例与文档。
- 依赖：无本期前置。
- 验收：契约 §11 的 E1–E3；旧配置无 `context` 块保持现状。
- Automation scope：`src/platform/config/`、`src/plugins/`、`src/agents/`、`spec/platform/`、
  `spec/plugins/`、`spec/agents/`、`docs/`。
- 实现记录（#1154，2026-12-26）：`src/agents/context/{contract,settings}.cr` 契约类型/错误码与配置继承；
  `src/plugins/context_extensions.cr` + `manifest.cr` provides/capability/冲突选择校验；`src/platform/config/`
  context schema、raw/typed loader 校验与 AMF 映射。测试见 `spec/agents/context_contract_spec.cr`、
  `spec/platform/config/context_config_spec.cr`、`spec/plugins/context_manifest_spec.cr`；配置样例与 E1–E3
  证据见 `docs/design/review/m12.7-wp1-acceptance.md`。WP2–WP5 内置实现/接线/审计/派发仍未实现。

### M12.7-WP2 内置 ContextBuilder、宿主 token 预算与有界 capability 检索（2–3.5 pd，#1155）

- 目标：内置默认实现保持尾部窗口语义；宿主统一估算与校验 token，插件只建议；有界 capability 检索
  带调用次数/超时/缓存上限；诊断脱敏。
- 范围：内置 ContextBuilder、`memory.window` 语义与取数边界改造、不可删段输入、宿主 TokenBudget 与
  保守估算、有界检索限额/缓存、预算/截断诊断。
- 交付物：内置实现、token 估算与预算模块、限额/缓存、spec 与文档回写。
- 依赖：M12.7-WP1（#1154）。
- 验收：契约 §11 的 E4–E6；内置实现与现状对照组语义等价；超预算按宿主校验处理。
- Automation scope：`src/agents/`、`src/sessions/`、`spec/agents/`、`spec/sessions/`、`docs/`。
- 实现记录（#1155，2026-12-26）：`src/agents/context/builtin_builder.cr` 内置尾部窗口（缺省 50）/扩窗与不可删段/ReAct/
  当前输入保留；`token_budget.cr` 委托既有 `TokenEstimate` 的宿主估算、advisory 仅记录、预算截断/拒绝与脱敏审计；
  `bounded_retrieval.cr` + `memory_retrieval.cr` 调用次数/超时/缓存/结果上限、Q3 fail-closed 与显式 builtin 回退；
  `src/sessions/context_history.cr` 完整历史与话题段取数边界（不提前 `.last(window)`，`load_topic` 摘要+open 段）。
  测试见 `spec/agents/context_{builtin,budget,retrieval}_spec.cr`、`spec/sessions/context_history_spec.cr`；E4–E6 证据见
  `docs/design/review/m12.7-wp2-acceptance.md`；顺带将 `spec/agents/sender_name_enrich_spec.cr` 的固定缓存时间戳改为
  相对当前时间（消除 24h TTL 后的既有时间敏感基线失败）。WP3 接线、WP4 审计存储、WP5 插件派发仍未实现。

### M12.7-WP3 每轮重算接线与请求变换边界：turn 首轮/ReAct 迭代、不可删段与 llm.request.before（2–3.5 pd，#1156）

- 目标：turn 首轮与每次 ReAct 迭代前调用 ContextBuilder；ReAct 中间消息不可删；失败默认 fail-closed，
  显式 builtin 回退可见；`llm.request.before` 不与 ContextBuilder 双路径覆盖。
- 范围：gateway / `AgentRuntime.run_rounds` 每轮接线、不可删段注入、失败与回退可见性、双路径冲突
  校验、同一轮版本快照与热更新边界。
- 交付物：每轮重算接线、失败/回退语义、请求变换边界校验、捕获型 Provider spec 与文档回写。
- 依赖：M12.7-WP2（#1155）与 #1215（M11.8-WP1 任务包：身份事实与注入接线）。
- 验收：契约 §11 的 E7–E9；捕获型 Provider 断言首轮与 ReAct 每轮均经 ContextBuilder。
- Automation scope：`src/platform/cli/`、`src/agents/`、`spec/platform/`、`spec/agents/`、`docs/`。
- 实现记录（#1156，2026-12-26）：`src/platform/cli/gateway_context.cr` 在 turn 起始取配置/插件版本快照并组装宿主强制段
  （identity/soul/memory/user/tool/approval/security/roster/referral/drops + ContextHistory.load_topic 摘要段）；
  `src/agents/context/turn_runtime.cr` 每轮调用 ContextBuilder、宿主强制段合并回既有单 system 形态、失败 fail-closed
  与 `on_error: builtin` 有界回退（诊断/审计/回复尾注可见）、context 模式非空 `system_append` 按 `authority_violation`
  拒绝并记 `context_request_conflict` 审计；`src/agents/context/agent_execution.cr` 在 AgentRuntime 实现首轮/ReAct/上限轮
  逐轮重算，工具/steer/checkpoint/stop 语义保持；gateway_turn/gateway_topic 接线 token 触发重建保留快照；legacy 无
  context 路径不变。测试见 `spec/agents/context_turn_runtime_spec.cr`、`spec/platform/cli/context_wiring_e2e_spec.cr`；
  E7–E9 证据见 `docs/design/review/m12.7-wp3-acceptance.md`。WP4 审计落库/重放、WP5 插件派发仍未实现（resolver seam
  缺省 fail-closed/回退）。

### M12.7-WP4 SessionCompactor 扩展点、规范化上下文审计快照与重放（3–5 pd，#1157）

- 目标：可替换压缩器接口与 builtin 适配；规范化上下文按 turn 落审计记录，重放复用快照不重调插件/检索；
  摘要版本与来源标识可追溯。
- 范围：SessionCompactor 运行时与 builtin 压缩器适配、摘要版本/来源范围/保留边界/来源标识、压缩提交
  与原子 checkpoint 归宿主、规范化上下文审计存储（只向前迁移）、hash 校验与重放、失败语义。
- 交付物：SessionCompactor 运行时、审计存储与重放路径、摘要版本/来源标识、失败与重放 spec、文档回写。
- 依赖：M12.7-WP3（#1156）。
- 验收：契约 §11 的 E10–E12；builtin 压缩对照组不回归；重放零重新检索/插件调用。
- Automation scope：`src/sessions/`、`src/platform/store/`、`src/agents/`、`spec/sessions/`、
  `spec/platform/`、`spec/agents/`、`docs/`。
- 实现记录（#1157，2026-12-26）：`src/sessions/compaction/context_compactor{,_support,_runner}.cr` 落
  `CompactionRuntime`/`BuiltinCompactor`/`CompactorSnapshot`/`CompactionOutcome` 与 `CompactionRunner#run_compaction`，
  builtin 适配保持旧 `LLMCompactor` 输入/提示词/对照；输出校验（schema/长度/预算/来源 hash/保留边界/插件版本）失败默认
  fail-closed 并写 `session_compaction_audits`（不含正文/摘要/异常文本），`on_error: builtin` 一次有界回退可见；
  `src/sessions/compaction/segment_sealer.cr`、`src/sessions/lifecycle/{lifecycle,archive_compaction}.cr` 接入宿主提交，
  `Store#seal_topic_segment` v26 事务写摘要版本/hash/来源范围/ids/保留边界/前序 hash/审计/memo（拒绝无来源覆盖/错链）；
  `src/platform/store/{context_audit_store,context_audit_methods,topic_segment_compaction}.cr` 只向前迁移 v26；
  `src/agents/context/{turn_audit,turn_audit_verify,turn_runtime,agent_execution}.cr` 按 turn/round 落规范化上下文审计并接 Replay（零
  builder/检索/插件调用，篡改 fail-closed）。测试见 `spec/sessions/compaction/context_compactor_{runtime,chain}_spec.cr`、
  `spec/platform/store/context_audit_store_spec.cr`、`spec/agents/context_turn_audit_spec.cr`、
  `spec/platform/cli/context_audit_e2e_spec.cr`；E10–E12 证据见 `docs/design/review/m12.7-wp4-acceptance.md`。WP5 插件派发与
  示例策略仍未实现。

### M12.7-WP5 插件派发接线、示例策略与独立验收：摘要+最近消息+FTS5 检索与 m12-gate 增补（2–4 pd，#1158）

- 目标：经 §12 插件运行时派发两个扩展点，交付「摘要+最近消息+FTS5 检索」示例策略，完成 E1–E15 验收
  留证与文档回写。
- 范围：插件派发接线（runner/capability/watchdog/超时与调用上限、active 版本快照）；示例插件与说明；
  E1–E15 证据、故障注入（异常/超时/超预算/版本切换/热更新/重放/摘要漂移）、未实测项；m12-gate M12.7 段；
  spec 06/12/13 与 CHANGELOG 回写。
- 交付物：派发接线、示例插件、验收证据与 m12-gate M12.7 段、文档回写。
- 依赖：M12.7-WP4（#1157）。
- 验收：契约 §11 的 E13–E15 并复核 E1–E12；WP5 未过不得打 v0.10.0 tag。
- Automation scope：`src/plugins/`、`src/agents/`、`spec/plugins/`、`spec/agents/`、`examples/`、`docs/`。
- 实现记录（#1158，2026-12-27）：`src/plugins/context_{protocol,plugin_adapters,bridge,gateway_wiring}.cr` 落动作协议
  `context.build`/`context.compact`（严格 JSON 类型/尺寸校验）、`PluginContextBuilder`/`PluginSessionCompactor`、`ContextBridge`
  （active 版本目录快照 + approved capability 快照、runner 超时/watchdog/≤64 capability、每次调用独立 `BoundedRetrieval`/FTS5
  `context.retrieval`、失败映射契约稳定码与 Q3）；`Dispatch#call_plugin_action` 支持已解析快照派发；新增示例
  `examples/plugins/context-strategy`（摘要+最近消息+FTS5 检索 + 确定性压缩摘要）；Gateway `context_builder_resolver`
  seam 缺省自动装配（显式注入优先；compactor 经 `CompactionRuntime.resolve` seam）。测试 `spec/plugins/context_bridge_spec.cr`
  （10 例）与 `spec/agents/context_plugin_e2e_spec.cr`（3 例）；E1–E15 复核与未实测项见
  `docs/design/review/m12.7-wp5-acceptance.md` 与 m12-gate M12.7 段。生产 CLI 归档压缩仍走旧压缩器装配（`src/sessions`/
  `src/platform/cli` 非本卡 scope），插件压缩器经 resolver seam 装配，未伪装成 builtin。

## 4. DAG 与开工三闸

```text
#1154（WP1）→ #1155（WP2）→ #1156（WP3）→ #1157（WP4）→ #1158（WP5，M12.7 收口）
#1215（M11.8-WP1 任务包）→ #1156（同改 turn 上下文组装面，先 M11.8 后 M12.7）
```

- 五条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写 depends_on/kind。
- 六卡挂同一 M12.7 期子卡 #1153，期子卡挂 Proposal #159；父卡只聚合，不能替代依赖边。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过。
- WP5 把 E1–E15 逐项映射到证据并进入 `docs/design/review/m12-gate.md` 的 M12.7 段；允许明确「未实测」，
  不许编证据；WP5 未过不得打 v0.10.0 tag。
- 任一「插件静默替换 builtin」「`llm.request.before` 与 ContextBuilder 双路径覆盖」「失败静默跳过」
  「重放重新执行检索/插件」「插件删宿主不可删段」「插件越权取得凭据/任意文件网络」复现即 No-Go。

## 6. 风险

- **真实 tokenizer 差异**：保守估算未按 provider 校准（Q2=A），偏差需实测记录。
- **检索延迟与超时**：插件有界检索对首响延迟影响未实测，以宿主限额与故障注入兜底。
- **摘要漂移**：来源标识与摘要版本链约束，长会话效果未实测。
- **重放跨版本**：插件版本升级后重放旧快照兼容边界未实测；hash 不一致 fail-closed。
- **示例策略效果**：摘要+最近消息+FTS5 检索在真实语料上的召回与成本未实测。
- **#1215 协同**：M11.8 身份事实与 turn 接线未落地时 WP3 不得开工。
