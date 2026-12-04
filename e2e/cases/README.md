# e2e 用例目录（M6.9-WP1 只建骨架）

本目录放**真实外部服务**的端到端用例，文件名为 `<tag>_spec.cr`，与 `e2e/bin/run --tag` 对应：

| 文件 | tag | 依赖 | 交付卡 |
|---|---|---|---|
| `caldav_spec.cr` | `caldav` | 一个真实 CalDAV 服务端 | M6.9-WP3 |
| `google_spec.cr` | `google` | Google OAuth 只读凭据 | M6.9-WP3 |
| `graph_spec.cr` | `graph` | Entra 租户应用（Calendars.Read） | M6.9-WP3 |

> 文件名按 `<tag>_spec.cr` 约定，`bin/run` 直接按 tag 拼路径；提案 §3 里的
> `google_calendar_spec.cr` / `microsoft_graph_spec.cr` 是示意名，实际以本表为准。

## 为什么目录是空的

M6.9-WP1（#533）只交付**执行面骨架**：目录、入口、配置契约与安全默认值。具体 provider 用例归
M6.9-WP3；静态检查（`tools/tests/e2e/`）归 M6.9-WP2。

`e2e/bin/run` 在用例文件缺失时会以**退出码 2** 报「用例尚未交付」，而不是安静地算作 0 例全过——
「没跑」和「跑了且过了」必须能区分开。

## 写新用例时的三条约定

1. 开头 `require "../support/e2e"`，用 `E2E::Env.require_ready!("<tag>")` 先校验配置与凭据，
   让「凭据没配」在用例开始时明确失败。
2. 写远端之前调 `provider.assert_writable!`：`allow_write` 未开或目标不含 `e2e`/`test` 字样都直接拒绝。
3. 每创建一个远端对象就 `E2E::Env.cleanup.register("删除 <id>") { ... }`，用例结束跑 `run_all`；
   断言失败也要走到清理。
