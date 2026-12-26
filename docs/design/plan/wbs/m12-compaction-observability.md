# development-plan M12.8 · compaction 可观测性：成功封口日志与 sessions.list 封口计数（1.5–3 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 主期](m12-mcp-client-wiring.md) ｜ [run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[compaction-observability.md](../../proposals/compaction-observability.md)；
> Proposal [#1081](https://github.com/ShiningRay/sebas/issues/1081) 已 accepted-design 并排入 M12.8。
> 期子卡：[#1159](https://github.com/ShiningRay/sebas/issues/1159)；工作包 #1160–#1162。
>
> 实现进度（2026-12-26）：WP1 #1160 已实现 Store 成功封口统一 info（可选 `source`/`event_id` 调用上下文）、
> idle/new/archive 三路接线与 `/new` 旧独立成功行去重、`LLMCompactor` 摘要成功 info、`IdleSealer` 每轮 scan
> debug `scanned=N sealed=M`、日志 spec 与最小文档回写；WP2 #1161 已实现 `sessions.list` 两字段聚合查询、
> 查询行与 `entry_json`、正反例 spec 与最小文档回写；WP3 #1162 已完成 Implementer 自动化验收（4 个验收
> spec 10 例、大库观察、文档回写与 m12-gate M12.8 段；独立 Verifier/Go-No-Go 待做）。

## 1. 范围与裁决

M12 子期 M12.8，Automation order `[12, 8, n]`，排在 M12.7 之后；三个实现包串行，合计 1.5–3 pd；
期子卡不计实现包数或 pd。不改变当前 active 主线，v0.10.0 发版须等 M12 清零。

- Q1=A：`sessions.list` 一并加 `sealed_segment_count` 与 `last_sealed_at`（#1080 只管 web 展示）。
- Q2=A：IdleSealer 每轮扫描汇总行用 debug（`scanned=N sealed=M`，每轮打）。
- Q3=A：成功封口 info 埋点下沉 `Store#seal_topic_segment` 成功分支，idle / /new / 归档三处自动覆盖。
- 事实校正落实：统一日志带 `source`（idle|new|archive）+ 可选 `event_id`，删除 `/new` 现有独立 info 行，
  `/new` 只留一条统一成功日志，回执不变。

非目标：metrics / 事件 / hook 子系统、`MAX(sealed_at)` 覆盖索引（先观察）、#1080 web 段视图、
修改封口语义或压缩算法、日志写入正文/摘要全文/凭据。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| `session_topic_segments` 的 `status`/`sealed_at` 与索引 | 已交付 | 聚合数据面就绪；不建边 |
| #1213（M11.7-WP2 任务包：run 起始登记与终态封口） | WP1 开工前 | 同改 `src/sessions/compaction/` 与 `src/platform/cli/`，先 M11.7 后 M12.8；原生 blocked_by |
| #1080 web 会话历史段视图 | 后续提案 | 只作消费面协调，不建边 |
| 真实 gateway 日志与 `sessions.list` 输出 | WP3 验收前 | 起 gateway/捕获日志验证，未实测项单列 |

## 3. 工作包

### M12.8-WP1 统一封口日志与 compactor/扫描日志：Store 成功分支、/new 合并、LLMCompactor 与 IdleSealer debug（0.5–1 pd，#1160）

- 目标：`Store#seal_topic_segment` 成功分支统一 info（idle / /new / 归档自动覆盖）；`/new` 合并为单条；
  `LLMCompactor` 摘要成功 info；`IdleSealer` 每轮 scan debug。
- 范围：成功分支日志字段闭集（session_key、segment_id/seq、anchor、summary_tokens、sealed_at、source、
  event_id）；`seal_topic_segment` 可选上下文参数；三调用方传 source/event_id；删除 `/new` 旧独立 info 行；
  LLMCompactor 成功日志；IdleSealer scan debug 与 scanned 计数。
- 交付物：Store 成功日志与上下文参数、调用方接线与 /new 去重、compactor 日志、scan debug、日志 spec 与文档回写。
- 依赖：无本期前置；跨子期前置 #1213（M11.7-WP2 任务包）。
- 验收：契约 §9 的 E1–E4；三路径各一条成功日志且失败不误报；既有日志不回归。
- Automation scope：`src/platform/store/`、`src/sessions/`、`src/platform/cli/`、`spec/platform/`、
  `spec/sessions/`、`docs/`。

### M12.8-WP2 sessions.list 两字段：sealed_segment_count 与 last_sealed_at 聚合查询、查询行与 entry_json（0.5–1 pd，#1161）

- 目标：`sessions.list` 每会话附带 `sealed_segment_count` 与 `last_sealed_at`，无 sealed 段 0 / null，
  IPC 与 HTTP 同形。
- 范围：`SessionQueryRow` 两列与所有构造路径补齐；聚合子查询（COUNT/MAX CASE WHEN status='sealed'）；
  `entry_json` 输出两字段；复用既有 `session_key` 索引前缀；不加覆盖索引；不新增命令。
- 交付物：查询行两列、聚合查询、`entry_json` 两字段、正反例 spec、文档回写。
- 依赖：M12.8-WP1（#1160）。
- 验收：契约 §9 的 E5、E6、E8；隐式 active 行与既有 `fork_id` 不回归；大库耗时观察记录。
- Automation scope：`src/platform/store/`、`src/admin/`、`spec/platform/`、`spec/admin/`、`docs/`。
- 实现记录（2026-12-26，#1161）：`SessionQueryRow` 增 `sealed_segment_count : Int64 = 0`、`last_sealed_at : String? = nil`；
  `session_query_store.cr` 主查询/单行/隐式 active 行经相关子查询按 `session_key` 聚合 `session_topic_segments`
  的 `status='sealed'` COUNT/MAX（`INDEXED BY idx_session_topic_segments_session_seq` 复用既有前缀；无 sealed 段
  0/null；未新增覆盖索引）；`Sessions.entry_json` 输出两字段（IPC/HTTP 同形、不新增命令，`fork_id`/`source`/
  `last_message` 不变）；补齐 store 与 admin 正反例 spec；文档最小回写 spec 06/09/13/14；大库聚合耗时未在
  真实大库/生产实测，本地 1000 会话 × 4 sealed + 1 open 观察见 PR。

### M12.8-WP3 日志与字段验收、文档回写与 m12-gate 增补（0.5–1 pd，#1162）

- 目标：完成日志与字段正反例验收、大库观察与文档回写，证据归 `docs/design/review/m12-gate.md` M12.8 段。
- 范围：三路径日志断言、`/new` 单条断言、compactor 成功/失败、scan debug、`sessions.list` 正反例与
  IPC/HTTP 同形、大库聚合耗时观察、未实测项；spec 06/09/13 与 CHANGELOG 回写。
- 交付物：验收 spec、观察记录、m12-gate M12.8 段证据与未验证清单、文档回写。
- 依赖：M12.8-WP2（#1161）。
- 验收：契约 §9 的 E7、E9 并复核 E1–E6、E8；WP3 未过不得打 v0.10.0 tag。
- Automation scope：`spec/platform/`、`spec/sessions/`、`spec/admin/`、`docs/`。
- 验收记录（2026-12-26，#1162）：新增 `spec/sessions/compaction/m12_8_compaction_observability_acceptance_spec.cr`、
  `spec/platform/cli/m12_8_new_command_log_acceptance_spec.cr`、
  `spec/platform/store/m12_8_session_query_acceptance_spec.cr`、
  `spec/admin/m12_8_sessions_fields_acceptance_spec.cr`（4 文件 10 examples）覆盖 E1–E9；与 WP1/WP2 既有 8 文件
  合并回归 86 examples 0 failures；大库观察、逐项证据、No-Go 复核与未验证项归 `docs/design/review/m12-gate.md`
  §12；文档回写 spec 06/09/13 与本记录、CHANGELOG；未改产品实现；独立 Verifier 终验与 v0.10.0 发版待做。

## 4. DAG 与开工三闸

```text
#1160（WP1）→ #1161（WP2）→ #1162（WP3，M12.8 收口）
#1213（M11.7-WP2 任务包）→ #1160（同改 src/sessions/compaction/ 与 src/platform/cli/，先 M11.7 后 M12.8）
```

- 三条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写 depends_on/kind。
- 四卡挂同一 M12.8 期子卡 #1159，期子卡挂 Proposal #1081；父卡只聚合，不能替代依赖边。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过。
- WP3 把 E1–E9 逐项映射到证据并进入 `docs/design/review/m12-gate.md` 的 M12.8 段；允许明确「未实测」，
  不许编证据；WP3 未过不得打 v0.10.0 tag。
- 任一「成功封口无日志」「三路径日志字段不一致」「/new 出现两条成功日志」「sessions.list 无 sealed 段
  不返回 0/null」「日志含正文/摘要全文/凭据」复现即 No-Go。

## 6. 风险

- **未起 gateway 实测**：只读源码结论需 WP3 实测日志输出与字段，未实测项单列。
- **大库聚合代价**：`MAX(sealed_at)` 无覆盖索引，先观察后评估。
- **/new 合并回归**：删除旧独立行后审计上下文需在统一日志可追溯且不双打。
- **#1213 协同**：M11.7-WP2 任务包未落地时 WP1 不得开工。
