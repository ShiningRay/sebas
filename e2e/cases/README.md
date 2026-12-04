# e2e 用例目录

本目录放**真实外部服务**的端到端用例，文件名为 `<tag>_spec.cr`，与 `e2e/bin/run --tag` 对应：

| 文件 | tag | 依赖 | 写路径 | 交付卡 |
|---|---|---|---|---|
| `caldav_spec.cr` | `caldav` | 一个真实 CalDAV 服务端 | 有（需 `allow_write: true`） | M6.9-WP3 |
| `google_spec.cr` | `google` | Google OAuth 只读凭据 | 无 | M6.9-WP3 |
| `graph_spec.cr` | `graph` | Entra 租户应用（`Calendars.Read`） | 无 | M6.9-WP3 |

> 文件名按 `<tag>_spec.cr` 约定，`bin/run` 直接按 tag 拼路径；提案 §3 里的
> `google_calendar_spec.cr` / `microsoft_graph_spec.cr` 是示意名，实际以本表为准。

## 三个用例各自验什么

- `caldav`：枚举集合、全量/初始 sync-collection、增量、按 ETag 建/改事件（写模式开启时）、
  伪造 sync-token 触发 `CursorExpiredError` 后重建、删除自建事件并确认读不到。
- `google`：`calendarList` 中找到 `calendar_id`、能力矩阵、全量 + `nextSyncToken` 增量、
  伪造 `syncToken` 触发 `CursorExpiredError` 后重建。**不发任何写请求。**
- `graph`：`calendarView` 时间窗 + `deltaLink` 增量、伪造 `$deltatoken` 触发重建；
  `include_todo: false`（VTODO 需 `Tasks.Read`，本用例不开）。**不发任何写请求。**

无凭据时用例在 `require_ready!` 处失败；入口 `bin/run` 更早以退出码 2 拦下，不会把它算成 0 例全过。

## 写用例时的约定

1. 开头 `require "spec"` 与 `require "../support/e2e"`，用 `E2E::Env.require_ready!("<tag>")` 先校验配置与凭据。
2. 写远端之前调 `provider.assert_writable!`：`allow_write` 未开或目标不含 `e2e`/`test` 字样都直接拒绝。
3. 每创建一个远端对象就 `E2E::Env.cleanup.register("删除 <id>") { ... }`，在创建成功后立刻登记；
   断言失败也要走到清理。清理项默认 `required: true`，失败会让 after_suite 置红。
4. 写路径只能操作自建资源；删除前必须校验本次运行标记（UID 前缀 + `X-SEBAS-E2E-RUN`）。
5. 所有外部请求走 `E2E::Http`：按 `limits.max_api_calls` 计数封顶，超限直接失败。
6. 报告用 `E2E::StageLog`（`stage` 计数、`note` 脱敏备注、`finish` 清理并登记）；只有显式设置
   `SEBAS_E2E_CASE_REPORT=<path>` 时才落盘 `schema: 1` 报告。`bin/run --report` 生成的是另一份
   计数报告，二者用途不同，见 `e2e/README.md` 的「报告与门禁引用口径」。
7. 用例顶层（`describe` 之外）不发请求、不读配置：`crystal spec --dry-run` 会执行顶层代码。
