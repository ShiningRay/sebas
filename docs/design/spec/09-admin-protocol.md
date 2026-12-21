# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
  call 路径不再经过任何字符串分派；查询语义、载荷形状与 HTTP 方法不漂移。
  **M10.1-WP4 #1023 写域直调**：49 条写命令 handler 同步直调域执行体，原顶层
  case 整体删除（# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
call_legacy# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
 不复存在）——写域 dispatch 的未知 action 一律
  # design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
invalid# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
，**不得落入破坏性 writer 默认分支**（# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
plugins_write# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
 原_else 默认
  uninstall、# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
recoveries_write# design.md §9 管理面与控制协议

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§8](08-multi-agent.md) ｜ 下一节：[§10](10-security.md)

## 9. 管理面与控制协议

**架构级前置决策：先定通信契约**（旁证 §一.6 教训：没有管理面协议，任何编排面板都接不上——autobot `-p PORT` 只打印不监听的历史教训）。

### 9.1 主线：双入口（NDJSON/IPC TUI + HTTP API）

**入口 A：NDJSON over IPC**（本地 TUI）——复用 autobot 已验证模式（旁证 §一.7，713ed632 已过 spec+Windows 冒烟）：
- 协议：NDJSON 一帧一行、**8MiB 上限、首帧 hello、caps/版本校验**；discovery 文件复用 token；`--ipc auto|unix:PATH|tcp:HOST:PORT`（Windows 下 unix socket 不可用时 fallback `tcp:127.0.0.1`，autobot `--ipc tcp:18791` 已冒烟通过）。
- 优点：本地使用不开网络端口，攻击面小。

**入口 B：HTTP API（带鉴权）**——与**渠道回调面共用同一个 HTTP 监听器**：
- 反正要为回调型账号（企微自建应用/飞书 webhook）开 HTTP 面，管理 API 挂同一端口统一鉴权（旁证 §三.1 建议：管理面与渠道回调可共用一个带鉴权 HTTP 面）。
- 默认 `bind 127.0.0.1`；远程访问建议 Tailscale/SSH tunnel（OpenClaw 同款推荐）；`auth.mode: token | password | tailscale`（OpenClaw 模式集之子集，剔除 none/trusted-proxy——个人平台无需）。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null） |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential` |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel` |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list` 报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read`（只读查看，转录归档；过滤与回放契约见下方「会话查询」）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`chat_type` / `sender` / `subject` 可选；无来源的行不带该键。归档回放对带 `source` 的条目原样透传（口径见 [§6.1](06-session-memory.md)）。
- **已 GC 的归档会话从 `archived_path` 按数组原序全量回放、不带 cursor**，此时传 `after_cursor` 一律 `error_response`。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- **帧信封键不属于业务参数（#896）**：TUI/CLI 的 `client.request` 把载荷平铺进 `{type, id, ...}` 帧顶层，
  服务端把整帧 `data` 当 params——`type`（纯控制键）与 `id`（请求关联键；`approvals.approve|deny` 的审批 id
  与帧 id 同字段是 §9.2 既有约定，`processes.terminate` 用 `process_id` 规避复用是同款教训）不计入
  `accounts.create/update` 的闭集 unknown 校验；信封键也无落盘消费者（account_node/apply_patch 只读白名单键）。
  HTTP 直连不带信封键，行为不变。新增带闭集校验的命令沿用同一豁免，业务参数应避免占用 `type`/`id` 键名。
- `accounts.rotate-credential {channel, account_id, name, source}`（M8.8-WP3 #848）：`name` 只收该渠道/形态
  `required_credential_groups` 内的名字，未知名 `invalid_argument`；`source ∈ {kind:"file",path} / {kind:"env",name} / {kind:"stdin"}`，
  file/env 由 gateway 就地读取；`stdin` 仅本地 CLI，值经 IPC `stdin_value` 可信通道传入，HTTP 载荷含 `stdin_value` 或
  `kind:"stdin"` 一律 400 拒收；旧明文 `secret` 载荷与 CLI 位置参数显式拒绝（v0.6.0 未发布，无兼容分支）。
  已迁移账号（配置只有 `credential_refs`）只写 vault 不改配置；存量明文账号首次 rotate 在同一配置写事务内整组迁
  `credential_refs`——vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚；Q4 缺凭据账号
  首填落 refs（只写 vault 会让重启丢凭据）。回执/日志/错误永不回显凭据值；disabled 账号不启动，重建失败如实报失败。
  CLI：`sebas accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin`。
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），经与 `sebas setup` 扫码分支共用的 `Landing` 落地服务写 vault 与
  `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执 Accepted/Unverified/Duplicate/Rejected/Failed）——
  与 setup/admin 不存在第二条配置写路径。仅 lark/wecom；经 setup 的 data_dir 级排他锁互斥；`--non-interactive`
  不渲染二维码只给 URL；授权未完成不落盘；日志、回执与异常消息不含 secret 与设备码——终端/管理台
  出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
- `accounts.status {channel, account_id}` 只读运行期快照（IPC 查询串/NDJSON、HTTP GET `/api/v1/accounts.status` 同形）：
  - `health` / `bound`：监督体双键只读快照 + 适配器；`disabled` / `parked` 是独立状态，不伪装 `offline`；`missing` = Q4 显式缺凭据账号。
  - `token`：`state ∈ valid / expiring / expired / unknown / not_applicable` + `expires_at`；只读缓存不触发刷新（30 分钟提前刷新缓冲沿用），
    静态凭据渠道（email/Slack 直接持 token）报 `not_applicable`。
  - `rate_limit`：限流器只读桶快照（rate/burst/逐 target tokens/cooling_until），查询不消耗令牌；未建桶 `buckets: []`；无限流器的渠道为 null。
  - `last_error` / `last_success_at`：进程内事件环（容量 20 条/账号，双键独立，不落 SQLite），喂入点为连接（监督体）、token 刷新、
    出站发送、探测（`channels.probe`）；消息脱敏截断，不含堆栈/凭据/原文 payload。
  - `last_event_at`：沿用入站事件记录。
- 查询无副作用：不触发刷新/发送/探测，不写 SQLite，不回显任何凭据值；未绑定运行态 `token` / `rate_limit` 为 null，不伪造空对象；
  gateway 未装配统一 501。`accounts.delete` 注销后清空该账号事件环（限流桶随适配器实例消亡）；CLI 面板 `sebas accounts status <channel>/<account>`。
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道）：lark/wecom/weixin/qqbot/telegram（qqbot 无扫码创建，begin 即报「不支持」；telegram managed 需 gateway 运行且 manager_bot 已配置），AUTH_REQUIRED，
  IPC 查询串与 HTTP POST `/api/v1/onboarding.*` 同形。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
  同语义）。`cancel {attempt_id}` 主动收会话。过期会话在 begin/poll 时惰性清除；网关重启即全部丢失（客户端
  重新 begin）。已知窗口：Landing 原子写与并发 admin 写命令的理论竞态由 Loader 先验兜底，单管理员形态可接受。

契约版本化：协议带版本号与 caps 协商（NDJSON 首帧 hello 已有此机制；HTTP 走 `/api/v1/` 前缀）。TUI 对话帧在 IPC caps 中追加 `tui.subscribe`。

**事件载荷（M6.5-WP2 #265，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §4.1 / §4.2）**：

- `event.transcript.appended`：`{session_key, cursor, role, content, created_at}`；行带来源时附 `source`（与 `sessions.read` 条目同形）。`cursor` 即 `transcripts.id`，严格递增；发出时机为事务提交之后（持锁路径内不发布），因此收到事件再去 `sessions.read` 一定读得到该行。
- `event.approval.requested`：`{id, tool, args, run_id, deadline, deny_only}`，字段与 `approvals.pending` 单项一致（`deadline` 为 RFC3339）；发出时该请求已在 pending 中。
  `deny_only=true` 表示 `args` 未完整展示（见 [command-execution.md](../proposals/command-execution.md) §6.1），
  管理面须收起批准入口，只留拒绝；中心侧同样拒绝批准（`approvals.approve` 返回
  `no pending approval <id>`，pending 保留到超时或被拒绝）。
- `event.approval.decided`：`{id, tool, run_id, approved, reason}`。审批终态是权威来源（`approvals.pending` 只描述当下），事件仅作提示；迟到的批准被拒（deadline 已过）同样发出 `approved=false` 的 decided。
- `event.workflow.started`：`{workflow, event_id, session}`——每次真实 run 启动恰一帧（cron / webhook / event / account 触发与恢复重放同源，`Engine#start` 与 `run_sync` 两路都发）。发出时机在 intent 落库之后：重放/重复投递的同 `event_id` 二次启动不再发，事件与 run 一一对应；sink 抛错只记日志，不波及 run。消费方（概览画布触发器脉冲）按 `workflow` 对应画布触发器节点。
- 事件是旁路：sink 未装配或抛错都不影响事务提交与审计账本。

**TUI 入站与出口（M6.5-WP4 #267，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §2 / §3.1）**：

- `tui.input {client_submission_id, session_key, peer, content}`（认证写命令）：校验 `session_key` 五段为 `agent:<id>:local:tui:<peer>` 且帧内 `peer` 一致，agent 属于当前配置；存在显式 `channel: tui` binding 时还须与之一致（防热换误投）。不满足、选中非 TUI 会话一律 `error_response("tui.input requires the selected tui session")`，**不创建 intent、不入 bus**。无 binding 不再拒绝输入（#571）。
- 幂等与找回：服务端派生 `event_id = tui:<peer>:<client_submission_id>`，以 `tui_submissions` 的唯一键落库；同键同文重发返回既有状态（不会二次入 bus），同键不同文返回 `client_submission_conflict`。同步 `ok_response` 只表示「已入 bus」，终态经 `tui.admission` 或 `tui.submissions.get {peer, client_submission_id}` 取回（`pending → admitted | duplicate | rejected`，另有 `recovery_required`）。
- 冻结会话：提交里同时冻结 `session_key / peer / content`，bus 消费端按冻结的 `session_key` 做 admission，不按热换后的 binding 重新路由；`session_inputs.event_id` 唯一约束负责同事件去重。
- 事务边界：admission 与 `tui_submissions` 状态迁移不在同一事务（前者写调度面、后者写管理面）。若进程在两者之间崩溃，重启重放会得到 `duplicate` 终态；权威事实是 `session_inputs` 是否已有该 `event_id`，`duplicate` 表示「已受理过、不再重复执行」。
- 崩溃恢复：启动时在 bus 消费协程启动之前扫描 `status='pending'` 的提交，投递放在独立 fiber 里按 `created_at` 顺序重投（不阻塞启动——pending 多于 bus 容量时若同步 publish 会把启动挂死）；记录损坏或无法安全重放（`session_key` 不合规、投递异常）时原子转 `recovery_required` 并发布 `tui.admission{status: rejected, reason: recovery_required}`。
- `sessions.ensure {session_key, peer}`（认证写命令）：同样校验 agent 属于当前配置（显式 binding 存在时须一致）后只做 `Lifecycle#touch` 预登记——不写 transcript、不建 intent、不触发 turn；归档会话报错。`sessions.list` 的数据源已含 sessions 表，故预登记的空历史会话可立即列出。
- `tui.output {peer, content, event_id}`：agent `message.send` 经 `src/channels/tui/bridge.cr` 适配器推给订阅了 `events.subscribe` 的连接；`event_id` 取该次发送的幂等键（`message.send:<digest>`，同一条出站只发一次）供前端去重。零 binding 启动时 gateway 打印 `Run sebas setup --config <path>` 与配置示例，不创建空会话、不进入可输入状态。
- 已知偏差：caps 里的 `tui.subscribe` 目前只作协商声明，`EventTap` 按 `events.subscribe` 广播、不做按 caps 的门控（订阅方自行按帧名过滤；`llm.metrics` 是例外，按声明该 capability 的订阅者过滤）；TUI 账号 id 在实现侧固定为 `local`（配置校验允许任意 id，但 `tui.input` 只认 `local:tui` 会话键）。

**TUI 前端（M6.5-WP5 #268，[tui-conversational-console.md](../proposals/tui-conversational-console.md) §6）**：

- 渲染：`src/admin/tui/render.cr` 把状态折成定宽文本行（左栏会话列表 24 列、主区对话流、底部 3 行输入框、状态行），由 `src/admin/tui/backdrop/` 的屏幕后端写屏。宽高 clamp（宽 40–400、高 8–200）；未显式指定宽高时按后端报告的尺寸重排，缩放事件（`Event::Resize`）到达即重绘，不再每 tick 跑 `stty`。宽度口径统一走 `Termisu::UnicodeWidth.grapheme_width` 且**逐字素簇**调用（单字素簇传整串会被饱和成 2 列，emoji 变体、组合附加符、区域旗帜都会算错）；超宽截断加省略号，光标定位到输入行的 caret 列。
- 终端：`src/admin/tui/backdrop/` 分两层。真实 TTY 走 `TerminalScreen`（termisu 0.7.0，MIT、零传递依赖）：raw 模式、备用屏幕、尺寸与缩放、按键解析、括号粘贴与鼠标模式都由 termisu 负责，退出时还原备用屏幕且**不清 scrollback**。非 TTY（重定向、spec 注入的 `IO::Memory`、`TERM` 未设或 `TERM=dumb`）走 `HeadlessScreen`：自写 `Termisu::Renderer` 写字节到注入 IO，按键由 `Backdrop::KeyDecoder` 按字节解码（termisu 的 `Input::Parser` 绑真实 fd，管道上不可用）。termisu 早期可能报 `{0,0}`，任何非正尺寸都先钳到 40×8 再进渲染。客户端读超时只表示「暂时没有帧」，不得当作断开——否则空闲界面会自退。
- 数据流：`sessions.list` 拉列表（倒序）、`sessions.read` 拉历史（每项带 `cursor`）、`transcript.appended` 增量追加；游标断档时客户端立刻 `after_cursor` 对账，另有 5 秒周期 tick 兜底，静默丢失的条目由周期对账补齐、按 `cursor` 去重不重复渲染。
- 输入：只有 `agent:*:local:tui:*` 会话可编辑，其它渠道会话只读并显示「只读：不能从 TUI 向其他渠道会话发言」；Enter 以 `tui.input` 发送（`client_submission_id` 由前端生成），回执只表示已入 bus，终态看 `tui.admission`。控制命令 `/steer <text>`、`/stop`、`/flush` 原样作为输入内容发送，TUI 端零解析（提案 §5.4），由 `gateway.process_message` / `schedule_input` 入口识别。
- 审批问答（M6.5-WP6 #269）：本地卡片集由 `approval.requested` 事件与启动、每个 5 秒周期
  `approvals.pending` 快照共同维护（按 `deadline` 升序；`approval.decided` 或离开 pending 即移除，
  被推迟的卡片在离开 pending 一次前不再弹出）。
- 审批交互：模态期间输入框禁用；`y` 发 `approvals.approve`、`n` 发 `approvals.deny`（`by: "tui"`）、
  `Esc` 推迟当前卡片、`↑↓` 在多张卡片间切换。`approvals.approve|deny` 的审批 id 与 IPC 帧 `id`
  是同一字段，客户端须按审批 id 关联响应。弹层叠在对话流区域之上（左栏可见时不压左栏），光标收在左上角。
- 仅可拒绝（M8.4-WP3 #498）：`deny_only=true` 的卡片提示行换成「参数展示不全，仅可拒绝」，`y`
  与点击批准位都不再发出 `approvals.approve`（状态行提示原因），只有 `n`／`Esc` 有效。
- 键位：`src/admin/tui/keys.cr` 增量解码 ANSI 序列（CSI/SS3：方向键、PgUp/PgDn、Home/End、Delete，含 `1;5A` 这类带修饰参数的写法）与控制字节；缓冲超过 32 字节仍无终结符即丢弃，避免杂散字节无限增长。输入框空时 `q` 退出（只读会话同样生效）、`Ctrl-C` 清空当前输入、`Tab` 收起左栏、`Ctrl-E` 切换事件尾栏（尾栏内容显示在提示行）、`Ctrl-A` 折叠/展开归档分区、`Ctrl-U` 从分身退回上一次的非分身上游会话、`Ctrl-P` 折叠/展开左栏进程分区（M8.5-WP5 #591；原 `Ctrl-P` 的分身回上游移至 `Ctrl-U`）。
- 手动验收：`sebas tui --config <path> [--peer <peer>]` 已是正式入口（M6.5-WP7 #270），
  步骤见 [tui-acceptance.md](../process/tui-acceptance.md)。
- 分区与只读（M6.7-WP4 #413）：左栏按 Active / Fork (running) / Archived 三段呈现，分区由
  `sessions.list` 的 `status`/`kind` 过滤直接表达，不在客户端猜状态：
  - Active = `status ∈ {active, dormant} AND kind != 'fork_child'`；Fork = `kind='fork_child' AND status='active'`
    （逐条标 member 序号，`fork_id` 从会话键反解）；Archived = `status='archived'`，默认折叠、
    只显示计数，`Ctrl-A` 展开/收起。选中项落进 Archived 但用户没手动折叠过时自动展开
    （分身 join 归档只走周期刷新这条路）；手动折叠后再刷新不再擅自展开。
  - 归档与运行中分身一律只读：输入框整体禁用，字符、Backspace/Delete、方向键、Enter 都被拦下；
    控制命令（`/steer`、`/stop`、`/flush`）由 TUI 原样转发、不做解析，因此这里靠输入禁用整体挡住。
  - 只读会话里按 Enter 只把原因写进状态行，输入内容保留不清空。
  - dormant 不是只读，横幅标 `[DORMANT]`；运行中分身横幅标 `[FORK]` 并列出 `fork_id`/`member`。
  - 进程分区（M8.5-WP5 #591）：左栏顶层、跨 agent 全局，折叠态一行 `▸ Processes (N)`，`Ctrl-P` 展开为
    `▾ Processes (N)` 并进入进程焦点。行内六项：来源图标（工具/插件/MCP）、可执行名、owner
    （`null` 显示「（无归属会话）」）、cwd 短形式、已运行时长、状态（`running/idle` 等）。主区详情七项：
    命令行、pid、pgid_or_job、启动时间（RFC3339）、stdout+stderr 字节、超时预算、状态；`t` 弹终止确认，
    `y`/Enter 发 `processes.terminate`，`n`/Esc 取消，批准后等 `process.exited` 再撤行。数据源为
    `processes.list` 快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账；快照失败保留
    旧数据。窄终端折叠优先级：`< 80` 列展开态也只保留计数行且主区不出详情，`80–99` 列最多 3 行，
    `≥ 100` 列 6 行。空登记表只显示 `▸ Processes (0)`，不出空面板。
  - dormant 可逆（M4x-TopicSeg-WP1 #539）：非分身会话的新消息经 `Lifecycle#touch` 翻回 active，`[DORMANT]` 横幅随 `sessions.list` 返回的 status 变化撤下；分身不参与。口径见 [06-session-memory.md](06-session-memory.md) §6.1.1。
  - `event.session.archived` 到达即重排分区、当前选中转只读；`sessions.read` 对归档会话是
    全量回放（不接受 `after_cursor`），因此归档后不再做增量对账。

### 9.3 共享命令服务与 HTTP 对齐（M9.1-WP1 #677）

§9.2 的语义原先只存在于 IPC handler；HTTP 要提供同名路由就必须再写一份，形状必然漂移。
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、
错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `service_response` 把帧送进 `Commands#call`，按 `Result` 回帧；
  认证闸仍在传输层（IPC 侧写命令要求 hello token，读命令匿名，沿用 socket 边界），顺序与 M8 一致。
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名白名单（`Commands::ANONYMOUS_READ`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 注册表 2026-12-20 口径共 63 条）：`agents.list/create/update`、
  `sessions.list/read`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel`
  四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条
  表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一
  `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler`
  子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；
  原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/
  method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：
  18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/
  providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调
  域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的
 原_else 默认 cancel 两处已改显式分支 + invalid，
  故障样例 spec 钉死 spy writer 零调用）；写回执、状态码、错误文案、事件与载荷
  不变（除既定断链修复）。
  HTTP 方法：读 `GET`、写 `POST`；
  例外三条恒为 `POST`：`models.list`、`models.refresh`、`plugins.validate`
  （不得按读写语义推断）。参数来自查询串或 JSON body，`after_cursor` 只在能解析
  为整数时转整数。
- `runs.list` 支持 `state ∈ unfinished|terminal|all`（缺省 `unfinished`，非法值
  HTTP 400 / IPC `error`）；`terminal`/`all` 的条目带 `status` 与 `updated_at`，按后者倒序。
  `runs.replay` 只接已终态 run：`outcome_unknown`、`interrupted`、workflow 未注册、
  effectful 动作缺 `idempotency_key` 均前置拒绝（412/409），通过后按 `:replay:<n>` 递增生成新 run。
- `workflows.run`（手动立即运行，2026-12-20）：`id` 必填，经引擎注册表 `Engine#start`
  立即启动一次 run，`ctx_session` 按 `workflow.agent` 派生（与 cron/bus 触发同点）。
  `event_id` 缺省一次性 `manual:<id>:<hex>`（一次调用一次新 run）；显式传时经
  intent 幂等去重，重复调用不重跑（回执 `status=exists`）。未注册两态分流：
  目录无 `<id>.yaml` 404，文件在但未装载 409（原因与 `workflows.list` 的
  `directory.skipped` 同词表）。成功启动记账本 `run.manual_started`（operator 审计）。
- 恢复写命令（M10-WP4 #832，unattended-recovery.md §10）：`recoveries.resume / retry / skip / cancel`
  四条（写 POST、认证强制）。语义单点在 RecoveryWriteService（与自动派发共用 claim/审计/互斥，
  展示层不直连 SQLite）：`resume` 仅 `waiting_user`（补凭据/信息后显式继续，派发 Attempt 不再弹回）；
  `retry` 适用于 `needs_attention/retry_wait/reconciling`；`skip → skipped`、`cancel → superseded`
  （终态不伪报原 Run 成功，后续不得再自动派发）。Attempt 在途（claimed 被他者持有）一律 409；
  同一 guarded 状态机闭集（§5 TRANSITIONS）与原 Run 账本审计覆盖全部四命令。
- 恢复通知（M10-WP4 #832）：仅在进入 `waiting_user`、无法自动对账、预算耗尽、deadline 风险四类迁移
  通知；同一目标同一原因去重（账本 `recovery.notify` 尾条 reason 比对），状态变化才更新；投递走来源
  会话出站三元组（engine/orchestration 内部会话无外部收件人则仅账本留痕），Delivery 失败只影响通知
  本身，不改变恢复记录与 Run 状态。
- 认证口径（2026-12-16 Maintainer 收紧裁决，随 #853 落地）：匿名白名单 `Commands::ANONYMOUS_READ` 仅 `sessions.list`
  （供控制台连接探针），其余读写命令（含 `agents.list`、`workflows.list`、`workflows.get`、`tools.list`、`skills.list`、`plugins.list`、
  `providers.list`、`commands.list` 等数据面读命令）无 token 一律 401；新增命令默认要 token，显式进白名单才匿名
  （fail-closed）。IPC 侧沿用 socket 边界：写命令要求 hello token，读命令匿名。
- 形状约束：同一命令在两种传输上返回同一份 JSON（`{"sessions":[...],"entries":[...]}`、
  `{"agents":[...]}`、`{"pending":[...]}`、`{"entries":[...]}`、`{"result":...}`），
  由 `spec/admin/service_spec.cr` 在同一用例里同时起 IPC 与 HTTP 断言相等；
  归档会话拒绝 `after_cursor`、`client_submission_conflict` 等语义只此一份实现。
- 组件未装配：`501` + 可读原因（与既有 HTTP 管理面一致），不静默返回空态。
