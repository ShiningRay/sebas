# M5 门禁记录（design.md §14 M5 验收勾稽，2026-12-01）

> 环境：macOS arm64、Crystal 1.22.3。本机实测基线 `origin/main` @ `59e483a`。
> 本文件承载 **v0.3.0 的发版闸**（[B.3](../plan/schedule/gates.md)：M5.4 是 v0.3.0 发版闸）。
> `auto-release.yml` 的 minor 路径按 milestone `order: 5` 解析到本文件，缺失即拒绝发版。
> 本文件同时承载 M5.0 / M5.4 两处**期级门禁**的独立文档（M5.1–M5.3 为期内子门禁，证据记于对应小节，不另出文档）。

## 门禁调度四条

| 命令 | 结果 |
| --- | --- |
| `make format-check` | 通过（`crystal tool format --check` 无输出） |
| `make spec` | `702 examples, 0 failures, 0 errors, 0 pending` |
| `make lint` | `233 inspected, 0 failures`（`./bin/ameba`） |
| `make release` | `bin/sebas` 构建成功（6.5 MB，退出码 0） |

`make format-check` 与 CI 的 `crystal tool format --check` 同源。CI 在 `aaf2f8c` 上三平台必检全绿
（`spec / macos-ci`、`spec / ubuntu-latest`、`spec / windows-latest`、`ameba`、`verify` 均 success）；
`59e483a`（#402 修复 DevWatch 后）的同一组必检亦全绿。

**后记**：`4b490f7`（#400 自身合入 main 时）的 CI 曾在 `spec / windows-latest` 变红——
根因即下节 DevWatch 的 XOR 碰撞，与本文件的门禁结论无关，已由 #401 / `59e483a` 修复。

docs 同步：`ruby tools/check_docs.rb` → 检查 106 个 Markdown 文件，**FAIL 0**，WARN 47（既有存量长行告警，不阻断）。

## §14 M5 验收勾稽（九条）

> 条目原文见 [spec/14-roadmap.md](../spec/14-roadmap.md) 的 M5 行。

### 1. M5.0 期门禁（文档部分）= 文档评审通过 ✅

交付物存在且已随各 WP 合入 main：

- `docs/design/proposals/commitments-calendar-semantics.md`（9 态生命周期与四条不变式，#63 / PR #282）
- `docs/design/proposals/time-semantics-storage.md`（时间语义、DDL 草案、迁移序号方案，#64 / PR #286）
- `docs/design/proposals/sebas-home.md`（应用根目录契约，#274 / PR #277）

评审通过记录见各 PR 的 review 线程与合并事实（均已 squash 合入 main）。

### 2. M5.1 开工闸 = `time_semantics_spec.cr` 全绿且 M5.0-WP2 完工 ✅

`crystal spec spec/platform/time_semantics_spec.cr` → **18 examples, 0 failures**

M5.0-WP2 的「完工」定义 = M5.0 期门禁通过（文档评审 + 调度四条），见第 1 条与本节调度四条表。

### 3. DST 三边界用例 ✅

`crystal spec spec/platform/time_semantics_spec.cr`（18 examples）

- **缺口**：`America/New_York` 2026-03-08 02:30 不存在 → `primary` 为 nil；`resolve_wall!` 抛 `GapError`，错误码 `needs_user_choice`（拒绝平移）。用例「Gap：…不存在，primary 为 nil」「resolve_wall! 对缺口抛 GapError，错误码 needs_user_choice（拒绝平移）」「stdlib Time.local 会静默平移——本契约明确不采用该行为（对照说明）」；
- **歧义**：2026-11-01 01:30 出现两次 → 取 UTC 较早者（−04:00）。用例「Ambiguous：2026-11-01 01:30 两次，primary 取 UTC 时刻较早者 −04:00」；
- **全天跨时区**：`Asia/Shanghai` 建全天 `DATE`、以 `America/Los_Angeles` 读取 → 同一 `DATE`，不漂移。用例「Asia/Shanghai 建全天 DATE、以 America/Los_Angeles 读取——同一 DATE」与「两个时区的当日开始锚回读仍是同一日历日（不发生日期漂移）」。

### 4. 不变式 1 由 DB 触发器强制（scheduled/sent/seen 且无替代者至多一条）✅

`crystal spec spec/platform/store/commitments_store_spec.cr`（**11 examples, 0 failures**）

- `uq_deliveries_scheduled` 部分唯一索引快路径 + 三个触发器（插入判定 / 已有替代者不得转未决 / 更新期同意图未决计数）；
- 用例覆盖「并发插入第二条未决通知 DB 拒绝」——绕过代码层守卫直写仍被 DB 拦下；
- sent/seen 的 supersedes 豁免由触发器表达，不是代码层放行。

### 5. 停机 3 天 pending 不丢且补跑可指认 ✅

`crystal spec spec/orchestration/scheduler_spec.cr` → **11 examples, 0 failures**；`cron_wake_regression_spec.cr` 的 4 例由全量 `crystal spec` 承载（单文件编译受 `engine.cr:29` 限制，同 §14 第 7 条）

- 用例「survives downtime: pending kept and catch-up policies distinguishable（验收②）」；
- 三策略可指认：`catch_up` 逐条重放 / `coalesce` 簇收敛为代表行 / `skip` 落 skipped 标记不唤醒（用例「coalesce merges due siblings into a single wake at claim time」「coalesce keeps one wake per downtime cluster across passes」）；
- 重启存活：`cron_wake_regression_spec.cr`「重启后 cron 不丢：跨连接存活，新实例装载即可展开触发」。

### 6. 两进程并发 claim 同一 Occurrence 仅一胜 ✅

`crystal spec spec/orchestration/scheduler_spec.cr`（11 examples）

- 用例「atomic claim: exactly one of two concurrent claimers wins（验收①）」——两连接对同一行 claim，恰好一胜（SQLite 写串行化背书）；
- 附带钉住租约过期回收：过期 claimed 行可被他 worker 接管（F 口径）；
- 用例「claim_and_merge rolls back sibling merge when the keeper claim fails」钉住认领失败时的兄弟合并回滚。

### 7. `outcome_unknown` 不自动重放副作用 ✅

`crystal spec spec/orchestration/run_recovery_spec.cr` —— **无法单文件编译**（`src/orchestration/engine.cr:29` 的 `@fork_provider_factory` 类型推断限制，属既有基线问题、非 M5 引入）。

证据改由全量 spec 承载：`crystal spec` → 702 examples, 0 failures（`run_recovery_spec.cr` 的 12 个用例包含在内）。

- effectful 中断判 `outcome_unknown`、不自动重放；safe 中断清态重跑；
- 账本双留痕 `run.recover` / `run.outcome_unknown`；任务 result 结构化标记 + 终态保护 guard UPDATE；
- `failed:` memo 拒绝恢复重跑。

### 8. 路径契约三平台测试隔离真实主目录 ✅

`crystal spec spec/platform/config/paths_spec.cr` → **26 examples, 0 failures**

- 覆盖默认值、`SEBAS_HOME` 覆盖、显式 CLI/YAML 优先级、相对与绝对路径、`~`、空白值、含空格路径、旧布局警告；
- 全部用例显式隔离 `HOME` / `SEBAS_HOME`，不读写真实 `~/.sebas`；环境恢复与无越界写入有断言。

### 9. Lesson 不入选卡且规则落现有落点 ✅

M5.5 四包（#369–#372）全部 CLOSED：

- #369 / PR #380 `2838a40`：`lesson` 与三个状态标签、issue 模板；
- #370 / PR #383 `46a38ed`：`docs/design/process/lessons.md` 四类落点清单、`LESSONS.md` 只读索引、校验脚本；
- #371 / PR #386 `90989a8`：独立案例判例模板与晋升检查清单；
- #372 / PR #387 `2546c77`：规则固化的端到端晋升示例（#379）。

选卡排除的证据：Lesson 以 `kind:manual` 建卡，`plan` 候选不列（见 `docs/design/process/lessons.md` 与 triage/claim 逻辑）。

## 期内子门禁（M5.1 / M5.2 / M5.3）

按 [gates.md](../plan/schedule/gates.md) 的「期内子门禁是开工闸」口径，只判下一子期能否开工，证据即该子期各包的 WP 验收。

### M5.1 期内子门禁

| 包 | 证据 |
| --- | --- |
| WP1 schema 版本化迁移（#65） | `spec/platform/store/schema_migrations_spec.cr` **9 examples, 0 failures** |
| WP2 四表仓储（#66） | `spec/platform/store/commitments_store_spec.cr` **11 examples, 0 failures** |
| WP3 WakeSchedule/Occurrence 持久调度（#67） | `spec/orchestration/scheduler_spec.cr` **11 examples, 0 failures** |
| WP4 Run 持久恢复（#68） | 全量 `crystal spec` 覆盖（单文件编译受 `engine.cr:29` 限制，见 §14 第 7 条） |

### M5.2 期内子门禁

| 包 | 证据 |
| --- | --- |
| WP1 Checkpoint 评估器（#69） | `spec/orchestration/evaluator_spec.cr` **10 examples, 0 failures** |
| WP2 统一 admission 注入（#70） | `spec/sessions/scheduling/inject_spec.cr` **5 examples, 0 failures**；**冻结态**，见下节 |
| WP3 Delivery 状态机（#71） | `spec/orchestration/delivery_spec.cr` **6 examples, 0 failures** |
| WP4 Today 视图（#72） | `spec/orchestration/today_spec.cr` **10 examples, 0 failures**（含冻结口径标注常驻用例） |

### M5.3 期内子门禁

| 包 | 证据 |
| --- | --- |
| WP1 一句话捕获与 needs_clarification（#73） | `spec/orchestration/capture_spec.cr` **24 examples, 0 failures** |
| WP2 IPC/HTTP 管理面（#74） | `spec/admin/commitment_admin_spec.cr` **8 examples, 0 failures** |
| WP3 cron 归位（#75） | `spec/orchestration/cron_wake_regression_spec.cr` 4 例，由全量 `crystal spec` 承载（单文件编译受 `engine.cr:29` 限制） |
| WP4 文档与端到端（#76） | `spec/orchestration/commitment_e2e_spec.cr` **2 examples, 0 failures** |

## 冻结口径三条件（M5.2-WP2 / #70）

按 [m5-commitments.md](../plan/wbs/m5-commitments.md) M5.4-WP1 的裁断：M5.2-WP2 若只交付「Source 扩展 + 接口冻结断言」（无真实联动），**不挡 v0.3.0**，但须三条件齐备，缺一即 No-Go 改判。

### 事实基线

`src/sessions/scheduling/registry.cr` 定义了 `inject_reminder` / `inject_work` / 通用 `inject` 入口，并有 `RESERVED_SOURCES` / `INJECTABLE_SOURCES` 判定与 `admission.inject_rejected` 审计。
**但生产路径无任何调用方**——全仓 `grep inject_reminder|inject_work`，除 `src/sessions/scheduling/` 自身定义外无命中。
因此 #70 交付形态属**冻结断言**，不是真实联动。主循环接线归 #4/#5，不在 M5 范围。

### 条件 ①：单列「未并入 admission」项并写明影响面 ✅

**未并入 admission**：提醒投递与工作输入目前**没有**经过 `Scheduler#admit` 的统一批次聚合与字节预算。

影响面：

- 提醒走**独立通道**，不与用户消息共用批次与字节预算（`SessionInputScheduling` §5.4「通知与工作输入不得绕过统一 admission」的目标**尚未达成**）；
- 峰值期提醒可能与用户消息争抢投递窗口，且不受同一容量守卫约束；
- 接口已就绪（`inject_reminder`/`inject_work` 可调用、语义与 `admit` 同构、冒充注入 fail-closed 并留审计），**接上主循环即可生效**，无需改设计。

### 条件 ②：产品面（Today 与提醒）显式标注该限制 ✅

`src/orchestration/today.cr` 新增常量 `ADMISSION_NOTICE`，由 `TodayView.build` 无条件置于
`View#risks` 首位：

> 提醒通道：未并入统一 admission（不与用户消息共用批次与字节预算；接线归 #4/#5）

- **常驻**：不随数据变化，空视图也在首位（用例「冻结口径标注常驻：提醒未并入 admission 在风险段可见，空数据也在（#77 条件②）」钉住）；
- **反向验证**：移除 `risks << ADMISSION_NOTICE` 后该用例立即失败（`Expected: []`），恢复后通过；
- **不声称**：全仓检索 `src/orchestration/today.cr`、`src/admin/commitment_admin.cr`、`src/orchestration/delivery.cr` 均无 `admission` / `统一调度` 的错误表述；六段视图与管理面 12 条命令的输出中没有「已与用户消息统一调度」。

**提醒一侧**：`src/admin/commitment_admin.cr` 新增常量 `ADMISSION_NOTICE`（与 `TodayView::ADMISSION_NOTICE` 同口径），
由 `deliveries.list` 与 `checkpoints.list` 的响应顶层字段 `channel_notices` 常驻返回：

- 位置：`src/admin/commitment_admin.cr` 的 `deliveries` / `checkpoints` 两个读命令；
- 证据：`spec/admin/commitment_admin_spec.cr`（**8 examples, 0 failures**）断言两个命令的
  `channel_notices` 首项分别含「未并入统一 admission」与「批次与字节预算」；
- 反向验证：移除 `channel_notices: [ADMISSION_NOTICE]` 后该 spec 立即 errors、恢复后通过。

`crystal spec spec/orchestration/today_spec.cr` → **10 examples, 0 failures**
（Today 一侧）；`crystal spec spec/admin/commitment_admin_spec.cr` → **8 examples, 0 failures**（提醒一侧）。

### 条件 ③：同步记入 design.md §15.1 ✅

已在 [`spec/15-risks.md`](../spec/15-risks.md) §15.1 追加第 14 条「提醒未并入统一 admission」，写明影响面（独立通道、不共用批次与字节预算）、接线归属（#4/#5）与复核方式（`grep -rn "inject_reminder\|inject_work" src/`），与本节同口径。

## 风险复核（§15.1 口径）

M5 期新增/确认的风险与未验证项：

- **提醒未并入统一 admission**（新增，记入 §15.1 第 14 条）：见上节三条件，影响面已列。
- **门禁证据为 spec 级**：本文件九条勾稽全部锚在 spec 通过记录上，**未做真机 round-trip**。M5 的期级验收不含真机条目（真机归 E.1 与 M6/M8），故不构成「未实测当已测」。
- **老库升级未实测**：迁移器有 9 个 spec（含「存量 v1 库样本升级可重跑」「注入失败点回滚且版本号不前进」），但**未用真实 v0.2.0 生产库**做过升级。这是本门禁的显式未实测项，建议发版前人工跑一次。
- **管理面 API 未端到端实测**：12 条命令有 8 个 spec，但**未起 gateway 用 HTTP 真实打一遍**（`401` 双入口语义由 spec 覆盖）。
- **`plugin_lifecycle_spec.cr` 的 DevWatch 用例曾间歇失败——已定位为真实缺陷并修复**（#401 / PR #402，`59e483a`）：`DevWatch` 用 `mtime_ms ^ size` 压缩指纹，因 `9 ^ 16 = 25` 存在数学碰撞，mtime 差 25ms 且 size 9→16 时指纹相同、变更被吞。此前记为「runner flake、不阻断门禁」是**误判**——它在 `4b490f7` 上确实让 `spec / windows-latest` 变红。修复后指纹逐字段比较，全量 702 examples 0 failures，Windows CI 通过。

## Go/No-Go 判据执行（development-plan.md B.3）

M5 的 No-Go 判据逐条核对：

- **M5.0 文档评审未通过 → No-Go**：不适用。三份文档均已评审并合入 main（第 1 条）。
- **M5.1 开工闸不成立 → M5.1 不得开工**：不适用。`time_semantics_spec.cr` 18/0 全绿，WP2 已完工（第 2 条）。
- **冻结态三条件缺一 → No-Go 改判**：不适用。三条件齐备（见「冻结口径三条件」节）。
- **调度四条任一红 → No-Go**：不适用。四条全绿（见本节表）。

**结论：M5 门禁 Go，v0.3.0 准予发版。**

### 发版前置

1. 三项显式未实测项（老库升级、管理面 API 端到端、`plugin_lifecycle` flake）已在「风险复核」节如实登记，**不阻断发版**但须在 release notes 与 §15.1 口径下可见；
2. `#77`（M5.4-WP1）勾选 Go 后，Maintainer 在 Actions 页 `workflow_dispatch` 输入 `minor` 触发 `auto-release.yml`；
3. tag `v0.3.0` 推送后由 `release.yml` 构建三平台资产并发 GitHub Release。

## 关联

- milestone：`M5 · v0.3.0 承诺与提醒闭环 + Lesson 流程`（order 5），期父卡 #91，发版卡 #77
- 契约（`docs/design/proposals/` 下）：
  [commitments-calendar-integration.md](../proposals/commitments-calendar-integration.md)、
  [commitments-calendar-semantics.md](../proposals/commitments-calendar-semantics.md)、
  [time-semantics-storage.md](../proposals/time-semantics-storage.md)、
  [sebas-home.md](../proposals/sebas-home.md)、
  [lesson-experience-archive.md](../proposals/lesson-experience-archive.md)
- 期计划：[plan/wbs/m5-commitments.md](../plan/wbs/m5-commitments.md)、[plan/wbs/m5-lessons.md](../plan/wbs/m5-lessons.md)
- 后续：M6 承接日历镜像与 TUI（v0.4.0）；M8 承接 email 健壮性与渠道补齐（v0.6.0）
