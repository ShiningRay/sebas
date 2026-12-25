# 本机单用户 Web Agent 管理台

> 状态：**accepted**（2026-12-11 定稿）。
> 提案：[#650](https://github.com/ShiningRay/sebas/issues/650)；§6 的 Agent 展示元数据并入自
> [#659](https://github.com/ShiningRay/sebas/issues/659)（其 Q5 的候选口径「并入本文」已采纳）。
> 排期：M9 · 随 v0.6.0 交付（M9.1 八包合计 23–33.5 pd）；工作包见 [m9-web-console.md](../plan/wbs/m9-web-console.md)。
> 同日 M9.2 编排写命令四包（9.5–14 pd）并入 M9，见 [m9-orchestration-write.md](../plan/wbs/m9-orchestration-write.md)。
> 裁决：[#650 裁决评论](https://github.com/ShiningRay/sebas/issues/650#issuecomment-7604629295)、
> [#659 裁决评论](https://github.com/ShiningRay/sebas/issues/659#issuecomment-7604693551)（2026-12-11，Q1–Q9 全取候选口径）。
> 修订记录：2026-12-10 初稿（合并 #650 正文与 #659 字段定义，并按 prototypes/web-console/ 核对交互口径）；
> 2026-12-11 定稿（accepted-design，回写 Q1–Q9 裁决与工作包回链）；
> 2026-12-13 M9.1 八包全部交付（#677–#683），实测与偏差见 [m9-web-console.md](../plan/wbs/m9-web-console.md) 交付记录；
> 2026-12-15 Q2 修订（Maintainer 裁决）：原型评审后决定新建 web/ 前端子项目（React 19 + Vite +
> TypeScript + Tailwind 4，pnpm），推翻「零构建」；零构建面板仍随网关发布，React 版产物接入
> 编译期嵌入与 CI/release 装 Node 门禁为后续工作（见仓库 web/README.md）。
> 2026-12-17 仓库拆分（Maintainer 裁决）：web/ 前端迁出为独立仓库
> [ShiningRay/sebas-web](https://github.com/ShiningRay/sebas-web)；主仓 CI/release 不装 Node
> 口径不变，构建产物按快照（manifest + sha256）接回编译期嵌入，接线工作包待建；
> 本文历史小节中的 `web/` 自该日起均指 sebas-web 仓。
> 2026-12-19 收尾修订：文中「读命令匿名 / 匿名可读」是定稿时口径，已随 2026-12-16 Maintainer 收紧裁决（#853）废止——
> HTTP 仅 `sessions.list` 匿名，其余读命令一律要求 token；正文保留定稿表述，现行口径以 [09-admin-protocol.md](../spec/09-admin-protocol.md) §9.3 为准。
> 2026-12-19 Q9 写放开（Maintainer 裁决）：`agents.create` / `agents.update` 开放 `avatar`
> 写入（emoji / 绝对 http(s) URL 双形态，校验仍走 `Config::Avatar` 单点；update 空串 = 清除），
> §6「首版不写 avatar」与 §9 Q9「先只读」自该日起失效；同期 `create` 的 `template` 改为可空
> （从零建档，改写 #162 模板语义）。规范口径见 `09-admin-protocol.md` §9.2 Agent 管理行。

## 1 背景与现状

管理面从一开始就是双入口：[spec §9](../spec/09-admin-protocol.md) 定的是「IPC 面向本机 CLI/TUI，HTTP 面面向
回调渠道，未来 Web 面板消费同一 API」。现状是 HTTP 面只接了回调与一部分管理命令，Web 主链路仍全在 IPC：

| 能力域 | HTTP 现状 | 语义落点 |
|---|---|---|
| Agent 列表 / 创建 / 更新 | 未接线，仅 IPC | `src/admin/ipc/server.cr`、`src/admin/ipc/admin_commands.cr`、`src/agents/agent_admin.cr` |
| 会话列表 / 转录增量 / 归档回放 | 未接线（仅生命周期四命令有 HTTP） | `src/admin/ipc/server.cr`、`src/admin/ipc/session_query.cr` |
| 本地对话提交与状态找回 | 未接线，仅 IPC | `src/admin/ipc/admin_commands.cr` |
| 审批待决 / 决策 | 未接线，仅 IPC | `src/admin/ipc/admin_commands.cr` |
| Fork / Join | 未接线，仅 IPC | `src/admin/ipc/server.cr` |
| LLM 运行指标 | 未接线，仅 IPC | `src/admin/ipc/metrics_registry.cr` |
| commitments / projections / scheduling / templates / runs / events | 已接线 | `src/admin/http/`（各域 route 模块） |

这条落差不是「多写几个路由」：会话过滤、归档回放拒绝 `after_cursor`、提交幂等的 `client_submission_conflict`、
审批 `args_complete` 截断只许 deny、归档会话只读——这些语义现在只以 IPC handler 的形参校验与响应构造出现过一次。
前端若各自复刻，管理面就会有两套判定。

### 1.1 为什么现在做

TUI 已覆盖 Agent 主轴与三视图，浏览器里的信息密度与响应式布局是它的短板，而 HTTP 面与鉴权早已存在
（Bearer token、`/api/v1/` 闸、SSE 事件流），差的只是把已有语义搬上去。再拖下去，每新增一条管理命令都要
在 IPC 里再写一份，落差只会变宽。

### 1.2 与 prototypes/web-console/ 的关系

工作区里有一份未入库的纯前端原型（23 视图、全 mock、未连 gateway）。本文从它取的只有**交互口径**：
哪些视图、哪些只读规则、审批与提交怎么如实标注。它是原型，不是契约；它引用的「命令传输层」现状已按
`src/admin/http/server.cr` 与 `src/admin/ipc/` 复核，不以其 mock 为准。

## 2 目标与非目标

**目标**

- 本机单用户 Web 管理台：默认只绑 `127.0.0.1`，复用既有 Bearer 鉴权，远程访问仍靠 SSH tunnel / Tailscale。
- 信息架构继承 TUI 的 Agent 主轴与三个主视图；首版覆盖 Agents / Sessions / Fork-Join / Approvals / Today 与本地对话。
- Web 与 IPC 共用业务语义：同一命令、同一校验、同一响应形状；Web 不是新 channel，不新建状态机。
- 权威状态始终来自持久快照；SSE 只作低延迟提示，断线后按 `after_cursor` 对账。

**非目标**

- 多用户、角色、公网部署、登录会话体系。
- 新的一级存储：avatar 与任何展示元数据都不进 SQLite。
- TUI 渲染路径的任何改动（含 avatar：TUI 明确不消费）。
- 原型里的 Calendar 月历、Accounts 连接渠道向导、Bindings 画布、Workflows / Runs / Triggers / Tools / Skills /
  Plugins / MCP / Metrics / Models / Config / Security 视图的后端接线——属后续提案；本文只保证它们需要的共享
  service 不被新架构挡住。
- 更换 IPC 协议或删改既有 IPC 命令。

## 3 架构：语义单源

### 3.1 三层职责

| 层 | 职责 | 落点 |
|---|---|---|
| 业务层 | 唯一状态源：registry、审批中心、会话存储、bus、配置写路径 | 现有 `src/agents/`、`src/orchestration/`、`src/platform/store/`、`src/bus/` |
| 命令服务层 | 每个命令一个方法：入参校验、认证要求、结果形状、错误码 | **新增** `src/admin/service/` |
| 传输层 | 只做编解码：NDJSON 帧 ↔ 方法、HTTP 请求 ↔ 方法 | `src/admin/ipc/`、`src/admin/http/` |

### 3.2 提取顺序（按域，一次一域）

1. agents：`list` / `create` / `update`（含 §6 avatar 字段的读出）。
2. sessions：`list`（分区与过滤）、`read`（cursor 增量 + 归档回放）。
3. approvals：`pending` / `approve` / `deny`。
4. tui：`input` / `sessions.ensure` / `submissions.get`。
5. fork / join 与 `llm.metrics.snapshot`。

每域落地形态是「方法 + 两个薄适配器」：IPC 侧行为不变，HTTP 侧新增路由。判断标准是同一语义在仓库里
只应有一处实现。

### 3.3 禁止项

- HTTP handler 不得直连 SQLite 或绕过 gateway 装配。
- 不得复制 admission、审批决策、配置写路径中的任何一步。
- 不得为 Web 引入「第二个会话表」或「Web 专用会话状态」。
- 不得在持锁路径同步 publish 事件。

## 4 HTTP 契约

### 4.1 既有路由不动

`/api/v1/` 下已接线的十九组命令（`system.health`、`accounts.list`、`config.reload`、`runs.list`、`runs.get`、
`events`、`sessions.lifecycle` / `dormant` / `archive` / `gc` / `steer`、`templates.list` / `clone`，以及
scheduling、commitments、projections 三组）保持路径、方法与响应形状不变。

### 4.2 新增路由

| 命令 | 方法 | 认证 | 语义来源 |
|---|---|---|---|
| `agents.list` | GET | 匿名 | `AgentRegistry` + 配置真相源 |
| `agents.create` | POST | token | `AgentAdmin#create` |
| `agents.update` | POST | token | `AgentAdmin#update` |
| `sessions.list` | GET | 匿名 | 会话存储 + 分区过滤 |
| `sessions.read` | GET | 匿名 | 转录增量 / 归档回放 |
| `tui.input` | POST | token | 提交准入（admission） |
| `tui.submissions.get` | GET | 匿名 | 提交状态找回 |
| `approvals.pending` | GET | 匿名 | 审批中心 |
| `approvals.approve` / `approvals.deny` | POST | token | 审批中心 |
| `fork` / `join` | POST | token | 分身编排 |
| `llm.metrics.snapshot` | GET | 匿名 | 指标注册表 |

匿名 / 认证的分界照抄 IPC 现状，不新增更严或更松的口径：写命令、提交、审批决策要 token，只读查询匿名。

### 4.3 不新增 agents.get

`agents.get` 在仓库里并不存在，且 [sebas-cli-agent-facing.md](sebas-cli-agent-facing.md) 只把它列为 CLI 的未来命令。
首版用 `agents.list` 的条目承载详情：persona / skills 这类未暴露字段显式返回 `null`，不留空键，
避免 Web 端把「没有」和「未暴露」混为一谈。

### 4.4 命名

沿用点号命令名（与 IPC 同名），不做 RESTful 重写：同一语义在两处必须能被同名词检索到，RESTful 化会让
「IPC 里叫什么」和「HTTP 里叫什么」成为两套心智。旧客户端忽略新路由即可，向后兼容。

## 5 静态资产与安全骨架

### 5.1 同源与嵌入（Q1 嵌入，2026-12-11 已裁决；Q2 2026-12-15 修订为 TS 构建链）

- 静态资产与 API 同源同端口提供，避免 CORS 与第二份鉴权。
- 首选**编译期嵌入**：把构建产物作为静态资源编进二进制，release 包不新增运行时目录依赖，三平台一致。
- 首选**零构建前端**：原生 ES 模块 + `fetch`，不引 Node 构建链。当前 CI 与三平台 release 都不装 Node，
  为一个本地面板引入构建链会让 `make check` 与 release 都多一层依赖；若首版之后确实需要框架，走新提案升级。
- **Q2 修订（2026-12-15，Maintainer 裁决）**：原型评审后决定建 web/ React 子项目
  （React 19 + Vite + TypeScript + Tailwind 4，pnpm），推翻上一条「零构建」口径；上条所述
  零构建面板继续随网关发布，React 版 dist 接入编译期嵌入、CI/release 装 Node 的构建门禁
  为后续工作。2026-12-17 起该子项目拆为独立仓库 ShiningRay/sebas-web，主仓不装 Node，
  产物快照回嵌待建（见文首修订记录）。

**实施补记（M9.1-WP2 #678，2026-12-13）**：

- 路由白名单：`GET /` 与 `GET /index.html` 同一份 HTML，`GET /assets/app.js`、`GET /assets/app.css`；
  其余路径 404（不回落到文件系统），非 `GET`/`HEAD` 返回 405 + `Allow: GET, HEAD`。
- 嵌入方式：`src/admin/web/assets.cr` 在编译期用 `read_file` 把三份资产读进 `FILES` 常量，
  release 包不新增运行时目录；查表即响应，目录穿越没有入口。
- 安全头（四个入口一律带）：CSP `default-src 'self'; script-src 'self'; style-src 'self';
  img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none';
  form-action 'self'; frame-ancestors 'none'`，另加 `X-Content-Type-Options: nosniff`、
  `Referrer-Policy: no-referrer`、`X-Frame-Options: DENY`、`Cache-Control: no-store`。
  CSP 不含 `unsafe-inline` / `unsafe-eval`；HTML 无内联 `<script>`/`<style>`，脚本与样式各一条同源外链。
- 体积实测：编译期嵌入合计 **12,006 B**（`index.html` 1,269 / `app.css` 1,725 / `app.js` 9,012）。
  三平台编入同一份字节；本机 Windows `--release --no-debug` 实测：基线（main `896e9b3`）9,090,238 B →
  本卡 9,108,119 B，增量 17,881 B（+0.20%，其中资产载荷 12,006 B，其余为静态路由与安全头代码）。
- token 处置：只存模块作用域，不进 URL、本地存储或日志；写命令带 `Authorization: Bearer`；
  事件流用带 header 的 `fetch` 读流，模块内不出现 `EventSource`。
- 对账骨架：`after_cursor` 只用于非归档会话；服务端对归档会话回 400
  （`after_cursor is not accepted for archived session …`），骨架据此改走整份回放；
  断线退避 `1000, 2000, 4000, 8000, 16000, 30000` ms，重连后按游标对账一次。
- 证据：`spec/admin/web_console_static_spec.cr` 6 例（真实 HTTP 往返）；
  `tools/web_console_reconnect_probe.mjs`（Node 探针，dev-only，不进 CI 门禁）给出退避序列与
  `42 → 43,44,45` 无缺口对账日志。

### 5.2 token 处置

- token 只由用户手动填入，只存页面内存，刷新即失效重填；不进 URL、不进 `localStorage`、不落日志。
- 写命令一律走 `Authorization: Bearer`；SSE 用带 header 的 `fetch` 流式读取，不用 `EventSource`
  （后者无法设 header，会把 token 逼到 query 上）。

### 5.3 事件流与对账

SSE 只发「有变化」的提示与游标，不承担权威状态：页面加载与重连一律先拉持久快照，再用 `after_cursor` 补齐；
归档会话拒绝 `after_cursor`，只能整份回放。断线重连采用指数退避，重连后必须对账一次。

### 5.4 安全基线

- 静态响应带 CSP（禁内联脚本与外部 CDN）、`X-Content-Type-Options: nosniff`、`Referrer-Policy: no-referrer`。
- 面板只提供本机同源访问，不做 CORS 放开；不改监听地址的默认值。
- 审批 `args_complete` 为假（截断或未知）时前端只允许 deny，按钮态即约束，不只靠后端拒绝。

## 6 Agent 展示元数据 avatar

本节并入自 [#659](https://github.com/ShiningRay/sebas/issues/659)，其 Q1–Q5 对应本文 Q6–Q9，裁决见 §9。

### 6.1 字段

配置层 `agents.<id>.avatar`，单值、可省，形态互斥：

| 形态 | 取值示例 | `avatar_kind` |
|---|---|---|
| emoji 字面量 | `🦊` | `emoji` |
| 绝对 URL（仅 http/https） | `https://example.com/fox.png` | `url` |
| 相对路径 | `agents/main/avatar.png` | `path`（**本期不纳入**，Q6 已裁决） |

未设置时 IPC / HTTP 返回 `null`，前端回落占位（首字母或通用图标）。

### 6.2 校验

- 嗅探顺序：emoji（单字素簇）→ 绝对 URL（`URI.parse` 且 scheme ∈ {http, https}）→ 相对路径。
- 「单字素簇」用标准库 `String#graphemes` / `each_grapheme` 判定，不引入新依赖，也不让 config 层依赖 TUI 宽度库。
- 不校验文件存在与 URL 可达：加载期只判形态合法，资源可用性交前端按需拉取。
- 非法值（空串、控制字符、非 http/https scheme、多于一个字素簇）拒绝加载，错误定位到 `agents.<id>.avatar`。
- 不接受 `data:` URL：大 base64 会把 IPC / HTTP 响应撑大，也绕过传输守卫的形状假设（Q8）。

**实施补记（M9.1-WP3 #679，2026-12-13）**：

- 判定单点：`src/platform/config/avatar.cr` 的 `Config::Avatar.kind?` / `.error?`，
  `Loader#validate_agents`（经 `validate_avatar`）与 `agents.list` 共用，避免「校验放行、
  序列化又算成另一种 kind」。
- emoji 判定：标准库 `String#graphemes.size == 1` + 每个码位落在 emoji 区段表
  （符号/表情/旗帜/变体选择符/ZWJ/肤色修饰），**不校验显示宽度**（Q7）、不引宽度库。
- 实现坑（实测）：Crystal 的 `Char#control?` 把 ZWJ（U+200D）也算控制字符，
  家庭 emoji `👨‍👩‍👧‍👦` 会被误判成含控制字符；`Avatar` 里显式放行 ZWJ。
- URL 判定：`URI.parse` 且 scheme ∈ {http, https}（大小写不敏感）+ host 非空；
  `data:` / `file:` / `javascript:` / 相对路径一律拒绝。不校验可达性。
- 暴露：`agents.list` 条目新增 `avatar`（原文或 null）与 `avatar_kind`
  （`emoji` / `url` / null）；kind 每次读取现算，不进 `AgentInstance`。
  §6.3 的写入范围未变：`agents.create` / `agents.update` 仍不写 avatar（Q9）。
- TUI 不变：`src/admin/tui/` 零改动；`spec/admin/tui/agent_roster_spec.cr` 增加一条不变量
  ——带不带 `avatar`/`avatar_kind`，`AgentRoster.entries` 输出的 `AgentEntry` 逐字段相同。
- 证据：`spec/platform/config/avatar_spec.cr`（22 例：合法/非法矩阵 + 配置校验定位）、
  `spec/admin/avatar_exposure_spec.cr`（3 例：null 双传输一致、emoji/url 分类、热更新换根后跟随）、
  `spec/admin/tui/agent_roster_spec.cr`（16 例，含新增不变量）。

### 6.3 暴露与只读

- `agents.list` 条目增加 `avatar` 与 `avatar_kind`，未设置时均为 `null`。
- `avatar_kind` 读取时现算，**不缓存进 `AgentInstance`**：实例字段只在首建固化、热更新不刷新，把派生值放进去
  必然出现「配置已改、实例未变」的双份状态。
- 首版 `agents.create` / `agents.update` **不写 avatar**（Q9）；写入跟随 §7 的写操作包一并放开。

### 6.4 TUI 不变

TUI 不消费该字段，本次不改 `src/admin/tui/` 任何渲染路径；avatar 的价值在浏览器侧的辨识度。

## 7 交付切片与工作包映射

按垂直切片交付，每一片自身可用：

| 切片 | 内容 | 工作包 | 估时 |
|---|---|---|---|
| 0 设计 | 本文定稿 | M9.0-WP1（kind:design） | — |
| 1 地基 | 命令服务层 + HTTP 新路由 + spec | M9.1-WP1 | 4–6 pd |
| 2 外壳 | 同源静态资产、嵌入、CSP、token、SSE | M9.1-WP2 | 3–5 pd |
| 3 元数据 | avatar 字段与校验、IPC / HTTP 暴露 | M9.1-WP3 | 1–1.5 pd |
| 4 只读 | Agents / Sessions / Fork-Join / Approvals | M9.1-WP4 | 4–6 pd |
| 5 对话 | 提交、幂等重发、状态找回、SSE 对账 | M9.1-WP5 | 4–5 pd |
| 6 写入 | Agent 元数据编辑、New Agent、审批决策、日终 | M9.1-WP6 | 4–6 pd |
| 7 收口 | 三平台打包、浏览器端到端验收、文档回写 | M9.1-WP7 | 3–4 pd |

**实施补记（M9.1-WP4 #680，2026-12-13）**：

- 四组只读面落在同一份 `src/admin/web/static/app.js`（零构建 ES 模块），分区/派生/按钮态
  全部做成纯函数导出，便于无浏览器断言：`partitionSessions`（active / fork / archived，
  与 `sessions.list` 过滤口径一致）、`categoryTree`（category 缺省归「未分类」并排最后）、
  `approvalActions`（`deny_only` 为真时只返回 `deny`）、`forkBranches`（只一级，不递归）、
  `paginate` / `windowed` / `fieldState`。
- 未暴露字段：`agents.list` 条目显式带 `persona: null`、`skills: null`（§4.3），前端按 null
  渲染「未暴露」，不把 null 当空值吞掉。
- Fork-Join 只呈现一级：`sessions.list` 条目不含父会话键，一级归属按 `agent_id` 分组
  （同 agent 的 fork 子会话挂到其根会话下），不做递归展开。
- 分页：`sessions.read` 新增 `limit`（1..1000，非法一律 400，不静默退化全量），返回
  `has_more` 与 `next_cursor`；归档回放不受 `limit` 影响（整份回放是归档的唯一语义）。
- 实测口径（`tools/web_console_layout_probe.mjs`，Edge 159 / CDP 真排版）：390 / 320 / 280
  三档页面级横向溢出均为 0；追加渲染 200 / 400 / 800 / 1600 条，三次实测落在
  2.6–7.0 ms（≤800 条）与 9.1–12.8 ms（1600 条）——1600 条已用掉 55–77% 的一帧预算
  （16.7 ms），故 `PAGE_SIZE=200`、DOM 窗口上限 `VIRTUAL_THRESHOLD=800`。
- 只读约束的运行时抽查：夹具里 `deny_only=true` 的审批行只渲染出 `deny` 一个按钮。

**实施补记（M9.1-WP5 #681，2026-12-13）**：

- 提交面沿用 GatewayTui 的既有语义，不新建 Web 专用状态机：`tui.input` 的 200 只说明
  「已入 bus」，终态（admitted / handled / duplicate / rejected / recovery_required）
  以 `tui.submissions.get` 与 `tui.admission` 事件为准。
- 幂等键 `client_submission_id` 由浏览器生成（`web-<时间36>-<随机36>`），重试复用同一键；
  同键同文返回既有状态且不二次入 bus，同键不同文呈现 `client_submission_conflict` 且不换键重发。
- 刷新恢复：待决快照存 `sessionStorage` 的 `sebas.pending.<session_key>`（只含幂等键、
  正文与状态，**不含 token**；关标签即清），重开页面先按快照找回，再以服务端状态覆盖；
  服务端查不到（400）时清掉本地快照，不伪造状态。
- README/静态不变量随之调整：`localStorage` 与 `EventSource` 仍禁用，`sessionStorage`
  仅允许该命名空间写入，并对「storage 写入带 token」加了文本级否决断言。
- 实测（真浏览器 + 假服务端，`tools/web_console_layout_probe.mjs`）：非 tui 会话 composer
  禁用；tui 会话可发送；发送后状态先为「已入 bus · 等待准入（未完成）」，轮询到 admitted
  后变「已准入」。状态机另有 Node 级探针 `tools/web_console_submission_probe.mjs` 16 项断言
  （幂等重发、冲突、刷新找回、幽灵记录清理）。
- 未做（包外）：写操作与 Agent/日终入口（WP6）、浏览器端到端全链（WP7）。

**实施补记（M9.1-WP6 #682，2026-12-13）**：

- 写路径只做四类，全部复用 `Service::Commands` 既有语义，不新增 Web 专用校验：
  `agents.update`（`display_name` / `model` / `tags` / `persona_file` 四字段）、`agents.create`
  （模板必选，model 按 provider 分组）、`approvals.approve` / `approvals.deny`、
  `today.dayend`（complete / reschedule / narrow / to_inbox）。
- `agent_id` 不可改：前端 `agentPatch` 在提交前拦一次（form 的 `agent_id` 与当前编辑对象不一致
  即报错），服务端 `AgentAdmin` 在补丁含 `agent_id` 时再拒一次（400 `immutable`）——两层都保留，
  不因前端拦到就放松服务端。
- 失败保留草稿：提交失败只把服务端原文写进 `#agent-form-error` / `.approval-error` /
  `.today-error`，不清空输入；成功后才按回执重载并回到该 agent 的编辑态。
- 审批：`approve` / `deny` 需 token；无待决时服务端 404 `no pending approval <id>`，前端
  如实呈现且不伪造成功；超时口径仍完全由 `Approvals::Center` 决定，Web 不自造。
- 会话内审批补记（2026-12-25）：工具 L3 审批的 `run_id` 即 `ctx.session_key`
  （`Executor#irreversible_gate`），故 `SessionsPage` 在转录末尾内联渲染 `run_id` 等于当前会话键的
  待审批卡片（deadline 倒计时、`deny_only` 只拒绝、approve/deny 决策）；不属于当前会话的待审批
  （其他会话或 `processes:<id>` 等非会话 `run_id`）在转录上方提示条列出可跳转或进 `/approvals`，
  会话列表行显示 `⚑ N` 计数，不静默隐藏。复用 `approvals.pending`（共享 `['approvals']` 缓存 +
  SSE `event.approval.*` 失效 + 3s 轮询兜底），不新增 HTTP 路由或后端载荷字段。
- 日终：`reschedule` 需 `new_planned_at`、`narrow` 需 `completion_condition`，缺失在前端拦截
  不发请求；非法 op / 未知承诺由服务端 400 / 404 兜底，错误原文回显。
- avatar 写入仍不开放（Q9 未裁决），§6 的「首版不写 avatar」结论不变。
- 证据：`spec/admin/web_console_write_spec.cr` 7 例（真 Store + 真 AgentAdmin + 真 HTTP 往返：
  `immutable` / `unknown patch field` / `at least one field` / `unknown agent` /
  `template is required` / 401 / 404 / `op` 与承诺校验 / 只改显式字段 / 资产不变量）；
  `tools/web_console_write_probe.mjs` 16/16（model 分组、补丁字段、原文错误优先级、日终映射、
  审批路径）。

合计 23–33.5 pd。**依赖**：切片 1、2 可并行；切片 3 依赖 1；切片 4–6 依赖 1 与 2；切片 7 依赖 4–6。
全部工作包以 M9.0-WP1（本文定稿）为前置，设计未定稿时不可认领。

## 8 与既有契约的关系

| 契约 | 关系 |
|---|---|
| [tui-agent-view.md](tui-agent-view.md) §3.2–§3.4 | Web 与 TUI 共用 `agents.list` 语义与「未暴露字段显式 null」口径，不另立 |
| [agent-category-tags.md](agent-category-tags.md) | 分类树是前端派生视图，本文不引入父子分类字段 |
| [fork-join-lifecycle.md](fork-join-lifecycle.md) §4–§5 | 归档回放整份、Fork 运行中只读，Web 照抄 |
| [tui-conversational-console.md](tui-conversational-console.md) | 提交 `ok` 只表示入 bus；终态看 admission 与 `submissions.get` |
| [spec §9](../spec/09-admin-protocol.md) | Web 消费同一 HTTP API 的既有承诺，本文是其落地 |

## 9 风险与开放问题（2026-12-11 已裁决）

| 编号 | 问题 | 裁决口径（2026-12-11） |
|---|---|---|
| Q1 | 静态资产用编译期嵌入，还是运行时目录 | 嵌入（release 不新增运行时依赖） |
| Q2 | 前端零构建原生 JS，还是 TS 构建链 | 2026-12-11 定零构建；2026-12-15 修订：建 web/ React 构建链子项目（pnpm），零构建面板仍随网关发布；2026-12-17 该子项目拆为独立仓 sebas-web |
| Q3 | 路由命名沿用点号命令名，还是 RESTful | 点号命令名 |
| Q4 | 首版写操作范围 | 含 Agent 编辑 / New Agent / 审批决策 / 日终 |
| Q5 | token 存放 | 仅内存，刷新重填 |
| Q6 | avatar 相对路径是否纳入本期（#659 Q1） | 不纳入，只留 emoji 与 URL |
| Q7 | avatar emoji 是否另校验显示宽度 ≤ 2（#659 Q2） | 不校验，只判 1 字素簇 |
| Q8 | 是否允许 `data:` URL（#659 Q3） | 不允许 |
| Q9 | avatar 是否随本期开放写（#659 Q4） | 先只读，写入口并入切片 6 |

以上九条为 #650 / #659 的候选口径，已由 Maintainer 于 2026-12-11 以 accepted-design 全部接受（裁决评论见文首）。
后续若需改判，走新提案，不回改本文结论。

其他风险：

- 前端与后端同仓演进：切片 4–6 若与 `src/admin/tui/` 改动撞车，以 `src/admin/service/` 为界隔离。
- 归档会话全量回放的大 transcript 在浏览器里有内存风险，分页与虚拟滚动阈值待切片 4 实测后定。
- 三平台打包若因嵌入体积影响 release 资产大小，须在切片 7 记录实测值，不得只写「可接受」。

## 10 验收

- 同一命令的 IPC 与 HTTP 响应形状一致（同一份 spec 断言两种传输）。
- 写命令无 token 一律 401；匿名读命令不因新增路由而收紧既有行为。
- 提交幂等：同键同文重发返回既有状态，同键不同文报 `client_submission_conflict`。
- 归档会话拒绝 `after_cursor`，整份回放；SSE 断线重连后对账补齐无缺口。
- 审批 `args_complete` 为假时只能 deny。
- avatar：非法值被 `validate_agents` 拒绝并定位到 `agents.<id>.avatar`；未设置时 `agents.list` 返回 `null`；
  TUI 渲染快照与改动前一致。
- 三平台 release 产物可启动并渲染面板，浏览器端到端脚本在无网络环境跑通。
