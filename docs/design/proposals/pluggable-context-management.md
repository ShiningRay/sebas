# 上下文管理可插拔：ContextBuilder 与 SessionCompactor 扩展点

> 状态：**accepted**（2026-12-23 定稿）；实现进度以 M12.7 期子卡为准。
> Tracking：[Proposal #159](https://github.com/ShiningRay/sebas/issues/159)。
> 期子卡：[#1153](https://github.com/ShiningRay/sebas/issues/1153)；工作包 #1154–#1158。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/159#issuecomment-7997258905)｜
> [研判](https://github.com/ShiningRay/sebas/issues/159#issuecomment-7091408609)。
> 复用契约：[插件层](../spec/12-plugin-layer.md) §12.5/§12.8/§12.11（先验后换、扩展点与 capability）、
> [会话与记忆](../spec/06-session-memory.md)、[agent-memory-layers.md](agent-memory-layers.md) §4.2。
> WBS：[m12-pluggable-context-management.md](../plan/wbs/m12-pluggable-context-management.md)。
> 修订记录：2026-12-23 初稿，按 Maintainer 确认的 Q1–Q4 定稿并排入 M12.7。

## 1. 背景与事实边界

2026-12-23 在 `origin/main` 复核，提案与研判的事实前提仍成立：

- 上下文构造写在 gateway：读 transcript 尾部 `memory.window`（缺省 50）条后拼成
  `[system] + history` 交 `Agents::AgentRuntime.run`；`run_rounds` 循环内原地追加
  assistant 工具调用、`tool result (...)` 与 steer 文本，ReAct 中间上下文绕过 gateway 的组装点。
- `.last(window)` 截断发生在取数层，builder 拿不到被丢弃部分；若允许扩窗须改造取数路径。
- `src/plugins/` 已有 manifest（`provides` / `capabilities`）、安装/激活/热更新与 runner 运行时，
  但 `provides` 只用于 `memory.backend` 等既有扩展点，尚无 `ContextBuilder` / `SessionCompactor`
  契约类型；`ContextBuilder` 在源码零命中，`SessionCompactor` 只在 M3-WP5 有交付要求、无契约定义。
- §12 的 `session.compact.before/after` 首版为 observe（不能 veto 或替换摘要），
  `llm.request.before` 为 gate + transform（可拒绝或追加受控 context）；把上下文引擎塞进 observe
  就是提案自己反对的「用 observe hook 冒充可替换压缩器」。
- `src/` 无 provider 级 tokenizer / context_window 元数据；token 估算仅有启发式实现
  （`RequestMetrics.estimate_tokens`、`IdleSealer.estimate_tokens`、`LLMCompactor.estimate_tokens`）。

## 2. 目标与非目标

目标：

- 提供显式、可配置、可热更新的两个上下文管理扩展点：`ContextBuilder`（每轮组装 Provider 实际使用的
  messages）与 `SessionCompactor`（可替换压缩策略），内置实现与插件实现遵循同一契约。
- 配置显式选择 `builtin` 或 `plugin:<id>`，互斥唯一 active；安装或启用插件不得静默替换内置行为。
- 宿主保留会话键、可信身份、transcript 权威存储、工具副作用、审批、重放与审计；插件只输出经 schema、
  大小与 token 预算校验的上下文或摘要，不直接取得 Provider、凭据、任意文件/网络能力。
- 同一 turn/轮固定配置与插件版本快照；失败默认 fail-closed，可显式配 builtin 回退且回退可见；
  规范化上下文按 turn 落审计快照，重放复用快照不重调插件或检索。
- 内置默认保持现有尾部窗口语义；示例插件采用「摘要 + 最近消息 + FTS5 检索」验证组合式上下文管理。

非目标：

- 改造 M3 插件沙箱 / runner 基础能力；新增市场或远端安装。
- 用 observe hook 冒充可替换压缩器；放开 `llm.request.before` 任意替换 messages。
- 动态 skill 改写、原始渠道包改写、任意系统提示替换、自由 claim 接管 Agent 回复。
- 新增 provider tokenizer / context_window schema 字段（Q2=A）。

## 3. 裁决记录

Maintainer 指令「通过 #159，排 M12」；研判四项待裁决经 Maintainer 逐项确认：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | 同步纯函数 + 有界检索、每轮重算 | ContextBuilder 同步纯函数，允许经 capability 做有界检索（宿主限定调用次数、超时、缓存）；turn 首轮与每次 ReAct 迭代前在预算内重算；ReAct 中间消息由宿主作为不可删输入传入 |
| Q2=A | 宿主统一估算、保守口径 | 宿主统一估算 token（CJK 按 1 token/字、其余约 4 字符 1 token，与现有启发式同口径）；插件只能建议、宿主最终校验；不新增 provider schema 字段 |
| Q3=A | 默认 fail-closed、可显式配 builtin 回退 | 默认拒绝该 turn 并写结构化错误与审计；显式 `on_error: builtin` 时有界回退且响应与审计可见；禁止静默跳过 |
| Q4=A | 规范化上下文落审计、重放复用快照 | 按 turn 落审计记录（消息引用+摘要 hash+插件版本快照）；重放复用快照不重新执行检索或插件；system/身份/审批/安全段由宿主强制注入且不可删 |

## 4. 扩展点契约（WP1）

### 4.1 ContextBuilder

输入：可信 session/agent scope、当前输入、持久历史与记忆的受控只读视图、模型上下文 / token 预算、
宿主强制不可删段（system/身份/SOUL/MEMORY/USER/审批/安全段）与 ReAct 中间消息。输出：结构化
messages、被引用记忆标识与诊断元数据（预算、估算值、截断范围）。同步纯函数 + 有界 capability
检索（调用次数、超时、缓存由宿主限额）。

### 4.2 SessionCompactor

输入：待压缩的不可变消息范围与预算。输出：摘要、保留边界、来源消息标识与审计元数据。压缩提交、
原子 checkpoint 与历史保留仍归宿主；`session.compact.before/after` 保持 observe，不承担替换职责。

### 4.3 宿主权威与不可删段

会话键、可信身份、transcript 权威存储、工具副作用、审批、重放与审计归宿主；插件输出不得绕过
hardline，不得删除宿主强制段，不得直接访问 Provider/凭据/任意文件与网络。

## 5. 配置、manifest provides 与互斥选择（WP1）

### 5.1 配置形状

```yaml
context:
  builder: builtin          # builtin | plugin:<id>，默认 builtin
  compactor: builtin        # builtin | plugin:<id>，默认 builtin
  on_error: fail_closed     # fail_closed | builtin，默认 fail_closed
  budget_tokens: 0          # 0=沿用现有窗口不设显式上限；正数=宿主 token 上限
agents:
  main:
    context:
      builder: plugin:smart-context   # per-agent 覆盖；未写字段继承全局
```

- 继承链：内置默认 → 顶层 `context` → `agents.<id>.context`；非法值、未知插件、未启用插件、
  未声明 `provides`、capability 未批准或冲突选择一律装载拒绝并保留旧配置。
- 互斥选择唯一 active；安装或启用插件不静默替换 `builtin`；卸载被引用插件先要求显式切回。

### 5.2 manifest provides 与授权

manifest `provides` 识别 `context.builder` 与 `session.compactor`；与 `capabilities` 批准联动，
未声明 provides 的插件不得被选；新增/提升 capability 须再次显式批准。

### 5.3 热更新与版本快照

配置热更新与插件 active 版本切换在下一 turn/轮生效；同一轮固定配置与插件版本快照，在途轮不混用。
切换失败保留旧快照与旧配置。

## 6. 内置实现、token 预算与有界检索（WP2）

- 内置 ContextBuilder 保持现有尾部窗口语义（`memory.window`，缺省 50），并接收宿主不可删段与
  ReAct 中间消息；window 截断在取数层的现状须在实现中说明并改造取数路径以支持扩窗/预算。
- 宿主统一 token 估算保守口径：CJK 按 1 token/字、其余约 4 字符 1 token（与现有启发式同口径）；
  插件只能给出建议值，宿主最终校验；超预算按截断或拒绝并记录诊断；不新增 provider schema 字段。
- 有界 capability 检索：宿主限定调用次数、超时与缓存上界；检索失败按 §7 失败语义处理；
  日志/诊断默认脱敏。

## 7. 每轮接线与请求变换边界（WP3）

- `ContextBuilder` 在 turn 首轮与每次 ReAct 迭代前调用：turn 首轮组装 `[system] + history`；
  ReAct 中间轮把 assistant 工具调用、`tool result (...)` 与 steer 文本作为不可删输入重算。
- 失败语义：默认 fail-closed 拒绝该 turn 并写结构化错误与审计；显式 `on_error: builtin` 时有界回退
  内置策略，回退必须在响应与审计中可见；不得静默丢失最新用户输入或重复副作用。
- `llm.request.before` 限定为 Provider 请求前的通用变换/观察：同一 messages 不得与 ContextBuilder
  双路径覆盖，冲突配置直接拒绝；其 model/provider/凭据/endpoint 仍由宿主固定。

## 8. SessionCompactor、审计快照与重放（WP4）

- SessionCompactor 输出经 schema、大小与预算校验；摘要版本、来源消息范围、保留边界、来源消息标识与
  审计元数据入库；压缩提交、原子 checkpoint 与历史保留归宿主；builtin 压缩对照组行为不回归。
- 规范化上下文按 turn 落审计记录：消息引用、摘要 hash、插件版本快照与 token 估算；存储走只向前
  schema 迁移（追加版本，不改已发布语句）。
- 重放复用该快照，不重新执行不可复现检索或外部记忆调用；hash 不一致 fail-closed；摘要版本与来源
  标识可追溯，反复压缩不得无来源覆盖；与 memo / idempotency 对齐。

## 9. 插件派发、示例策略与文档（WP5）

- 经 §12 插件运行时派发两个扩展点：runner、capability 授权、watchdog、超时与调用上限；
  配置 `plugin:<id>` 绑定 active 版本快照。
- 示例插件采用「摘要 + 最近消息 + FTS5 检索」组合策略，遵循现有 examples 约定，不含生产凭据；
  验证扩展点覆盖组合式上下文管理且不静默替换 builtin。
- 证据与未实测项写入 `docs/design/review/m12-gate.md` M12.7 段；文档回写 spec 06/12/13 与 CHANGELOG。

## 10. 契约回写清单

`docs/design/spec/06-session-memory.md`（上下文管理与压缩）、`12-plugin-layer.md`（两个显式扩展点、
provides、`llm.request.before` 边界、`session.compact.*` observe 不变）、`10-security.md`（不可删段、
最小授权、脱敏与 fail-closed）、`11-hot-reload.md`（context 配置热更新与版本快照）、
`13` 目录结构（新增模块）、`docs/design/plan/wbs/README.md`、`CHANGELOG.md`。引用用 §锚或路径，不用行号。

## 11. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | ContextBuilder / SessionCompactor 契约类型与错误码落地；宿主权威字段不可被插件修改 |
| E2 | `context.builder/compactor` 的 builtin\|plugin:<id> 全局+per-agent 继承与校验；非法/未知/未启用/未声明 provides/未授权/冲突选择装载拒绝并保留旧配置；无 `context` 块保持现状 |
| E3 | manifest provides 识别与互斥唯一 active；安装/启用插件不静默替换 builtin；卸载被引用插件 fail-closed |
| E4 | 内置 ContextBuilder 与现状尾部窗口语义等价（`memory.window` 缺省 50）；system/身份/审批/安全段不可删 |
| E5 | 宿主统一 token 估算保守口径（CJK 1 token/字、其余约 4 字符 1 token），插件只建议宿主校验；不新增 provider schema 字段；预算与截断诊断可审计 |
| E6 | 有界 capability 检索：调用次数/超时/缓存上限生效；失败按 Q3 处理；诊断脱敏 |
| E7 | turn 首轮与每次 ReAct 迭代前均调用 ContextBuilder；ReAct 中间消息由宿主作为不可删输入传入；捕获型 Provider 断言 |
| E8 | 失败默认 fail-closed 拒绝该 turn + 结构化错误与审计；显式 `on_error: builtin` 有界回退且响应与审计可见；不静默丢最新用户输入或重复副作用 |
| E9 | `llm.request.before` 不与 ContextBuilder 同时改写同一 messages（冲突配置拒绝）；同一轮固定配置与插件版本快照，热更新下一 turn/轮生效 |
| E10 | SessionCompactor 输出经校验（摘要、保留边界、来源消息标识、审计元数据）；压缩提交/checkpoint/历史保留归宿主；builtin 压缩对照组不回归 |
| E11 | 规范化上下文按 turn 落审计记录（消息引用+摘要 hash+插件版本快照+token 估算）；重放复用快照、零重新检索/插件调用；hash 不一致 fail-closed |
| E12 | 摘要版本与来源范围可追溯、反复压缩不无来源覆盖、与 memo/idempotency 对齐；schema 迁移只向前，新库/存量库均可升级 |
| E13 | 插件派发经 §12 runner/capability/watchdog/超时与调用上限；`plugin:<id>` 绑定 active 版本快照；未授权能力/超限拒绝 |
| E14 | 示例插件「摘要+最近消息+FTS5 检索」端到端可用且不静默替换 builtin |
| E15 | E1–E15 证据与未实测项入 m12-gate M12.7 段；文档门禁 docs-check / verify docs / verify anchors 通过；WP5 未过不得打 v0.10.0 tag |

## 12. 工作包切片（M12.7）

| WP | 工作包 issue | 估时 | 契约 | 主要验收 |
|---|---|---|---|---|
| WP1 | #1154 契约基线与配置/清单选择 | 2–3 pd | §4–§5 | E1–E3 |
| WP2 | #1155 内置 ContextBuilder、token 预算与有界检索 | 2–3.5 pd | §6 | E4–E6 |
| WP3 | #1156 每轮重算接线与请求变换边界 | 2–3.5 pd | §7 | E7–E9 |
| WP4 | #1157 SessionCompactor、审计快照与重放 | 3–5 pd | §8 | E10–E12 |
| WP5 | #1158 插件派发、示例策略与独立验收 | 2–4 pd | §9–§11 | E13–E15，复核 E1–E12 |

五包串行（WP1 → WP2 → WP3 → WP4 → WP5），合计 11–19 pd；WP3 另被 #1215（M11.8-WP1 任务包）原生阻塞：
同改 turn 上下文组装面，先 M11.8 后 M12.7。期子卡 #1153 只聚合不代替依赖边。

## 13. 风险与未验证

- **真实 tokenizer 差异**：保守估算口径未按各 provider tokenizer 校准（Q2=A 不新增 schema 字段），
  真实模型超限/截断偏差需在 WP5 记录未实测项。
- **有界检索延迟**：插件检索调用次数/超时分布与对首响延迟的影响未实测；以宿主限额与故障注入兜底。
- **摘要漂移**：反复压缩的语义漂移只能靠来源标识与摘要版本链约束，真实长会话效果未实测。
- **重放跨版本**：插件版本升级后重放旧快照的兼容边界未实测；hash 不一致一律 fail-closed。
- **示例策略效果**：「摘要 + 最近消息 + FTS5 检索」在真实会话语料上的召回与成本未实测。
- **#1215 协同**：M11.8 身份事实与 turn 接线尚未实现，WP3 以 #1215 为原生前置；实现顺序以两契约
  回写后的 §6/§7 为准。
