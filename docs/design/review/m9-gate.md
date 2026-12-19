# M9 门禁记录（design.md §14 M9 勾稽）

> 基准：`2db3570`（2026-12-19 的 main，PR #922 合并产物）。环境：macOS（darwin 25.6.0 arm64）、Crystal 1.22.3、
> Ruby 3.4.13、Node 24.7.0、Chrome 159（headless，CDP）。
> 本文件由 M9 收尾 PR（#925）建立：证据取自 Verifier 独立核验——独立上下文、只读，在基准提交的干净 worktree 上实跑；
> Scribe 整理入库并复核关键数字（命令表条数一处更正，见「docs 同步」D4）。口径沿用 `m8-gate.md`：允许「未实测」，
> 不许编证据；引用一律用路径或 §锚，不用行号。

## 门禁调度四条与文档三查（2026-12-19 在 `2db3570` 上执行）

| 命令 | 结果 |
| --- | --- |
| `make format-check` | 通过（exit 0，0.8s） |
| `make spec` | `2440 examples, 0 failures, 0 errors, 10 pending`（3:53） |
| `make lint` | `715 inspected, 0 failures`（ameba 构建 1:10 + 巡检 3.6s） |
| `make release` | 通过（3:45），产物 10,084,072 B；`./bin/sebas version` 输出 `sebas 0.6.0 (2db3570f758e)`，退出 0 |
| `ruby tools/check_docs.rb` | 165 文件，FAIL 0，WARN 59（存档类） |
| `ruby tools/sebas-process verify docs`（七份 m9 WBS + 七份提案） | 通过，blocker / must_fix 均 0 |
| `ruby tools/sebas-process verify anchors`（143 锚点） | 通过，blocker 0 |

- 同 SHA CI：[run 50489067592](https://github.com/ShiningRay/sebas/actions/runs/50489067592) 8 job 全 success（docs、changes、
  verify、spec ×3、ameba、e2e static）；该提交为 docs-only，release build 按路径过滤跳过，由本机 `make release` 与
  v0.6.0 tag 的 release run 50450439826（三平台 build 与 publish 全 success，tag 含全部 M9 代码）旁证。
- 10 条 pending = 9 条日历真机（E.1#9 凭据未就绪）+ 1 条 M0 gateway 杀进程演练（Windows 口径，非 Windows 平台挂起）；
  均为既有口径，M9 无新增 pending。

## 包一览（34 包：issue 全 closed + spec 实跑例数 + 契约锚）

issue #675、#677–#683、#708–#711、#714–#717、#720–#723、#726–#729、#736–#740、#743–#747 共 34 张全部 closed（REST 逐张核）。
例数为基准提交上一次全量 `crystal spec` 的 junit 按文件计数，0 failures；「交付时 N」指 WBS 交付记录的原计数，其后有增补。

| 子期 | 包（issue） | spec 证据（实跑例数） | 契约锚 | 判定 |
| --- | --- | --- | --- | --- |
| M9.0 | WP1（#675，design） | 文档包，命令门禁以评审通过替代（见下节） | proposal 状态行 | 通过 |
| M9.1 | WP1（#677） | `spec/admin/service_spec.cr` 10（交付时 5，双传输断言其后增补） | §9.3 | 通过（注 1） |
| M9.1 | WP2（#678） | `web_console_static_spec` 6 | §9.3、proposal §安全 | 通过 |
| M9.1 | WP3（#679） | `avatar_spec` 22、`avatar_exposure_spec` 3、`agent_roster_spec` 内不变量 | §9.2 会话外（`agents.list` 字段） | 通过 |
| M9.1 | WP4（#680） | `web_console_views_spec` 8（WP4 六例 + WP5 两例） | proposal §只读视图 | 通过 |
| M9.1 | WP5（#681） | `web_console_views_spec` 含提交状态机两例；探针 16/16（见探针节） | §9.2 TUI 对话行 | 通过 |
| M9.1 | WP6（#682） | `web_console_write_spec` 7（真 Store + 真 HTTP 往返） | §9.3 认证口径 | 通过 |
| M9.1 | WP7（#683） | 五探针 5/5 + release 产物冒烟（见探针节）；CI 三平台 spec | proposal 状态行 | 通过 |
| M9.2 | WP1（#708） | `workflows_list_spec` 5 + `service_spec` 双传输例 | §9.2 编排行、§9.3 | 通过（注 2） |
| M9.2 | WP2（#709） | `workflow_write_spec` 10 | §9.2 编排行 | 通过（注 2） |
| M9.2 | WP3（#710） | `run_cancel_spec` 5 | §9.2 编排行（`runs.cancel`） | 通过 |
| M9.2 | WP4（#711） | `run_replay_spec` 5、`runs_view_spec` 3 | §9.2/§9.3（state 三档、replay 前置） | 通过 |
| M9.3 | WP1（#714） | `spec/tools/face_spec.cr` 5 | proposal §3.5 | 通过 |
| M9.3 | WP2（#715） | `tools_view_spec` 9 | §9.2 能力面行 | 通过（注 1） |
| M9.3 | WP3（#716） | `skills_view_spec` 6 | §9.2 能力面行 | 通过（注 1） |
| M9.3 | WP4（#717，docs） | check_docs FAIL 0 + verify docs 0 blocker（收尾复跑） | §9.2 能力面行存在 | 通过 |
| M9.4 | WP1（#720） | `providers_view_spec` 6 | §9.2 厂商行 | 通过（注 1） |
| M9.4 | WP2（#721） | `providers_writer_spec` 20（交付时 10，其后增补） | §9.2 厂商行 | 通过 |
| M9.4 | WP3（#722） | `providers_writer_spec` 20 含 rotate 四例 | §9.2 厂商行（`rotate-key` 永不回显） | 通过 |
| M9.4 | WP4（#723，docs） | 收尾 check_docs + verify docs 通过 | §9.2 厂商行存在 | 通过 |
| M9.5 | WP1（#726） | `spec/providers/models_spec.cr` 12 | §9.2 模型行 | 通过 |
| M9.5 | WP2（#727） | `models_view_spec` 11（交付时 10） | §9.2 模型行（600s 缓存、显式错误码） | 通过 |
| M9.5 | WP3（#728） | `agents_model_warning_spec` 5 | §9.2 模型行（软校验 warnings） | 通过 |
| M9.5 | WP4（#729，docs） | 收尾 check_docs + verify docs 通过 | §9.2 模型行存在 | 通过 |
| M9.6 | WP1（#736） | `dsl_spec` 10（含未知 agent 整条拒绝等四例） | §7.6 字段表 | 通过 |
| M9.6 | WP2（#737） | `engine_ctx_session_spec` 3 | §7.6 派生规则 | 通过 |
| M9.6 | WP3（#738） | `spec/platform/cli/hook_session_key_spec.cr` 3 | §7.6（hook 键五段） | 通过 |
| M9.6 | WP4（#739） | `triggers_ctx_session_spec` 4 | §7.6（四路径） | 通过 |
| M9.6 | WP5（#740，docs） | 收尾 check_docs + verify docs 通过；§7.6 已含 `agent` 行 | §7.6 | 通过 |
| M9.7 | WP1（#743） | `plugins_view_spec` 7 | §9.2 插件行 | 通过（注 1） |
| M9.7 | WP2（#744） | `capability_confirmation_spec` 8 | §9.2 插件行（差集确认闸门） | 通过 |
| M9.7 | WP3（#745） | `plugins_writer_spec` 11（WP3 七例 + WP4 四例） | §9.2 插件行 | 通过 |
| M9.7 | WP4（#746） | `plugins_writer_spec` 11 含 uninstall/purge 四例 | §9.2 插件行（fail-before-mutate） | 通过 |
| M9.7 | WP5（#747，docs） | 收尾 check_docs + verify docs 通过 | §9.2 插件行完整九命令 | 通过 |

- 注 1（匿名读，跨包）：交付记录与 §9.2 多处写「读命令匿名」；2026-12-16 Maintainer 收紧裁决（随 #853 落地）后，HTTP 的匿名
  白名单 `Commands::ANONYMOUS_READ` 仅含 `sessions.list`，本机 release 产物实测无 token 时 `agents.list`、`workflows.list`、
  `tools.list`、`skills.list`、`plugins.list`、`providers.list`、`commands.list` 一律 401，仅 `sessions.list` 200。
  行为是刻意收紧（fail-closed），交付当时符合当时口径，包判定不受影响；文档偏差随本 PR 回写（见「docs 同步」D3）。
- 注 2：M9.2 写命令的八处边界缺口 F1–F8 由 #899 实测确认并排入 M10.4，不影响上表各包自身验收；作为已知缺口登记（见下节）。
- CHANGELOG 勾稽：`CHANGELOG.md` 的 `[0.6.0] - 2026-12-19` 含 29 个实现包条目（M9.1 七条、M9.2 四条、M9.3 三条、
  M9.4 三条、M9.5 三条、M9.6 五条、M9.7 四条）；五个纯文档包（M9.0-WP1 与四个契约回写包）无条目，属可留。

## 设计卡评审（命令门禁以评审通过替代）

| 项 | 证据 | 判定 |
| --- | --- | --- |
| M9.0-WP1（#675） | issue closed；Maintainer 裁决评论「设计定稿完成。」（2026-12-11）；`web-agent-console.md` 状态行 accepted 并带 #650 / #659 裁决评论链接 | 通过 |
| #650 / #659 裁决评论 | issuecomment-7604629295、issuecomment-7604693551 均存在，作者 ShiningRay，`proposal-verdict: accepted-design` | 通过 |
| M9.2 契约定稿（#693） | issuecomment-7605277369 存在（accepted-design）；`orchestration-write-commands.md` 状态行 accepted（2026-12-11） | 通过 |
| 其余提案裁决 | #695（issuecomment-7605704305）、#694（issuecomment-7611661947）、#696、#689、#697 裁决评论存在 | 通过 |
| PR 合并旁证 | PR #790（M9.1-WP7）MERGED，merge commit `ab19215`；#675 由 Maintainer 于 2026-12-11 随裁决手工关闭，与工作包卡及后续 PR 多处交叉引用 | 通过 |

## M9.1 五探针（本机离线复跑，全过）

运行方式：探针自起夹具 HTTP 服务（127.0.0.1 随机端口），浏览器探针走 headless Chrome + CDP，零外网请求。两个浏览器探针的
候选路径只含 Windows / Linux，本次以临时副本复跑，diff 每份两处——`ROOT` 常量改指基准 worktree、候选表各加一行 macOS Chrome 路径；断言零改动。

| 探针 | 对应包 | 结果 |
| --- | --- | --- |
| `tools/web_console_acceptance_probe.mjs` | WP7 | 4/4 场景：只读面渲染、对话提交（`tui.input` 记录 `/help`）、审批批准（列表清空）、写操作（patch 仅 `display_name`） |
| `tools/web_console_layout_probe.mjs` | WP4 / WP5 | 390 / 320 / 280 溢出全 0；渲染阈值 200 / 400 / 800 / 1600 条 = 1.1 / 1.7 / 3.1 / 6.8 ms；`deny_only` 只出 deny |
| `tools/web_console_reconnect_probe.mjs` | WP2 | 原样跑过：退避 1s→30s 封顶、SSE 半帧续读、重连后游标无缺口、归档整份回放 |
| `tools/web_console_submission_probe.mjs` | WP5 | 16/16（幂等、`client_submission_conflict`、终态、刷新找回、幽灵清理） |
| `tools/web_console_write_probe.mjs` | WP6 | 19/19（只提交显式字段、`agent_id` 不可改、日终四操作、服务端原文错误） |

- release 产物冒烟（macOS，补实现者「macOS 未实测」缺）：`/` 200、4,121 B、五个 DOM 标记齐全；`/assets/app.js` 带 CSP
  （`script-src 'self'` 等）、nosniff、`X-Frame-Options: DENY`、no-store；`agents.create` 无 token 401；`sessions.list` 匿名 200；
  带 token 的 `tools.list` / `skills.list` / `plugins.list` / `providers.list` 均 200；`models.list` 未知 provider 回 `not_found`。
  冒烟用隔离数据目录与回环端口，未触碰 `~/.sebas`。
- CI 的 e2e static job 只驱动 `e2e/` harness（M6.9），Web 控制台探针不在 CI 内，以交付记录（PR #790，Windows Edge）与本次
  macOS 复跑为证据面。
- 可留：`web_console_write_probe.mjs` 自 #789（`89e9100`）后未改，现 19 项检查；WBS 交付记录写 16/16，为交付时计数口径。

## M9.6 不变量逐条核验

| 不变量 | 源码锚 | spec 证据（实跑） | 结果 |
| --- | --- | --- | --- |
| 归属会话单点派生 `ctx_session_for`，缺省落 `agent:main:engine:orchestration` | `src/orchestration/engine.cr` | `engine_ctx_session_spec` 3 例（缺省 / `agent: scribe` / 显式覆盖） | 通过 |
| cron / event / account 触发路径显式传派生会话 | `src/orchestration/triggers/triggers.cr` | `triggers_ctx_session_spec` 4 例 | 通过 |
| webhook hook 会话键按 owner 派生、五段形状不变 | `src/platform/cli/gateway_hooks.cr`（`hook_session_key`） | `hook_session_key_spec` 3 例 | 通过 |
| 未知 agent 装载期整条拒绝（fail-closed，不静默落回 main） | `src/orchestration/dsl/dsl.cr`（`parse_agent` / `validate_agent`） | `dsl_spec` 含未知 agent 拒绝；`triggers_ctx_session_spec` 的 `unknown agent 'ghost'` 例 | 通过 |
| 工具面按 agent 自己的 `tools.allow` 裁剪，workflow 声明不扩权 | `src/tools/face.cr`（`REASONS` / `build` / `build_with_allow`） | `face_spec` 5 例 + `tools_view_spec` 9 例 | 通过 |

`07-orchestration.md` §7.6 已含 workflow 字段表（`agent` 行）、单点派生规则段、hook 键五段、装载拒绝与「不扩权」边界，与实现一致。

## 已知缺口 F1–F8（M9.2 写命令边界，已排 M10.4）

来源：#899（accepted-design）正文隔离实例实测表；期子卡 #903 明写「证据：未开工」；六包 #904–#909 全部 open——修复不存在，缺口仍然成立。

- F1 create 含冒号 source：201 落盘但 `skipped: invalid`、hook 404、delete 404。
- F2 update 改成含冒号 source：回执 200 但引擎保留旧注册（最重：回执与运行事实不一致）。
- F3 enable 对 F1 工作流：200 但仍 invalid 未装载。
- F4 create `enabled: false` 或 disable 后 delete：404 `workflow not loaded`。
- F5 异名同 id 手写文件与 create 竞争：谁生效取决于文件名排序。
- F6 手写文件对账后 `directory.loaded` 列出但引擎未注册、hook 404。
- F7 hook 名裸布尔被 400 拒收但文案误导（`trigger.source is required`）。
- F8 手写异名文件已注册运行但 enable / update / delete 全 404，管理面停不掉删不掉。

Verifier 未逐项复现这八处（每处需隔离实例操作序列），以 #899 实测记录与 M10.4 排期为证据，标「引用 #899，未复测」；
登记 `15-risks.md` §15.1 第 23 条，M10.4-WP6 逐项验收后解除。

## docs 同步（B.3 第 4 条）偏差与处置

| # | 偏差 | 位置 | 处置 |
| --- | --- | --- | --- |
| D1 | 路线图表 M8 行（v0.6.0）直接跳 M10 行（v0.8.0），无 M9 行 | `14-roadmap.md` §14 | 本 PR 补 M9 行（注明随 v0.6.0 交付）与 2026-12-19 调整说明 |
| D2 | 无任何 M9 条目 | `15-risks.md` §15.1 | 本 PR 增第 23 条 |
| D3 | 「匿名读」表述过时：§9.2 能力面行与命令面行、§9.3 认证口径段，以及六份相关提案 | `09-admin-protocol.md`、`proposals/` | 本 PR 按现行 `ANONYMOUS_READ` 口径回写 spec；提案正文保留定稿表述，各加一条 2026-12-19 修订注指向 spec §9.3 |
| D4 | §9.3 命令表写「24 条」 | `09-admin-protocol.md` §9.3 | 本 PR 更正：`Commands::COMMANDS` 注册表为 57 条（首批 24 + 其后并入 33）。Verifier 初报 47，Scribe 按注册表逐项复核后更正 |
| D5 | `orchestration-write-commands.md` 的匿名读口径与实现不一致（#899 已登记） | proposal | 已加修订注；契约正文折回随 M10.4-WP5 |
| D6 | 覆盖矩阵对 M9 七份提案零条目 | `plan/coverage.md` | 本 PR 增 D.1.15–D.1.21 与五处章节行 |
| D7 | CHANGELOG 五个纯文档包无条目 | `CHANGELOG.md` | 可留（无用户可见变更，历史记录不回填） |

其余核对面一致：§9.2 编排 / 厂商 / 模型 / 插件 / 能力面各行与实现命令集逐条对上；§7.6 与 M9.6 实现一致；
proposal 状态行与裁决齐备。

## §14 勾稽（B.3 第 2 条）

核验时 §14 路线图表无 M9 行，无表可勾；M9 期级验收条目的实际来源为 `plan/wbs/m9-*.md` 七份的门禁与各包验收行、
`gates.md` B.3 五项框架，以及各提案的裁决口径。本 PR 在 §14 补 M9 行，验收要点即取自这些来源；逐条证据见上文
「包一览」「五探针」「不变量」三节与 `coverage.md` D.1.15–D.1.21。

## 范围外后续项

- React 版前端：2026-12-15 Maintainer 裁决新建 `web/` 前端子项目，2026-12-17 拆仓为独立仓 sebas-web；零构建面板随网关
  发布（本期验收对象），React 版产物接回编译期嵌入的接线工作包待建，不在 34 包内（见 `web-agent-console.md` 修订记录）。
- 浏览器探针 macOS 候选路径：`web_console_acceptance_probe.mjs` 与 `web_console_layout_probe.mjs` 各缺一行
  `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome`，补上即可在 macOS 原样运行；未开卡，登记 §15.1 第 23 条。

## 未实测（诚实记录）

- **Windows / Linux release 产物启动与面板渲染**：未实测（无对应环境）。依据为 WBS 交付记录（Windows 9,154,553 B、559ms
  起面板；Ubuntu 容器静态产物 13,521,616 B、裸容器 `version` 退出 0）、PR #790 与 v0.6.0 的三平台 release build；
  macOS 侧已由本次 release 构建、启动与面板冒烟补为实测。
- **F1–F8 八处边界**：未复测（引用 #899 实测表）。
- **探针原始形态（Windows Edge）**：未复现（本次以 Chrome 159 加两处路径补丁复跑，断言零改动）。
- **M9.1-WP7 交付记录中的启动耗时与产物体积数字**：未复测（Windows / Linux 数字取自交付记录）。
- 日历真机 9 例、M0 杀进程演练：pending，既有口径，非 M9 范围。

## 发版口径与裁决（Maintainer，2026-12-19）

- M9 七个子期的成果已随 v0.6.0 发布：v0.5.0..v0.6.0 共 123 个 commit 含 28 个 M9 提交，CHANGELOG `[0.6.0]` 收 M9 条目 29 行；
  M8 执行面收尾晚于 M9 交付，minor 转正时一并带走。**不另发 v0.7.0**，该版本号不使用；M10 标题与 v0.8.0 发版口径不动。
- 期级判定 Go 后关闭 7 张期子卡；7 张 proposal 卡（#650、#659、#689、#693、#694、#696、#697）打 `proposal:done` 后关闭，
  沿 M8 当日做法（`proposal-lifecycle.md` §4 写的是保持 open，与 M7 / M8 实践的冲突未在本期改规则文本）。
- F1–F8 不回溯改判 M9，归 M10.4 修复。

## 判定

- **阻断**：无。调度四条 + 文档三查全绿，34 包 issue 全 closed、spec 证据齐，五探针与 release 产物冒烟通过，三平台 CI 全绿。
- **应修**：D1–D4、D6 已随本 PR 回写；D5 的契约折回随 M10.4-WP5。
- **可留**：WBS 交付记录的例数与探针计数为交付时口径，其后有增补，不回填；CHANGELOG 文档包无条目；浏览器探针无 macOS 候选路径。
- **期级结论：Go**。M9 34 包全部交付并已随 v0.6.0 发布，不另发 v0.7.0；7 张期子卡随本文件合入关闭，proposal 卡打
  `proposal:done` 后关闭。
