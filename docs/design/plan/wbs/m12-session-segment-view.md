# development-plan M12.10 · web 会话历史段视图（主仓侧）：sessions.segments、segment_seq 与归档段格式（4–6.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 主期](m12-mcp-client-wiring.md) ｜ [compaction 可观测性](m12-compaction-observability.md)
> 契约：[session-segment-view.md](../../proposals/session-segment-view.md)；
> Proposal [#1080](https://github.com/ShiningRay/sebas/issues/1080) 已 accepted-design 并排入 M12.10。
> 期子卡：[#1167](https://github.com/ShiningRay/sebas/issues/1167)；工作包 #1168–#1170。

## 1. 范围与裁决

M12 子期 M12.10，Automation order `[12, 10, n]`，排在 M12.9 之后；三个实现包串行，合计 4–6.5 pd；
期子卡不计实现包数或 pd。不改变当前 active 主线，v0.10.0 发版须等 M12 清零。

- Q1=A：新增 `sessions.segments`（第 68 条命令）+ `sessions.read` 可选 `segment_seq`（raw 路径不变）。
- Q2=A：归档导出补段行进本卡（`SessionArchive` v2 信封，replay 兼容旧数组，回放优先段视图）。
- Q3=A：`sessions.segments` 默认要 token，与收紧后的 `sessions.read` 同口径。
- Q4=B：与 #951/#985 并行、互不阻塞。
- Q5=A：前端在 `ShiningRay/sebas-web` 仓单独立卡/提案，本仓只出管理命令与归档段格式。
- Q6=A：允许匿名 `sessions.list` 新增压缩痕迹字段（与 #1081 Q1=A 一致）。

非目标：新增事件类型、改变 raw `sessions.read` 行为或 `after_cursor` 语义、重定义段模型或压缩算法、
修改 `sessions.list` 既有字段语义、前端代码进主仓 scope、跨仓实施（Q5=A）。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| 段取数原语与 `page_result` 夹取 | 已交付 | `sealed_topic_segments` / `topic_segment` / `open_topic_segment`；不建边 |
| 命令注册表 67 条基线 | 已交付 | 新增第 68 条须同步 manifest 与 route_table 快照；不建边 |
| #1161（M12.8-WP2 sessions.list 两字段） | WP1 开工前 | 同改 `src/admin/service/sessions.cr` 与查询行，先 M12.8 后 M12.10；原生 blocked_by |
| #951 / #985 | 排期协同 | Q4=B 并行、互不阻塞；不建边 |
| `ShiningRay/sebas-web` 前端卡/PR | WP3 验收前 | 独立仓留证并回链；主仓 scope 不含该仓路径 |

## 3. 工作包

### M12.10-WP1 管理面段取数：sessions.segments 命令、sessions.read segment_seq 夹取与 68 条 manifest 基线（1.5–2.5 pd，#1168）

- 目标：新增 `sessions.segments`（sealed 段 + open 段标记，默认要 token），`sessions.read` 加可选
  `segment_seq` 夹取，抽共用取数函数，同步 68 条命令基线。
- 范围：`sessions.segments` 命令与 handler（IPC/HTTP 同形、token 要求）；段响应字段闭集与
  `transcript_count`/open 段标记/退化路径；`sessions.read` `segment_seq` 夹取与 `after_cursor`
  优先级、段内续页、非法参数错误；`topic_tools` 共用取数函数抽取与模型工具 `scope_denied` 边界；
  `commands_manifest_spec` 67→68 基线与路由快照。
- 交付物：命令与 handler、segment_seq 夹取、共用函数、manifest 基线、正反例 spec、文档回写。
- 依赖：无本期前置；跨子期前置 #1161（M12.8-WP2 sessions.list 两字段）。
- 验收：契约 §8 的 E1–E4；raw 路径与模型工具对照组不回归。
- Automation scope：`src/admin/service/`、`src/platform/store/`、`src/tools/`、`spec/admin/`、
  `spec/platform/`、`spec/tools/`、`docs/`。

### M12.10-WP2 归档导出段行与回放：SessionArchive v2 信封、replay 兼容旧数组与归档段视图（1.5–2.5 pd，#1169）

- 目标：GC 归档导出补段行并版本化（v2 信封），replay 兼容旧裸数组（v1），归档回放优先段视图。
- 范围：`SessionArchive` v2 信封（schema_version=2、transcripts、segments 字段闭集）；GC 归档导出写入
  段行；`SessionArchive.replay` / `read_archive` v1/v2 判定与兼容；v2 段视图回放；非法格式
  `ArchiveUnavailable`；只剩 sealed 段/无段信息退化。
- 交付物：v2 导出与 replay 兼容、归档段视图回放、v1/v2 夹具与兼容 spec、文档回写。
- 依赖：M12.10-WP1（#1168）。
- 验收：契约 §8 的 E5–E7；v1 对照组不回归。
- Automation scope：`src/sessions/`、`src/admin/ipc/`、`spec/sessions/`、`spec/admin/`、`docs/`。

### M12.10-WP3 权限/游标/兼容验收、跨仓 sebas-web 回链与 m12-gate 增补（1–1.5 pd，#1170）

- 目标：完成权限、游标、归档兼容验收与跨仓回链，证据归 `docs/design/review/m12-gate.md` M12.10 段。
- 范围：权限未认证拒绝、段夹取与游标优先级、raw 路径与模型工具对照组、v1/v2 归档夹具、manifest 68 条
  基线；sebas-web 独立 PR 回链与未实测项；spec 06/09/13 与 CHANGELOG 回写。
- 交付物：验收 spec、正反例 JSON、v1/v2 夹具回放、sebas-web PR 回链、m12-gate M12.10 段与文档回写。
- 依赖：M12.10-WP2（#1169）。
- 验收：契约 §8 的 E8–E9 并复核 E1–E7；WP3 未过不得打 v0.10.0 tag。
- Automation scope：`spec/admin/`、`spec/sessions/`、`docs/`。

## 4. DAG 与开工三闸

```text
#1168（WP1）→ #1169（WP2）→ #1170（WP3，M12.10 收口）
#1161（M12.8-WP2）→ #1168（同改 src/admin/service/sessions.cr 与查询行，先 M12.8 后 M12.10）
```

- 三条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写 depends_on/kind。
- 四卡挂同一 M12.10 期子卡 #1167，期子卡挂 Proposal #1080；父卡只聚合，不能替代依赖边。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过。
- WP3 把 E1–E9 逐项映射到证据并进入 `docs/design/review/m12-gate.md` 的 M12.10 段；允许明确「未实测」，
  不许编证据；WP3 未过不得打 v0.10.0 tag。
- 任一「sessions.segments 匿名可读」「segment_seq 破坏 raw 路径」「v1 旧归档不可回放」「v2 段视图丢段」
  「manifest 基线未同步」复现即 No-Go。

## 6. 风险

- **跨仓前端未实测**：sebas-web 独立仓实现，主仓 CI 不覆盖；WP3 以 PR 回链与未测项单列。
- **归档格式兼容**：v1/v2 并存须夹具覆盖；段行保留 SQLite 的假设需确认无删除点。
- **段与游标语义**：`segment_seq` 与 `after_cursor` 组合的段内续页边界需正反例。
- **#1161 协同**：M12.8-WP2 未落地时 WP1 不得开工。
- **性能**：#951/#985 落地后段数量放大，列表/夹取性能未实测。

## 7. WP1 实施与验收记录（#1168）

- 实现：`src/platform/store/topic_segment_view.cr` 抽出段列表/定位/段范围夹取/条目数共用原语，
  模型工具 `src/tools/topic_tools.cr` 改调共用原语并保持 `scope_denied`；`src/admin/service/sessions.cr`
  新增 `sessions.segments`（sealed 段 seq 倒序 + open 标记，GET、默认 token、limit 1..1000 缺省 20）
  与 `sessions.read` 可选 `segment_seq`（先段夹取再 `after_cursor`，非法/不存在 400 `invalid_request`，
  raw 路径与归档回放行为不变）；`command_handlers/sessions.cr` GET handler + `command_executors.cr` 接线。
- 基线：`spec/admin/commands_manifest_spec.cr` 83→84 条（新增 `sessions.segments` GET
  `/api/v1/sessions.segments`，route_table 双向完备；issue 旧口径 67→68 以 main 实际 83→84 为准）。
- 验收：`spec/admin/m12_10_segments_admin_spec.cr`（4 例：E1 注册/认证/双传输与参数校验、E2 字段闭集/
  排序/open 标记与 fork_child/归档/空段/无段退化、E3 夹取/游标优先级/raw 不变/错误、E3 双传输与归档）
  与 `spec/tools/m12_10_topic_segment_view_spec.cr`（2 例：共用原语边界、模型工具 scope_denied）覆盖 E1–E4；
  文档回写 spec 09/13 与本 WBS。
- 门禁：新增/相关定向 24 examples 0 failures；既有回归 92 examples 0 failures；format-check 通过；
  ameba 1150 inspected 0 failures；check_docs 237 文件 FAIL 0 WARN 66；verify docs/anchors ok=true；
  release build exit 0（338.1s，28,152,727 字节，`sebas 0.8.0 (ca3e4a91b54b)`）；全量 `crystal spec`
  3861 examples / 0 failures / 0 errors / 10 pending（7:53）；CI 见 PR checks。
- 协同：Maintainer 批准 `spec/acceptance/` 补入 scope 后仅同步
  `spec/acceptance/m12_3_email_fault_acceptance_spec.cr:303` 的 83→84；`IPC::CAPABILITIES` 按 Coordinator 决定不改。
- 未验证/非目标：归档段格式与回放（WP2 #1169）、sebas-web 前端（独立仓/WP3）、生产库大规模段性能未实测。

## 8. WP2 实施与验收记录（#1169）

- 实现：`src/sessions/lifecycle/lifecycle.cr` GC 归档导出改为 v2 信封（`schema_version=2`、`session_key`、
  `transcripts` 保留旧字段并附 `id` 归档内映射、`segments` 按 seq 升序的 12 字段闭集；归档时刻 open 已封口不留 open）；
  `src/admin/ipc/session_archive.cr` 新增 v1/v2 解析、`ArchiveDocument`/`ArchiveSegmentView` 与
  `read_archive`/`replay_segments`/`replay_segment`；`session_query.cr` 的 `SessionArchive.replay` 兼容 v1/v2
  并保持 entries 形状；非法/缺必填 `ArchiveUnavailable`；v1/空 segments 显式 `no_segment_info` 标记；归档段行保留 SQLite 不删除。
- 验收：新增 `spec/sessions/lifecycle/archive_v2_spec.cr`（E5–E7：v2 信封/段字段闭集/open 封口、段摘要与原文范围定位、
  SQLite 段行保留、replay 兼容）与 `spec/admin/session_archive_v2_spec.cr`（4 例：v2 优先段视图与 id 定位、
  缺 id 退化、v1/空段无段信息标记、非法信封全部 `ArchiveUnavailable`）；既有 archive/sessions/admin 回归通过。
- 偏差/未验证：v2 `transcripts` 在旧字段外附 `id` 作为归档内 id 映射（契约 §1 指明旧格式缺 id 映射；§5.1
  「沿用现有条目字段」保留旧字段不变）；`src/admin/service/sessions.cr` 不在 scope，归档 `sessions.read`
  `segment_seq` 仍沿 WP1 拒绝口径，段视图由 `SessionArchive.read_archive`/`replay_segments` 提供；
  WP3 验收/门禁与 m12-gate 段后续补齐。

## 9. WP3 实施与验收记录（#1170）

- 范围：仅 `spec/admin/`、`spec/sessions/`、`docs/` 与 `CHANGELOG.md`；未改 `src/`、`spec/tools/`、
  `spec/platform/`、`spec/acceptance/` 或 proposals；产品实现由 WP1 #1168 / WP2 #1169 承担。
- 新增验收 spec：`spec/admin/m12_10_wp3_acceptance_spec.cr`（E1 权限/双传输/84 条基线与路由快照、E2 段字段/
  排序/open/退化、E3 夹取/游标/段内续页/raw 不回归/错误矩阵、E4 模型工具 scope_denied/topic_not_found、
  E6/E7 归档 raw 回放与 segment_seq 拒绝、E8 数据面两字段与 E9 证据完整性；含四条 No-Go 负例对照）与
  `spec/sessions/lifecycle/m12_10_archive_acceptance_spec.cr`（E5–E7 真实 GC v2 导出/段视图回放、v1 裸数组
  兼容、sealed-only 无 open、间隔 id 段视图不丢段、空 segments 无段信息标记、非法/缺必填/未知版本矩阵）。
- 文档：`06`/`09`/`13` 复核当前实现与 84 条实际基线并回写；`docs/design/review/m12-gate.md` §14 M12.10
  证据/No-Go 矩阵/未实测清单；`CHANGELOG.md` `[Unreleased]` 含 PR 条目（正文 parenthetical）。
- 跨仓：`ShiningRay/sebas-web` 的 `SessionsPage` 段卡片/展开按段拉取/收到新 transcript 推送刷新段列表
  **未实测/未留证**（核查当前无对应 PR/issue；需独立仓开卡留证并回链 `#1080`/`#1170`）；主仓无 `web/` 目录。
- 偏差/待确认：issue 文本 manifest「68 条基线」为旧口径，当前实际 84 条（`commands_manifest_spec` 与
  `m12_3_email_fault_acceptance_spec` 同步）；E8 主仓数据面已验、跨仓前端展示未验；独立 Verifier 终验、
  Maintainer Go/No-Go 与 v0.10.0 tag 待做。
- 门禁与 CI：见 `docs/design/review/m12-gate.md` §14.6 与 PR 正文（定向/全量/format/ameba/check_docs/
  verify docs/anchors/release/CI/verify merge --pre 实测记录）。
