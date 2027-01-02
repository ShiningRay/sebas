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
- HTTP 管理 token 来源（`auth: token`）：非空 `gateway.http.token`（字面量或 `"${SEBAS_HTTP_TOKEN}"`）> 进程环境变量 `SEBAS_HTTP_TOKEN` > `.env` 的 `SEBAS_HTTP_TOKEN`；空白、首尾带空白或含控制字符的 token 校验拒启，全部来源缺失时 API fail-closed 回 401。`config.yaml` 或 `.env` 引起的 token 变更经热更新原子替换（失败保旧），token 不进日志与响应。
- SSE 事件流：`events.subscribe` 推送运行事件（编排 run 进度、账号健康、审批请求）。

**理由**：TUI 本地零端口；HTTP 面是回调账号的必需品，管理 API 搭车零额外暴露；未来 Web 编排面板消费同一 API，无需新协议。

**备选**（列为弃选但保留）：只做其一——只 IPC（无 Web 面板与远程管理能力）或只 HTTP（本地 TUI 也要走网络栈、Windows 防火墙交互）。主线双入口覆盖两者的短板。

### 9.2 契约草案（双入口共用语义，传输不同）

| 域 | 操作 |
|---|---|
| Agent 管理（M7.3-WP1 #429；语义见 [tui-agent-view.md](../proposals/tui-agent-view.md) §4.3） | `agents.list / create / update / import`。`create` 的 `template` **可空**（2026-12-19 Maintainer 裁决，改写 #162 模板语义）：空 = 从零建档（默认 SOUL.md，起步文案与 registry 首建同源），非空 = 克隆该 agent 目录（须含 SOUL.md）；`model` 缺省按「模板 → main」继承，均缺则 400；免模板回执与 `agent.created` 事件的 `template` 字段为空串。`avatar` 写入开放（2026-12-19 Q9 放开，裁决见 [web-agent-console.md](../proposals/web-agent-console.md) §9）：`create` 可选参数、`update` 补丁字段，emoji 单字素簇或绝对 http(s) URL（校验与 `agents.list` 的 `avatar_kind` 同走 `Config::Avatar` 单点）；update 空串/null = 清除（落 YAML null）。`agents.get`（M12.5-WP3 #1057，GET/IPC 同源）入参 `agent_id`，返回 `agents.list` 同结构单条（含 origin/avatar/avatar_kind/persona:`null`/skills:`null`，不含凭据）；未知 id 404 `not_found`（`code=not_found`）。CLI `sebas agents get <id>` 映射 `agent_id`；`sebas agents create <id>` 直接包装实际 M10.5 IPC 字段：`--template`/`--display-name`/`--model`/`--tags`（可重复或逗号）/`--persona-patch`/`--avatar`/`--provider`/`--memory-window`/`--tools-allow`（可重复或逗号）/`--category`/`--agent-id`，不提供 `--persona-file`/`--api-key`，失败由 AgentAdmin 事务回滚、不复制写事务 |
| 账号（M8.8，#846/#847，形状见下方「账号域」） | `accounts.list / get / status / create / update / delete / enable / disable / rotate-credential`。`sebas accounts list`（M12.5-WP3 #1057）保留旧人类 TSV（TTY/`--pretty`），非 TTY/`--json` 经 WP1 Output 输出 `accounts.list` payload JSON（支持 `--jq`/`--verbose`/`--timeout`/0–6 退出码）；无 gateway 时仍按配置列出 `gateway-offline`；不新增 IPC、不输出凭据真值，其他 accounts 子命令保持原入口 |
| 渠道回调 | `POST /cb/<channel>/<account_id>/<path>`（验签→落库→入总线，§5.2） |
| Webhook | `POST /hooks/wake`、`POST /hooks/<name>`（带鉴权，触发 workflow） |
| Webhook 指标（M12.2，契约 [webhook-ingress-security.md](../proposals/webhook-ingress-security.md) §4.6） | `metrics.hooks` 只读命令（`GET /api/v1/metrics.hooks`，IPC/HTTP 同形，须管理面 token；无入参；响应形状、字段与未装配口径见下方「`metrics.hooks`」） |
| 编排 | `workflows.list / get / run / create / update / delete / enable`；`runs.list / get / replay`（账本回放）；`runs.cancel`。写命令写前校验与装载同源、写前查重、写后对账——回执以对账落点为准（M10.4-WP1–WP4，#904–#907；契约 [workflow-write-consistency.md](../proposals/workflow-write-consistency.md)，行为段见本文件「写命令单文件判定同源」等条目） |
| 审批 | `approvals.list / approve / deny`（含 pending 队列、超时策略展示） |
| 对话层命令（M10.6 #946） | `/fork <task> [--count N] [--mode all|any|allSettled] [--deadline 秒] [--role R]`（**斜杠对话命令，非管理命令**——不经 IPC/HTTP 命令面）：elevated 白名单闸、fork_child/在途 turn/归档三态拒绝、直发豁免 L3 审批、异步派发 join 结论回写本会话；判定细则见 [console-fork-command.md](../proposals/console-fork-command.md) §2 |
| 命令面（M8.6，#653） | `commands.list`（HTTP 要求 token——2026-12-16 收紧裁决后不在匿名白名单，IPC 沿用既有读命令口径）：返回注册表 `name/usage/summary/elevated/read_only/channels`，与聊天内 `/help` 同源，供 TUI 补全与渠道注册消费；只读元数据，不含会话内容 |
| 能力面（M9.3，#697） | `tools.list {agent?}`、`skills.list`、`skills.view {name}`（三条 HTTP 均要求 token——2026-12-16 收紧后仅 `sessions.list` 匿名；形状见 [capability-admin-view.md](../proposals/capability-admin-view.md) §3.2–§3.4）：`tools.list`（省略 `agent` 时非 solo 取 `main`、solo 取唯一 agent）报 turn 期真值生效面与 allow 归一化、每工具 `source/side_effect/risk/included/excluded_by?`；`skills.list` 只读技能库（`usage{count,last_activity}`、`stale`、`usage_available`），`skills.view` 直读正文——两者都不写 usage、不过审批门、不受 `tools.allow` 裁剪 |
| MCP Client 只读管理面（M12-WP3 #1018，契约 [mcp-client-wiring.md](../proposals/mcp-client-wiring.md) §8/§11） | `mcp.servers.list`、`mcp.servers.get {server_id}`、`mcp.bridge.tools.list {server_id?}`、`mcp.calls.get {request_id}`（四条 `GET /api/v1/<name>`，均须 token；IPC/HTTP 只做传输适配，同一 JSON）：读当前 generation `RuntimeSnapshot`/Manager；server 状态含 transport/enabled/state/protocol_version/latency_ms/last_error/目录计数/generation；`get` 附安全配置白名单摘要 `config`（transport/enabled/tool_policy/预算/auth 模式与 scopes）与有界脱敏 `discovery_errors`；bridge 工具含 `name/server_id/remote_name/kind/source/risk/replay/side_effect/approval_required/approval_policy/schema_summary/visible/excluded_reason`；calls 返回 `status/duration_ms/error_code/summary{category,bytes,digest,truncated}`；未知 `server_id`/`request_id` 为 404 `not_found`，缺/空/非字符串参数为 400；不直读 SQLite/vault、不为读取主动建立远端连接、无写命令、不含 token/env/URL/完整正文；既有 `mcp.tools.list`/`mcp.tools.call` 保留 Server Facade 语义与认证路径，不属本 registry |
| 记忆（M11.3-WP5，#960） | `memory.list / read / write / status`（五层记忆文件管理面）+ `memory.entries.list`（FTS 索引条目列表/检索）：HTTP `/api/v1/memory.*`，IPC 与 HTTP 同形；读 `GET`、写 `POST`，五条均要求 token，形状与语义见下方「记忆管理面」 |
| 事件流 | `events.subscribe`（SSE / NDJSON 推送，按域过滤） |
| LLM 指标（M7.5 §8） | `llm.metrics.snapshot {session_key}` 只读快照；`event.llm.request.*` 四类事件按 `llm.metrics` capability 过滤后推送 |
| 会话 | `sessions.list / read / segments`（只读查看，转录归档与段视图；过滤与回放契约见下方「会话查询」）；`sessions.search {query, session_key?, agent_id?, limit?, offset?}`（GET `/api/v1/sessions.search`，须 token；形状与摘录口径见 [§6.2](06-session-memory.md)）；`sessions.ensure {session_key, peer}`（TUI 写命令，预登记空历史会话，见 TUI 提案 §2） |
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
| 系统 | `system.health`（进程、SQLite、fiber 概况） |
| 进程（M8.5，#511） | `processes.list {state?, limit?}`（运行中登记 + 最近 50 条已结束）；`processes.terminate {process_id, unattended?}`（受控终止，L3 审批）。两条都**必须带 token**——本域是写/代理域的首个读也认证例外，理由见下方「进程域」 |
| 会话归档事件（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §6） | `event.session.archived`：载荷 `{session_key, kind, fork_id, archived_path, reason}`，`reason ∈ joined / manual / dormant_expired`；Join 事务提交后与 `archive` 出口发出，GC 完成后再发一次（带新 `archived_path`） |
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault，命令永不回显值），契约见 [provider-admin.md](../proposals/provider-admin.md) |
| 模型（M9.5，[models-admin.md](../proposals/models-admin.md)） | `models.list {provider}` / `models.refresh {provider}`（两条均 token 认证，IPC/HTTP 同形）：进程内缓存 600s、键含 `provider` + `base_url`；载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；`refresh` 恒拉取、成功才覆盖；失败显式 `not_found` / `unauthorized` / `unsupported` / `unreachable`，不以空清单冒充；`agents.create` / `agents.update` 写成功后按缓存做软校验，缺失模型回 `warnings` 不阻断（同提案 §6） |
| 配置 | `config.reload`（触发 §11.2 先验后换管线，返回接受/拒绝与原因）；`config.status`（当前配置摘要哈希、最近 reload 结果、restart 类待生效项） |
| TUI 对话（M6.5，[tui-conversational-console.md](../proposals/tui-conversational-console.md)） | `tui.input {client_submission_id, session_key, peer, content}`（认证写命令；固定会话并持久去重）；`tui.submissions.get {peer, client_submission_id}`（找回提交状态）；`tui.admission {event_id, client_submission_id, session_key, status, reason}`（最终接受/拒绝）；`tui.output`、`transcript.appended`（持久 cursor 对账）；`approval.requested/decided`（提示，权威状态走 `approvals.pending`） |

**记忆管理面（M11.3-WP5 #960，契约 [agent-memory-layers.md](../proposals/agent-memory-layers.md) §4.8 / E17）**：

- 五层文件由 `Admin::Service::MemoryService`（`memory.cr` + `memory_support.cr`）实现，FTS 索引条目由 `Admin::Service::MemoryEntriesService`（`memory_entries.cr`）实现，IPC/HTTP 复用同一 `Commands` 执行体； `memory.list / read / status / entries.list` 为 `GET`，`memory.write` 为 `POST`，五条均要求 token（仅 `sessions.list` 匿名）。
- `memory.list {agent_id}` 回 `{agent_id, layers:{soul,memory,user,history,note}, notes:[...]}`： 每层 `{exists, bytes, lines, mtime}`（缺失层 `exists=false`、`bytes/lines=0`、`mtime=null`，mtime 为 UTC RFC3339）， `note` 层另带 `count` 与汇总，`notes` 按日期倒序（每项 `{date, exists, bytes, lines, mtime}`）。
- `memory.read {agent_id, layer, date?}` 回 `{agent_id, layer, date, exists, bytes, sha256, content}`： 缺失层 `content=""`、`sha256` 为空串摘要、不建文件；`note` 必填合法 `date`（`YYYY-MM-DD` 真实日期）， 非 note 层带 `date` 回 400。
- `memory.write {agent_id, layer, content, date?, expected_sha256?}` 只接受 `memory / user / note`； `soul`（归 `agents.*` 发布原语）与 `history`（只由宿主追加）回 403 且不触碰文件。回执 `{agent_id, layer, date, bytes, sha256, filtered, filtered_categories, indexed}`：写 `user` 过 `Agents::Memory::Sensitive` 过滤（credential / identity / contact 三类）只报条数与类别、不回显内容； 写 `note` 落盘即索引（`kind=note`、`key=<agent_id>:<date>`，`indexed=true`）；`expected_sha256` 与磁盘当前 内容不符回 409（匹配才写）；每次成功写记账本 `memory.written`（`run_id=memory:<agent_id>`，载荷 `agent_id / layer / bytes`，note 另带 `date`，不含正文；审计失败只告警不回滚）。
- `memory.status {agent_id}` 回 `inject{enabled,soul,memory,user}`（`Settings.resolve` 生效值）、 `consolidate{enabled,window,idle_after_seconds}`、`history{max_lines,entry_chars}`、 `consolidation{cursor,last_at,blocked_after,inflight,last_result}` 与 `indexed_notes` （`Store#memory_keys("note", "<agent_id>:")` 口径）；`cursor` / `last_at` / `blocked_after` 读 consolidator memo 键，`last_result` 取账本最近一条 `memory.consolidated` / `memory.consolidation_failed` （`{kind, outcome, at, reason, from_id, to_id, messages, duration_ms}`，无则 null），`inflight` 读 consolidator 进程内在途状态。
- `memory.entries.list {agent_id, query?, kind?, limit?, offset?}`：FTS 非会话条目（`memory.save` kind=memory / 每日笔记 kind=note）；无 query 按 rowid 倒序列最新，带 query 走 `Store#search_memory`；note 按 `<agent_id>:` 前缀过滤，agent 须存在（未知 404，缺失/非法 400）；limit 1..100 默认 50、offset ≥0 默认 0，`kind=session` 400；只读无副作用，回 `{agent_id,query,kind,limit,offset,total,truncated,entries:[{kind,key,body}]}`。
- 参数错误 400、未知 agent 404；非法 `agent_id`（`[a-z0-9][a-z0-9_-]*`，≤64 字符）、未知层名与 非法 `date` 均拒绝且不写文件。
- **`memory.search`（内置只读工具，非管理命令，不计入 §9.3 的 85 条命令表）**：入参 `query` 可省略（省略/空白时 枚举最近条目并回 `N indexed memory entries` 总数；带 query 返回 `[kind] key: body 前 120 字符` 行，无结果 回 `(no results)`）与可选 `kind`（空白视为未传）；`Store#search_memory` 按 `kind` 精确过滤并缺省排除 `kind=session`（显式传 `session` 亦为空）；模型侧 `kind=note` 按调用方 `agent_id`（`session_key` 第二段）的 key 前缀 `<agent_id>:` 归属过滤，缺失 `agent_id` 时全部不命中（fail-closed），非 note 行不受过滤；FTS5 语法错误按空结果返回并记 warn。管理面 `memory.entries.list` 复用同一 FTS/归属口径；`memory.save` 的全局 条目不在本期归属收口范围；reception 默认档仍不含 `memory.search`。

**Agent 导入（M11.2-WP3 #938，契约 [agent-manifest-format.md](../proposals/agent-manifest-format.md) §4.4）**：

- **命令与参数**：`agents.import`（HTTP `POST /api/v1/agents.import`，认证口径同其余写命令；
  IPC 与 HTTP 同形）。参数闭集 `manifest` / `path` / `dry_run`（IPC 帧信封键 `type`、`id` 按账号域
  同款豁免）：`manifest` 与 `path` 恰给其一，缺/同给/空值一律 400。`path` 由 gateway 本机读取，
  可为形态 A 目录或形态 B 单 manifest 文件；HTTP 只接受内联 `manifest`，传 `path` 在传输层回 400
  （`invalid_argument: agents.import over HTTP only accepts inline manifest`）。CLI 为
  `sebas agents import <path> [--dry-run]`，需 gateway 运行（经 IPC discovery）；成功向 stdout 打印
  回执 JSON，失败向 stderr 打印 `error: ...` 并退出 1。
- **形态 A / B**：形态 A 取目录直接子文件 `*.yml` / `*.yaml`（按文件名排序，子目录与非 YAML 忽略），
  一文件一份 AMF，文件名（去扩展名）即 id（`id` 可省，出现须等于文件名），目录内无 AMF 文件报错。
  形态 B 为单文件顶层 `amf: v1` + `agents:` 列表，条目继承顶层版本（也可各自显式写 `amf: v1`）
  且每项必须带 `id`；顶层未知键/凭据字段拒整批。
- **批次原子**：解析全部 → 校验全部 → 全部通过才写 `agents.d/<id>.yml` 与 `agents_root/<id>/` →
  一次 reload；任一失败零文件、零目录、零账本落盘，错误逐条汇总（来源 + id + 字段）。
  `dry_run: true` 走完解析与校验并返回回执，不落盘、不写账本、不发事件。校验含字段闭集/版本键/
  人格四选一（`persona_patch` 须配 `template`）、id 词法、批内重复 id、与主配置/`agents.d`/
  `agents_root`/模板库撞名、`template` 解析与 model 继承链（`template` → `main`）、`persona_file` 可读。
  实现口径：`dry_run` 不执行 reload，`provider` 引用存在性等装载级校验在真实导入的 reload 阶段执行，
  失败触发整批回滚（见契约 §4.4 实现偏差记录）。
- **落盘与写回**：写规范化 AMF 到 `agents.d/<id>.yml`（保留 `amf` / `id` / `source` 与配置字段，
  省略 `model` 时补解析值，剥离 `persona` / `persona_file` / `template` / `persona_patch` 创建输入），
  人格发布到 `agents_root/<id>/SOUL.md`；reload 被拒或中途失败回滚本批已写文件与目录。
  `agents.update` 修改 `agents.d` 条目时写回其真相文件（`.yml` 或 `.yaml`），不在主配置新增节点；
  `agents.create` 与导入共用撞名检查，不得同名并存静默覆盖。
- **回执与账本**：回执 `{batch_id, dry_run, imported: [...], agents: [...], count, notice}`
  （`imported` 与 `agents` 同内容）；每项 `{agent_id, id, origin: "agents.d", config_path:
  "agents.d/<id>.yml", source, amf, sha256, model}`；`notice` 提示导入的 Agent 尚未绑定渠道。
  每个导入 Agent 记一条 `agent.imported` 账本，载荷含 `agent_id` / `source` / `origin` / `batch_id` /
  `amf` / `sha256`；账本与回执不含凭据。
- **`agents.list.origin`**：`agents.list` 条目按 id 字典序，每项增 `origin`：`config` 或 `agents.d`
  （主配置整节点覆盖的 `agents.d` 条目与合成默认 `main` 均为 `config`）；其余字段与口径不变。

**会话查询（M6.7，[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §4）**：

- `sessions.list` 支持 `status` / `kind` 两个过滤参数，均可为逗号分隔列表或数组；`*` 表示不限，`!<value>` 表示排除（如 `kind=!fork_child`）；`KINDS` 含 `notice`（如 `kind=notice` 过滤通知收件箱）。
- 事实来源是 sessions 表；只有 transcripts、从未登记过 sessions 行的历史会话按 `active` / `user` 并入结果（与 `Lifecycle#touch` 的缺省值同口径），保证旧库覆盖面不缩水。
- **默认 `status=["active","dormant"]`**：`archived` 须显式列出；非法元素 `error_response` 拒绝。
- `sessions.list` 的 `entries` 每项另带 `fork_id`（仅 `kind='fork_child'` 给所属 fork（如 `fork:abc123`），其余与隐式补入行显式 `null`，不改过滤）；WP2 #1161/WP3 #1162 另带 `sealed_segment_count`（无 sealed 段 0，open 不计）与 `last_sealed_at`（最近 sealed `sealed_at` 或 null），按 `session_key` 聚合 `session_topic_segments` 的 `status='sealed'` COUNT/MAX；隐式行同显式 0/null，IPC/HTTP 同形。
- `sessions.read` 走 SQLite 时返回 transcript id 游标（entries 每项带 `cursor`）并支持 `after_cursor` 对账：只返回 `id > after_cursor` 的行、保持 id 升序；追平后返回空数组而不是报错，非法游标（负数/非整数）`error_response`。游标能力由 M6.5-WP2（#265）落地。
- `sessions.read` 条目在行带来源时（外部渠道入站的 user 行）另带 `source` 对象：`channel` / `account` / `peer` 必有，`conversation_type` / `sender_id` / `thread_id` / `subject` 可选；旧转录的 `chat_type` / `sender` 读兼容并归一后以新键输出，无来源的行不带该键。归档回放对带 `source` 的条目原样透传（历史归档可能仍带旧键名；口径见 [§6.1](06-session-memory.md)）。
- `sessions.list` 的 `entries` 增量带 `source` 与 `last_message`（M11-WP3，#929）：`source` 仅外部 user 会话非空，字段 `channel_type` / `account_id` / `account_name` / `conversation_type` / `conversation_id` / `thread_id` / `title`，非外部会话（internal / hooks / subagent / fork / collaboration / notice）为 `null`；`conversation_type` 取会话行持久化值（首次 `Lifecycle#touch` 取入站 `ConversationTarget`）→ peer 形态分类器 → `unknown`，升级前无事实的存量行投影 `unknown`、不推断不回填。`last_message` 取最近一条转录行的 ≤120 字符预览 / `sender_id` / `at`，无转录为 `null`。`title` 与 `sender.display_name` 读平台名称缓存（M11-WP4，#930：memo 键含渠道 / 账号 / 对话或用户 ID，TTL 24 小时；未命中或过期先回退 `null` 并后台刷新，同键合并，查询失败 10 分钟退避，期间回退 ID）；`account_name` 取账号配置 `display_name`，未配置回退 `account_id`。
- `sessions.read` 的条目在行带 `source` 时另投影 `sender: {id, display_name}`（M11-WP4：`display_name` 读名称缓存，未命中 / 过期 / 失败退避时回退 `null`，调用方展示回退 `sender_id`）；无来源的条目保持旧形状。归档回放同口径。
- **零构建 Web 面板（M11-WP5，#931）**：Sessions 面在既有三分区之外提供 Agent → 账号 → 渠道 → 私聊 / 群聊 分组视图，消费上述 `source` / `last_message` / `sender`；标题缺失回退 `conversation_id`，群聊转录前缀发送者显示名（回退 `sender_id`），外部会话只读提示且 composer 禁用，`source: null` 不进入分组视图。React 面板在 sebas-web 仓单独跟进（只读核对结论见 [review/m11-wp5-sebas-web-consumption.md](../review/m11-wp5-sebas-web-consumption.md)）。
- **已 GC 的归档会话从 `archived_path` 回放、不带 cursor**：v1 旧裸数组整份 transcripts 原序回放；v2 信封（M12.10-WP2 #1169：`schema_version=2`/`session_key`/`transcripts` 旧字段+id 映射/`segments` 12 字段闭集）按段视图优先回放（段摘要 + 按 transcript id 定位段范围原文；`SessionArchive.read_archive` 与 `replay_segments`/`replay_segment`），无 open 段标记；非法/缺必填仍 `ArchiveUnavailable`；v1/空 segments 显式标记无段信息；传 `after_cursor` 或 `segment_seq` 一律 `error_response`。
- **段视图（M12.10-WP1 #1168，契约 [session-segment-view.md](../proposals/session-segment-view.md) §4）**：`sessions.segments`（GET `/api/v1/sessions.segments`，须 token、不进匿名白名单，IPC/HTTP 同形）入参 `session_key` + `limit?`（1..1000，缺省 20）；回 `sealed[]`（字段闭集 `segment_id`/`seq`/`topic_title`/`summary_text`/`summary_tokens`/`has_open_items`/`created_at`/`sealed_at`/`first_transcript_id`/`last_transcript_id`/`transcript_count`，按 seq 倒序）与 `open` 标记 `{seq, first_transcript_id}` 或 `null`（另取、不受 limit 影响）；`fork_child`、无段/不存在会话、已归档只剩 sealed 段均按退化路径返回空数组/无 open，不报错。
  `sessions.read` 可选 `segment_seq`（正整数；不存在/非法 400 `invalid_request`，不静默退化 raw）：先按段范围夹取 transcripts 再应用 `after_cursor`（段内续页、`next_cursor` 落段内；游标低于段首夹到段首前一位），不传 `segment_seq` 时 raw 路径行为不变；归档回放不接受 `segment_seq`（同 `after_cursor` 口径）；取数原语与模型工具共用，模型工具仍限当前会话 `scope_denied`。WP3 #1170 验收与当时实际 84 条 manifest 基线（WP4 #1058 合入 `messages.send` 后为 85；issue 旧口径 68 条已过时）见 `m12-gate.md` §14。
- **`sessions.search`（M11.5-WP4 #974，契约 [transcript-full-text-search.md](../proposals/transcript-full-text-search.md) §4.4）**：`GET /api/v1/sessions.search`，须 token、不进匿名白名单；IPC 与 HTTP 同形；只读（不落账本、不触发 hook、不写 transcript / `transcript.appended`）。
  入参 `query`（必填、非空白、≤200 字符）、`session_key`（可选精确）、`agent_id`（可选，会话键第二段）、`limit`（1–100，默认 20）、`offset`（≥0，默认 0）；两范围同时给出取交集；非法参数（缺失/空白/超长/类型错/越界）统一 400 `error_response`，不静默回退默认。
  出参 `query` / `scope`（`{session_key, agent_id}`，未限定字段为 `null`）/ `indexed_through`（memo 游标 id，`id ≤ indexed_through` 已处理）/ `truncated`（以 `limit+1` 探测当前页之后仍有命中）。
  `matches[]` 每项含 `cursor`（`transcripts.id`）、`session_key`、`agent_id`、`session_kind` / `session_status`（取 `sessions` 表，无行 `null`）、`role`、`created_at`、`source`（有来源时与 `sessions.read` 的 `source` 同形，无则省略）、`excerpt`。
  摘录以首个命中短语在原文中的首次出现位置为中心取 ≤300 字符窗口（含省略号时总长不超 300），截断侧标 `…`，定位不到取正文头部；查询经 `SearchText.to_match` 规范化，范围与真值校验由 `Store#search_transcripts` 兜底（行缺失/会话不符/越范围丢弃并 WARN）。

**进程域（M8.5，#511）**：

- **Q2=A 例外：读也认证**。进程登记表含 pid、命令行与 owner，等同本机运维面；admin socket 只证明本机可达，不证明身份，故 `processes.list` 与 `processes.terminate` 一样要求 token。这是「只读口令免 token」集合里唯一的显式例外，新增读命令不得照此类推。
- `processes.list {state?, limit?}`：`state` 只接受单值 `running` / `terminating`，其他值 `error_response`（不做模糊匹配）；`limit` 缺省 100、钳制在 1–200。返回 `{processes: [...], finished: [...]}`，`finished` 是最近 50 条已结束记录的环形窗口、最新在前。
- `processes.terminate {process_id, unattended?}`：字段名是 `process_id` 而非 `id`——帧信封的 `id` 是请求关联键（客户端按载荷 `id` 匹配回包），复用会导致响应错位。走 `Approvals::Center` 的 L3 审批，`reuse_memo: false`（同一进程重复终止仍需重新批）。**`args_summary` 由服务端从登记表构造**（`terminate <id> source=<source> pid=<pid> <command>`），不接受客户端传命令行——memo key 含 `args_summary` 摘要，客户端可控文本等于可伪造他人的审批决策。
- 返回 `status ∈ exited / already_exited / terminating / not_found`；超时未退按 `terminating` 如实返回，不谎报已结束。
- 事件 `process.started` / `process.exited` 经 `events.subscribe` 旁路推送，载荷只含 `{id, source, pid, command, owner?, started_at}` 与 `{id, source, command, exit_code, duration_ms, reason}`——**不含 stdout / stderr / output**；publish 失败只记日志，不影响登记与终止。`command` 同样按 512 字符截断。

**账号域（M8.8，#846/#847/#848，契约 [accounts-admin-write.md](../proposals/accounts-admin-write.md) §4/§5）**：

- 管理渠道为 `email / wecom / lark / slack / telegram`（2026-12-23 纳入 Telegram；`tui` 不在管理面）。Telegram 的 `accounts.get` 另回 `bot_username` / `api_base_url`（未配置为 `null`），`accounts.list` 的 `address` 取 `bot_username`；`accounts.update` 仅写 `bot_username` / `api_base_url`；Telegram `accounts.create` 额外接受一次性 `bot_token`（认证 HTTP
  请求体，先写 vault 再落 `credential_refs.bot_token`，失败回滚 vault 快照，回执/日志/配置不回显或落明文），成功触发热更新/重建；
  凭据轮换仍只走 source-only `rotate-credential`（旧直写 `bot_token` 首次 rotate 迁入 `credential_refs` 并从配置移除）。
- 身份定位一律 `(channel, account_id)` 双键；身份字段不可改，凭据只走 `rotate-credential`（source-only，M8.8-WP3），
  enable/disable 写配置开关经热更新管线生效；写命令要求 token，读命令匿名口径随 2026-12-16 收紧裁决（§9.1 表外不再假设匿名读）。
- 账号可选纯展示别名 `display_name`（M11-WP4，#930）：所有渠道账号可省，最长 80 字符，空白值由 Loader 拒绝；不参与路由与会话键；`accounts.list` / `accounts.get` 回执返回、`accounts.create` / `accounts.update` 可写，`update` 传空串或 `null` 清除并触发热更新。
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
- `sebas accounts create --qr <channel>/<account_id> [--agent <agent_id>] [--yes]`（M8.8-WP4 #849；`--agent` 缺省
  `main`，与 setup 的缺省一致，配置无该 agent 时合并校验拒绝）：lark/wecom/weixin 由本地 CLI 驱动 onboarding
  `Flow` 取得扫码凭据（设备码/轮询全内存态），dingtalk/telegram 的扫码会话驻 gateway，CLI 经 onboarding IPC
  委托（`GatewayQr`：`onboarding.begin/poll/verify/cancel`；gateway 未运行时先提示启动 gateway 或手工凭据配置，
  不静默失败；telegram 还需 manager_bot）；qqbot 提示网页创建（无扫码）。两条路径最终都经与 `sebas setup` 扫码分支
  共用的 `Landing` 落地服务写 vault 与 `credential_refs`（先 vault 后配置、失败按引用回滚、五态回执
  Accepted/Unverified/Duplicate/Rejected/Failed）——与 setup/admin 不存在第二条配置写路径。本地 Flow 经 setup 的
  data_dir 级排他锁互斥；`--non-interactive` 不渲染二维码只给 URL；授权未完成不落盘；本地 Flow 遇平台要求的
  4–8 位验证码时交互终端从 stdin 读取、非交互终端取消并按失败退出；日志、回执与异常消息不含 secret 与设备码——
  终端/管理台出于扫码目的展示 `verification_url` 本身（企微该 URL 即二维码载荷、内嵌 `scode`，见
  [10-security.md](10-security.md) §10.5 的重放面口径）。鉴权、幂等形状跟 accounts.create
  （[accounts-admin-write.md](../proposals/accounts-admin-write.md) §7）。
  同账号 id 但凭据不同时交互式询问是否覆盖；确认后 `Landing#land(overwrite: true)` 覆盖 vault/配置且不新增账号
  （另一账号占用同一应用仍拒绝），并触发 gateway `config.reload` 同步重载；非交互必须显式 `--yes`。gateway
  委托渠道由 `onboarding.poll {attempt_id, overwrite: true}` 确认（`overwrite_required` 状态等确认），迁移后
  QQ 适配器按新凭据摘旧建新；`--yes` 可跳过本地/GatewayQr 的询问。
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
- `onboarding.begin / onboarding.poll / onboarding.cancel / onboarding.verify`（Web 扫码接线，#867；M10.2-WP1 #875 加 verify、M10.2-WP8 #882 扩三渠道、M10.3-WP5 #891 加 dingtalk）：lark/wecom/weixin/qqbot/telegram/dingtalk（qqbot 支持扫码绑定已有机器人取回 AppID/AppSecret，不支持 verify；telegram managed 需 gateway 运行且 manager_bot 已配置；dingtalk 走设备授权），AUTH_REQUIRED，
  IPC（`sebas accounts create --qr` 的 dingtalk/telegram 分流与管理台）与 HTTP POST `/api/v1/onboarding.*` 同形、共用同一 `Commands` 与 `OnboardingService` 语义。会话与 device_code 全程驻网关内存，web 只拿
  `verification_url`（扫码必需的展示件；企微该 URL 内嵌 `scode`，重放面口径见
  [10-security.md](10-security.md) §10.5）与轮询态；**凭据与设备码不出网关**。`begin {channel, account_id, agent_id?}`
  （agent 缺省 `main`，#866 同口径）回 `{attempt_id, channel, platform, verification_url, qr_matrix, interval,
  expires_in}`（`qr_matrix` 为 01 行矩阵渲染辅助，`verification_url` 才是规范事实）；
  同渠道单活，新 begin 使旧 attempt 失效。`poll {attempt_id, overwrite?}` 推进一步回
  `{status: waiting|slow_down|denied|expired|failed|accepted|unverified|duplicate|rejected|overwrite_required, ...}`——authorized
  时同步经 `Landing` 落地（唯一扫码写路径，#692 §7；经 Setup::Lock 与 CLI setup/扫码互斥）并回五态回执 +
  `restart_required`/`degraded`（落地成功后热生效）。同账号异凭据先回 `overwrite_required` 保留已授权 attempt；
  `poll {attempt_id, overwrite: true}` 才覆盖并继续落地。provider 异常按 `failed` 收会话（与 CLI Flow fail-fast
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
- CLI 全局配置（#1126）：`sebas [--config <path>] <command> ...`（`-c` 为别名）可放在
  gateway/tui/setup/accounts/mcp/plugin 子命令前；同时给全局与命令内 `--config`/`-c` 时命令内优先，
  未给时回退全局。缺值或后随 `-` 开头的选项时报 `option --config requires a value` 并退出 1。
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
本版把六域（agents / sessions / approvals / tui / fork-join / llm.metrics）的校验、缺省值、错误文案与载荷形状收敛到 `src/admin/service/`（`Result` + `Sessions` + `Commands`），两个传输只做编解码：

- IPC：`src/admin/ipc/server.cr` 的 `dispatch` 入口先按 `Commands.known?` 分流到 `registry_response`：
  所有 `REGISTRY` 命令经 `service_response` 调 `Commands#call`，认证由 `Commands.auth_required?` 单源决定
  （仅 `anonymous?` 的 `sessions.list` 匿名，其余须 `hello` token）。未认证回 `ok:false` 与认证提示；
  业务非 2xx 错误帧在保留 `ok/error` 的同时附 `status` 字段与 handler 结构化 payload。
- 错误帧可选机器可读 `code`（M12.5-WP3 #1057；`ok=false` 与 `error` 文案保持兼容）：稳定类别 `unauthorized`、`invalid_request`、`not_found`、`conflict`、`precondition_failed`、`unavailable`、`internal_error`；P1 新命令必带，`Result.invalid/unavailable` 与认证错误按确定类别带出，旧 `Result.failure` 未显式归类保持无 `code`；IPC 认证错误只增 `code=unauthorized`，不改认证闸/握手；HTTP 响应形状不变（仍只 `{"error":...}`，不附 `code`）。
  CLI ExitMapper 优先读 `code`（`unauthorized`→4、`not_found`→5），旧帧无 `code` 仍只认认证文案/既有显式 not-found 精确登记，不做其它文案启发式匹配（P0 不升格）。
  范围外的 IPC 专有帧（`templates.*`、生命周期、调度/承诺/视图、`commands.list` 斜杠表、
  `events.subscribe` 等）仍走各自专用分支与既有认证规则。
  （#1136：修复前 IPC 遗留 `case` 曾漏接 33 条 registry 命令且读分支绕过认证闸，现已单源化并补
  真实 socket 回归测试；新 handler 编译进二进制后生效，非运行时热加载。）
- HTTP：`Admin::HTTP::Server` 持有**同一个** `Commands` 实例（gateway 装配时注入），
  匿名判定（registry 各 handler 的 `anonymous?`，仅 `sessions.list`）在 token 闸之前分流，其余读写命令一律在闸后；
  `Commands.auth_required?` 是唯一认证口径（2026-12-16 收紧裁决，随 #853 落地）。
- 命令表（点号命名，不做 RESTful 资源化；`Commands::COMMANDS` 由 registry 派生，84 条表征基线）：`agents.list/get/create/update/import`、`sessions.list/read/search/segments`、`approvals.pending/approve/deny`、`tui.input`、`tui.submissions.get`、
  `sessions.ensure`、`fork`、`join`、`llm.metrics.snapshot`、`workflows.list`、
  `workflows.get`、`workflows.create/update/delete/enable`、`workflows.run`、`runs.cancel`、`runs.replay`、`tools.list`、
  `skills.list`、`skills.view`（以上 24 条为首批；`workflows.run` 为 2026-12-20
  手动立即运行补入），其后并入 `providers.list/get/create/update/delete/rotate-key`、
  `models.list/refresh/add/remove/enable`、`plugins.list/get/validate/install/enable/disable/activate/rollback/uninstall`、
  `memory.list/read/write/status`（M11.3-WP5 #960 并入四条）、`sessions.search`（M11.5-WP4 #974 并入一条）、
  `mcp.servers.list/get`、`mcp.bridge.tools.list`、`mcp.calls.get`（M12-WP3 #1018 并入四条，基线 77 条）、
`metrics.hooks`（M12.2-WP3 #1028 并入一条，基线 78 条）、`inbound.drops.list`（M12.3-WP3 #1040 并入一条，基线 79 条）、`agents.get`（M12.5-WP3 #1057 并入一条）、`memory.entries.list`（#1259 记忆 FTS 索引条目并入一条，基线 81 条）、`notices.broadcast` / `notices.list`（M12.6-WP3 #1067 并入两条，基线 83 条）、`sessions.segments`（M12.10-WP1 #1168 并入一条，基线 84 条）、
  `accounts.list/status/get/create/update/delete/enable/disable/rotate-credential`、`channels.probe`、
  `onboarding.begin/poll/cancel`（34 条；另有 `recoveries.resume/retry/skip/cancel` 四条见下节）。**M10.1-WP1 #1020 补齐 `bindings.list/create/remove` 并锁定 67 条表征基线**；**M10.1-WP2 #1021 起 known/auth/call/IPC/HTTP 只读同一 `CommandRegistry`**（编译期发现：`command_handlers/**` 的全部 `CommandHandler` 子类构造 name 与 `{method, path}` 双索引，构造期校验重名/路由冲突/非法方法；原手工 `COMMAND_ROUTES` 表删除，`Commands::COMMANDS` 为 registry 派生口径）。
  表征基线改读 REGISTRY（`spec/admin/commands_manifest_spec.cr`：known/auth/method+path/门面 501 可复跑快照——67 条）。**M10.1-WP3 #1022 只读域直调**：18 条只读命令（sessions/agents/workflows 读/approvals.pending/tools/skills/providers 与 models 读/plugins 读/accounts 读/bindings.list）的 handler 改直调域执行体（不经 call_legacy 字符串二次分派），legacy 读分支删除——只读命令的 call 路径不再经过任何字符串分派；查询语义、载荷形状与 HTTP 方法不漂移。
  **M10.1-WP4 #1023 写域直调**：49 条写命令 handler 同步直调域执行体，原顶层
  case 整体删除（`call_legacy` 不复存在）——写域 dispatch 的未知 action 一律
  `invalid`，**不得落入破坏性 writer 默认分支**（`plugins_write` 原 else 默认
  uninstall、`recoveries_write` 原 else 默认 cancel 两处已改显式分支 + invalid，
  故障样例 spec 钉死 spy writer 零调用）；写回执、状态码、错误文案、事件与载荷
  不变（除既定断链修复）。**M10.1-WP5 #1024 旧权威清理**：删除
  `Commands::ANONYMOUS_READ`（匿名口径由 `SessionsListHandler#anonymous?` 经
  registry 承载，全仓无第二份认证权威）；commands.cr 收口至组合根 164 行，47 个
  域执行体按读/写/流程拆三 module（含 `CommandParams` mixin）。HTTP 方法：读 `GET`、写 `POST`；
  例外三条恒为 `POST`：`models.list`、`models.refresh`、`plugins.validate`
  （不得按读写语义推断）。参数来自查询串或 JSON body，`after_cursor` / `limit` / `offset` 只在能解析为整数时转整数（非法值保持字符串，由服务层统一 400）。
- `runs.list` 支持 `state ∈ unfinished|terminal|all`（缺省 `unfinished`，非法值
  HTTP 400 / IPC `error`）；`terminal`/`all` 的条目带 `status` 与 `updated_at`，按后者倒序。
- 运行记录关联投影（2026-12-21 补齐：运行记录 → 归属会话 / 触发事件 / fork 谱系，数据均已在库，此处只读投影）：
  - `runs.list` 三态条目统一带 `workflow` / `trigger_event_id` / `session`。`workflow` 与
    `trigger_event_id` 由 run_id（`run:<workflow>:<trigger_event_id>`）解析，重放 run 的 `:replay:<n>`
    尾缀经 `Engine.trigger_scope_for` 剥离（同一解析单点）；非 run: 形状的历史 id 显式 `null`。
    `session` 取 `tasks.payload.session`（`engine.start` / `engine.replay` 落库的归属会话，cron 为
    `agent:<agent>:engine:orchestration`，webhook 为 `agent:<agent>:hooks:webhook:<name>`）；
    旧 run 或无该键的 payload 显式 `null`。列表不展开 fork 明细。
  - `runs.get` 在 `intent` / `task_status` / `events` / `event_count` 之外另带同名字段
    （`workflow` / `trigger_event_id` / `session`），以及 `replay_of` / `attempt`（重放谱系，非重放显式 `null`）
    与 `forks[]`：`fork_id` / `status` / `mode` / `deadline` / `settled_count` / `result` / `parent_session` /
    `members[]`；成员项为 `task_id` / `status`（成员未落任务行时显式 `null`）/ `session_key`
    （与 `Fork::JoinWriter` 同一派生口径 `agent:<agent>:internal:fork:<fork_id>:<n>`）。
    fork 数据源为 `expectations.parent_task_id = run_id`，run 未 fork 时 `forks` 为空数组；
    成员结论正文不搬运，按会话键经 `sessions.read` 读取。
  `runs.replay` 只接已终态 run：`outcome_unknown`、`interrupted`、workflow 未注册、
  effectful 动作缺 `idempotency_key` 均前置拒绝（412/409），通过后按 `:replay:<n>` 递增生成新 run。
- `workflows.run`（手动立即运行，2026-12-20）：`id` 必填，经引擎注册表 `Engine#start`
  立即启动一次 run，`ctx_session` 按 `workflow.agent` 派生（与 cron/bus 触发同点）。
  `event_id` 缺省一次性 `manual:<id>:<hex>`（一次调用一次新 run）；显式传时经
  intent 幂等去重，重复调用不重跑（回执 `status=exists`）。未注册两态分流：
  目录无 `<id>.yaml` 404，文件在但未装载 409（原因与 `workflows.list` 的
  `directory.skipped` 同词表）。成功启动记账本 `run.manual_started`（operator 审计）。
- 写命令单文件判定同源（M10.4-WP1 #904，workflow-write-consistency.md §4.1/§4.6）：`workflows.create/update/enable` 的写前校验改调 `WorkflowDirectory.classify`（与装载扫描 `scan` 同一单点，判定序 parse → enabled → 冒号 → validator 不变）：含冒号的 webhook `trigger.source` 写盘前即 400（不再 2xx 落盘后进 `directory.skipped`）；`enabled: false` 的禁用态仍须合法（Disabled 另跑 validator，有错即拒）；`trigger.schedule/source` 给了值但非字符串时文案改为 `must be a string (quote YAML literals such as on/off/yes/no)`（裸 `on`/`off`/`yes`/`no` 不再误报 "source is required"）。
- 写命令写前查重与写后对账（M10.4-WP2 #905，workflow-write-consistency.md §4.2）：`workflows.create` 写前现扫目录查重——目录里存在 `workflow.id == id` 的条目即 409，载荷带 `file`（不论状态、不论文件名；异名手写文件不再被「`<id>.yaml` 存在」与「已注册」两条旧判断漏过）；写后对账以落点为准（`Report` 新增 `entries` 全量条目，目标按本次写入的 `<id>.yaml` 定位）：条目 `Loaded` 且已注册、或 `Disabled` 且未注册，且 revision 等于本次写入内容的 sha256 才算成功；`DuplicateId` 回 409 带 `conflicts_with`；其余（含重载失败）回 500。失败处置：create 删除本次写入的新文件（此前不存在、从未注册，删除即恢复原状）；update/enable 保留文件（不回滚的既定取舍）。ledger 新增 `workflow.not_loaded`（载荷 `{workflow_id, event, file, reason}`）；重载失败路径仍记 `workflow.reload_failed`。
- 删除前置与按 id 定位（M10.4-WP3 #906，workflow-write-consistency.md §4.3/§4.4）：`workflows.delete` 前置由「文件存在且已装载」改为「文件存在」（禁用与被跳过的文件删得掉，修 F4）；不存在回 404；非终态 run 检查不变（按 `run:<id>:` 前缀查 `tasks`，有在途回 409 附 `run_ids`）；删除后 reload 注销已注册者（含「保留旧注册」者），未注册者无事。`WorkflowWriter` 增加 `file_for(id)`：现扫目录取 `workflow.id == id` 的首个条目 file（优先 `Loaded`/`Disabled`），无命中回退 `<id>.yaml`；`update`/`delete`/`enable` 的「文件存在」判断与读写路径都走 `file_for`（手写异名文件管得到，修 F8）；`create` 仍写 `<id>.yaml`；回执 `file` 字段照实返回实际文件名。ledger `workflow.deleted` 载荷增加 `was_loaded : Bool` 供审计区分。
- `workflows.list` directory 四段语义（M10.4-WP4 #907，workflow-write-consistency.md §4.5，修 F6/F2 可见性）：`directory.loaded` 收敛为引擎已注册且目录条目 `Loaded`（与 `workflows[]` id 集合一致，不再「扫描即 loaded」）；新增 `directory.pending[]`（条目 `Loaded` 但引擎未注册，元素 `{file, id, revision}`——「手写文件为什么没生效」）与 `directory.retained[]`（引擎已注册但条目非 `Loaded` 或文件已不在目录，元素 `{file, id, reason}`——「文件坏了 hook 为什么还在跑」）；`skipped[]` 与 `workflows[]` 形状不变；计算只用 `registered_ids` 与一次现扫。sebas-web 消费核对（2026-12-22）：仅读 `directory.skipped`，新段不构成破坏。`registered_ids` 未注入时（HTTP 只读、测试）按 `Loaded` 集合自洽：`loaded`=全部 `Loaded`、`pending`/`retained` 空。
- 恢复写命令（M10-WP4 #832，unattended-recovery.md §10）：`recoveries.resume / retry / skip / cancel` 四条（写 POST、认证强制）。语义单点在 RecoveryWriteService（与自动派发共用 claim/审计/互斥，展示层不直连 SQLite）：`resume` 仅 `waiting_user`（补凭据/信息后显式继续，派发 Attempt 不再弹回）；`retry` 适用于 `needs_attention/retry_wait/reconciling`；`skip → skipped`、`cancel → superseded`（终态不伪报原 Run 成功，后续不得再自动派发）。Attempt 在途（claimed 被他者持有）一律 409；同一 guarded 状态机闭集（§5 TRANSITIONS）与原 Run 账本审计覆盖全部四命令。
- 恢复通知（M10-WP4 #832）：仅在进入 `waiting_user`、无法自动对账、预算耗尽、deadline 风险四类迁移通知；同一目标同一原因去重（账本 `recovery.notify` 尾条 reason 比对），状态变化才更新；投递走来源会话出站三元组（engine/orchestration 内部会话无外部收件人则仅账本留痕），Delivery 失败只影响通知本身，不改变恢复记录与 Run 状态。
- MCP 只读管理面（M12-WP3 #1018）：四命令 `GET`，IPC/HTTP 只做传输适配并返回同一 JSON；未注入 `McpView` 或当前 `RuntimeSnapshot` 不存在回 501 `unavailable`，空配置仍 200 `servers: []` 与 generation；字段缺失显式 `null`，degraded 不伪装 ready/0；CLI `sebas mcp servers list|get <server_id>` 经既有 IPC client 调共享服务并人读渲染，未连 gateway 报 `unavailable`，未知 id 报 `not_found`；`sebas-web` `/mcp` 仅经 admin HTTP 只读展示；既有 `mcp.tools.*` 保留 Facade 专有帧。证据见 `spec/admin/mcp_view_spec.cr`、`spec/admin/mcp_admin_transport_spec.cr`、`spec/platform/cli/mcp_servers_command_spec.cr` 与 [m12-gate.md](../review/m12-gate.md)。
- `metrics.hooks` 只读命令（M12.2-WP3 #1028 实现、WP4 #1029 回写，契约 webhook-ingress-security.md §4.6）：
- 入口与索引：`GET /api/v1/metrics.hooks`（HTTP）与 IPC `metrics.hooks` 同源经 `Commands`，登记于 `Commands::REGISTRY`（现 84 条表征基线）、IPC `CAPABILITIES` 与 HTTP 路由表；无入参。
  - 认证：需管理面 token（非匿名；仅 `sessions.list` 匿名）；HTTP 无/错 Bearer 回 401，IPC 按既有管理面认证握手。HTTP 未装配回 503 `metrics.hooks not wired`（与 `metrics.scheduling` 同口径，不返回伪空态）。
  - 响应形状（按 hook 名升序列出当前已装载 webhook；进程内计数、重启清零、查询无副作用、未知 hook 不建行）：

```json
{"hooks":[{"hook":"github","mode":"hmac","rate_limit":{"rps":5.0,"burst":10},
 "counters":{"requests":12,"accepted":8,"duplicate":1,"auth_rejected":1,
  "missing_idempotency_key":0,"rate_limited":1,"payload_too_large":0,"capacity_exceeded":1}}]}
```

  字段索引：`mode` ∈ `none|hmac`；`rate_limit` 为 `{"rps":...,"burst":...}`（`security` 存在即启用限流，缺省 5.0/10），无 `security` 的 legacy hook 为 `null`；八计数器为 `requests` / `accepted` / `duplicate` / `auth_rejected` / `missing_idempotency_key` / `rate_limited` / `payload_too_large` / `capacity_exceeded`。`metrics.scheduling` 形状不变；证据见 `spec/admin/hook_observability_spec.cr` 与 `spec/platform/cli/hooks_hmac_e2e_spec.cr`。
- `inbound.drops.list` 只读命令（M12.3-WP3 #1040，契约 email-inbound-normalization.md §5.5）：
  - 入口与索引：`GET /api/v1/inbound.drops.list`（HTTP）与 IPC `inbound.drops.list` 同源经 `Admin::Service::InboundDrops.list`，
    登记于 `Commands::REGISTRY`（84 条基线）、IPC `CAPABILITIES` 与 HTTP 路由表；无需入参。
  - 认证：需管理面 token（非匿名）；HTTP 无/错 Bearer 回 401，IPC 按管理面认证握手。未装配返回 501。
  - 参数：`limit` 整数 1..200，缺省 50（越界/非整数回 400 `limit must be an integer between 1 and 200`）；
    可选 `session_key` 字符串过滤（非字符串/空串回 400）。按 `created_at` 倒序返回 `{"drops":[...]}`；
  每项含 `id`/`event_id`/`session_key`/`channel_type`/`account_id`/`peer`/`reason`/`bytes`/`created_at`/`notified_at`（未通知为 `null`）；绝不返回正文、原邮件内容或凭据。
- `message.raw` 工具面可见性（M12.3-WP2 #1039，契约 email-inbound-normalization.md §5.4）：注册于
  `Tools.default_registry` 基础面，`tools.list` 可见（`side_effect=FileWrite`、`self_records_effects?=true`）；
  普通 agent 由 `tools.allow` 按名裁剪（`*` 保留非 MCP 工具），默认**不加入**前台档
  `Reception::READ_ONLY_TOOLS`（M12.9-WP2 后为 `session.read`/`config.view_self`；M12.3 时仍仅 `session.read`）与 Fork `DEFAULT_READ_ONLY`（`memory.search`/`session.read`），
  前台档收窄后以 `front_desk_narrowed` 排除。`inbound_raw.enabled=false` 时仍注册但调用回 `raw_unavailable`；
  查询只按 `ToolContext.session_key`：跨会话/未知 `event_id` 为 `not_found`，模型传不同 `session_key` 为
  `scope_denied`，过期/清理后/文件缺失/校验不符为 `raw_unavailable`；仅实际附件解出记一笔 `FileWrite`
  台账（清单/结构/分页读无副作用）。
- **模型工具 `agents.list`**（M12.4-WP2 #1049，契约 agent-roster-discovery.md §5.3）：与管理面同名同义但非
  同一执行通道；共享 `AgentRoster.entries` 四字段投影（`id`/`display_name`/`category`/`tags`，id 升序，
  `{"agents":[…]}`），模型工具仅四字段子集，受 allow 裁剪、前台档不开放（M12.9 后前台只读为 `session.read`/`config.view_self`，不含 agents.list），无参数，
  非空/非对象 args 回 `invalid_args`/Permanent；管理面回执字段/顺序不变（含 `origin`/`model`/`avatar`/
  `avatar_kind`/`persona`/`skills`）且需 token 鉴权。
- **模型工具 `config.view_self`**（M12.9-WP2 #1165 / WP3 #1166 验收；契约 [agent-config-self-view.md](../proposals/agent-config-self-view.md) §5/§8）：基础面只读工具（`ReadOnly`/Safe/Low；`source=config`、`tools.list` 契约来源 `builtin`、`side_effect=read_only`），
  输入仅可选 `section`（`model`/`limits`/`tools`/`skills`），默认返回 `SelfConfigView` 完整摘要，无 `agent_id`/路径/raw；默认开启且受 `tools.allow` 裁剪（原因 `tools.allow`），前台只读集
  `Reception::READ_ONLY_TOOLS` 保留 `session.read` 与 `config.view_self` 且不授予写能力；无新增管理命令/配置开关；读审计与快照语义、E1–E9 证据见 spec 10 §10.12 与 `m12-gate.md` M12.9 段。
- 认证口径（2026-12-16 Maintainer 收紧裁决，随 #853 落地；#1136 统一 IPC socket 认证）：匿名集合由 registry
  handler 的 `anonymous?` 决定，恰为 `sessions.list` 一条（供控制台连接探针）。其余 REGISTRY 读写命令（含
  `agents.list`、`workflows.list`、`workflows.get`、`tools.list`、`skills.list`、`plugins.list`、`providers.list` 等数据面读命令）
  无 token 一律 fail-closed——HTTP 回 401，IPC socket 在 hello 无 token 时回 `ok:false` 认证错误；新增 handler 默认要 token，
  显式声明 `anonymous?` 才匿名。范围外的 IPC 专有非 REGISTRY 帧（如 `commands.list` 斜杠表、`templates.list` 等）按各自分支既有认证口径，不在本条的 84 条 REGISTRY 闭集内。
- 形状约束：同一命令在两种传输上返回同一份 JSON（`{"sessions":[...],"entries":[...]}`、`{"agents":[...]}`、`{"pending":[...]}`、`{"entries":[...]}`、`{"result":...}`），由 `spec/admin/service_spec.cr` 在同一用例里同时起 IPC 与 HTTP 断言相等；
  归档会话拒绝 `after_cursor`、`client_submission_conflict` 等语义只此一份实现。
- 组件未装配：`501` + 可读原因（与既有 HTTP 管理面一致），不静默返回空态；CLI 核心（M12.5-WP1 #1055，契约 sebas-cli-agent-facing.md §3）：发现同源（SEBAS_HOME/DISCOVERY/TOKEN/NO_COLOR，不读 SEBAS_CONFIG/HTTP env）、双模输出与事件 NDJSON、`--jq` 缺 jq/`--input` 冲突退 2、`--timeout` 30s、复用 TUI::Client 与 0–6 退出码/stderr JSON/显式 not-found/`--verbose` 脱敏/`sebas ipc` 逃生门。
- CLI P0 命令树（M12.5-WP2 #1056，契约 §4.1/§5）：新增 `cli_p0_{model,runner,catalog,events}.cr`，将 agents/templates/sessions/runs/approvals/commitments/today/checkpoints/deliveries/health/config/metrics/events 共 39 条命令映射既有 IPC（认证透传服务端单源，写/REGISTRY 无 token 退 4）；`events.subscribe` 支持 `--limit`/`--duration`（默认 30s，先到先收口）、NDJSON 原样/`--pretty` 不合并、断连退 3 保留输出；P1/P2 与 fork/join 不升格（仍经 `sebas ipc`），旧 `accounts`/`mcp`/`agents import` 保留。
- CLI P1（M12.5-WP3 #1057）：`P1Catalog` 在 agents 组扩展 `agents.get`/`agents.create`（`P0Catalog.commands` 仍 39 条），复用 P0Runner/Output/Transport 与 `--input` 冲突/认证透传；`sebas agents get <id>` 读单条（未知按 `code=not_found` 退 5）；`sebas agents create <id>` 直接包装 M10.5 IPC（模板/从零、失败不假成功且不复制写事务/回滚）；`accounts list` 双模见账号域；P1/P2 仍不升一级命令。
  - M12.5 后续实现补记：P1 现含 `message` 组 `sebas message send`（WP4 #1058，协议见下条）；
    客户端 `sebas doctor`（WP5 #1059）纯本地自检不经 IPC 面。
- **`messages.send` 协议与裁决（M12.5-WP0 #1054 裁决 A；M12.5-WP4 #1058 已实现，registry 表征基线 85）**：
  - 入口与鉴权：IPC `messages.send` 与 HTTP `POST /api/v1/messages.send` 同经 `Commands` 单源；registry 表征基线 85（M12.5-WP4 #1058 已合入，manifest 与计数已同步）；REGISTRY 默认需管理面 token（仅 `sessions.list` 匿名），无/错 token HTTP 401 `unauthorized`、IPC 认证错误 `code=unauthorized`；信封键 `type`/`id` 豁免，其余未知字段 400。
  - 参数闭集：`agent_id` 必填非空字符串且匹配现有 agent id 规则 `[a-z0-9][a-z0-9_-]*`（≤64；格式错 400 `invalid_request`，未配置/未知 404 `not_found`）；`text` 必填非空且非纯空白 UTF-8 字符串（UTF-8 字节 ≤32768；原样保留不 trim，超限/类型错 400 `invalid_request`）；`session_key` 可选——缺省按内部通道口径派生 `agent:<agent_id>:internal:cli:local`（五段 `agent:<agent_id>:<account>:<channel>:<peer>`：account=`internal`、channel=`cli`、peer=`local`，kind=`user`、不生成外部 source 投影；缺省键在 accepted 时经 `Lifecycle#touch` 登记，touch 失败不改 admission 结果），显式给出须为合法五段且第二段等于 `agent_id`（格式错 400 `invalid_request`；不存在或不属于目标 agent 404 `not_found`；已归档 409 `conflict`；显式既有会话不改变原 kind、不冒充其渠道来源）；`idempotency_key` 可选非空非空白 UTF-8 字符串（≤128 字节；`null`/缺省=未提供，不补键/不自动生成/不静默；空白/类型错/超长 400 `invalid_request`）。
  - admission（A 方案）：保留 source 新增 `cli`，加入 `Sessions::Scheduling::RESERVED_SOURCES` 与 `INJECTABLE_SOURCES`（可注入保留值变为 `reminder`/`work`/`cli`；`webhook`/`collaboration`/`steer`/`notice` 仍保留不可注入）；`messages.send` 只能经统一 `Registry#inject`（或固定 source/sender 的 `inject_cli` 包装）进入 admission，禁止直调 `scheduling.admit`、禁止冒充渠道 source、禁止传任意 source；非保留/非注入 source 仍 fail-closed 拒绝并写 `admission.inject_rejected`。`sender` 固定 `cli`（token 无 per-user 身份，不虚构用户）；`InputEnvelope` 保留 `source=cli`/`sender=cli`，策略快照在 admission 时取 `Policy.resolve_session(gateway.session, agent.session)`，走同一批次/字节预算/容量守卫；`admission.inject` 沿用现有字段（source/event_id/batch_id/status）；admission 返回 `rejected`（超预算/容量）→ 409 `conflict`，不缓存成功、不假 ACK。
  - 身份、事件与消费（WP4 可执行口径）：`intent_id = event_id`，格式 `cli:<agent_id>:<随机十六进制>`（不编码/泄漏 `idempotency_key` 或正文）；payload 为 canonical `Bus::InboundMessage`（`channel_type=cli`、`account_id=internal`、`peer=local`、`source.sender_id=cli`），会话归属取生效 `session_key`；消费侧按输入 `source=cli` 走专用批次分支（沿用 intent 三明治 `record_intent`/`finish_intent` 与 `replay_unfinished` 恢复：追加 cli 来源用户转录、在生效会话运行目标 agent turn、仅落会话转录，不调用外部渠道 `message.send`、不向渠道出站）；`turn:<intent_id>` 等任务命名同现有消费路径；不新增事件类型/命令。
  - 响应：成功 HTTP 200、IPC `ok=true` 异步 ACK `{intent_id, status, session_key}`，`status ∈ accepted|duplicate`（首次受理/幂等命中），不等待 turn 完成；不返回或记录正文；turn 结果经 `sessions.read` 读取转录。
  - 错误矩阵：401 `unauthorized`；400 `invalid_request`（参数缺失/类型错/空白/超长/格式错/未知字段）；404 `not_found`（未知 agent、显式会话不存在或不属于目标 agent）；409 `conflict`（同键异 payload、已归档会话、admission 因字节预算/容量 rejected）；501 `unavailable`（调度/依赖未装配）；500 `internal_error` 仅未预期失败；IPC error 帧带 `code`，HTTP 保持 `status + {"error":...}`（不附 `code`），CLI 退出映射沿用 WP3（401→4、404→5、400→2 等）。
  - 幂等（Q4=A）：作用域 `(agent_id, 生效 session_key, idempotency_key)`；同键同 payload（比较 agent_id、生效 session_key、text 原文）返回同一 `intent_id` 与 `status=duplicate`，不重复 admission/投递；同键异 payload 409 `conflict` 不投递；缺键每次调用生成新 `intent_id`，不生成/不存储键、无跨调用去重。去重为进程内有界内存缓存：固定 TTL 300s（自首次成功 accepted 起算）、容量上限 1024 条、LRU 淘汰，无需后台清理；不新增持久表/迁移；重启清空窗口（重启后同键按新请求受理，不承诺跨重启去重）；仅成功 accepted 的 admission 入缓存，rejected/异常/失败不缓存；超时后客户端重试命中缓存返回同一 `intent_id`；缓存命中只写命令层审计（`status=duplicate`），不再写 `admission.inject`。
  - 审计与脱敏：账本沿用 `admission.<session_key>` 的 `admission.inject`/`admission.inject_rejected`；命令层账本 `messages.send`（run_id=`message:<intent_id>`，payload 闭集 `agent_id`/`session_key`/`source:"cli"`/`sender:"cli"`/`intent_id`/`status`）；日志与指标只记这些字段与计数，任何层均不含 `text` 正文、凭据或秘密；拒绝/冲突错误文案不回显正文。
- **notices 管理面与配置**（M12.6-WP3 #1067，契约 [agent-broadcast-notices.md](../proposals/agent-broadcast-notices.md) §5.4）：
  - 入口与鉴权：`notices.broadcast`（POST `/api/v1/notices.broadcast`）与 `notices.list`（GET `/api/v1/notices.list`）经共享 `Commands#call` 调 Gateway 注入的 `NoticesService`，登记 Commands 基线 84 条、IPC `CAPABILITIES` 与 HTTP 路由；两命令均需管理面 token（handler 默认匿名=false，`ANONYMOUS_READ` 不变，仅 `sessions.list` 匿名）；未注入回 501 `not wired`。
  - `notices.broadcast` 参数闭集：`body` 必填（非空白、UTF-8、≤ `notices.max_body_bytes` 字节）、`severity?`（info|warning|critical，缺省 info）、`title?`（≤256 字节、UTF-8）、`kind?`（缺省 operator，≤64 字节短标识）、`broadcast_id?`（缺省生成，≤128 字节合法词法）；`source` 固定 `operator`，目标取当前 `Config.agents.keys` 排序去重快照；信封键 `type`/`id` 豁免；未知键/非法参数 400 不落广播。
  - 回执 `{broadcast_id,total,accepted,duplicate,rejected:[{agent,reason}],skipped:[{agent,reason}]}`（按 agent 排序、`total=accepted+duplicate+rejected+skipped`；仅 admission）；同 id 同内容幂等（不建广播、不改快照；已 accepted 计 duplicate 不入队，rejected/skipped 重试）；同 id 不同内容 409 `broadcast_id_conflict`；部分失败不回滚、无自动重试；日志只记 broadcast_id/kind/状态计数，不记正文/标题。
  - `notices.list`：参数闭集 `limit`（1..200，缺省 50）、`broadcast_id?`（非空白字符串）；按 `created_at DESC, broadcast_id DESC`；无 id 返回 `{broadcasts:[摘要],notices:[同摘要]}`（摘要含 broadcast_id/kind/severity/title/source/created_at/total/accepted/rejected/skipped/counts{total,accepted,rejected,skipped}，不含正文）。
  - `notices.list` 详情：带 id 返回顶层广播字段 + `broadcast` 嵌套同对象 + `deliveries`（agent_id/delivery_id/session_key/status/reason/batch_id/updated_at）+ total/accepted/rejected/skipped/counts；未知 id 404 `not_found`；只读、不改状态、不返回凭据/密钥。
  - `notices` 配置（`NoticesConfig`，`YAML::Serializable::Strict`）：`enabled` 缺省 true（仅控自动源，管理命令始终可用）、`health_window_ms` 30000（1000..300000）、`source_cooldown_ms` 60000（0..3600000）、`max_targets` 100（1..1000）、`max_body_bytes` 4096（256..16384）；未知键/非 mapping/错误类型/越界装载期拒绝并保留旧配置，热更新后下一发射/窗口使用新值。

- **`update.status` 与排空控制（M13-WP3/WP4 #1143/#1144，契约 self-update.md §7.2/§9）**：
  - `update.status` 只读投影（current/pending/last_check）经共享 `Commands#update_status`
    （`Admin::Service::UpdateView` + `platform/update/StatusProjection`）；IPC 为认证专有帧 `update.status`
    （`encode_result` 与 registry 同形），HTTP 为认证 `GET /api/v1/update.status`；双传输同形载荷
    `{managed_root,current,pending,last_check}`；未认证 HTTP 401 / IPC `unauthorized`；未装配 501、
    非受管根 503 `unmanaged_install`、损坏 503 `state_corrupt`；**不进 REGISTRY 85 条 manifest 基线**，
    不注册为 Agent 工具 / 聊天斜杠命令 / Web 写入口。
  - `update.drain_for_update` 排空控制仅认证 IPC 专有帧（不挂 HTTP）：仅受监督 gateway
    （`SEBAS_SUPERVISED=1`）且存在合法 staged pending 时受理（置 `draining`、关准入闸、停触发扫描与
    调度派发、`update.drain_timeout_seconds` 有界等待在途 turn/run、退出 75）；未受监督 `not_supervised`、
    无 staged `no_staged_update`。
