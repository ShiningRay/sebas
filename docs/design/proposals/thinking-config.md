# LLM 思考开关与强度配置：Agent 级声明、逐候选映射与旁路隔离

> 状态：**accepted**（2026-12-26 定稿）；实现进度以 [M13.3 期子卡](https://github.com/ShiningRay/sebas/issues/1280) 为准。
> Tracking：[Proposal #1244](https://github.com/ShiningRay/sebas/issues/1244)。
> 期子卡：[#1280](https://github.com/ShiningRay/sebas/issues/1280)；工作包 [#1281](https://github.com/ShiningRay/sebas/issues/1281)、
> [#1282](https://github.com/ShiningRay/sebas/issues/1282)、[#1283](https://github.com/ShiningRay/sebas/issues/1283)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1244#issuecomment-8082595762)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1244#issuecomment-8076472551)。
> 相关契约：[配置热更新](../spec/11-hot-reload.md)、[管理面](../spec/09-admin-protocol.md)。
> WBS：[m13-thinking-config.md](../plan/wbs/m13-thinking-config.md)。
> 修订记录：2026-12-26 初稿，按研判建议项定稿并排入 M13 · v0.11.0。

## 1. 背景与事实边界

2026-12-25 对 `origin/main` 的研判逐条复核提案自述；以下约束构成设计的硬边界：

- `AgentConfig` 与 `ProviderConfig` 没有 `thinking` / `effort` / `budget_tokens` 字段
  （`src/platform/config/schema.cr`）；配置校验已有按 Agent 分块的先例
  （`validate_agent_resilience`、`validate_agent_fallbacks`，`src/platform/config/loader.cr`）。
- 生产请求路径是 `GatewaySecrets.default_provider` → `HttpProvider`（可经
  `IdentityCandidateProvider`）→ `ResilientProvider`。OpenAI-compatible 非流式请求体只有
  `model` 与 `messages`；SSE 只多 `stream` / `stream_options.include_usage`。
  Anthropic 非流式与流式都把 `max_tokens` 写死为 4096，且都不发 thinking 参数。
- 响应解析只收正文：Anthropic 丢弃 `thinking` 块与 `thinking_delta`，OpenAI 只取
  `delta.content`。`thinking_tokens` 只是 usage 归一化字段，不控制请求。
- `Provider#complete` 与 `StreamDefaults#stream` 只接 `messages`；实现闭集为
  `HttpProvider`、`ResilientProvider`、`IdentityCandidateProvider`、`FakeProvider`、
  `CrystalLLMProvider`（最后者不在生产链）。
- `Providers::Pool#for_agent` 按 `agent_id` 缓存一个 Provider 实例，主 turn、会话压缩、
  记忆固化、技能复盘、fork 子执行与失败恢复 replan 都用同一实例。**因此 thinking 只能是
  请求级参数，不能是 Provider 实例状态。**
- `HttpProvider.retryable_status?` 只把 408/409/425/429 与 5xx 判为可重试；400 是永久错误，
  `ResilientProvider` 遇到不可重试错误直接返回或停止备用链。**因此未识别字段或错误的跨厂商
  组合绝不能被发送。**
- 仓库没有模型能力注册表；`thinking_tokens` 与既有 usage 结构已在，不新增依赖。

## 2. 目标与非目标

目标：

- 为指定 Agent 增加可选的 `thinking` 配置，声明思考开关、强度档位与 token 预算。
- 缺省配置与今天行为**完全一致**：不发任何 thinking 参数，响应解析与 usage 口径不变。
- 配置经 Loader 校验，非法值原子拒绝并保留旧配置；支持热更新，下一 turn 生效。
- 只有目标 LLM 调用按声明生效：主 turn 与 fork 子执行使用配置；压缩、记忆固化、技能复盘、
  replan 等旁路不发送 thinking 参数。
- 逐候选把通用选项映射为各自的 wire 字段；不能映射的维度安全降级并发 WARN，绝不制造 400。
- Anthropic 的 budget 型 thinking 与现有固定 `max_tokens` 联动，避免预算吃掉正文空间。
- 管理面最小闭环：`agents.list` 只读暴露、`agents.update` 写 `thinking`。

非目标：

- 顶层 `thinking` 默认与继承层级（Q1 只做 Agent 级）；模型能力注册表。
- 任意 `extra_body` / `provider_options` 透传，或把字段名交给用户填。
- `max_tokens` 配置字段；把 `reasoning_content` / `thinking_delta` 解析、落盘或推送到
  TUI / Web；思考内容的展示。
- Web / TUI 表单编辑器；`agents.create` 的 thinking 入参；`CrystalLLMProvider` 的思考能力。
- 改变备用链的 400 语义、重试语义或 `thinking_tokens` 计量口径。

## 3. 裁决记录

Maintainer 2026-12-26 指令「通过 #1244，排 M13」。研判评论 Q1–Q6 取建议项定稿：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1 | 仅 Agent 级 | 只新增 `agents.<name>.thinking`；`nil` 等于不发参数，不做顶层默认 |
| Q2 | 三字段闭集 + effort 白名单 | `enabled` / `effort` / `budget_tokens`；`effort` 只收 `low` / `medium` / `high` |
| Q3 | 安全降级 | 不可映射的可选维度忽略并 WARN（agent / model / 字段名，不记正文），绝不制造 400 |
| Q4 | 旁路隔离，fork 继承 | 压缩 / 记忆固化 / 技能复盘 / replan 一律不发思考参数；fork 继承发起 Agent 的配置 |
| Q5 | Anthropic 预算联动 | 开启 budget 型 thinking 时 `max_tokens = max(4096, budget_tokens + 4096)` |
| Q6 | 首版边界 | 只做参数控制 + 现有 `thinking_tokens` 统计；不解析 / 不落盘 / 不推送思考内容；管理面最小纳入只读 `agents.list` 与写 `agents.update`，Web / TUI 编辑器另包 |

排期：M13 子期 M13.3，`order [13, 3, n]`，排在 M13 主期 `[13, 0, n]`、M13.1 `[13, 1, n]` 与
M13.2 `[13, 2, n]` 之后；三包串行，合计 6–9 pd。子卡与工作包见本文件页首与 §10。

## 4. 配置模型与装载校验（WP1）

### 4.1 `ThinkingConfig` 字段闭集

`AgentConfig#thinking : ThinkingConfig?` 是唯一入口；块缺省或三字段都缺省等于未配置。

| 字段 | 类型 | 缺省 | 语义 |
|---|---|---|---|
| `enabled` | `Bool?` | `null` | `true` 开启；`false` 显式关闭；`null` 不发送开关 |
| `effort` | `String?` | `null` | 通用档位，只收 `low` / `medium` / `high` |
| `budget_tokens` | `Int32?` | `null` | 思考 token 预算，`1..Int32::MAX - 4096` |

- 三字段可同时给出，也可只给一个；`enabled: true` 且不写 effort / budget 合法，由候选映射
  其默认开启行为。`enabled` 为 `null` 时只发送另外两个已配置维度。
- `enabled: false` 与非空 `effort` 或 `budget_tokens` 冲突，装载期拒绝。
- 字段闭集：未知键、类型错误、`effort` 非白名单、`budget_tokens <= 0` 或超过上限均拒绝。
  上限保证 §6.4 的加法不会溢出。
- `ThinkingConfig` 属于 `YAML::Serializable` 家族，沿用现有配置的严格反序列化；不新增
  任何文件或持久层。

### 4.2 Loader 校验与热更新

- 在 `validate_agents` 的逐 Agent 校验中新增 `validate_agent_thinking`，与
  `validate_agent_resilience` / `validate_agent_fallbacks` 同层；错误信息定位到
  `agents.<name>.thinking.<field>`。
- 热更新沿用「先校验后换 `CURRENT`」链路：校验失败原子拒绝并保留旧配置；成功装载后，
  下一 turn 读取新值，进行中的 turn 不变（§5.3）。
- 校验不通过时不得只提示后继续使用部分字段；不做「忽略非法值」的降级。

### 4.3 管理面最小写入与只读视图

- `agents.list` 的每个 agent 增加 `thinking` 字段：未配置为 `null`；已配置为
  `{ "enabled": bool|null, "effort": string|null, "budget_tokens": int|null }`。
  与既有未暴露字段的 null 口径一致，不留空键。
- `agents.update` 的 patch 接受 `thinking` 键：对象表示整体替换该块，`null` 表示清除；
  校验与 §4.2 同一套规则，非法值原子拒绝。不是逐字段合并——要把 `effort` 清空就整体替换。
- `agents.create` 不扩展该字段；Web / TUI 编辑器不做（Q6）。

## 5. 请求级参数与调用方边界

### 5.1 `ThinkingOptions` 与 Provider 签名

- 新增不可变 `Providers::ThinkingOptions`：`enabled : Bool?`、`effort : String?`、
  `budget_tokens : Int32?` 与 `none` 常量（三字段皆空）。它不持有 Agent 身份以外的运行时状态。
- `Provider#complete`、`StreamDefaults#stream`、`ResilientProvider#complete_with_metrics`
  的签名增加该参数；同步 `HttpProvider`、`ResilientProvider`、`IdentityCandidateProvider`、
  `FakeProvider` 与 `CrystalLLMProvider` 的实现。**不提供省略 options 的重载或默认值**：
  编译器强制每个调用点显式选 `ThinkingOptions.none` 或真实配置，避免漏改旁路。
- `ResilientProvider` 每次候选尝试都传同一 options；不新增候选级可变状态。
  `IdentityCandidateProvider` 原样透传（它只改 system 身份文本）。`CrystalLLMProvider`
  只做签名兼容，不宣称支持思考参数。
- 不在 `HttpProvider` 实例上存 `@thinking`，也不新增全局配置缓存；请求参数与连接池、凭据
  的生命周期解耦。

### 5.2 调用方边界

- 主 turn（`AgentRuntime`）在 turn 开始时从当前 `AgentConfig#thinking` 生成一次
  `ThinkingOptions` 快照，传给本轮所有请求（含重试与 fallback）。
- fork 子执行继承发起 Agent 的 thinking 配置（Q4）；同样按本轮快照使用。
- 以下旁路**显式**传 `ThinkingOptions.none`，且不得用 `enabled: false` 冒充：
  `LLMCompactor`（会话压缩摘要）、`MemoryConsolidator`（记忆固化）、`Review`（技能复盘）、
  `RecoveryDispatcher` 的 replan（经 `gateway_hooks` 取池实例处）。
- 全量 Provider 调用点复核：除上述显式使用方之外一律 `none`。新增调用点若取默认无参
  重载即编译失败；spec 枚举 Provider 调用点与旁路名单。

### 5.3 热更新与 turn 快照

- 配置热更新成功后，下一 turn 从最新配置重新解析 options；进行中的流式 turn 用 turn
  开始时的快照跑完，中途不换参。
- 同轮的重试与 fallback 候选共用这一份 options；映射在 `HttpProvider` 内逐候选发生，
  不改变切换顺序。
- 不因 thinking 参数变化而重建 Provider 池实例；只要请求参数即可生效。

## 6. 逐候选 wire 映射（WP2）

### 6.1 映射原则

- 映射在 `HttpProvider` 的请求体序列化处完成，键取候选的 `@spec.format`、`@spec.id` 与
  `@model`；非流式与流式共用**同一**映射入口，避免两份表漂移。
- 映射表是代码内白名单常量，逐候选附**当期官方 API 文档来源**；本节的字段仅为方向示意，
  不是定稿字段名。实现必须核对当期文档并在 PR 回写最终表与来源。
- 只能发送候选文档列出的字段与取值；不得把用户输入当字段名，也不得发任意
  `extra_body` 或未识别键。配置已在 Loader 做了枚举与数值校验。
- 示例方向（待核实）：OpenAI-compatible 的档位字段、Anthropic 的 budget 型 thinking 对象、
  DeepSeek 的 thinking 开关对象。不得把这些名字直接当契约。

### 6.2 维度映射与组合

- `enabled: true`：映射到候选文档的开启表达；候选只支持由档位/预算隐含开启时按其文档映射。
- `enabled: false`：只有候选有**文档化的关闭表达**时才发送；否则省略并 WARN，不强行发送。
- `effort`：候选支持对应档位才发送；映射不到的值/维度省略并 WARN。
- `budget_tokens`：候选支持数字预算才发送；不支持时省略并 WARN。
- 同时给 `effort` 与 `budget_tokens`：文档允许同时表达则都发；只能表达一维时取候选文档中
  语义最接近的一维并 WARN 另一维；文档互斥时不得发冲突组合。表内逐候选写清优先级。

### 6.3 安全降级与 400 边界

- 候选不支持任何已给维度时，请求体与未配置 thinking 时一致，并 WARN；不使请求失败。
- WARN 记 `agent`（调用方标识）、`model` 与字段名，不记消息正文、凭据或其他敏感内容。
- 不得因 thinking 映射改变 `HttpProvider.retryable_status?` 或 `ResilientProvider` 的
  400 永久错误语义；靠「只发文档字段 + 逐候选降级」保证不制造 400。
- 验收必须覆盖：候选不支持 → 无字段发出 → fallback 候选接到正常请求；不能从代码推断
  代替环回请求体断言。

### 6.4 Anthropic 的 `max_tokens` 联动

- Anthropic 请求映射到开启 budget 型 thinking 且 `budget_tokens = N` 时，非流式与流式
  两个请求体的 `max_tokens` 都是 `max(4096, N + 4096)`；无该组合时仍为 4096。
- 该下限只影响对应请求的 Anthropic wire 请求体；**不**新增可配置的 `max_tokens` 字段。
- 校验上限 `N <= Int32::MAX - 4096` 保证加法不溢出；写入 spec 的边界用例。

## 7. 可观测性与用量

- `thinking_tokens` 继续按现有 usage 归一化路径上报（OpenAI 的 `reasoning_tokens`、
  Anthropic usage 口径不动）；不新增指标，也不改变指标形状。
- 首版不解析、不保存、不推送思考内容；响应解析行为除现有 usage 外不变。
- 降级 WARN 是唯一新增可观测信号，字段如 §6.3，不写消息正文；可按 turn 去重，但不得
  丢掉首次提示。
- 不自增持久状态；所有 thinking 状态只存在配置树与当次请求的不可变 options。

## 8. 契约回写清单

实现 WP 必须在同一 PR 或紧随的文档 PR 中回写：

- `docs/design/spec/03-core-concepts.md`（`agents.<name>.thinking` 配置样例与字段说明）。
- `docs/design/spec/09-admin-protocol.md`（`agents.list` 的 thinking 回执、
  `agents.update` 的 thinking patch）。
- `docs/design/spec/11-hot-reload.md`（下一 turn 生效与 turn 开始快照口径）。
- `docs/design/spec/13-module-layout.md`（新增 `ThinkingOptions` / 映射 helper 的归属）。
- 本文 §6 的最终候选映射表（含官方来源与未验证项）与 `docs/design/review/m13-gate.md`
  的 M13.3 段。
- 对应 `[Unreleased]` CHANGELOG 条目由 WP 的 PR 携带。

## 9. 验收口径

- **E1 缺省零变化**：没有 `thinking` 配置时，OpenAI-compatible 与 Anthropic 的非流式 / SSE
  请求体与今天逐字节一致（不发任何 thinking 字段；Anthropic `max_tokens` 仍 4096），
  `thinking_tokens` 统计不变。
- **E2 配置校验**：合法三字段与组合可装载；非法 `effort`、越界 `budget_tokens`、未知键、
  类型错误与 `enabled: false` 冲突组合被拒绝；非法热更新原子拒绝并保留旧配置。
- **E3 请求级无状态**：options 按请求传入；Provider 实例不存 thinking 状态。同一池实例
  顺序或并发服务主 turn 与旁路时，旁路无字段、主 turn 有声明字段（FakeProvider 记录与
  环回请求体双重证明）。
- **E4 主 turn 与快照**：主 turn 按声明发送（非流式 + 流式）；turn 开始取快照，中途热更新
  不改本轮，下一 turn 生效；本轮重试与 fallback 复用同一 options。
- **E5 逐候选映射**：每种 format 的映射符合当期官方文档；环回 HTTP 夹具精确断言请求体
  字段与取值（两 format × 非流式 / SSE）。
- **E6 安全降级**：不支持的维度被忽略并 WARN（agent / model / 字段名，无正文）；
  `enabled: false` 不强发；候选不支持时无未识别字段；跨候选 fallback 不因 thinking
  参数出现 400，400 原语义与 fallback 链不变。
- **E7 Anthropic 预算**：开启 budget 型 thinking 时两路径 `max_tokens = max(4096, N + 4096)`；
  没有该组合时仍 4096；边界值不溢出、不拒绝。
- **E8 旁路隔离**：LLMCompactor、MemoryConsolidator、Review、replan 四个旁路显式传
  `ThinkingOptions.none`，请求体没有 thinking 字段，与现状一致。
- **E9 fork 继承**：fork 子执行继承发起 Agent 的 thinking 配置，不泄漏给旁路。
- **E10 管理面**：`agents.list` 的 `thinking` 缺省为 null、有值时三键齐全；`agents.update`
  可整体写入 / 用 null 清除 `thinking`，非法值与未知键原子拒绝，回读一致；`agents.create`
  未新增该入参。
- **E11 用量口径**：`thinking_tokens` 的归一化与上报路径不变；无思考内容解析、落盘、推送。
- **E12 文档与门禁**：§8 的文档回写、标准四条、docs-check、verify docs/anchors 全过；
  新增/调整卡片的 `check_card_metadata` 自检通过。

## 10. 工作包切片（M13.3）

| WP | 卡 | 范围摘要 | 估时 |
|---|---|---|---|
| WP1 | [#1281](https://github.com/ShiningRay/sebas/issues/1281) | `ThinkingConfig`、Loader 校验与热更新；`ThinkingOptions`；Provider 闭集签名与调用点显式 none | 2–3 pd |
| WP2 | [#1282](https://github.com/ShiningRay/sebas/issues/1282) | 逐候选 wire 映射（两 format × 流/非流）、安全降级 WARN、Anthropic `max_tokens` 联动 | 2–3 pd |
| WP3 | [#1283](https://github.com/ShiningRay/sebas/issues/1283) | 主 turn / fork 接线、四类旁路隔离、管理面、E1–E12 独立验收与文档回写 | 2–3 pd |

- 串行边：WP1 → WP2 → WP3；全部为 GitHub 原生 `blocked_by`。三包挂期子卡 #1280，期子卡挂
  Proposal #1244。WP3 另被 M12.5-WP3（#1057）以跨期文件冲突原生 `blocked_by` 阻塞。
- Automation order `[13, 3, n]`，排在 M13 主期与 M13.1、M13.2 之后；不改变当前 active 主线。
- 只是排期落地，**不指令 Implementer 开工**；开工须过 active milestone、前置完成证据与
  外部依赖三闸。

## 11. 风险与未验证

- **官方字段与取值会变**：映射以 WP2 开工时当期官方文档为准，测试夹具锁定请求体；
  `deepseek`、OpenAI 推理模型与 Anthropic 之间是否支持 `effort` 维度未经真机验证。
- **成本与延迟**：thinking 预算会吃掉 token 与首响时间；`max_tokens` 抬升只解决预算约束，
  没有真实 provider 的成本分布测量（记 E.1 未验证项）。
- **流式快照**：进行中的流式 turn 与热更新并发的窗口只在受控时钟与夹具中覆盖；真实
  gateway 下的长流未实测。
- **usage 口径**：`thinking_tokens` 只在现有字段有值时才有数据；跨供应商的实际口径未
  在真机上校准。
- **降级可观测性**：WARN 按 turn 去重可能影响高频场景的日志量，真实负载未测量。
