# 外部日历适配器测试分层：进程内假服务与请求形状基线

> 状态：**accepted**（2026-12-04 定稿）；实现排期 M6.8，工作包见 `docs/design/plan/wbs/m6-calendar-test-layering.md`。
> Tracking：[#522](https://github.com/ShiningRay/sebas/issues/522)；[裁决评论](https://github.com/ShiningRay/sebas/issues/522#issuecomment-7410887878)。
> 修订记录：2026-12-04 初稿（Proposal issue #522）；同日 Maintainer 裁决 D1 取「默认全跑」、D3 口径落契约 §10 与 m6-gate 双处，并排期 M6.8，本文按裁决落定正文。
> 本文职责：定义三适配器（CalDAV / Google Calendar / Microsoft Graph）的分层测试基线、各层证据强度口径与「什么不算验证」；不写工作包拆分（见 WBS），不改变 M6.4 真机 round-trip 门禁口径。

## 1. 背景与现状

外部日历/TODO 三适配器已随 M6.2 全部合入 main，共用同一可注入 HTTP 抽象
`HttpTransport`（`src/orchestration/calendar/http_transport.cr`），生产走 `LiveHttpTransport`，spec 注入桩。测试证据现状（2026-12-04 复核）：

- 三份 spec **全部只用录制回放桩**，全仓 `git grep LiveHttpTransport` 在 spec 下零命中，没有任何真实 HTTP 往返：
  - `spec/orchestration/calendar/caldav_adapter_spec.cr`：`RecordedCalDavTransport` 按 `(method, url, body)` 路由回放内联 XML；
  - `spec/orchestration/calendar/google_calendar_adapter_spec.cr`：`RecordedGoogleTransport` 回放内联 JSON；
  - `spec/orchestration/calendar/microsoft_graph_adapter_spec.cr`：`RecordedGraphTransport` 同上。
- 回放桩的 `headers` 虽被记录，但没有任何基线强制断言——客户端把 `Depth: 1` 写成 `Depth: 0`、漏掉 `If-Match`、`Authorization` 形状走样，现有 spec 结构性发现不了。
- 三适配器都标 `experimental_unverified`；真机 round-trip 归 M6.4-WP1（#86，验证装置已随 PR #521 合入），依赖真实只读账户 E.1#9。
- 仓库已有进程内假服务先例：`spec/support/` 下 `FakeImapServer`（TCP 脚本应答、`drop_connections`）、`FakeSmtpServer`、`FakeBotApiServer`（`HTTP::Server` 监听 `127.0.0.1:0` 随机端口 + `wait_until_listening`）。
- CI spec 矩阵为 ubuntu / macos / windows 三平台，无 Docker、无 `services:` 块。

**要解决的真实缺口**：录制回放桩把 HTTP 层整体短路——验证不了请求行、方法、头（`Depth` / `If-Match` / `Prefer` / `Authorization` 形状）、多轮有状态交互（先 PROPFIND 再 REPORT、先改服务端状态再 sync）、以及真实 207 Multi-Status 解析容错。CalDAV 协议最复杂（PROPFIND/REPORT/HEAD + XML + sync-token 状态机），却和线协议最简单的 REST API 用同一种桩，证据强度反而最弱。

## 2. 目标

1. 给三适配器定一条分层测试基线，写进契约文档，并把实现落成可跑的 spec。
2. CalDAV：新增进程内本地服务（`spec/support/fake_caldav_server.cr`），用真实 `LiveHttpTransport` 跑端到端 spec——适配器 ↔ 真实 TCP + HTTP 解析 + XML 往返。
3. Google / Graph：沿用录制回放桩，把回放桩与 fixture 从 spec 内联字符串收敛为受管理文件，并补请求形状断言基线。
4. 文档层面：契约新增「测试分层与证据强度」一节，明确每种 provider 的测试手段、覆盖边界与「什么不算验证」。
5. 三适配器的 `experimental_unverified` 状态**不因本文改变**：进程内假服务与录制回放都不是真机 round-trip，不能替代 #86 的 E.1#9 实测。

## 3. 分层模型（L1–L4）

| 层 | 手段 | 覆盖 | 不覆盖 | 算不算「已验证」 |
|---|---|---|---|---|
| L1 单元 | 纯函数（`IcsParser`、时间语义） | 解析 / 时区 / DST | 任何 I/O | 是（语义层） |
| L2 录制回放 | `HttpTransport` 桩 + fixture | 适配器分支逻辑、请求形状 | 真实 HTTP 解析、服务端状态机 | 否（只算逻辑覆盖） |
| L3 进程内假服务 | 真 `LiveHttpTransport` ↔ `FakeCalDavServer` | CalDAV 线协议、XML 往返、多轮同步 | 服务端真实实现差异、认证/OAuth、provider 特有怪癖 | 否（不算真机） |
| L4 真机 round-trip | #86 E.1#9 真实账户；执行面为顶层 `e2e/` 目录与 `e2e/bin/run`（见 [e2e-harness.md](e2e-harness.md) 与 #523） | 全部 | — | 是（唯一能去 `experimental_unverified`） |

- 口径红线（进 PR 描述与 gate 证据时逐字执行）：
  - L2 通过**不得**写成「已与 Google/Graph 互通」；
  - L3 通过**不得**写成「CalDAV 已验证」，只能写「协议层最小子集通过」；
  - 唯有 L4 能支撑去掉 `experimental_unverified`（M6.4 门禁，口径不变）。
- 新适配器选层判据：**有状态机（游标、多轮、自定义 XML 语义）则至少 L3；无状态 REST 则 L2 即可**。写进契约 §10，后续 JMAP Calendars 等按此执行。
- L3 spec 默认随 `crystal spec` 全跑（D1 裁决）：服务单例、每个 `it` 重置状态；`--tag` 只作本地快速迭代开关，不作 CI 主路径——否则「集成层是否真跑了」又变成需要人肉核对的口径。

## 4. CalDAV：进程内最小服务 + 真实传输

形态：Crystal 进程内 `HTTP::Server`，与 `FakeImapServer` / `FakeBotApiServer` 同模式；**不用 Docker、不引 Python、不依赖外部进程**。

最小实现面（只做 spec 需要的那部分，不做完整 CalDAV）：

| 方法 | 路径 | 行为 |
|---|---|---|
| `PROPFIND` | `Depth: 1` | 返回 `D:multistatus` 集合枚举（`resourcetype`、`displayname`、`supported-calendar-component-set`、`current-user-privilege-set`） |
| `PROPFIND` | `Depth: 0` | 返回能力探测属性（`supported-report-set` 含/不含 `sync-collection`） |
| `REPORT` | `calendar-query` | 按 `comp-filter` 返回资源或只返回 href（测「缺 calendar-data 走 multiget」分支） |
| `REPORT` | `calendar-multiget` | 按请求 href 集合返回 ICS 正文 |
| `REPORT` | `sync-collection` | 有状态：空 token → 全量 + 初始 token；已知 token → 增量 + 新 token；未知/失效 token → 403 `valid-sync-token` / 410 |
| `HEAD` | 资源 | 返回强 `ETag`；带不匹配 `If-Match` → 412 |

服务端可控状态（spec 用来编排多轮场景）：

- `add_calendar` / `remove_calendar`：集合枚举与能力矩阵编排；
- `put_resource` / `delete_resource` / `set_etag`：资源与 ETag 控制；
- `advance_sync_token`：每轮变更生成新 token，旧 token 保留在历史集合用于增量；
- `invalidate_token`：模拟服务端游标过期（触发 `CursorExpiredError` 重建路径）；
- `drop_connections` / `delay_response`：网络闪断与超时（对齐 `FakeImapServer.drop_connections`）；
- `recorded_requests`：断言客户端真实发出的方法与头，不再靠桩里手工判分支。

覆盖的 spec 场景（对标现有录制回放已覆盖的验收项，换成真链路）：

1. `list_collections` 跨集合枚举 + 能力矩阵三值落格；
2. 全量 `calendar-query` + 缺 `calendar-data` 时 multiget 补拉；
3. `sync-collection` 初始同步 → 服务端改资源 → 增量拉取 → 原文无损回放；
4. sync token 失效 → `CursorExpiredError` → 全量重建 → 差集删除；
5. HEAD + `If-Match` 冲突 412 → `ConflictError`；弱 ETag 拒绝；
6. HTTP 层：`Depth` 头、`Authorization` 存在性（不落断言凭据值）、CRLF 注入拦截。

与既有 spec 的关系：保留现有 `RecordedCalDavTransport` 的 spec 不动（快速、无网络层的单元测试）；新增 `caldav_live_transport_spec.cr` 作为集成层。出问题能区分「适配器逻辑错」与「线协议/解析错」。

端口与并发：`TCPServer.new("127.0.0.1", 0)` 取随机端口，`serve` 后等监听就绪（复用 `FakeBotApiServer.wait_until_listening` 写法）；三平台 CI 并行不撞端口。Windows 上 `HTTP::Server` 在 `spec/providers/*` 已有先例。

**Windows fallback（裁决确认）**：WebDAV 自定义动词路由已在 Linux（Crystal 1.22.3）探针实测通过（PROPFIND/REPORT 返回 207、`Depth`/`If-Match` 原值可达、412 分支正常）；Windows 首跑若路由异常，L3 降级为 `--tag` 隔离、仅在 Linux/macOS 跑，Windows 保留 L1/L2，不阻塞整个 M6.8。

## 5. Google / Graph：录制回放 + fixture 外置

不新增 mock 服务（D4 裁决确认）：两家都是无状态 REST + JSON，游标是服务端签发的字符串，客户端只做「存下来、带回去」；真实语义（syncToken 过期、deltaLink 失效、OData 分页）的权威验证点在 #86 真机 round-trip，自造状态机 mock 只增维护面不提证据强度。

具体改动：

1. fixture 从 spec 内联 heredoc 迁到 `spec/fixtures/calendar/google/` 与 `spec/fixtures/calendar/microsoft/`，命名 `<case>.<step>.json`（如 `events_list.page1.json`、`events_delta.expired_410.json`）。fixture 可 diff、可批量更新，spec 文件瘦身（三份 spec 现为 770–829 行）。
2. 回放桩抽到 `spec/support/`（`recorded_google_transport.cr` / `recorded_graph_transport.cr`），供多个 spec 复用；**必须与 spec 文件内的同名类定义同批删除**，否则类重复定义编译失败；注意 `spec_helper` 加载顺序。
3. 补请求形状断言基线：对每个 fixture 回放，同时断言客户端发出的方法、路径、关键查询参数（`syncToken`、`singleEvents`、`calendarView` 时间窗）、关键头（`Authorization`、`Prefer: IdType="ImmutableId"`）与 fixture 记录一致——这是录制回放最值钱的部分，即 **fixture 漂移检测**。
4. fixture 元数据用**每个目录一份 `_meta.json`**（不走首行注释：`.json` 不支持注释，塞注释会逼回放桩加剥离逻辑，破坏「可直接 `JSON.parse` 的纯数据」属性）；记录录制日期、provider API 版本、录制手段（手工构造 / 真机抓取）。本提案不引入自动刷新，只做人工更新流程。

## 6. 文档落点与门禁口径

- `docs/design/proposals/calendar-adapter-contract.md` 新增 §10「测试分层与证据强度」：落 §3 的 L1–L4 表、口径红线与新适配器选层判据。
- `docs/design/review/m6-gate.md`（D3 裁决）：证据口径补两句红线（L2 不得写成已互通、L3 不得写成已验证），使 M6.4 真机证据表与回放/假服务证据不混格。
- 真机验证流程 `docs/design/process/calendar-live-check.md` 的证据写回规则同步引用 §10 口径，避免两处口径漂移。

## 7. 非目标

- 不引 Docker、不引 Radicale、不引任何外部进程或 Python 运行时（与「不新增 Python 脚本」约定一致，也避免 CI 三平台矩阵改造）。
- 不为 Google/Graph 造状态机 mock 服务。
- 不改变适配器的 `experimental_unverified` 状态与 M6.4 门禁口径（#86 / E.1#9 照旧）。
- 不引入 fixture 自动刷新或 nightly 双轨（radicale nightly 可作后续增量，不纳入本次）。

## 8. 已裁决事项（2026-12-04）

| 项 | 裁决 | 依据 |
|---|---|---|
| D1 L3 spec 默认全跑还是 tag 隔离 | **默认全跑**；tag 仅本地开关 | [裁决评论](https://github.com/ShiningRay/sebas/issues/522#issuecomment-7410887878) |
| D2 「已与 Maintainer 确认」的公开留痕 | `tools/accept-proposal` 落裁决评论，标签转 accepted-design | 同上 |
| D3 口径落点 | 契约 §10 与 `m6-gate.md` 双处（M6.8-WP1 承载，见 WBS；真机流程文档同步引用） | 同上 |
| D4 Google/Graph 不造 mock、提案阶段不拆包 | 确认；排期后由 Scribe 拆解为 M6.8 三包 | 同上 |

## 9. 风险与缓解

- **假服务自身正确性（自证问题）**：假服务写错会和适配器一起错。缓解：只实现 spec 需要的最小面；ICS/XML 用官方 RFC 示例或真实服务端抓取样本作 fixture；关键 XML 结构补「已知合规响应」断言。
- **Windows CI**：自定义动词路由 Linux 已实测；Windows 网络栈行为需首跑验证。缓解：§4 的 fallback 裁决（tag 隔离 + 平台裁剪）。
- **spec 时长**：真实 HTTP 往返比纯桩慢。缓解：本地服务只起一次（单例），每个 `it` 重置状态；预估新增 5–10 秒，相对 CI `timeout-minutes: 40` 可忽略。
- **fixture 漂移**：外置 fixture 可能随 API 版本变化过期。缓解：`_meta.json` 记录 `recorded_at` / `api_version` / `source`；人工更新流程。
- **L3 全跑误读为已验证**：缓解：§3 口径红线进契约 §10 与 m6-gate，gate 证据按层分格。

## 10. 验收口径

- `spec/support/fake_caldav_server.cr` 存在且最小面齐备（§4 方法表 + 可控状态）；`caldav_live_transport_spec.cr` 用真实 `LiveHttpTransport` 覆盖 §4 六组场景，默认随 `crystal spec` 全跑，三平台 CI 全绿。
- Google / Graph fixture 全部外置，spec 内不再有内联回放字符串；`recorded_*_transport` 抽到 `spec/support/`；每个 fixture 目录有 `_meta.json`；请求形状断言基线生效（故意改错一个头能红）。
- 契约 §10 与 `m6-gate.md` 口径落地；L2/L3 证据在 m6-gate 证据表里分格，不与 L4 混写。
- 三适配器 `experimental_unverified` 不变；M6.4 门禁口径不变。
