# development-plan M11.6 · compaction 触发补全：接近上下文上限的动态压缩（7–11.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M11 全渠道外部对话](m11-external-conversations.md) ｜ [M11.3 Agent 记忆分层](m11-agent-memory-layers.md)
> ｜ [M11.5 transcript 全文检索](m11-transcript-full-text-search.md) ｜ [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[compaction-token-trigger.md](../../proposals/compaction-token-trigger.md)；
> Proposal [#951](https://github.com/ShiningRay/sebas/issues/951) 已 accepted-design 并排入 M11。
> 期子卡 979。
> 实现进度（2026-12-24）：WP1 #980（PR #1185）、WP2 #981（PR #1195）、WP3 #982（PR #1210）、
> WP4 #983（PR #1217）已合入；WP5 #984（PR #1224）完成隔离实例 E1–E15、故障注入、延迟/频率观测与
> 对照组验收（证据见 [m11-gate.md](../../review/m11-gate.md) M11.6 段）；五包合计 7–11.5 pd 不变。

## 1. 范围与裁决

M11.6 补齐 spec §6.1 的另一半承诺：compaction 在「接近上下文上限」时触发。现状只有闲置封口与 `/new` 两条
触发，活跃长会话永不压缩，open 段原文按 `memory.window` 截尾。
Maintainer 2026-12-20 在研判评论勾选 Q1–Q4 并指令「通过 #951 排 M11」。

- token 口径（Q1=C）：启发式兜底，有 provider usage 时校准；校准只取每 turn 首轮请求的真实输入 token
  （契约 §4.1、§4.4）。
- 阈值（Q2=A+C）：阈值 = 窗口 × 固定比例（默认 0.8）；窗口与阈值按模型可配，agent 级可覆盖（契约 §4.6）。
- 与 idle 的次序（Q3=A）：token 阈值优先，每个 turn 边界先检查，命中即在组装前缀前同步封口（契约 §4.2、§4.3）。
- 首版范围（Q4=A）：仅单窗口动态封口，分段压缩另案。

因代码事实修正四处表述（勾选项的结论不变，契约 §8）：usage 只在装配 TUI 指标出口时才拿得到；边界封口的
锚点取倒数第二条、触发消息进新段；`memory.window` 的计数截尾仍先于 token 阈值发生；估算函数三处同源，
抽公共入口后旧入口委托。

非目标：分段压缩与摘要版本化；turn 内（工具轮之间）的检查；改 `memory.window` 的计数截尾语义或计数溢出
触发；usage 持久化；精确 tokenizer；`ContextBuilder` / `SessionCompactor` 可插拔（#159）；`session.compact.*`
hook payload 扩展；管理面新命令。

边界：

- 估算基数、`min_tokens` 门槛、默认值与配置键形状、校准样本的取法与夹取范围、不加封口在途互斥，均由 Scribe
  按研判展开（契约 §8），属落地细化而非新增裁决。如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- 原文不改写：摘要只落段行；封口走既有 `seal_topic_segment` 原子锚点。
- 现有 M11-WP1–WP7（#923）、M11.2 六包（#161）、M11.3 七包（#949）、M11.4 五包（#948）与 M11.5 六包（#950）
  名称、卡不动，M11 标题不改。M11.6 的 Automation order 取 `[11, 6, n]`，排在 `[11, 0, n]` 至 `[11, 5, n]`
  之后；不改变当前 active 主线。
- M11.6 五包因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #957（M11.3-WP2 启动注入） | M11.6-WP2 开工前 | 原生 `blocked_by`；同改 `Gateway#agent_turn` 所在目录，且注入会增大 system 消息——估算基数须含注入后的 system 消息，验收在其落地后做 |
| `LLMCompactor`（#424）与 `CompactionRunner` | 已交付 | 压缩器与协议原样复用，不建边 |
| `IdleSealer`（#540）与 `/new` 封段（#541 / #542） | 已交付 | 共用封口过程的抽取来源，不建边 |
| usage 归一化（#449） | 已交付 | `Providers::Usage#total_input_tokens` 是样本来源，不建边 |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| 外部依赖 | 无 | 验收用隔离实例、临时目录、脚本化写入与确定性压缩器桩 |

#957 尚未开工。M11.3 若调整拆包，M11.6 的跨子期边与 WP2 的接入点随之更新。

## 3. 工作包

### M11.6-WP1 配置链与估算口径：`compaction.token` 配置块、loader 校验、阈值解析与 `TokenEstimate`（1–2 pd，980）

- 目标：阈值可按模型与 agent 解析；token 估算只有一个实现。
- 范围：`CompactionConfig` 增 `token` 块（`enabled` / `ratio` / `context_window` / `threshold_tokens` /
  `models`），agent 级同名字段可空；loader `validate_compaction` 增 token 校验（`ratio` 在 (0,1) 内，
  窗口与阈值为正整数，`models` 键非空）；`Settings.resolve` 增 token 字段与阈值解析（显式阈值优先，
  否则窗口 × 比例，逐字段继承：内置默认 → gateway → models → agent）；
  `Sessions::Compaction::TokenEstimate`（`src/sessions/compaction/token_estimate.cr`）为唯一实现，
  `IdleSealer.estimate_tokens`、`LLMCompactor.estimate_tokens`、`RequestMetrics.estimate_tokens` 改为委托、
  签名与返回值不变。
- 交付物：配置块与校验、阈值解析、估算入口、spec。
- 依赖：无本期前置。
- 验收：契约 §6 的 E8、E13（解析侧）、E14（旧入口返回值不变）。

### M11.6-WP2 turn 边界触发与封口：判定纯函数、保留末条的锚点封口与三路共用封口过程（2–3 pd，981）

- 目标：活跃会话在 turn 边界按阈值自动封口，触发消息不被封进摘要；失败不阻塞 turn。
- 范围：判定纯函数（输入会话 kind、`messages`、open 段与原文行、token 配置、校准样本；输出锚点与待摘要
  原文或不触发），四个条件与每轮至多一次见契约 §4.2；锚点取 open 段倒数第二条，末条进新段；从
  `IdleSealer#seal` 与 `seal_new_segment` 抽出共用封口过程（runner → compactor → commit 回调
  `seal_segment`），闲置、token、`/new` 三路共用；`Gateway#agent_turn` 在 `messages` 组装后调用，
  成功后按新状态取 history，失败 warn 并按未封口前缀继续；`fork_child` 不触发；触发原因写日志。
- 交付物：判定、共用封口过程、gateway 落点、spec。
- 依赖：M11.6-WP1；#957（M11.3-WP2）。
- 验收：契约 §6 的 E1–E7、E13（触发侧）。

### M11.6-WP3 usage 校准：`AgentRuntime#on_usage`、首轮样本配对与样本表（1.5–2.5 pd，982）

- 目标：有真实 usage 时按其校准估算；拿不到时不影响触发判定；校准不依赖 TUI 指标出口。
- 范围：`AgentRuntime` 增 `on_usage` 回调（session_key、round、model、usage），装配该回调或 `metrics_sink`
  任一时请求走流式路径，都未装配时保持非流式 `complete`；gateway 在 turn 边界记下估算值，首轮 usage 到达时
  算比值并夹取到 `[0.5, 4.0]`，写入进程内按会话键的样本表；请求失败、备用模型接棒、usage 缺失不更新样本；
  样本 model 与 agent 主模型不一致按无样本处理；不持久化。
- 交付物：usage 出口、样本配对与样本表、判定接线、spec。
- 依赖：M11.6-WP2。
- 验收：契约 §6 的 E9–E12。

### M11.6-WP4 契约与文档回写：spec 06 / 13、M4x 契约衔接、CHANGELOG（1–1.5 pd，983）

- 目标：token 触发落进 spec；实现偏差回写契约；M4x 与 M11.3 契约的引用与现状一致。
- 范围：`spec/06-session-memory.md` §6.1 compaction 一句与 §6.1.1 的 token 触发段；`spec/13-module-layout.md`
  落位；`topic-segment-compaction.md` §2.2 生命周期图补 token 触发一条（不改既有定稿值）；
  `agent-memory-layers.md` §4.4 的估算口径引用更新；契约实现偏差回写；`docs/design/README.md` 状态；
  CHANGELOG 条目（含「默认开启、如何关闭、小窗口模型须配窗口」的提示）。
- 交付物：spec 回写、衔接句、CHANGELOG。
- 依赖：M11.6-WP3。
- 验收：契约 §6 的 E15；`check_docs` FAIL=0；verify docs 与 anchors 通过。

### M11.6-WP5 独立验收：E1–E15 验收口径、故障注入、对照组与 v0.9.0 门禁增补（1.5–2.5 pd，984）

- 目标：对 M11.6 全链做独立验收，证据并入 `m11-gate.md`。
- 范围：隔离实例按契约 §6 复跑 E1–E15（临时目录、脚本化写入、确定性压缩器桩或 `FakeProvider`）；
  故障注入（压缩器失败、锚点竞态、封口后仍超阈值、热更新中途变更阈值）；对照组回归（闲置封口、`/new`、
  归档封口、`session.read` / `session.topics` / `session.topic_read`、`sessions.list` / `sessions.read`）；
  记录触发时压缩调用对首响延迟的影响与封口频率；标准四条与三平台 CI；`check_docs` FAIL=0；
  回写 `spec/14-roadmap.md` 与 `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m11-gate.md` 的 M11.6 段、未验证项清单、发布检查清单。
- 依赖：M11.6-WP4。
- 验收：契约 §6 每条有证据或明确标注「未验证」；任一「触发消息被封进摘要」「失败阻塞 turn」「竞态下落两条
  摘要或段出现空洞」「未装配 usage 出口时请求路径改变」复现判 No-Go。
- 实现记录（2026-12-24，#984 / PR #1224）：新增 `spec/support/m11_6_acceptance_support.cr`、
  `spec/acceptance/m11_6_compaction_token_e2e_acceptance_spec.cr`（12 例）、
  `spec/acceptance/m11_6_compaction_token_fault_acceptance_spec.cr`（4 例）与
  `spec/acceptance/m11_6_compaction_token_measure_acceptance_spec.cr`（1 例延迟/频率观测）；
  E1–E15、故障注入、对照组、四条 No-Go 红线与延迟/频率实测见 `m11-gate.md` M11.6 段。

## 4. DAG 与开工三闸

```text
#980（WP1）→ #981（WP2）→ #982（WP3）→ #983（WP4）→ #984（WP5，v0.9.0 发版）
跨子期边：#957（M11.3-WP2）→ #981（WP2）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 五包均挂期子卡 979，期子卡挂 Proposal #951；父卡只聚合，不能替代依赖边。
- 跨子期边指向同 milestone 的先行子期，方向后指向前，不构成回依赖；#957 未清零前 WP2（及其后继）不可认领。
- WP1 与 WP2 同改 `src/sessions/compaction/`，WP2 与 WP3 同改 `src/platform/cli/`，WP1 与 WP3 同改 `src/agents/`，
  按依赖串行认领。M11.5-WP2（#972）与本子期 WP2 同改 `gateway_plugins.cr` 所在目录，按 order 串行。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。
- #985 已于同日排入 M11.7，其 WP2 任务包子项 B（#1213）以本子期 #981 为前置：共用封口过程的第四个调用方（run 终态封口，
  增「小段阈值」入参），方向后指向前，不构成回依赖（[m11-compaction-run-terminal-seal.md](m11-compaction-run-terminal-seal.md)）。

## 5. 期级门禁与发版

- 五包验收逐项进入 `m11-gate.md` 的 M11.6 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「触发消息被封进摘要」「失败阻塞 turn」「竞态下落两条摘要或段出现空洞」「未装配 usage 出口时请求路径
  改变」复现判 No-Go。
- 封口频率与首响延迟只按实测记录说话；未实测项进入 §15 风险与 release notes。
- v0.9.0 使用 manual minor；M11 清零（含 M11.6 五包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **计数截尾先于 token 阈值**：多数聊天形态的会话到不了默认阈值 25600，本子期主要覆盖被工具结果或长消息
  撑大的会话；计数溢出触发或改截尾口径待另裁（契约 §8）。
- **默认开启**：升级后活跃会话的封口频率上升，每次封口多一次 LLM 调用；关闭入口是 `compaction.token.enabled`。
- **usage 出口改变请求路径**：装配后所有 turn 的 LLM 请求改走流式路径，以 E11 锁定未装配时行为不变。
- **与 M11.3 同改 turn 组装**：以 #957 跨子期边串行，不并行改同一批文件。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
