# development-plan M6.8 · 日历适配器测试分层（2–4.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ [M6 主分册](m6-calendar-mirror.md) ｜ [M6.6 基准](m6-runtime-benchmark.md) ｜ [M6.7 分册](m6-fork-join-lifecycle.md)
> 契约：[calendar-test-layering.md](../../proposals/calendar-test-layering.md)；Proposal [#522](https://github.com/ShiningRay/sebas/issues/522)。
> 期子卡：[#527](https://github.com/ShiningRay/sebas/issues/527)。2026-12-04 Maintainer 裁决 accepted-design 并排期 M6：D1 取默认全跑、D3 口径落契约 §10 与 m6-gate 双处。

## 定位

三适配器（CalDAV / Google / Graph）已随 M6.2 合入，但测试证据强度不均：三份 spec 全走录制回放桩、无请求形状基线断言，HTTP 层整体被短路。本期把「测试用哪种手段、覆盖到哪一层」固定为 L1–L4 分层基线，并落成可跑 spec。**不改变** `experimental_unverified` 状态与 M6.4 真机 round-trip 门禁口径——L3 通过不等于真机已验证。

三包无代码级互相依赖：WP1 是纯文档（口径先行），WP2 / WP3 分别只新增与外置 spec 资产，互不触碰同文件。建议按 WP1 → WP2 → WP3 顺序执行（口径先行，证据分格），但不设原生依赖边。

## M6.8-WP1 测试分层契约 §10 与门禁口径回写（0.5–1 pd）

- 范围：
  1. `docs/design/proposals/calendar-adapter-contract.md` 新增 §10「测试分层与证据强度」：L1–L4 表、三条口径红线（L2 不得写成已互通、L3 只写协议层最小子集通过、L4 唯一能去 `experimental_unverified`）、新适配器选层判据（有状态机则至少 L3、无状态 REST 则 L2）；
  2. `docs/design/review/m6-gate.md` 证据口径补红线两句，L2/L3/L4 证据分格说明（现表为三 provider × 九列真机证据，补「回放/假服务证据不混入本表」口径）；
  3. `docs/design/process/calendar-live-check.md` 证据写回规则同步引用 §10，避免口径漂移；
  4. `docs/design/spec/14-roadmap.md` 与 `docs/design/plan/wbs/m6-calendar-mirror.md` 的 M6 期描述按需补一句 M6.8 定位（不展开）。
- 交付物：上述四处文档差异 + `ruby tools/check_docs.rb` FAIL=0。
- 依赖：无。
- 验收：§10 含 L1–L4 表与选层判据；m6-gate 有红线句与分格口径；live-check 引用 §10；check_docs FAIL=0。
- 风险：纯文档包，以「评审通过」替代命令门禁（B.3 纯文档包惯例，须 Maintainer/Verifier 评审留痕）。
- 卡：[#528](https://github.com/ShiningRay/sebas/issues/528)

## M6.8-WP2 CalDAV 进程内假服务与真传输集成 spec（1–2 pd）

- 范围：
  1. `spec/support/fake_caldav_server.cr`：进程内 `HTTP::Server`（`127.0.0.1:0` 随机端口 + 监听就绪等待，复用 `FakeBotApiServer` 写法），最小面：PROPFIND `Depth: 0/1`、REPORT `calendar-query` / `calendar-multiget` / `sync-collection`（含 403 `valid-sync-token` / 410）、HEAD 强 ETag + `If-Match` 412；
  2. 可控状态 API：`add_calendar` / `remove_calendar` / `put_resource` / `delete_resource` / `set_etag` / `advance_sync_token` / `invalidate_token` / `drop_connections` / `delay_response` / `recorded_requests`；
  3. `spec/orchestration/calendar/caldav_live_transport_spec.cr`：真实 `LiveHttpTransport` 覆盖契约 §4 六组场景（集合枚举、query+multiget 补拉、初始同步→增量→回放、token 失效重建、If-Match 412、HTTP 层 Depth/Authorization 存在性/CRLF 注入拦截）；服务单例、每 `it` 重置状态；
  4. 既有 `RecordedCalDavTransport` spec 不动；Windows 首跑路由异常时按裁决降级（tag 隔离 + 平台裁剪），并在 PR 说明。
- 交付物：假服务 + live spec + spec 输出证据（含三平台 CI 绿）。
- 依赖：无代码级前置（`LiveHttpTransport`、`spec/support` 先例均在 main）。
- 验收：六组场景全绿且默认随 `crystal spec` 全跑；`recorded_requests` 能断言真实方法与头（至少断言 `Depth` 与 `Authorization` 存在性，不落凭据值）；CRLF 注入被拦截；全部用例无固定端口、无外部依赖。
- 风险：假服务自证问题（写错与适配器一起错）——XML 用 RFC 示例样本 + 「已知合规响应」断言；spec 时长 +5–10s 属可忽略。
- 卡：[#529](https://github.com/ShiningRay/sebas/issues/529)

## M6.8-WP3 Google/Graph fixture 外置与请求形状基线（0.5–1.5 pd）

- 范围：
  1. fixture 从 spec 内联 heredoc 迁到 `spec/fixtures/calendar/google/` 与 `spec/fixtures/calendar/microsoft/`，命名 `<case>.<step>.json`；每目录一份 `_meta.json`（`recorded_at` / `api_version` / `source`），fixture 保持可直接 `JSON.parse` 的纯数据；
  2. 回放桩抽到 `spec/support/recorded_google_transport.cr` / `recorded_graph_transport.cr`，与 spec 文件内同名类定义**同批删除**（防类重复定义编译失败），核对 `spec_helper` 加载顺序；
  3. 补请求形状断言基线：方法、路径、关键查询参数（`syncToken`、`singleEvents`、`calendarView` 时间窗）、关键头（`Authorization`、`Prefer: IdType="ImmutableId"`）与 fixture 记录一致；基线生效判据 = 故意改错一个头能红（spec 内负向用例或验证记录）；
  4. 三份 spec 文件瘦身后的行数核对（外置后应显著低于 770–829 行现状）。
- 交付物：fixtures 目录 + `_meta.json` + 抽取后的回放桩 + 形状断言 + spec 全绿。
- 依赖：无代码级前置；与 WP2 无文件交集（WP2 只新增 `caldav_live_transport_spec.cr`，不动 Google/Graph spec）。
- 验收：spec 内无内联回放字符串；每个 fixture 目录有 `_meta.json`；形状断言负向用例能红；`crystal spec` 全绿。
- 风险：fixture 迁移遗漏或改名错位导致回放空转——以「每个回放步骤都被命中」断言兜底（桩内未命中即 fail）。
- 卡：[#530](https://github.com/ShiningRay/sebas/issues/530)

## 依赖链与排期口径

```text
（三包无原生依赖边；执行顺序建议 WP1 → WP2 → WP3）
```

- 三包均随 v0.4.0；不提前开工、不压缩 M6 既有块；v0.4.0 tag 排在本期验收之后，落 M6-W18 独立发版块（本分册原定档 M6-W16，2026-12-04 同日追加 M6.9 后再顺延至 W18）。
- 期门禁：调度四条 + `ruby tools/check_docs.rb` FAIL=0；WP1 纯文档包以评审通过替代命令门禁。
- 周块安排：M6-W14（WP1，承接 W13 溢出 0–1）、M6-W15（WP2、WP3，自然工作量 1.5–3.5 pd）；原定档 tag 的 M6-W16 已被 M6.9 两块顶替（见 [m6-e2e-harness.md](m6-e2e-harness.md)），tag 单独占 M6-W18。W14/W15 上限均 ≤5 pd，无新增溢出；实际顺延由 B.2 整体重排时确定。
- 与 M6.4 真机 round-trip 的关系：本期为 L2/L3 证据分层与口径，不替代 #86（E.1#9）真机实测；WP1 口径落地后，m6-gate 证据表按层分格。
