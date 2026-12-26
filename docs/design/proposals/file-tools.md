# 原生文件工具：工作区受限的查找、读取与局部编辑

> 状态：**accepted**（2026-12-26 定稿）；实现进度以 M13.4 期子卡 [#1290](https://github.com/ShiningRay/sebas/issues/1290) 为准。
> Tracking：[Proposal #1288](https://github.com/ShiningRay/sebas/issues/1288)；期子卡 [#1290](https://github.com/ShiningRay/sebas/issues/1290)。
> 工作包：WP1 [#1291](https://github.com/ShiningRay/sebas/issues/1291)、WP2 [#1292](https://github.com/ShiningRay/sebas/issues/1292)、WP3 [#1293](https://github.com/ShiningRay/sebas/issues/1293)、WP4 [#1294](https://github.com/ShiningRay/sebas/issues/1294)。
> 裁决：[accepted-design 与 Q1–Q7](https://github.com/ShiningRay/sebas/issues/1288#issuecomment-8089964207)。
> WBS：[m13-file-tools.md](../plan/wbs/m13-file-tools.md)。
> 关联：[编排 spec](../spec/07-orchestration.md)、[安全模型](../spec/10-security.md)、[配置热更新](../spec/11-hot-reload.md)、
> [命令执行](command-execution.md)、[Agent 配置自省](agent-config-self-view.md)、[Skill 沉淀闭环](skill-sedimentation.md)。
> 修订记录：2026-12-26 初稿；Maintainer 指令「通过 1288，排 M13」，Q1–Q7 按提案与建议收敛。

## 1. 背景与事实边界

2026-12-26 在 `origin/main` `fbe66d51` 复核（未重跑产品 spec）：

- 默认工具面的文件工具只有 `file.write`（`src/tools/executor.cr` 的 `default_registry`、`src/tools/file_write.cr`）。
  它只能以完整 `content` 覆盖整文件，无列举、读取、搜索或局部编辑。
- `file.write` 以构造参数 `base_dir`（`default_registry` 取 `Dir.current`）为根：语法层拒 `..`/UNC/盘符，
  解析层 `File.expand_path`，父目录做 realpath 校验。包含关系用字符串 `starts_with?` 比较，不含路径分隔符边界；
  末级 symlink 未校验；§10.3 的 protected paths 未实现。
- `session.read` / `memory.search` / `skills.view` / `message.raw` 是各自领域的读取工具，不能读任意工作区文件。
- `command.exec` 默认关闭（`command.enabled=false`）；启用后仍需 allowed_commands 白名单与每次 L3 审批。
  MCP 文件系统 server 需额外进程与配置，其路径边界与副作用分类由外部实现决定，`*` 也不隐式放行 MCP。
- GitHub 检索与文档核对没有更早的同题 Proposal。#1131 是受控读写自身配置，#949 是记忆 Markdown，
  #441 是技能库文件，#1011 是邮件原件；均不提供通用工作区文件操作。

## 2. 目标与非目标

目标：

- 原生提供 `file.list` / `file.read` / `file.search` / `file.edit`，覆盖「按目录与模式查找 → 按行读 →
  按文本搜索 → 精确局部替换」闭环；不依赖 shell 或外部 grep。
- 所有路径限定在一个 workspace 根；越界、末级 symlink/reparse 逃逸与 protected paths 一律 fail-closed。
- 输出与扫描有界；错误码稳定；读工具声明只读；编辑工具复用 FileWrite 台账与 fork/join 冲突语义。
- `files.enabled` 默认关闭；启用后仍只按 `tools.allow` 放行，前台只读与 fork 默认只读档不变。

非目标：

- 删除、重命名、目录创建、chmod/chown、二进制/图片读写；统一 diff、批量多文件原子修改。
- 实现 `.gitignore` 语义、正则搜索、后台索引、文件监听；新增管理面命令或修改命令 manifest 基线。
- 改变 `command.exec`、`file.write` 的接口与成功输出语义；把新工具加入前台或 fork 默认只读集。

## 3. 裁决记录

Maintainer 2026-12-26 指令「通过 1288，排 M13」。裁决评论见文首；Q1–Q7 定稿口径：

| 编号 | 定稿口径 |
|---|---|
| Q1 workspace | 新增顶层 `files` 配置：`enabled: false`、`workspace_root: "."`；启用后新文件工具与 `file.write` 共用此根；`files` 未启用时 `file.write` 保持原 `Dir.current` 行为 |
| Q2 暴露 | 四工具仅 `files.enabled=true` 且 `tools.allow` 放行时可见；不加入 `Reception::READ_ONLY_TOOLS` 与 fork `DEFAULT_READ_ONLY` |
| Q3 审批 | `file.list`/`file.read`/`file.search` 为 Safe/Low/ReadOnly；`file.edit` 为 Effectful/Medium/FileWrite，与 `file.write` 同 L1，不走 L3 人工审批 |
| Q4 路径 | 共享路径策略统一 workspace 边界、末级 symlink/reparse 与 §10.3 protected paths 硬拒；同批修 `file.write` 同源缺口 |
| Q5 搜索 | 首版 `file.search` 字面量 + 条数/字节硬上限；不实现 `.gitignore` 语义或后台索引；跳过 `.git/` 与二进制 |
| Q6 并发 | `file.edit` 可选 `expected_digest` 乐观并发校验，不设 workspace 级写锁；沿用 EffectsLedger pre/post 摘要与 fork/join 冲突检测 |
| Q7 编码 | 首版仅 UTF-8 文本；行窗口与精确替换原样保留 CRLF 与无尾换行 |
| 排期 | 纳入 M13 · v0.11.0 子期 M13.4；Automation order `[13, 4, n]`，排在 M13 主期与 M13.1–M13.3 之后；active 主线不变 |

## 4. 配置与装配

顶层新增 `files` 配置块；`WorkspacePath` 以 `files.workspace_root` 为唯一根：

```yaml
files:
  enabled: false
  workspace_root: "."
```

- `src/platform/config/schema.cr`：顶层 `files : FilesConfig = FilesConfig.new`；`FilesConfig` 仅两字段：
  `enabled : Bool = false`、`workspace_root : String = "."`。上限是常量，不配置化。
- `src/platform/config/loader.cr` 新增 `validate_files`：`enabled=true` 时 `workspace_root` 非空、无 NUL，
  `File.expand_path` 后必须是已存在目录；非法配置拒绝并沿用先验后换、失败保旧。`enabled=false` 时只做类型校验。
- `src/tools/face.cr` 的 `Face.build_with_allow` 在统一 `restrict_to(allow)` 之前，按配置装配 `Tools::Files`；
  `enabled=false` 时四工具不注册，并在 `excluded` 给出 source=`base`（不新增 source 词）、reason=`not_assembled` 的差集条目。
- `file.write` 的根：`files.enabled=true` 时同取 `files.workspace_root`；`false` 时仍为 `Dir.current`。
  WP1 的安全修复（分量 containment、末级 symlink/reparse、protected paths）两种状态都生效；成功输出不变。
- 配置热更新沿用「新配置原子生效 → 下一 turn `Face.build_with_allow` 读取新快照」。进行中的 turn 不切根；
  无全局可变 root、无新单例缓存。默认 `tools.allow = ["*"]` 只在 `files.enabled=true` 后才暴露四工具。

## 5. 共享路径策略

`src/tools/files/path_policy.cr` 提供唯一 `WorkspacePath` 入口，四工具与 `file.write` 共用：

- root：`File.expand_path(files.workspace_root)` 后 `File.realpath`（必须为目录）；失败 fail-closed。
- 语法层：拒绝空、NUL、绝对路径、盘符、UNC、`~`、任何 `..` 路径分量；`/` 与 `\` 都按分隔符处理。
- 解析层：`File.expand_path(raw, root)` 后按路径分量判断 containment；不能只用字符串 `starts_with?`
  （`/ws` 与 `/ws2` 是不同目录）。存在路径对 realpath 后仍须在 root 内。
- 中间路径复用「最深已存在祖先 realpath + 尾部词法段回拼」；Windows 上 realpath 不解析 junction，
  再用 `WinReparse` 同款 `FILE_ATTRIBUTE_REPARSE_POINT` 属性位逐组件 fail-closed 拒绝。
- 读路径可解析 root 内的 symlink（真实路径仍在 root）；`file.edit` 的目标必须是当前用户的 regular file，
  末级 `lstat` 为 symlink/junction 即拒；写路径只用同目录临时文件 + rename，替换目录项。
- protected paths 按 root 内归一化相对路径的路径段匹配硬拒；四工具与 `file.write` 同用一份常量：
  目录 `.ssh`、`.aws`、`.gnupg`、`.kube`、`.docker`、`.config/gcloud`、`.config/gh`；文件 `.env`、`.env.*`
  （`.env.example`、`.env.sample`、`.env.template` 显式放行）、`.netrc`、`.git-credentials`、`.npmrc`、
  `.pypirc`、`id_rsa*`、`id_dsa*`、`id_ecdsa*`、`id_ed25519*`、`*.pem`、`*.key`、`*.p12`、`*.pfx`。
  命中返回 `protected_path`，不返回文件内容、不泄露目录内容。
- 只处理 regular file；目录、FIFO、socket、设备等返回明确错误。首版不承诺防范同用户的 TOCTOU 竞态或硬链接。

## 6. 只读工具

| 工具 | 参数（缺省） | 行为与上限 |
|---|---|---|
| `file.list` | `path="."`, `recursive=false`, `glob?`, `max_entries=200` | 列目录；`glob` 的 `*`/`?`/字符类按路径段匹配，`recursive=true` 才递归；按相对路径字节序返回类型/大小；`max_entries` 1..1000，超限置 `truncated` |
| `file.read` | `path`, `start_line=1`, `line_count=200` | 1 起行号、带 `total_lines`、`truncated`/`next_line` 与整文件 SHA-256；`line_count` 1..200；默认至多 64 KiB，整行超限则停在该行前；保留原行尾语义与内容字节 |
| `file.search` | `query`, `path="."`, `glob?`, `max_results=100` | 非空字面量、区分大小写、递归搜索；返回 `path:line: excerpt`，按路径与行号稳定排序；`max_results` 1..100；总输出 64 KiB 截断；单文件 1 MiB 上限；跳过 `.git/` 与二进制 |

- `file.list` 的 `glob` 无大括号扩展；`glob` 只做过滤，不越出 `path` 的根。符号链接目录不跟随。
- `file.read` 对含 NUL 的文件返回 `binary_file`，对非法 UTF-8 返回 `invalid_utf8`；超过 1 MiB 返回
  `file_too_large`。`file.search` 对同类文件跳过并计入摘要，不把二进制片段返给模型。
- `file.search` 不实现 `.gitignore`；`.git/` 无论是否匹配都不遍历。结果/字节上限以最先到达者为准，
  回执必须显示 `truncated` 与已扫描计数；不静默返回不完整结果当作全量。
- 三者均为 `ReplaySemantics::Safe` / `Risk::Low` / `SideEffect::ReadOnly`；不写 `EffectsLedger`，不落盘缓存。

## 7. file.edit

参数：`path`、`old_string`、`new_string`、`replace_all?=false`、`expected_digest?`。

- 目标必须是已存在、合法 UTF-8 的普通文件；≤ 1 MiB。`old_string` 非空。按从左到右非重叠的字面匹配计数；
  0 匹配 `not_found`；多于 1 且未 `replace_all` 为 `ambiguous_match`（回执给匹配数，不回显内容）。
  `replace_all=true` 替换全部。拒绝部分成功。
- `expected_digest` 是 `file.read` 返回的整文件 SHA-256；传入且当前字节不一致返回 `digest_mismatch` 且不写。
  不传则不做乐观校验；首版没有 workspace 级写锁，最后一次写入生效。
- 成功时仅替换匹配字节，保留其余内容、CRLF 与无尾换行；同目录临时文件 + rename 原子替换，保留权限位。
  回执含 `replacements`、`bytes_changed`、`pre_digest`、`post_digest`。
- 声明 `ReplaySemantics::Effectful` / `Risk::Medium` / `SideEffect::FileWrite`；`self_records_effects? = true`，
  写入 `ctx.ledger.record("file.edit", SideEffect::FileWrite, resolved, post_digest, pre_digest)`，
  并让 `ToolResult.success(..., digest: post_digest)` 供 fork/join 冲突检测。`file.write` 既有账本不变。
- 写入失败返回 `io_error` / `ErrorCategory::OutcomeUnknown`（与 `file.write` 一致）；参数、匹配、摘要、路径错误为
  Permanent。错误与日志不记文件正文、不把 `old_string`/`new_string` 原文回显。

## 8. 工具声明、错误与观测

| 工具 | ReplaySemantics | Risk | SideEffect |
|---|---|---|---|
| `file.list` / `file.read` / `file.search` | `Safe` | `Low` | `ReadOnly` |
| `file.edit` | `Effectful` | `Medium` | `FileWrite` |

- 错误用 `ToolResult.fail(code, category)` 稳定码：`invalid_args`、`path_invalid`、`path_escape`、
  `protected_path`、`not_found`、`not_a_file`、`is_directory`、`file_too_large`、`binary_file`、`invalid_utf8`、
  `ambiguous_match`、`digest_mismatch`、`io_error`。参数/路径/匹配类为 Permanent；写盘异常为 OutcomeUnknown。
- 日志只记工具名、状态、路径相对名或有界摘要与计数；不记文件内容、搜索命中的明文片段或完整绝对路径。
- `tools.list` 与 `tools.allow` 规则复用 `Tools::Face`/`ViewProjection`：四工具仍是 source=`base`；
  `files.enabled=false` 或被 allow 裁掉时 `tools.list` 的 `excluded_by` 如实给出 `not_assembled` / `tools.allow`。
- 不新增管理命令，`commands_manifest_spec` 基线不变；`tools.allow` 为 `["*"]` 只会在 `files.enabled=true` 后看到四工具。

## 9. 验收口径（E1–E16）

| ID | 断言 |
|---|---|
| E1 | `files.enabled=false` 时四工具不注册、不可调用；`excluded` 有 `not_assembled`；`tools.list` 不显示为 included |
| E2 | `files.enabled=true` 且 `tools.allow=["*"]` 时四工具可见；精确 allow 只留指定项；前台仍只 `session.read`，fork 默认只读仍仅 `memory.search`/`session.read` |
| E3 | `files` 配置正反例：enabled 时空/不存在/非目录 root 被拒；失败热更新保留旧配置；成功后下一 turn 用新 root，进行中 turn 不受影响 |
| E4 | `file.list` 排序、`recursive`/`glob`、类型与大小、`max_entries` 截断、路径非目录错误 |
| E5 | `file.read` 1 起行号、窗口边界、`total_lines`/`next_line`/SHA-256、CRLF 与无尾换行原样可见 |
| E6 | `file.read` 对 NUL/非法 UTF-8/目录/超 1 MiB 返回对应稳定错误；错误不回显正文 |
| E7 | `file.search` 字面量匹配、glob 过滤、稳定排序、条数/字节上限、跳过 `.git/`/二进制/超大文件；不读 `.gitignore` |
| E8 | 路径语法：绝对路径、`..`、UNC、盘符、`~`、NUL 被拒；`/ws` 与 `/ws2` 的兄弟目录前缀不被误放行；越界不触碰文件 |
| E9 | 末级 symlink 指向 root 外、父目录链接、Windows junction/reparse 均 fail-closed；root 内合法普通文件正常 |
| E10 | protected paths 在 `file.list`/`read`/`search`/`edit` 与 `file.write` 均硬拒且不泄露内容 |
| E11 | `file.edit` 单匹配替换、字节/CRLF/无尾换行保持、权限位保留、回执计数与 pre/post digest |
| E12 | `file.edit` 0 匹配、多匹配、`replace_all`、空 old、不存在/非普通文件/超 1 MiB 的错误与不落盘 |
| E13 | `expected_digest` 匹配可写、失配拒绝且文件字节不变；不传时无额外拒绝 |
| E14 | `file.edit` 产生 FileWrite 台账（target/pre/post）、`ToolResult.digest` 一致；读工具不记台账；fork 冲突检测能识别 |
| E15 | `tools.list`/风险/副作用字段、`files.enabled` 与 `tools.allow` 的差集、`file.edit` 不经 L3 审批；manifest 基线不变 |
| E16 | WP4 对 E1–E15 独立复跑并附证据；`check_docs.rb` FAIL=0、verify docs/anchors、两平台 CI 全过；`m13-gate.md` 有 M13.4 段 |

## 10. 工作包切片

M13.4 四包，合计 8–12 pd，Automation order `[13, 4, n]`：

- WP1 [#1291](https://github.com/ShiningRay/sebas/issues/1291)（2–3 pd）：`files` 配置、共享路径策略、
  protected paths 与 `file.write` 同源修复；覆盖 E3、E8–E10。
- WP2 [#1292](https://github.com/ShiningRay/sebas/issues/1292)（2–3 pd）：`file.list` / `file.read` / `file.search`；
  覆盖 E4–E7。
- WP3 [#1293](https://github.com/ShiningRay/sebas/issues/1293)（2–3 pd）：`file.edit`、`expected_digest`、
  FileWrite 台账；覆盖 E11–E14。
- WP4 [#1294](https://github.com/ShiningRay/sebas/issues/1294)（2–3 pd）：工具面装配、配置门与 allow 边界、
  e2e/gate 与文档回写；覆盖 E1–E2、E15–E16。
- 依赖：WP1 → WP2 → WP3 → WP4（原生 `blocked_by`）；WP1 另 blocked_by 同改 config 的
  #1281/#1272/#1141/#1154，WP4 另 blocked_by 同改工具面或 gate 的 #1165/#1145/#1278。均为文件冲突前置。
- 详细 WBS、范围与 Automation 见 [m13-file-tools.md](../plan/wbs/m13-file-tools.md)。

## 11. 风险与未验证

- 大仓库下 `file.search` 的耗时/内存、单文件 1 MiB 与 100 条上限是否够用未实测；上限值由测试锁定，后续另开提案调参。
- Windows junction/reparse 的行为由属性位实现与单测覆盖；真实 Windows 文件系统与驱动器/UNC 根未在真机实测。
- protected paths 是保底粗筛，可能误伤 `.env.example` 之外的合法文件；规则集中单点，调优不得降低硬拒语义。
- `expected_digest` 只防先读后改的可见竞态，不替代事务；TOCTOU 与同用户硬链接不在保证范围。
- `file.write` 收紧路径判定与 protected paths 改变边界行为，属安全修复；需以回归 spec 与迁移说明锁定，不能悄悄放宽。
- 首版仅 UTF-8；非 UTF-8/CJK 编码、二进制与跨平台换行语义的剩余边界显式列为未支持。
