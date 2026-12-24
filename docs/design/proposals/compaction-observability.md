# compaction 可观测性：成功封口日志与 sessions.list 封口计数

> 状态：**accepted**（2026-12-23 定稿）；实现进度以 M12.8 期子卡为准。
> Tracking：[Proposal #1081](https://github.com/ShiningRay/sebas/issues/1081)。
> 期子卡：[#1159](https://github.com/ShiningRay/sebas/issues/1159)；工作包 #1160–#1162。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1081#issuecomment-7997439595)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1081#issuecomment-7911053051)｜
> [事实校正](https://github.com/ShiningRay/sebas/issues/1081#issuecomment-7911673643)。
> 关联：[会话与记忆](../spec/06-session-memory.md)、[管理协议](../spec/09-admin-protocol.md)、
> [compaction 触发契约](compaction-token-trigger.md)、[run 终态封口](compaction-run-terminal-seal.md)。
> WBS：[m12-compaction-observability.md](../plan/wbs/m12-compaction-observability.md)。
> 修订记录：2026-12-23 初稿，按 Maintainer 勾选 Q1–Q3 定稿并排入 M12.8。

## 1. 背景与事实边界

2026-12-23 在 `origin/main` 复核，提案与研判的事实前提成立：

- `src/sessions/compaction/idle_sealer.cr` 日志点只有启动、扫描崩溃、`last_active_at` 解析失败、
  单会话封口失败四处；`scan_once` 累加 `sealed` 后返回，调用循环丢弃返回值，`seal` 的
  `committed` 成功分支零日志。
- `src/sessions/compaction/llm_compactor.cr` 只有输入截断 info；摘要成功返回时不打 model、
  输入规模或 `summary_tokens`。
- `src/sessions/lifecycle/lifecycle.cr` 的 `seal_segment` 成功分支无日志；归档路径
  `seal_open_segment_on_archive` 直调 `@store.seal_topic_segment`，绕过 `Lifecycle#seal_segment`。
- `/new` 手动封口已有独立成功日志（`src/platform/cli/gateway_commands.cr` 的
  `new command sealed segment ...`，带 event/session，不带 `summary_tokens` / `anchor`）；
  提案原写的「/new 同样无成功日志」不成立（研判事实校正）。
- `src/admin/service/sessions.cr` 的 `entry_json` 只有 session_key/agent_id/kind/status/
  last_active_at/archived_path/fork_id，不含 sealed 段计数与最近封口时间。
- 数据面就绪：`session_topic_segments` 已有 `status`（open|sealed）与 `sealed_at`；
  索引有 `(session_key, seq)` 与 `(session_key, last_transcript_id)`；`MAX(sealed_at)` 无覆盖索引。
  `SessionQueryRow` 有多条构造路径（含隐式 active 行），新增列须各路径补齐。

## 2. 目标与非目标

目标：

- 每次成功封口在日志留一条 info：session_key、segment_id/seq、anchor、summary_tokens（有值才带）、
  sealed_at、source（idle|new|archive）、event_id（有则带）；三处调用方（idle / /new / 归档）自动覆盖。
- `/new` 只留一条统一成功日志（合并现有独立行，回执不变）。
- `LLMCompactor` 摘要成功打 info（model、input_entries、input_chars、summary_tokens）。
- `IdleSealer` 每轮扫描结束打 debug（`scanned=N sealed=M`）。
- `sessions.list` 每会话附带 `sealed_segment_count` 与 `last_sealed_at`（无 sealed 段 0 / null）。

非目标：

- metrics / 事件总线 / hook 子系统；新增覆盖索引（先观察大库聚合耗时）；#1080 web 会话历史段视图；
  修改封口语义或压缩算法；日志写入正文、摘要全文或凭据。

## 3. 裁决记录

Maintainer 指令「通过 #1081，排 M12」；研判评论 Q1–Q3 取 Maintainer 勾选项（全 A）：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | `sessions.list` 两字段并进本卡 | 本卡加 `sealed_segment_count` + `last_sealed_at`；#1080 只管 web 展示 |
| Q2=A | 扫描汇总行 debug | IdleSealer 每轮 `scanned=N sealed=M` 用 debug（30s 一轮 info 会刷屏） |
| Q3=A | 埋点下沉 Store 成功分支 | `Store#seal_topic_segment` 成功分支统一打 info，idle / /new / 归档三处自动覆盖 |

对研判事实校正（`/new` 已有独立成功日志）的落实采用**合并口径**：统一日志带 `source`（idle|new|archive）
与可选 `event_id`，删除 `gateway_commands` 现有 `/new` 独立 info 行，`/new` 只留一条统一成功日志；
回执文本不变。该落实不改变 Q1–Q3。

## 4. 统一封口日志（WP1）

### 4.1 埋点位置与字段

`Store#seal_topic_segment` 成功分支（事务提交成功、返回非 nil）打一条 info，字段闭集：

```text
session_key=<五段会话键> segment_id=<segment_id> seq=<seq> anchor=<last_transcript_id>
summary_tokens=<有值才带> sealed_at=<RFC3339> source=<idle|new|archive> [event=<event_id>]
```

- `source` 由调用方经 `seal_topic_segment` 可选参数传入：idle 路径 `idle`，`/new` 路径 `new` 并带
  `event_id`，归档路径 `archive`；未传默认 `unknown`。
- 失败/回滚路径不出现成功日志；不写正文、摘要全文、凭据或环境变量值。

### 4.2 三调用方与 /new 去重

- idle：`IdleSealer#seal` 经 `Lifecycle#seal_segment` 调 `seal_topic_segment`，传 `source=idle`。
- `/new`：`gateway_commands` 经 `Lifecycle#seal_segment` 调 `seal_topic_segment`，传
  `source=new` + `event_id`；删除现有 `new command sealed segment ...` 独立 info 行，回执不变。
- 归档：`seal_open_segment_on_archive` 直调 `seal_topic_segment` 时传 `source=archive`；
  归档路径不改走 `Lifecycle#seal_segment`（Q3=A 下沉 Store 即覆盖）。

### 4.3 失败语义与脱敏

封口失败、锚点越界、压缩失败不误报成功日志；既有 warn/error 保留。日志只含标识、计数、token 数、
时间与 model 名，不含正文/摘要全文/凭据。

## 5. Compactor 与扫描日志（WP1）

- `LLMCompactor` 摘要成功返回后打 info：`model`、`input_entries`、`input_chars`、`summary_tokens`；
  保留现有截断 info；失败不打成功日志。
- `IdleSealer` 每轮 `scan_once` 结束打 debug：`scanned=N sealed=M`（Q2=A，每轮打）；
  `scanned` = 通过 archived/kind/enabled 过滤后参与扫描的会话数，`sealed` = 本轮成功封口数；
  启动/崩溃/解析失败/单会话失败既有日志保留。

## 6. sessions.list 字段与查询（WP2）

- `SessionQueryRow` 新增 `sealed_segment_count : Int64 = 0`、`last_sealed_at : String? = nil`；
  `session_query_store` 所有构造路径（含隐式 active 行）补齐默认值，不丢列。
- 聚合子查询按 `session_key` 从 `session_topic_segments` 取：
  `SUM(CASE WHEN status='sealed' THEN 1 ELSE 0 END)` 与
  `MAX(CASE WHEN status='sealed' THEN sealed_at END)`；无 sealed 段为 0 / null。
- `entry_json` 输出 `sealed_segment_count`（整数）与 `last_sealed_at`（字符串或 null）；
  区分「没有」与「未暴露」；IPC 与 HTTP 共享服务同形，不新增命令；`fork_id` 等既有字段不变。
- 不实现 `sessions.read` 读段表，不新增 web 段视图（#1080）。

## 7. 索引与性能观察（WP2/WP3）

- 复用既有 `idx_session_topic_segments_session_seq` 的 `session_key` 前缀；首版**不新增**
  `MAX(sealed_at)` 覆盖索引，大库聚合耗时在 WP3 观察并记录，是否加索引列为后续。
- 观察口径：带多会话/多段数据的本地库记录 `sessions.list` 查询耗时与执行计划，未实测须明确记录。

## 8. 契约回写与文档（WP3）

实现期回写：`docs/design/spec/06-session-memory.md`（封口日志与可观测性）、
`09-admin-protocol.md`（`sessions.list` 两字段）、`13` 目录/存储口径、`CHANGELOG.md`；
证据与未实测项写入 `docs/design/review/m12-gate.md` 的 M12.8 段。引用用 §锚或路径，不用行号。

## 9. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | `Store#seal_topic_segment` 成功分支 info 含 session_key、segment_id/seq、anchor、summary_tokens（有值）、sealed_at、source、event_id（有值）；失败不误报 |
| E2 | idle / /new / 归档三路径各恰好一条统一成功日志且字段同口径；`/new` 旧独立 info 行已删除、回执不变 |
| E3 | `LLMCompactor` 摘要成功 info 含 model、input_entries、input_chars、summary_tokens；截断日志保留；失败不打成功日志 |
| E4 | `IdleSealer` 每轮 scan debug 含 `scanned=N sealed=M`；既有启动/崩溃/跳过日志保留 |
| E5 | `sessions.list` 每会话含 `sealed_segment_count` 与 `last_sealed_at`；无 sealed 段 0 / null；有 sealed 段计数与 MAX(sealed_at) 正确 |
| E6 | `SessionQueryRow` 所有构造路径（含隐式 active 行）补齐两列；IPC 与 HTTP 同形；`fork_id` 等既有字段不回归 |
| E7 | 日志不含正文、摘要全文、凭据或环境变量值；只含标识、计数、token 数、时间、model 名 |
| E8 | 聚合复用既有 `session_key` 索引前缀；大库耗时观察记录（或未实测说明）；未新增覆盖索引 |
| E9 | 文档回写 spec 06/09/13 与 CHANGELOG；docs-check / verify docs / verify anchors 通过；证据与未验证项入 m12-gate M12.8 段；WP3 未过不得打 v0.10.0 tag |

## 10. 工作包切片（M12.8）

| WP | 工作包 issue | 估时 | 契约 | 主要验收 |
|---|---|---|---|---|
| WP1 | #1160 统一封口日志与 compactor/扫描日志 | 0.5–1 pd | §4–§5 | E1–E4 |
| WP2 | #1161 sessions.list 两字段与聚合查询 | 0.5–1 pd | §6–§7 | E5、E6、E8 |
| WP3 | #1162 验收、文档回写与 m12-gate 增补 | 0.5–1 pd | §8–§9 | E7、E9，复核 E1–E6、E8 |

三包串行（WP1 → WP2 → WP3），合计 1.5–3 pd；WP1 另被 #1213（M11.7-WP2 任务包）原生阻塞：同改
`src/sessions/compaction/` 与 `src/platform/cli/`，先 M11.7 后 M12.8。期子卡 #1159 只聚合不代替依赖边。

## 11. 风险与未验证

- **未起 gateway 实测**：提案与研判只做只读源码核验；日志实际输出与 `sessions.list` 新字段需 WP3 起
  gateway/捕获日志验证，未实测项单列。
- **大库聚合代价**：`MAX(sealed_at)` 无覆盖索引，列表路径在大数据量下耗时未实测；先观察，后续再评估索引。
- **/new 日志合并回归**：删除旧独立行后须确认命令回执与审计上下文（event_id/session）仍可在统一日志中
  追溯，且不出现第二条成功日志。
- **#1213 协同**：M11.7-WP2 任务包尚未实现，WP1 以其为原生前置；合并后以两契约回写后的字段为准。
- **#1080 消费面**：web 段视图为另一提案，两卡暴露面协调只作背景，不建依赖边。
