# development-plan M11.3 · Agent 记忆分层落地：五层 Markdown 读写、巩固流程与启动注入（11–18 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M11 全渠道外部对话](m11-external-conversations.md) ｜ [M11.2 AMF 与批量导入](m11-agent-manifest-import.md)
> ｜ [M11.4 回执通道](m11-workflow-report-channel.md) ｜ [M11.5 transcript 全文检索](m11-transcript-full-text-search.md) ｜ [M11.6 动态压缩](m11-compaction-token-trigger.md) ｜ [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[agent-memory-layers.md](../../proposals/agent-memory-layers.md)；
> Proposal [#949](https://github.com/ShiningRay/sebas/issues/949) 已 accepted-design 并排入 M11。
> 期子卡 [#955](https://github.com/ShiningRay/sebas/issues/955)。
> 实现进度（2026-12-24）：WP1–WP6 已合入（#956–#961 / PR #1191 / #1193 / #1197 / #1199 / #1203 / #1206）；
> WP7 自动化验收证据汇编（#962，PR #1212，见 [m11-gate.md](../../review/m11-gate.md) M11.3 段）；未验证项
> （真实模型巩固质量、多会话巩固输入规模、macOS/三平台 watch 粒度等）见该段；七包合计 11–18 pd 不变。

## 1. 范围与裁决

M11.3 把 spec §6.2 的五层记忆从纸面落到运行时（#949 研判确认的四项偏差）：五层 Markdown 有唯一的层定义、
路径解析与读写入口；turn 组装时注入 SOUL + MEMORY + USER；HISTORY.md 在 turn 收尾追加；每日笔记落盘即入
FTS5 且只对所属 Agent 可见；后台巩固用该 agent 绑定的 provider 把近期会话消化进 MEMORY.md 与 USER.md；
管理面提供 `memory.*` 命令闭集。Maintainer 2026-12-20 指令「通过排M11」。

- 注入层（Q1）：SOUL + MEMORY + USER；HISTORY 与每日笔记不进 prompt。
- 预算（Q2）：各层独立 token 预算，超限保留头部并在尾部标注截断。
- 触发（Q3，勾选 A + C 按 C 落地）：消息数阈值与闲置两条触发都接，先到者触发；不取「同步 trim 会话」。
- 失败（Q4）：保留旧 MEMORY.md 原样并记一条账本，不重试、不阻断 turn。
- 隐私（Q5）：USER.md 只收稳定偏好，凭证 / 联系方式 / 证件号写入前过滤并提示。
- 先后（Q6）：先内建五层闭环跑通，再按 #159 抽 `memory.backend`。

非目标：transcript 自动入 FTS5（#950）与接近上下文上限的动态压缩（#951）；ContextBuilder /
SessionCompactor / `memory.backend` 的插件接口（#159）；向量库与外部记忆服务；跨 Agent 记忆共享；
`memory.save` 工具改造；Web 面板、CLI 入口与 TUI 视图；模型侧写笔记的新工具。

边界：

- Q1–Q6 取研判评论勾选项（勾选由 Maintainer 亲手修改）；配置键形状、默认值、游标初始化、
  「不重试」的落地与命令闭集由 Scribe 展开，属落地细化而非新增裁决（契约 §8）。
  如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- 既有 `memory.window` 是 turn 历史尾部条数，语义不变；巩固阈值落在 `memory.consolidate.window`。
- 注入默认开启是行为变更：存量 agent 的默认 SOUL 文案进入 prompt，可按全局或按 agent 关闭。
- 现有 M11-WP1–WP7（#923）与 M11.2-WP1–WP6（#161）名称、卡不动，M11 标题不改。M11.3 的
  Automation order 取 `[11, 3, n]`，排在 `[11, 0, n]` 与 `[11, 2, n]` 之后；不改变当前 active 主线。
- M11.3 七包因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #53（双轨统一）、#540（闲置封口作业）、#424（LLM 摘要压缩器）、#446（技能沉淀） | 已交付 | 记忆目录约定、supervisor 子树、agent 绑定 provider 取法与 turn 收尾挂点；作复用基座，不建跨期 blocked_by |
| 来源元数据回填（PR #924 已合入） | 已交付 | 可重入回填的 memo 标记模式（`transcript_source_store.cr`），每日笔记回填照此 |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| #159 | 未排期 | 只对齐口径（复用 `Store#index_memory`），不建边 |
| #951（M11.6 compaction 触发补全，2026-12-20 排入） | 已排期 | 同改 `Gateway#agent_turn` 所在目录：M11.6-WP2 以本子期 #957 为前置，方向后指向前；M11.6-WP1 把 token 估算抽成 `TokenEstimate`，`IdleSealer#estimate_tokens` 保留为委托入口，本契约 §4.4 的引用继续有效（[compaction-token-trigger.md](../../proposals/compaction-token-trigger.md) §4.1） |
| #950（M11.5 transcript 全文检索，2026-12-20 排入） | 已排期 | 同改 `Store#search_memory`、`memory.search` 与管理面分派表：M11.5-WP1 / WP4 以本子期 #958 / #960 为前置，方向后指向前；`index_memory` 的按 key 删除加 `kind` 限定、签名不变（[transcript-full-text-search.md](../../proposals/transcript-full-text-search.md) §4.4） |
| 外部依赖 | 无 | 验收用隔离实例、临时目录与脚本化 provider |

## 3. 工作包

### M11.3-WP1 五层记忆文件原语与配置：层闭集、原子写、HISTORY 轮转与 memory.* 配置链（1.5–2.5 pd，#956）

- 目标：五层记忆文件有唯一的层定义、路径解析与读写入口；记忆相关配置有唯一的继承链解析点。
- 范围：`src/agents/memory/`（层名闭集 soul / memory / user / history / note 与路径解析单点、读取、
  原子写、HISTORY 追加与轮转、每日笔记列表）；`AgentInstance#memory_read` / `memory_write` 委托到
  同一实现；敏感内容模式集与过滤函数；`MemoryConfig` 增 `inject` / `consolidate` / `history` 与
  `gateway.memory`，继承链解析单点，非法值装载期拒绝；既有 `memory.window` 语义不变。
- 交付物：层单点、读取、原子写、HISTORY 追加与轮转、敏感过滤、配置与继承链解析、spec。
- 依赖：无前置。
- 验收：契约 §6 的 E1；E16 的过滤函数断言；E18 的配置装载对照。

### M11.3-WP2 启动注入：turn_system_prompt 前置 SOUL/MEMORY/USER、独立预算与截断（1.5–2.5 pd，#957）

- 目标：主 turn 的 system 消息最前带 SOUL、MEMORY、USER 三层；fork 快照与本体同一组装。
- 范围：三层组装纯函数（定界小标题、缺失层不出现、各层独立 token 预算、超限保头部并标注截断、
  预算 0 不设限）；`turn_system_prompt` 最前接入，其后顺序不变；`SnapshotBuilder.build` 的
  `system_prompt` 段共用同一组装函数；开关 `inject.enabled`；每 turn 读一次文件，注入文本不写
  transcript、不进日志。
- 交付物：组装函数、注入接线、fork 快照共用、开关、spec。
- 依赖：M11.3-WP1。
- 验收：契约 §6 的 E2、E3、E4、E5、E6、E7。

### M11.3-WP3 HISTORY 追加与每日笔记入 FTS5：turn 收尾追加、落盘即索引与归属过滤（1.5–2.5 pd，#958）

- 目标：HISTORY.md 随每个 turn 追加；每日笔记落盘即可被全文检索，且只对所属 Agent 可见。
- 范围：turn 收尾异步追加一行（失败只记日志、超行数上限丢最旧、`fork_child` 不记）；每日笔记以
  `kind=note`、`key=<agent_id>:<date>` 入 FTS5，复用 `Store#index_memory`，新增按 key 删除接口；
  启动回填（memo 标记可重入）与运行期目录 watch 同步；`memory.search` 增 `kind` 过滤，
  `kind=note` 按调用方 agent 归属过滤。
- 交付物：HISTORY 追加、笔记索引与回填、目录 watch 同步、`memory.search` 过滤与归属、spec。
- 依赖：M11.3-WP1。
- 验收：契约 §6 的 E8、E9、E10。

### M11.3-WP4 巩固 fiber：双触发、agent 绑定 provider、原子整写与失败语义（2.5–4 pd，#959）

- 目标：后台巩固按阈值或闲置触发，用该 Agent 绑定的 provider 把近期会话消化进 MEMORY.md 与 USER.md；
  失败不动旧文件。
- 范围：`MemoryConsolidator` 独立 supervisor 子树（start/stop、周期扫描、reload 复用实例）；按 Agent
  的 memo 游标（首次取当前最大 id、不回填历史）；输入为非 archived、非 `fork_child` 会话中游标之后
  的 user / agent 行，超上限截尾保最近；阈值与闲置双触发、同 Agent 至多一个在途；`Pool#for_agent`
  取绑定 provider；原子整写、写回前比对文件指纹、USER 产出过敏感过滤；失败保留旧文件、游标不推进、
  账本记失败、同一批消息不自动重试；账本 `memory.consolidated` / `memory.consolidation_failed`。
- 交付物：巩固子树、双触发、agent 绑定 provider、原子整写与手改保护、USER 过滤、失败语义、账本、spec。
- 依赖：M11.3-WP1。
- 验收：契约 §6 的 E11、E12、E13、E14、E15、E16。

### M11.3-WP5 管理面 memory.* 命令：list/read/write/status 的 IPC 与 HTTP 同形（1.5–2.5 pd，#960）

- 目标：管理面能看、能读、能改、能查状态：五个记忆文件对人可读、可手改、可 git 管理。
- 范围：服务层单点，IPC 与 HTTP `/api/v1/memory.*` 同形；`memory.list` / `read` / `write` / `status`；
  `memory.write` 只接受 memory / user / note（SOUL 与 HISTORY 拒写），写 USER 过敏感过滤，写每日笔记后
  即索引，可选 `expected_sha256` 冲突回 409；写命令走 M9.1 写命令管线，账本 `memory.written` 不含正文。
- 交付物：四命令的服务层、IPC 与 HTTP 接线、写保护、账本、spec。
- 依赖：M11.3-WP3、M11.3-WP4。
- 验收：契约 §6 的 E17。

### M11.3-WP6 契约与文档回写：spec 03/06/09/11/13、示例与迁移说明（1–1.5 pd，#961）

- 目标：契约条款落进 spec 与示例；`memory_window` 与 `memory.window` 的同名不同义在文档里说清。
- 范围：`spec/06` §6.2 五层落地口径；`spec/09` §9.2 四命令与 `memory.search` 过滤；
  `spec/03` 配置树与 `spec/11` §11.3 配置链与热更新；`spec/13` 模块布局；
  `examples/config.example.yaml` 补 `memory.*`；契约实现偏差回写；CHANGELOG。
- 交付物：五份 spec 回写、示例、契约修订记录、CHANGELOG。
- 依赖：M11.3-WP2、M11.3-WP5。
- 验收：`check_docs` FAIL=0；verify docs 与 anchors 通过。

### M11.3-WP7 独立验收：E1–E18 验收口径与 v0.9.0 门禁增补（1.5–2.5 pd，#962）

- 目标：对 M11.3 全链做独立验收，证据并入 `m11-gate.md`。
- 范围：隔离实例复跑 E1–E18（双 agent 的注入与归属、阈值与闲置双触发、失败注入、手改保护、
  IPC 与 HTTP 同形）；对照组回归；标准四条与三平台 CI；`check_docs` FAIL=0；
  回写 `spec/14-roadmap.md` 与 `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m11-gate.md` 的 M11.3 段、未验证项清单、发布检查清单。
- 依赖：M11.3-WP6。
- 验收：契约 §6 每条有证据或明确标注「未验证」；「巩固覆盖人手改」「模型侧命中其他 Agent 的笔记」
  「关闭注入后 system 消息仍有变化」「巩固失败后旧 MEMORY.md 被改写」任一复现判 No-Go。

## 4. DAG 与开工三闸

```text
#956（WP1）→ #957（WP2）；#956（WP1）→ #958（WP3）；#956（WP1）→ #959（WP4）
{#958, #959} → #960（WP5）；{#957, #960} → #961（WP6）→ #962（WP7，v0.9.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 七包均挂期子卡 #955，#955 挂 Proposal #949；父卡只聚合，不能替代依赖边。
- 无指向前期或其他期的跨期边。#159 未排期，本期只对齐口径；#950 已于同日排入 M11.5，其 WP1 / WP4 以本子期 #958 / #960 为前置；#951 已于同日排入 M11.6，其 WP2 以本子期 #957 为前置（后指向前，不构成回依赖）。
- WP1–WP4 同改 `src/agents/`，WP3 与 WP4 同改 `src/platform/cli/` 与 `src/platform/store/`，
  scope 重叠，按依赖串行认领。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 七包验收逐项进入 `m11-gate.md` 的 M11.3 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「巩固覆盖人手改」「模型侧命中其他 Agent 的笔记」「关闭注入后 system 消息仍有变化」
  「巩固失败后旧 MEMORY.md 被改写」复现判 No-Go。
- v0.9.0 使用 manual minor；M11 清零（含 M11.3 七包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **注入是行为变更**：存量 agent 的人格文案首次进入 prompt，回复风格可能变化；关闭开关即逐字节回到此前。
- **巩固覆盖人手改**：靠写回前的文件指纹比对守住；管理面写命令靠 `expected_sha256` 守住。
- **笔记越权**：每日笔记入全局 `search` 虚表后靠 key 前缀的归属过滤守住；既有 `memory.save`
  全局条目的归属不在本期；#950 的检索权限模型只裁决 transcript 检索并把该项列为非目标，如需收口另案提案。
- **与 #950 / #951 的衔接**：本期复用 `Store#index_memory` 与 `IdleSealer` 的估算口径，不新增第二套；
  两者排期后若改这些接口，须同步契约 §4.4；#950（M11.5）只给 `index_memory` 的删除加 `kind` 限定、不改签名；
  #951（M11.6）把估算抽成 `TokenEstimate`，`IdleSealer#estimate_tokens` 保留为委托入口、签名不变。两者均已同步。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
