# development-plan M13.4 · 原生文件工具：file.list / file.read / file.search / file.edit（8–12 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M13 主期](m13-self-update.md) ｜ [M13.1](m13-context-inspector.md) ｜ [M13.2](m13-workflow-agent-turn.md) ｜ [M13.3](m13-thinking-config.md)
> 契约：[file-tools.md](../../proposals/file-tools.md)；Proposal [#1288](https://github.com/ShiningRay/sebas/issues/1288) accepted-design；
> 期子卡：[#1290](https://github.com/ShiningRay/sebas/issues/1290)；工作包 #1291–#1294。

## 1. 范围与裁决

M13 子期 M13.4，Automation order `[13, 4, n]`，排在 M13 主期 `[13, 0, n]` 与 M13.1–M13.3 之后；
四个实现工作包合计 8–12 pd（WP1 → WP2 → WP3 → WP4）；期子卡 #1290（`kind:tracking`）不计实现包数或 pd。
不改变当前 active 主线（仍为 M11），M13 标题与 `order: 13` / `track: main` 不变；v0.11.0 发版须等 M13 清零并过 m13-gate。

- Q1：顶层新增 `files`（`enabled: false`、`workspace_root: "."`）；启用后四个文件工具与 `file.write` 共用该根，
  未启用时 `file.write` 保持原 `Dir.current` 行为。上限为常量，不配置化。
- Q2：四工具仅在 `files.enabled=true` 且 `tools.allow` 放行后可见；不加入前台 `READ_ONLY_TOOLS` 或 fork 默认只读集。
- Q3：读工具 `Safe` / `Low` / `ReadOnly`；`file.edit` `Effectful` / `Medium` / `FileWrite`，L1 不走 L3，
  记录 pre/post digest 并支持 fork/join 冲突检测。
- Q4：共享 `WorkspacePath` 处理语法/解析/真实路径 containment、末级 symlink 与 Windows reparse、§10.3 protected paths；
  同批修 `file.write` 的字符串前缀与末级链接缺口。
- Q5：`file.search` 首版字面量、字面匹配、硬上限，无 `.gitignore`、无后台索引；跳过 `.git/` 与二进制。
- Q6：`file.edit` 支持可选 `expected_digest` 乐观并发校验，不设 workspace 级写锁。
- Q7：首版仅 UTF-8 文本；行窗口与精确字符串替换保留 CRLF、无尾换行；不做删除/重命名/二进制。

非目标：统一 diff / 多文件批量修改、`.gitignore`、正则搜索、索引、文件监听，Web/TUI 与新增管理面命令。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #1281（M13.3-WP1） | WP1 开工前 | 同改 `src/platform/config/`（schema/loader）；原生 `blocked_by` |
| #1272（M13.1-WP3） | WP1 开工前 | 同改 `src/platform/config/`；原生 `blocked_by` |
| #1141（M13-WP1） | WP1 开工前 | 同改 config schema（update 配置）；原生 `blocked_by` |
| #1154（M12.7-WP1） | WP1 开工前 | 同改 config schema（context 配置）；原生 `blocked_by` |
| #1165（M12.9-WP2） | WP4 开工前 | 同改 `src/tools/` 的工具面接线；原生 `blocked_by` |
| #1145（M13-WP5） | WP4 开工前 | 同改 `docs/design/review/m13-gate.md`；原生 `blocked_by` |
| #1278（M13.2-WP5） | WP4 开工前 | 同改 `m13-gate.md` 与 `docs/design/spec/14-roadmap.md`；原生 `blocked_by` |
| #1291 → #1292 → #1293 | 按 DAG | 本子期前序 WP，原生 `blocked_by` 见 §4 |

以上全部为文件冲突前置，不是语义前置；全部写 GitHub 原生 `blocked_by` 并回读，正文「依赖」只是人读镜像。
`Automation.external` 为空。外部实测见 [risks.md](../risks.md) E.1-40，不写 `Automation.external`。

## 3. 工作包

### M13.4-WP1 files 配置与共享路径策略（2–3 pd，#1291）

- 目标：新增 `FilesConfig` 与共享 `WorkspacePath`/protected paths；让 `file.write` 与后续文件工具同一根、同一策略，
  修复 `starts_with?` 兄弟目录前缀、末级 symlink 与 protected paths 缺口。
- 范围：`src/platform/config/schema.cr`（顶层 `files`、`FilesConfig` 两字段）、`src/platform/config/loader.cr`
  （`validate_files`，enabled 时 root 非空/无 NUL/展开后是既有目录，失败保旧）、新 `src/tools/files/path_policy.cr`
  （语法/解析/realpath containment、最深已存在祖先、Windows reparse fail-closed、protected paths 常数）、
  `src/tools/file_write.cr`（迁移共享策略，保留接口与成功输出）、对应 config/path/file_write spec。
- 交付物：配置与校验、共享路径策略、`file.write` 迁移、边界矩阵测试、契约 §4–§5 落地段注记。
- 依赖：跨期文件冲突前置 #1281、#1272、#1141、#1154（均原生 `blocked_by`，`order [13, 4, 1]`）。
- 验收：契约 §9 E3、E8–E10；路径逃逸全部拒绝且不触碰 root 外文件；protected paths 在 `file.write` 同样硬拒；
  `files.enabled=false` 的 `file.write` 缺省行为回归。
- Automation scope：`src/platform/config/`、`src/tools/file_write.cr`、`src/tools/files/`、
  `spec/platform/config/`、`spec/tools/`、`docs/`。

### M13.4-WP2 只读文件工具 file.list / file.read / file.search（2–3 pd，#1292）

- 目标：实现三个只读工具，复用 WP1 路径策略；输出有界、排序确定、错误码稳定；本包不注册工具面。
- 范围：新 `src/tools/files/list_tool.cr`、`read_tool.cr`、`search_tool.cr`（可共享 text 行窗口 helper）；
  `file.list` 的 `path`/`recursive`/`glob`/`max_entries`，`file.read` 的 `start_line`/`line_count`/行窗口与
  SHA-256，`file.search` 的 `query`/`glob`/`max_results`、跳过 `.git/`、1 MiB 单文件与 64 KiB 输出上限；
  spec 新增 `spec/tools/files_list_tool_spec.cr`、`files_read_tool_spec.cr`、`files_search_tool_spec.cr`。
- 交付物：三工具及 spec、契约 §6 落地段注记、WP4 注册所需构造入口。
- 依赖：M13.4-WP1（#1291），`order [13, 4, 2]`。
- 验收：契约 §9 E4–E7；排序、行号窗口、CRLF/无尾换行、二进制/UTF-8 错误、上限截断、跳过规则逐项有证据。
- Automation scope：`src/tools/files/`、`spec/tools/`、`docs/`。

### M13.4-WP3 file.edit 精确替换与 FileWrite 台账（2–3 pd，#1293）

- 目标：实现 `file.edit` 精确字符串替换、可选 `expected_digest`、原子写与 FileWrite 台账；不注册工具面。
- 范围：新 `src/tools/files/edit_tool.cr`：参数闭集 `path`/`old_string`/`new_string`/`replace_all?`/`expected_digest?`；
  0/多匹配、`replace_all`、空 old、1 MiB 上限、合法 UTF-8；同目录 temp+rename、权限位保留、pre/post SHA-256；
  `self_records_effects? = true`、`EffectsLedger.record("file.edit", ...)`、`ToolResult.success(digest:)`；
  `io_error` / OutcomeUnknown 与 Permanent 分类；spec `spec/tools/files_edit_tool_spec.cr`。
- 交付物：`file.edit`、spec、契约 §7 落地段注记、WP4 注册所需构造入口。
- 依赖：M13.4-WP2（#1292），`order [13, 4, 3]`。
- 验收：契约 §9 E11–E14；单/多/零匹配、`expected_digest` 命中/失配、CRLF/无尾换行、权限位、ledger 与 fork 冲突检测。
- Automation scope：`src/tools/files/`、`spec/tools/`、`docs/`。

### M13.4-WP4 工具面装配、边界验收与文档回写（2–3 pd，#1294）

- 目标：把四个工具接入 `Tools::Face`，落实 `files.enabled` 与 `tools.allow` 双门、`tools.list` 差集与热更新；
  完成 E1–E16 独立验收、文档与 `m13-gate.md` M13.4 段。
- 范围：`src/tools/face.cr` 的 `FILES_TOOLS`、装配、excluded 与 `file.write` 同根接线；`src/tools/view_projection.cr`
  如需同步；`spec/tools/face_spec.cr`、`view_projection_spec.cr`、新 `spec/tools/files_face_spec.cr` 与
  `spec/acceptance/m13_4_file_tools_acceptance_spec.cr`；`docs/design/spec/07-orchestration.md`、`10-security.md`、
  `11-hot-reload.md`、`13-module-layout.md`；`docs/design/review/m13-gate.md` M13.4 段；`CHANGELOG.md`。
- 交付物：装配与差集、e2e 边界测试、M13.4 gate 证据、文档回写、`CHANGELOG.md` 条目。
- 依赖：M13.4-WP3（#1293）及跨期文件冲突前置 #1165、#1145、#1278（均原生 `blocked_by`，`order [13, 4, 4]`）。
- 验收：契约 §9 E1–E2、E15–E16，并独立复核 E3–E14；前台只读与 fork 默认只读不变；`check_docs.rb` FAIL=0；
  标准四条、verify docs/anchors、两平台 CI 全过；WP4 未过不得打 v0.11.0 tag。
- Automation scope：`src/tools/face.cr`、`src/tools/files/`、`src/tools/view_projection.cr`、`spec/tools/`、
  `spec/acceptance/`、`docs/`、`CHANGELOG.md`。

## 4. DAG 与开工三闸

```text
#1291（WP1）→ #1292（WP2）→ #1293（WP3）→ #1294（WP4）
#1281 / #1272 / #1141 / #1154 ─→ #1291
#1165 / #1145 / #1278 ────────→ #1294
```

- 全部前置均为 GitHub 原生 `blocked_by`（经专用端点写入并回读）；正文「## 依赖」只作人读镜像。
- 期子卡 #1290 挂 Proposal #1288（sub-issue），四张 WP 挂 #1290（sub-issue）；#1288 不挂 WP 前置。
- 只有 active milestone（当前为 M11，之后依次 M12、M13）、前置完成证据、外部依赖三项均满足才可认领；
  本文件不指令 Implementer 开工，也不改变 active 主线。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑 `ruby tools/check_docs.rb` FAIL=0、
  verify docs 与 anchors；两平台 CI 全过（macOS 腿暂停期间口径）。
- 含 `src/` 改动的 WP PR 须同时改 `spec/` 与 `docs/`（各 WP scope 已预置对应契约文档路径，实现者只需回写本包落地段，
  不得靠虚假「无行为变更」豁免）。
- WP4 把 E1–E16 逐项映射到证据并写入 `docs/design/review/m13-gate.md` 的 M13.4 段；允许明确「未实测」，
  不许编证据；v0.11.0 发版仍须等 M13 全部子期清零。
- No-Go：`files.enabled=false` 仍能调用四工具；`tools.allow` 违背后仍出现；路径越界/末级 symlink/reparse 逃逸；
  protected paths 读写出内容；`file.edit` 失配仍写或留下部分结果；编辑不入 FileWrite 台账或 fork 冲突检测失效；
  前台/fork 默认只读被扩大；错误泄露文件正文；未过 WP4。

## 6. 风险

- **大仓库搜索**：`file.search` 首版递归扫描无索引，`node_modules` 等大目录只靠 1 MiB 单文件上限与 100 条/64 KiB 总上限；
  真实时延未测（E.1-40），WP4 须观察并如实记录。
- **Windows 路径**：`File.realpath` 不解析 junction；必须重用/对齐 `WinReparse` 属性位校验，NTFS 与 UNC 真机未测。
- **protected paths 误伤**：拒绝清单是粗筛；`.env.example`/`.env.sample`/`.env.template` 已豁免，其余命中不得绕过，
  如需调参必须更新契约与测试。
- **TOCTOU / 硬链接**：路径校验与应用级原子 rename 不能覆灭同用户竞态；`expected_digest` 仅防先读后写失配，无锁。
- **file.write 收紧**：安全修复可能让既有写路径从成功变拒绝；WP1 必须保留原成功输出并用 spec 锁定迁移影响。
