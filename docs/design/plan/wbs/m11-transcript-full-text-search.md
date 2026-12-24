# development-plan M11.5 · transcript 全文检索：会话消息自动入 FTS5 与存量回填（9.5–15 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M11 全渠道外部对话](m11-external-conversations.md) ｜ [M11.3 Agent 记忆分层](m11-agent-memory-layers.md)
> ｜ [M11.4 回执通道](m11-workflow-report-channel.md) ｜ [M11.6 动态压缩](m11-compaction-token-trigger.md) ｜ [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[transcript-full-text-search.md](../../proposals/transcript-full-text-search.md)；
> Proposal [#950](https://github.com/ShiningRay/sebas/issues/950) 已 accepted-design 并排入 M11。
> 期子卡 #970。
> 实现进度（2026-12-24）：WP1 #971（PR #1202）、WP2 #972（PR #1207）、WP3 #973（PR #1208）、
> WP4 #974（PR #1209）、WP5 #975（PR #1211）已合入；WP6 #976（PR #1223）完成隔离实例 E1–E16、
> 故障注入、性能基线与对照组验收（证据见 [m11-gate.md](../../review/m11-gate.md) M11.5 段）；
> 六包合计 9.5–15 pd 不变。

## 1. 范围与裁决

M11.5 补齐 spec §6.2 声明而未实现的一半：会话消息自动进 `search` 虚表，存量启动后后台回填，模型可在当前
会话内按关键词搜回原文，管理面可全局检索。写入索引与检索权限收敛同子期落地——会话行与 `memory.search`
共用一张表，不收敛即任何 agent 可全局搜到所有会话原文。
Maintainer 2026-12-20 在研判评论勾选 Q1–Q4 并指令「通过 #950 并排 M11」。

- 索引范围（Q1=A）：只收 user 与模型回复行，工具回包不进索引。模型回复在 transcripts 里的 role 是 `agent`，
  闭集为 `{user, agent}`（契约 §4.1）。
- 检索权限（Q2=A）：模型侧新增 `session.search`，范围固定为当前会话；全局检索只给管理面 `sessions.search`；
  `memory.search` 命中不到会话行（契约 §4.4）。
- 回填节流（Q3=A）：启动后后台 fiber 分批回填，memo 断点续跑，每批条数与持连接时长有上限（契约 §4.3）。
- 归档与分身（Q4=A）：归档会话与 `fork_child` 都入索引，结果标注会话状态（契约 §4.1、§4.4）。

因代码事实修正三处表述（勾选项的结论不变，契约 §8）：`assistant` 在库里写作 `agent`；`unicode61` 分词下
中文词零命中，入库做单字预切分、查询转短语（契约 §4.2）；`sessions.gc` 会删除已归档会话的 transcripts 行，
索引在同一事务内清理（契约 §4.5）。

非目标：`memory.save` 全局条目的归属、既有 memory / note 行的中文检索、已 GC 归档会话与导出文件的检索、
语义 / 向量检索、OR 与通配语法、按 role 过滤、reception 与 fork 默认档的工具面扩张、sebas-web 界面、
索引器配置开关。

边界：

- 中文规范化、批大小 / 周期 / 让出 / 退避常量、`substr` 范围过滤加真值校验、`memory.save` 拒收 `session`、
  `index_memory` 删除加 kind 限定、`sessions.search` 的形状、GC 同事务清索引，均由 Scribe 按研判展开
  （契约 §8），属落地细化而非新增裁决。如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- append 关键路径零改动：索引由后台游标追平写入，不加 FTS 写、回调与锁。
- 现有 M11-WP1–WP7（#923）、M11.2 六包（#161）、M11.3 七包（#949）与 M11.4 五包（#948）名称、卡不动，
  M11 标题不改。M11.5 的 Automation order 取 `[11, 5, n]`，排在 `[11, 0, n]`、`[11, 2, n]`、`[11, 3, n]` 与
  `[11, 4, n]` 之后；不改变当前 active 主线。
- M11.5 六包因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #958（M11.3-WP3 HISTORY 追加与每日笔记入 FTS5） | M11.5-WP1 开工前 | 原生 `blocked_by`；同改 `Store#search_memory` 与 `memory.search`，先落 kind 过滤与笔记归属过滤，本子期在其上加会话行排除 |
| #960（M11.3-WP5 管理面 memory.* 命令） | M11.5-WP4 开工前 | 原生 `blocked_by`；同改 `src/admin/service/commands.cr` 与 HTTP 路由表 |
| 迁移 v20 来源回填（#924，2026-12-19 合入 `bfb5f8b`） | 已交付 | memo 标记可重入的回填先例；复用其形态并改到启动后分批，不建边 |
| `IdleSealer`（#540）与 #554 核验 m2 | 已交付 | supervisor 子树与热更新复用实例的先例，不建边 |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| 外部依赖 | 无 | 验收用隔离实例、临时目录与脚本化写入；分词与性能的本机基线见契约 §10 |

#958 与 #960 尚未开工。M11.3 若调整拆包，M11.5 的两条跨期边与 WP1 / WP4 的接入点随之更新。

## 3. 工作包

### M11.5-WP1 检索原语：CJK 规范化、范围检索与真值校验、search_memory 缺省排除与事务化批量索引写（1.5–2.5 pd，#971）

- 目标：会话行的读写有唯一的存储层入口；在第一条会话行入表之前，`memory.search` 已命中不到会话行。
- 范围：`SearchText`（`src/platform/store/search_text.cr`）——入库规范化与查询规范化两个纯函数，CJK 判定按
  Unicode 区块，查询输出全为带引号短语（不透传 FTS5 语法）；Store 增会话检索方法——`kind='session'` 加
  `substr(key, 1, ?) = ?` 范围过滤，取数后按 `transcripts` 真值校验 `session_key` / `agent_id`，不符即丢弃并
  告警；`search_memory` 缺省排除 `kind='session'`；`index_memory` 的按 key 删除加 `kind` 限定；事务化批量写
  `index_transcripts`（一批索引行与游标同事务提交，只 INSERT 不逐行 DELETE）；索引格式版本常量。
- 交付物：规范化、范围检索与真值校验、收敛、批量写、spec。
- 依赖：#958（M11.3-WP3）。
- 验收：契约 §6 的 E6（规范化与命中语义）、E8（`search_memory` 收敛）、E11（真值校验）；
  对照组：`kind=memory` 条目的 `memory.search` 结果与引入前一致。

### M11.5-WP2 索引器：游标驱动后台子树、分批与让出、退避、gateway 装配与 GC 同事务清索引（2–3 pd，#972）

- 目标：存量与增量都由同一条后台路径追平；append 关键路径零改动；启动不被回填拖慢，turn 不被批事务阻塞。
- 范围：`TranscriptIndexer`（`src/sessions/search/transcript_indexer.cr`）——独立 supervisor 子树，自带
  start/stop，memo `transcript_search_cursor` 记格式版本与游标；周期比较 `MAX(transcripts.id)` 与游标，分批
  追平；单批至多 500 行、事务预算 50 ms，批间让出至少 20 ms 且不持连接；单批失败整批回滚、游标不动，连续
  失败 3 次后退避至最长 60 s；格式版本不等时清空 `kind='session'` 行后从 0 重建；`drain` 同步追平入口。
  gateway 在 `wire_*` 模块装配，run 启动、shutdown 停止、reload 复用实例。`Lifecycle::Store#gc_archived`
  在删除 transcripts 行的同一事务内删除该会话的索引行。
- 交付物：索引器、游标与重建、装配与生命周期、GC 清理、spec。
- 依赖：M11.5-WP1。
- 验收：契约 §6 的 E1–E5、E12、E14。

### M11.5-WP3 模型侧 session.search 与权限收敛：会话内检索工具、scope_denied、保留 kind 与工具面不变项（1.5–2.5 pd，#973）

- 目标：模型能检索当前会话的历史原文，且只能检索当前会话；既有工具面按契约保持不变。
- 范围：只读工具 `session.search`（`query` 不超过 200 字符，`limit` 默认 10 上限 20），范围固定为
  `ToolContext#session_key`，模型传 `session_key` 且与上下文不符即 `scope_denied`；输出每行
  `#<cursor> <created_at> [role] <来源标记>: <摘录>`，来源标记复用 `Agents::TranscriptMessages`，摘录为
  首个命中短语周围 300 字符窗口；`default_registry` 注册并经 `Registry#describe` 进入工具清单；
  `memory.search` 拒收 `kind=session`、`memory.save` 拒收保留 kind `session`；reception `READ_ONLY_TOOLS`、
  fork `DEFAULT_READ_ONLY` 与 workflow `KNOWN_TOOLS` 不改，并以 spec 锁定。
- 交付物：工具、保留 kind 校验、不变项 spec。
- 依赖：M11.5-WP1。
- 验收：契约 §6 的 E7、E8（`memory.save` / `memory.search` 侧）、E9、E13。

### M11.5-WP4 管理面 sessions.search：IPC 与 HTTP 同形、会话状态标注、摘录与参数校验（1.5–2.5 pd，#974）

- 目标：管理面可在全局、单会话或单 agent 范围内检索会话原文，结果带会话状态；非法输入显式报错。
- 范围：命令 `sessions.search`——入参 `query`、`session_key`、`agent_id`、`limit`（1–100，默认 20）、
  `offset`（不小于 0）；出参 `query` / `scope` / `indexed_through` / `truncated` / `matches[]`，每项含
  `cursor`、`session_key`、`agent_id`、`session_kind`、`session_status`、`role`、`created_at`、`source`、
  `excerpt`，无 `sessions` 行时状态为 `null`；`Commands` 分派表与 HTTP 路由表（`GET /api/v1/sessions.search`）
  各一条，须 token、不进匿名白名单；非法参数 `error_response`，handler 以返回值表达失败；不落账本、不触发
  hook。sebas-web 独立仓本期不改。
- 交付物：命令、IPC 与 HTTP 接线、参数校验、spec。
- 依赖：M11.5-WP1；#960（M11.3-WP5）。
- 验收：契约 §6 的 E10；HTTP 无 token 被拒。

### M11.5-WP5 契约与文档回写：spec 06 / 09 / 13、CHANGELOG（1–1.5 pd，#975）

- 目标：会话全文检索落进 spec；实现偏差回写契约；M11.3 契约的衔接句与现状一致。
- 范围：`spec/06-session-memory.md` §6.2 展开 FTS5 说明（会话行范围、键、规范化、可见性延迟），§6.1.1
  取回工具段补 `session.search`；`spec/09-admin-protocol.md` §9.2 会话行与「会话查询」补 `sessions.search`；
  `spec/13-module-layout.md` 落位；`agent-memory-layers.md` §4.4 的衔接句补 M11.5 的接口变化；
  契约实现偏差回写；`docs/design/README.md` 状态；CHANGELOG 条目（含「默认工具面新增只读工具」的提示）。
- 交付物：spec 回写、衔接句、CHANGELOG。
- 依赖：M11.5-WP2、M11.5-WP3、M11.5-WP4。
- 验收：契约 §6 的 E16；`check_docs` FAIL=0；verify docs 与 anchors 通过。

### M11.5-WP6 独立验收：E1–E16 验收口径、故障注入、性能基线与 v0.9.0 门禁增补（2–3 pd，#976）

- 目标：对 M11.5 全链做独立验收，证据并入 `m11-gate.md`。
- 范围：隔离实例按契约 §6 复跑 E1–E16（临时目录、脚本化写入、`TranscriptIndexer#drain`）；故障注入（回填
  中途强杀、批内失败、连续失败退避、GC 事务回滚、伪造索引行）；性能基线（十万行回填的单批持连接时长、
  常见词全局检索与会话范围检索的 p95，记录实测值并定达标口径）；对照组回归（`session.read` / `session.topics` /
  `session.topic_read`、`memory.search`、`sessions.list` / `sessions.read`、归档与 GC）；标准四条与三平台 CI；
  `check_docs` FAIL=0；回写 `spec/14-roadmap.md` 与 `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m11-gate.md` 的 M11.5 段、性能基线、未验证项清单、发布检查清单。
- 依赖：M11.5-WP5。
- 验收：契约 §6 每条有证据或明确标注「未验证」；任一「模型侧命中当前会话以外的行」「`memory.search`
  命中会话行」「回填阻塞启动或 turn 写入」「重启后索引行重复或遗漏」「GC 后索引残留」复现判 No-Go。
- 实现记录（2026-12-24，#976 / PR #1223）：新增 `spec/support/m11_5_acceptance_support.cr`、
  `spec/acceptance/m11_5_transcript_search_e2e_acceptance_spec.cr`（13 例）、
  `spec/acceptance/m11_5_transcript_search_fault_acceptance_spec.cr`（4 例）与
  `spec/acceptance/m11_5_transcript_search_perf_acceptance_spec.cr`（1 例性能基线）；
  E1–E16、故障注入、对照组、五条 No-Go 红线与性能实测见 `m11-gate.md` M11.5 段。

## 4. DAG 与开工三闸

```text
#971（WP1）→ #972（WP2）；#971 → #973（WP3）；#971 → #974（WP4）
{#972, #973, #974} → #975（WP5）→ #976（WP6，v0.9.0 发版）
跨期边：#958（M11.3-WP3）→ #971（WP1）；#960（M11.3-WP5）→ #974（WP4）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 六包均挂期子卡 #970，期子卡挂 Proposal #950；父卡只聚合，不能替代依赖边。
- 跨期边指向同 milestone 的先行子期，方向后指向前，不构成回依赖；#958 未清零前 WP1（及其后继）不可认领，
  #960 未清零前 WP4 不可认领。
- WP1 与 WP2 同改 `src/platform/store/`，WP2 与 WP4 经 `src/platform/cli/` 与 `src/admin/` 各自独立；
  scope 重叠的包按依赖串行认领。#876（M10.2-WP2）已于 2026-12-20 合入（#977），不再构成 scope 重叠。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 六包验收逐项进入 `m11-gate.md` 的 M11.5 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「模型侧命中当前会话以外的行」「`memory.search` 命中会话行」「回填阻塞启动或 turn 写入」
  「重启后索引行重复或遗漏」「GC 后索引残留」复现判 No-Go。
- 中文命中、回填与查询延迟只按实测记录说话；未实测项进入 §15 风险与 release notes。
- v0.9.0 使用 manual minor；M11 清零（含 M11.5 六包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **索引体量**：单字预切分约为原文索引的 2.3 倍（本机十万行 64 MB），百万行约 0.6 GB，与 transcripts 同库。
- **范围过滤在 MATCH 之后**：会话范围检索耗时与命中总数成正比，最坏情况本机十万行 137 ms；范围标签并入
  MATCH 的预筛留作后续增量。
- **单连接争用**：批事务持连接过久会阻塞 turn 写入；50 ms 预算与批间让出靠 spec 锁定。
- **默认工具面变化**：存量 agent 的工具清单多一项 `session.search`；reception 与 fork 默认档以 spec 锁定不变。
- **与 M11.3 同改检索层与管理面**：以 #958、#960 两条跨期边串行，不并行改同一批文件。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
