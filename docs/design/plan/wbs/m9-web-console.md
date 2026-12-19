# M9 WBS：本机 Web Agent 管理台（随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 提案：[web-agent-console.md](../../proposals/web-agent-console.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：#650、#659

## 期目标与口径

- **目标**：本机单用户 Web Agent 管理台——把已在 IPC 落地的管理语义抽成共享命令服务并暴露到 `/api/v1/`，
  再以同源静态资产交付浏览器面板；含 Agent 展示元数据 avatar（#659 并入）。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0；纯文档 / 设计包以评审通过替代命令门禁。
- **周期**：M9.1 八包合计 23–33.5 pd（M9.2 编排写命令四包 9.5–14 pd 另计，见
  [m9-orchestration-write.md](m9-orchestration-write.md)）；周块待 M8 收口后按单人容量重排（见 [B.2](../schedule/weekly.md)），
  本表不预设容量。
- **发版**：原定 milestone 清零后 manual minor 打 tag v0.7.0；2026-12-19 Maintainer 裁决不另发，七个子期成果已随 v0.6.0 发布（见 [14-roadmap.md](../../spec/14-roadmap.md) §14）。
- **设计前置**：全部实现包以 M9.0-WP1 为前置（原生 `blocked_by`）。设计已于 2026-12-11 定稿
  （[#650](https://github.com/ShiningRay/sebas/issues/650#issuecomment-7604629295) /
  [#659](https://github.com/ShiningRay/sebas/issues/659#issuecomment-7604693551) 裁决）；该卡清零后 `blocked_by` 自然解除。

## 包总览

| 包 | 主题 | kind | 估时 | 前置 |
|---|---|---|---|---|
| M9.0-WP1 | Web 管理台设计定稿 | design | — | — |
| M9.1-WP1 | 共享命令服务与 HTTP 接线 | — | 4–6 pd | M9.0-WP1 |
| M9.1-WP2 | 静态资产装配与安全骨架 | — | 3–5 pd | M9.0-WP1 |
| M9.1-WP3 | Agent 展示元数据 avatar | — | 1–1.5 pd | M9.0-WP1、M9.1-WP1 |
| M9.1-WP4 | 只读视图接线 | — | 4–6 pd | M9.1-WP1、M9.1-WP2 |
| M9.1-WP5 | 对话提交与状态找回 | — | 4–5 pd | M9.1-WP1、M9.1-WP2 |
| M9.1-WP6 | 写操作与审批决策 | — | 4–6 pd | M9.1-WP1、M9.1-WP2 |
| M9.1-WP7 | 三平台打包与浏览器端到端验收 | — | 3–4 pd | M9.1-WP4、M9.1-WP5、M9.1-WP6 |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
M9.0-WP1 ─┬─> M9.1-WP1 ─┬─> M9.1-WP3
          │             ├─> M9.1-WP4 ─┐
          │             ├─> M9.1-WP5 ─┼─> M9.1-WP7
          │             └─> M9.1-WP6 ─┘
          └─> M9.1-WP2 ─┬─> M9.1-WP4
                        ├─> M9.1-WP5
                        └─> M9.1-WP6
```

## M9.0-WP1 Web 管理台设计定稿（kind:design）

- **目标**：把 #650 / #659 的讨论收敛成可实现的契约，定稿 §9 的 Q1–Q9。
- **范围**：`docs/design/proposals/web-agent-console.md` 与本文；不改 `src/`。
- **交付物**：定稿候选文档、Q1–Q9 裁决回写与工作包回链（2026-12-11 完成，裁决链接见上）。
- **验收**：Q1–Q9 逐条有裁决结论并回写文档；状态行改为 accepted 并记录裁决链接。
- **估时**：不单独计量（随裁决进行）。

## M9.1-WP1 共享命令服务与 HTTP 接线

- **目标**：建立 `src/admin/service/` 命令服务层，把 agents / sessions / approvals / tui / fork-join / metrics
  六域语义从 IPC handler 抽出，IPC 行为不变，HTTP 新增同名路由。
- **范围**：`src/admin/service/`（新增）、`src/admin/ipc/`（改薄适配）、`src/admin/http/`（新增路由）。
- **交付物**：命令服务层、HTTP 路由与认证口径、两种传输共用的响应形状断言。
- **非目标**：前端页面、静态资产、`agents.get`（明确不新增）。
- **依赖**：M9.0-WP1。
- **验收**：同一命令 IPC 与 HTTP 响应一致；写命令无 token 401；匿名读命令行为不放宽也不收紧；旧 IPC 客户端回归全绿；
  `crystal spec` 覆盖两传输。
- **估时**：4–6 pd。

## M9.1-WP2 静态资产装配与安全骨架

- **目标**：同源提供面板：静态资产编译期嵌入、CSP 与安全头、token 仅内存、SSE 用带 header 的 fetch 流。
- **范围**：`src/admin/http/`（静态路由与头）、`src/admin/service/`（事件流适配）、资产目录与嵌入宏。
- **交付物**：静态路由 + 嵌入产物 + 安全头 + 断线重连与对账骨架。
- **非目标**：具体视图实现；不引入 Node 构建链（Q2 已裁决：零构建）。
- **依赖**：M9.0-WP1。
- **验收**：无 token 时静态页可开、API 401；CSP 生效且无内联脚本；SSE 断线重连按 `after_cursor` 对账；
  资产体积在三平台 release 中记录实测值。
- **估时**：3–5 pd。

## M9.1-WP3 Agent 展示元数据 avatar

- **目标**：落地 `agents.<id>.avatar`：配置 schema、形态校验、IPC / HTTP 暴露。
- **范围**：`src/platform/config/schema.cr`、`src/platform/config/loader.cr`（`validate_agents`）、
  `src/admin/service/` 与 `agents.list` 条目、`spec/`。
- **交付物**：`avatar : String?` 与现算的 `avatar_kind`、校验与错误定位、`agents.list` 字段与 spec。
- **非目标**：TUI 渲染；`agents.create` / `agents.update` 写入（Q9 裁决先只读）；相对路径形态（Q6 裁决不纳入）；
  资源可达性校验；任何持久化。
- **依赖**：M9.0-WP1、M9.1-WP1。
- **验收**：1 字素簇 emoji 与 http/https URL 通过；空串、控制字符、非 http(s)、多字素簇被拒并定位到
  `agents.<id>.avatar`；未设置时 `agents.list` 返回 `null`；热更新后读出值跟随配置；TUI 渲染快照不变。
- **估时**：1–1.5 pd。

## M9.1-WP4 只读视图接线

- **目标**：面板的只读面：Agents（含 avatar 与分类树派生视图）、Sessions（三分区、cursor 增量、归档回放）、
  Fork-Join、Approvals 待决队列。
- **范围**：前端视图与数据层、必要的分页参数；`spec/` 补前端契约的形状断言。
- **交付物**：四组只读视图、归档会话只读与拒绝 `after_cursor` 的前端处理、未暴露字段显式「未暴露」。
- **非目标**：写操作；Calendar / Bindings / Tools 等非首版视图。
- **依赖**：M9.1-WP1、M9.1-WP2。
- **验收**：大 transcript 分页与虚拟滚动阈值有实测值；归档会话只读；`args_complete` 为假时审批只出现 deny；
  窄屏（390 / 320）页面级横向溢出为 0。
- **估时**：4–6 pd。

## M9.1-WP5 对话提交与状态找回

- **目标**：面板内本地对话：提交准入、幂等重发、状态找回、SSE 提示与断线对账。
- **范围**：前端对话视图与提交状态机、`src/admin/service/` 的提交适配。
- **交付物**：提交与重发、`client_submission_conflict` 如实呈现、`submissions.get` 轮询与 SSE 混合策略。
- **非目标**：新 channel 语义；不改 admission 判据。
- **依赖**：M9.1-WP1、M9.1-WP2。
- **验收**：`ok` 只显示「已入 bus」；同键同文重发返回既有状态；同键不同文报冲突；断线重连后无缺口。
- **估时**：4–5 pd。

## M9.1-WP6 写操作与审批决策

- **目标**：面板内写路径：Agent 元数据编辑（`agents.update` 四字段）、New Agent（`agents.create`）、
  审批 approve / deny、Today 日终四操作；avatar 写入随本包放开（若 Q9 裁决为开放）。
- **范围**：前端写表单与校验回显、`src/admin/service/` 写适配、`spec/`。
- **交付物**：四类写操作、失败保留草稿、`agent_id` 不可改的显式拒绝、审批决策与超时口径。
- **非目标**：`agents.delete`；批量导入（#161）；模板治理（#162）。
- **依赖**：M9.1-WP1、M9.1-WP2。
- **验收**：写失败保留用户输入并显示服务端原文错误；`agent_id` 修改被拒；审批决策需 token 且无待决时报错可读；
  日终四操作与 TUI 口径一致。
- **估时**：4–6 pd。

## M9.1-WP7 三平台打包与浏览器端到端验收

- **目标**：收口：release 产物含面板、三平台冒烟、浏览器端到端脚本、文档回写与 CHANGELOG 条目。
- **范围**：`release.yml` 资产与冒烟脚本、e2e 脚本、`docs/design/proposals/web-agent-console.md` 状态行回写。
- **交付物**：三平台产物实测记录、e2e 脚本与报告、文档与实现的偏差回写。
- **非目标**：真机移动端手势验收（原型已列为未验证项，本包只做桌面浏览器）。
- **依赖**：M9.1-WP4、M9.1-WP5、M9.1-WP6。
- **验收**：三平台 release 产物可启动并渲染面板；e2e 在无网络环境跑通；产物体积与启动开销有实测数字。
- **估时**：3–4 pd。

## 与其它期的边界

- M8 的渠道与 MCP 工作不因本期改动语义；本期只从 IPC 抽服务，不改 IPC 协议。
- #159（ContextBuilder 可插拔）、#161（AMF 批量导入）、#162（Agent Template 治理）仍是独立提案，不并入 M9。
- TUI 的 Agent 主轴（#417 / M7.3）是本期信息架构的来源，本期不修改其渲染路径。

## 交付记录

### M9.1-WP1 共享命令服务与 HTTP 接线（#677，2026-12-13）

- 新增 `src/admin/service/{result,sessions,commands}.cr`：`Result`（200/400/404/501 单点）、
  `Sessions.list/read`（过滤解析、缺省 status、归档拒 `after_cursor`）、`Commands`
  （13 条命令表、`AUTH_REQUIRED` 八条写命令、agents/approvals/tui/fork-join/metrics 分派）。
- IPC 改为薄适配：`admin_commands.cr` 删除六域重复实现（429→约 200 行），
  `server.cr` 增 `service_response` 与 `@commands`；setter 同步注入 `Commands`
  （approvals_center / tui_handler / fork_handler / agent_admin + 事件 sink）。
- HTTP 新增 14 条 `/api/v1/` 路由（上表 13 条 + `sessions.ensure` 已在列），
  读命令在 token 闸前分流、写命令闸后；`gateway_admin_faces.cr` 把 IPC 的 `Commands`
  注入 HTTP，保证同一实例。
- 契约回写：`09-admin-protocol.md` 新增 §9.3（命令表、认证口径、形状约束、501 语义）。
- 验证：`spec/admin/service_spec.cr` 五例（agents.list / sessions.list 双传输等形、写命令双传输 401、
  `after_cursor` 非整数双传输同文案、`client_submission_conflict` 双传输同文案）；
  `crystal spec` 全量、`ameba`、`crystal tool format --check`、`check_docs` 全绿。
- 未做（本包范围外）：面板静态资产（M9.1-WP2）、浏览器端到端（M9.1-WP7）。

### M9.1-WP2 静态资产装配与安全骨架（#678，2026-12-13）

- 新增 `src/admin/web/{assets.cr,static/*}`：三个入口编译期嵌入（合计 12,006 B），白名单查表。
- 新增 `src/admin/http/static_routes.cr`：路由分流 + 安全头（CSP/nosniff/no-referrer/X-Frame-Options/no-store）。
- `src/admin/http/server.cr`：`include StaticRoutes`，在 `/hooks`、`/cb`、`/api/v1` 之前分流，其它路径语义不变。
- 前端骨架 `app.js` 导出 `backoffDelay` / `parseSseChunk` / `ReconnectSkeleton`，便于无浏览器环境验证。
- 验证：`spec/admin/web_console_static_spec.cr` 6 例（免 token 开页面、四入口安全头、HEAD/405、404 穿越、
  API 401 边界、资产不变量）；`tools/web_console_reconnect_probe.mjs` 探针输出退避与无缺口对账日志。
- 未做（本包范围外）：业务视图（WP4–WP6）、浏览器端到端（WP7）。

### M9.1-WP3 Agent 展示元数据 avatar（#679，2026-12-13）

- 新增 `src/platform/config/avatar.cr`：`Kind`（emoji/url）、`kind?`、`error?`，
  形态判定与校验单点。
- `src/platform/config/schema.cr`：`AgentConfig#avatar : String?`。
- `src/platform/config/loader.cr`：`validate_avatar` 定位到 `agents.<id>.avatar`；
  控制字符判定放行 ZWJ（Crystal `Char#control?` 的既有口径）。
- `src/admin/service/commands.cr`：`agents.list` 条目新增 `avatar` / `avatar_kind`，未设置为 null。
- 验证：`avatar_spec.cr` 22 例、`avatar_exposure_spec.cr` 3 例、`agent_roster_spec.cr` 不变量 1 例。
- 未做（本包范围外）：`agents.create` / `agents.update` 写入 avatar（随 M9.1-WP6，Q9）、
  相对路径形态（Q6）、可达性校验、TUI 展示（明确不消费）。

### M9.1-WP4 只读视图接线（#680，2026-12-13）

- `src/admin/web/static/{app.js,index.html,app.css}`：Agents（avatar + 分类派生树）、
  Sessions（三分区、cursor 续页、归档整份回放）、Fork-Join（只一级）、Approvals（deny_only 只出 deny）。
- 纯函数导出：`partitionSessions` / `categoryTree` / `approvalActions` / `forkBranches` /
  `paginate` / `windowed` / `fieldState`；常量 `PAGE_SIZE=200`、`VIRTUAL_THRESHOLD=800`。
- `src/admin/service/sessions.cr`：`sessions.read` 增 `limit`（1..1000，非法 400）与
  `has_more` / `next_cursor`；归档回放不受 `limit` 影响。
- `src/admin/service/commands.cr`：`agents.list` 条目显式带 `persona` / `skills` 为 null。
- 实测：`tools/web_console_layout_probe.mjs`（Edge + CDP）给出 390/320/280 溢出 0 与
  200/400/800/1600 条渲染 2.6–7.0 ms / 9.1–12.8 ms（四次实测区间）；夹具 `deny_only` 行只出 deny 按钮。
- 验证：`spec/admin/web_console_views_spec.cr` 6 例（形状 + 分页 + 资产不变量）。
- 未做（本包范围外）：对话提交与状态找回（WP5）、写操作（WP6）、浏览器端到端（WP7）。

### M9.1-WP7 三平台打包与浏览器端到端验收（#683，2026-12-13）

- 产物实测（Windows，`crystal build --release --no-debug`）：`bin/sebas.exe` 9,154,553 B；
  `sebas version` → `sebas 0.6.0 (89e9100)`，子命令 37ms；启动到面板就绪 559ms（3 次 529/559/564 取中位）。
  运行时须 `sqlite3.dll` 与 exe 同目录（`release.yml` 打包步骤已复制）；缺则 `DB::ConnectionRefused`。
- 面板冒烟（release 产物）：`/` 200、4,121 B、五个 DOM 标记齐全；`/assets/app.js`、`/assets/app.css`
  200 且带 CSP/nosniff/X-Frame-Options/Cache-Control；读命令无 token 200、写命令 401、未知 `/api/v1` 401。
- e2e：`tools/web_console_acceptance_probe.mjs`（零依赖、自起夹具、Edge + CDP 真 DOM）四段全过：
  只读面、对话提交（`tui.input` 记录正文并刷新转录）、审批批准（产生 `approvals.approve` 且列表清空）、
  写操作（`agents.update` 只提交显式字段）。
- Linux：Ubuntu 26.04 + Crystal 1.22.3 容器按 `release.yml` 静态链接口径产出 `bin/sebas-linux`
  13,521,616 B；`ldd` 仅余 `libz/libm/libc/libgmp/libssl/libcrypto/libgcc_s/libzstd`；
  裸 `ubuntu:24.04` 容器 `./sebas-linux version` → `sebas 0.6.0 (unknown)`、退出码 0。
  （`unknown` 是容器内构建无 git 元数据所致，与产物无关。）
- macOS：本机无 macOS runner，未实测；`release.yml` 走自托管 `macos-ci`，记为未实测。
- 未做（非目标）：真机移动端手势。

### M9.1-WP6 写操作与审批决策（#682，2026-12-13）

- `src/admin/web/static/app.js`：写面板纯函数 `AGENT_EDIT_FIELDS`、`modelGroups`
  （provider 分组、无斜杠归「其它」）、`agentPatch`（只收显式改动、`agent_id` 变即拒、
  无改动即拒）、`serverErrorText`（error → message → HTTP 码）、`approvalRequest`、
  `todaySections`（按 `today.view` 的 current/tasks/inbox 分组，空组不渲染）、
  `todayActions`（终态无动作）；DOM 侧 `agentForm`/`editingAgentId`/`agentDraft`、
  `renderModelOptions` + `syncModelCustom`、`startEditAgent`/`startCreateAgent`/
  `loadTemplates`/`submitAgentForm`（失败只回显原文并保留草稿）、`decideApproval`
  （行内禁用与原文错误）、Today 面板 `loadToday`/`renderToday`/`dayEnd`。
- `index.html` / `app.css`：`#agent-form` 八字段 + 保存/新建，`#today` 列表与逐条操作、
  行内条件/改期输入；`.form-error`/`.approval-error`/`.today-error` 统一红字提示。
- 后端零改动：写语义全部复用 `Service::Commands` 与 `CommitmentAdmin`；`agent_id` 不可改
  由 `AgentAdmin` 兜底（400 `immutable`），Web 只做前置拦截。
- 验证：`spec/admin/web_console_write_spec.cr` 7 例（真 Store + 真 AgentAdmin + 真 HTTP
  往返：`immutable`、`unknown patch field`、`at least one field`、`unknown agent`、
  `template is required`、无 token 401、无待决 404 `no pending approval`、日终 400/404、
  只改 `display_name` 时 `changed == ["display_name"]` 且 model/tags 不变、资产不变量）；
  `tools/web_console_write_probe.mjs` 16/16。
- 未做（包外）：`agents.delete`、批量导入、模板治理、avatar 写入（Q9 未裁决）、
  浏览器端到端全链（WP7）。

### M9.1-WP5 对话提交与状态找回（#681，2026-12-13）

- `src/admin/web/static/app.js`：`SubmissionTracker`（提交/刷新/快照）、`submissionView`
  （pending 只说「已入 bus」）、`isTuiSession`（五段会话文法）、`newSubmissionId`；
  composer 只在 tui 会话可用，Enter 发送、同键重试复用、冲突不重发。
- `index.html` / `app.css`：composer 区（`composer` / `send` / `submit-status` / `submit-hint`），
  默认禁用；状态色按 `data-tone`（queued/ok/error）。
- 状态找回：pending 期间 1s 轮询 `tui.submissions.get`；SSE 的 `event.tui.admission` 只做
  低延迟提示，权威仍为查询；终态后按 `after_cursor` 对账转录。
- 刷新恢复：`sessionStorage["sebas.pending.<session_key>"]` 存幂等键/正文/状态（不含 token），
  重开页面先找回再以服务端覆盖；400（not found）清快照。
- 实测：`tools/web_console_submission_probe.mjs` 16/16（幂等、冲突、终态、刷新找回、幽灵清理）；
  `tools/web_console_layout_probe.mjs` 真浏览器断言「非 tui 禁用 → tui 可用 → 已入 bus → 已准入」。
- 验证：`spec/admin/web_console_views_spec.cr` 新增提交状态机导出与 composer 默认禁用两例；
  `web_console_static_spec.cr` 的存储不变量改为「localStorage/EventSource 禁用 + sessionStorage
  仅待决快照命名空间 + storage 写入不得带 token」。
- 未做（包外）：写操作（WP6）、浏览器端到端全链（WP7）。
