# development-plan M6.9 · e2e 执行面（3.5–7.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ [M6 主分册](m6-calendar-mirror.md) ｜ [M6.7 分册](m6-fork-join-lifecycle.md) ｜ [M6.8 分册](m6-calendar-test-layering.md)
> 契约：[e2e-harness.md](../../proposals/e2e-harness.md)；Proposal [#523](https://github.com/ShiningRay/sebas/issues/523)。
> 期子卡：[#532](https://github.com/ShiningRay/sebas/issues/532)。2026-12-04 Maintainer 裁决 accepted-design 并排期 M6：Q1=A（编译检查进 lint job）、Q2=A（与 #522 并存）、Q3=A（报告 schema:1 手写不进 git）、Q4=A（#86 人工口径不变）。

## 定位

#522 定适配器层测试手段（L1–L4 分层），本子期定全局 e2e 边界与执行面：顶层 `e2e/` 目录承载真实外部服务测试，`spec/` 保持零外部依赖并由静态检查守护，真实凭据只走本地配置与环境变量，机读报告供 gate 引用。**不接入 CI**（真实凭据不进 GitHub），**不改变** #86 的人工验收口径（Q4=A，工具面不取代判读）。

依赖：WP2 / WP3 均前置 WP1（目录、入口与配置契约是两者的地基）；WP2 与 WP3 彼此无依赖可并行。email / telegram 用例不在本期（随 M8.1）。

## M6.9-WP1 e2e 目录、入口与配置契约骨架（1–2 pd）

- 范围：
  1. 顶层 `e2e/` 树按契约 §3 建立：`README.md`（怎么配、怎么跑、怎么写新用例 + 与进程内 `*_e2e_spec.cr` 的命名区别）、`config.example.yaml`（§4 契约，全 provider 默认 `enabled: false`）、`support/`（配置加载、脱敏、清理、报告，Crystal）、`bin/run`（Ruby，与 tools/ 惯例一致）、`cases/`、`reports/`；
  2. `bin/run` 语义：读配置 → 校验凭据存在 → 拼 `crystal spec e2e/cases/<tag>_spec.cr --tag <tag>` → 收集 JUnit XML → 生成报告 → 汇总退出码；支持 `--list` / `--dry-run` / `--report` 与按 provider 选择；
  3. 退出码 0/1/2/3 落契约 §3（含「全未启用 ≠ 绿」的 3 号语义）；
  4. `.gitignore` 追加 `e2e/config.local.yaml` 与 `e2e/reports/`；
  5. 写路径两层防护骨架：`allow_write` 默认 false、`assert_test_scope` 检查目标集合/日历名含 `e2e`/`test`；不读 `~/.sebas` 凭据。
- 交付物：e2e/ 骨架 + bin/run + config.example.yaml + README + gitignore 行 + `--list`/`--dry-run` 输出证据。
- 依赖：无代码级前置。
- 验收：`ruby e2e/bin/run --list` 列出首批三 tag；`--dry-run` 对缺凭据/缺字段/全未启用分别给退出码 2/2/3 并给可操作提示；`git status` 确认 local 配置与 reports 被忽略；仓内无真实凭据值。
- 风险：Crystal spec DSL 在 `e2e/cases/` 下的 require 路径与 `spec_helper` 隔离——用例自带最小 helper，不反向依赖 `spec/`。
- 卡：[#533](https://github.com/ShiningRay/sebas/issues/533)

## M6.9-WP2 静态隔离检查与 CI 接线（1–2 pd）

- 范围：
  1. `tools/tests/e2e/test_spec_hermetic.rb`（跑既有工具层测试入口）四组断言：`spec/**/*.cr` 禁 `LiveHttpTransport.new`；禁 `require` 指向 `e2e/`；URL 字面量主机白名单 {`127.0.0.1`, `::1`, `localhost`, `*.test`, `*.example`, `*.invalid`, `example.com`}，例外须文件内 `# spec-external-ok: <理由>` 标注且输出例外清单；反向断言 `e2e/cases/` 可被 `crystal spec --dry-run` 编译（不执行、不读凭据）；
  2. `Makefile` 新增 `e2e` 目标（`spec` 目标不变，`check` 不含 e2e）；
  3. `.github/scripts/changes_detect.sh`：`e2e/` 不进 `spec` 触发路径、进 `build_relevant` 正则（让 format-check 覆盖 e2e 代码）；
  4. lint job（Q1=A）加 `--dry-run` 编译检查步（复用已装 Crystal，零新增依赖）；
  5. 自证：故意在临时文件加一条 `LiveHttpTransport.new` 与一条外网 URL，检查能红。
- 交付物：hermetic 检查 + Makefile/CI/changes_detect 差异 + 能红证据（临时文件注入，不入库）。
- 依赖：WP1——检查与编译步都指向 `e2e/` 树与 `bin/run --dry-run`。
- 验收：工具层测试入口跑 hermetic 四断言全绿；注入负向样本能红；`changes_detect.sh` 对只改 `e2e/**` 的 diff 判 build_relevant 而不触发 spec；lint job 编译检查在三平台 CI 绿。
- 风险：URL 主机白名单误报——例外标注 + 例外清单输出供 review 抽查；`--dry-run` 在 Windows runner 的行为差异由三平台 CI 实测兜底。
- 卡：[#534](https://github.com/ShiningRay/sebas/issues/534)

## M6.9-WP3 首批 provider 用例与机读报告（1.5–3.5 pd）

- 范围：
  1. 首批三用例（`caldav_spec.cr` / `google_calendar_spec.cr` / `microsoft_graph_spec.cr`，tag `caldav`/`google`/`graph`）按契约 §5 场景表：集合枚举→全量→增量→改期→游标失效重建（CalDAV 写段需 `allow_write`）；OAuth 换 token→events.list→syncToken 增量→410 重建（Google 只读）；client credentials→calendarView/delta→失效重建→todo/lists（Graph 只读）；
  2. 报告落契约 §7：`schema: 1` 手写（不进 git、不抽 schema 文件），含 `git_rev` / `started_at` / `duration_ms` / 逐 provider 计数 / `redactions` / `exit_code`；脱敏硬约束（无 token、无完整邮箱、事件标题原文，账号只记 sha256 前 8 位）；
  3. 无凭据时行为：逐 provider 报「未配置」以退出码 2/3 收束，不假绿；
  4. `e2e/README.md` 补 E.1#9 账户对接说明（哪些 scope、哪些环境变量名）与 `m6-gate.md` 引用口径说明（Q4=A：报告是辅助引用面，#86 人工验收口径不变，真机判读仍按 calendar-live-check.md）。
- 交付物：三用例 + 报告生成与脱敏 + README 补章 + 无凭据 dry 行为证据。
- 依赖：WP1——用例走 `bin/run` 入口与 `support/` 配置契约；与 WP2 无文件交集（可并行）。
- 验收：有凭据环境下三用例真连通过并产出脱敏报告（附报告样例，凭据字段全脱敏）；无凭据环境 `--dry-run` 与实跑均以 2/3 退出并说明；报告经逐字段审查无凭据值。
- 风险：误触生产数据——写用例只操作自建资源 id（create→读→delete），删除前校验资源带本次运行标记扩展属性；API 配额由 `limits.max_api_calls` 封顶。
- 卡：[#535](https://github.com/ShiningRay/sebas/issues/535)

## 依赖链与排期口径

```text
#533 → #534
#533 → #535
（WP2 与 WP3 并行；email/telegram 用例随 M8.1，不在本期）
```

- 三包均随 v0.4.0；不提前开工、不压缩 M6 既有块；v0.4.0 tag 排在本期验收之后，落 M6-W18 独立发版块（M6.8 验收后由 M6-W16 再顺延）。
- 期门禁：调度四条 + `ruby tools/check_docs.rb` FAIL=0；e2e 本身不进 CI、不进 `make check`。
- 周块安排：M6-W16（WP1、WP2，自然工作量 2–4 pd）与 M6-W17（WP3，自然工作量 1.5–3.5 pd），tag 单独占 M6-W18。实际顺延由 B.2 整体重排时确定。
- 与 #86 的关系：本子期只提供工具与机读报告引用面，#86 人工验收口径不变（Q4=A）；真机判读按 [calendar-live-check.md](../../process/calendar-live-check.md)。
