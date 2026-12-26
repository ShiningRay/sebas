# development-plan M13.3 · LLM 思考开关与强度配置（6–9 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [配置热更新](../../spec/11-hot-reload.md) ｜ [管理面](../../spec/09-admin-protocol.md)
> 契约：[thinking-config.md](../../proposals/thinking-config.md)；
> Proposal [#1244](https://github.com/ShiningRay/sebas/issues/1244) 已 accepted-design 并排入 M13。
> 期子卡：[#1280](https://github.com/ShiningRay/sebas/issues/1280)；工作包 #1281–#1283。

## 1. 范围与裁决

M13 子期 M13.3，`order [13, 3, n]`，排在 M13 主期 `[13, 0, n]`、M13.1 `[13, 1, n]` 与
M13.2 `[13, 2, n]` 之后；不改变当前 active 主线。三个实现包串行，合计 6–9 pd；期子卡不计
实现包数或 pd。

- Q1：仅 Agent 级 `agents.<name>.thinking`；`nil` = 不发参数，不做顶层默认。
- Q2：三字段闭集 `enabled` / `effort` / `budget_tokens`；`effort` 白名单 `low` / `medium` / `high`。
- Q3：逐候选映射；不能映射的可选维度忽略并 WARN（agent / model / 字段名），绝不制造 400。
- Q4：旁路（压缩 / 记忆固化 / 技能复盘 / replan）一律不发思考参数；fork 继承发起 Agent 的配置。
- Q5：Anthropic 开启 budget 型 thinking 时 `max_tokens = max(4096, budget_tokens + 4096)`；
  不开放 `max_tokens` 配置字段。
- Q6：首版只做参数控制 + 现有 `thinking_tokens` 统计，不解析 / 不落盘 / 不推送思考内容；
  管理面最小纳入 `agents.list` 只读与 `agents.update` 写 `thinking`。

非目标：顶层 thinking 默认、模型能力注册表、`max_tokens` 配置字段、思考内容解析 / 落盘 /
推送、Web / TUI 编辑器、`agents.create` 的 thinking 入参、任意 `extra_body` 透传。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| 配置装载与先验后换热更新链路 | 已交付 | 复用 `Loader` 的按 Agent 校验顺序与 `CURRENT` 换引用；不建边 |
| `Providers::Pool` 与 Provider 闭集 | 已交付 | 请求级参数走现有调用链，不重建池实例；不建边 |
| SSE 路径与 usage 归一化 | 已交付 | 流式请求体构建与 `thinking_tokens` 统计已有；不建边 |
| 厂商官方 API 文档与当前模型容量 | WP2 开工时 | 逐候选核对字段名、取值与组合优先级；不能核实的维度不发送 |
| 真实 provider 的计费与行为 | 未实测 | 记录 E.1 未验证项，不得以夹具代替真实兼容性声明 |

M13.3 无跨期语义前置。WP3 与 M12.5-WP3（#1057）同改 `src/agents/`、`src/admin/` 与
`src/platform/cli/`，以原生 `blocked_by` 作文件冲突前置，须其合入后解除；这不是语义依赖。

## 3. 工作包

### M13.3-WP1 思考配置模型与请求级参数管道：ThinkingConfig、Loader 校验与 Provider 签名（2–3 pd，#1281）

- 目标：新增 Agent 级 `thinking` 可选配置并接入 Loader 校验与热更新；引入不可变请求级
  `ThinkingOptions`，闭合全部 Provider 实现 / 包装器 / 调用点签名。本包不改 wire 字段。
- 范围：`AgentConfig#thinking` 与 `ThinkingConfig`（三字段闭集）；`validate_agent_thinking`
  （白名单、预算上下界、`enabled: false` 冲突、未知键/类型错误）；先验后换热更新；新增
  `Providers::ThinkingOptions` 与 `none`；`Provider#complete`、`StreamDefaults#stream`、
  `ResilientProvider#complete_with_metrics` 必填参数与闭集实现适配；既有调用点显式传
  `ThinkingOptions.none`。不保留无 options 的重载或默认值。
- 交付物：配置 schema / loader、options 类型、Provider 签名适配、配置正反例与原子性 spec、
  无状态与透传 spec、文档回写。
- 依赖：无本期前置。
- 验收：契约 §9 的 E1–E3；非法配置拒绝并保留旧值；同一实例连续不同 options 互扰为零；
  全仓没有省略 options 的调用点。
- Automation scope：`src/platform/config/`、`src/providers/`、`spec/platform/config/`、
  `spec/providers/`、`docs/`。

### M13.3-WP2 逐候选 wire 映射、安全降级与 Anthropic 预算联动（2–3 pd，#1282）

- 目标：在 `HttpProvider` 的 OpenAI-compatible 与 Anthropic 两条 wire 路径（非流式与 SSE）
  把 `ThinkingOptions` 按候选映射为厂商字段；不能映射的维度降级并 WARN；跨厂商 fallback
  不因 thinking 字段触发 400；Anthropic 的 budget thinking 联动 `max_tokens`。
- 范围：按 `@spec.format` / `@spec.id` / `@model` 的映射表（代码常量 + 当期官方文档来源）；
  非流式与流式共用同一入口；`enabled` / `effort` / `budget_tokens` 的逐候选转换与组合优先级；
  不支持维度省略 + `Log.warn`（agent / model / 字段名，不记正文）；不发送未识别字段或
  `extra_body`；Anthropic `max_tokens = max(4096, N + 4096)`（仅开启 budget 时）；响应解析、
  usage、重试与 400 语义不改。
- 交付物：映射实现与共享 helper、环回 HTTP 请求体夹具、fallback 故障注入、契约 §6 最终
  映射表与来源/未验证项。
- 依赖：M13.3-WP1（#1281）。
- 验收：契约 §9 的 E1、E5–E7 与 E11；两 format × 流/非流精确请求体；不支持维度被忽略且
  请求继续；跨候选 fallback 无 400；`max_tokens` 两路径一致。
- Automation scope：`src/providers/`、`spec/providers/`、`docs/`。

### M13.3-WP3 主 turn 接线、旁路隔离、管理面与独立验收（2–3 pd，#1283）

- 目标：把配置真实接到主 turn 与 fork 子执行；压缩、记忆固化、技能复盘、replan 显式走
  `ThinkingOptions.none`；固化 turn 开始快照的热更新口径；管理面最小暴露与写入；完成
  E1–E12 独立验收与文档回写。
- 范围：`AgentRuntime` 的 turn 开始快照与主 turn 传参（重试/fallback 同快照）；fork 继承；
  `LLMCompactor`、`MemoryConsolidator`、`Review`、`RecoveryDispatcher` replan 显式 none；
  全量调用点复核；`agents.list` 的 `thinking` 只读字段与 `agents.update` 的 `thinking` patch
  （对象整体替换 / null 清除，非法原子拒绝）；`agents.create` 不扩展、Web / TUI 不做；
  `spec/03`、`spec/09`、`spec/11`、`spec/13` 回写；`m13-gate.md` M13.3 段。
- 交付物：运行时与 fork 接线、四类旁路隔离、管理面字段、E1–E12 逐项证据与文档回写。
- 依赖：M13.3-WP2（#1282）；另有 M12.5-WP3（#1057）跨期文件冲突原生 blocked_by，须其
  合入后解除。
- 验收：契约 §9 的 E4、E8–E12 并逐项复核 E1–E12；主 turn 有声明字段，四类旁路无 thinking
  字段；fork 继承；热更新快照；管理面回读一致且非法值拒绝；标准四条 + docs-check + verify
  通过。
- Automation scope：`src/agents/`、`src/sessions/`、`src/orchestration/`、`src/admin/`、
  `src/platform/cli/`、`spec/agents/`、`spec/sessions/`、`spec/orchestration/`、
  `spec/admin/`、`spec/acceptance/`、`docs/`。

## 4. DAG 与开工三闸

```text
#1281（WP1）→ #1282（WP2）→ #1283（WP3，M13.3 收口）
#1057（M12.5-WP3，跨期文件冲突）→ #1283（WP3）
```

- 三条边均为 GitHub 原生 `blocked_by`；正文「依赖」只作人读镜像。其余「复用基座」不建边。
- 四卡挂同一期子卡 #1280，期子卡挂 Proposal #1244；父卡只聚合，不替代依赖。
- WP1 与 WP2、WP2 与 WP3 的 scope 重叠，按链串行；WP3 更被 #1057 的在途 scope 阻塞。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令
  Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；CI 全过。
- E1–E12 的逐项证据进入 `docs/design/review/m13-gate.md` 的 M13.3 段；允许明确「未实测」，
  不许编证据。WP3 未过不得打 v0.11.0 tag。
- 任一「缺省配置有 wire 变化」「旁路发出 thinking 字段」「跨厂商映射触发 400 并打断 fallback」
  「热更新影响进行中的 turn」「不支持维度被强发」「非法配置被接受」复现判 No-Go。
- v0.11.0 使用 manual minor；M13（含 M13.1、M13.2、M13.3）清零、m13-gate 通过后发布，
  未实测项进入发版说明。

## 6. 风险

- **官方字段时效**：逐候选字段名、取值与组合随厂商文档变化；WP2 以当期官方文档为准，
  环回夹具锁定请求体，不把本文示意当契约。
- **成本与延迟**：budget 型 thinking 与抬高的 `max_tokens` 会增加 token 成本与首响时间；
  真实分布未实测，记 E.1 未验证项。
- **流式快照**：进行中的流式 turn 与热更新并发的边界只在受控时钟和夹具中覆盖；真实
  gateway 长流未实测。
- **usage 口径**：`thinking_tokens` 只在既有 usage 字段有值时才有数据；跨供应商口径未经
  真机校准。
- **降级可观测性**：WARN 的按 turn 去重可能影响高频场景日志量；真实负载未测量。
