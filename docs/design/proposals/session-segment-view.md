# web 会话历史段视图（主仓侧）：sessions.segments、segment_seq 与归档段格式

> 状态：**accepted**（2026-12-23 定稿）；实现进度以 M12.10 期子卡为准。
> Tracking：[Proposal #1080](https://github.com/ShiningRay/sebas/issues/1080)。
> 期子卡：[#1167](https://github.com/ShiningRay/sebas/issues/1167)；工作包 #1168–#1170。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1080#issuecomment-7997960636)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1080#issuecomment-7911091941)｜
> [归档事实补充](https://github.com/ShiningRay/sebas/issues/1080#issuecomment-7911200298)。
> 关联：[管理协议](../spec/09-admin-protocol.md)、[会话与记忆](../spec/06-session-memory.md)、
> [compaction 可观测性](compaction-observability.md)（#1081）、[run 终态封口](compaction-run-terminal-seal.md)（#985）。
> WBS：[m12-session-segment-view.md](../plan/wbs/m12-session-segment-view.md)。
> 修订记录：2026-12-23 初稿，按 Maintainer 逐项确认的 Q1–Q6 定稿并排入 M12.10。

## 1. 背景与事实边界

2026-12-23 在 `origin/main` 复核，提案与研判的事实前提成立：

- `sessions.read` 只按 cursor 从 `transcripts` 拉原始行，返回 `{cursor, created_at, role, content, source?}`，
  不读 `session_topic_segments`；归档回放 `read_archive` 走 `SessionArchive.replay` 整份重放，
  也不含段信息。
- 取数原语已在库：`Store#sealed_topic_segments(key, limit)`（按 seq 倒序）、`Store#topic_segment(key, seq)`、
  `Store#open_topic_segment(key)`；段范围夹取逻辑在 `topic_tools.cr` 的 `page_result`。
- 段模型边界：`kind='fork_child'` 不建段；归档时 open 段按转写尾封口且不留 open 段；
  `sealed_topic_segments` 只回 sealed，open 段另取。
- 前端不在本仓：web 前端已迁出为独立仓库 `ShiningRay/sebas-web`，main 上无 `web/` 目录。
- 权限现状：2026-12-16 收紧后 HTTP 侧唯一匿名命令是 `sessions.list`；`sessions.read` 已要求 token，
  新增命令 fail-closed 默认要 token。
- 命令注册表是 67 条硬基线（`spec/admin/commands_manifest_spec.cr` 断言 REGISTRY 与 route_table
  各 67 条及 method+path 快照）；新增命令为第 68 条，须同期更新基线。
- 归档格式现状：GC 导出是裸 JSON 数组（每项仅 `created_at/role/content[/source]`，无 transcript id）；
  `SessionArchive.replay` 严格只接受顶层数组，格式一变即 `ArchiveUnavailable`。归档后
  `session_topic_segments` 行仍留在 SQLite（无删除点），缺的是归档文件内的 id 映射。

## 2. 目标与非目标

目标：

- 主仓交付 web 段视图所需管理面：新增 `sessions.segments`（sealed 段数组 + open 段标记，默认要 token），
  `sessions.read` 增加可选 `segment_seq` 按段范围夹取 transcripts（raw 路径行为不变）。
- 段取数原语抽共用函数：模型工具继续限当前会话（`scope_denied`），管理面命令独立做权限判定。
- `SessionArchive` 导出补段行并版本化（v2 信封），`replay` 兼容旧裸数组（v1），归档回放优先段视图。
- 同步 67→68 条命令 manifest 基线与路由快照；sebas-web 前端改动在独立仓单独立卡/PR 留证。

非目标：

- sebas-web 前端代码进主仓 scope；新增事件类型（首版前端收到新 transcript 推送时顺带刷新段列表）。
- 改变 raw `sessions.read` 既有行为或 `after_cursor` 语义；重定义段模型或压缩算法。
- 修改 `sessions.list` 既有字段语义（#1081 Q1=A 已允许新增压缩痕迹两字段）。
- 从 SQLite 删除归档段行；跨仓实施（Q5=A 前端在 sebas-web 仓）。

## 3. 裁决记录

Maintainer 指令「通过 #1080，排 M12」；研判 Q1–Q6 经 Maintainer 逐项确认：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | 新增命令 + 段范围参数 | 新增 `sessions.segments`（第 68 条）+ `sessions.read` 可选 `segment_seq`（raw 路径行为不变） |
| Q2=A | 归档补段行进本卡 | `SessionArchive` 格式版本化 v2 信封，replay 兼容旧数组，回放优先段视图 |
| Q3=A | 默认要 token | `sessions.segments` 与收紧后的 `sessions.read` 同口径；不加入匿名白名单 |
| Q4=B | 与 #951/#985 并行 | 互不阻塞；M12.10 排在 M12.9 之后 |
| Q5=A | 前端在 sebas-web 仓 | 本仓只出管理命令与归档段格式；前端在独立仓单独立卡/PR 留证 |
| Q6=A | 允许匿名 sessions.list 新字段 | 与 #1081 Q1=A 一致，计数/时间戳属粗粒度元数据 |

## 4. 管理面段取数（WP1）

### 4.1 sessions.segments 命令

- 第 68 条管理命令，IPC/HTTP 共享服务同形；默认要求 token（Q3=A），未认证拒绝。
- 入参：`session_key`（必填）、`limit`（可选正整数，封顶与默认值按现有分页口径）。
- 响应：`sealed` 段数组（按 `seq` 倒序），每项字段闭集：`segment_id`、`seq`、`topic_title`、
  `summary_text`、`summary_tokens`、`has_open_items`、`created_at`、`sealed_at`、
  `first_transcript_id`、`last_transcript_id`、`transcript_count`（`max(0, last - first + 1)`）；
  以及 `open` 段标记 `{seq, first_transcript_id}` 或 `null`（`open_topic_segment` 另取）。
- 退化路径：`fork_child` 不建段返回空段数组与 `open: null`；已归档会话只剩 sealed 段（无 open）；
  会话不存在/无段返回空数组而非错误。

### 4.2 sessions.read 的 segment_seq 夹取与优先级

- 新增可选入参 `segment_seq`：按该段 `[first_transcript_id, last_transcript_id]` 范围夹取 transcripts，
  复用 `page_result` 的 floor/ceiling 逻辑。
- 不传 `segment_seq` 时 raw 路径行为逐字节不变。
- 同时传 `after_cursor` 与 `segment_seq`：先按段范围夹取，再应用 `after_cursor`（段内续页）；
  cursor 仍为 `transcripts.id`，`next_cursor` 落在段范围内；无更多行时 `next_cursor` 为 null。
- `segment_seq` 不存在或越界返回结构化错误（不静默退化为 raw）。

### 4.3 共用取数函数与工具边界

从 `topic_tools.cr` 抽段列表/段读取共用函数供模型工具与管理面复用；模型工具继续限当前会话并保留
`scope_denied`；管理面命令独立做 token 权限判定，不复用 Tool 执行管线。

### 4.4 命令注册表基线

`REGISTRY` 与 `route_table` 由 67 条增至 68 条，更新 `spec/admin/commands_manifest_spec.cr` 计数与
method+path 快照；不得遗漏 HTTP 路由。

## 5. 归档导出与回放（WP2）

### 5.1 SessionArchive v2 信封

GC 归档导出改为单文件 JSON 对象（`schema_version: 2`）：`session_key`、`transcripts`（沿用现有
条目字段）、`segments`（`segment_id`、`seq`、`status`、`first_transcript_id`、
`last_transcript_id`、`summary_text`、`summary_tokens`、`topic_title`、`has_open_items`、
`model`、`created_at`、`sealed_at`）。归档时刻 open 段已按转写尾封口，v2 不留 open 段。

### 5.2 replay 兼容与退化

- `SessionArchive.replay` / `read_archive`：旧裸数组（v1）按原行为整份 transcripts 重放；
  v2 优先按段视图回放（段摘要 + 段范围原文）；非法格式/缺必填仍 `ArchiveUnavailable`。
- 归档只剩 sealed 段时无 open 段标记且不报错；v1 归档无段行时退化整份回放并显式标记无段信息。
- 段行保留在 SQLite 与归档文件内；本期不删除既有数据。

## 6. 跨仓协同（WP3）

- sebas-web 前端（`SessionsPage` 段卡片/展开按段拉取/收到新 transcript 推送时刷新段列表）在独立仓
  单独立卡/PR 留证并回链主仓卡；主仓 Automation scope 不写该仓路径；浏览器/真机未测项单列。
- 前端可直接消费 #1081 在 `sessions.list` 暴露的 `sealed_segment_count` / `last_sealed_at`（Q6=A）。

## 7. 契约回写与文档（WP3）

实现期回写：`docs/design/spec/09-admin-protocol.md`（`sessions.segments` 与 `sessions.read`
`segment_seq`、token 口径）、`06-session-memory.md`（段视图与归档段格式）、`13` 目录/归档格式、
`CHANGELOG.md`；证据与未实测项写入 `docs/design/review/m12-gate.md` 的 M12.10 段。
引用用 §锚或路径，不用行号。

## 8. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | `sessions.segments` 为第 68 条命令，IPC/HTTP 同形；默认要求 token，未认证拒绝，不加入匿名白名单 |
| E2 | `sessions.segments` 响应含 sealed 段字段闭集（含 `transcript_count`、按 seq 倒序）与 open 段标记/null；`fork_child`、归档只剩 sealed 段、无段会话退化路径正确 |
| E3 | `sessions.read` 可选 `segment_seq` 按段范围夹取；同时传 `after_cursor` 时先段夹取再游标（段内续页、next_cursor 落段内）；非法 segment_seq 结构化错误；raw 路径不变 |
| E4 | 取数函数共用、模型工具仍限当前会话（`scope_denied`）；67→68 manifest 基线与 route_table 快照同步 |
| E5 | `SessionArchive` v2 信封导出含完整段行（字段闭集），GC 归档写入；v1 旧裸数组归档仍可整份回放 |
| E6 | v2 回放优先段视图（摘要 + 段范围原文可定位）；非法归档仍 `ArchiveUnavailable`；无 open 段/无段信息退化显式标记 |
| E7 | 归档段行与 SQLite 数据不被误删；既有归档导出/回放 v1 对照组不回归 |
| E8 | sebas-web 前端改动在独立仓 PR 留证并回链，主仓 scope 不含该仓路径；浏览器/真机未测项单列；前端可消费 #1081 两字段 |
| E9 | 文档回写 spec 06/09/13 与 CHANGELOG；docs-check / verify docs / verify anchors 通过；证据与未验证项入 m12-gate M12.10 段；WP3 未过不得打 v0.10.0 tag |

## 9. 工作包切片（M12.10）

| WP | 工作包 issue | 估时 | 契约 | 主要验收 |
|---|---|---|---|---|
| WP1 | #1168 管理面段取数：sessions.segments 与 segment_seq | 1.5–2.5 pd | §4 | E1–E4 |
| WP2 | #1169 归档导出段行与回放：v2 信封与兼容 | 1.5–2.5 pd | §5 | E5–E7 |
| WP3 | #1170 权限/游标/兼容验收与跨仓回链 | 1–1.5 pd | §6–§8 | E8–E9，复核 E1–E7 |

三包串行（WP1 → WP2 → WP3），合计 4–6.5 pd；WP1 另被 #1161（M12.8-WP2 sessions.list 两字段）原生
阻塞：同改 `src/admin/service/sessions.cr` 与查询行，先 M12.8 后 M12.10。期子卡 #1167 只聚合不代替依赖边。

## 10. 风险与未验证

- **跨仓前端未实测**：sebas-web 的 `SessionsPage` 段卡片/展开/刷新在独立仓实现，主仓 CI 不覆盖；
  WP3 以独立 PR 回链，浏览器与真机未测项单列。
- **归档格式兼容**：v2 信封与 v1 裸数组并存，旧归档回放与 `ArchiveUnavailable` 判定须以夹具覆盖；
  归档后段行仍留 SQLite 的假设需在实现中确认无删除点。
- **段与游标语义**：`segment_seq` 与 `after_cursor` 组合的段内续页边界（空段、无新行）需正反例。
- **#1161 协同**：M12.8-WP2 尚未实现，WP1 以其为原生前置；同改 sessions 服务与查询行时避免冲突。
- **段产生频率**：Q4=B 与 #951/#985 并行不阻塞；动态压缩与 run 终态封口落地后段数量放大，性能未实测。
- **权限**：`sessions.segments` 含摘要聚合信息密度，默认要 token；不加入匿名白名单（Q3=A）。
