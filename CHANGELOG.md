# Changelog

本文件记录本项目的显著变更，格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [Unreleased]

- **P1 agents/accounts 补齐与结构化错误码（M12.5-WP3 #1057）** (#1268)：新增 `agents.get` 单源管理命令（IPC/HTTP 同源，返回 `agents.list` 同形单条且不含凭据，未知 id 404 `code=not_found`，合并 main #1259 后 registry 81 条）；新增 `src/platform/cli/cli_p1_catalog.cr` 扩展 `sebas agents get/create`（get 映射 `agent_id`；create 直接包装 M10.5 实际字段 template/display_name/model/tags/persona_patch/avatar/provider/memory_window/tools_allow/category，复用 P0Runner/AgentAdmin 事务回滚、不复制写事务；未知 flag `--persona-file`/`--api-key` 退 2）；`accounts list` 接入 WP1 输出层双模（TTY/`--pretty` 保持旧 TSV、非 TTY/`--json` 输出 `accounts.list` payload JSON、无 gateway 保留配置兜底、错 token 退 4，不增 IPC、不输出凭据）；`Result`/IPC error 增可选稳定 `code`（invalid_request/unavailable/not_found/unauthorized；旧未归类 `Result.failure` 保持无 code 兼容；HTTP 状态/响应形状与认证协议不变），CLI `ExitMapper` 按 code 判 4/5 并保留旧显式登记。新增 admin/CLI 映射/真实隔离 Gateway e2e 三份 spec（9 examples 0 failures），定向回归 116 examples 通过；全量 `crystal spec` 3682 examples 2 failures/2 errors/10 pending（合并后，仅既有 Windows 基线）、format-check、ameba 1069 files 0 issues、release build 12,018,176 bytes（`sebas 0.8.0 (bcc2a0ada96a)`，合并树）、`check_docs` 223 文件 FAIL 0 WARN 65、`verify docs`/`verify anchors`（156/72）通过；文档回写 spec 09/13/14、WBS 与 `docs/design/review/m12.5-wp3-acceptance.md`；含 scope 外一行 `spec/acceptance/m12_3_email_fault_acceptance_spec.cr` registry 计数基线同步（合并后 81）。未改 proposals/examples/`messages.send`；未验证：真实 TTY/外部 harness、macOS 腿（暂停）、系统无 jq 的 accounts list 路径（复用 WP1 单测）、WP4 messages.send。
- **M13.3 LLM 思考开关与强度配置定稿入排（Proposal #1244）**：契约 [thinking-config.md](docs/design/proposals/thinking-config.md) 与 WBS [m13-thinking-config.md](docs/design/plan/wbs/m13-thinking-config.md) 入库并回写计划/路线图/索引。Maintainer 指令「通过 #1244，排 M13」，Q1–Q6 取研判建议口径：仅 Agent 级 thinking（enabled / effort / budget_tokens）、effort 白名单 low / medium / high、不可映射维度忽略并 WARN 不制造 400、旁路隔离且 fork 继承、Anthropic budget 型 thinking 联动 max_tokens = max(4096, budget_tokens + 4096)、首版只做参数控制与 thinking_tokens 统计及最小管理面。M13.3 三包 6–9 pd（order [13,3,n]，期子卡 #1280，工作包 #1281–#1283；WP1→WP2→WP3，WP3 另原生 blocked_by #1057 文件冲突前置）；M13 扩为 16 实现包 / 35–55.5 pd（含同日 M13.1、M13.2），全程序 575–917.5 pd / 343 包。纯文档与排期变更，未改 src/。 (#1285)
- **M13.2 workflow agent.turn 回合原语定稿入排（Proposal #1246）**：契约 [workflow-agent-turn.md](docs/design/proposals/workflow-agent-turn.md) 与 WBS [m13-workflow-agent-turn.md](docs/design/plan/wbs/m13-workflow-agent-turn.md) 入库并回写计划/路线图/索引。Maintainer 裁决 `accepted-design`（Q1=A DSL `agent.turn` 进白名单且参数闭集仅 `prompt`、Q2 会话按 workflow 派生 `agent:<owner>:engine:workflow:<wf_id>` + 执行车道 B 走 Gateway keyed 串行执行器与 run 级临界区不占 Pool、Q3=A 复用 `report` 块扩 `${run.reply}` 走 memo 读取不改 `on_run_terminal` 签名，Q4–Q6 缺省 `effectful`、静态 `prompt`、`tools.allow` 衰减且不回退 `main`），采纳研判与复核事实订正（`fork_factory` 取 `snapshot.default_agent_id`、`AgentConfig` 无 `disabled` 字段、终答 `agent` 行由 runner 写入、契约不写行号锚）。先裁排 M12 后由 Maintainer 改裁「改到m13」：归宿 M13.2（M13.1 已由 #1254 占用）、order `[13,2,n]`，期子卡 #1273、工作包 #1274–#1278（合计 8–12 pd；WP1→WP2→{WP3,WP4}→WP5，WP3 另原生 `blocked_by` #1066/#1156/#1270 文件冲突前置，WP3 与 WP4 scope 不相交可并行），M13 扩为 13 实现包 / 29–46.5 pd，active 主线仍为 M11。纯文档与排期变更，未改 `src/`。
- **M13.1 上下文检查器定稿入排（Proposal #1254）**：契约 [context-inspector.md](docs/design/proposals/context-inspector.md) 与 WBS [m13-context-inspector.md](docs/design/plan/wbs/m13-context-inspector.md) 入库并回写计划/路线图/索引。Maintainer 裁决 `accepted-design`（Q1=A preview+observed、Q2=A 进程内有界内存 ring buffer 默认开启不落盘、Q3=A 仅运维者管理面 `sessions.context` 强制 token 鉴权不进 Agent 工具、Q4=B observed 下 `llm.request.before` 链只读逐插件 trace），采纳研判两处纠正（来源闭集补齐 `roster` 与 `inbound_drops` 且 `inbound_drops_prompt` 纳入纯函数拆分、命令 manifest 基线按合并时 main 最新值 +1）。先裁排 M12 后由 Maintainer 改裁「改到m13」：归宿 M13.1、order `[13,1,n]`（排在 M13 主期后），期子卡 #1269、工作包 #1270–#1272（合计 5–7.5 pd；WP1→WP2→WP3 串行，WP2 另原生 `blocked_by` #1144 与 #1168），M13 扩为 8 实现包 / 21–34.5 pd，active 主线仍为 M11，前端在 `sebas-web` 独立仓另案。纯文档与排期变更，未改 `src/`。
- **记忆验证修复、memory.entries.list 与 Web 记忆 tab 接线**：事故根因是上轮 TUI 对「验证一下」未发出任何
  tool 调用——`agent:main:local:tui:operator` 转录 143→144 之间无 tool 行、144 无 fenced JSON 工具块，
  回复里的 `status: ok` / `seq=1` / `score=0.999` 不是 Sebas 返回值（真实 `memory.save` 回
  `saved <kind>/<key>`、`memory.search` 回 `[kind] key: body` 或 `(no results)`）；`AgentRuntime` 按
  `ToolCallParser.parse` 的 nil 把这段文本当终答返回。另因 `memory.search` 只有按词搜索、没有
  count/list all，模型把三次零命中误判为空库，而 `memory.save` 的验证 key 与正文从未进库。修：
  `MemorySearchTool` 的 `query` 可省略（缺省/空白时按 rowid 倒序列最近非会话条目并回
  `N indexed memory entries` 总数，带 query 的原搜索输出不变）；`tool_protocol_prompt` 增加禁止编造
  工具结果的硬边界（移入 `gateway_skills.cr` 守住 `gateway_dispatch.cr` 400 行体量闸）；Store 增
  `memory_entries` / `memory_entries_count` / `search_memory_count` 与 `offset` 分页。新增只读管理命令
  `memory.entries.list`（`GET /api/v1/memory.entries.list`，需 token，`agent_id` 必填并在当前配置中存在；
  `query?/kind?/limit?/offset?`；回 `{agent_id,query,kind,limit,offset,total,truncated,entries}`；note 按
  `<agent_id>:` 前缀归属过滤，`kind=session` 与非法参数 400；IPC/HTTP 同形，`Commands` 基线 80 条）。
  sebas-web：Agent 详情「记忆」tab 与 `/memory` 改接 `memory.list / read / status` +
  `memory.entries.list`，删去错接的 `projections.list` 与 `data.projections`（后端回 `{batches,total}`，
  旧页恒显零）假空页；五层文件可点看全文、每日笔记按日期切换、保存条目可搜索/清空/展开、状态摘要、
  agent 选择器与 i18n 同步，Coverage 矩阵改记真实命令。测试：`spec/admin/memory_admin_spec.cr` 新增
  IPC/HTTP/归属/分页/错误用例（10 例 0 失败）、`spec/tools/executor_spec.cr` 新增枚举/kind/空 query
  用例、`spec/platform/cli/skills_wiring_spec.cr` 锁反编造提示、manifest 与四份 spec 文档同步。
  验证：`make build` 成功并重启网关；live `memory.entries.list?agent_id=main` 回 total=2 与两条条目，
  query=workflow 回 1；headless Chrome 实测 `/#/agents/main?tab=memory` 显示 HISTORY.md 2,964 字节/9 行
  与两条索引、搜索 workflow 命中 1、`/#/memory` 显示 agent 选择器；`pnpm lint` 0 error、`pnpm build`
  通过；全量 `crystal spec` 3600 examples 余 3 failures + 9 errors 均为 macOS 既有基线（mcp_client_config
  5、webhook 4、identity 3），无新增失败；`check_docs` FAIL 0、`verify docs` 通过。未验证：真实模型对新增
  anti-fabrication 提示的遵从率；不做中文子串检索的 CJK 分词缺口仍不在本轮。
- **P0 CLI 命令树与有界事件订阅（M12.5-WP2 #1056）** (#1267)：新增 `src/platform/cli/cli_p0_{model,runner,catalog,events}.cr`，将契约 §4.1 的 39 条命令/13 组（agents/templates/sessions/runs/approvals/commitments/today/checkpoints/deliveries/health/config/metrics/events）映射既有 IPC，复用 WP1 解析/输出/Transport（flag/位置参数→payload、`--input` 冲突、必填/类型校验）；认证透传服务端单源（写/REGISTRY 无 token 退 4，保留服务端原文）；`events.subscribe` 支持 `--limit`/`--duration`（默认 30s、先到先收口）、NDJSON 原样/`--pretty` 不合并、断连退 3 保留已输出；不升格 P1/P2、fork/join 与新增管理命令，保留 `accounts`/`mcp`/`gateway` 与 `agents import`。新增 mapping/真实隔离 Gateway e2e/事件三份 spec（10 examples 0 failures，含默认 30s 实测），既有 CLI 回归 45 examples 通过；全量 `crystal spec` 3671 examples 2 failures/2 errors/11 pending（仅既有 Windows 基线）、format-check、ameba 1064 files 0 issues、release build 11,983,360 bytes（`sebas 0.8.0 (8d9304e5473e)`）、`check_docs` FAIL 0 WARN 65、`verify docs`/`verify anchors`（156/72）通过；文档回写 spec 09/13/14、WBS 与 `docs/design/review/m12.5-wp2-acceptance.md`。未改 `src/admin/` 命令语义、既有业务 spec、提案或 `examples/`；未验证：真实 TTY/外部 harness、macOS 腿（暂停）、系统无 jq 的 P0 路径（复用 WP1 单测）、P1/P2 命令与部分服务端既有认证差异（原样透传）。
- **M12.4-WP5 独立验收：E1–E12、故障注入与 M12 门禁增补（#1052）** (#1266)：新增隔离实例验收夹具 `spec/support/m12_4_acceptance_support.cr`（临时目录、真实 Gateway/Store/调度、Fake SMTP、捕获型 Provider、脚本化 `message_agent`）与验收 spec `spec/acceptance/m12_4_roster_e2e_acceptance_spec.cr`（8 例：E1 新 Gateway 直投、E2 热增/热删/registry-only/config-only 与失败闭包、E3 `max_hops`/hop memo/delivery_id/`expect_reply` 回投与幂等、E4/E5 工具与 admin/`tools.list`/allow/前台字段与裁剪面、E6 prompt 可见性与顺序、E7 32 条/4 KiB/64 标量/tags 8/净化、E8 字节稳定/reload/失败保旧/in-flight）及 `spec/acceptance/m12_4_roster_fault_acceptance_spec.cr`（2 例：E9 文档回写一致性、E10 凭据/隐私闭集/恶意控制字符/非法 UTF-8/空名册与 unknown/invalid/max_hops 失败闭包）；交付 `docs/design/review/m12.4-acceptance.md`（E1–E12 逐项证据、No-Go 六条、未验证项与发版清单）、`docs/design/review/m12-gate.md` §9 M12.4 段（206 物理/397 屏幕行 ≤400）、WBS 实现记录与 `docs/design/plan/schedule/gates.md` M12.4 状态；未改 `src/`、既有业务 spec 逻辑、提案或 `examples/`。本地验证：新增验收 10 例 0 失败、定向回归 81 例 0 失败、全量 3661 examples 2 failures/2 errors/11 pending（仅既有 Windows 基线 `tui_cli:131`/`runner_wp5:37`/`plugin_lifecycle:216/:360`）、format-check OK、ameba 1057 inspected 0 failures、release build 11,916,288 bytes（`sebas 0.8.0 (551c87816154)`）、`check_docs` 221 文件 FAIL 0 WARN 65、`verify docs`/`verify anchors`（156/72）通过；两平台 CI 见 PR #1266 checks（macOS 暂停）。未验证：大规模 agent 配置 token 成本/prompt cache、真实 provider 多轮工具、真实交互终端/外部 harness、并发 reload 压测、独立 Verifier 终验与 Maintainer Go/No-Go、M12 其余子期清零与 v0.10.0 发版。
- **CLI 核心骨架、双模输出、0–6 退出码与 sebas ipc 逃生门（M12.5-WP1 #1055）** (#1265)：新增 `src/platform/cli/` 核心模块：`CLI::Context`（`PathContext`/`HomeResolver` 同源定位 config/data_dir/discovery，支持 `SEBAS_HOME`/`SEBAS_DISCOVERY`/`SEBAS_TOKEN`/`NO_COLOR`，不读取 `SEBAS_CONFIG`/HTTP env）、`ArgParser`/`GlobalOptions`/`Input`（`--input` 优先且同字段冲突退出 2，`--timeout` 默认 30s）、`Output`（TTY 表格/非 TTY JSON/`--json`/`--pretty`/系统 `jq` 缺失退出 2 且不静默降级/事件 NDJSON 逐行不合并/颜色仅 TTY 且无 `NO_COLOR`）、`Redactor`（`--verbose` 帧往返递归打码）、`CommandCatalog`（帮助/未知命令候选/命令注册）、`Transport`/`ExitMapper`（复用 `Admin::TUI::Client`，退出码 0–6；4 仅精确认证文案或 401/code，5 仅显式 `NotFoundRegistry` 登记，其余 1；stderr 单行 JSON）与 `sebas ipc <command> [--input <path|->] [--param key=value ...]` 逃生门；扩展 `admin/tui/client.cr` 可选 `token`/`discovery_reader`/`connect_timeout` 与 `request_outcome`（timeout/closed/protocol），旧 TUI 调用兼容；顶层未知命令退出 2 并给候选，旧入口行为保持。新增 `spec/platform/cli/cli_core_spec.cr`（7 例）、`cli_core_e2e_spec.cr`（4 例，真实隔离 Gateway + loopback fake IPC 覆盖退出码 0–6/输出/认证/jq 缺失/redaction）与 `spec/admin/tui/client_options_spec.cr`（1 例）。最小文档回写 spec 09/13/14 与 WBS（未改提案/示例）。本地验证：新增 12 例 0 失败、CLI/TUI 定向回归 604 例仅既有 Windows 基线 `tui_cli:131` 1 失败（0 errors/1 pending）、`format --check` 通过、ameba 1054 inspected 0 failures、`check_docs` FAIL 0 WARN 65（与基线一致）、`verify docs`/`anchors`(156/72) 通过、release build 11,916,288 bytes（`sebas 0.8.0 (21c447a4598f)`，合并前）。未验证：真实交互终端/Pseudo-TTY 手按、macOS 腿、真实外部 agent harness、全量 spec（见 PR CI）、WP2–WP6 命令树/SKILL/doctor/独立验收。
- **契约与文档回写：spec 08/09/10/13 与 CHANGELOG（M12.4-WP4 #1051）**：补齐目标校验单源与 `agents.list`/prompt 紧凑名册的权威口径：spec 08 §8.1 增补固定 header `## Agent roster`、行式四字段、32 条/4 KiB/64 标量/8 tags 截断与净化、turn 配置快照/`face.effective` 可见性及既有投递契约不变；spec 09 写明模型工具 `agents.list` 与管理面同名同义但非同一执行通道、仅四字段子集且管理面回执/顺序/token 鉴权不变；spec 10 新增 §10.10（名册字段闭集与低敏、无 persona/凭据/会话/模型密钥、净化防伪造、有界预算、allow/前台边界、Config.agents fail-closed）；spec 13 补 `src/agents/agent_roster.cr` 与 `src/tools/agents_list_tool.cr` 布局及落地格式；提案 `agent-roster-discovery.md` 增 §10 实现回写与落地事实（含 `id` 仅净化不截断、非对象 args 拒绝、管理面保留字段边界及未验证项），不改裁决；无源码/配置/示例改动。验证：`ruby tools/check_docs.rb` FAIL 0、WARN 65（与基线一致，无新增 WARN/长行/死链；09 物理行 400）；`verify docs` 5 文档与 `verify anchors` 156 锚点/72 外部引用均 ok=true；本地未运行产品 spec（纯文档变更，CI 统一复核）。 (#1264)
- **system prompt 紧凑名册：有界、稳定、净化与可见性（M12.4-WP3 #1050）** (#1263)：`src/agents/agent_roster.cr` 新增 `AgentRoster.prompt(agents)` / `render_prompt(entries)` 纯渲染与字段净化/截断函数：固定 header `## Agent roster`、按 id 升序一行一个 `- id=… display_name=… [category=…] [tags=…]`（仅四字段；`display_name` 缺省/空回退 id，`category`/`tags` 缺省省略）；最多 32 条且整段 ≤4096 字节 UTF-8（超量/超预算丢尾行并在末行附 `(+N more; call agents.list)`，`N` 为未显示总数）；单字段按 Unicode 标量截断到 64（63 + `…`）、每行 tags 最多 8（超出 ` (+N)`）；`scrub` + CR/LF/控制字符/U+2028/U+2029 替换空格并 trim，字段值不能伪造额外名册行；空名册不注入；同配置快照/同生效面字节稳定、无时间/会话/usage。接线：`gateway_turn.cr#agent_turn` 起始捕获 `config_snapshot = @config`，传给 `gateway_dispatch.cr#build_tool_face`（`Face.build(config: config_snapshot)`）与 `gateway_topic.cr#token_trigger_messages`，再到 `gateway_skills.cr#turn_system_prompt` 在技能索引/工具协议之后、前台转介之前按生效工具面 `registry.find("agents.list")` 注入 `AgentRoster.prompt(config.agents)`（不重读 `Config::CURRENT`；allow 裁剪或 front desk 收窄后不含 `agents.list` 不注入）；不改技能索引/工具协议/前台转介文案，不加配置开关/DSL；`gateway_mcp_client.cr#build_workflow_mcp_executor` 同传当前配置；`gateway_dispatch.cr` 365 物理/400 屏幕行 ≤400。新增 `spec/agents/agent_roster_prompt_spec.cr`（6 例：排序/四字段/回退省略/空名册/字节稳定、净化/控制字符/非法字节/不可伪造行、64 Unicode 标量与 emoji 边界、tags 8 `+N`、32 条上限提示、4 KiB 预算与合法 UTF-8）与 `spec/platform/cli/roster_prompt_e2e_spec.cr`（5 例：默认 allow 全量含自身+技能/工具/名册顺序、allow 排除/只 allow agents.list/front desk 不注入、33 agent 上限提示、同快照字节稳定+热更新下一 turn 新快照、provider 阻塞 in-flight reload 首 turn 仍旧快照）；最小文档回写 spec 08 §8.1、spec 13、spec 14、WBS（未改 `docs/design/proposals/` 与 `examples/`）。本地验证：新增 11 例 0 失败、相关定向 318 例 0 失败（1 pending）、全量 3639 examples 2 failures 2 errors 11 pending（仅既有 Windows 基线 tui_cli:131/runner_wp5:37/plugin_lifecycle:216/:360）、format-check OK、ameba 1043 inspected 0 failures、check_docs 220 FAIL0 WARN65、verify docs 与 anchors(156/72) 通过、release build 11,834,368 字节（`sebas 0.8.0 (5f323faa435e)`）。未验证：真实大规模 agent 配置的 token 成本与 prompt cache 命中、真实 provider 多轮工具下的长期表现、WP4 #1051 文档全量回写与 WP5 #1052 独立验收。
- **M12.3-WP5 独立验收：E1–E16、故障注入与 M12 门禁增补（#1042）** (#1262)：新增隔离实例验收夹具 `spec/support/m12_3_acceptance_support.cr`（真实 Gateway+store/调度、捕获型 Provider、本地 Fake IMAP/SMTP 与 `PrecheckImap`；临时 data_dir/端口，不连真实邮箱或外部服务）与 `spec/acceptance/m12_3_email_e2e_acceptance_spec.cr`（7 例：E1–E5 十类 #1011 MIME 样本+畸形 boundary/深度/部件数/未知 charset/非法字节/空正文/空 HTML、E1–E6 Gateway→Provider 十类样本链、E7/E8 默认关闭/边界/热更新快照与原件落盘索引、E9/E10/E14 `message.raw` 动作/隔离/前台排除/allow/台账/边界伪造、E12/E13 scrub/drops/提示一次/跨会话与 E13 管理面 IPC/HTTP 同源/token/字段闭集、E11 RFC822.SIZE 超限/缺失/恰好上限与 adapter 不落原件）与 `spec/acceptance/m12_3_email_fault_acceptance_spec.cr`（3 例：E8/E14 raw 写盘失败/半写 `.tmp`/`.part`/缺失/过期未 sweep/墓碑/无效附件名/路径穿越/失败隔离/vault 隔离；E13 普通与前台 admission rejected 容量场景只写元数据不写 raw 索引；E15 对照组纯文本邮件/非 email SourceContext/session.read/tools.allow/既有命令与 MCP 入口）；新增 `docs/design/review/m12.3-acceptance.md`、`m12-gate.md` §8 M12.3 段（191 物理/379 屏幕行 ≤400）、WBS 与 `gates.md` 状态；未改 `src/`、既有业务 spec 逻辑、提案或示例。本地验证：验收+M12.3 相关定向 63 examples 0 failures（4.03s），全量 3628 examples 2 failures 2 errors 11 pending（仅既有 Windows 基线 tui_cli:131/runner_wp5:37/plugin_lifecycle:216/:360），format-check OK、ameba 1041 inspected 0 failures、check_docs 220 FAIL0 WARN65、verify docs 与 anchors(155/72) 通过、release build 11,821,568 字节；PR CI run 51839447594/51839447591 全绿（ubuntu 3633 / windows 3628 全过）；No-Go 七条本地均未复现。未验证：真实 IMAP 服务与真实邮件语料、Windows 发行包 charset 链长期稳定性、OS ACL/磁盘满、大邮件/高并发性能、macOS（暂停）、独立 Verifier 终验与 v0.10.0 tag；未改 `docs/design/proposals/` 与 `examples/`。
- **统一封口日志与 compactor/扫描日志（M12.8-WP1 #1160）** (#1261)：`Store#seal_topic_segment` 成功提交后统一打一条 `sebas.platform.store.topic_segment` info：`session_key`、`segment_id`/`seq`、`anchor`（`last_transcript_id`）、`summary_tokens`（有值才带）、`sealed_at`、`source`（`idle`/`new`/`archive`/`unknown`，缺省 `unknown`）、`event_id`（有则带）；无 open 段/锚点越界/事务失败不记成功日志，不写正文、摘要全文或凭据。`seal_topic_segment`、`Lifecycle#seal_segment`、`SegmentSealer.seal` 增可选 `source`/`event_id` 上下文：`IdleSealer#seal` 传 `source=idle`，`gateway_commands` 的 `/new` 传 `source=new`+`event_id` 并删除旧 `new command sealed segment` 独立 info 行（回执不变、只留一条统一成功日志），归档 `seal_open_segment_on_archive` 传 `source=archive`，token 触发/run 终态缺省 `unknown`。`LLMCompactor` 摘要成功 info 含 `model`、`input_entries`、`input_chars`（输入文本总字符数）、`summary_tokens`（保留既有截断 info；provider 失败/空摘要/空输入不打成功日志）；`IdleSealer#scan_once` 每轮结束 debug `scanned=N sealed=M`（`scanned` 为通过 archived/kind/enabled 过滤后的会话数、`sealed` 为本轮成功封口数），既有启动/崩溃/解析失败/单会话失败日志保留。新增 `spec/platform/store/topic_segment_seal_log_spec.cr`（3 例）、`spec/sessions/compaction/compaction_observability_spec.cr`（6 例）、`spec/platform/cli/new_command_seal_log_spec.cr`（1 例）；最小文档回写 `docs/design/spec/06-session-memory.md`、`13-module-layout.md`、`14-roadmap.md` 与 `docs/design/plan/wbs/m12-compaction-observability.md`（未改 `docs/design/proposals/`；提案 §4.1 示例写 `[event=<event_id>]`，实现按 issue/accepted-design 字段口径用 `event_id`）。本地验证：新增 10 例 0 失败、定向 15 文件 115 例 0 失败（1 pending）、全量 3608 examples 0 failures 0 errors 11 pending（6:27）、format --check exit 0、ameba 1033 inspected 0 failures、check_docs FAIL 0 WARN 65（与基线一致，未新增长行/死链/行号锚）、verify docs 4 文档 ok=true、verify anchors 155 锚点/72 外部 ok=true、release build 26,394,365 bytes（`sebas 0.8.0 (ff2baf2eea31)`）。未验证：未起真实 gateway 捕获日志、真实 provider 首响/压缩耗时、默认阈值封口频率、大库聚合未实测；WP2 #1161 与 WP3 #1162 待开工/验收。
- **agents.list 只读名册工具与配置名册投影（M12.4-WP2 #1049）** (#1260)：新增 `src/agents/agent_roster.cr`（`AgentRoster::Entry` 的 `id`/`display_name`/`category`/`tags` 与 `entries(agents)`，按 id 字典序、tags 防御拷贝、不读 registry/磁盘/会话、无 IO）；新增 `src/tools/agents_list_tool.cr`（`agents.list`：`Safe`/`Low`/`ReadOnly`，无参数且非空/非对象 args 回 `invalid_args`/Permanent，每次调用读 `Config::CURRENT.get.agents`，输出固定 `{"agents":[…]}`、字段恰四字段并按 id 升序、空配置 `{"agents":[]}`、缺省 `display_name`/`category` 为 null、`tags` 为 []）；`Tools.default_registry` 基础面注册（`Face.source_of` 归 `base`，`tools.list` 显示 `builtin`/`read_only`/`low`），allow 裁剪与前台收窄沿用既有（`Reception::READ_ONLY_TOOLS` 仍仅 `session.read`、Fork `DEFAULT_READ_ONLY` 不变，无 ledger/审批）；admin `agents.list` 的 id/display_name/category/tags 改用 `AgentRoster`，回执字段/顺序/形状与 token 鉴权不变。新增 `spec/agents/agent_roster_spec.cr`（3 例）、`spec/tools/agents_list_tool_spec.cr`（6 例）、`spec/admin/agents_list_roster_spec.cr`（1 例）；docs 更新 spec 08/09/13/14 与 WBS。本地验证：新 spec 10 例 0 失败、相关定向 73 例 0 失败、全量 3608 例仅既有 Windows 基线 4 项（tui_cli、runner_wp5、plugin_lifecycle 两处符号链接权限）、format-check OK、ameba(1035) 0 issues、check_docs FAIL0 WARN65、verify docs/anchors 通过、release build 11,812,864 字节。未验证：真实大规模 agent 配置下的调用频率/输出规模、WP3–WP5；未改 `docs/design/proposals/` 与 `examples/`。
- **message_agent 目标校验单源与 Gateway 配置真值接线（M12.4-WP1 #1048）** (#1258)：`Messenger` 构造改为必填 `target_exists : Proc(String, Bool)` 回调（不再持有 `AgentRegistry`，`send_message` 用回调判存在，未知目标仍返 `unknown_agent`/Permanent、不写 intent）；Gateway `build_collaboration_messenger` 注入 `->(id : String) { @config.agents.has_key?(id) }`（读当前 `@config`，reload 换引用后下一条发送生效；deliver 回调抽到 `gateway_collaboration.cr` 的 `deliver_collaboration`，`admit_collaboration` 的 config 校验保持唯一权威，不新增 `sync_config_agents` 生产调用）；`MessageAgentTool` 描述与 `unknown_agent` 文案提示 `call agents.list`（不枚举候选、不改错误码）；既有投递/`expect_reply`/`max_hops`/`delivery_id`/hop memo/幂等恢复不变。全仓 `Messenger.new` 调用点迁移为回调，删除 e2e 手工 `get_or_create("main"/"work")`；新增 `spec/agents/collaboration_spec.cr` 文案/回调例与 `spec/platform/cli/collaboration_target_source_spec.cr`（2 例：Gateway.new 不手动建实例直投 queued+admission accepted/intent done/无 SOUL；热删拒投、热增可投、registry-only 与未创建目标 `unknown_agent` 不写 intent/不建 phantom 目录）。docs 更新 spec 08/13 与 WBS；`gateway_dispatch.cr` 物理/屏幕行 364/399（≤400）。本地验证：新增/迁移定向 23 例 0 失败、扩展相关定向 32 例 0 失败、全量 3598 例仅既有 Windows 基线 4 项（tui_cli、runner_wp5、plugin_lifecycle 两处符号链接权限）、format/ameba(1030) 0 issues、check_docs FAIL0 WARN64、verify docs/anchors 通过、release build 11,812,352 字节。未验证：WP2–WP5、真实长期多账号 reload 并发、其他平台实机；未改 `docs/design/proposals/` 与 `examples/`。
- **email 入站规范化契约与文档回写（M12.3-WP4 #1041）** (#1257)：`docs/design/spec/05-multi-account.md` 增 §5.4.1 渠道入站正文边界（MIME 解码/CTE/charset、HTML 提取文本、附件元数据清单、≤16 KiB 正文/≤64 项/≤24 KiB 总量与 UTF-8 截断/scrub 标记、`RFC822.SIZE` 超限/缺失的头部占位与不写原件/索引）及 `message.raw` 当前会话边界（基础工具面、`tools.allow`、前台/Fork 默认不可见、`not_found`/`scope_denied`/`raw_unavailable`）；`docs/design/spec/06-session-memory.md` 增 §6.1.2（转录正文是解码后文本、原件旁路与 `[mail raw retained: event_id=...; use message.raw to read it]` 提示、`SourceContext.sender_name`/解码主题与来源标记口径、存量不回填、原件按需读与入站 scrub、`inbound_drops` 一次性系统提示不写 transcript）；`docs/design/spec/09-admin-protocol.md` 补 `message.raw` 工具面可见性（`tools.list`/`tools.allow`/`Reception::READ_ONLY_TOOLS`/Fork `DEFAULT_READ_ONLY`/`front_desk_narrowed`/错误码/仅附件解出记 `FileWrite`）并保留已落地的 `inbound.drops.list` 只读命令口径；`docs/design/spec/10-security.md` 增 §10.9（`inbound_raw` 默认关闭/范围与热更新保旧、0700/0600 原子写与路径护栏、到期/孤儿/临时文件 sweep 与 v25 `inbound_raw_tombstones` 清理后 `raw_unavailable`、`[UNTRUSTED_MAIL_RAW ...]` 边界与不自动进 Prompt/不内联 base64、无秘密回显日志与未验证项）；`docs/design/spec/13-module-layout.md` 补 `mime.cr`/`message_raw_tool.cr`/`inbound_raw` 存储与 sweep/tombstone/`inbound_drops`/`inbound_sanitize.cr`/`gateway_inbound_{raw,sweep,drops}.cr` 落位；`docs/design/spec/14-roadmap.md` §M12.3 补 WP4 进度；`examples/config.example.yaml` 增顶层 `inbound_raw` 示例（默认关闭、25 MiB/30 天与合法范围）；`docs/design/proposals/email-inbound-normalization.md` 增 §5.7 实现回写/落地事实（实际 `max_message_bytes` 校验 `1..67_108_864` 字节与 §5.3 1 MiB 下界不一致已注明待 Maintainer/Coordinator 裁决；v24 `inbound_raw`、v25 `inbound_drops`+`inbound_raw_tombstones`、`Store#sweep`/1h 周期、`message.raw` 接口与错误码、charset 别名集、scrub 与提示上限）；`docs/design/README.md` 更新提案索引。未改 `src/`、`spec/`、`docs/design/plan/` 或裁决。E16 文档面：`ruby tools/check_docs.rb` FAIL 0、WARN 65（06-session-memory 原恰 400 屏幕行，按 WP4 回写后 423，新增 1 条体量提示；无死链/无行号锚/无新增长行提示）、`verify docs` 8 文档 ok=true、`verify anchors` 155 锚点 ok=true、示例 `examples/config.example.yaml` 经 `Loader.from_content` 装载（除既有 `persona_file` 缺失外仅 `inbound_raw` 校验通过；去掉该行后完整装载 `enabled=false/max=26214400/retain_days=30`）且 `InboundRawConfigValidation`/YAML Strict 模式校验通过、`git diff --check` exit 0；未实测真实 IMAP/真实邮件语料/三平台真实文件权限与 Windows charset 链，WP5 #1042 独立验收与 m12-gate M12.3 段待做。
- **email 体积预检、清理与丢弃可观测（M12.3-WP3 #1040）** (#1250)：`ImapClient` 新增 `max_message_bytes` 与 `RFC822.SIZE` 预检（`enabled` 与否均生效）：超限或缺失时不发 `BODY.PEEK[]`，只取 `BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)]` 并复用 WP1 头解码生成合法 UTF-8 头部占位（含原大小/上限与正文附件未下载说明，From/Subject/显示名可读，raw=nil），照常推进游标与投递且不落原件/不建索引；上限内（含等于）维持完整取信路径；adapter 连接/轮询传当前配置快照。新增 `src/platform/store/inbound_raw_sweep.cr`：v25 同时建 `inbound_drops` 与仅含 event_id/swept_at 的 `inbound_raw_tombstones`，`Store#sweep(now, retain_days=30, orphan_age=24h)` 删除到期 `inbound_raw` 行/`.eml`/attachments 目录（缺失文件告警并清行）、回收 mtime>24h 无索引孤儿 `.eml`/附件目录与残留 `.part`/`.tmp`、失败隔离并返回/记录各项计数；清理后 `message.raw` 对已清理项返回 `raw_unavailable`（未知/跨会话仍 `not_found`）。Gateway 启动同步一轮 + 周期默认 1h sweep，shutdown 停协程。新增 `src/platform/bus/inbound_sanitize.cr` 与 `InboundSanitize.message`（content/source.subject/source.sender_name 非法 UTF-8→U+FFFD，合法字节不变），接入 Bus#publish、schedule_input、前台 admission、Gateway#process_message、Store#append_transcript 与 `CommandRegistry.strip_email_quote_junk/parse`（合法输出/判定不变）。新增 `src/platform/store/inbound_drops_store.cr` v25 `inbound_drops` 表（id 自增、event_id、可空 session_key、channel_type/account_id/peer/reason/bytes/created_at/notified_at，(session_key,notified_at) 索引）及 Store 元数据读写/未通知/一次性标记；`gateway_inbound_drops.cr` 仅 email 写 `no_binding`/`admission_rejected`（含前台 rejected；duplicate/accepted/其它渠道不写），`GatewaySkills#turn_system_prompt` 把当前会话未通知 drops 附在系统提示末段并置 `notified_at`（一次、其它会话不可见、不进 transcript）。新增只读命令 `inbound.drops.list`（`src/admin/service/inbound_drops.cr` + handler/executor，注册 `Commands::COMMANDS` 79 条基线、IPC `CAPABILITIES` 与 `GET /api/v1/inbound.drops.list`，需管理 token/非匿名，`limit` 1..200 缺省 50 与可选 `session_key`，倒序返回元数据数组 `drops`，不含正文/原件/凭据）。新增 `spec/channels/email_precheck_spec.cr`（4 例）、`spec/platform/store/inbound_raw_sweep_spec.cr`（4 例）、`spec/platform/store/inbound_drops_store_spec.cr`（2 例）、`spec/platform/bus/inbound_sanitize_spec.cr`（3 例）、`spec/platform/cli/gateway_inbound_drops_spec.cr`（4 例）、`spec/admin/inbound_drops_command_spec.cr`（2 例）；更新迁移基线 v25、admin manifest 79 条与 spec 03/09/13/14/WBS。本地验证：新增 19 例 0 失败、既有相关定向 75+97 例 0 失败（1 pending）、合并 origin/main 后 24 例 0 失败、全量 3544 例仅既有 Windows 基线 4 项、format/ameba(1019)/check_docs(FAIL0 WARN64)/verify docs/anchors(156)/docs+e2e 测试通过、release build 11,792,896 字节。未验证：WP4 #1041 文档全量、WP5 #1042 独立验收、真实 IMAP/真实邮件语料、三平台真实权限与长期 sweep、完整 gateway 丢弃→提示端到端；未改 `docs/design/proposals/` 与 `examples/`。
- **新增 `mode: solo` 单 Agent 免编排模式**（跟踪 #1251）：顶层 `mode` 支持 `multi`（缺省）与 `solo`。solo 下空 `agents`
  仍内存补 `main`，恰 1 个（含 `agents.d` 合并）直接用其 id，>1 个拒绝启动与热更新；渠道入站（含群聊与 `weixin`/`qqbot`
  未绑定消息）与 workflow 新 run 全归唯一 agent（`RunSession` 单点派生 engine/hook 会话键、MCP 与终态 compaction 归属），
  显式 Binding / `workflow.agent` 指向其他 id 报错；历史/显式 workflow 会话经 `RunSession.lock_owner` 锁 `agent` 段到
  唯一 agent、保留其余段（聊天已 admission 批次调度会话键冻结跑完）。`agents.create` / `import` 回滚，扫码 `--agent` /
  `agent_id` 与 Web 表单留空（省略 `agent_id` 键，纯函数 `onboardingBeginBody`）默认取唯一 agent；TUI 免 binding 锁定
  唯一 agent，fork 分身用 `default_agent_id` 不硬编码找 `main`，`tools.list` 缺省 agent 随模式解析，Landing creator
  缺失提示按 solo 如实说明。热更新 `apply_config` 将 `@config` 与 `@rules` 收拢到所有可失败/让出步骤后的同一收尾点
  提交，`process_message`、hook 与终态封口同源已提交 `@config`，失败回滚不留被拒路由/跨快照窗口。按用户明确裁决，
  solo 主动放开群聊绑定独占与 owner-only 无绑定丢弃两道安全闸（`multi` 完全不变），spec 03/05/07/08/09/10/11 与
  README 已写明边界与风险。新增 6 份 solo spec 并扩充扫码、Onboarding、`tools_view`、`web_console_static` 四份既有 spec。
  实测：相关定向 104 例及 workflow/lock_owner 56 例 0 失败；format `--check`、全量 ameba（1013 文件 0 issues）、
  `check_docs`（FAIL 0 / WARN 64 与基线同）、全量 `verify docs` / `verify anchors`、`tools/tests` docs 与 workflows
  通过；全量 `crystal spec`（macOS 临时 Linux 链接守卫 + 独立缓存，守卫跑后零残留）3558 例、10 pending，3 failures /
  9 errors 共 12 项与干净 `git archive HEAD` 单跑这 12 例的结果（`12 examples, 3 failures, 9 errors`）逐项一致（5 MCP
  YAML 冒号、4 webhook 断管、3 端口 18791 占用），无 solo / 本次改动失败；生产二进制构建与 CLI 冒烟通过（多 agent solo
  拒启 exit 1；极简 solo 无 binding 启动后 `agents.list` 仅 `assistant`）。三位独立 Verifier 复核均 PASS。
  未实测：真实外部平台凭据下群聊与 owner-only 放开的真机收发、Web 表单浏览器点击截图。


- **Telegram `enabled` 装配/热更与配置热重载并发修复**：修掉「`telegram` 账号已设 `enabled: false` 仍 long-poll」的三处缺口——① `spawn_adapters` 与 `register_telegram_adapter`（`gateway_dispatch.cr`）原先只查 `credentials_complete?`，重启后 `enabled: false` 账号照样注册并由 `start_all` 拉起轮询，现统一以 `account.enabled? && account.credentials_complete?` 为准入；② `reapply_telegram_accounts`（`gateway_telegram.cr`）原先只按 ID 增删 diff，热更 `enabled` 变化不摘不起（实测 `trigger_reload` `accepted: true` 后仍 `bound=true` 继续轮询），且热新增不查凭据齐备导致 `accounts.create` 缺 `bot_token` 的 Q4 Telegram 账号在 `BotApi.new("")` 抛错并整次拒载，现按删除/停用/缺凭据摘除、新增/变更停旧起新、未变更且在册经 `telegram_same?`（比较 `enabled?` / `effective_bot_token` / `api_base_url`）保留原实例不重启；③ `ReloadManager`（`reload.cr`）原先无互斥锁且成功后的 `@mtime`/`@env_mtime`/`@agents_d_fingerprint` 在 `apply_config` 跑完后才从磁盘读取——并发 fiber 重载可交错覆盖 `CURRENT`/`@config`，且慢 `apply_config` 期间落盘的新文件 mtime 会被收尾记到旧内容上，令 `reload_if_mtime_changed` 永久误判无变化；现全程由 `@reload_mutex` 串行化（`on_apply` 禁同 fiber 同步重入）并在读盘/进 reload 时先取基线。新增 `spec/platform/cli/telegram_accounts_wiring_spec.cr`（4 例，本机 `FakeBotApiServer` 计请求数）与 `spec/platform/config/reload_spec.cr` 并发/mtime 基线 2 例：改前 5 例按预期失败、改后全过；定向 121 例 0 失败。门禁：format `--check` 0、ameba 1007 inspected 0 failures、check_docs FAIL 0 WARN 64、verify docs/anchors 与 tools/tests `workflows`/`docs`/`e2e` 通过；隔离实例新二进制四阶段实测通过（`enabled:false` 启动 0 请求 → `accounts enable` 后 2s 19 请求 → 手改 `config.yaml` `enabled:false` 热更自动停 0 请求 → 重启仍 0 请求）。全量 spec 在本机受既有问题未能全绿：5 份 M11 验收夹具无平台条件的 `--no-export-dynamic` 令全量链接失败（与今早基线同）；排除 `spec/acceptance/` 后 3421 例中 3 failures 7 errors 均为既有基线/本机环境（5 例 `mcp_client_config_spec` 样例 YAML 未引号冒号抛 `ConfigError`、3 例固定端口 18791 被本机常驻 gateway 占用、2 例 `hook_hmac_http_spec` macOS 早关连接写 RST），相关文件单跑原样复现。边界：`email`/`wecom`/`lark`/`slack`/`qqbot`/`weixin` 的 boot `enabled?` 过滤与部分渠道热更 `enabled` 缺口未在本轮扩大修改，已在 `docs/design/spec/11-hot-reload.md` 如实列明；`bin/sebas` 已重编，运行中 gateway 需重启加载新二进制。
- **主 turn 终答自动回投守卫：`message.send` 打回当前会话被拒，避免双条回复**：用户发消息后 Agent 既调用 `message.send` 回复当前会话又输出终答，或终答本身含发送报告，会收到两条消息。`Tools::ToolContext` 增 `auto_deliver_final_reply`（Runtime 主循环 round_ctx 置 true，gateway 自动投递 ctx 保持 false）；`MessageSendTool#run` 解析 adapter 后若 flag 为真且 `(adapter.channel_type, adapter.account_id, peer)` 与 `Platform::Bus::MessageSource.from_session_key(ctx.session_key)` 来源三元组相同，返回 `self_send_blocked`（Permanent，不落 memo、不发送、不触发 `message.sending`）；异 peer/账号与内部会话键（协作/分叉/工作流）不受限。工具协议提示与 `message.send` 工具描述同步声明终答自动发回当前会话、只对异 peer/账号使用 `message.send`；缺参错误改为 `channel/peer/content are required (account optional)`。新增 `spec/tools/executor_spec.cr` 守卫正反例、`spec/platform/cli/react_loop_spec.cr` gateway e2e（用户只收一条终答）；文档回写 spec 04/05。
- **HTTP 管理 token 支持 config.yaml 与 .env 配置**：`gateway.http` 新增可选 `token`（字面量或 `"${SEBAS_HTTP_TOKEN}"`，空白/首尾空白/控制字符装载期拒启），`.env` 的 `SEBAS_HTTP_TOKEN` 经既有 `Env.load_path` 注入进程环境后同链生效；解析优先级为非空 `gateway.http.token` > 进程 `SEBAS_HTTP_TOKEN` > `.env` 的 `SEBAS_HTTP_TOKEN`，全部缺失时 `auth: token` 保持 fail-closed（API 401）。热更新在可失败装配步骤全部成功后经 `Admin::HTTP::Server#update_token` 原子替换管理 token（失败保旧 token），token 不写日志与响应、不进 `SelfConfigView`。文档回写 README、§3.4/§9.1/§11.4 与 `examples/config.example.yaml`；新增 `spec/platform/config/http_token_config_spec.cr` 与 `spec/platform/cli/gateway_http_token_spec.cr`，并扩展 `spec/admin/http_spec.cr`。
- **webhook 入站安全独立验收、故障注入与 M12.2 门禁证据（M12.2-WP5 #1030）** (#1243)：新增独立验收夹具 `spec/support/m12_2_acceptance_support.cr`（隔离临时目录/临时 SQLite、回环 HTTP、真实 Gateway/vault/CLI、真实 IPC `Admin::TUI::Client`、审计捕获、schema/ledger 查询）与两份验收 spec：`spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr`（10 例，覆盖 E1–E16：legacy 行为不变、security 解析校验与字段定位、CLI set/delete/rotate 不回显、hmac 无 Bearer 正向/原始 body/头与时间窗拒签、Idempotency-Key 强制与重放去重、默认 5.0/10 与自定义限流/隔离/回填/重载重建、非回环 mode none/legacy 告警、`metrics.hooks` HTTP/IPC 同形与计数/重启清零、`metrics.scheduling` 对照、审计精确行与拒绝无 admission/无表/无 ledger、热重载与示例/文档同步）与 `spec/acceptance/m12_2_webhook_fault_acceptance_spec.cr`（6 例：vault 损坏/缺失 fail-closed 恢复、secret 轮换并发竞态、固定时钟时间戳边界、重载与请求并发、桶满回填/1 MiB 与容量满/legacy 无审计、每请求 policy 快照 seam）；`docs/design/review/m12-gate.md` §7 并入 M12.2-WP5 证据段（E1–E16 对照、故障注入与对照组、六条 No-Go 未复现、未验证清单、发布检查清单与判定），`docs/design/plan/wbs/m12-webhook-ingress-security.md` 补 WP4/WP5 记录与状态/合计（8–12.5 pd 不变）、`docs/design/plan/schedule/gates.md` 补 M12.2 进度回写。验收如实记录既有 scheduling 边界：1 MiB 为 HTTP 限读上限，默认 `max_pending_bytes=262144` 使合法 ≤1 MiB 但 >256 KiB 的 body 在 admission 处回 429 capacity_exceeded（>1 MiB 仍 413），未修产品源码；未改 `docs/design/proposals/` 与 `src/`。本地验证（最终 head）：验收 16 例 0 failures（10.47s）、定向 110 例 0 failures（17.0s）、全量 3525 examples 0 failures 0 errors 11 pending（6:17）、format exit 0、ameba 1006 inspected 0 failures、release build 234.3s/26,217,669 bytes、release CLI smoke 三子命令 exit 0、`check_docs` FAIL 0 WARN 64、改动文档 `verify docs` 与 anchors 通过；验收夹具对 debounce 批次做短窗 drain 并在 `gateway.shutdown` 前等批处理完成，避免遗留后台 worker 影响后续 spec；PR #1243 CI 两平台全绿（run 51774626462 / 51774626337，Ubuntu 8m58s、Windows 10m53s）。未验证：真实 TLS 反代/公网暴露、外部调用方联调、多实例共享 vault、真实高流量分布与时钟漂移、OS 级多进程强杀、macOS 腿；独立 Verifier 终验与 Maintainer Go/No-Go 待做，M12 其余子期清零前不打 v0.10.0 tag。
- **email 原件留存与 message.raw（M12.3-WP2 #1039）** (#1242)：新增顶层 `inbound_raw` 配置（`src/platform/config/inbound_raw_config.cr`）——`InboundRawConfig`（`enabled` 缺省 false；`max_message_bytes` 缺省 26_214_400、合法 1..67_108_864；`retain_days` 缺省 30、合法 1..365）与 `InboundRawConfigValidation`；Loader 原始 YAML 未知键/非 mapping/错误类型/越界拒绝（定位 `inbound_raw.<field>`）且 typed 范围校验，热更新失败整体保留旧配置；`Config` 增 `inbound_raw`。Store 新增 v24 `INBOUND_RAW_SCHEMA_V24`（`inbound_raw` 表 `event_id` 主键 + `session_key/channel_type/account_id/peer/bytes/sha256/path/received_at` 与 `(session_key,received_at)` 索引）及 `src/platform/store/inbound_raw_store.cr`：`InboundRawFiles` 以 `<data_dir>/inbound_raw/<sha256(event_id)>.eml` 同目录 temp+fsync+rename 原子写（目录 0700/文件 0600、相对 data_dir 路径、拒绝绝对/盘符/`..`/越界），附件解出到 `<hash>/attachments/<seq>-<净化名>`（basename/去控制符/Windows 非法字符/限长/0600/0700）；Store 暴露受控文件读写、`record_inbound_raw`（仅文件存在时 `INSERT OR IGNORE` 幂等，bytes/sha256/path 从实际文件回读）、`insert_inbound_raw`、`inbound_raw?/inbound_raw`、`inbound_raw_for_session`（倒序）、`delete_inbound_raw`。email adapter 增 `inbound_raw` 快照（启动、热更新、账号新建与凭据轮换四路径同源，Gateway 重载后更新已运行 adapter）并在 `event_id` 派生后、推进游标前写 raw（写盘失败/超限/未配置仅 warn 含 event_id 不含正文或秘密，仍投递解码正文且无提示）；仅成功留存时正文末附 `event_id`+`message.raw` 提示；`MailSummary` 尾置 `raw`；`Mime.inspect_document` 增解码附件字节/部件树摘要/html-text 回退原件视图。Gateway 普通与前台 admission accepted 后经独立 `GatewayInboundRaw#index_inbound_raw` 写索引（duplicate/rejected/无原件不写、重复 accepted 幂等；守住 `gateway_dispatch.cr` ≤400 体量纪律）。新增 `src/tools/message_raw_tool.cr` 注册进 `Tools.default_registry` 基础面（Safe/Low/FileWrite/自记账）：当前会话无参清单≤50 条、`event_id` 结构、`part(raw|html|text)` 分页（offset≥0 默认 0、max_chars 1..8000 默认 4000、Unicode 标量切、raw UTF-8 replacement）、`attachment`（序号或文件名解出不回 base64）；成功输出恒包 `[UNTRUSTED_MAIL_RAW ...]...[/UNTRUSTED_MAIL_RAW]` 并改写内容中伪造边界；仅按 `ctx.session_key` 查询，foreign/unknown 同 `not_found`、不同 `session_key` 为 `scope_denied`、关闭/到期/缺失/损坏/越界 path 为 `raw_unavailable`、无 part/附件为 `part_unavailable`；不进 `Reception::READ_ONLY_TOOLS` 与 Fork 默认只读档；仅实际附件解出记一笔 `FileWrite`。新增 `spec/platform/config/inbound_raw_config_spec.cr`（4 例）、`spec/platform/store/inbound_raw_store_spec.cr`（5 例）、`spec/channels/email_raw_retention_spec.cr`（4 例）、`spec/tools/message_raw_tool_spec.cr`（6 例）、`spec/platform/cli/gateway_inbound_raw_spec.cr`（3 例）；文档回写 spec 03/13/14 与 WBS。定向 22 例 0 失败、既有相关定向 238 例 0 失败（1 pending）、全量 3509 例仅既有 Windows 基线 4 项、format/ameba(1003)/check_docs(219, FAIL0)/verify docs/anchors(156) 通过、release build 11,739,136 字节。未验证：WP3 #1040 取信预检/sweep/入站 scrub/丢弃可观测、WP4 #1041 文档全量、WP5 #1042 独立验收，以及真实 IMAP/真实语料/三平台权限与完整 gateway 端到端；未改 `docs/design/proposals/` 与 `examples/`。
- **webhook 入站安全契约与文档回写（M12.2-WP4 #1029）** (#1241)：`docs/design/spec/07-orchestration.md` §7.6 补 `trigger.security` 字段形态（`mode: none|hmac` 缺省 none、`timestamp_tolerance_seconds` 仅 hmac 1..3600 缺省 300、`rate_limit.rps|burst` 缺省 5.0/10）、装载/写命令/重载同路径校验、webhook 鉴权与 401/400/413/429/202/404 响应闭集表、hmac workflow 示例；`docs/design/spec/09-admin-protocol.md` §9.2/§9.3 补 `metrics.hooks` 索引、`GET /api/v1/metrics.hooks` 与 IPC 同源、管理面认证、响应 JSON 形状与八计数/字段索引；`docs/design/spec/10-security.md` §10.8 补 per-hook vault 凭据、HMAC/时间窗/当前值、per-hook 限流、审计 reason 闭集、无 security 兼容边界与非回环 mode:none 告警（含告警文本形）；`docs/design/spec/11-hot-reload.md` 补 `mode`/容差/`rate_limit` 随 workflow 重载下一次请求生效（无需重启）；新增 `examples/workflows/webhook-hmac.yaml`（占位、无 secret，经 DSL Parser/Validator 与 WorkflowDirectory.classify 实测 `errors=[]`/`Loaded`）；提案 `docs/design/proposals/webhook-ingress-security.md` §5 清单销账并新增 §5.1 实现偏差/落地事实（含 `metrics.hooks` 未装配 503、告警精确文本、审计 reason 闭集）；`docs/design/README.md` 同步提案进度索引；顺带清理 CHANGELOG 合并遗留的 diff3 标记行。未改 `src/`、`spec/` 与契约裁决口径；WP5 独立验收/故障注入（#1030）、真实公网 TLS 与外部调用方联调、三平台外真机待验证。
- **渠道入站消息 debug 日志：统一打印元数据与 Lark 内部 ID** (#1240)：`Bus#publish` 在 debug 级为每条入站 `InboundMessage`（路由/绑定判断前，无匹配 Binding 的消息也可见）打印 `channel` / `account` / `peer` / `conversation_type` / `sender_id` / `event_id` / `message_id`，存在时追加 `thread_id` / `team_id` / `ts` / `subject`；Lark 群聊 `peer=oc_<chat_id>`、消息作者 `sender_id=ou_<open_id>`，私聊 `peer=ou_<open_id>`；正文经 `debug_text` 截断 800 字符并转义为单行，info 级别不输出；移除 gateway consumer 中旧的重复 debug 行。
- **webhook per-hook 限流、暴露告警与 metrics.hooks（M12.2-WP3 #1028）** (#1238)：新增 `src/admin/http/hook_observability.cr`（`HookMetrics`：按 hook 维护 mode/rate_limit/八计数器，`configure` 重建 `Channels::Common::RateLimiter` token bucket（burst 容量/rps 回填、非阻塞）、`loopback_bind?`、只读 snapshot）；`Admin::HTTP::Server` `/hooks/<name>` 每请求计 requests，并按当前策略在鉴权（hmac 含 Idempotency-Key）通过后、admission 前限流（`security` 存在才启用，缺省 5.0/10、支持 `rate_limit` 覆盖；超限 429 `{"error":"rate limited","retryable":true}` 不入 admission；鉴权失败/缺 key/超限体不扣令牌；无 security 不建桶；`mode: none` 保持 401→413 顺序）；hmac 拒绝及 mode none 的限流/超限体/容量满等记 `sebas.gateway` `audit:` warn（只含 hook/reason/status，不落请求体/签名/时间戳原值/secret/Authorization；无 security legacy 不新增审计），容量拒绝由 `handle_hook_submission` 计 capacity_exceeded；`GatewayHooks` 启动与每次 workflow 重载后按已注册 webhook 重建桶（旧桶清零、保留仍存在 hook 的计数、消失行移除、新 hook 从零），并在非回环 bind 且存在 effective mode=none webhook 时记一条含 bind/hook_count/hooks 名单的 warn（不阻断；回环或全 hmac 不告警）。新增 `src/admin/service/command_handlers/metrics.cr` + `Commands#metrics_hooks` + `metrics.hooks` 只读命令（`GET /api/v1/metrics.hooks` 与 IPC 同形、registry 78 条基线、`CAPABILITIES` 同登记、需管理面 Bearer、无入参、未装配 503；按 hook 名排序返回 mode/rate_limit/八计数器，进程内、重启清零、查询无副作用、未知 hook 不建行）。新增 `spec/admin/hook_observability_spec.cr`（6 例：快照/限流隔离与回填/默认值/reload 重建/loopback/registry 未装配与 wired），并在 `spec/platform/cli/hooks_hmac_e2e_spec.cr` 增 3 例（E10 默认与自定义/隔离/未鉴权与缺 key 不扣令牌/回填/重载清桶 + E15 metrics.scheduling 对照；E12 HTTP/IPC 同形与 cap/legacy 计数/查询无副作用/重启清零 + E13 验签/缺 key/超限体/限流/容量满 audit 精确行与无敏感输入；E11 非回环 mode none `warn_hook_exposure` 与重载 warn/全 hmac 不 warn，loopback 矩阵见单测）；文档回写 spec 07/09/10/11/13/14 与 WBS。本地验证：format exit 0、ameba 994 inspected 0 failures、定向 57 例 0 失败、全量 3487 examples 0 failures 0 errors（pending 10–11 为环境条件性跳过）、check_docs FAIL 0 WARN 64、verify docs/anchors 通过。未验证：WP4 #1029 文档/示例、WP5 #1030 独立验收/故障注入、真实公网 TLS 与外部调用方联调、三平台外真机；未改 `docs/design/proposals/` 与 `examples/`。
- **webhook HMAC 验签与防重放（M12.2-WP2 #1027）** (#1237)：新增 `src/platform/keys/hook_hmac.cr`（HMAC-SHA256：`X-Sebas-Timestamp` ASCII 十进制 Unix 秒、`X-Sebas-Signature: sha256=<64 位小写 hex>`、签名串 `<timestamp 原文>.<原始请求体字节>`、双向时间窗边界相等通过与容差 1..3600、头形态/时间戳解析、等长补零走 `Crypto::Subtle.constant_time_compare` 不因长度不符提前短路）；新增 `src/admin/http/hook_auth.cr`（`HookPolicy`/`HookAuthOutcome` 值对象）；`Vault#current` 与 `EncryptedFileVault#current` 以锁内 `reload!`+`get` 原子读取盘上当前值并串行化 set/get/delete/reload，`HookSecretStore#current` 每次验签调用，rotate 后旧值下一次请求 401/新值即生效且无需重启。`Admin::HTTP::Server` 增 `hook_policy_resolver`/`hook_verifier`/`hook_audit` seam：每请求从当前已注册 workflow 取一次策略快照；`mode: hmac` 不查全局 Bearer、也不要求全局管理 Bearer 存在（忽略旧 Authorization），顺序为头形态（401 `{"error": "unauthorized"}` 统一 body）→ 1 MiB 限读（413）→ 时间窗/当前 secret/签名（401，secret 缺失或读取失败 fail-closed 归 `secret_unavailable`）→ hmac 缺或空白 `Idempotency-Key`（400 `{"error": "idempotency key required"}`）→ 既有 admission/202 duplicate/容量 429；`mode: none`、无 `security` 与未知 hook 保留原 Bearer 闸与 401/413/404/202/429 顺序、随机 event_id、容量与去重语义。`GatewayHooks#wire_hook_handler` 注入策略查询、当前 secret 验签与 `sebas.gateway` 审计警告行（只含 hook/reason/status，不含请求体/签名/时间戳原值/secret/Authorization）；`trigger.security` 改 mode/容差或非法配置热重载在下一请求生效/保旧注册（E14）。新增 `spec/platform/cli/hook_hmac_spec.cr`（6 例：独立 Node 向量、验签/时间窗/格式/等长比较、vault rotate 与并发串行/reload）、`spec/admin/hook_hmac_http_spec.cr`（3 例：hmac 无 Bearer/失败矩阵统一 401/顺序/幂等/413、legacy/none/unknown 对照、全局 token 存在与缺省）与 `spec/platform/cli/hooks_hmac_e2e_spec.cr`（4 例：真实 Gateway 无全局管理 Bearer 正向/原始 body/回放 duplicate/审计/secret_unavailable 与损坏 vault、rotate 旧 401 新 202 与并发、E14 模式/容差热重载与非法保旧、无 security/mode none/未知/413/duplicate/容量 429 对照组）；文档回写 spec 07/10 §10.8/11/13/14 与 WBS。本地验证：format exit 0、ameba 991 inspected 0 failures、定向 33 例 0 失败、全量 3475 examples 0 failures 0 errors 10 pending、check_docs FAIL 0 WARN 64、verify docs/anchors 通过。未验证：WP3 限流/暴露告警/`metrics.hooks`（#1028）、WP4 文档/示例（#1029）与 WP5 独立验收/故障注入（#1030）；真实公网 TLS 反代与外部调用方联调未实测；未改 `docs/design/proposals/` 与 `examples/`。
- **webhook per-hook secret 与 trigger.security 配置（M12.2-WP1 #1026）** (#1236)：新增 `src/orchestration/dsl/trigger_security.cr`——`TriggerSecurity`（`mode none|hmac` 缺省 none、`timestamp_tolerance_seconds` 缺省 300/1..3600 仅 hmac、`rate_limit`/`TriggerRateLimit` 缺省 `rps=5.0`/`burst=10`）与解析/纯校验；`DSL::Trigger` 尾置可选 `security` 保持旧三参构造兼容，`Parser.parse_trigger` 解析 `security`、`Validator.validate` 纯校验，未知键/非 mapping/错误类型/越界与非正或非有限数值/`mode:none` 显式容差/非 webhook trigger 声明均在装载、写命令与热重载同路径拒绝并定位 `workflow.<id>.trigger.security.<field>`（非法更新不落盘、热重载保旧注册；无 security workflow 解析结果不变）。新增 `src/platform/keys/hook_secret_store.cr` `HookSecretStore`（`hooks/<name>/secret` 扁平命名空间、名字允许 `/`、get/set/delete/rotate/exists，空/控制名与空 secret 拒绝，rotate 要求存在并即时覆盖无宽限）及 `src/platform/cli/{hooks_secret_command,hooks_command,hooks_cli_wiring}.cr`——`sebas hooks secret set|delete|rotate <name>`：仅从 stdin 读一行（与 mcp token 同口径，空/空白拒绝）、set 已存在非零并提示 rotate、delete 幂等、rotate 要求存在即时覆盖、不接受 argv secret、不回显/不写日志、成功回执仅含 hook 名与动作、不依赖 gateway 且无 status 子命令；`CLI.run` 分派 `hooks` 并新增可选 `stderr` 注入。新增 `spec/orchestration/trigger_security_spec.cr`（7 例：解析 defaults/边界/非法矩阵/非 webhook/Validator/装载写命令热重载同拒/disabled/旧三参对照）与 `spec/platform/cli/hooks_secret_command_spec.cr`（7 例：vault 命名空间与加密回读、set/rotate/delete/空输入/argv/CLI.run 无 secret 回显）；文档回写 `spec/07`、`spec/13`、`spec/14-roadmap` 与 WBS。定向 14 例/联合 86 例 0 失败、全量 3462 例仅既有 Windows 基线 4 项、format/ameba(986)/check_docs(219, FAIL0)/verify docs/anchors(157)/docs+e2e 通过。未验证：HTTP HMAC 验签/防重放/去 Bearer/Idempotency-Key（WP2 #1027）、per-hook 限流/告警/metrics.hooks（WP3 #1028）、文档全量与独立验收（WP4/WP5 #1029–#1030）、真实 gateway HTTP 与 OS keyring CLI 子进程成功路径；未改 `docs/design/proposals/` 与 `examples/`。
- **MCP Client 只读管理面：IPC/HTTP 四命令、CLI 与 sebas-web 只读视图（M12-WP3 #1018）** (#1234)：新增 `Admin::Service::McpView`（`src/admin/service/mcp_view.cr`）与四条 `GET /api/v1/<name>` 命令 `mcp.servers.list`、`mcp.servers.get {server_id}`、`mcp.bridge.tools.list {server_id?}`、`mcp.calls.get {request_id}`（registry 73→77，IPC/HTTP 共用同一 `Commands` 实例并返回同一 JSON）；读取当前 generation `RuntimeSnapshot`/Manager：server 状态/transport/enabled/协议版本/延迟/脱敏 last_error/目录计数/generation，`get` 附安全配置白名单 `config`（transport/enabled/tool_policy/预算/auth 模式与 scopes，不含 env/URL/token_ref/client_id/命令）与有界脱敏 `discovery_errors`；`mcp.bridge.tools.list` 返回全名/来源 server/remote_name/kind（remote|generic）/source/risk/replay/side_effect/approval_required/approval_policy/schema 摘要（type/properties/required/字节数/sha256，不含完整描述）/visible 与 excluded_reason；`mcp.calls.get` 只返回 request_id/server_id/tool/generation/status/started_at/duration_ms/error_code/summary{category,bytes,digest,truncated}；未知 server/request 404 `not_found`、缺/空/非字符串参数 400、未装配或快照缺失 501 `unavailable`、空配置 200 空数组；不直读 SQLite/vault、不为读取主动建立远端连接、无写命令、不含 token/env/URL/完整正文；既有 `mcp.tools.*` Server Facade IPC 帧语义与认证路径不变。Gateway 经 `gateway_mcp_admin.cr` 注入当前 `@mcp_runtime`（reload 后即见新 generation，删除 server 不再可见）；CLI 新增 `sebas mcp servers list|get <server_id>`（经既有 IPC discovery/TUI client 调共享服务、人读渲染、缺 discovery 报 unavailable、not_found 明确报错，原 serve/token 不变，无配置时默认取 `<home>/data` discovery）；`examples/mcp/client.example.yaml` 与 README 提供双 transport 安全样例（默认 disabled、不含真实凭据，经 Loader 装载验证）。sebas-web 独立 PR ShiningRay/sebas-web#25 将 `/mcp` 占位改为只读 `McpPage` 并把 Coverage 行转 wired，无写按钮/表单、仅同源 admin HTTP；本地 lint/build 通过并经 headless Edge 对 normal/degraded/empty/unavailable 四态与 Coverage 行断言。文档回写 spec 09（四条 GET/77 基线/边界）、10 §10.7（default-deny/SSRF/凭据/进程/只读管理面）、11（只读快照随 generation）、13（模块落位）、14（WP3 进度）、WBS、两份提案回写及 `docs/design/review/m12-gate.md` E1–E16/未验证项/发布清单；本地验证：format exit 0、ameba 971 inspected 0 failures、定向 64 例 0 失败、全量 3432 examples 0 failures 0 errors 10 pending、`check_docs` FAIL 0 WARN 64、`verify docs`/anchors 通过、release build 25,892,608 字节（`sebas 0.8.0 (8a4e90fda003)`）。未验证：真实外部 MCP/OAuth、公网部署、真实 gateway 的浏览器联调、Firefox/Safari/mobile、macOS/POSIX 进程树；M12.2-WP5 #1030 未过不宣称 M12 完成。
- **Agent 广播核心与持久化（M12.6-WP1 #1065）** (#1231)：新增 `src/orchestration/notices/{notices,types,errors,admission,broadcaster}.cr`——`Broadcast`（`broadcast_id/kind/severity/title?/body/source/created_at/targets_snapshot`）、`BroadcastDelivery`（确定性 `delivery_id=notice:<broadcast_id>:<agent_id>`、`session_key=agent:<agent>:internal:notice:system`、状态/原因/批次）、`BroadcastReceipt`（`broadcast_id/total/accepted/duplicate/rejected[{agent,reason}]/skipped[{agent,reason}]`，数组按 agent 排序且 `total=accepted+duplicate+rejected+skipped`）；校验 severity 闭集、kind/source 短标识、broadcast_id/target 词法、title ≤256 字节、body 非空合法 UTF-8 且 ≤ `notices.max_body_bytes`、目标去重排序且 ≤ `notices.max_targets`（默认 100/4096），超限/非法抛带稳定 code 的 `ValidationError` 且不建广播行；内容 SHA-256 指纹下同 `broadcast_id` 同指纹重发幂等、targets 快照冻结、accepted 计 duplicate 不再入队、rejected/skipped 重试，不同指纹抛 `BroadcastConflictError`（`broadcast_id_conflict`）；admission 回调外部注入（核心不依赖 Gateway），部分失败逐目标入账不回滚、无自动重试、回调支持 `AdmissionOutcome` 与 Bool/Symbol/String/nil 简写；新增 `src/platform/store/notice_store.cr` 与 store 迁移 v23（不改既有迁移）：`broadcasts` 主键/created_at 索引、`broadcast_deliveries` 主键 `(broadcast_id,agent_id)`/`delivery_id UNIQUE`/`(broadcast_id,status)` 索引、severity/status/reason DB CHECK，提供首建事务、按 id/最近列表、逐目标更新、计数与状态计数方法；更新既有多版本迁移断言（v22 后尾号 v23）；新增 `spec/orchestration/notices_spec.cr`（8 例）与 `spec/platform/store/notice_store_spec.cr`（3 例）覆盖 E1–E4、幂等/重试/冲突/部分失败/上限/reopen 回读/v22→v23 旧数据不变；文档回写 spec 03/13/14 与 WBS。全量 3432 例仅既有 Windows 基线 4 项、format/ameba(971)/docs/e2e/anchors/verify docs 通过。未验证：notice 会话/admission 接线（WP2 #1066）、管理命令与 notices 配置热更新（WP3 #1067）、账号健康事件源/合并限流（WP4 #1068）、真实 Gateway/调度/崩溃时序；未改 `docs/design/proposals/` 与 `examples/`。
- **流式 provider 响应 null JSON 字段解析修复** (#1233)：修复 OpenAI-compatible 流式响应在 `include_usage` 下中间分片携带 `usage: null` 时崩溃（此前 `JSON::Any#[]?` 对 null 取键抛 `Expected Hash for #[]?(key : String), not Nil`，用户收到 `(provider error: provider stream failed: ...)`）；新增 `JsonField.get` 统一把缺失 / JSON null / 非对象视为 `nil`，`Usage.from_openai` / `Usage.int_field` 与 OpenAI、Anthropic 流解析器及 `error` 提取改为 null-safe（支持对象与字符串 error）；新增 `usage: null` 中间分片、`delta: null`、`error: null`、字符串错误帧与 Anthropic null 字段回归测试；相关 provider spec 22 例通过。
- **MCP Client 监督与生产装配：双 transport、目录桥接、default-deny 与 generation（M12-WP2 #1017）** (#1230)：新增 `Mcp::Client::Manager`/`ServerRuntime`/`RuntimeSnapshot`/`CallRecord`（每 enabled server 监督 fiber 状态机、有界指数退避抖动重连、目录/ttlMs/cacheScope/分页 cursor/`list_changed` 失效、并发预算、默认最近 1000 条有界调用记录与仅类别/字节/digest/truncated 的安全摘要、opaque request_id、只读查询端口）；`StdioClient`/`HttpClient` 补分页/逐条容错发现/握手回退/停止与失败候选进程回收，idle 回收降级为可重连 degraded；`StdioTransport` 显式 env 仅覆盖白名单平台变量的 minimal env；`DestinationGuard` 连接时重新解析并逐 IP 校验 DNS、拒绝私网/回环/CGNAT/链路本地/保留/完整 IPv6 与 IPv4-mapped/NAT64/6to4、userinfo/fragment/非 HTTPS（测试例外仅显式环回/测试地址）并用通过校验的数值 IP 实际 dial；`StreamableHttpTransport` 响应/SSE 上限与停止关闭活跃连接；`Auth::ClientAuth` 以 server/alias 与 metadata issuer/resource 构造 bound ref（alias 命中 `mcp/<server>/<alias>` slash vault，不调用丢绑定 `TokenRef.parse`）、401 强制刷新一次、失败缺令牌 degraded 不无鉴权重试且秘密不回显；`Bridge` 批量入口逐条隔离 `ConflictError`/`NamingError`、保留 annotations 并稳定映射 timeout/cancelled/outcome_unknown/auth/busy/unavailable；`Catalog` scope fail-closed/`context_scope` 消费 `ToolContext` 与四个通用 resource/prompt 工具动态 provider；`Tools::Face` 新增 MCP 来源投影与 default-deny 精确全名 allow（`*` 不隐含放行 MCP），不写共享默认 Registry；`DSL::Validator` 语法放行合法 `mcp.*`，`Engine` 按 `workflow.agent`（缺省 main）重查精确 allow、注入有效 ledger/approvals/独立 request_id 且未授权不进入远端；Gateway 装配当前 `RuntimeSnapshot`，`GatewayReload` 先 prepare 候选 generation 再原子提交并 seal/drain/stop 旧代，删除立即从新投影消失、旧在途保留旧 generation/身份、失败回收候选并保留旧快照，shutdown 先 seal 再 drain/stop；`gateway_turn.cr` 承接 `agent_turn` 以守住 `gateway.cr` ≤400 行；文档回写 spec 03/10/11/13/14 与 WBS。新增 `spec/mcp/{manager,client_auth_http,destination_guard,runtime_snapshot}_spec.cr`、`spec/tools/face_mcp_spec.cr`、`spec/orchestration/mcp_workflow_spec.cr`、`spec/platform/cli/gateway_mcp_client_spec.cr` 与 fake server/HTTP OAuth fixtures；定向 106 例 0 失败、全量 3404 例仅既有 Windows 基线 4 项、format/ameba(958)/docs/e2e/anchors/verify docs 通过。未验证：真实外部 MCP/OAuth/公网 TLS/DNS rebinding、macOS 腿、IPC/CLI/sebas-web 只读管理面（WP3 #1018）；未改 `docs/design/proposals/` 与 `examples/`。
- **M12.3-WP1 email 入站 MIME 解析与正文渲染（#1038）** (#1229)：新增纯 Crystal `src/channels/email/mime.cr`——头名大小写不敏感与折叠续行、参数化 boundary、递归 multipart（深度 16／部件 256）、alternative/related/mixed 正文选择、部件级 CTE（base64 空白/缺 padding 容忍、QP、7bit/8bit/binary）、charset 原生 UTF-8/ASCII/Latin-1/Windows-1252 与 GB2312/GBK→GB18030、Big5、Shift_JIS 等转码（未知/不可用/非法字节 scrub 为 U+FFFD 并首行稳定标记，异常不逃逸）、RFC 2047 Subject/From 显示名解码（坏词原样保留）、HTML 仅经 `Tools::Web::Extractor.extract_html`（提取为空不回退原始 HTML）、附件仅元数据；`ParsedMail` 暴露 from/from_display/subject/date/message_id/in_reply_to/references/text/html/attachments/warnings；`render_body` 输出可读纯文本+附件清单（text ≤16 KiB 按 UTF-8 边界截断、清单 ≤64 项、总长 ≤24 KiB、`[email body empty]` 占位）；`ImapClient#parse_message` 返回 `ParsedMail`，adapter 只消费 `ParsedMail`；`SourceContext`/`MessageSource` 新增可选 `sender_name` 并进入首行来源标记（其它渠道缺省不写，`Message-ID`/`In-Reply-To`/`References` 不改线程/会话键）；新增 `spec/channels/email_mime_spec.cr`、`spec/channels/email_adapter_mime_spec.cr`、`spec/platform/bus/message_source_sender_name_spec.cr`、`spec/agents/email_mime_gateway_spec.cr` 覆盖 E1–E6 与 #1011 十类样本；文档回写 `docs/design/spec/13-module-layout.md` 与 WBS 进度。未验证：Windows 本地探针通过 GB2312/GBK/GB18030/Big5/Shift_JIS，Linux/macOS 与真实 IMAP/真实语料未实测（待 CI 与 WP5）。
- **MCP Client 配置模型 `mcp.servers` 与双 transport 静态校验（M12-WP1 #1016）** (#1227)：`McpConfig` 新增 `servers : Hash(String, McpClientServerConfig)`（缺省 `{}`）与 `McpClientAuthConfig`；共同字段缺省 `enabled=true`、`timeout_ms=30000`、`max_concurrent_calls=4`、`max_response_bytes=262144`、`tool_policy=default-deny`，stdio 另有 `idle_timeout_ms=300000`、`command`/`args`/`cwd`/`env`，HTTP 有 `url`/`auth`；既有 `mcp.server` 形状未改。Loader 原始 YAML + typed 两层静态校验（不访问网络）：未知键/跨 transport 字段/类型错误/未知或缺失 transport/非正预算/非法 `server_id`/`tool_policy != default-deny` 拒绝；stdio `command` 必填、argv 不经 shell、`cwd` 相对配置目录解析并固定为快照绝对路径、`env` 仅允许 `StdioTransport::ENV_WHITELIST` 内非秘密键；HTTP `url` 仅 HTTPS、禁止 userinfo/fragment/非法端口/`localhost`/回环/私网/链路本地/保留地址（含完整 IPv6 范围与 IPv4-mapped/NAT64 内嵌地址），无 YAML `allow_private` 旁路；`auth` 可选，声明时强制 `client_id`/`token_ref`/`mode=oauth` 与字符串 `scopes`，未知/明文 token 字段拒绝且错误不回显 secret 值。新增 `src/mcp/auth/client_token_ref.cr` 校验 `mcp/<server>/<alias>` 稳定 vault 别名（server 段与配置 key 一致，alias 仅要求 `Bridge::Naming` 标识符、不要求 16 位 digest；不调用会丢 issuer/resource 的 `TokenRef.parse`，不读 vault、不发起连接）。任一 server 非法使整份候选配置装载失败，`ReloadManager` 保留旧配置与旧 `mcp.servers` 快照对象；旧 `mcp.server` 与既有配置对照组不回归。新增 `spec/platform/config/mcp_client_config_spec.cr`、`spec/mcp/client_token_ref_spec.cr`（11 例）覆盖 E1/E2/E10 静态负例与 secret 不回显；文档回写 `spec/03`、`spec/13`、WBS 与 `14-roadmap.md`。未验证：Client Manager/生产连接/真实 OAuth/连接时 DNS/IP 护栏与显式测试例外注入属 WP2；未改 `docs/design/proposals/` 与 `examples/`。
- **M12.9-WP1 自身生效配置视图投影器（#1164）** (#1228)：新增 `src/agents/self_config_view.cr`——`SelfConfigView` 纯投影器（输入配置快照、`Providers::Resolution`、`Tools::Face` 与可见技能列表；不读文件/ENV、不返回 raw 文档），输出 JSON 友好稳定排序、顶层 `schema_version`（1）与自身 `agent_id`，四分区闭集 `model`/`limits`/`tools`/`skills` 带 `source` 与逐字段 `sources`（`default`/`global`/`agent`/`unavailable`）；`model` 输出生效 model/provider、有序 fallbacks 与 `api_key.status`（仅 `configured|missing`，不读回明文）；`limits` 输出 memory（window/inject/consolidate/history）、compaction（enabled/idle_after_seconds/min_tokens/prefix_segments/token）与 retry 生效值；`tools` 输出 allow raw/normalized、生效工具名与排除原因（`{name, source, reason}`）；`skills` 输出 allowlist 与可见技能名；未知/未装配字段显式 `null` 且 `sources=unavailable`；脱敏边界不返回原始 YAML、环境值、API key/token/密码/私钥/vault 明文、provider base_url/连接串、其他 agent 或运维面字段；抽取共享原语 `src/agents/provider_secret_status.cr`（`ProvidersView` 与 `SelfConfigView` 共用 configured|missing 判定）与 `src/tools/view_projection.cr`（`ToolsView` 与 `SelfConfigView` 共用 allow 归一化、来源/副作用词与 Face 差集序列化），旧视图语义不回归；新增 `spec/agents/self_config_view_spec.cr`（4 例覆盖 E1–E4：版本化结构/稳定排序/同输入同输出、来源层与 null/unavailable、脱敏正负样例、与 ProvidersView/ToolsView/Face 对照）与 `spec/tools/view_projection_spec.cr`（3 例）；文档回写 spec 08 §8.6（字段闭集、脱敏边界与版本化结构样例）、spec 13 目录与 CHANGELOG；WP1 不注册工具、不接 turn 身份/审计/写入（WP2/WP3）。
- **M11.8-WP3 身份探针验收与文档回写（#1150）** (#1226)：新增 `spec/platform/cli/m11_8_identity_acceptance_spec.cr`（4 例）——E5/E7/E9 真实 Gateway+捕获型 Provider 断言身份块首段与固定顺序、关闭身份块输出与开启输出剥离身份段逐字节相等、per-agent 覆盖与 identity/memory 开关解耦、无秘密/base_url/peer/cwd；E6 `ResilientProvider` 主候选失败命中 `IdentityCandidateProvider` 备用候选时 complete/stream 均按备用 `Resolution` 改写身份块 model/provider；E10 中英 7 问×2 经 Gateway 发送仅断言注入内容（确定性 provider 不冒充真实模型回复）与文档同步/单一投影边界；复核 E1–E9 既有 spec 覆盖（字段/顺序/空值/转义/隐私、时间三模式、配置继承与装载期拒绝、fork 快照冻结）；中英身份探针矩阵记录于 `m11-gate.md` M11.8 段与 `agent-identity-prompt.md` §14，本机无可用真实模型/凭据故模型实际回复与缓存抖动/真实渠道/三平台映射列为未验证；三条 No-Go 红线未复现；文档回写 `agent-memory-layers.md` §4.2/§11 核对一致、`agent-identity-prompt.md` §13/§14、spec 06/08/12/13 核对、README、`14-roadmap.md`、`gates.md`、WBS 进度、`m11-gate.md` M11.8 段（压缩既有段保持 ≤400 行）与 CHANGELOG。
- **M11.8-WP1 身份块注入与 fork 快照接线（#1215）** (#1225)：新增 `src/agents/identity_prompt.cr`——`IdentityFacts` 十字段闭集与 `IdentityPrompt.build` 固定顺序身份块（Agent / Product / Model / Provider / Platform / 可选 Channel / 时间行 + 身份问答硬规则，空值 `unknown`、单行转义、确定性输出、不读当前时间）；`IdentityFacts.from_config` 以 `Providers.resolve` 的 `Resolution` 投影 model/provider（不手拆前缀），`Identity::Settings.resolve` 解析 `identity.inject.enabled`（默认 true）与 `identity.inject.time`（`date` 默认 / `timestamp` / `off`，兼容 YAML 1.1 未加引号 `off`）；配置 schema + Loader 原始 YAML 校验（未知键 / 非布尔 / 非法枚举 / 非 mapping 装载期拒绝且热更新保旧）+ AMF `identity` 闭集映射；主 turn `turn_system_prompt` 首段接入身份块，顺序变为身份块 → SOUL/MEMORY/USER → 技能索引 → 工具协议 → 前台转介，与 `memory.inject.enabled` 解耦，关闭时与 #957 输出逐字节一致；`GatewaySecrets.default_provider` 候选装饰器在 fallback 命中时按候选 `Resolution` 改写身份块 Model/Provider；fork 快照 `Executor#snapshot_system_prompt` 在首成员前共用 `IdentityPrompt.build` 组装父身份并冻结，role 仍由既有 `Role card:` 后缀表达且不重复进身份字段；行为变更：存量配置默认注入身份块（关闭用 `identity.inject.enabled: false` 或 agent 级覆盖），开启 `identity.inject.time: timestamp` 会按分钟变化；新增 `spec/agents/identity_prompt_spec.cr`、`spec/platform/config/identity_config_spec.cr`、`spec/platform/cli/identity_injection_e2e_spec.cr`、`spec/orchestration/fork/identity_snapshot_spec.cr` 覆盖 E1–E8；文档回写 spec 06/08/12/13、`agent-memory-layers.md` §4.2/§11、`agent-identity-prompt.md` §13 与 CHANGELOG；未验证：中英身份探针矩阵与模型行为人工记录（#1150 WP3）。
- **M11.6 独立验收：E1–E15 证据、故障注入、延迟/频率观测与 v0.9.0 门禁增补（M11.6-WP5 #984）** (#1224)：新增隔离实例验收夹具 `spec/support/m11_6_acceptance_support.cr` 与验收 spec `spec/acceptance/m11_6_compaction_token_e2e_acceptance_spec.cr`（12 例）、`spec/acceptance/m11_6_compaction_token_fault_acceptance_spec.cr`（4 例）、`spec/acceptance/m11_6_compaction_token_measure_acceptance_spec.cr`（1 例延迟/频率观测）——隔离临时目录/SQLite、确定性 provider、固定/阻塞/失败压缩器桩、Gateway 实例、本地回环假 SMTP 与 IPC；复跑 E1–E15（token 触发封口与触发消息保留、不触发四情形、fork_child 不触发、压缩器失败/空摘要不阻塞、锚点竞态 SealConflict 单摘要、封口后仍超阈值只 warn 一次、配置继承/校验/AMF、usage 校准与夹取、首轮失败/缺失/备用模型不采样本、on_usage 独立于 TUI、工具轮不入样本、实际 config reload 热更新、闲置封口//new/归档封口与旧估算入口回归、文档同步）；延迟/频率观测（确定性桩本机 Windows，10 轮、阈值 20/min_tokens 1/压缩延迟 20ms）：触发组首响平均 22.20ms vs 对照 0.99ms（+21.20ms），封口频率 9/10；故障注入覆盖压缩器失败/空摘要、锚点竞态、封口后仍超阈值、热更新中途变更阈值；对照组覆盖闲置封口、/new、归档封口、session.read/topics/topic_read、sessions.list/read、memory.search 与 M11.7 run 终态封口交叉核对；四条 No-Go 红线未复现；证据并入 `docs/design/review/m11-gate.md` M11.6 段并回写 `docs/design/plan/schedule/gates.md`、WBS 与 `docs/design/spec/14-roadmap.md`；未验证项（真实 provider 首响/压缩耗时、默认阈值 25600 真实封口频率、真实并发、macOS 腿暂停等）见 gate。
- **M11.5 独立验收：E1–E16 证据、故障注入、性能基线与 v0.9.0 门禁增补（M11.5-WP6 #976）** (#1223)：新增隔离实例验收夹具 `spec/support/m11_5_acceptance_support.cr` 与验收 spec `spec/acceptance/m11_5_transcript_search_e2e_acceptance_spec.cr`（13 例）、`spec/acceptance/m11_5_transcript_search_fault_acceptance_spec.cr`（4 例）、`spec/acceptance/m11_5_transcript_search_perf_acceptance_spec.cr`（1 例）——隔离临时目录/SQLite、管理面 IPC/HTTP 双端、Gateway 装载实例与可推进单调时钟；复跑 E1–E16（append 路径零变化、增量与角色闭集、Gateway 存量回填不阻塞启动/写入、回填中途强杀断点续跑、批原子性与连续失败退避、中文检索与查询字面化、`session.search` 当前会话范围与 `scope_denied`、`memory.search` 排除会话行与保留 kind 收敛、工具面不变项、`sessions.search` 管理面范围/状态/摘录与认证只读、真值校验丢弃伪造索引行、GC 同事务清索引与事务回滚、300 字符摘录与来源标记、Gateway reload 复用单 fiber、文档同步）；性能基线本机 Windows 十万行（90k 入索引）实测：单批持连接 p95 13.82ms / max 28.6ms、后台追平 6.137s、常见词全局检索 p95 202.56ms、目标会话范围 p95 123.50ms，本机基线单批 p95 13.82ms / max 28.6ms（满足契约 ≤50ms 目标）与查询 p95 202.56ms / 123.50ms，跨平台 CI runner 冷启动单批 max 实测 70.2ms / 225.2ms 已如实记录，验收 spec 断言阈值 p95 批≤100ms / max 批≤500ms / 查询 p95≤1000ms；故障注入覆盖回填中途强杀、批内失败/连续失败退避、GC 事务回滚、伪造索引行；对照组覆盖 `session.read`/`session.topics`/`session.topic_read`、`memory.search`、`sessions.list`/`sessions.read`、归档与 GC；五条 No-Go 红线未复现；证据并入 `docs/design/review/m11-gate.md` M11.5 段并回写 `docs/design/plan/schedule/gates.md`、WBS 与 `docs/design/spec/14-roadmap.md`；未验证项（十万行以上规模、真实高并发/OS 级强杀、三平台 unicode61 差异、macOS 腿暂停等）见 gate。
- **M11.4 回执通道独立验收：E1–E13 证据、故障注入、对照组与 v0.9.0 门禁增补（M11.4-WP5 #968）** (#1222)：新增隔离实例验收夹具 `spec/support/m11_4_acceptance_support.cr` 与验收 spec `spec/acceptance/m11_4_report_e2e_acceptance_spec.cr`（18 例）、`spec/acceptance/m11_4_report_fault_acceptance_spec.cr`（5 例）——假渠道适配器、脚本化动作/失败工具、恢复派发器时钟盒与 Gateway 装载实例；复跑 E1–E13（无 report 零变化、on 过滤与七变量模板、无活动恢复记录 failed/stopped 即时回执、有活动恢复记录暂缓与 Attempt done 收口单报、needs_attention/waiting_user 用户收口映射、幂等键与 requested-only 屏障、no_adapter/发送失败/hook deny/preflight/intent 未知态只落 report.failed、装载期/写命令/热更新 fail-closed、账本三事件不含正文/目标地址/凭据、message.sending 改写/拒绝不经 L3 审批、spec 07 与示例文档同步）；故障注入覆盖终态落库后回执前强杀、requested 后强杀、收口落库前强杀/中止与落库后重启、intent 未知态；对照组覆盖无 report 存量 workflow、手写 message.send、task.end hook、手工 runs.replay 与恢复收口、NotificationDelivery；四条 No-Go 红线未复现；证据并入 `docs/design/review/m11-gate.md` M11.4 段并回写 `docs/design/plan/schedule/gates.md`、WBS 与 `docs/design/spec/14-roadmap.md`；未验证项（真实渠道出站、cron 自动 fire #952 未修、macOS、真实高并发/强杀压测）见 gate。
- **M11.7-WP4 任务包：run 终态封口契约回写与独立验收 E1–E18（M11.7-WP4 #1214）** (#1221)：子项 A 按已合入 #993/#1213 回写——`spec/06` §6.1.1 在闲置封口作业段之后补「无人值守 run 登记与终态封口」段（适用判定四条件、run 起始登记与 hook 准入 agent 口径、五步封口与小段/空段口径、失败/并发与晚到回写、默认开启与关闭开关）；`spec/07` §7.6 字段表明确顶层 `compaction.seal_on_run_end` 与非法装载期拒绝、执行身份段补 run 起始登记归属会话与终态封口；`spec/13` 落位 `run_end_compaction.cr`、`dsl.cr` 的 CompactionPolicy 校验、`engine.cr` 起始登记与 `on_run_terminal_seal`、`run_terminal_sealer.cr`、`segment_sealer.cr` 的 `min_tokens` 入参与 `gateway_hooks.cr` 装配；`topic-segment-compaction.md` §2.2 生命周期图补 run 终态触发，`workflow-report-channel.md` §4.3 与 `compaction-token-trigger.md` §4.3 补衔接句，`compaction-run-terminal-seal.md` 新增 §11 实现偏差与口径回写（DSL/适用判定、登记与 hook 准入、终态出口与 gateway 装配、RunTerminalSealer/SegmentSealer 小段、并发失败与未验证项）；`docs/design/README.md` 状态同步。子项 B 新增 `spec/support/m11_7_acceptance_support.cr` 与 `spec/acceptance/m11_7_terminal_seal_e2e_acceptance_spec.cr`、`spec/acceptance/m11_7_terminal_seal_fault_acceptance_spec.cr`，隔离实例复跑 E1–E18、故障注入（压缩器失败、锚点竞态、登记失败）、对照组回归与确定性耗时/段碎片化实测，五条 No-Go 红线未复现；证据并入 `docs/design/review/m11-gate.md` M11.7 段并回写 `spec/14-roadmap.md`、`docs/design/plan/schedule/gates.md`、`docs/design/plan/wbs/m11-compaction-run-terminal-seal.md`。行为变更提示：默认开启（`compaction.seal_on_run_end` 缺省 true，有写入的无人值守 run 终态封口），关闭用 workflow `compaction.seal_on_run_end: false` 或该 agent compaction `enabled: false`；归属会话将出现在 `sessions.list`（`agent_id` = workflow agent、`kind=user`、封口后 dormant）。未验证项见 m11-gate.md M11.7 段；未改产品源码。
- **无人值守 run 起始登记与终态封口（M11.7-WP2 #1213）** (#1218)：新增/改行为——`Engine#start`/`#replay`/`#resume_interrupted` 在意图与 run 行创建后按适用判定对本次 `ctx_session` 调 `Lifecycle::Store#touch`（agent 取 workflow.agent，空回落 main；重复投递不刷新、`run_sync` 不登记、lifecycle 未装配不登记、失败只 warn）；`handle_hook_submission` 登记按 `workflow.agent` 取 agent；`Engine#emit_run_terminal` 在回执后新增第二挂接 `on_run_terminal_seal`（gateway 经 `gateway_hooks` 装配，nil = 不接），经 `Sessions::Compaction::RunTerminalSealer` 按快照锚点封口（无 open 段返回、空段跳过保持 open、原文估算 < 该 agent `min_tokens` 不调压缩器无摘要直封、否则调用压缩器出摘要；`SegmentSealer.seal` 增可选 `min_tokens` 入参，闲置/token/`/new` 三路传 nil 语义不变）；同步调用，适用判定/压缩器/存储任一步抛错只 warn、段保持 open、不重试，不改变 run 终态/账本/回执；每次评估记一条含 run id/会话键/结果/段 id 的日志（不落正文），不新增账本与 hook 事件。行为变更：默认开启后 cron/webhook/event/account 无人值守 run 的归属会话会在 run 起始登记并在终态封口（归属会话将出现在 sessions.list；关闭用 workflow `compaction.seal_on_run_end: false` 或该 agent compaction `idle.enabled: false`）；显式传入的对话会话键不登记不封口。
- **M11.6 契约与文档回写：token 触发落进 spec 06/13、M4x/M11.3 衔接与提案 §11 偏差（M11.6-WP4 #983）** (#1217)：按已合入 #980–#982 回写动态封口口径——`spec/06` §6.1 补「活跃会话在 turn 边界按 token 阈值自动封口」指向契约，§6.1.1 补齐 `compaction.token` 配置链/默认值与校验（`enabled=true`、`ratio=0.8`、`context_window=32000`、默认阈值 25600、`models` 仅 gateway 消费）、`TokenEstimate` 唯一估算与旧入口委托、turn 边界 `TokenTrigger` 四条件/倒数第二条锚点/触发消息进新段/`memory.window` 截尾先于判定、`SegmentSealer` 三路共用与 `SealConflict` 竞态兜底、`AgentRuntime#on_usage` 与 `UsageCalibration::Samples` 首轮配对（`round == 1`、`fallback_count == 0`、成功模型==主模型、夹取 `[0.5, 4.0]`、不持久化），并在「边界与未决」标注：默认开启属行为变更（关闭用 `gateway.compaction.token.enabled: false` 或 agent 级覆盖，小窗口模型须配真实 `context_window`）；`spec/13` 落位 `src/sessions/compaction/`（`settings`/`token_estimate`/`token_trigger`/`segment_sealer`/`idle_sealer`/`llm_compactor`/`compactor`）、`AgentRuntime#on_usage`/`request_metrics.cr`、`gateway_topic.cr`/`usage_calibration.cr` 与配置 token 块；`topic-segment-compaction.md` §2.2 生命周期图补 token 触发路径（不改既有定稿值）；`agent-memory-layers.md` 估算引用改为 `TokenEstimate`（`IdleSealer#estimate_tokens` 仍为委托入口）；`compaction-token-trigger.md` 新增 §11 回写实现偏差（`TokenEstimate` 方法与基数、`TokenTrigger::Calibration/Decision` 形状、agent 级 `models` 不解析、`SealConflict` 前置段 id 复核、空转写/无 runner 退化、`/new` 失败回执、`on_usage`/`metrics_sink` 分流与空 sink、工具轮/上限轮携带 round、`UsageCalibration::Samples` 条件与 `fallback_count`/成功模型判定、未验证项）；`docs/design/README.md` 提案状态同步；非目标未改产品源码，E1–E15 独立验收待 WP5 #984。
- **M11.3 独立验收：E1–E18 隔离实例证据、四条 No-Go 红线与 v0.9.0 门禁增补（M11.3-WP7 #962）** (#1212)：新增 `spec/acceptance/m11_3_memory_e2e_acceptance_spec.cr`（8 例）与 `spec/acceptance/m11_3_consolidation_admin_acceptance_spec.cr`（8 例）及共享夹具 `spec/support/m11_3_acceptance_support.cr`，在独立临时目录/临时 SQLite/本地假 SMTP 与本机回环 IPC/HTTP 实例中复跑契约 §6 E1–E18：五层闭集与整写、双 Agent 启动注入与预算截断、关闭注入基线逐字节对照、手改下一 turn 生效、fork 快照注入、HISTORY 追加/轮转/失败不阻断、每日笔记落盘/删除/回填/watch 与双 Agent 归属过滤、巩固阈值与闲置双触发、绑定 provider 隔离、模型失败/空输出/超限/非法输出/写回失败、手改指纹保护、USER 过滤、管理面 `memory.*` 四命令 IPC/HTTP 同形、409 冲突与审计账本、存量配置与 `memory.window` 截尾对照；验收 16 例全过，定向 M11.3 及验收 70 例、邻接锚点竞态等回归 95 例全过，四条 No-Go 红线未复现；记录并入 `docs/design/review/m11-gate.md` M11.3 段并回写 WBS/gates/roadmap；本机全量 spec 3217 例仅 4 项既有 Windows 环境失败/错误，release 构建 11,010,560 字节 `sebas 0.8.0 (865454d2db4a)`；未验证项见 gate（真实模型巩固质量、多会话大数据量、macOS watch 粒度、并发强杀窗口等）。
- **按 B 模式收拢 M11.7/M11.8 未开工小卡并回写排期引用**：按 docs/design/process/work-package-bundling.md §7，M11.7 原五包收拢为 #993（WP1）+ #1213（WP2 任务包：子项 A 原 #994 / 子项 B 原 #995）+ #1214（WP4 任务包：子项 A 原 #996 / 子项 B 原 #997）；M11.8 原三包收拢为 #1215（WP1 任务包：子项 A 原 #1148 / 子项 B 原 #1149）+ #1150；旧卡 #994–#997、#1148–#1149 not planned 关闭，下游 blocked_by（#1150、#1156、#1160）迁移至新包卡并回读一致；WBS / DAG / 开工闸 / 进度 / 覆盖矩阵 / Proposal 与 milestone 描述回写为 M11 41 包（估时 56–92.5 pd 不变；全程序 332 包 / 556–889 pd），M11.7/M11.8 验收与裁决口径不变 (#1216)
- **usage 校准出口 `on_usage`、首轮样本配对与样本表（M11.6-WP3 #982）** (#1210)：`AgentRuntime` 新增 `on_usage(session_key, round, model, usage)` 回调，装配 `on_usage` 或 `metrics_sink` 任一即请求走流式 `consume_stream`（仅 `on_usage` 时 tracker 用空 sink、不产生 TUI 指标事件），两者都未装配时保持非流式 `complete`；回调只读指标，异常只记 warn 日志、不影响 turn，`model` 取成功 attempt 的模型（`Tracker#attach_report` / `ResilientProvider#last_report`，备用模型接棒后为备用模型名）；新增 `src/platform/cli/usage_calibration.cr` 的进程内按会话键样本表 `UsageCalibration::Samples`（`TokenTrigger::Calibration{model, ratio}`，不持久化、重启回退启发式）：gateway 在 turn 边界按首轮实际消息记一次 `TokenEstimate.estimate_messages` 估算，首轮（`round == 1`）usage 到达时 `ratio = Usage#total_input_tokens / estimate` 夹取到 `[0.5, 4.0]`，最近一次有效样本覆盖；请求失败、usage / `total_input_tokens` 缺失、备用模型接棒（`fallback_count > 0` 或成功模型 ≠ agent 主模型）、边界估算 ≤ 0 均不更新样本，样本 model 与 agent 当前主模型不一致按无样本处理；`token_trigger_messages` 将本会话样本传给 `TokenTrigger.evaluate` 与 `over_threshold?`（每 turn 取 `Config::CURRENT` 快照）；工具轮与上限轮 usage 不配对；行为变更：gateway 装配 `on_usage` 后所有 turn 请求改走流式路径（关闭校准或未装配时保持原非流式路径，`metrics_sink` 既有指标事件不变）；spec 06 §6.1.1 补最小口径（完整 spec 回写归 WP4 #983）并新增 `spec/agents/runtime_usage_spec.cr`、`spec/platform/cli/usage_calibration_spec.cr`、`spec/platform/cli/usage_calibration_e2e_spec.cr`（覆盖 E9–E12 与故障注入）；既有 gateway spec 的 `FakeProvider` 补 `stream_script` 适配流式路径。
- **M11.5 契约与文档回写：spec 06/09/13、提案实现偏差与 #961 提案 §11 补记（M11.5-WP5 #975）** (#1211)：按已合入 #971–#974 回写会话全文检索口径——`spec/06` §6.2 展开 FTS5 说明（`role ∈ {user, agent}` 会话行、`kind='session'` 与 `<session_key>:<transcript_id>` 键、CJK 单字预切分与带引号短语 AND 查询且不改 tokenizer、结果回 `transcripts` 表取原文、可见性延迟与 `indexed_through` 语义、`memory.search` 缺省排除会话行）并在 §6.1.1 补只读工具 `session.search`（模型侧仅当前会话），`spec/09` §9.2 会话查询补 `sessions.search` 入参/出参/400 错误/须 token 不匿名/只读与摘录口径并同步 §9.3 命令表 73 条与 `offset` 查询串整数转换，`spec/13` 落位 `search_text.cr` / `transcript_search_store.cr` / `src/sessions/search/transcript_indexer.cr` / `src/tools/session_search_tool.cr` / `src/admin/service/transcript_search.cr`；`docs/design/proposals/transcript-full-text-search.md` 新增 §11 回写格式版本/键/角色、索引器常量、`search_transcripts` 范围排序与真值校验、模型侧 `session.search`（默认工具面新增只读工具 `session.search` 的提示、摘录与保留 kind 收敛）、管理面 `sessions.search` 的 `scope`/`truncated`/摘录口径与未验证项；`docs/design/proposals/agent-memory-layers.md` §4.4 补 `index_memory` 按 kind 删除、会话/note 键空间不相交与 `search_memory` 缺省排除 `kind=session`，并新增 §11 回写 #961 七项实现偏差（身份块未落地、笔记轮询同步、归属过滤范围、巩固细节、配置链范围、管理面鉴权与回执、文件原语）；`docs/design/README.md` 状态行同步；非目标未改产品源码。
- **管理面 sessions.search：IPC 与 HTTP 同形、会话状态标注、摘录与参数校验（M11.5-WP4 #974）** (#1209)：新增 `sessions.search` 管理命令（`GET /api/v1/sessions.search`，须 token，不进匿名白名单；IPC 与 HTTP 同形；命令表基线 72 → 73），语义单点 `Admin::Service::TranscriptSearchService`：入参 `query`（必填、非空白、≤200 字符）、`session_key`（可选精确）、`agent_id`（可选会话键第二段）、`limit`（1–100 默认 20）、`offset`（≥0 默认 0），两范围同时给出取交集；非法参数显式 `Result.invalid` / 400，不静默回退默认。出参 `query` / `scope`（`{session_key, agent_id}`）/ `indexed_through`（`transcript_search_cursor.id`）/ `truncated`（`limit+1` 探测当前页后仍有命中）/ `matches[]`，每项含 `cursor`、`session_key`、`agent_id`、`session_kind` / `session_status`（无 `sessions` 行为 null）、`role`、`created_at`、`source`（有来源时与 `sessions.read` 同形）、`excerpt`；摘录取首个命中短语首次出现位置为中心 ≤300 字符窗口、截断侧标 `…`、定位不到取正文头部，查询经 `SearchText.to_match` 并沿用 `search_transcripts` 真值校验；只读不落账本、不触发 hook、不写 transcript。`spec/admin/sessions_search_spec.cr` 覆盖 E10/E13/分页/非法参数/认证/只读；spec 06 §6.2 与 spec 09 §9.2/§9.3 同步；未改 `src/tools/`、`src/platform/store/` 与提案文档。
- **模型侧会话全文检索工具 `session.search` 与保留 kind 收敛（M11.5-WP3 #973）** (#1208)：默认工具面新增只读工具 `session.search`（`ReplaySemantics::Safe` / `Risk::Low` / `SideEffect::ReadOnly`，经 `default_registry` 注册），入参 `query` 必填且不超过 200 字符、`limit` 默认 10（1..20），非法参数回 `invalid_args`；范围固定为 `ToolContext#session_key`，模型传 `session_key` 且与上下文不符回 `scope_denied`（与 `session.read` 同口径）；直接复用 `Store#search_transcripts` / `SearchText.to_match`（CJK 规范化、范围过滤与真值校验），输出每行 `#<cursor> <created_at> [role] <来源标记>: <摘录>`，摘录以首个命中短语首次出现位置为中心取 ≤300 字符窗口（截断标 `…`，定位不到取正文头部），按 rank 升序、同分 id 倒序；保留 kind `session` 收敛：`memory.search` 传 `kind=session` 与 `memory.save` 传 `kind=session` 均回 `invalid_args`（前者不查库、后者不写 memo/index），`memory.search` 对 `kind=memory` 不变；不变项以 spec 锁定（reception `READ_ONLY_TOOLS` 仍仅 `session.read`、fork `DEFAULT_READ_ONLY` 不变、workflow `KNOWN_TOOLS` 不含 `session.search`）；`docs/design/spec/06-session-memory.md` §6.2 补最小口径并新增 `spec/tools/session_search_tool_spec.cr`（10 例，覆盖 E6/E7/E8/E9/E13 与非法参数/故障注入）。
- **会话全文检索后台索引器、gateway 装配与 GC 同事务清索引（M11.5-WP2 #972）** (#1207)：新增 `Sessions::Search::TranscriptIndexer` 独立 supervisor 子树（`start/stop`，不挂 scheduler；周期默认 1 s 比较 `MAX(transcripts.id)` 与 `transcript_search_cursor`，大于即分批追平）；行范围 `role ∈ {user, agent}`、`kind='session'`、键 `<session_key>:<transcript_id>`、正文 `SearchText.normalize_body`；单批至多 500 行、事务预算 50 ms（超时在当前行截断本批），批间 `Fiber.yield` 并让出至少 20 ms、不持连接；单批失败整批回滚、游标不动、只 WARN，同一游标连续失败 3 次后退避指数增长至 60 s、成功后恢复；格式版本不等时清空 `kind='session'` 行并归零游标后从 0 重建；`drain` 同步追平。存储层新增 `index_transcripts_batch`、`reset_transcript_search_index`、`delete_transcript_search_for_session`；`Lifecycle::Store#gc_archived` 在删除 `transcripts` 同一事务内删除该会话索引行（回滚保留）；gateway 在 `wire_compaction` 装配、`run` 启动、`shutdown` 与 `IdleSealer` 一同停止、reload 复用运行中实例；spec 06 §6.2 与 spec 11 §11.3 回写；未改 `append_transcript` / `write_join_report`，未做 `session.search` / `sessions.search`（WP3/WP4）。
- **M11.3 契约与文档回写：spec 03/06/09/11/13、示例与实现偏差（M11.3-WP6 #961）** (#1206)：按契约回写 `spec/06` §6.2（五层文件原语、注入预算与截断、HISTORY 追加与每日笔记 FTS5 索引/回填/watch、`memory.search` 的 `kind` 与 note 归属过滤、巩固双触发/指纹保护/失败语义/账本、管理面 `memory.*`、`memory.*` 配置链；澄清 `memory.consolidate.window` 是巩固阈值、既有 `memory.window` 是 turn 历史尾部条数）、`spec/09` §9.2（四命令回执/错误码/写保护/USER 过滤/账本与 `memory.search` 归属过滤，72 条命令表不含 `memory.search`）、`spec/03` 配置树与 `spec/11` §11.3 `memory.*` 热更新、`spec/13` `src/agents/memory/` 模块布局；`examples/config.example.yaml` 补 `memory.*` 示例并实测 `Loader.load` 通过；实现偏差清单见 PR 正文、提案 §11 待 Scribe 按 proposal-lifecycle §3.3/§7 回写（CI 禁止非 Maintainer/Scribe 改 `docs/design/proposals/`）；`docs/design/README.md` 索引与 CHANGELOG 同步。
- **工作包打包（B 模式）**：新增 `docs/design/process/work-package-bundling.md`——排期阶段把强耦合、同 scope、同验收面、总估时 1–3 pd 的小工作包合成一张任务包卡（正文「子项清单」），子项不单独建 work_package 卡；Worker 在同一 worktree/branch 连续完成全部子项后只开一个 PR（`Fixes #<N>`，一卡一 lease/branch/worktree/PR/scope），Verifier 按清单逐项核验整卡，合并队列一次收口；跨目录/独立验收/外部依赖未就绪或预计过大时不硬合，存量已拆卡仅按 Maintainer 指令收拢。同步更新 Scribe / Implementer / Verifier 提示词与 oneline、scribe/implementer/verifier 文档、流程 README 与测试。(#1205)
- **管理面 memory.* 四命令：list / read / write / status 的 IPC 与 HTTP 同形（M11.3-WP5 #960）** (#1203)：新增 `Admin::Service::MemoryService` 服务层单点（`src/admin/service/memory.cr` + `memory_support.cr`）并经 `CommandHandler` / `CommandRegistry` 注册四条命令（读 GET、写 POST，IPC 与 HTTP `/api/v1/memory.*` 复用同一 `Commands` 执行体）；`memory.list` 返回五层文件存在/字节/行数/修改时间与按日期倒序的每日笔记；`memory.read` 按层与可选 `date` 返回全文（缺失层空串不建文件，回 `sha256`）；`memory.write` 只接受 `memory / user / note`（`soul` / `history` 回 403 且不写文件），写 `user` 过敏感过滤只报条数与类别、不回显内容，写 `note` 落盘即索引（`kind=note`、`key=<agent_id>:<date>`），`expected_sha256` 冲突回 409，账本 `memory.written`（agent / layer / bytes，note 另带 date）不含正文；`memory.status` 汇总注入生效预算与开关、巩固/HISTORY 设置、consolidator memo 游标/上次时间/失败抑制/在途状态、账本最近巩固结果与已索引笔记数；`MemoryConsolidator` 增类入口 memo 键与 `inflight?`；命令表基线 68 → 72 条；spec 09 §9.2/§9.3 同步；新增 `spec/admin/memory_admin_spec.cr` 覆盖 E17 与故障注入。
- **会话全文检索存储原语（M11.5-WP1 #971）** (#1202)：新增 `SearchText`（`normalize_body` / `to_match`，CJK 按 Unicode 区块 Han / 假名 / 谚文音节判定，入库单字预切分、查询带引号短语 AND，空短语不查库）；新增 `TranscriptSearchStoreMethods`：`index_transcripts` 批量写 `kind='session'` 索引行（只收 `role ∈ {user, agent}`、`key=<session_key>:<transcript_id>`、body 规范化）与 memo `transcript_search_cursor`（格式版本 `TRANSCRIPT_SEARCH_FORMAT_VERSION = 1`）同事务提交、只 INSERT 不逐行 DELETE；`search_transcripts` 用 `substr` 前缀范围过滤（不用 `LIKE`）并回 `transcripts` 表做真值校验（行缺失 / 会话不符 / 越范围丢弃并 WARN），按 rank 升序、同分 id 倒序；`Store#search_memory` 缺省排除 `kind='session'`（显式 `session` 同样为空），`index_memory` 按 key 删除限定同 `kind`；spec 06 §6.2 补检索原语口径。行为变更：会话行不再可能经 `memory.search` 返回，`index_memory` 删除不再波及同键他类行；索引器 / `session.search` / `sessions.search` 归 WP2–WP4。
- **持久 Worker 连续派卡（一卡一 PR 不变）**：Coordinator 可复用同一 Implementer worker 会话连续接收多张卡的 assignment——worker 报告 PR 后等待下一 assignment，Coordinator 在剩余容量内 claim 下一张 scope 不重叠的新卡、准备独立 worktree/branch，再通过同一会话发送（如 Orca `orchestration send --to dispatch:<id>`，不重复 `worker-start`）；`capacity`（在途租约）与 `worker_capacity`（活跃 worker 会话，建议先设 2）区分；每张卡仍独立 lease / branch / worktree / PR / scope，禁止一个 PR 关联多张卡；worker 仍禁 `next` / `claim` / `unclaim` / `queue` / `merge`。同步更新 role prompts / oneline / quickstart / implementer / implementer-loop / merge-queue 与测试；在 coordinator-dispatch.md 记录与 parallel-implementers.md 的持久 Worker 生命周期偏差（待 Scribe/Maintainer 回写 Proposal）。(#1201)
- **记忆巩固 fiber——双触发、agent 绑定 provider、原子整写与失败语义（M11.3-WP4 #959）** (#1199)：新增 `Agents::Memory::MemoryConsolidator` 独立 supervisor 子树（start/stop、周期扫描；gateway run 启动、shutdown 停止、reload 复用实例）；按 Agent 扫描非 archived、非 `fork_child` 会话中游标之后的 user/agent 行（按 id 升序，超字符上限截尾保最近并记日志），memo 记游标与时间，首次启用取当前最大 transcript id 不回填；未巩固消息数达 `memory.consolidate.window` 或全部会话闲置达 `idle_after` 且存在未巩固消息时触发（同 Agent 至多一个在途）；模型调用走该 Agent 绑定的 Provider 实例（`Pool#for_agent`），输入当前 MEMORY.md/USER.md 与本轮消息、输出两份新全文（JSON/分节解析）；写回前比对文件指纹，手改则放弃并记失败；USER 产出经敏感过滤（日志只报条数与类别）；模型失败/空输出/超限/无效输出/写回失败保留旧文件与游标、账本记 `memory.consolidation_failed`（原因类别，不含正文），同批不自动重试、新消息后可再触发；成功后推进游标并记 `memory.consolidated`（游标区间、消息数、是否截断、耗时、输出字节数，不含正文）；`Store` 新增 `max_transcript_id`；spec 06 §6.2 回写。
- **HISTORY 追加与每日笔记入 FTS5（M11.3-WP3 #958）** (#1197)：`Gateway#agent_turn` 收尾与技能沉淀同一收尾点异步追加 `HISTORY.md` 一行（RFC3339 时间、会话渠道与对话目标、user / agent 文本各截前 `memory.history.entry_chars` 字符；tool / system 行不记，`fork_child` 跳过，超过 `memory.history.max_lines` 丢最旧，失败只记日志不改回复）；每日笔记 `memory/YYYY-MM-DD.md` 以 `kind=note`、`key=<agent_id>:<date>`、正文文件全文入 FTS5，启动对已注册 agent 存量回填（memo 完成标记可重入，失败只告警不阻断）并启动运行期非递归目录 watch 同步增改删；`Store` 新增 `delete_memory(key, kind = nil)` 与 `memory_keys(kind, prefix)`，`search_memory` 增可选 `kind` / `owner_agent` 过滤；`memory.search` 增可选 `kind`，模型侧 note 按调用方 agent 归属过滤（缺失 agent_id fail-closed），reception 默认档仍不含 `memory.search`。
- **turn 边界 token 触发与共用封口过程（M11.6-WP2 #981）** (#1195)：新增 `Sessions::Compaction::TokenTrigger` 纯函数判定——非 `fork_child` 且有 open 段、`token.enabled`、校准后估算（`messages` 逐条 content 之和 × ratio，无样本 ratio=1）≥ 阈值、open 段至少两条且可封部分（末条之前原文）≥ `min_tokens` 四条件全满足才在 `Gateway#agent_turn` 组装 `messages` 后、`AgentRuntime#run` 前同步触发；锚点取 open 段倒数第二条原文 id，触发消息进新段、会话保持 active，摘要输入 `[open.first_transcript_id, 锚点]` 原文；每 turn 至多触发一次，封口后仍超阈值只记 warn，触发原因写日志，配置每 turn 取 `Config::CURRENT` 快照（改 ratio/阈值下一 turn 生效）；新增 `Sessions::Compaction::SegmentSealer.seal` 收敛闲置封口、token 触发与 `/new` 三路（`CompactionRunner#run` → compactor → commit 回调 `seal_segment`，runner/compactor 仍由 `wire_compaction` 装配并热更新复用），提交前复核 open 段仍是快照同一段（段 id 一致），否则抛 `SealConflict` 跳过 `compact.after`（不加封口在途互斥）；失败（压缩器抛错、封口 `StoreError`/`SealConflict`）warn、段保持 open、本 turn 按未封口前缀继续；行为变更：默认开启后活跃会话在 turn 边界按 token 阈值自动封口（关闭用 `gateway.compaction.token.enabled: false` 或 agent 级覆盖，小窗口模型须配置真实 `context_window`）；非目标未动（usage 校准归 WP3 #982、`memory.window` 计数截尾、`session.compact.*` payload）。
- **workflow 回执契约回写、spec 与示例（M11.4-WP4 #967）** (#1196)：spec 07 §7.3 补运行回执幂等键 `report:${trigger.event_id}:${status}`，§7.6 补「运行回执 `report` 与恢复时序」说明段（`on` 闭集 `done / failed / stopped`、缺省 `[failed, stopped]`、七变量模板与未命中原样保留、恢复谱系暂缓与收口映射、账本三事件、投递失败不重试）及带 `report` 块的 workflow 示例，并提示回执正文可能带工具错误串（`run.error` 与失败审计同源并截断 500 字符，插件工具错误串不受控，模板作者自行决定是否输出）；新增 `examples/workflows/report-on-failure.yaml` 可装载示例；`unattended-recovery.md` §10 补恢复收口后终态回执归 `workflow-report-channel.md` 的边界；`workflow-report-channel.md` 按 proposal-lifecycle §3.3 增 §11 实现偏差记录（评估屏障与账本载荷、重启上限账本占位、用户处置收口先落库后回执、坏 payload fail-closed、收口失败事实、YAML 1.1 `on` 键归一）；`docs/design/README.md` 与 WBS 登记契约状态。
- **workflow 恢复收口回执（M11.4-WP3 #966）** (#1194)：活动恢复记录（`retry_wait` / `waiting_user` / `reconciling` / `needs_attention` / `claimed`）存在时终态暂缓回执，恢复收口后按原 Run 粒度单报——Attempt `done` 收口先回执后 `complete_run_recovery`（投递失败不阻塞收口），#832 用户 `skip` / `cancel` 收口按谱系最近 Run 报 `stopped` 或 `failed`（失败事实取恢复记录 payload `action_id` 与失败 Run `tasks.result`）；`needs_attention` / `waiting_user` 期间不出回执，手工 `runs.replay` 与自动恢复同谱系同判定；幂等键 `report:${trigger.event_id}:${status}`，投递失败只落 `report.failed` 不重试。
- **三层记忆启动注入与 fork 快照共用（M11.3-WP2 #957）** (#1193)：新增 `Agents::Memory::Injection`——纯函数 `assemble` 按 SOUL → MEMORY → USER 输出注入段（固定小标题 `## SOUL` / `## MEMORY` / `## USER`，缺失或空白层整层不出现）；各层独立 token 预算，估算委托 `Sessions::Compaction::TokenEstimate`（与 `IdleSealer#estimate_tokens` 同口径），超限保留头部并追加 `[truncated: N estimated tokens omitted]`，预算 0 不设限；`turn_system_prompt` 最前接入（其后技能索引、工具协议、前台转介顺序不变），`memory.inject.enabled` 默认 true、关闭时 system 消息与本期之前逐字节一致；每 turn 读一次文件（手改下一 turn 生效），注入文本不写 transcript、不进日志；`SnapshotBuilder.build` 的 `system_prompt` 段改为同一组装函数输出并在首成员执行前冻结于快照；行为变更：存量 agent 的默认 SOUL.md 文案自此进入 prompt；非目标未动（`memory.window`、HISTORY 与每日笔记注入）。
- **M11.2 Agent Manifest Format 独立验收证据汇编（M11.2-WP6 #941）** (#1192)：隔离实例复跑契约 §6 E1–E15、对照组与四条 No-Go 红线（106 项检查全过、红线未复现），证据并入 `m11-gate.md` M11.2 段；新增未验证项清单（macOS/Linux 本机 watch、三平台事件粒度、百级导入 reload 耗时、并发/强杀窗口、fork/subagent 独立 e2e 等）与 M11.2 发版检查清单；回写 `spec/14-roadmap.md`、`plan/schedule/gates.md` 与 WBS 实现进度。本记录为 Implementer 侧自动化证据汇编，独立 Verifier 终验与 Maintainer Go/No-Go 待做。
- **五层记忆文件原语与 memory.* 配置链（M11.3-WP1 #956）** (#1191)：新增 `src/agents/memory/`——五层闭集 soul / memory / user / history / note 与路径解析单点（`agents_root/<id>/`、每日笔记 `memory/YYYY-MM-DD.md`）、缺失层读取返回空且不建文件、整写原子落盘（临时文件 + rename，0o600）、HISTORY 追加与行数上限轮转、每日笔记文件名校验与倒序列表、敏感内容过滤（凭证 / 证件与账号 / 联系方式，回执只报条数与类别、不回显内容）、`Memory::Settings.resolve` 配置继承链单点（内置默认 → `gateway.memory` → `agents.<id>.memory`）；`AgentInstance#memory_read` / `memory_write` 委托到 `Memory::Store` 且行为不变；`MemoryConfig` 增 `inject` / `consolidate` / `history` 且 `gateway.memory` 同构，loader 装载期拒绝负数预算、非正阈值与未知时长串，AMF `memory.*` 映射同步；既有 `memory.window`（turn 历史尾部条数）语义不变。本包仅原语与配置，turn 注入 / HISTORY 调用方 / 巩固 / 管理面命令分别留待 WP2–WP5。
- **Agent Manifest Format 契约回写、示例与迁移指引（M11.2-WP5 #940）** (#1190)：spec 03 §3.4 增 `agents.d/` 配置树、合并规则与覆盖优先级（主配置整节点覆盖、错误来源路径、配置/人格真相分工）；spec 11 §11.3 增 `agents.d/` 非递归 watch、目录指纹轮询与删除条目语义（与主配置删除同语义、Binding 校验、不强制卸载实例/归档）；spec 09 §9.2 细化 `agents.import` 参数/形态 A·B/原子批次/dry-run/回执与 `agent.imported` 账本及 `agents.list.origin`；新增 `examples/amf/` 形态 A、B 示例（dry-run 实测通过）与手写主配置迁移指引；`agent-manifest-format.md` 按 proposal-lifecycle §3.3 增 §11 实现偏差记录（watch 启动条件、agents.d 严格档/model 回退、dry-run 不跑 reload、agents.update 写回实际真相文件、模板容错档）；`docs/design/README.md` 登记契约状态。
- **agents.import 原子批量导入、发布原语共用与写回真相文件（M11.2-WP3 #938）** (#1189)：新增 `agents.import`（IPC/CLI 支持 `path` 目录形态 A / 单 manifest 形态 B 与内联 `manifest`；HTTP 只收内联 manifest、拒绝 `path`）；原子批次：解析全部 → 校验全部 → 写 `agents.d/<id>.yml` + `agents_root/<id>/` → 一次 reload，失败零落盘并汇总全部错误；校验重复 id、与主配置/`agents.d`/`agents_root`/模板库撞名、template→main 模型继承、人格四选一（template+patch / inline / persona_file / 默认）；`AgentAdmin` 发布原语（PublishUnit / publish_units / reload_units! / rollback_units）与 `agents.create` 共用；`agents.update` 对 `agents.d` 条目写回真相文件；`agents.list` 条目增 `origin`（`config` / `agents.d`）；每个导入 Agent 记一条 `agent.imported`（source / origin / batch_id / amf / sha256），回执提示尚未绑定渠道；CLI 新增 `sebas agents import <path> [--dry-run]`；命令注册表 68 条基线。
- **workflow 终态回执投递（M11.4-WP2 #965）** (#1188)：Engine 新增可选终态挂钩，在 run 落定为 `done` / `failed` / `stopped` 时按 `report` 声明渲染 `${...}` 变量并经内部 `message.send` 投递一封回执；以 `report:${trigger.event_id}:${status}` 幂等，复用通道解析、memo、hook 门面与副作用记账，不经 L3 审批也不豁免既有闸。账本记录 `report.requested` / `report.sent` / `report.failed`，载荷仅含状态、幂等键、渠道 / 账号 id 与稳定错误码；投递失败不重试、不改 run 终态。无 `report` 块的 workflow 行为不变；活动恢复收口回执留待后续工作包。
- **Coordinator 派发模式与 Implementer worker 分工**：`plan` 除 `invalid_plan` 全局停止外，在途动作（`resume_issue` / `resume_pr` / `merge_ready` / `release_ready` / `needs_human`）不再清空候选——动作仍作为 `next_action` 返回并保留在 `leases`，剩余容量内可认领的新卡继续出现在 `candidates`（容量已满的 `wait` 候选为空）；`roles` 新增 `coordinator` 执行模式提示词（不计入 6 个业务角色），Implementer 提示词改为只接受明确分配的 worker（禁 `next` / `claim` / `unclaim` / `queue` / `merge`）。同步更新 quickstart / merge-queue / implementer-loop / implementer / oneline 文档与测试。(#1187)
- **compaction.token 配置链、阈值解析与 TokenEstimate（M11.6-WP1 #980）** (#1185)：`gateway.compaction.token` 与 `agents.<id>.compaction.token` 新增 `enabled` / `ratio` / `context_window` / `threshold_tokens` / `models`（字段可空，默认 `enabled=true` / `ratio=0.8` / `context_window=32000`）；loader 校验 `ratio` ∈ (0,1)、窗口/阈值为正整数、`models` 键非空；`Settings.resolve` 按 内置默认 → gateway → `models.<agent.model>` → agent 逐字段继承，显式 `threshold_tokens` 优先，否则 `floor(context_window × ratio)`（默认阈值 25600；小窗口模型须配置真实窗口）；新增 `Sessions::Compaction::TokenEstimate` 统一估算（CJK 每字 1、其余 4 字符 1），`IdleSealer` / `LLMCompactor` / `RequestMetrics` 旧 `estimate_tokens` 入口改为委托、签名与返回值不变；AMF `compaction.token` 经 WP1 映射单点透传。本包仅解析与估算，turn 边界触发/封口归 WP2。
- **workflow 运行回执 report 块解析与装载期校验（M11.4-WP1 #964）** (#1184)：新增 workflow 顶层可选 `report` 块（`on` / `channel` / `account` / `peer` / `template`），与 `recovery` / `compaction` 同层；块须为 mapping、未知键与类型错误在解析期拒绝并定位到 `workflow.<id>.report.<field>`；`on` 闭集 `done / failed / stopped`、非空、无重复、缺省 `[failed, stopped]`；`Validator.validate` 增必传账号解析器参数（无放行缺省），`channel` / `account` 须命中 `account_ids(channel)`、`peer` / `template` 非空、模板不超过 4000 字符，`enabled: false` 不校验 `report`；`WorkflowDirectory.scan` / `classify`、`WorkflowWriter#parse_source`、`Workflows.list`、`WorkflowRunWriter` 与 gateway 的 `load_workflows` / `WorkflowReloader` / `WorkflowWriter` 装配全部接入 `Config#account_ids`，写命令与热更新同路径拒绝；无 `report` 块行为不变。
- **模板格式折回 AMF（M11.2-WP4 #939）**：`templates/<id>/template.yml` 改由与导入共用的 `AgentManifestParser` 模板容错档解析，支持 `amf: v1`、`id`、治理字段（`template_version` / `description` / `deprecated`）及可选实例化缺省；缺 `amf` 键仍按 v1 兼容，缺省治理字段仍为 `v0` / 空串 / `false`。模板条目不得内联人格（人格只来自同目录 `SOUL.md`）；解析失败或含人格字段的条目从 `templates.list` 的 `templates` / `entries` 中剔除并记一条 warn，不阻塞启动。示例模板改用 AMF 语法；`templates.list` 回执形状与实例化语义不变。(#1183)
- **agents.d 装载、主配置覆盖与目录热更新（M11.2-WP2 #937）** (#1182)：`Config::Loader` 读取主配置同目录 `agents.d/`（`*.yml`/`*.yaml` 按文件名排序、文件名即 id、忽略非 YAML 与子目录、重复 id 报错），严格 AMF 解析；主配置 `agents.<id>` 节点级覆盖同名文件并记 info 日志；合并后走既有 `validate`，`agents.d` 校验错误路径带 `agents.d/<file>#<id>.<field>`；`ReloadManager` watch `agents.d/`（非递归）并加目录指纹轮询兜底，增改删先验后换、非法内容保旧；`agents.list` 新增 `origin`（`config` / `agents.d`）。
- **Agent Manifest Format v1 解析与映射（M11.2-WP1 #936）**：新增 `AgentManifestParser` 与 `AgentManifestMapper`，支持严格导入的 `amf: v1`、模板模式、批量 `agents[]`、四种人格来源及 `filename_id` 一致性校验；仅接收 `AgentConfig` 的闭合字段集，拒绝凭据字段与未知键，并按 `来源#id.字段` 汇总错误。导入时可省略 `model` 并以模板或 `main` 默认模型补齐；`to_agent_config` 产出现有 `AgentConfig`，`to_normalized_yaml` 保留配置与模板治理字段但不回写创建时人格输入。
- **M11 主线七包期级门禁自动化证据汇编（M11-WP7 #933）** (#1180)：新增 `m11-gate.md`，逐项汇总 E1–E17 证据/未验证标注、No-Go 红线复核、对照组、标准四条与 CI、未验证清单与发版检查清单；回写 `spec/14-roadmap.md`、`plan/schedule/gates.md` 与 WBS。本记录为 Implementer 侧自动化证据草稿，独立 Verifier 终验与 Maintainer Go/No-Go 待做；M11.2–M11.8 仍在进行，v0.9.0 仍以 M11 清零为准；真机未跑通不得宣称 Lark 群聊可用或平台名称可取。
- **M11 外部对话会话模型契约回写与迁移指引（M11-WP6 #932）** (#1179)：spec 03/05/06/09 回写对话目标、各渠道规范化与接入检查表（§5.11，原 §5.10 被 M10.2-WP8 占用而顺延）、路由形态维度/群绑定独占、历史会话与来源投影；WBS 记实现进度（WP1–WP5 已合入、WP7 待验收）；提案文档回写因作者门禁需 Maintainer/Scribe 跟进（见 PR 说明）。**行为变更与迁移**：通配 Binding 不再匹配群会话；依赖通配服务群聊的存量配置需为每个群补显式 peer Binding（peer = conversation_id，如 Lark oc_<chat_id>）并指向独立 Agent（该 Agent 不得同时拥有群显式 Binding 与其他任何 Binding），否则群消息按无 Binding 路径处理；升级前按发送者键落库的 Lark 群消息留在原会话、投影 unknown，不自动合并/迁移。
- **外部会话分组视图、来源只读提示与群聊发送者前缀（M11-WP5 #931）** (#1178)：零构建 Sessions 面在既有三分区之外新增 Agent → 账号 → 渠道 → 私聊 / 群聊分组（仅 source 非 null 条目；标题回退 conversation_id，展示 last_message 摘要 / 最后活跃时间 / 状态 / 来源只读提示，原始 session_key 放行内详情）；群聊转录用户消息前缀发送者显示名（回退 sender_id），Agent 消息保留 Agent 身份；外部会话 composer 保持禁用、不新增写入口；新增 web_console_group_probe / web_console_group_dom_probe，并记录 sebas-web 只读消费核对结论。
- **账号显示名、平台名称查询与 memo 缓存（M11-WP4 #930）** (#1177)：渠道账号新增可选纯展示字段 `display_name`（Loader 校验空白拒绝、最长 80 字符；`accounts.list` / `accounts.get` 回执返回，`accounts.create` / `accounts.update` 可写、空串或 null 清除并热更新）；新增平台名称查询（Lark / Slack / Telegram，未真机联调，其余渠道回退 ID）与 memo 名称缓存（键含渠道/账号/对话或用户 ID，值含名称与取回时刻，TTL 24 小时，不新建表）；`sessions.list` / `sessions.read` 读到未缓存或过期名称时后台刷新、不阻塞读请求、同键合并，查询失败 10 分钟退避并回退 ID；`source.title` / `source.account_name` / `sender.display_name` 按缓存与账号别名投影，归档回放同口径，显示名不进 LLM 消息、凭据不进缓存/回执/日志。
- **sessions 来源与 sender 投影（M11-WP3 #929）** (#1176)：`sessions.list` 的 `entries[]` 增量带结构化 `source`（channel_type / account_id / account_name / conversation_type / conversation_id / thread_id / title，非外部会话为 null）与 `last_message`（≤120 字符预览 / sender_id / at）；`sessions.read` 行带来源时投影 `sender: {id, display_name}`（归档回放同口径）。`sessions` 表迁移 v22 增可空 `conversation_type`（存量行 unknown，不推断不回填），首次 `Lifecycle#touch` 从入站 `ConversationTarget` 落值，后续更新不覆盖；`title` / `display_name` 待 WP4 名称缓存，当前 null。
- **群聊绑定独占与显式路由（#928）**：`ConversationTarget` 判为 `group` 的会话只允许命中显式 peer Binding，通配 peer 不再截获群消息；同一 Agent 不能同时拥有群显式 Binding 与其他任何 Binding，也不能拥有两个群显式 Binding，配置装载、热更新与管理面写绑定同一校验 fail-loud。路由无命中时保留前台接待/丢弃审计路径；`bindings.*` 写命令补齐 `weixin` / `qqbot` / `dingtalk` 账号索引。
- **workflow 级 compaction 开关与 run 终态封口适用判定（M11.7-WP1 #993）** (#1175)：新增 workflow 顶层可选 `compaction.seal_on_run_end`（布尔，缺省 true；false 时该 workflow 的无人值守 run 不登记归属会话、终态不封口；非布尔 / 未知键在装载期拒绝，disabled 不校验）；新增 `RunEndCompaction.applicable?` 纯函数四条件判定（workflow 开关、agent 级 compaction enabled、无人值守触发闭集、内部归属会话或 hook 会话键），抽出 `RunSession.for` 作为归属会话派生单点（`Engine#ctx_session_for` 委托），写命令与热更新同口径。
- **对话层斜杠命令即时错误回执（2026-12-23）**：单行 `/` 起首文本均按命令尝试判定，非法参数/畸形名字/未注册命令立即经 `message.send` 返回单行错误回执（如 `/stop now` → `error: /stop does not accept arguments（usage: /stop）`、`/Help` → `unknown command: /Help`），不进批次、不送 LLM、不写 transcript；多行正文与 `/etc/hosts` 类路径/URL 仍按聊天处理。归档会话上的写命令（`/stop` `/flush` `/steer` `/new` `/approve` `/deny`）拒绝时补发 `... rejected: session is archived` 回执，不再静默；同时修复 email 引用剥离后命令命中但 handler 按原文二次校验漏执行的问题。(#1172)

## [0.8.0] - 2026-12-23

> **发布须知（本期冻结、顺延、行为变更与未验证项，如实披露）**
>
> 1. **钉钉渠道（M10.3）本期冻结未并入**：代码与自动化已合入，但 Maintainer 真机扫码未通过，本版**不可用、不得用于生产**；文档与门禁已按冻结三条件标注限制，后续启用须重新完成真机验收。
> 2. **Telegram 仅手工 `bot_token` 路径已验证**：手工 `bot_token` 配置与收发已由 Maintainer 真机验收通过；Managed Bots 扫码创建（manager 引导深链）未做真机验收、顺延后续版本，本版不宣称 Managed 扫码可用（如需使用请走手工 `bot_token`）。
> 3. **模板 `deprecated` 过滤三态（原 M10.5 E8）顺延未实现**：`templates.list` 本期如实返回 `deprecated` 字段但不做默认隐藏、不提供 `--all` 切换、克隆回执不带废弃提示；该三态已由 Maintainer 裁决移出本期范围，后续另行排期。
> 4. **两项人工走查未实测**：模板 TUI 向导两入口键盘交互、存量模板目录迁入 `<data_dir>/templates/` 的实际迁移操作尚未人工走查（自动化 spec 已通过），按「未实测」如实记录。
> 5. **本期 release 资产仅两平台**：仅提供 **Linux x86_64** 与 **Windows x86_64** 资产，无 macOS 安装包（自托管 macOS CI 腿自 #1095 起暂停）。
> 6. **无人值守恢复边界与未实测**：外部真实服务的 `reconcile` 未做真机验证（接入真实外部服务前须逐个验证后再声明自动恢复安全）；真实 LLM provider 的重计划建议质量未评估（确定性三值闸与预算安全有测试保障）；M10.4 写后对账竞态两路径以 spec 覆盖（真机窗口未稳定构造）。
> 7. **管理面 IPC 行为变更（重要）**：#1137 将 IPC socket 分发与认证统一接入命令 registry（#1136）。此前 33 条 IPC 不可用的命令（`workflows.create/update/delete/enable` 等）现已可用；同时**除 `sessions.list` 外所有 REGISTRY 命令经 IPC 调用也必须在 `hello` 携带有效 token**（此前无 token 也能读 `accounts.list`/`workflows.list`，现一律拒绝，与 HTTP 401 对齐）。直连裸 TCP 脚本请读取 `<data_dir>/ipc/discovery.json` 的 token；业务非 2xx 错误帧新增 `status` 字段（保留 `ok`/`error`）。

### Added

- **web 会话历史段视图提案定稿并排入 M12.10（#1080）**：新增 `docs/design/proposals/session-segment-view.md`（accepted：新增 `sessions.segments` 命令与 `sessions.read` 可选 `segment_seq` 段范围夹取、默认要 token、68 条 manifest 基线、`SessionArchive` v2 信封导出段行且 replay 兼容旧裸数组、sebas-web 跨仓回链；Q1=A/Q2=A/Q3=A/Q4=B/Q5=A/Q6=A）与 `docs/design/plan/wbs/m12-session-segment-view.md`（三包 4–6.5 pd，期子卡 #1167、工作包 #1168–#1170）；M12 扩为 44 包 / 69.5–113.5 pd，全程序总量 556–889 pd / 335 包 (#1146)
- **Agent 配置自省提案定稿并排入 M12.9（#1131）**：新增 `docs/design/proposals/agent-config-self-view.md`（accepted：脱敏自身生效配置只读视图 `config.view_self`——四分区字段闭集与来源层、复用 ProvidersView/ToolsView 口径、无 `agent_id` 入参、`tools.allow` 与前台只读裁剪、读调用审计；Q1=A 仅自身视图、Q2=A 本期只读/写入另案、Q4=A 默认开启+记审计、Q6=A 旁路另案）与 `docs/design/plan/wbs/m12-agent-config-self-view.md`（三包 2.5–4 pd，期子卡 #1163、工作包 #1164–#1166）；M12 扩为 41 包 / 65.5–107 pd，全程序总量 552–882.5 pd / 332 包 (#1146)
- **compaction 可观测性提案定稿并排入 M12.8（#1081）**：新增 `docs/design/proposals/compaction-observability.md`（accepted：Store#seal_topic_segment 成功分支统一 info 带 source/event_id 且 /new 合并为单条、LLMCompactor 摘要成功 info、IdleSealer 每轮 scan debug、sessions.list 增加 `sealed_segment_count` 与 `last_sealed_at`；Q1–Q3 全 A）与 `docs/design/plan/wbs/m12-compaction-observability.md`（三包 1.5–3 pd，期子卡 #1159、工作包 #1160–#1162）；M12 扩为 38 包 / 63–103 pd，全程序总量 549.5–878.5 pd / 329 包 (#1146)
- **上下文管理可插拔提案定稿并排入 M12.7（#159）**：新增 `docs/design/proposals/pluggable-context-management.md`（accepted：ContextBuilder 同步纯函数+有界 capability 检索且每轮重算、SessionCompactor 可替换压缩器、context 配置与 manifest provides 互斥、宿主统一保守 token 估算、默认 fail-closed 可显式 builtin 回退且可见、规范化上下文审计快照与重放复用；Q1–Q4 全 A）与 `docs/design/plan/wbs/m12-pluggable-context-management.md`（五包 11–19 pd，期子卡 #1153、工作包 #1154–#1158）；M12 扩为 35 包 / 61.5–100 pd，全程序总量 548–875.5 pd / 326 包 (#1146)
- **Agent 身份与运行环境注入提案定稿并排入 M11.8（#1134）**：新增 `docs/design/proposals/agent-identity-prompt.md`（accepted：IdentityFacts 单一投影、turn system prompt 前置结构化身份块与身份问答规则、`identity.inject` 独立开关、fork 快照共用；Q1–Q9 按提案 / 研判建议口径）与 `docs/design/plan/wbs/m11-agent-identity-prompt.md`（三包 2–3.5 pd，期子卡 #1147、工作包 #1148–#1150）；M11 扩为 44 包 / 56–92.5 pd，全程序总量 537–856.5 pd / 321 包；#957 契约 §4.2 注入顺序回写为身份块在 SOUL 前 (#1146)
- **主程序自动更新提案定稿并排入 M13（#1112）**：新增 `docs/design/proposals/self-update.md`（accepted：受管安装与更新状态机、签名更新清单与内嵌公钥、退出码 75 监督器与排空、ready 提交与有界回滚、`sebas update` 命令与自动策略；Q1=A/Q2=A/Q3=A/Q4=A/Q5=A/Q6=B）与 `docs/design/plan/wbs/m13-self-update.md`（五包 16–27 pd，期子卡 #1140、工作包 #1141–#1145）；新建 M13 · v0.11.0，全程序总量 535–853 pd / 318 包 (#1146)
- **QQ 扫码绑定已有机器人（#1124，2026-12-23）**：`sebas setup` 向导、`sebas accounts create --qr qqbot/<id>` 与 Web/HTTP/IPC `onboarding.begin/poll/cancel` 支持手机 QQ 扫码绑定已有机器人（`q.qq.com/lite/*` Crystal 独立实现 + AES-256-GCM 解密回传 AppSecret，零 npm 依赖，不引入 `UNLICENSED` 的 `qqbot-connector` 包）。AppSecret 解密后只写 vault，配置落顶层 `app_id` 与 `credential_refs` 并自动生成 `c2c:<user_openid>` 单聊绑定（owner-only 不变）；跨账号同 `app_id` 查重拒绝。零构建管理台新增用后端 `qr_matrix` 本地渲染 SVG 二维码（此前只显示纯文本链接）；`examples/qqbot-bot.yaml` 补齐顶层 `app_id` 与正确的 `mcp token set` 命令。扫码页 `source` 默认空值显示「第三方机器人」；真机扫码与往返未验证前不宣称可用。

- **`LOG_LEVEL=debug` 输出关键链路调试日志**：新增渠道入站消息（channel/account/peer/event/message_id + 正文单行预览，超长截断到 800 字符）、路由决策、agent turn 起止（status/耗时）、LLM 请求/响应/错误（provider/model/round/耗时/文本预览；请求另附最近 12 条消息的 role + 正文预览，每条截断到 200 字符）、工具结果（ok/耗时/output 预览）以及微信 `getupdates` 原始消息数、游标字节数与原始消息的 from/文本预览（不含 context_token）；默认 info 级别输出不变。注意 debug 日志会包含消息正文，排障后请调回 `info` (#1116)。
- **账号管理面纳入 Telegram + Web 账号页支持 Telegram 扫码与手工 bot_token 两种创建方式**（2026-12-23）：`accounts.*` 管理渠道扩为 `email / wecom / lark / slack / telegram`——`list/get` 展示 `bot_username` 与 `api_base_url`，`update` 仅写非秘密字段，`create` 对 Telegram 另接受一次性 `bot_token`（先写 vault 再落 `credential_refs.bot_token`，失败回滚 vault，YAML/回执/日志无明文，成功后热更新并启动适配器），`enable/disable/delete/rotate-credential` 走同一配置管线；旧直写 `bot_token` 首次 rotate 迁入 `credential_refs` 并移除 YAML 明文；Telegram 重建先摘旧适配器再启动新实例。sebas-web 账号页 Telegram 可选「扫码创建（Managed Bots）」或「手工填写 bot token」——扫码走 `onboarding.begin/poll/verify/cancel`（含 manager bot 一次性配置指引、二次验证码单次请求流转、`reload` 三态与 `reload_errors` 回执）；手工表单输入 bot_token、可选 bot_username/api_base_url，提交成功即清空 token 输入；凭据轮换改 source-only 的 file/env 来源，账号详情支持 Telegram 字段。另修复 Telegram 禁用后仍在 longpoll：`LongPoll.run` 改为接收运行标志读取 proc（原先按值传 `Atomic(Bool)` struct，adapter.stop 写不回副本），禁用后不再继续轮询，且在途请求失败不再打 backoff 日志或白等退避；Telegram specs 覆盖 stop 后无新请求与无新日志。

- **控制台 /fork 斜杠命令（M10.6，#946/#986）** (#1102/#1103)：会话直发 `/fork <task> [--count N] [--mode all|any|allSettled] [--deadline 秒] [--role R]` 发起 fork 编排，join 结论回写当前会话。判定顺序固定（归档 → 授权 → 参数 → 会话态 → 受理）；**直发不经 L3 审批，准入只靠 `gateway.commands.elevated_allow_from` 白名单（空 = 全拒）**；fork_child/在途 turn/归档三态拒绝不排队；受理回执后 spawn 异步派发（`parent_task_id=slash-fork`）不阻塞总线，派发异常补发 `fork failed` 回执。注意：/fork 为对话层命令，不在 IPC/HTTP 管理命令面。

- **workflow 写命令闭环（M10.4，#899/#903）** (#1089/#1090/#1091/#1094)：装载分类与写前校验共用
  `WorkflowDirectory.classify` 单一真源（判定序 parse → enabled → 冒号 → validator），含冒号
  webhook `trigger.source` 写盘前即 400（F1/F2/F3 不再 2xx 落盘）；裸 `on/off/yes/no` 触发字段
  文案订正为提示加引号（F7）；create 写前现扫目录查重（异名同 id 409 带 `file`，F5）；
  写命令写后对账——回执以落点为准（`Loaded`+注册 / `Disabled`+未注册 且 revision 匹配才成功，
  `DuplicateId` 409 带 `conflicts_with`，其余 500），create 失败删新文件、update/enable 保留，
  ledger 新增 `workflow.not_loaded`；delete 前置改「文件存在」（F4），`file_for(id)` 按 id
  定位实际文件（异名手写文件可改可删，F8），`workflow.deleted` 带 `was_loaded`；
  `workflows.list` directory 四段语义（`loaded` 收敛引擎注册、`pending` 手写未生效、
  `retained` 文件坏注册在跑，F6/F2 可见性）。

- **钉钉 Stream 长连接运行时（M10.3-WP2 #888）** (#1076)：新增 `Dingtalk::StreamAdapter` 与
  `src/channels/dingtalk/{dingtalk,transport,stream_longconn}.cr`——每账号受监督 fiber，每次建连先
  `POST /v1.0/gateway/connections/open` 换一次性 ticket，endpoint 只接受官方 WSS 主机；`SYSTEM` ping
  回 `opaque`，`disconnect`/断线退避重连；`CALLBACK` 先落 `dingtalk_inbox`（`event_id` UNIQUE，跨重启
  去重，`sessionWebhook` 加密 vault、raw 脱敏，`dispatched=0`）→ 提交后按帧 `headers.messageId` ACK →
  发布 Bus → 置 `dispatched=1`；启动/重连分页补投全部未投递行（同一 `event_id`），每 generation 独立
  stop/会话归属与有界 drain；启动/周期清理过期 webhook 与 7 天原始行（失败保留标记重试），raw 递归脱敏
  fail-closed。新增 `Common::DingtalkTokenProvider`
  （accessToken 缓存、提前刷新、失效重取、token 快照）。入站归一锁定 `conversationType` 1/2 与
  `c2c:`/`group:` peer 隔离、群聊仅 @；46 个新 spec 覆盖握手、ACK 顺序、去重重放、退避、非法主机、
  密钥脱敏，以及 generation 隔离/有界 drain、>100 行分页补投、保留清理失败重试与 raw fail-closed。
  网关装配、消费者确认钩子与真实往返留后续卡。
- **钉钉配置模型、设备授权 Provider 与连接探测（M10.3-WP1 #887）** (#1072)：`dingtalk` 进 `CHANNEL_TYPES`——
  `DingtalkAccount` 仅 Stream（无 mode/receive），`client_id` 为非秘密身份且同渠道唯一（Loader 拒绝重复），
  `client_id`/`client_secret` 走 `credential_refs`（缺任一拒绝）；新增 `Onboarding::Dingtalk::Provider`
  （init `source=sebas` → begin nonce 仅内存 → poll；WAITING/SUCCESS/FAIL/EXPIRED 状态映射，SUCCESS 缺凭据
  拒绝写半套，FAIL 的 `fail_reason` 脱敏进回执 detail；`creator` 恒 nil、无 verify；固定 `oapi.dingtalk.com`
  HTTPS 白名单）；Landing 登记 dingtalk（同 client_id 拒第二账号、creator=nil 不建绑定并提示待配对、
  探测失败回「已保存、连接未验证」）；`NetworkProber` 新增钉钉探测（accessToken → users/me → 一次
  connections/open 握手，不建长期连接）；入口接线与 Stream 运行时留 M10.3-WP5/WP2，真机留 WP6
- **Agent 广播与系统状态通知提案定稿并排入 M12.6（#1035）**：新增 `docs/design/proposals/agent-broadcast-notices.md`
  （accepted：`broadcasts`/`broadcast_deliveries` 持久化、notice 会话与内部投递、`notices.broadcast`/`notices.list` 管理面、
  账号健康状态迁移合并限流；v1 无 agent 广播工具，账号健康 + 管理员命令，`broadcast_id` 幂等与逐目标聚合回执）与
  `docs/design/plan/wbs/m12-agent-broadcast-notices.md`（六包 10–16 pd，期子卡 #1064、工作包 #1065–#1070；原生
  `blocked_by` 为 #1065 → #1066 → #1067 → #1068 → #1069 → #1070）；M12 扩为 30 包 / 50.5–81 pd，全程序总量
  519–826 pd / 313 包 (#1071)
- **Sebas CLI 双模命令行工具提案改排入 M12.5（#419）**：2026-12-21 复核 accepted #419 仍停在 M7 且零工作包；按 Maintainer 指令改排 M12.5，
  新增 `docs/design/plan/wbs/m12-sebas-cli.md`（六实现包 10.5–15.5 pd：CLI 核心/输出/退出码、P0 命令树、P1 已定缺口、
  P1 `messages.send`、SKILL.md/doctor、独立验收；期子卡 #1053、工作包 #1055–#1060，前置设计卡 #1054 不计 pd）；
  补落地基线：当前 CLI 无 P0 命令树，`messages.send`/`agents.get`/`docs/skills`/`doctor` 未做，`accounts.list` 与 `agents.create` IPC 已由前序期交付；
  M12 扩为 24 个实现包 / 40.5–65.0 pd（含并发 M12.4），全程序总量 509–810 pd / 307 包 (#1063)
- **Agent 同僚发现与目标校验提案定稿并排入 M12.4（#1034）**：新增 `docs/design/proposals/agent-roster-discovery.md`
  （accepted：`message_agent` 目标校验只认 `Config.agents`，`Messenger` 注入配置真值回调；只读工具 `agents.list` 与
  system prompt 紧凑名册两者都做；字段只出 id/display_name/category/tags，按 id 排序；所有 agent 默认可见全部配置
  agent 并受 `agent.tools.allow` 裁剪，front desk 仍只留 `session.read`）与
  `docs/design/plan/wbs/m12-agent-roster-discovery.md`（五包 5–8 pd，期子卡 #1047、工作包 #1048–#1052；原生
  `blocked_by` 为 #1048 → #1049 → #1050 → #1051 → #1052）；M12 扩为 18 包 / 30–49.5 pd，全程序总量
  498.5–794.5 pd / 301 包 (#1061)
- **email 入站正文规范化提案定稿并排入 M12.3（#1011）**：新增 `docs/design/proposals/email-inbound-normalization.md`
  （accepted：MIME 树/部件级 CTE/charset/RFC 2047 解码与正文渲染；原件 opt-in 留存 25 MiB/30 天/0700·0600；
  `message.raw` 仅当前会话只读、不进前台档；体积预检、保留期清理与丢弃可观测；Q1–Q9 取 Maintainer 指令
  「按推荐方案拆卡并排期」采纳的推荐口径）与 `docs/design/plan/wbs/m12-email-inbound-normalization.md`
  （五包 9–15 pd，期子卡 #1037、工作包 #1038–#1042；原生 `blocked_by` 为 #1038 → #1039 → #1040 → #1041 → #1042，
  五包另均被 #927 阻塞）；M12 扩为 13 包 / 25–41.5 pd，全程序总量 493.5–786.5 pd / 296 包 (#1043)
- **MCP 能力面接入收尾定稿并排入 M12 主期（#1000）**：新增 `docs/design/proposals/mcp-client-wiring.md`
  与 `docs/design/plan/wbs/m12-mcp-client-wiring.md`；研判 Q1–Q6 取 Maintainer 勾选项，补裁决 Client
  `token_ref` 采用 `mcp/<server>/<alias>` 稳定别名并保留 issuer/resource 完整绑定；期子卡 #1015，
  工作包 #1016 → #1017 → #1018，主期 8–14 pd。M12 含 M12.2 后为 8 包 / 16–26.5 pd，
  全程序总量 484.5–771.5 pd / 291 包 (#1032)
- **webhook 公网暴露安全加固提案定稿并排入 M12.2（#1003）**：新增 `docs/design/proposals/webhook-ingress-security.md`
  （accepted：`trigger.security` 的 `mode: none|hmac`、每 hook 的 vault 凭据与 `sebas hooks secret set|delete|rotate`、
  `X-Sebas-Signature` / `X-Sebas-Timestamp` HMAC 验签与时间窗、hmac 模式去全局 Bearer 并强制 Idempotency-Key、
  per-hook token bucket 限流、非回环 mode=none 告警、`metrics.hooks` 与 audit；研判 Q1–Q7 取 Maintainer 勾选项）与
  `docs/design/plan/wbs/m12-webhook-ingress-security.md`（五包 8–12.5 pd，期子卡 #1025、工作包 #1026–#1030）；
  M12 扩为 8 包 / 16–26.5 pd（含主期 #1000 三包 8–14 pd） (#1032)
- **入口与文档：setup、accounts create --qr、面板与运维排障（M10.2-WP8 #882）**：setup 渠道表加 telegram（手工 bot_token 形态：bot_username/api_base_url 字段 + credential_refs.bot_token），telegram 选中时给接入手册与 manager bot 一次性配置引导（token 写 vault telegram/__manager__/bot_token、owner_user_id 进 channels.telegram.manager_bot——经 setup 事务同一落盘路径，answers.json 只带 owner 不带 token）；qqbot 手工路径前置 QQ 开放平台分步说明（网页创建 + 绑定已有 Bot，全文无「扫码新建 QQ 机器人」表述）；`accounts create --qr` 三平台入口同形（qqbot/telegram 提示各自正确路径，统一走 #823 Landing，不形成第二条写配置/vault 路径）；NetworkProber 补 qqbot 探测（getAppAccessToken → GET /gateway 两步通过才算验证）；零构建面板加渠道扫码 onboarding 区（begin/poll/verify/cancel，验证码单次请求流转不回显不保存，ReloadFailed 三态与 reload_errors 随回执透出）；examples 补 qqbot/telegram 示例配置；真机入口走查留 M10.2-WP9 (#882)
- **Telegram Managed Bots：manager listener、扫码创建与 token 轮换（M10.2-WP7 #881）**：独立 manager listener（manager_bot 配置齐备才 spawn；不注册 Registry/Supervisor；独立 token/offset 持久化，getUpdates 崩溃恢复）只处理 /start 配对与 `managed_bot` 更新；attempt 按 manager+owner 单活跃（部分 UNIQUE 索引兜底）持久化，managed_bot update id 去重（重放丢弃），非 owner/无 attempt/载荷畸形一律隔离审计不取 token 不建账号；claim 流程 fail-closed：getManagedBotToken 失败或 child getMe id 与 update.bot.id 不一致均 attempt 置 failed 不写半套凭据，成功才回填 bot 身份并把 child token 经进程内单点交落地服务写 vault（token 唯一家）；`TelegramManaged::Provider` 生成 `t.me/newbot/<manager>/<username>?name=` 深链（username 仅提示，claim 按 owner_user_id 关联），poll 状态映射 waiting/authorized/denied/expired；Landing telegram 登记（credential_keys bot_token、account_fields bot_username）；探测只用 getMe（NetworkProber telegram 分支）；token 轮换走既有 rotate+reload 管道按 bot identity 更新；CLI `accounts create --qr telegram` 按 Q12=A 提示走 gateway IPC，gateway 未运行保留手工 bot_token 路径；真机创建留 M10.2-WP9 (#881)
- **Telegram 凭据三形态与 manager bot 配置（M10.2-WP6 #880）**：`TelegramAccount` 凭据三形态——`credential_refs`（新写唯一口径）> `credentials`（明文兼容）> 旧 `bot_token` 直接字段（deprecated 只读不写），`bot_username` 可选非秘密身份；`token_ref` 仅 deprecated 兼容不猜映射；`effective_bot_token` dual-read 真值；telegram 并入 `resolve_channel_credentials` 装配前解析（适配器拿真值）；缺 bot_token 的显式账号（allow_missing_credentials）不装配（Q4 口径）；`telegram.manager_bot`（token_ref + owner_user_id）只进配置与校验不进 Registry/Binding——配置期静态校验（token_ref/owner_user_id 必填、manager 指针不得与账号 credential_refs/token_ref 字面重复），getMe `can_manage_bots` 网络校验由 `ManagerProbe` 在探测期fail-closed（WP7 listener 接线共用入口）；旧 bot_token-only 配置零改动可跑 (#880)
- **入口与文档：setup、accounts create --qr、面板与运维排障（M10.3-WP5 #891）**：setup 渠道表加 dingtalk（手工 client_id/client_secret 形态，credential_refs 走 vault）；wizard 钉钉接入手册（手工路径 + Stream 长连接提示 + 配对码绑定说明）；`accounts create --qr` 支持钉钉（提示 managed 扫码需 gateway 运行，走 onboarding IPC）；`NetworkProber` 扩展钉钉探测（accessToken + users/me 两步通过）；零构建面板渠道列表接入钉钉；examples 补 dingtalk 示例配置 (#891)
- **Admin 命令自动注册：旧权威清理与执行体拆域（M10.1-WP5 #1024）**：删除 `Commands::ANONYMOUS_READ` 旧认证清单（匿名口径由 SessionsListHandler#anonymous? 经 registry 承载，全仓无第二份认证权威）；commands.cr 从 694 行收口至 164 行（组合根：requires/REGISTRY/COMMANDS/known/auth/call/装配 setter），47 个域执行体按读/写/流程拆三 module——`command_executors`（只读+accounts 域）/ `command_executors_writes`（providers/models/plugins 写）/ `command_executors_flows`（workflows/runs/agents/approvals/tui/fork/metrics），全部 ≤400 行；`CommandParams` 解析转实例方法（include mixin 形态供三执行体共用）；写域 dispatch 破坏性 fallback 修复与 67 条表征基线随 WP1–WP4 已落地 (#1024)
- **Admin 命令自动注册：旧权威清理与执行体拆域（M10.1-WP5 #1024）**：删除 `Commands::ANONYMOUS_READ` 旧认证清单（匿名口径由 SessionsListHandler#anonymous? 经 registry 承载，全仓无第二份认证权威）；commands.cr 从 694 行收口至 164 行（组合根：requires/REGISTRY/COMMANDS/known/auth/call/装配 setter），47 个域执行体按读/写/流程拆三 module——`command_executors`（只读+accounts 域）/ `command_executors_writes`（providers/models/plugins 写）/ `command_executors_flows`（workflows/runs/agents/approvals/tui/fork/metrics），`CommandParams` 解析转实例方法 mixin 供三执行体共用；写域 dispatch 破坏性 fallback 修复与 67 条表征基线随 WP1–WP4 已落地 (#1024)
- **QQ 渠道：配置模型与 WebSocket Gateway 手工凭据路径（M10.2-WP5 #879）**：`qqbot` 进 `CHANNEL_TYPES`——`QqbotAccount`（`app_id` 非秘密身份同渠道唯一、`api_base_url` 只接受 `QQBOT_ALLOWED_API_HOSTS` 内固定 HTTPS 主机（api.bot.qq.com / bots.qq.com）、`app_secret` 走 credential_refs 由 Loader 强制）；`GatewayAdapter` 受监督 fiber：token（getAppAccessToken，主机白名单校验先行、secret 不外发未验证域名）→ GET /gateway（返回 WSS 主机只接受官方 sgroup 域）→ WSS Identify（intents 首版只开 GROUP_AND_C2C），session_id + last_seq 按「先落库再确认/发布」持久化（qqbot_sessions），重连续传 last_seq；close code 分流常量——4004/4010/4013/4014/4914/4915 显式失败、4008/4009 退避；事件入库（qqbot_events，`event_id = qqbot:<account>:<packet.id>`，缺 ID 按事件类型/author/target/message id/timestamp/规范化 payload 派生哈希）→发布 Bus→确认置 1；`peer` 编码 `c2c:<openid>` / `group:<group_openid>` 前缀隔离防同值串聊；uint64 字符串保真；出站 C2C `/v2/users/{openid}/messages`、群聊 `/v2/groups/{group_openid}/messages`，msg_type=0 纯文本 + msg_seq、4000 字符分片，无回复上下文不带 msg_id（上下文回放留 WP6）；探测（§6.4）token + gateway + Identify READY 三关，失败回执「已保存、连接未验证」；gateway_messengers 生产装配登记 qqbot（credentials_complete 才装配），Landing / OnboardingService / CLI 向导渠道集合同步；WSS 帧回放口抽象化（spec 替身零网络），真实 WSS 网络连接与 C2C/群 @ 真机往返留 M10.2-WP9 (#879)
- **微信运行时：长轮询、回复上下文、出站与恢复（M10.2-WP4 #878）**：`WeixinRuntimeAdapter` 受监督 fiber 长轮询 `getupdates`（35s 超时，空响应是心跳）；单轮写入顺序——同一 SQLite 事务保存原始消息、新游标与 `dispatched=false`，提交后发布 Bus，消费者确认后置 1（落库前崩溃/落库后未发布/发布后未确认三类崩溃注入均可恢复且不重复处理）；只处理 message_type=1 有效用户消息（跳过 Bot 自发、未完成 item、group_id 记 unsupported）；`event_id = weixin:<account>:<message_id>`，缺 ID 按派生哈希仍无则隔离区；uint64 字符串保真解析；`context_token` 经 vault 按 event 加密持久化（24h LRU）；`send_with_context` 三一致门（peer/账号不一致→ context_missing 不静默发）；出站 4000 字符分片 + per-chunk outbox（UNIQUE 幂等，未知态不盲重发）；启动顺序恢复→notifystart→补投→getupdates（notifystart 成功前出站闸关闭）；停止顺序 abort→drain→notifystop；ret=-14 冷却 degraded、结束不自愈提示重扫；保留策略 7d/24h/7d，删账号立即清理；媒体回「暂不支持」（真机往返留 WP9） (#878)
  
- **微信配置模型与 iLink 扫码适配器（M10.2-WP3 #877）**：`weixin` 进 `CHANNEL_TYPES`——
  `WeixinAccount`（`bot_type` 固定 3、`bot_id` 非秘密身份同渠道唯一、`api_base_url` 只接受
  `WEIXIN_ALLOWED_API_HOSTS` 内固定 HTTPS 主机、`bot_token` 走 credential_refs 由 Loader
  强制）；iLink `Provider`（`get_bot_qrcode` → `get_qrcode_status` → 可选 `verify_code` →
  `confirmed`）按契约 §5.1 映射状态——`scaned` 只表示已扫码未确认不写凭据、
  `verify_code_blocked` 失败可重新 begin、`scaned_but_redirect` 校验白名单后只切本次轮询
  主机不写账号、`binded_redirect` 报错提示选择已有账号、`confirmed` 校验三字段齐全否则
  拒写半套凭据；二维码只编码 `qrcode_img_content` URL，`local_token_list` ≤10 不进日志；
  本地策略 8 分钟 attempt / 1 秒轮询 / 35 秒长轮询超时 / 3 次刷新（计数单点在状态机）；
  落地探测用 `getconfig` 只读握手（未真机验证失败回执「已保存、连接未验证」）；
  `Landing`/`OnboardingService`/CLI 向导渠道集合登记 `weixin`；真机扫码绑定留 M10.2-WP9 (#877)
- **共享 onboarding 二次验证码与 Landing 账号字段（M10.2-WP1 #875）**：`Provider` 新增可选
  `verify_capable?` / `verify(code, state)`（缺省不支持，lark/wecom 行为不变），状态机新增
  `VerificationRequired` 状态——poll 回该状态暂停自动轮询，管理面新增 `onboarding.verify` 命令
  （HTTP 路由 + 命令表，复用 attempt 单活与鉴权）：4–8 位数字验证码，受理回 polling 续跑；
  平台判错误码停留复位并计数，attempt 内连错 3 次转 `failed` 且不写凭据，5s 提交限速窗口拒收
  不计数，并发提交相位预留单次生效；CLI setup 从 stdin 读码（格式不合法就地重读，EOF/不可
  交互按 failed 收会话）。验证码只在进程内存校验路径流转，不进日志/回执/配置。
  `LandingRequest.account_fields`：非秘密元数据按渠道白名单（`ACCOUNT_FIELD_KEYS`，lark/wecom
  空集行为不变）登记后并入账号结构字段，未知键/空值整单拒绝；`Landing.binded_redirect` 幂等
  判定入口（恰一 duplicate、零/多 ambiguous 不猜测身份不覆盖 vault） (#875)
- **故障矩阵、端到端验收与 M-gate（M10-WP7 #835）**：恢复域新增跨域故障矩阵与端到端串联
  套件（`recovery_fault_matrix_spec` 七例）——两次 transient 中途重启续跑（谱系恰三不双发）、
  401 `needs_user` 等待用户后凭据更新 resume 从原记录续跑、全 Attempt 审计连续（谱系 id 链
  与 `recovery.decision/resolved` 账本锚）、预算耗尽转 `needs_attention` 通知与同因去重串联、
  needs_attention 用户 retry 同工具面派发、通知/LLM 输入脱敏钉子（载荷键闭集、prompt 不含
  参数原文）、`deadline_seconds` 跨层传播；DSL 补 `deadline_seconds` 解析与非法值拒绝用例。
  修复 WP4 缺口：needs_attention 进入迁移此前未触发四类迁移通知中的 `budget_exhausted` /
  `deadline_risk` 两类（09 §9.2 契约已写、实现漏接 notify_reason）——现按契约在进入迁移
  触发，同因去重口径不变。回写 07（恢复可观测性账本 kind 闭集）、10（§10.6 恢复与无人值守
  安全）、15（外部 reconcile 未真机验证、内部会话通知仅留痕两条已知代价）、14（M10 主线
  七包合并状态）、config 示例（workflows recovery 片段）；新建 `docs/design/review/m10-gate.md`
  证据勾稽 (#835)
- **受控重计划与跨层共享 deadline（M10-WP6 #834）**：进入 `waiting_user` 且装配 provider 时，
  `RecoveryDispatcher` 生成结构化「失败解释 + 重计划建议」——输入只含脱敏错误、允许的
  checkpoint 摘要、工具元数据、剩余预算与共享 deadline；模型只产出建议，retry / reconcile
  与预算裁决权仍归 §6 纯函数。建议经确定性三值闸 `Replan.gate`：仅含既有安全动作
  `auto_ok`、新增动作或既有动作改 effectful 语义 `needs_confirmation`（不得静默应用）、
  建议重试已判 `outcome_unknown` 副作用 `rejected`；工具白名单、审批、hardline、执行身份
  和幂等键不可由模型修改（`FORBIDDEN_KEYS` 解析层剥除）；建议与闸结论落账本
  `recovery.replan`，provider 生成失败只降级不阻塞恢复派发。workflow 可声明
  `recovery.deadline_seconds` 作为跨层共享最终 deadline（Provider / Action / Intent 各层
  预算共同服从，到期不再安排新等待或新 Attempt），恢复 payload 携带 `deadline_at` (#834)
- **结果对账与幂等写恢复（M10-WP5 #833）**：`Tool` 可选 `reconcile` 能力返回
  `applied / not_applied / unknown` 三值与脱敏证据——`RecoveryDispatcher` 对
  `outcome_unknown` 错误先对账再裁决：`applied` 记证据并派发新 Attempt 继续
  （Attempt 间幂等键逐字稳定，外部服务按稳定键只记一次效应）；`not_applied`
  仅在原重试条件满足（transient 可恢复）时直接派发重试该动作、不跳过后续；
  `unknown`/无能力按 Q6 进入 `waiting_user` 不自动重放；对账异常归
  `needs_attention`。`RecoveryDecision` 扩「明确声明幂等（effectful + 稳定键）+
  错误可恢复」开放自动重试（无键 effectful 仍 fail-closed，attempt 键与原 Run
  同源展开逐字稳定）；`reconciling` 态入到期扫描（原子 claim 单执行者），
  `message.send` 落「声明幂等但无回执查询 → unknown」的诚实参考实现 (#833)
- **恢复写命令、待办视图与迁移通知（M10-WP4 #832）**：`recoveries.resume / retry /
  skip / cancel` 四写命令（IPC/HTTP 双入口、认证强制、语义单点 RecoveryWriteService
  ——与自动派发共用 claim/审计/互斥：resume 仅 waiting_user 且派发 Attempt 不再弹回、
  retry 适用于 needs_attention/retry_wait/reconciling、skip/cancel 终态不伪报原 Run
  成功且后续不可自动派发、Attempt 在途一律 409）；`recoveries.list/get` 投影补
  `next_action` 按状态派生适用操作；恢复通知仅在进入 waiting_user、无法自动对账、
  预算耗尽、deadline 风险四类迁移触发，同一目标同一原因去重（账本尾条 reason 比对），
  投递走来源会话出站三元组、失败只影响通知本身不污染目标与 Run (#832)
- **运行时共享前置：来源账号、热更新启停、reload 回执与 ingress 兜底（M10.2-WP2 #876）**：
  Gateway 三条回复发送路径显式传来源 `account_id`（同渠道双账号回复不串号）；
  `Supervisor` 新增 `start_account`（热新增显式启动，适配器自守卫幂等）与
  `replace_account`（世代隔离热换：stop 锚定旧实例对象 → 注册新 → 启动新，
  迟到的旧代 stop 通知不作用于新实例）；email 热新增与 telegram/messenger
  热换新增分支补齐启动调用；onboarding 落地回执新增 `reload` 三态（applied/
  failed/skipped）与 `reload_errors`——配置已写盘但热更新未接受时错误摘要
  随回执透出，`ok` 不再被当作账号已上线；无 Binding 的 `weixin` / `qqbot`
  消息审计丢弃、不进前台接待 fallback（owner-only 渠道闸），既有渠道行为不变 (#876)
- **全渠道外部对话会话模型提案定稿并排入 M11（#923）**：新增 `docs/design/proposals/external-conversation-session-model.md`
  （accepted：统一 ConversationTarget 与各渠道 peer 规范化、Lark 群聊按 `chat_id` 隔离、群绑定独占与回复回原群、
  `sessions.list` 结构化来源与面板分组只读视图；Q1–Q5 按研判建议项落地）与
  `docs/design/plan/wbs/m11-external-conversations.md`（七包 9.5–16 pd，期子卡 #926、工作包 #927–#933）；
  新建 M11 · v0.9.0 (#934)
- **AMF 与批量导入提案定稿并排入 M11.2（#161）**：新增 `docs/design/proposals/agent-manifest-format.md`
  （accepted：AMF v1 字段闭集与人格来源四选一、`agents.d/<id>.yml` 装载与主配置节点级覆盖、
  原子导入与 `agents.create` 共用发布原语、模板格式折回 AMF；第 2 项为指定裁决，其余取研判建议项）与
  `docs/design/plan/wbs/m11-agent-manifest-import.md`（六包 9.5–16 pd，期子卡 #935、工作包 #936–#941）；
  M11 扩为 13 包 / 19–32 pd，总量 420.5–667.5 pd / 246 包 (#934)
- **Agent 记忆分层提案定稿并排入 M11.3（#949）**：新增 `docs/design/proposals/agent-memory-layers.md`
  （accepted：五层 Markdown 读写单点、turn 启动注入 SOUL / MEMORY / USER 与独立预算、HISTORY 追加与每日笔记入 FTS5、
  巩固 fiber 双触发与失败语义、管理面 `memory.*` 命令闭集；Q1–Q6 取研判评论勾选项）与
  `docs/design/plan/wbs/m11-agent-memory-layers.md`（七包 11–18 pd，期子卡 #955、工作包 #956–#962）；
  M11 扩为 20 包 / 30–50 pd，总量 431.5–685.5 pd / 253 包 (#969)
- **workflow 运行回执通道提案定稿并排入 M11.4（#948）**：新增 `docs/design/proposals/workflow-report-channel.md`
  （accepted：workflow 级 `report` 块与 `on` 闭集 done / failed / stopped、`${...}` 模板最小集、有活动恢复记录时暂缓而恢复收口后按原 Run 粒度单报、
  复用 message.send 通道与幂等键、装载期出站账号 fail-closed；研判 Q1–Q5 取建议项）与
  `docs/design/plan/wbs/m11-workflow-report-channel.md`（五包 4–6 pd，期子卡 #963、工作包 #964–#968）；
  M11 扩为 25 包 / 34–56 pd（含同日入排的 M11.3 七包），总量 435.5–691.5 pd / 258 包 (#947)
- **transcript 全文检索提案定稿并排入 M11.5（#950）**：新增 `docs/design/proposals/transcript-full-text-search.md`
  （accepted：会话消息 user / agent 行自动入 FTS5、CJK 单字预切分与短语查询、游标驱动后台索引器与存量分批回填、
  模型侧 `session.search` 限当前会话、管理面 `sessions.search`、`memory.search` 命中不到会话行；研判 Q1–Q4 取勾选项）与
  `docs/design/plan/wbs/m11-transcript-full-text-search.md`（六包 9.5–15 pd，期子卡 #970、工作包 #971–#976）；
  M11 扩为 31 包 / 43.5–71 pd，总量 445–706.5 pd / 264 包 (#978)
- **compaction 触发补全提案定稿并排入 M11.6（#951）**：新增 `docs/design/proposals/compaction-token-trigger.md`
  （accepted：活跃会话在每个 turn 边界按 token 阈值自动封口、触发消息进新段、启发式兜底并以首轮 provider usage 校准、
  `compaction.token` 配置链按模型与 agent 可配、默认开启且默认窗口 32000；研判 Q1–Q4 取勾选项）与
  `docs/design/plan/wbs/m11-compaction-token-trigger.md`（五包 7–11.5 pd，期子卡 #979、工作包 #980–#984）；
  M11 扩为 36 包 / 50.5–82.5 pd，总量 452–718 pd / 269 包 (#978)
- **compaction 触发补全提案定稿并排入 M11.7（#985）**：新增 `docs/design/proposals/compaction-run-terminal-seal.md`
  （accepted：cron / webhook / event / account 的 run 在终态立即封口归属会话当前 open 段、run 起始登记并统一 hook 准入的 agent 口径、
  低于 `min_tokens` 的段无摘要直接封口而空段不封、workflow 级 `compaction.seal_on_run_end` 关闭开关且默认开启；研判 Q1–Q4 取勾选项）与
  `docs/design/plan/wbs/m11-compaction-run-terminal-seal.md`（五包 3.5–6.5 pd，期子卡 #992、工作包 #993–#997）；
  M11 扩为 41 包 / 54–89 pd，总量 459.5–730.5 pd / 278 包 (#978)
- **控制台 /fork 斜杠指令提案定稿并排入 M10.6（#946）**：`docs/design/proposals/console-fork-command.md` 转 accepted
  （对话层命令新注册 `/fork`：全渠道加 elevated 白名单准入、父会话固定当前会话、直发豁免审批、spawn 异步执行与 fork_id 前移；
  研判 Q1–Q6 取勾选项）与新增 `docs/design/plan/wbs/m10-console-fork-command.md`（四包 4–6 pd，期子卡 #986、工作包 #987–#990）；
  `chat-slash-commands.md` 的「明确不做 /fork」一条随之修订；M10 扩为 37 包 / 65.5–100.5 pd，总量 456–724 pd / 273 包 (#978)
- **`agents.create` 免模板从零建档与 `avatar` 写入开放**：`template` 可空（2026-12-19 Maintainer 裁决，
  改写 #162 模板语义）——空 = 从零建档（默认 SOUL.md 与 registry 首建同源，`persona_patch` 照旧追加，
  `model` 缺省按「模板 → main」继承），非空 = 克隆该 agent 目录；此前缺 `template` 一律拒绝
  （HTTP 400 `template is required`），现按从零建档受理，免模板回执与 `agent.created` 事件的
  `template` 为空串。同日 Q9 写放开：`avatar` 成为 `create` 可选参数与 `update` 补丁字段
  （emoji 单字素簇或绝对 http(s) URL，校验与 `agents.list` 同走 `Config::Avatar` 单点；
  update 空串 / null = 清除） (#942)
- **安全动作自动恢复与 Attempt 接线（M10-WP3 #831）**：`RecoveryDispatcher` 把
  WP2 裁决纯函数接成自动恢复闭环——Engine 失败路径在 memo/fail/ledger/task.end
  全部落定后按 §8 顺序建/刷新恢复记录（transient+safe→retry_wait 带退避 due、
  needs_user/outcome_unknown→waiting_user、预算耗尽→needs_attention，fail 与未
  分类不落记录、行为与未接恢复一致）；到期扫描挂 TriggerManager cron 循环，
  原子 claim 恰一执行者后按 Attempt 谱系回读对账：在途即 watch 轮询不双发、
  done 收口（claimed→done 清 payload，审计留 ledger）、failed 重新裁决续期、
  interrupted 转 waiting_user、用户中止或证据不足 fail-closed 转 needs_attention；
  新 Attempt 复用 replay run id（确定性空闲号搜索，任务与孤儿意向逐号跳过）、
  `replay_of`/`tasks.parent_id`、原 trigger scope 与幂等键；派发前置复核缺幂
  等键 effectful 与 fork/join 编排原语（fork_id 随机）不自动重放；手工 replay
  经同一原子 claim 互斥（在途/他者持有/waiting_user 拒绝，needs_attention 为
  用户 retry 语义）；workflow 级 `recovery.enabled/max_attempts` 配置缺省 Q7=C
  行为不变 (#831)
- **Agent 模板语义提案定稿并排入 M10.5（#162）**：新增 `docs/design/proposals/agent-template-semantics.md`
  （accepted：模型 B 指定裁决——模板 = 角色卡同层、模板库独立根与治理字段、实例化统一 `agents.create`、
  覆盖集八项与账本审计、SKILL.md `role:` 标签改称 fork 角色技能）与
  `docs/design/plan/wbs/m10-agent-template-semantics.md`（五包 4–6 pd，期子卡 #915、工作包 #916–#920）；
  M10 扩为 33 包 / 61.5–94.5 pd，总量 401.5–635.5 pd / 233 包 (#922)
- **消息来源元数据进 LLM 消息**：Agent 此前只看到裸正文，无从得知消息经哪个渠道、哪个账号、
  谁发来。`Bus::InboundMessage` 尾置 `source`（适配器选填的 `SourceContext`：会话形态 /
  作者 / 标题），落转录时与 channel / account / peer 合成 `MessageSource` 写入
  `transcripts.source`（schema v20；存量外部渠道会话的 user 行按五段键回填三元组，回填带完成标记、
  失败留待下次启动重试）；
  正文列不改写，构造 provider 消息时渲染首行来源标记 `[source channel=… account=… peer=…
  chat=… sender=… subject=… time=…]`（值做定界符百分号编码），主 turn 历史与 fork 快照收敛到同一映射
  `Agents::TranscriptMessages`（快照 tool 行同样转 user）；`session.read` / `session.topic_read`
  行首附标记，`sessions.read`、`transcript.appended` 事件与归档文件带出 `source`。调度批次与
  重放改按整记录 `from_json` 反序列化，`team_id` / `ts` / `source` 等尾置字段不再被逐字段
  手取丢掉 (#924)
- **恢复裁决、持久状态与只读投影（M10-WP2 #830）**：`RecoveryDecision` 纯函数按
  unattended-recovery.md §6 判定顺序输出闭集动作（retry_later/wait_user/reconcile/
  needs_attention/fail），Action 层默认预算 3 次总 Attempt、30s/15m 指数退避加抖动、
  2h max elapsed、最终 deadline 优先；恢复记录按 Q1 裁决落 `occurrences` 扩展
  （schema v19 整表重建：state 扩四个持久恢复态、新增 `recovery_payload` 安全描述列，
  不新建 RecoveryCase 表），恢复身份按原 Run+action 确定性派生、原子 claim 与租约
  过期回收复用既有机制，恢复行挂 enabled=0 共享 schedule 对 wake 调度器不可见；
  `RecoveriesView` 只读投影白名单脱敏，`recoveries.list/get` 经 IPC 与 HTTP 双入口
  同源暴露（写面 resume/retry/skip/cancel 归 WP4，Engine 失败写路径接线归 WP3） (#921)
- **多 worktree 的 Shards 与 Crystal 编译缓存规范**：新增
  `docs/design/process/worktree-build-cache.md`，记录 Windows 的 `lib` junction、固定
  `S:` 盘符与 macOS 的稳定符号链接 lane、共享 `lib` 符号链接方案，以及独立
  `CRYSTAL_CACHE_DIR` 的操作步骤、并发约束与清理方法；新增 `tools/sebas-worktree`
  确定性入口（默认 dry-run、依赖共享预检、lane 锁与安全清理）及跨平台测试；更新
  process/设计索引、`AGENTS.md` 与 `CONTRIBUTING.md` 入口 (#914)

### Fixed

- **修复 IPC 管理命令未接入命令 registry 的 33 条缺口与本机免认证读取（#1136）**：IPC socket `dispatch` 此前仍是旧手工 `case` 白名单，67 条 REGISTRY 命令中有 33 条（`workflows.create/update/delete/enable/get/run`、`runs.cancel`、`tools.list`、`providers.*`、`models.*`、`plugins.*`、`bindings.*` 等）经真实 socket 回 `unknown command`，且仅新增 handler 文件只在 HTTP 自动路由、IPC 不可达；同时部分读分支直调服务层导致 `hello` 无 token 也可读 `accounts.list` 等（HTTP 同请求 401）。现 `dispatch` 入口按 `Commands.known?` 统一走 `registry_response` 与 `Commands.auth_required?` 认证（仅 `sessions.list` 匿名），业务非 2xx 错误帧补 `status` 字段；补齐真实 IPC socket 全量可达性、认证一致性与遗留 `case` 零 REGISTRY 重叠回归测试，并将原先直调 `ipc.commands.call` 的伪双传输断言改为真实 socket 测试。IPC 专有非 REGISTRY 帧（`templates.*`、`commands.list` 斜杠表等）与 `accounts.rotate-credential` 的 stdin 本机 IPC 许可保持不变。

- **扫码遇同账号异凭据改为询问覆盖，覆盖后 gateway 同步重载**：`accounts create --qr` 不再直接要求「先删除旧账号」，交互式会询问 `是否覆盖原有配置？[y/N]`，确认后经 `Landing#land(overwrite: true)` 覆盖 vault 与账号配置（仍保持单账号、不新增重复项，另一账号占用同一应用仍拒绝）；`--non-interactive` 须配 `--yes` 才会覆盖。覆盖成功后本地 CLI 经 gateway IPC `config.reload` 同步重载并如实报错；gateway 的 `reapply_qqbot_accounts` 改为对在册 QQ 账号先摘旧再重建（即使 app_id/credential_refs 不变、只有 vault 里的 app_secret 被覆盖也会重建，旧 access_token/WSS 长连接不会继续沿用）。`onboarding.poll` 新增 `overwrite_required` 状态与 `overwrite: true` 确认参数，GatewayQr CLI 与 Web 管理台同样询问确认（`--yes` 可直接覆盖）。
- **QQ 渠道补齐真实 WSS 运行时，修复扫码后「ws_transport 未注入」**：`GatewayAdapter` 此前没有生产 `WsTransport` 实现，扫码落地 accepted 后 gateway 只能报错停在 offline。现内置 `HttpWsTransport`：Hello(10) → Identify(2)（`QQBot <token>`）/带 `session_id`+`seq` 的 Resume(6) → READY/RESUMED；按 `heartbeat_interval` 发 Heartbeat(1) 并检测 ACK(11) 超时（4008 重连），op7 Reconnect 保留 session，op9 Invalid Session 清 session 后改 Identify；`stop`/热重载关闭连接并唤醒阻塞的 `next_dispatch`。按官方错误码表补 4006/4007/4900~4913 → 清 session 重连、4001/4002/4010~4014/4914/4915 → 显式失败。另修复真实 C2C 入站 `peer` 应从 `author.user_openid` 取（原只读顶层字段导致 C2C 消息被丢）、`message_id` 取 `d.id`、非数值 packet id 不再被 `u64_text` 拒绝。补本地回环 WSS 握手/心跳/Resume/Invalid Session spec；真机 `qqbot/test3` 已 READY 并跨 90s 心跳窗口保持 online。
- **QQ 探测与运行时取 gateway 地址改回官方 `GET /gateway` + `QQBot` 鉴权**：`accounts create --qr qqbot/<id>` 落地探测此前用 `POST /gateway` 恒收 HTTP 405，导致账号已保存但回执「连接未验证」；`GatewayAdapter#fetch_gateway_url` 同样错用 `POST`。`ApiTransport` 新增 `get_json`，探测与运行时统一 `GET /gateway`，`HttpApiTransport` 带 token 时改用官方 `Authorization: QQBot <access_token>`（原 `Bearer` 恒 401）；探测再校验响应 `url` 必须为白名单内 `wss://api.sgroup.qq.com/...` 才通过。真机已用扫码保存的 `qqbot/test3` 凭据走通真实探测，`NetworkProber#probe_qqbot` 回 `verified=true`。
- **CLI 支持全局 `--config` / `-c` 放在子命令之前**：`sebas --config <path> <command> ...` 现统一生效于 gateway/tui/setup/accounts/mcp/plugin（此前只有各命令自己的参数位置可识别，`accounts create --qr ...` 等命令经全局选项会报 `unknown command: --config`）；命令内 `--config` / `-c` 优先于全局配置。accounts/mcp/plugin 先摘除配置选项再原样分发子命令参数，缺值或后随选项仍明确报错并退出 1，不回退默认配置；帮助新增全局用法行。
- **钉钉扫码创建 `source` 改为官方已支持值 `openClaw`**：2026-12-23 官方《一键创建钉钉应用扫码接入流程》公开，`source` 定制需联系钉钉小二申请登记；未登记的 `sebas` 虽被 `init`/`begin` 接受，但 `verification_uri_complete` 不带 source、回落默认 OpenClaw 页，并可能因扫码组织无开发者权限被拒。`Dingtalk::Provider::SOURCE` 临时改为 `openClaw`（回显规范化为 `OPEN_CLAW`），扫码页带 `source=OPEN_CLAW`；同步更新 spec、设计文档与 WBS 口径，待自有 source 登记后再切回。

- **`accounts create --qr dingtalk/<id>` / `telegram/<id>` 接通 gateway onboarding IPC**：此前 CLI 对这两个渠道直接静态拒绝，`OnboardingService#resolve_provider` 也缺 dingtalk，即使经 IPC 也报“当前平台不支持”。现 `GatewayQr` 经 IPC 走 `onboarding.begin/poll/verify/cancel`：展示 URL/二维码、按状态机轮询、需要时从 stdin 读 4–8 位验证码、落地回执与 notes，并透出 reload failed 错误；gateway 未运行/无 discovery 时给启动指引与手工凭据路径；`OnboardingService` 补 dingtalk provider 默认解析；本地 Flow 也把 stdin 接到 `verify_reader`（weixin 经 CLI 扫码可输入验证码）；修正 setup 向导里不存在的 `sebas onboarding begin/poll` 指引。(#1123)

- **模型尝试调用会话外工具不再原样透传上游英文提示，而是先回注 LLM 再给一次纠正机会**：上游聚合端点（如 `free-first`）
  在模型请求本会话未提供的工具（例如 bash）时会返回普通文本
  `(The model asked for a tool this session doesn't have.)`。`Providers::ErrorText` 识别受控
  文案后，Runtime 把该文本作为 assistant 消息保留并追加固定 user 回注（调用未执行、只可用
  系统提示列出的工具），继续下一轮模型调用；回注占用一次工具轮，轮数耗尽仍复现才返回中文
  失败提示（原失败提示保留为兜底），`turn_status` 与 `e2e_harness` 按最终文本记 provider
  失败轮。`tool_protocol_prompt` 同时明确“只存在列出的工具、没有 shell/bash/terminal
  （除非列出）、能力问题只按清单回答、禁止 native tool calling”。`ErrorText.provider_failure_reply?`
  统一 runtime 与 e2e 的失败轮识别，避免口径漂移 (#1119)。

- **微信 iLink 收发链路接通**：`gateway start` 此前从未装配
  `Channels::Weixin::RuntimeAdapter`，`message.send` 对 weixin/dingtalk 也仍走 `send` 直发
  （恒返回 `context_missing`）；同时 iLink 入站字段（`msgs`/`text_item.text`）、公共头与
  `base_info`、`notifystart` 路径和出站 `{msg, base_info}` 形状未对齐官方 2.4.10 插件，
  造成“消息进了 sebas 但 agent 不回复”。现由 `gateway_messengers` 装配微信运行时并纳入
  热重载；`ChannelAdapter#reply_context_required?` 驱动 `message.send` 改走
  `send_with_context`；运行时字段/头/端点/出站形状对齐官方协议，`sendmessage` 非零 `ret`
  落 failed 并返回可读错误。已在本地真机完成一次入站→agent 回复→outbox sent 往返 (#1116)。

- **微信同文案重复消息不再被静默丢弃**：iLink `getupdates` 下发 `message_id` 为 JSON 整数，
  `u64_text` 只认字符串，事件 ID 退化为文本内容的派生哈希；同一发送者再次发相同文案（如两次
  「你好」）会算出相同 `event_id`，被 `weixin_inbox` 的 UNIQUE 去重吞掉，agent 收不到。现对
  Int64 范围内可精确解析的 JSON 整数同样保留原值作为事件身份，仅浮点/超大数字回落派生哈希；
  `getupdates` 调试预览附带 `message_id`，并补同文案不同 ID 不碰撞的回归 spec (#1116)。

- **模型不存在时给出可操作的中文提示**：provider 404 等模型缺失错误此前只回
  `(provider error: provider HTTP 404)`；新增 `Providers::ErrorText` 解析受控摘要
  （不记录/回显响应正文），识别 OpenAI `model_not_found`、Anthropic `not_found_error`
  与服务端 `knows no model` / `did you mean ...` 候选模型。`AgentRuntime` 改为回复
  `模型不可用：当前模型 "..." 在服务端不存在或不可用（HTTP 404）`，提示修改
  `agents.<id>.model` 并列出服务端候选模型（无候选时提示查 `/v1/models`）；其它
  provider 错误仍保持 `(provider error: ...)` 形态，`turn_status` 与 `e2e_harness`
  继续把这类回复计为 provider 失败轮。流式失败事件同样携带受控摘要 (#1116)。

- **weixin 扫码创建打通 iLink 协议与落地元数据**：`accounts create --qr weixin/...` 此前因
  `get_bot_qrcode` 未带 `bot_type=3` 拿不到二维码、状态轮询/验证码仍走 POST 老端点而报
  `get_bot_qrcode 未返回 qrcode`；修通后又因 CLI/setup 落地未把平台非秘密元数据
  `bot_id`/`api_base_url` 透传进 `LandingRequest`，扫码成功后配置校验报
  `channels.weixin.accounts[0].bot_id must not be empty`。现改为
  `get_bot_qrcode?bot_type=3` + GET `get_qrcode_status?qrcode=...`（验证码同端点加
  `&verify_code=`）、`ret`/`err_msg` 可读错误与 35s 长轮询超时；`FlowResult.account_fields`
  承载授权成功后的非秘密平台元数据，`accounts create --qr` 与 setup 向导原样带入
  `LandingRequest`；补协议/元数据/落盘回归 spec (#1111)。

- **macOS 构建不再依赖手导环境变量**：`pkg-config` 解析不到 `libcrypto` 时 `OPENSSL_VERSION` 会退化为
  `0.0.0`，`lib/openssl_ext` 随之报 `undefined method 'ctrl=' for LibCrypto::BioMethod`。`Makefile` 新增
  `openssl-env-check` 前置目标（校验 pkg-config 与 libcrypto 3.x/4.x，失败退出码 2 并给出修法），在 macOS
  上自动探测 Homebrew `openssl@3`/`@4` keg 并导出 `PKG_CONFIG_PATH`/`CRYSTAL_LIBRARY_PATH`/`LDFLAGS`/
  `CPPFLAGS`，支持 `OSSL=` / `SEBAS_OPENSSL_PREFIX=` 显式覆盖；不安装任何包，Windows 跳过。文档同步
  `docs/design/process/quickstart.md` §1.1 与 `worktree-build-cache.md` §4.3/§6。

- **首次启动缺配置直接进入 setup**：`sebas gateway` / `sebas tui` 解析出的 `config.yaml`
  不存在时，不再只打 `config not found` 并以 1 退出，而是进入同一套 `sebas setup` 向导
  与事务（`src/platform/cli/first_run_setup.cr`）；无 TTY 时仍由 setup 拒绝且不写文件。
  gateway 在 setup 成功提交后继续加载新配置并启动（下一步不再提示重跑 gateway，TUI 提示
  保留）；tui 打印下一步后退出。`accounts` / `mcp` 仍保持缺配置 fail-closed。 (#1109)

- **空配置自动生成默认 Agent**：`Config::Loader` 在 `agents` 缺失或为空对象时不再报
  `at least one agent must be defined`，而是按已声明 providers 生成内存态 `main`
  （`deepseek` 优先，否则按名字序取第一；模型取厂商默认模型或 `extra_models` 首项），
  无 providers 时用 legacy `deepseek/deepseek-chat`；显式声明任一 agent 则原样不补。
  生成不写回 YAML；`Providers::Spec` 登记各厂商的默认模型建议。 (#1109)

- **`sebas setup` 读取 `.env`**：与 gateway 同口径在加载现有配置前并入 `<home>/.env`
  （`SEBAS_ENV_FILE` / `--env-file PATH` 覆盖，`--no-env-file` 关闭），配置里的
  `${LLM_API_KEY}` 等占位符不再被 setup 入口误判为 unresolved；坏 `.env` 明确拒启。 (#1114)

### Documentation

- **M9 期级门禁记录与收尾回写**：新增 `docs/design/review/m9-gate.md`——在 `2db3570` 上实跑调度四条与文档三查
  全绿，34 包验收逐条对账，浏览器五探针 macOS 离线复跑通过，期级判定 Go；§14 路线图补 M9 行，M9 成果已随
  v0.6.0 发布、不另发 v0.7.0（Maintainer 2026-12-19 裁决），规模表、七份 M9 WBS、五份提案排期行与四份 M10 WBS
  依赖行同步改口径；§15.1 第 23 条登记 M9.2 写命令八处缺口 F1–F8（归 M10.4）；覆盖矩阵补 M9 七份提案与章节行；
  admin 协议 §9.2/§9.3 按 `ANONYMOUS_READ` 现行口径回写匿名读表述并把命令表更正为 57 条，六份相关提案加修订注 (#925)

## [0.6.0] - 2026-12-19

### Added

- **workflow 写命令闭环提案定稿并排入 M10.4（#899）**：新增 `docs/design/proposals/workflow-write-consistency.md`
  （accepted：单文件判定单一真源、写前查重与写后对账、禁用态与异名手写文件可管、`workflows.list` 四段语义；
  Q1–Q6 按提案建议项落地）与 `docs/design/plan/wbs/m10-workflow-write-consistency.md`（六包 3.5–5 pd，
  期子卡 #903、工作包 #904–#909）；M10 扩为 28 包 / 57.5–88.5 pd，总量 397.5–629.5 pd / 228 包；
  清理 M10.3 入排遗留的重复行（开发计划规模表、WBS 总览、周排期、覆盖矩阵） (#900)
- **结构化工具错误契约（M10-WP1 #829）**：`ToolResult` 增稳定 `code`、闭集
  `category`（transient/permanent/needs_user/outcome_unknown）与可选 `retry_after`
  （仅 transient 存储）；`interrupted` 映射 `outcome_unknown`（error 文本保留前缀，
  消费者改读机器分类）；src/tools 与 src/orchestration 错误调用点全量分类迁移
  （85 处盘点，范围外保持未分类无自动恢复资格）；`task.end.error.code` 改传
  工具结果稳定码（未分类保留 `action_failed` 兼容映射）；Executor 异常终态判定
  改按结构化码，清退错误文本嗅探；spec/07-orchestration.md 增 §7.7 错误契约、
  稳定码清单与调用点盘点 (#911)
- **钉钉渠道提案定稿并排入 M10.3（#873）**：新增 `docs/design/proposals/dingtalk-channel-onboarding.md`
  （accepted：设备授权式扫码 Provider、`DingtalkAccount`、Stream 长连接运行时、`sessionWebhook` 出站与
  一次性 owner 配对码；Q1、Q3、Q9 按提案建议项落地）与 `docs/design/plan/wbs/m10-dingtalk.md`（六包
  13–21 pd，期子卡 #886、工作包 #887–#892，WP1 / WP2 / WP3 以 M10.2 的 #875 / #876 / #878 为前置）；
  M10 扩为 22 包 / 54–83.5 pd，总量 394–624.5 pd / 222 包；订正 M8 渠道扩展矩阵的钉钉行 (#893)
- **微信、QQ 与 Telegram 渠道提案定稿并排入 M10.2（#871）**：契约转 accepted（§12 十二项全取
  研判建议项：两个新 Channel 都做、QQ 未获书面许可前只交付手工凭据与创建指引、自托管 Telegram
  manager bot）；新增 `docs/design/plan/wbs/m10-channel-onboarding.md`（九包 25–38.5 pd，期子卡 #874、
  工作包 #875–#883）；M10 扩为 16 包 / 41–62.5 pd，总量 381–603.5 pd / 216 包 (#884)
- **微信、QQ 与 Telegram 渠道提案草案（#871）**：新增 `weixin` iLink 长轮询、`qqbot`
  WebSocket 与 Telegram Managed Bots 扫码创建的接入设计、恢复、安全与许可边界；明确 QQ 为网页创建 +
  扫码绑定已有 Bot，`UNLICENSED` connector 未获许可前只交付手工凭据路径 (#872)
- **账号写命令族提案定稿并排入 M8.8（#692）**：`docs/design/proposals/accounts-admin-write.md`
  转 accepted（accounts.* 七命令、共用服务层、`enabled` / 显式待补凭据、`credential_refs`
  vault 与 source-only 轮换），新增 `docs/design/plan/wbs/m8-accounts-admin.md`（五包
  8–14 pd，期子卡 #845、工作包 #846–#850，前置 #844）；M8 扩为 44 包 / 82–134 pd，
  总量 356–565 pd / 207 包 (#851)
- **无人值守任务自动恢复提案定稿并排入 M10（#827）**：新增结构化错误、持久恢复、
  Attempt 谱系、安全动作重试、等待用户、结果对账与受控重计划契约；M10 七包 #829–#835
  共 16–24 pd，期父卡 #828，v0.8.0 发版须通过故障矩阵与 m10-gate (#836)
- **扫码落地服务与 setup 扫码分支（M8.7-WP4 #823）**：新增
  `src/platform/onboarding/landing.cr`（`Landing#land` 五态回执 `Accepted/Unverified/Duplicate/
  Rejected/Failed`：校验凭据形状 → 检查重复/同应用冲突 → 写 vault 并留 `keyring:` 引用 → 原子发布配置，
  失败回滚本次凭据；探测失败回执含「已保存、连接未验证」；未返回创建者标识时不生成访问绑定并提示
  不会放行任何发送者）、`src/platform/onboarding/flow.cr`（二维码/URL 展示与轮询状态机，到期刷新
  最多 3 次、`slow_down` 按增量、取消幂等）、`src/platform/onboarding/probe.cr`（飞书 tenant token
  探测与企微 aibot 长连接握手探测）。`src/platform/setup/wizard.cr` 的 wecom/lark 账号步骤新增
  「手工填写/扫码创建」选择，扫码只产 `LandingRequest` 不直接写盘；`src/platform/cli/setup_command.cr`
  在配置提交成功后逐条落地扫码账号。`accounts create --qr` 因 #692 未定稿顺延。spec 18 例。
- **企微智能机器人扫码适配器与 `bot_id` 字段（M8.7-WP3 #822）**：新增
  `src/platform/onboarding/wecom.cr`（`work.weixin.qq.com` 白名单写死，
  `generate?source=sebas&plat=<os>` 取 `scode`/`auth_url`，`query_result?scode=` 轮询；
  仅 `success` 取 `bot_info.botid`/`secret`，缺字段抛 `CredentialMissingError` 且不写凭据；
  `expired`/`timeout`→`Expired`、`fail`→`Denied`、其余→`Waiting`；`errcode` 非 0 或非 2xx 判
  `RegistrationError`；凭据形状 `{bot_id, aibot_secret}`）。`loader.cr` 的 aibot 校验接受
  `bot_id` 或 `corpid` 任一（旧配置零改动可用），`aibot_longconn.cr` 取 bot id 先读 `bot_id`
  再回落 `corpid`。spec 33 例覆盖协议字段、异常状态、旧字段兼容与重复扫码互斥。
- **飞书设备授权适配器（M8.7-WP2 #821）**：新增
  `src/platform/onboarding/provider.cr`（`PollState`、抽象 `Provider` 契约、
  `CredentialMissingError`）与 `src/platform/onboarding/feishu.cr`（
  `accounts.feishu.cn` / `accounts.larksuite.com` 白名单写死，构造与轮询双重校验，
  越界抛 `EndpointNotAllowedError` 且不发请求；`action=begin` 发
  `archetype=PersonalAgent`、`auth_method=client_secret`、`request_user_info=open_id`、
  `createOnly=true`、来源标识与 `addons`；`poll` 映射
  `authorization_pending→Waiting`、`slow_down→SlowDown`（取平台间隔增量）、
  `access_denied→Denied`、`expired_token→Expired`、成功→`Authorized` 并记
  `{app_id, app_secret}`；`tenant_brand="lark"` 且凭据缺失只切域一次，再次缺失抛
  `CredentialMissingError`，非 Lark 租户成功标 `larksuite.com`；`addons` 为 gzip+base64url，
  默认租户 scope `["im:message:send_as_bot", "im:message"]`、事件 `im.message.receive_v1`、
  回调 `card.action.trigger`）；spec 20 例覆盖六条状态路径、白名单、凭据缺失与 `addons`
  逐字段相等。
- **onboarding 内核与自带二维码编码器（M8.7-WP1 #820）**：新增
  `src/platform/onboarding/state.cr`（`Phase` 十一态状态机：`qr_ready → polling → authorized →
  credential_store → config_commit → probe → done`，外加 `cancelled/expired/denied/failed`；
  `Attempt` 单活、`Session` 按 attempt id 绑定 `poll`/`cancel`，旧 attempt 的 device code 抛
  `StaleAttemptError`；`slow_down` 按平台增量或兜底 5s 放大间隔；`tenant_brand` 域切换只允许一次；
  过期刷新上限 3 次；取消幂等且终止后不再可推进）与 `src/platform/onboarding/qr.cr`
  （byte mode、纠错 L/M、版本 1–40 自动选版、掩码按 ISO 四条惩罚分择优、半块字符渲染与静区；
  非 TTY 或 `--non-interactive` 只回 URL 并说明「未渲染二维码」，不静默卡住）。
  QR 实现以 node `qrcode` 生成的参考矩阵逐位对拍，并补 UTF-8 中文内容；spec 29 例全绿。

- **渠道扫码建 Bot 提案定稿并排入 M8.7（#817）**：新增 `docs/design/proposals/channel-qr-onboarding.md`（onboarding 状态机、飞书设备授权、企微智能机器人、`bot_id` 字段与 `corpid` 读回退、默认访问仅扫码者本人）与 `docs/design/plan/wbs/m8-onboarding.md`（五包 7.5–12.5 pd，期子卡 #819、工作包 #820–#825）；M8 扩为 39 包 / 74–120 pd，总量 332–527 pd / 195 包 (#0)

- **spec 回写 workflow.agent（M9.6-WP5 #740）**：`07-orchestration.md` §7.6 增 workflow
  字段表与执行身份派生规则（四路径、hook 键五段、未知 agent 装载拒绝、工具面按 `tools.allow`
  裁剪）；`03-core-concepts.md` §3.4 配置树补带 `agent` 的 workflows 示例。
- **cron / event / account 触发路径的归属会话（M9.6-WP4 #739）**：`TriggerManager` 的
  `cron_loop` 与 `bus_loop` 的 event / account 分支都显式传
  `ctx_session: @engine.ctx_session_for(workflow)`，四条触发路径（webhook / cron / event /
  account）的 run 会话派生闭合；新增 `spec/orchestration/triggers_ctx_session_spec.cr`
  四例端到端断言 payload `session` 的 agent 段。
- **webhook hook 会话键按 workflow 派生（M9.6-WP3 #738）**：`hook_session_key(name, agent)`
  的 agent 段取 `workflow.agent`（缺省 `main`），五段形状
  `agent:<owner>:hooks:webhook:<name>` 不变；未知 agent 仍由装载期 Validator 整条拒绝。
- **workflow run 的归属会话单点派生（M9.6-WP2 #737）**：`Engine#ctx_session_for` 按
  `workflow.agent` 派生 `<agent>:engine:orchestration`，未配置落 `main`；`start` /
  `run_sync` 的 `ctx_session` 改为可选，显式传参（恢复/重放/批量）优先于配置，
  `spawn_run` / `resume_interrupted` 继续读 payload 的 `session`。
- **工作流 agent 字段与装载校验（M9.6-WP1 #736）**：`Workflow` 增可选 `agent`（尾部默认参，
  六参构造兼容）；YAML 顶层 `agent` 键经 Parser 解析（空串视同缺省）；装载期 Validator 对
  未配置 agent 记 `workflow.<id>.agent: unknown agent '<name>'` 整条拒绝，只校验存在性。
- **agents 写路径的模型软校验（M9.5-WP3 #728）**：`agents.create` / `agents.update`
  写成功后只读模型缓存；缓存命中且 `model` 不在清单中 → 回执加
  `warnings: ["model '<x>' not found in <provider> model list"]`，配置照常写入。
  未命中、不可解析或未装配时不警告、不拉取、不阻断（`model` 仍是自由字符串）。
- **模型清单命令与进程内缓存（M9.5-WP2 #727）**：新增 `models.list` / `models.refresh` 两命令
  （token 认证，IPC/HTTP 同形）：`models.list {provider}` 命中进程内缓存回 `cached:true`，未命中
  拉取并写入；`models.refresh` 恒拉取并覆盖（成功才覆盖）。缓存每 provider 一条、TTL 600s、
  键含 `base_url`（配置热更新换端点即失效），不落 SQLite。载荷
  `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；错误码 `not_found` /
  `unauthorized` / `unsupported` / `unreachable` 显式返回，不以空清单冒充。
- **模型清单拉取与传输守卫（M9.5-WP1 #726）**：新增 `Providers::Models.fetch?`，按 wire 格式
  （openai `Authorization: Bearer`、anthropic `x-api-key` + `anthropic-version: 2023-06-01`）拉取
  `GET <base_url>/models`，解析 `data[].id` 与可选 `owned_by`；失败显式返回
  `unsupported` / `unauthorized` / `unreachable`，绝不以空清单冒充成功；10s 超时、不重试、不跟随重定向。
  原 `HttpProvider#transport_guard` 抽成 `Providers::Transport.guard` 单点，发送路径与清单拉取共用
  （https 放行、环回 http 放行、远程明文 http 默认拒绝、`allow_insecure_http: true` 显式放行）。
- **插件卸载 `plugins.uninstall`（M9.7-WP4 #746）**：透传 `PluginService#uninstall` 的
  fail-closed 引用检查与 purge 确认。被 agent / workflow / binding 引用 → `referenced` 409
  （回执 `references[]`）；仍 enabled → `enabled` 409；`purge` 缺 `confirm_purge` →
  `purge_confirmation_required` 409（回执 `scope[]` 列出 config / data 删除范围）；正常卸载回执
  `{id, removed_code, purged, references[]}` 并保留 `plugin-config/` 与 `plugin-data/`。拒绝路径
  不删除文件、不写 registry。
- **插件状态机写命令 `plugins.install / enable / disable / activate / rollback`（M9.7-WP3 #745）**：
  新增 `PluginsWriter` 薄封装 `PluginService`，五命令共用同一状态机（install 只落版本不启用，
  enable 走确认清单闸门，disable 摘指针并回引用提示，activate/rollback 走迁移事务）。回执
  `{id, version, enabled, new_capabilities[], already_approved[], installed}` 等按契约整形；
  错误码 `not_found` 404 / `invalid_package` 422 / `capability_confirmation_mismatch` 409 /
  `not_compatible` 409 / `enabled` 409 / `referenced` 409 / `lifecycle_failed` 500。
  `PluginService` 增 `package_capability_diff(path)` 与 `references(id, config_root)`；
  IPC 与 `POST /api/v1/plugins.*` 同语义，五命令均要求 token，未装配时 501。
- **插件 capability 确认闸门 `capability_diff` / `install` / `enable`（M9.7-WP2 #744）**：
  新增 `PluginService#capability_diff(id, version?)`（目标集 − 已授权集 → `new`，交集 → `already`）、
  `install_with_confirmation(path, confirm_new_capabilities)` 与
  `enable_with_confirmation(id, confirm_new_capabilities)`。确认清单与差集排序后逐项比对，
  缺项/多项/空差集传清单均拒绝为 `CapabilityConfirmationMismatch`（`missing[]` / `unexpected[]`），
  拒绝路径不调 `installer.enable`、不写 registry、不落版本目录；空差集可省略清单。
  CLI `plugin enable --approve-capabilities` 布尔语义不变，拒绝消息改为逐项列出新增能力名。
- **插件只读管理面 `plugins.list` / `plugins.get` / `plugins.validate`（M9.7-WP1 #743）**：
  新增两条匿名只读命令（`plugins.list`、`plugins.get`）与一条 token 命令
  （`plugins.validate`；HTTP `GET /api/v1/plugins.list`、`GET /api/v1/plugins.get`、
  `POST /api/v1/plugins.validate` 同语义）。`list` 按 id 升序回
  `{id, versions[], active, enabled, approved_capabilities[]}`；`get` 附
  `version_details[{version, api_version, capabilities[], hooks[], entry, sha256}]`，未安装 404
  `not_found`；`validate {path}` 复用 `Manifest.parse` 与包根白名单（`spec`/`examples` 容忍），
  不写盘，回 `{valid, id?, version?, capabilities[], hooks[], errors[]}`；空 `errors` 才 `valid:true`。
  未装配视图时三条命令均 501。

- **厂商密钥轮换 `providers.rotate-key`（M9.4-WP3 #722）**：token 写命令
  （IPC 与 `POST /api/v1/providers.rotate-key` 同语义），载荷 `{name, api_key}` 只写
  `vault("provider", name, "api_key")`，不碰 YAML、不触发热重载。`provider` 不存在 404
  `not_found`；vault 未装配或 `VaultError` 时 fail-closed 回 `internal`，配置与旧值都不动；
  回执 `{name, api_key:{status}}`，密钥值不进回执、日志或错误消息（错误只带 provider 名）。
- **厂商写命令 `providers.create` / `providers.update` / `providers.delete`（M9.4-WP2 #721）**：
  三条 token 写命令（IPC 与 `POST /api/v1/providers.{create,update,delete}` 同语义）。写管线为
  「入参校验 → `Providers.resolve` 预检 → `YAML::Any` 合并 `providers.<name>` 段 →
  `reload_from_content` 先验后换 → tmp+fsync+rename 原子写回」，预检或重载失败整体拒绝且不落盘，
  写盘失败回滚配置引用并回 `internal`。`delete` 被 `agents`（provider/provider_ref/fallbacks）
  引用时 409 `conflict` 并回 `referenced_by:[{agent,field}]`。回执
  `{name,applied,restart_required,degraded,warnings}`；`api_key` 只写 vault（vault 失败仅 warnings，
  明文不落 YAML、不回显、不进日志）。

- **厂商管理视图 `providers.list` / `providers.get`（M9.4-WP1 #720）**：新增两条只读命令
  （IPC 与 `GET /api/v1/providers.list`、`GET /api/v1/providers.get` 同形状、匿名可读）。返回
  `{name, protocol, base_url, base_url_source, allow_insecure_http, api_key:{status}}`：
  `base_url_source` 区分 `config`（显式配置）与 `spec_table`（缺省回退规格表，如 `deepseek`），
  `api_key.status` 只看 vault 有无（`configured|missing`），**任何字段都不回显密钥值**；
  未知 name 404 `not_found`。未装配时 501。

- **技能库管理视图 `skills.list` / `skills.view`（M9.3-WP3 #716）**：新增两条只读命令
  （IPC 与 `GET /api/v1/skills.list`、`GET /api/v1/skills.view` 同形状、匿名可读、不受
  `tools.allow` 裁剪）。`skills.list` 返回 `{skills:[{name,description,role,path,locked,
  usage{count,last_activity},stale}], usage_available}`——`stale` 直接复用
  `Curator#stale_candidates`（无 usage 证据不算、locked/pinned 跳过），`usage_available=false`
  表示 usage sidecar 读失败而不是「都没用过」；`skills.view {name}` 回 `{name,body,
  front_matter,role,path,locked}`，不写 usage、不过审批门，未知名称 404 `not_found`。
  未装配时 501。
- **工具面管理视图 `tools.list`（M9.3-WP2 #715）**：新增只读命令 `tools.list { agent? }`（IPC 与
  `GET /api/v1/tools.list` 同形状、匿名可读）。返回 `{agent, allow{raw,normalized},
  tools[{name,source,side_effect,risk,included,excluded_by?}], excluded[{name,source,reason}]}`：
  生效面与 turn 期同一装配（`Tools::Face.build` 装两次——全集 `allow=["*"]` 与真 allow——相减），
  `source` 按契约收口为 `builtin / skills / assembly / web / dialog_fork / plugin`，
  `excluded_by` 取 `Face::REASONS`（`tools.allow` / `not_assembled` / `plugin_disabled` /
  `front_desk_narrowed`）。allow 归一化：`nil` 与 `["*"]` → `"*"`，`[]` → `[]`，名单原样；
  省略 `agent` 取主 agent 并明写，未知 agent 404 `not_found`。未装配时 501。
- **工具面单点装配（M9.3-WP1 #714）**：新增 `Tools::Face.build`（`src/tools/face.cr`）——
  基础/技能/协作/web/命令/fork 六面按固定顺序装配，`tools.allow` 裁剪与 front-desk 收窄
  在装配内完成，并输出 `ExcludedEntry{name, source, reason}` 差集（`tools.allow` /
  `front_desk_narrowed` / `not_assembled` / `plugin_disabled`）。`agent_turn` 改调
  `build_tool_face`，删除 dispatch 内三份并行序列（`attenuated_registry` /
  `restrict_registry_to_read_only` / `register_skills_face` / `register_web_face`）；
  `spec/support/collaboration_spec_helper.cr` 同步走单点。装配顺序与生效工具集合与改动前
  一致（既有 spec 全绿）。
- **runs.replay 与 runs.list 状态过滤（M9.2-WP4 #711）**：`runs.list` 增 `state` 三档——
`unfinished`（缺省，intent 对账口径）、`terminal`（done/failed/stopped/cancelled/interrupted，
按 `updated_at` 倒序）、`all`；终态档返回 `run_id/status/updated_at`，非法值 HTTP 400、IPC
`error`。新增 `runs.replay`（IPC 与 `POST /api/v1/runs.replay` 同形状、写命令要 token）：
前置拒绝——不存在 404、`outcome_unknown` 412（交 RunRecovery 裁决）、非终态 409、
`interrupted` 409、workflow 未注册 412、effectful 动作缺 `idempotency_key` 412；通过后
attempt 递增生成 `run:<workflow>:<event>:replay:<n>`，幂等键作用域取原触发（effectful
必须显式写键），ledger 记 `run.replay_requested` 与 `run.replay_started`。
- **runs.cancel 协作式取消（M9.2-WP3 #710）**：新增 `runs.cancel`（IPC 与
  `POST /api/v1/runs.cancel` 同形状、写命令要 token）。默认协作式：登记进程内取消标记，
  执行循环在每个动作开始前检查，命中即不再开始后续动作、当前动作跑完，终态 `stopped`，
  账本记 `run.cancel_requested`（登记）与 `run.cancelled`（终态）；重复取消幂等，已终态
  run 直接回当前状态。`force:true` 第二档走 `record_run_outcome_unknown`（状态保持运行态，
  交 RunRecovery 复核），账本记 `run.cancel_forced`，回执明写「相位副作用未知」。
  取消标记是进程内状态，不新增库列/表；重启后由 `resume_interrupted` 的恢复裁决收口。
- **workflow 写命令与热重载（M9.2-WP2 #709）**：新增 `workflows.create/update/delete/enable`
  四写命令（IPC 与 `POST /api/v1/workflows.*` 同形状、写命令要 token），共用「parse/validate
  → 同目录 tmp+fsync → rename → 全量对账」管线：非法内容不落盘、重名与 `if_revision` 不匹配
  返回 `conflict`、`delete` 遇在途 run 返回 `conflict` 并列出 `run_ids[]`。新增
  `WorkflowReloader`：目录 → 引擎注册表 + 触发面一次对账（新增注册、revision 变化替换、
  消失注销），删除/禁用/改型运行期即时生效——`@webhook_names` 重建、`sched:cron:` 行停用，
  无需重启；单文件解析失败保留旧注册，重载失败回执 `internal` 且不回滚文件，账本记
  `workflow.created/updated/deleted/enabled/disabled/reload_failed`。
- **workflows.list 与装载对账（M9.2-WP1 #708）**：新增只读命令 `workflows.list`（IPC 与
  `GET /api/v1/workflows.list` 同形状、读命令匿名）：`workflows[]` 给已装载项的
  `id/description/enabled/trigger/actions_count/revision`（`revision` 为文件内容 sha256），
  `directory{loaded,skipped}` 暴露「目录里有、但没装载」的差集，`skipped.reason` 取
  `disabled / parse_error / invalid / duplicate_id / unreadable` 词表。网关装载与对账共用
  `WorkflowDirectory.scan`，不再有两套 parse/validate 口径；重复 id 只认首个并记 `duplicate_id`。
- **管理台三平台打包与浏览器端到端验收（M9.1-WP7 #683）**：Windows release 产物
  `bin/sebas.exe` 9,154,553 B、`sebas version` 37ms、启动到面板就绪 559ms（中位），运行时
  需 `sqlite3.dll` 同目录；Linux 按 `release.yml` 静态链接口径产出 `bin/sebas-linux`
  13,521,616 B，裸 `ubuntu:24.04` 跑 `sebas version` 退出码 0；面板 `/` 200 / 4,121 B、
  资产带 CSP 等安全头，读命令匿名 200、写命令无 token 401；新增零依赖
  `tools/web_console_acceptance_probe.mjs`（Edge + CDP 真 DOM）四段全过——只读面、对话提交、
  审批批准、写操作。macOS 本机未实测（CI 走自托管 `macos-ci`）。
- **管理台写操作与审批决策（M9.1-WP6 #682）**：Agent 元数据编辑只提交显式改动
  （`display_name`/`model`/`tags`/`persona_file`），`agent_id` 前端拦一次、服务端再拒一次
  （400 `immutable`）；新建 Agent 走模板向导；审批 approve/deny 需 token，无待决时原文
  `no pending approval`；Today 日终四操作接 `commitments` 路由，改期/收窄缺参数前端拦截、
  服务端 400 兜底；写失败保留草稿并回显服务端原文。
- **管理台对话提交与状态找回（M9.1-WP5 #681）**：composer 仅对 tui 本地会话可用；`tui.input`
  的 200 只显示「已入 bus」，终态以 `tui.submissions.get` 与 `tui.admission` 为准；同键重试
  幂等、同键不同文呈现 `client_submission_conflict`；待决快照存 `sessionStorage`（不含 token），
  刷新后按快照找回、SSE 断线按 `after_cursor` 对账。
- **管理台只读视图（M9.1-WP4 #680）**：Agents（avatar 与分类派生树、persona/skills 显式「未暴露」）、
  Sessions（三分区、`limit` 续页、归档整份回放）、Fork-Join（只呈现一级）、Approvals（`deny_only`
  只出拒绝）；`sessions.read` 增 `limit` / `has_more` / `next_cursor`，宽屏与 320/390 窄屏均无页面级横向溢出。
- **Agent 展示元数据 avatar（M9.1-WP3 #679）**：配置层 `agents.<id>.avatar` 支持 emoji（单字素簇，
  含 ZWJ/旗帜/肤色）与绝对 http(s) URL，非法形态在加载期定位到 `agents.<id>.avatar` 拒绝；
  `agents.list` 增加 `avatar` / `avatar_kind`（读取现算，不进实例），TUI 渲染路径零改动。
- **管理台静态资产与安全骨架（M9.1-WP2 #678）**：`/` 与 `/assets/*` 三个入口编译期嵌入（合计 12,006 B，
  release 无运行时目录依赖），统一 CSP/nosniff/no-referrer/X-Frame-Options/no-store；零构建前端骨架含
  token 仅内存、`fetch` 读事件流、指数退避重连与 `after_cursor` 对账。
- **共享命令服务与 HTTP 管理面（M9.1-WP1 #677）**：新增 `src/admin/service/`，把 agents / sessions /
  approvals / tui / fork-join / llm.metrics 六域的校验、错误文案与载荷形状收敛到一处；IPC 变薄适配，
  HTTP 新增同名 `/api/v1/` 路由（读命令匿名、写命令 401），两传输共用一个实例，形状由同一份 spec 断言。

- `sebas mcp token {set,delete,status}`：把 gateway `/mcp` 的 Bearer token 写进 vault（标准输入读入、
  不回显、幂等删除），补上 `mcp.server.auth.token_ref` 的供给手段。
- MCP 服务端可挂载到 gateway 现有 HTTP 监听器（`mcp.server` 配置：`enabled`/`http_path`/`auth.token_ref`/
  `expose`），独立 Bearer 鉴权先于 Admin token 闸；首版暴露工具面（契约 §9.1，M8.3-WP5 收尾）。
- **渠道账号管理面（M8.2-WP1 #143）**：新增 `sebas accounts {list,probe,disable,enable,rotate-credential}`
  与 IPC/HTTP 双入口——`accounts list` 返回四渠道账号状态，`channels probe` 探测可达性，disable 优雅停掉该账号
  的连接 fiber 并拒绝后续启动，enable 重建适配器，rotate-credential 写 keyring 后热重建；
  未装配管理面时 HTTP 返回 501。setup 向导的渠道枚举改为遍历 `CHANNEL_KINDS`（含 Slack），
  不再硬编码 email/wecom/lark。
- **Slack 渠道适配器（Socket Mode 收信 + Web API 发送，M8.1-WP5 #141）**：新增
  `src/channels/slack/{adapter,socket_mode,web_api,markdown}.cr`。收信按「先落库
  （`slack_events`，`event_id` 主键）→ 再按 `envelope_id` ACK → 再入总线」顺序，
  启动扫描 `dispatched=0` 补投，覆盖 ACK 后进程被杀窗口；同 `event_id` 重投只 ACK
  不二次入总线，`bot_id`/`subtype` 消息只 ACK 不落库。出站 `chat.postMessage`
  按 `(account, channel)` 1 msg/s 限流，429 读 `Retry-After` 冷却后重试一次；
  Markdown 子集转 Slack mrkdwn，超长按 39000 字符切分。网关装配按账号绑定，
  缺 `app_token`/`bot_token` 显式拒绝；`SlackAccount` 增可选 `api_base_url`。(#141)

### Documentation
- **渠道接入文档与示例、v0.6.0 发布准备（M8.2-WP2 #144）**：README 新增 Channel matrix
  （email / wecom / lark / slack / telegram × 接收形态 × 必填凭据 × 示例），Features 补
  Slack、Telegram 与 MCP，指向 `examples/mcp/README.md`；`examples/` 新增
  `wecom-callback.yaml`、`lark-bot.yaml`、`slack-bot.yaml` 三份可直接启动的最小配置；
  spec 05 §5.5 补限流/排重核实引用（20 条/分、45009、`msgid`）、§5.6 补长连接生产接线
  （endpoint 换 wss、protobuf 帧、事件回执与 5 次/秒频控）、§5.9 改写为五形态全部装配；
  `shard.yml` 与 `src/version.cr` 同步 0.6.0；`spec/sebas_spec.cr` 增加两处版本号一致性守卫，防止后续发版漂移。(#144)
- **M8.6-WP5 端到端验收与文档回写（#657）**：新增 `spec/platform/cli/command_e2e_spec.cr` 五例
  覆盖 TUI 活跃 turn 中间 `/stop`（边界生效、`stopped` 终态）、email 真实引用块中 `/stop`
  不触发、未授权 `/approve` 拒绝与白名单命中对照、未知命令回执不写 transcript/不进批次，
  以及 TUI 提交记录缺失或损坏时的 fail-closed 负例；回写 `06-session-memory.md` §6.3.2
  （`/new` 与引用剥离口径）、`09-admin-protocol.md` §9.2（`commands.list`），证据并入
  `docs/design/review/m8-gate.md`。(#657)
- **M8.4-WP4 三平台验收与文档回写（#499）**：补三平台证据矩阵（ubuntu 24.04 docker / macOS CI /
  Windows 11，`spec/tools/command_*` 全绿含 POSIX 孙进程回收）、命令路径证据（argv、shell、`rm -rf .`
  hardline 拒绝与 `rm -rf ./build` 放行对照、白名单、超时杀树双平台、并发闸、UTF-8 替换解码）；
  `command-execution.md` §12 三项裁决定稿（Windows 默认 `cmd.exe`、超限立即拒绝、ledger 每 turn 新建）；
  `examples/config.example.yaml` 增 `command:` / `approval:` 示例，README 增「Local command execution」
  用户文档（默认关闭、L3 审批、非沙箱不限制出网、不支持交互式、输出截断）。(#499)
### Fixed
- **Supervisor 账号运行态按 account_id 单键致跨渠道同名串写误删（#844）**：`@health`/
  `@last_health`/`@parked` 与健康查询改 `(channel_type, account_id)` 复合键，跨渠道同名账号的
  健康、park 与移除互不串扰；`remove_account` 释放 `@fingerprint_owner` 记录，同凭据重注册
  不再误 park，重注册成功清陈旧 parked 态；accounts_admin / gateway_messengers / gateway_reload /
  gateway_telegram 四处调用点同步双键化。(#852)
- **setup 向导写出的 wecom 配置自过不了 Loader（#818）**：`CHANNEL_CREDENTIALS["wecom"]` 补齐
  `secret`（app-callback 的第 5 项，供 gettoken）与 `aibot_secret`，并新增 `MODE_CREDENTIALS` /
  `MODE_FIELDS` 按 `mode` 分流必填集——向导只问所选形态的项，aibot 形态不再被问 `callback_path`；
  `ChannelAccount#missing` 同步按形态判定，不再「向导一路绿灯、下次启动报 ValidationError」。
  `wizard.cr` 的 lark platform 默认值改为复用 `CHANNEL_DEFAULTS`（删掉重复的 `"feishu"` case），
  `with_credential` 不再丢既有凭据引用。`spec/platform/setup/channel_config_spec.cr` 补两种形态
  的向导→Loader 联调用例。(#818)
- **Linux 发行产物缺 `libxml2` 导致裸机不可用（#671）**：`release.yml` 的 Linux 静态链接清单补
  `-lxml2`（zlib / liblzma / libm 保持动态），并新增裸 `ubuntu:24.04` 容器跑 `sebas version`
  的 smoke 步骤，把「runner 可执行 ≠ 发行可用」纳回 CI 验收口径。(#671)
- **MCP 通知帧被当作非法请求（互操作修复）**：`sebas mcp serve` 对无 `id` 的 JSON-RPC 通知
  （如 `notifications/initialized`）原先返回 400 Invalid Request，导致官方 TypeScript SDK client
  握手失败；现按 Streamable HTTP 口径返回 202 且无响应体，缺 `method` 的帧仍按 Invalid Request 拒绝。
  官方 `@modelcontextprotocol/sdk` 1.32.2 已实连验证 initialize / resources / prompts。
### Added
- **M8.1-WP3 企微 AIBot 长连接主路（#233）**：新增 `src/channels/wecom/aibot_longconn.cr`，
  按官方 Node SDK 源码核对帧协议后实现：`aibot_subscribe` 认证（`headers.req_id` +
  `body.bot_id/secret`）、30s 心跳且连续 2 次无回执判死、`aibot_msg_callback` 入总线
  （会话键含 account 维度）、`aibot_respond_msg` 回复透传回调 `req_id`（5 分钟 TTL，过期
  退化为 `aibot_send_msg` 主动发送）、errcode 非零转 typed error（`aibot errcode=…`）、
  断线退避 5s→10s→…→60s 封顶、`disconnected_event` 被踢下线不重连、`msgid` 经 store memo
  重连不重放；`gateway_messengers.cr` 按 `mode: aibot-longconn` 装配并与 app-callback 按
  账号互斥。`spec/channels/wecom_aibot_spec.cr` 5 例 + 装配/热更新 4 例。(#233)
- **M8.1-WP4 飞书/Lark 生产接线（#234）**：新增 `src/channels/lark/ws_longconn.cr`（`pbbp2.Frame`
  编解码、`WsEndpoint.fetch`、WS 适配器：5s→60s 退避、心跳、`event_id` memo 排重先写后投、
  回执回写）、`src/channels/lark/outbound.cr`（`im/v1/messages` + Bearer tenant token、
  `(account_id, peer)` 5 次/秒桶、230020/429 退避重试、typed error）；`LarkCallbackAdapter#send`
  委托同一出站；`gateway_messengers.cr` 的 lark 装配按 `receive` 分 `ws-longconn`/`webhook`，
  并由 `app_id`/`app_secret` 注入 `LarkTokenProvider`。`spec/channels/lark_ws_spec.cr` 6 例；
  真机段（#22）未实测，单应用 ≤50 连接计数与平台混用检测未实现。(#234)
- **M8.1-WP2 企微 app-callback 生产接线（#232）**：入站兼容企微 **XML 密文信封**
  （`<xml><Encrypt>…</Encrypt></xml>`，保留 JSON 形态），验签/解密后仍走既有排重→总线；
  出站实装 `message/send`（`corpid+secret` 经 `TokenProvider` 换 `access_token` 并缓存，
  40014/42001 失效重取、60020 映射为带账号 id 的 typed error，错误串不含 secret），
  幂等键透传 `X-Idempotency-Key`；配置 app-callback 凭据集增 `secret`（装配期 fail-loud），
  新增可选 `api_base_url`。spec 6 例（XML 信封+排重、出站字段+token 缓存、60020/42001、
  无 provider fail-loud、配置校验）。(#232)
- **M8.1-WP1 ChannelAdapter 扩展点定稿（#235）**：`CHANNEL_TYPES` 登记 `slack`
  （双 token 命名凭据集，`channels.slack.accounts[]` 缺 `app_token` / `bot_token`
  拒绝，支持 `credentials` 与 `credential_refs` 两种来源）；`Bus::InboundMessage`
  尾置新增 `team_id` / `ts`（默认 nil，旧适配器与旧 intent payload 零改动），
  `channel` 由 `peer` 承载；装配前凭据引用解析覆盖 slack。设计稿落 `05-multi-account.md`
  §5.7 适配层扩展点定稿段。spec 8 例。(#235)
- **M8.6-WP4 `/new` 封段与 email 引用剥离（#656）**：命令注册表增 `new`；`/new` 走与闲置封口
  同一 `CompactionRunner`+`Lifecycle::Store#seal_segment` 路径（摘要落段行、不写转写），
  锚点取封口前最后一行的快照尾；封口后无新原文即 dormant，下条原文从锚点+1 开新段；
  活跃 turn / 归档 / fork 会话拒绝；有 collecting 桶时先隐式 `/flush` 再封段；回执
  `sealed segment <id>`，压缩失败与锚点越界显式 `new failed`。email 入站命令判定前剥离
  引用块与签名（`>` 行、`On ... wrote:` 之后、`-- ` 之后），正文原样入会话。spec 5 例。(#656)
- **M8.6-WP3 配置、白名单与聊天内审批（#655）**：`gateway.commands` 子块（`enabled`
  缺省 true、`elevated_allow_from` 缺省空数组，条目须三段 `channel:account:peer`，
  非法值加载期拒绝）；白名单匹配复用 `Routing::Table` 的 most-specific 口径；
  `/approve <id>` `/deny <id>` 接 `Approvals::Center`，`by` 记渠道身份（审计行）；
  空白名单 fail-closed 回 `not authorized` 且不改审批状态；未知/已决/过期 id 三类
  回执可辨；`enabled: false` 时全部命令按普通聊天文本处理；热更新下一条命令生效。
  spec 5 例。(#655)
- **M8.6-WP2 `/status` 只读聚合（#654）**：命令注册表增 `read_only` 标记（`/help`、`/status`），
  `/status` 单条多行纯文本聚合会话 lifecycle、活跃 turn 与 stop 标记、pending 批次/字节、
  in-flight 批次、queued steer 数与 `batch_mode`/steer 开关；归档会话上只读命令放行且
  不写 transcript（写类命令仍 fail-closed），结构化日志只记命令名/session/结果。
  spec 4 例（空闲/活跃/待聚合负载/归档三态）。(#759)
- **M8.6-WP1 命令注册表与统一入口（#653）**：新增 `CommandRegistry`（name/usage/summary/
  elevated/arity/channels + A2 文法判定 + canonical 位）作为对话层唯一的命令识别入口，
  在 `schedule_input` 的 TUI 分支之前判定（TUI 用提交记录冻结的 `session_key`，命中即落
  `handled` 不进批次）；`/help` 与 IPC 匿名读命令 `commands.list` 由同一注册表渲染；
  未知命令回 `unknown command: /xxx（可用 /help 查看）`，不写 transcript、不进批次；
  `/steer` 补 `steer accepted|queued|rejected: <reason>` 单行回执与空参用法回执；
  `control_command?` 改走注册表。spec 17 例（注册表 12、TUI/email 双路径 e2e 5）。(#758)
- **M8.5-WP5 TUI 进程面板（#591）**：左栏顶层新增跨 agent 的 `Processes` 分区，折叠态一行
  `▸ Processes (N)`；`Ctrl-P` 展开为 `▾ Processes (N)` 进入进程焦点，行内展示来源图标、可执行名、
  owner（null 显示「（无归属会话）」）、cwd、已运行时长与状态；主区详情七项（命令行、pid、
  pgid_or_job、启动时间、stdout/stderr 字节、超时预算、状态），`↑↓` 换选中、`Esc` 退出焦点、
  `t` 进终止确认（`y`/Enter 发 `processes.terminate`，`n`/Esc 取消）。数据源为 `processes.list`
  快照 + `process.started`/`process.exited` 事件 + 启动/5 秒 tick/重连对账，快照失败保留旧数据。
  窄终端折叠优先级：`< 80` 列展开态也只保留计数行且不出详情，`80–99` 列 3 行，`≥ 100` 列 6 行。
  键位迁移：`Ctrl-P` 由「分身回上游」改为进程分区开关，分身回上游移至 `Ctrl-U`。spec 7 例。(#756)
- MCP stdio server 连接接入统一进程登记表：`source=mcp:<command>`、argv 合成命令、`cwd` 取配置、`owner_ref` 恒 null；`stop`/`degrade!`/重连注销且 `id` 不复用。登记表新增活动级 `activity=idle|busy`（与进程级 `running|terminating` 正交），`processes.list` 同步返回；`idle` 只展示不回收（#590）。(#751)
- **M8.5-WP3 插件 runner 来源接入登记表（#589）**：`Plugins::Runner` 新增可选
  `platform/process_registry` 注入；每次 action/hook 在解释器 spawn（POSIX 立组 /
  Windows 调用级 Job 指派）后登记，`source="plugin:<id>"`、`command` 取
  `spawn_command` 合成后的实际命令行、`cwd` 取 runner 当前目录、`timeout_ms` 取
  本次调用预算、`owner_ref` 恒 null（`Dispatch` 签名未透传 session）；读帧循环累加
  `bytes_out`（只计数不留内容），`ensure` 按 `terminating→terminated` / `timeout` /
  `terminated`（协议违规）/ `exited` / `crashed` 写终态并注销；`Finished` 增
  `bytes_out`，`process.exited` 事件同步携带。spec 5 例覆盖四条退出路径与并发独立登记。(#750)
- **M8.5-WP2 command.exec 来源接入登记表（#588）**：`CommandRunner` 新增可选
  `platform/process_registry` 注入（`CommandTool` 传 `shared`），spawn 成功并
  `track_call_root` 后登记、`ensure` 里 `Handle#finish` 注销；`source="command.exec"`，
  `command` 与审批卡同源渲染，`cwd` 为三层校验后的实际目录，`owner_ref` 由调用方渲染为
  `session:<key>/account:<id>`，`timeout_ms` 取请求与 `max_timeout_ms` 较小者；
  `bytes_out` 按实际读取累加（截断后继续计数，只计数不存内容）；终态原因区分
  `exited`/`timeout`/`terminated`/`crashed`，`processes.terminate` 等到退出确认才落终态。
  spec 6 例。(#748)
- **M8.5-WP1 进程登记表与受控终止（#587）**：新增 `src/platform/process_registry.cr`（id `proc:<n>`
  单调不复用、运行表 + 最近 50 条已结束环形窗口、`finish` 幂等、`terminate` 五态返回、事件只携
  source/pid/state 不含输出）与 `src/admin/ipc/process_commands.cr` / `server.cr` 接线：
  `processes.list {state?, limit?}` 与 `processes.terminate {process_id, unattended?}`，两条都要求
  token（进程表含 pid 与命令行，属本机运维面，是「读也认证」的唯一显式例外）；`terminate` 走
  `Approvals::Center` L3 且不复用 memo，`args_summary` 只由服务端从登记表构造；字段名用
  `process_id` 避开帧信封 `id` 的响应关联键。spec 15 例（登记表 9 + 管理面 6）。(#747)
- **M8.4-WP3 命令工具审批接线与工具面装配（#498）**：`command.exec` 声明
  `Irreversible/High/Effectful` 且不适用审批 memo（同一命令重复调用仍需人工批准）；
  新增 `Tool#preflight` 规则闸，在 `Executor#irreversible_gate?` 之前跑
  `CommandRules` 白名单与 token 级 hardline——命中即拒且不产生审批请求，`approval.mode=off`
  也不能越过。审批摘要统一为 `mode/cwd/command`，超 512 字符打「（展示不全，仅可拒绝）」
  标记并派生 `Request#deny_only`：中心侧驳回批准、`approvals.pending` 与
  `approval.requested` 带 `deny_only`、TUI 卡片收起 `y` 与点击批准位。
  `Tools::Command.apply_face` 改为先注册再 `restrict_to`，修复命令工具绕过 `tools.allow`
  的顺序缺陷；`command.enabled=false` 时不注册，不进 `Tools.default_registry`。
  `spec/tools/command_approval_spec.cr` 6 例 + `spec/tools/command_registry_spec.cr` 7 例 +
  approvals 的 deny-only 2 例。(#498)
- **M8.4-WP2 命令执行器与进程治理（#497）**：新增 `src/tools/command/`——`CommandRunner`（argv 直接 `Process.new`、shell 仅 `command.shell.enabled` 后可达；POSIX `ulimit -v/-t` 固定 wrapper；cwd 三层校验含 root 自身特判与 symlink 逃逸拒绝；到点先 `kill_tree` 再 terminate；stdout/stderr 各 64 KiB 截断）、`CommandTool`（`command.exec`，Effectful/High/NetWrite，`CommandRules` 前置 hardline + 白名单 + shell 开关）、`Render` 引号转义；`gateway_dispatch` 按 `command.enabled` 注册；主对话 `AgentRuntime` 每 turn `Tools::EffectsLedger` 写回 `task.effects`。`spec/tools/command_runner_spec.cr` + `spec/tools/command_tool_spec.cr` 14 例。(#497)
- **MCP Server Facade（M8.3-WP8 #469）**：新增 `src/mcp/server/`（`TokenAuth` 独立 Bearer 鉴权 + principal 白名单、`Facade` 的 initialize/tools/resources/prompts 方法表与 scope 校验、`HttpHandler` 的 `/mcp` POST 路由、`StaticCatalog` 只读目录、`IpcExecutor` NDJSON 薄桥）与 `sebas mcp serve`；gateway IPC 新增 `mcp.tools.list`/`mcp.tools.call`，经既有 `Tools::Executor` 执行（hook/L3 审批/台账/预算复用）。`spec/mcp/server_spec.cr` 9 例。(#469)
- **MCP 互操作验收与示例（M8.3-WP9 #470）**：新增 `spec/mcp/interop_spec.cr`（按官方 client 调用序列验收 2025-06-18/2025-11-25 帧形状：initialize、tools/list、tools/call、resources、prompts、错误码、HTTP 鉴权）；新增 `examples/mcp/`（principals、catalog、README 用法）；`m8-gate.md` 补 WP9 验收表并登记未实测项（热更新 generation/drain、官方 SDK 实连）。(#470)
- **MCP Resources 与 Prompts（M8.3-WP7 #468）**：新增 `src/mcp/client/catalog.cr`（具体 URI 与 RFC 6570 简单模板展开、scope 检查、字节上限超限拒绝）与 `src/mcp/bridge/resource_tools.cr`/`prompt_tools.cr`（每 server 四工具 `mcp.<server>.resource.list|read`、`prompt.list|get`；正文与模板按不可信数据标记，prompt 只返回内容不执行）；`Naming.generic` 支持点分层工具名。`spec/mcp/resource_prompt_spec.cr` 9 例。(#468)
- **MCP 工具桥接与治理（M8.3-WP6 #467）**：新增 `src/mcp/bridge/`——`mcp.<server>.<tool>` 命名与冲突拒绝、schema 预校验、远端 annotations 只作提示（默认 Effectful/High/NetWrite，仅宿主覆盖可降级，destructive 顶回 NetWrite）、结果映射（文本合并 + 结构化 JSON + 非文本摘要 + 上限截断 + isError）、描述标「不可信数据」；`Registry#register!` 冲突抛 `Tools::ConflictError`。L3 不可逆工具经既有 Executor 审批链，未批拒绝。`spec/mcp/bridge_spec.cr` 9 例。(#467)
- **MCP OAuth 2.1 与 token_ref（M8.3-WP5 #466）**：新增 `src/mcp/auth/`——RFC 9728 protected resource metadata、RFC 8414/9207 授权服务器 metadata 与 `iss` 校验、PKCE S256、一次性 state、环回回调校验、令牌绑定与刷新；`src/platform/keys/mcp_token_store.cr` 提供 vault 适配。配置只存 `token_ref`（`mcp:<server>:<digest>`），令牌只进 vault，`inspect` 与错误消息脱敏；刷新失败删除坏令牌并上抛（fail-closed）。`spec/mcp/auth_spec.cr` 18 例覆盖跨 AS/资源复用拒绝、state 复用拒绝、iss 不符拒绝、刷新失败清空与 vault 往返。(#466)
- **MCP stdio Client 与进程生命周期（M8.3-WP3 #464）**：新增 `src/mcp/transport/stdio_client.cr` 与`src/mcp/client/stdio_client.cr`——argv spawn + 环境白名单、stdout 逐行帧读（非协议行/超大行即销毁连接）、stderr 有界诊断尾部、`stop` 复用 `Platform::ProcessTree` 回收进程树（POSIX 进程组 / Windows Job Object）；
- **MCP 协议核心（M8.3-WP2 #463）**：新增 `src/mcp/protocol/` 纯函数协议层——JSON-RPC 2.0 严格帧（顶层字段闭集、单帧 1 MiB / 总量 16 MiB）、约定子集 schema 校验（未知关键字即拒绝）、工具/资源/模板/提示词类型与内容块、三版本协商与错误闭集。transport、网关与审批接线归后续包。(#463)
  client 侧 `disabled→connecting→ready⇄degraded→stopped` 状态机、discover→initialize 握手回退、四类目录发现、按 id 派发与单次超时取消、指数退避重连后重新发现。`spec/mcp/stdio_client_spec.cr` 用编译出的假 server覆盖正常调用、stdout 污染、孙进程回收、断线重连与空闲超时。(#464)

### Fixed
- **email 配置域收口（#240，M8.1-WP7）**：`smtp` 段新增可选 `host`，适配器按 `smtp.host → platform` 回退解析，Gmail 可用规范的 `smtp.gmail.com:587/starttls`；TLS 证书仍按实际连接主机名校验。`receive: gmail-api`改为 **fail-closed 拒载**（该路线零实现，放行等于静默降级），`05-multi-account.md` §5.4 差距表同步清零。(#240)

### Fixed
- **IMAP IDLE 健壮性（#239，M8.1-WP6）**：整个 IDLE 窗口按 `idle_poll`（默认 29 分钟）的整体 deadline 控制并逐次收紧读超时，不再等 30 分钟读超时才结束；`DONE` 后等标签响应有独立的收尾期限，超时记 error、置连接不可用并由调用方断开重连，不在原连接重发 IDLE；整窗零响应（假活）判 `health = backoff` 后重连；新增兜底轮询，每 `poll_interval`（默认 5 分钟）
  用短连接比对 `UIDNEXT`，有新邮件才 drain，与 IDLE 的 drain 经互斥锁串行以免重复投递。新增 `idle_finish_timeout` / `poll_interval` / `enable_poll` 三个适配器参数，`05-multi-account.md` §5.4 差距表同步更新。(#239)

## [0.5.0] - 2026-12-10

### Documentation
- **M7 门禁真机写→撤销 round-trip 证据（#90）**：自建 CalDAV（Radicale 3.9.3）跑通写→读回 200→整批撤销→读回 404→重复撤销幂等，transport 与 writer 两级留证；`m7-gate.md` 的 v0.5.0 判定改为「门禁条件在证据层面已满足、发版动作待 Maintainer」，并登记 #647（结果词不在 store 白名单）与 #649（Windows 反斜杠 URL）。(#648)
- **#622 对话层斜杠命令集定稿并排入 M8.6**：Proposal #622 裁决 accepted-design 并挂 M8；新增 `docs/design/proposals/chat-slash-commands.md`（状态 accepted，七项裁决结论回写）、`docs/design/plan/wbs/m8-commandset.md`（M8.6 五包 5.5–8 pd 与 DAG）与期子卡 #651 / 工作包#653–#657。同步 development-plan 规模表、WBS 总览、m8-channels 子期节、B.1 DAG、B.2 周排期、
  B.3 门禁、覆盖矩阵 D.1.7 与 spec/14 路线图；M8 扩为 34 包 / 66.5–107.5 pd，#144 增加 #657 为发版前置。裁决口径：未知命令显式回执、审批白名单 fail-closed、`/steer`补单行回执、只保留 `/new`、别名首版不启用。(#658)
- **M7 期级门禁证据与 v0.5.0 判定（#90）**：`docs/design/review/m7-gate.md` 补齐期级门禁节——调度四条在 `64c2d99`重测（`crystal spec` 1609 例 / ameba 494 文件 / release 构建 8,170,496 B；三条失败为本机 Windows 基线，CI 三平台全绿）、五个子期包验收全部 `CLOSED`、fail-closed 规格级实测（撤销允许清单外拒绝、HTTP 鉴权 fail-closed 等）、M7.0–M7.2
  投影与撤销回放就绪 36 例。**判定 No-Go**，两处阻塞：①E.1#11（专职可写 Sebas 日历账户）未就绪，真机写→撤销round-trip 未执行；②M7 写路径产品面缺「实验/未验证」标注（#637）。按 B.3 第 6 条不把回放当实测，不发 v0.5.0。(#635)
- **修正 web 工具装配的文档口径（#633，#484 收尾）**：`docs/design/spec/04-architecture.md` §4.2.2 不再声称「装配尚无调用者」——实际已由 `GatewayWebFace#register_web_face` 每 turn 按 `@config.web` 注册，并受 `agent.tools.allow` 裁剪；「接线前置」也由只写`query` 改为 `query` 与 `url`（`web.fetch` 的完整 URL 含 path 与 query，同样不得进 `Executor` 的 `args=` 日志）。(#634)
- **CHANGELOG 压缩到 400 行内并合并重复的 0.3.0 段（#662）**：463 → 394 行（含本条）；只删条目之间与连续的空行（89 → 20），并把无日期的重复 `## [0.3.0]` 并入 `## [0.3.0] - 2026-12-01`（版本段头只留一处，`### Added` / `### Documentation` 分节与 167 条既有条目逐条不动，压缩前后非空行多重集比对零差异）；`verify docs CHANGELOG.md` 由「打回」转 `ok: true`，解除「动 CHANGELOG 即红」对 v0.5.0 发版 notes（#652）的阻塞。(#664)
- **M7 收口：v0.5.0 发版前置就绪，风险登记第 21 条 No-Go 解除（#652）**：`spec/15-risks.md` 第 21 条由「产品面须标『实验/未验证』、且不得据此发 v0.5.0」改为记录**已解除**——自建 CalDAV 真机写→撤销 round-trip 已补、产品面「实验/未验证」标注（#637）已落地、#647 / #649 裁决为发版前置并修复合入（PR #661 / #660）；`review/m7-gate.md` 头部判定与「v0.5.0 发版判定」节同步为「门禁条件已满足、准予发版、动作待 Maintainer」，两条缺陷改记为已裁决已修并保留取值级影响面，同时登记新发现的一处缺口：Release 正文由 `release.yml` 的 `generate_release_notes` 生成，不含「不做全字段/全对象双向同步」边界声明，须发版后手工补上。(#667)
### Added
- **网页工具的网关装配与可观测性（M7.6-WP4，[#484](https://github.com/ShiningRay/sebas/issues/484)）**：`web.search` / `web.fetch` 现在按配置接入每个 turn 的工具面。- **装配**：`GatewayDispatch#attenuated_registry` 每 turn 读当前配置快照，两个能力各自 `enabled` 为真才注册；
    不进 `Tools.default_registry`，注册后仍受 `agent.tools.allow` 白名单裁剪。热更新天然生效——`trigger_reload`后下一 turn 就用新配置，停用后下一 turn 直接不出现，无需重启。- **两个缓存跨 turn 复用**：新增 `Tools::Web::Face`，`web.cache` 配置不变就复用同一对（搜索 + 抓取）缓存实例，TTL/条目数/总字节变化才重建；否则每 turn 新建缓存会让「同一 URL / 查询命中缓存」永远不成立。
  - **日志**：`web.fetch` 补上契约 §13 字段（host / 状态 / 耗时 / 字节数 / 两个截断标志 / 是否缓存），`web.search` 沿用 provider / 状态 / 耗时 / 结果数；不记 URL path、query、正文与响应头。- **脱敏**：`Registry::SENSITIVE_KEYS` 增加 `query` 与 `url`，`Executor` 的 `args=` 行不再打印搜索词与完整 URL。
  - 文档：`review/m7-gate.md` 补 M7.6 五包验收与真机证据，`plan/wbs/m7-projection.md` 补落地记录。- spec：装配（默认关闭 / 启用 / 热更新）、注册顺序与缓存注入、缓存复用、日志与 `query`/`url` 脱敏共 14 例。- 未实测（已在 m7-gate 登记）：本地 SearXNG ≥5 条真实结果（可达实例当前 429）、网关级白名单 e2e（被既有缺陷
    [#630](https://github.com/ShiningRay/sebas/issues/630) 挡住）、客户端限流（`web.limits` 仍无消费者）。(#484)
- **`web.search` 与 SearchProvider 接口（M7.6-WP3，[#483](https://github.com/ShiningRay/sebas/issues/483)，契约[web-search-fetch.md](docs/design/proposals/web-search-fetch.md) §6.2/§8/§9.3/§12）**：新增`src/tools/web/search/provider.cr`（provider 抽象 + 规范化结果值对象 + 统一错误码）、
  `search/searxng.cr`（`GET {base_url}/search?format=json`，映射 title/url/content→snippet/engine）、`web_search_tool.cr` 与 `search_cache.cr`。- **输入**：`query` 1–512（去首尾空白）、`count` 1–10 默认 5、`language`、`time_range`（day/week/month/year）。不合法的参数一律 `invalid_argument`，消息不含搜索词。
  - **输出**：`[UNTRUSTED_WEB_SEARCH provider=...]` + JSON（provider/query/results/cached/truncated）+ 闭标记；缺字段留空不编造。`count` 在工具侧切片，`truncated` 只表示「provider 给的比要的多」。- **失败语义**：不可达 `provider_unavailable`、403/非法 JSON/缺 `results` `provider_configuration_error`、
    429 `rate_limited`（不自动重试）、超时 `timeout`、空结果正常返回空数组。provider 地址只来自运维配置，工具参数不能覆盖。- **缓存**：键 = provider 指纹（`base_url`/`categories`/`language`）+ 规范化查询参数；配置一变键即变，失败结果不入缓存；进程内、TTL + LRU 双重有界。- **可观测性**：只记 provider、状态、耗时、结果数、是否缓存，不记搜索词与 provider 地址。
  - 装配：`register_web_tools` 改为按能力独立注册，但 `src/tools/executor.cr` 不在本包 scope 内，接线仍待后续包（如实登记未上线）。- spec：`spec/tools/web/` 29 例（SearXNG 映射/空结果/403/429/超时/不可达/非法 JSON/非对象响应/请求拼装/指纹、工具参数与外壳、真实 provider+工具的切片与 truncated 组合探针、缓存键/TTL/淘汰/字节上限），
    fixture 见 `spec/fixtures/web/searxng_*.json`。(#483)
- **TUI 实时 LLM 指标栏（M7.5-WP4 #454）**：Agent Tab 正文区底部新增按会话隔离的指标栏，折叠显示 `ctx / ttft / tok/s / cache` 与状态后缀（进行中/失败/stale），`Ctrl-L` 展开模型、轮次、最近 5 次均值与快照对账状态。事件按 `request_id`丢弃迟到进度与旧终态，请求进行中不估算上下文 tokens，缺失值显示 `n/a`、断流 5 秒标 `stale`；切会话与游标断档时调用 `llm.metrics.snapshot` 对账，
  同一 `last_request_id` 去重。窄于 48 列只保留吞吐，指标栏按行让对话区收缩，不遮挡输入框。未包含真机截图验收（需真实 provider 凭据）。

### Added
- 技能沉淀审查与渐进式披露（M7.4-WP3 #446）：turn 结束后异步跑一次受限 review，捕获用户纠正、可复用流程、有效排障路径与旧技能缺口，产出 `create`/`patch` 候选；候选默认进入`skills.manage` 审批（600 秒超时、无人值守拒绝），批准后原子提交并写 `.ledger.jsonl`，用户在当前消息里明确要求「保存为技能」时直写。system prompt 改为只注入紧凑技能索引
  （名称 + 描述 + 角色/锁定标记 + `skills.view` 提示），正文与 references 按需读取；索引按摘要比对，仅在变化时追加一行变更通知，未变化时字节稳定以保住 prompt cache。开关读 `SEBAS_SKILLS_REVIEW` / `SEBAS_SKILLS_REVIEW_EVERY`，默认关闭。
- **初始化事务核心（M4x-Setup-WP1，[#557](https://github.com/ShiningRay/sebas/issues/557)，契约[interactive-setup.md](docs/design/proposals/interactive-setup.md) §2/§4/§5）**：新增 `src/platform/setup/`，把「配置写入」与「凭据事务」做成可被交互与非交互入口共用的服务层（终端问答属 M4x-Setup-WP2/WP3）。
  - **答案 schema 只放非秘密**：`Answers.parse` 拒绝未知字段与任何秘密形状的键（`api_key`/`token`/`secret` 等），秘密由 `Secret` 单独包装，`inspect`/`to_s` 恒脱敏；草稿与 `answers.json` 只序列化非秘密答案。- **YAML AST 结构合并**：整份文档读成 AST、按路径改子树，无关段（插件、其他 provider/agent、未知字段）原样保留；
    同名对象字段不同默认报冲突，只有显式 `adopt_existing` 才覆盖；重跑幂等（不重复 agent/binding/vault 条目）。- **提交事务**：筹备 → 私有暂存区 + 提交标记 → 从暂存 YAML 走 `Config::Loader.from_content` →同目录 temp + fsync + rename 发布 → 写 vault；任一阶段失败按 vault → 配置 → persona 逆序补偿，回滚不彻底时保留提交标记并报残留路径，不声称已清理。
  - **并发与崩溃**：`data_dir` 级排他锁（规范化路径——同一目录经 `..`/符号链接的不同写法也只允许一个 setup）；问答期间配置或 vault 被外部修改则提交前失败；崩溃残留由 `Setup::Recovery` 的「恢复上次状态／放弃草稿」处置。vault 已写入时拒绝假回滚：旧秘密只在进程内存里，`compare-and-restore` 仅在当前值仍是本次写入值时还原。
  - **vault 落盘原子化**：`EncryptedFileVault#persist` 从整份 `File.write` 改为同目录 temp + fsync + rename + 0600（原先写入期间崩溃会留下半截 JSON，让**所有**凭据一起解不开）。- spec：`spec/platform/setup/` 66 例 + `spec/platform/keys/vault_atomic_spec.cr` 4 例。关键用例做了反证：去掉外部修改守卫、去掉 compare 判据（含跨进程回读）、去掉 intent 记录、把意图态改成事后态、
    把基线改回猜测路径（含单改 Session 调用点）、去掉目录回收后，对应用例分别失败。(#557)
- **技能 usage 与 curator 治理**（M7.4-WP4，[#444](https://github.com/ShiningRay/sebas/issues/444)，契约 skill-sedimentation.md §8/§9）：新增 `src/agents/skills/usage.cr` 与 `src/agents/skills/curator.cr`，把「计数」与「判断」分成两层——usage 只维护 `<库根>/.usage.json` 的 `use_count`/`view_count`/`patch_count`/`last_activity_at` 事实，curator 才决定哪些该 stale/archive，理由是阈值会被反复调而执行手续（原子写、ledger）不该跟着抖。usage 写入走「临时文件 + rename」原子替换、同进程 `Mutex` 加跨进程 `.usage.lock` 串行化；拿不到锁只 WARN 跳过本次计数而不是阻塞 Agent 主流程——usage 是旁路证据。sidecar 损坏/不可解析时 **fail-open 为空表**（契约 §8 末段），因为把「读不出来」当成「从未使用」会导致一次 sidecar 损坏就批量归档正常技能。`stale_candidates` 的关键一条是**无 usage 条目不算候选**：缺证据 ≠ 未使用，可能是刚创建或 sidecar 坏了；`pin: true` 与 `lock: true` 的技能一律不进自动归档（pin 只拦自动归档、不阻止显式编辑，lock 拒绝一切 Agent 写）。`archive` 只移动到 `.archive/<name>/`，`restore` 先校验目标不存在（避免覆盖归档期间新建的同名技能）、再校验归档副本本身能被 loader 解析，否则拒绝把坏数据搬回活跃集；两者都写 `.ledger.jsonl`。工具面接线：`skills.view` 读到正文时记 `use`/`view`（失败调用不记，免得污染 stale 判定），`skills.manage` 只在 `patch` 落盘成功时记 `patch`（create 是新建、write_file 是附件，都不代表技能被修正）。LLM 合并/去重按契约默认关闭，`llm_merge_enabled?` 恒为 false 而不是留一个「预留开关」。新增 `spec/agents/skills_curator_spec.cr`（16 例：计数/并发不丢/损坏 fail-open/stale/pin/lock/archive-restore/不覆盖/ledger）。(#619)
- **web.fetch 抓取、正文提取与进程内缓存（M7.6-WP2 [#482](https://github.com/ShiningRay/sebas/issues/482)）**：新增`Tools::Web::Extractor`（`article` → `main` → `[role=main]` → `body` 候选根，剔除 `script`/`style`/`nav`/`footer`/`aside`/`form`与 `hidden`/`aria-hidden`/`display:none`/`visibility:hidden`，代码块保留原缩进；提取为空时给 `empty_extraction`，绝不回退原始 HTML）、
  `Tools::Web::FetchCache`（键 = 规范化 URL + extractor 版本，`max_chars` 不进键；TTL 15 分钟、条目数与总字节双重 LRU 有界；私网/放行目标与失败不入缓存）、`Tools::Web::Fetcher`（守卫之后逐跳 GET，重定向每跳重新解析校验，响应按`max_response_bytes` 截断并置 `source_truncated`，正文按 `max_chars` 切片并置 `truncated`，失败按契约 §12 出短码）与
  `Tools::Web::WebFetchTool`（`web.fetch`，只读副作用 + `Safe` 重放语义，输出包 `[UNTRUSTED_WEB_FETCH url=...]` 标记）。抓取用 `HTTP::Client::Response.from_io` 的**块形式**自行解析响应——`HTTP::Client#exec` 走连接池会接管 IO，`body_io` 恒为 nil；无块形式会先 `consume_body_io` 把正文读空。
  工具**尚未装配**：`register_web_tools` 未在 `src/tools/executor.cr` 调用，运行时行为不变（装配归后续包）。回归：`spec/tools/web/extractor_spec.cr` 10 例、`cache_spec.cr` 9 例、`fetcher_spec.cr` 14 例、`web_fetch_tool_spec.cr` 5 例，fixture 见 `spec/fixtures/web/`。
- **会话压缩器从占位换成 LLM 摘要（M7.9-WP1 [#424](https://github.com/ShiningRay/sebas/issues/424)）**：新增`Sessions::Compaction::LLMCompactor`，按会话键第二段取 agent，经 `Providers::Pool#for_agent` 拿该 agent 绑定 Provider生成结构化摘要（关键事实 / 决策 / 待办 / 未决问题，空段写「无」）；`PROMPT_VERSION = 1`、`DEFAULT_INPUT_LIMIT = 48_000`、
  `DEFAULT_SUMMARY_TOKENS = 600`、`MAX_SUMMARY_CHARS = 8_000`。- **失败不阻断归档**：provider 返回错误、空摘要均抛 `CompactionError`，由 `CompactionRunner` 跳过 `session.compact.after`且不写 `role=compaction` 转写，归档照常完成。- **超长输入保尾部**：转写总量超 `@input_limit` 时从最新一条往前累加、丢弃最老部分，并 `Log.info` 记录截断位置。
  - **token 计数与既有一致**：CJK 按 1 token、其余按 `(chars + 3) // 4`，与 `IdleSealer.estimate_tokens` 同口径。- **装配**：`Gateway#wire_compaction` 注入 `LLMCompactor`（lambda 内按 agent 取 `Pool#for_agent`），`CompactionTailCompactor` 退为离线 / 确定性桩，不再是生产路径。
  - spec：`spec/sessions/compaction/llm_compactor_spec.cr` 10 例（摘要生成、agent 路由、失败上抛、空摘要、空转写不调 provider、超长保尾部、剥代码围栏、token 口径、归档失败不写转写、归档成功写入）。
- **auto-release minor 路径幂等化**（[#569](https://github.com/ShiningRay/sebas/issues/569)）：v0.4.0 的minor 发版连着失败两次——run 47554298951 因仓库未开「Allow GitHub Actions to create and approve pull requests」使 `gh pr create` 失败，而 `2>/dev/null` 把原因吞掉、回退的 `gh pr view` 报「no pull
  requests found for branch」把排查带偏；run 47554473486 在手工建好 PR 后重跑，脚本于 main 重新commit bump 并强推同名分支，被 non-fast-forward 拒绝。把「提交 → 建 PR → 自动合并 → 打 tag」搬进`scripts/minor-release.sh`：① 建 PR 前先读 `actions/permissions/workflow` 的`can_approve_pull_request_reviews`，未开启时 fail-closed 并给出 Settings → Actions 入口；② 发版 PR
  已存在（OPEN 续轮询 / MERGED 直接取合并提交）时不重复提交推送，远端分支内容一致则复用、不一致则报错；③ `gh pr create` 的 stderr 原样打出并按关键词转为权限提示；④ tag 已存在时整段跳过，不再重复 dispatch`release.yml`（新增 `minor` step output `skip_dispatch`）。workflow 侧按 `steps.bump.outputs.track`拆成 patch / minor 两个互斥步骤，patch 轨的 `[skip ci]` 直推语义不变。新增
  `tools/tests/workflows/test_auto_release_minor_idempotency.rb`（15 例：workflow 契约 5 项 + 用真 git与本地裸仓复现五种现场），`docs/design/process/development-workflow.md` §6 补三条硬约束。(#569)
- **企微 / 飞书渠道生产装配**（M4x-Setup-前置B，[#561](https://github.com/ShiningRay/sebas/issues/561)，契约[05-multi-account.md](docs/design/spec/05-multi-account.md) §5.8）：此前 wecom / lark 账号能通过 `Loader`校验却从不进 `ChannelRegistry`——`Gateway#spawn_adapters` 只装配 email / telegram / tui，回调面
  `/cb/<channel>/<account>` 永远 404，「配置校验通过」与「账号实际绑定」不等价。新增`src/platform/cli/gateway_messengers.cr`（`GatewayMessengers` module，与 `gateway_telegram.cr` 同范式）装配两条回调通道：wecom `mode: app-callback` → `WecomCallbackAdapter`，lark `receive: webhook` →
  `LarkCallbackAdapter`，注册进渠道注册表并同时登记 supervisor（同凭据已 park 时只记日志）。**尚无适配器的形态显式拒绝而非静默跳过**：wecom `aibot-longconn` 与 lark `ws-longconn` 不绑定，记入`Gateway#unsupported_channel_forms`（形如 `wecom/<account>:aibot-longconn`）并打可操作错误日志。热更新按「旧−新摘除、新−旧或凭据变更重建」对齐，形态切换后账号自动在拒绝列表与绑定之间迁移。
  新增 `spec/platform/cli/messenger_wiring_spec.cr`（8 例：两形态绑定、两形态拒绝、混合批次逐账号隔离、热更新换形态/换凭据/删账号）。**未覆盖**：长连接的连接管理与重连属后续包；`Supervisor#remove_account`按 `account_id` 不分渠道是既有缺陷，本卡未修。(#561)
- **技能库根与 `PathContext.home` 同源（#607，bug）**：`cli#run_gateway` 在 `Gateway.new` 之后调 `use_default_skills_root(ctx.home)`，技能根改用启动期 `PathContext` 结论；此前根由 `Gateway` 构造期读进程 `ENV` 得出，而 `cli.cr` 在 `PathContext.resolve` 之后才 `Env.load_path` 注入 `.env`——用户只在 `.env` 里写 `SEBAS_HOME` 时配置/数据目录与技能库分裂成两个应用根。`HomeResolver` 与 `PathContext` 语义不变。新增 `spec/platform/cli/skills_root_home_spec.cr` 回归用例（复现 CLI 启动时序：`PathContext.resolve` → `Env.load_path` → `Gateway.new` → 覆盖，断言只注入 `.env` 的技能不进 system prompt、`ctx.home` 的技能进）。(#607)
- **TUI M7.3：New Agent 向导与三 Tab 端到端验收（#434）**：`Ctrl-N` 打开两步向导（`templates.list`选模板 → 填 `agent_id` 与可选字段），ID/tag 本地校验后用 `agents.create` 落盘，成功后自动选中并切到 Agent Tab（先刷新 `agents.list` 再选中，避免新 id 不在列表里）；Today/Commitments 两 Tab 的六段视图、过滤、详情与 `Ctrl-R` 刷新补真 gateway e2e，`m7-gate.md` 增 M7.3 验收表。
- **TUI Commitments Tab：持久意图列表、过滤与详情**（M7.3-WP5，[#433](https://github.com/ShiningRay/sebas/issues/433)，契约 [tui-agent-view.md](docs/design/proposals/tui-agent-view.md) §3.6）：Commitments Tab 此前是占位页，承诺在 TUI 里不可见。现在主区按严重度排序渲染承诺列表——`overdue > at_risk > ready > active > needs_clarification > waiting_condition > dormant`，同级按 `due_at`/`next_wake_at` 升序、再按 id 稳定；每行「状态徽标 + outcome + 本地化 due/next_check」，`waiting_condition` 与 `needs_clarification` 在徽标位取 `waiting`/`clarify` 缩写，overdue/at_risk 用警示色、dormant/waiting 用弱化色。`/` 打开过滤栏，`←→` 预览、`Enter` 应用、`Esc` 取消，`waiting` 匹配后端 `waiting_condition`；表头同时给命中数与总量（`Commitments · active（1/3）`）。`Enter` 打开详情：`commitments.get` + `checkpoints.list` + `deliveries.list` 一次抓齐，显示 outcome/source/owner/计划版本/暂停位、跟进依据与完成条件、最近 3 条 Checkpoint 与 Delivery 结果；`row_json` 未暴露 commitment↔session 链接，故「关联 Session」恒显示「未关联」（E 项，归后续包），WorkSession 取 `today.view.work_sessions`（M7 首版为空，显示「无」）。数据 30 秒节流轮询、`Ctrl-R` 强制刷新，失败保留上一次数据并把服务端原话写状态行。新增 `src/admin/tui/commitments_data.cr`（解析/排序/过滤映射/时间与徽标渲染）、`src/admin/tui/widget/commitments_view.cr`（列表与详情两屏、居中窗口、空态三态），键位与 `ConsoleState` 状态机沿用 #430/#432 的口径。新增 `spec/admin/tui/commitments_tab_spec.cr`（9 例）与 `spec/admin/tui/commitments_flow_spec.cr`（1 例端到端：真实 gateway 造 ready+dormant → `Ctrl-T` 两次进 Commitments → 过滤栏预览 → Enter 详情 → Esc 回列表）。(#613)
- **TUI Today Tab：六段视图与日终四操作**（M7.3-WP4，[#432](https://github.com/ShiningRay/sebas/issues/432)，契约 [tui-agent-view.md](docs/design/proposals/tui-agent-view.md) §3.5）：Today Tab 此前是占位页，紧急性在 TUI 里不可见。现在主区按契约固定顺序画六段——当前事项 / 下一固定承诺 / 今日任务 / Projection / 容量与风险 / Inbox（`src/admin/tui/widget/today_view.cr`），数据源只有 `today.view` 一份回执，容量口径沿用后端缺省、界面不另算；「当前事项」为空显示「无进行中事项」，「Inbox」为空整段隐藏，风险段直接画 `today.view.risks` 原文（含 #77 冻结口径的提醒通道标注），首行之外的逾期/风险/容量缺口用警示色。`src/admin/tui/today_data.cr` 解析六段并给出固定选区顺序（当前→下一固定→今日任务→Inbox），选中项带 `▸`，overdue 条目照常列出。轮询 30 秒一次（`TODAY_REFRESH_INTERVAL`），`Ctrl-R` 立即刷新，顶部显示「最后更新于 N 秒前」；刷新失败保留上一次数据并把服务端原话写状态行，不假装是新数据。`Ctrl-D` 打开日终四操作模态（`src/admin/tui/dayend_form.cr` + `widget/dayend_dialog.cr`）：`C/R/N/T` 选操作、`↑↓`/`Tab` 换字段、`Enter` 提交、`Esc` 取消，字符键只进当前字段。改期必须由用户输入 RFC3339 时间（缺值/格式错在客户端拒绝），原样传 `today.dayend`；overdue 承诺（#72 T25）在界面禁用 `[R]` 并在表单上写明原因。`due_wall` 字段不在 `today.view` 行集里（落地注 E 项，回写需改 `src/admin/`，超出本卡 scope），界面无法预判，提交后由 store 层 fail-closed 拒绝（409），服务端原话显示在表单错误行——不吞错、不把「没成功」显示成成功。键位层补 `CtrlD`/`CtrlR`（枚举、解码与 `KeyMap` 三处）。新增 `spec/admin/tui/today_tab_spec.cr`（10 例：解析/选区/六段顺序与空态/overdue 禁改期/参数形状/对话框渲染）与 `spec/admin/tui/today_dayend_flow_spec.cr`（1 例端到端：真实 gateway 造今日到期承诺 → `Ctrl-T` 进 Today → `Ctrl-D` 退 Inbox → 回执与刷新后条目移出今日任务、进 Inbox）。(#612)
- **TUI Agent Tab：元数据面板与就地编辑**（M7.3-WP3，[#431](https://github.com/ShiningRay/sebas/issues/431)，契约 [tui-agent-view.md](docs/design/proposals/tui-agent-view.md) §3.3/§3.4）：Agent Tab 主区此前只有对话流，Agent 的配置在 TUI 里不可见也不可改。现在主区上段是元数据面板（`src/admin/tui/widget/agent_detail.cr`）：标题行 `display_name · category`、分隔线、`persona` / `model` / `tags` / `skills` 四行，其下是该 Agent 的 Session 列表——`Sessions (n)` 分组沿用 #413 的 Active / Fork / Archived 三分区与 `Ctrl-A` 折叠，**只列当前选中 Agent 的会话**（`sessions.list` 的 `agent_id` 过滤，#429 已落地），会话行与列表共享同一份布局口径（`DetailSlot`），点击行号即切换会话并加载历史。`persona_file` 与 `skills` 不在 `agents.list` 回执里，面板恒显示「未暴露」而不是留白；扩展回执属后续卡，本卡不碰 IPC 层。`Ctrl-E` 在 Agent Tab 改派为编辑入口（其余 Tab 保留「事件尾栏开关」旧语义，键位统一留待后续卡）：新增 `src/admin/tui/agent_editor.cr` 持有四字段草稿与焦点，`↑↓` 换字段、字符键改值、`Enter` 提交、`Esc` 取消；`patch` 只带与初值不同的字段（tags 按拆分后的集合比较，只多打一个逗号不算改动；`persona_file` 留空即不改），无改动时提示「没有改动，已退出编辑」且**不发请求**；保存走 #429 的 `agents.update`，成功后按草稿重建左栏条目并刷新，失败把错误回显在元数据区下方、草稿保留供重试。新增 `spec/admin/tui/agent_tab_spec.cr`（12 例：补丁构造、焦点、进出编辑、过滤、渲染、折叠）与 `spec/admin/tui/agent_edit_flow_spec.cr`（2 例端到端：真实 gateway 上 `Ctrl-E` 改 `display_name` 并落配置文件、`Esc` 取消不改文件）。(#611)
- **TUI Agent 左栏与三 Tab 骨架**（M7.3-WP2，[#430](https://github.com/ShiningRay/sebas/issues/430)，契约 [tui-agent-view.md](docs/design/proposals/tui-agent-view.md) §3.1/§3.2）：左栏从「Session 平铺」改为「Agent 列表」——新增 `src/admin/tui/agent_roster.cr` 作为状态聚合与排序的唯一定义处，四档 `active > idle > dormant > empty`（5 分钟窗口闭区间，时间戳解析失败按不活跃处理，`empty` 只是派生显示），排序为状态优先级 → 最近活跃倒序 → `agent_id` 字典序；左栏只列 `agents.list` 已知 Agent，会话里出现的不在配置中的 agent 不进列表。新增 `src/admin/tui/widget/agent_list.cr`（标题、`▸` 选中标、状态徽标、首个 tag、底部 `+ New Agent (Ctrl-N)`），`slots` 是渲染与鼠标命中的同一份布局口径；`agents.list` 尚未返回时左栏退回 Session 列表而不是画空。新增 `ConsoleTab`（Agent / Today / Commitments）与 `Ctrl-T` 循环，帧首固定两行（标题 + Tab 栏，`Layout::HEADER_HEIGHT`），Tab 切换只动顶层状态、草稿与选中不丢；键位层补 `CtrlT`/`CtrlN`（枚举、解码与 `KeyMap` 三处）。Today / Commitments 主区暂为占位（归 #432 / #433），`Ctrl-E` 仍按原语义展开事件尾栏、元数据编辑随 #611 改派。新增 `spec/admin/tui/agent_roster_spec.cr`（15 例）。(#610)
- **技能工具面、安全与审批**（M7.4-WP2，[#445](https://github.com/ShiningRay/sebas/issues/445)，契约 skill-sedimentation.md §5/§9）：新增三个工具——`skills.list`（只给名称/描述/角色/路径/锁定状态的紧凑索引，不返回正文）、`skills.view`（按名称取 `SKILL.md` 正文，或按 `file` 读该技能 `references/` 下的指定文件）、`skills.manage`（`create` / `patch` / `write_file` / `remove_file` / `archive`，批量原子提交）。写面声明 `SideEffect::Irreversible`，经 `Tools::Executor` 的 L3 审批门执行（未批不执行），`tools.allow` 白名单照常裁剪——技能工具不是绕过审批或衰减的后门。写侧逻辑收敛在 `src/agents/skills/manage.cr`（不判权限、只做受控改动，便于用敌意输入直接测）：名称走与 loader 同一判据；技能目录与 `references/` 文件解析后必须仍在库根内；单文件沿用 64 KiB，`references/` 放宽到 256 KiB；明显凭据/私钥模式（PEM 头、AKIA、`ghp_`/`sk-`/`xox`）写入即拒，因为技能正文会进 system prompt。原子性分两层：批内预检把可预见的冲突提前到「一条都没落盘」，落盘阶段失败则按逆序回滚并在错误里显式列出回滚不掉的残留，不谎称干净；落盘后立刻回读解析，拼错的 YAML 当场回滚。新增 frontmatter `lock: true`：锁定的技能对 `patch`/`write_file`/`remove_file`/`archive` 全部拒绝（§9「lock 对所有 Agent 写路径生效」）。`archive` 只移动到 `.archive/<name>/` 不删除，目标已存在即拒。每次提交（含被拒与回滚）追加一条 `.ledger.jsonl`，记录操作者（会话加账号，不落个人信息）、动作、目标与前后摘要；审计写失败只 WARN，不回滚业务写入。独立核验整改：Windows 上 `File.realpath` 不解析 junction（`mklink /J` 无特权即可建），叠加「父目录不存在即跳过链接校验」会真的写到库外——改为「最深已存在祖先 realpath + 尾部回填」，并在 Windows 用 `GetFileAttributesW` 的 reparse-point 属性位对每个已存在组件做 fail-closed 拒绝（`src/agents/skills/win_reparse.cr`）；`patch` 不再丢弃未识别的 frontmatter 键（`pin`/自定义元数据）；尾随点技能名显式拒绝（Windows 会剥掉它，产生 loader 永久拒绝的坏条目）；`archive` 目标也过库根校验；批内「先 create 再 patch/write_file 同一条」改为允许。新增 `spec/agents/skills_manage_spec.cr`（16 例）、`spec/agents/skills_manage_regression_spec.cr`（12 例）与 `spec/tools/skills_tools_spec.cr`（9 例）。首版不执行 `scripts/`、不支持远端下载或安装。独立核验整改（第二轮）：凭据粗筛此前只覆盖正文，description 与r`ole` ole 会进 system prompt 与 skills.list 输出却漏扫——实测把密钥形态字符串写进 description 会被接受，现一处不落；所有写入改为「临时文件 + rename」，因为硬链接（mklink /H）不是 reparse point、属性位看不出来、Crystal 也不暴露链接数，直接 File.write 会顺着链接改写库外原文件（实测确认），而 rename 只替换目录项、库外内容不动；skills.manage 的装配点从 gateway_dispatch.cr 移到 gateway_skills.cr，让 dispatch 回到 main 的 398 行 / 425 视觉行基线。(#608)
- **TUI 零配置默认化**（M7.3-WP0，[#571](https://github.com/ShiningRay/sebas/issues/571)，契约 [tui-conversational-console.md](docs/design/proposals/tui-conversational-console.md) §2）：此前 `channels.tui` 未显式配置时 gateway 不装配 TUI 渠道、`sebas tui` 又要求 `channel: tui` binding，最小配置（只有 `providers` + `agents`）打开 TUI 只能看到 `no tui binding`。现在 gateway 无条件装配 TUI 渠道（本地渠道、无网络无凭据，显式 `channels.tui` 仍合法且行为不变），缺省 agent 的解析收敛到 `src/platform/cli/tui_bindings.cr` 单点：显式 binding > 名为 `main` 的 agent > 唯一 agent；多 agent 且无 `main` 时报错列出候选与 `sebas tui --agent <id>` 用法，不静默挑一个；`--agent <id>` 只打开该 agent 的会话。`sebas tui` 启动时调 `agents.list` 为每个 agent 预登记 `agent:<id>:local:tui:<peer>`，单条预登记失败只降级该条并在状态行说明，不阻断界面。`tui.input` / `sessions.ensure` 的校验随之放宽为「agent 属于当前配置，且存在显式 binding 时须与之一致」，热换仍按原 `fail-closed` 文案拒绝旧会话输入。新增 `spec/platform/cli/tui_bindings_spec.cr`（7 例）与零配置用例 5 例。(#609)
- **批次撤销与审计管理面**（M7.1-WP2，[#89](https://github.com/ShiningRay/sebas/issues/89)，契约 [calendar-adapter-contract.md](docs/design/proposals/calendar-adapter-contract.md) §9.10）：投影批次现在可整批撤销并可查询——新增 `src/orchestration/calendar/projection_revoke.cr` 的 `ProjectionRevoker`，只撤批次内已确认写入（`created`/`updated`/`adopted`）的成员，未写入记 `skipped`，远端已不存在记 `already_absent` 视为已撤销；撤销携带写入时回填的 `etag` 做版本比对，远端已被改动时标 `conflicted` 并保留 `pending`，**不覆盖用户手工修改**。批次先落 `revoking` 与 `actor`/`revoked_at` 审计再发远端，终态只由成员结果决定：任一成员失败或冲突即批次 `revoke_failed`，否则 `revoked`；超时/崩溃标 `revoke_failed` 不谎称已撤。schema v16 为 `projection_members` 增加 `sync_state`、为 `projection_batches` 增加 `revoked_by`/`revoked_at`，审计只追加不改写 `result`。管理面新增 `projections.list`（按批次/状态/时间窗过滤，返回成员计数，直接支撑「4 成功 1 失败」展示）与 `projections.revoke`（写命令需认证），IPC 与 HTTP 双入口同源于 `src/admin/projection_admin.cr`；撤销器未装配、投影停用或目标不在允许清单时 fail-closed 返回 503/403，零远端调用。`src/platform/cli/gateway_admin_faces.cr` 收拢 commitment 与 projection 的管理面装配，`gateway.cr` 降到 395 行。新增 `spec/orchestration/calendar/projection_revoke_spec.cr`（8 例）与 `spec/admin/projection_admin_spec.cr`（5 例）。**未落地**：真实 provider 的 `revoke` 传输尚无实现，线上 `projections.revoke` 恒 503；真机写→撤销 round-trip 仍按 E.1#11 未验证(#606)
- **技能库模型与生产接线**（M7.4-WP1，[#447](https://github.com/ShiningRay/sebas/issues/447)，契约 skill-sedimentation.md §4/§10）：`src/agents/skills/skills.cr` 从「能发现目录」升级为带校验的技能库——名称规则（小写字母数字开头、允许 `.` `_` `-`、≤64 字符）与目录名/`name` 一致性校验、frontmatter 必须是合法 YAML mapping（旧实现把坏 YAML 静默降级成「没有 frontmatter」，两类错误混成同一条含糊提示）、`description` 与正文强制非空、单文件 64 KiB 上限；坏文件继续转 `SkillError` 值不崩进程，且逐条隔离（坏一条不影响同目录其他技能）。新增 `src/agents/skills/library.cr` 把「发现→过滤→渲染」收敛成一个组件，根目录固定 `<SEBAS_HOME>/skills/`（与应用根同一 `HomeResolver` 解析，**不**跟 `data_dir` 走——技能是用户手写内容而非运行时数据；解析失败**关闭技能库**（空库 + WARN），不退回第二处目录——空库可解释，第二事实源不可解释）。`AgentConfig.skills` 现在真正参与渲染：`nil` = 全集，非空 = 只注入指定名称，`[]` = 一个都不要；`Gateway#agent_turn` 的技能正文与工具协议同处首条 system 消息（技能在前），`handle_fork_command` 按 fork 的 `role` 只注入通用技能与匹配角色卡（契约 §4.3）。allowlist 里写了库里没有的名字会 WARN，不再静默变成「这个 agent 没有技能」。新增 `spec/agents/skills_library_spec.cr`（15 例：名称/坏 frontmatter/缺字段/空正文/超限/目录名不符/隔离/allowlist/role/顺序稳定）与 `spec/platform/cli/skills_wiring_spec.cr`（4 例：从 provider 侧断言 agent turn 与 fork 的 system prompt 实参），生产接线与被测调用点同源，不只测 loader。(#599)
- **`.env` 加载与热更新 + 未展开占位符守卫**（[#223](https://github.com/ShiningRay/sebas/issues/223) 启动与热更新部分）：此前 sebas 从不读 `.env`，只从进程 ENV 展开 `${VAR}`；把密钥写进 `.env` 后直接启动会留下字面量占位符，被当密钥发给 provider（401）并经 vault 迁移永久存成密文。现在 `gateway` 与 `plugin` 子命令启动时读取 `<home>/.env`（`--env-file PATH` 覆盖、`--no-env-file` 关闭、`SEBAS_ENV_FILE` 亦可；未显式指定且 `<home>/.env` 不存在时回退配置文件同目录的 `.env`），优先级**真实进程 ENV > `.env`**；解析器支持 `export` 前缀、单/双引号、CRLF/BOM，坏行带行号拒启，POSIX 下权限宽于 `600` 告警。`ReloadManager` watch 目标扩为 `config.yaml` + `.env`：重载先解析候选层并用它校验配置（不提前写进程 ENV），全过才换 overlay 与 `CURRENT`；overlay 只撤销自己注入的键，shell 同名变量永不覆盖/删除，失败整体保旧。配置中查不到值的 `${VAR}` 由 loader **fail-closed** 并点名变量（错误不回显值）；装配层拒绝把占位符迁入 vault，启动时清除历史 vault 里的占位符条目。守卫只看 YAML 解析后的值——注释里提到的 `${ENV}` 不再误拦启动。新增 `spec/platform/config/env_spec.cr` 与 loader/reload/gateway_secrets 回归。 (#575)
- **TUI 渲染底座重构**（M7.8，[#579](https://github.com/ShiningRay/sebas/issues/579) 六包 #580–#585，契约 [tui-conversational-console.md](docs/design/proposals/tui-conversational-console.md)）：以 termisu 0.7.0（MIT、零传递依赖）替换自写终端层，删 `keys.cr` / `terminal.cr` / `terminal_windows.cr`，新增 `src/admin/tui/backdrop/`（18 个 `Termisu::Renderer` 方法的适配 + 自写 IO 型无头 Renderer + 语义键位解码）与 `widget/`（layout / session_list / transcript / input_box / status_bar / tab_bar / approval_card / chrome / markdown / highlight / box / text），`render.cr` 退化为门面。宽度改为逐字素 `Termisu::UnicodeWidth.grapheme_width`（整串传入会饱和成 2 列，须用 `display_width`）；无 `TERM`、`TERM=dumb` 与 winsize `{0,0}` 三种环境一律降级到无头后端并钳到最小 40×8，不再抛 `Termisu::Error`、不再产生 0 宽渲染；`stty` 调用清零，resize 走 `Event::Resize` 当帧重排。widget 层拆分后配色改为语义色（border/selected/readonly/approval/error/muted/accent），非 TTY 与 `TERM=dumb` 下自动关闭、输出零 SGR；左栏改为自适应 18–36 列，三 Tab + 指标栏 + 进程分区同屏的最小可用宽度为 48 列。新增 transcript markdown 渲染（段落/标题/列表/围栏代码块，表格/任务列表/HTML/引用按字面）与规则法高亮（关键字/字符串/注释/数字，未覆盖语法按字面），`console_state.cr` 与 IPC 契约零改动。输入层补齐括号粘贴（多行整体入框、不逐行触发 Enter）、SGR 鼠标（左栏点选、滚轮翻页、审批卡 `y`/`n`/`Esc` 可点）与 Ctrl/Alt/Shift 修饰键，移除 `first_final_index` 的 CSI 终字节推断。ambiguous width 沿用 termisu 固定的 1 列，CJK ambiguous-wide 终端下框线可能错位，属已知限制。证据见 [m7-gate.md](docs/design/review/m7-gate.md)。 (#585)

## [0.4.0] - 2026-12-05

- **产品面暴露 provider 验证状态**（M6.4 门禁口径，[#92](https://github.com/ShiningRay/sebas/issues/92) 收尾项）：新增 `src/orchestration/calendar/verification.cr` 作为三值状态的单一事实源——`verified_l4` / `l4_partial` / `experimental_unverified`，三个适配器的 `verification_status` 一律从这里取（CalDAV 此前没有该方法，现补上并标「实验/未验证」；Google 记「部分验证」——L4 已成立但全天跨时区 LA 侧待重测；Graph 记「已验证」）。管理面 `external.failures.list` 与 `today.view` 的响应新增 `provider_verification` 字段（provider / status / label），让「哪家能用、哪家还只是回放」在产品面可读，避免把 L2/L3 证据读成「已与真实服务互通」。回归：适配器 spec 断言各自状态、`privacy_failure_spec` 断言管理面出口与 `Verification.for_provider` 的三值映射。(#565)
- **合并队列不再依赖 classic branch protection**（[#508](https://github.com/ShiningRay/sebas/issues/508)）：本仓库 `GET /branches/main/protection/required_status_checks` 恒 404（无 classic protection，rulesets 为空），旧实现把「未配置」当命令失败，`queue --apply` 的 merge 步每次都崩、只能人工 `gh pr merge`（#494 / #504 / #506 连续三次）。现在 gateway 只把 `gh` 的 `Not Found (HTTP 404)` 识别为「未配置」并降级为仓库固定五项必检（`spec / ubuntu-latest`、`spec / macos-latest`、`spec / windows-latest`、`ameba`、`verify`，即 AGENTS.md 质量门禁；push 侧 macos 落名由 `MainChecks` 别名对齐），其余错误（401、网络）仍 fail-closed；读到保护配置时行为不变（含 App 绑定）。降级不等于放宽：五项里失败照旧停队、缺项照旧等待/超时，返回体带 `protection_missing` 便于观测。新增 5 例回归覆盖降级、降级下失败/缺项不放行、非 404 照抛与已配置清单优先。(#562)
- **CI 钉 Crystal 1.22.3**（#367 处置）：`./.github/actions/setup` 的默认版本与 e2e 静态检查直连 install-crystal 的版本从 `latest` 改为固定 `1.22.3`。上游 `crystal-lang/crystal#16547`（Windows IOCP CompletionKey 生命周期失配，1.22.3 仍复现）期间，CI 失败不再混入工具链漂移因素；升级须单独 PR 并重跑三平台。(#556)
- **日历集合凭据失效不再永久停用**（[#524](https://github.com/ShiningRay/sebas/issues/524)）：`AuthRevokedError`（OAuth token 到期 / 401 / 403）此前复用运维停用位 `enabled=0`，一次凭据失效就把集合永久钉死——后续同步一次适配器调用都不发，换有效 token 也回不来，只能删 `<provider>-mirror.db`。迁移 v13 给 `external_collections` 追加 `auth_blocked` / `auth_failed_count` / `last_auth_error` / `next_auth_probe_at`，把「可自愈的凭据失效」与「不可逆的运维停用」分成两条通道：凭据失效只置 auth 状态（`enabled` 保持 1），同步按 60s 起、1800s 封顶的指数退避重试，退避到期后自动再探测，成功即清零并把该集合下仅因凭据失效 revoked 的关联退回 `stale`，无需人工恢复；运维停用仍是原来的不可逆语义。新增 `PrivacyView.restore_connector!` 与 `external.collections.restore`（IPC 写命令 + `POST /api/v1/external.collections.restore`，审计账本记 `connector.restored`），恢复时游标保留、走增量。失败汇总的 `revoked` 条目区分「凭据失效（连续 N 次 / 最近错误码 / 下次自动探测时刻）」与「运维停用」两类可读原因。(#555)
- **插件终态可诊断**（[#546](https://github.com/ShiningRay/sebas/issues/546)）：`CallOutcome` 在 `ok=false` 时不再只有一个布尔值——`plugin_crash` / `plugin_no_result` 补宿主侧 WARN（带退出码与 stderr 前几行，退出码经 `Runner.describe_exit_code` 渲染，`nil`（未取到退出码）与 `0`（干净退出）不再都变成空串而无法区分），hook 派发断言的失败消息带上终态码、消息与 `spawn_ms`/`startup_ms` 耗时分解；新增四终态回归 spec（`spec/plugins/runner_terminal_spec.cr`，非超时用例预算取 3s 对齐 `runner_wp5_spec.cr` 的 Windows 冷启动口径，超时用例单独传 200ms），钉住「超时 / 崩溃 / 无 result / 正常」四类终态互不混淆。(#552)
- **闲置封口后台作业与 per-agent 压缩配置**（M4x-TopicSeg-WP2，[#540](https://github.com/ShiningRay/sebas/issues/540)，契约 topic-segment-compaction.md §7/§2.2/§10）：新增 `agents.<id>.compaction.{idle.{enabled,idle_after,min_tokens},prefix_segments}` 与 `gateway.compaction`（逐字段继承：内置默认 → gateway → agent；`idle_after` 支持 30m/2h/90s，默认 30m、min_tokens 2000、prefix_segments 3），loader 校验非法值、热更新生效。新增 `src/sessions/compaction/idle_sealer.cr`：独立 supervisor 子树周期扫描（30s，不挂 scheduler），open 段闲置超阈值且段原文 token 估计（CJK 按 1、其余 4 字符≈1，启发式）≥ min_tokens 时按 `last_transcript_id` 锚点原子封口；fork_child / archived 跳过，失败段保持 open 不阻塞。压缩器为**占位**（`CompactionTailCompactor`，非 LLM，不得当真压缩验收；真实摘要待 #424）。turn 前缀的 N（`prefix_segments`）随之接入配置。(#554)
- **话题段取回工具 session.topics / session.topic_read**（M4x-TopicSeg-WP4，[#542](https://github.com/ShiningRay/sebas/issues/542)，契约 topic-segment-compaction.md §6）：新增 `src/tools/topic_tools.cr` 两个只读工具——`session.topics` 列出本会话 sealed 段（seq / 标题 / 时间范围 / 摘要 / 未决标注，seq 倒序，limit 默认 20，含超出前缀 N 的更老段），`session.topic_read` 按 seq 取段原文（sealed 段取 `[first, last]` 范围、open 段取段首之后全部，id 升序；`max_entries` 截断分页 + `after_id` 游标）。越权口径同 `session.read`（session_key 与上下文不符即拒绝）；无段会话返回空而非报错。(#553)
- **turn 前缀组装：最近 N 段摘要 + open 段原文**（M4x-TopicSeg-WP3，[#541](https://github.com/ShiningRay/sebas/issues/541)，契约 topic-segment-compaction.md §5/§7.2）：新增 `src/platform/cli/topic_prefix.cr`，`Gateway#agent_turn` 的 history 重建由「尾部 N 条原文」改为「最近 N 段摘要列表（一条 system 消息：段标识 + 主题 + 摘要 + 未决项标注）+ 当前 open 段原文（截尾 `memory.window`）」；无 sealed 段或 `fork_child` 会话退回现状（全部原文截尾，行为不变）。N 取契约默认 3，per-agent 配置面 `agents.<id>.compaction.prefix_segments` 随 WP2 #540 接线；摘要拼接由宿主完成不经插件；§5.1 的 `session.topic_read` 提示句待 WP4 #542 工具落地后注入。摘要文本来自段行（WP1），本包只读取与组装、不生成摘要。(#551)
- **调度 scope 预算不再被整目录声明饿死**（[#509](https://github.com/ShiningRay/sebas/issues/509)）：租约声明整目录 `docs/` 时不再与候选卡的文档子目录判冲突（`docs/guide/` 这类更窄的声明之间仍按前缀判冲突，代码目录一律不适用）；在途声明 `spec/`/`src/` 时判定不变，但排除原因会写明「建议收窄到子目录后重试」。候选缺 `Automation.scope` 时不再并入笼统的 `blocked`——`next` 会从卡片正文的路径片段里给出「建议补 scope」的具体清单，`blocked` 的 `reason` 也区分「都缺 scope」与「与在途重叠」。没有新增输出字段，建议写在 `reason` 文本里。(#550)
- **话题段存储与 dormant 可逆**（M4x-TopicSeg-WP1，[#539](https://github.com/ShiningRay/sebas/issues/539)，契约 topic-segment-compaction.md §2–§4/§10）：迁移 v12 新增 `session_topic_segments`——段是 transcripts 上的逻辑分区，原文不改写/删除，首尾相接，「同会话至多一个 open 段」由部分唯一索引在 DB 级强制。`src/platform/store/topic_segment_store.cr` 提供唤醒（保证 open 段存在，已有则沿用）、按 transcript id 锚点封口（摘要由调用方注入、只落段行，不写 `role=compaction` 转写；封口提交时锚点后已有新原文则紧接开启下一段承接），以及取最近 N 个 sealed 段 / 当前 open 段 / 按 seq 取段，开段与封口各自同事务维护 `sessions.status`。`Lifecycle#touch` 对非分身会话开段并把 dormant 翻回 active（**不可逆口径废止**，#525 第 3 项缺口随之解决）；归档口径改为「有 open 段先封口再压缩、段已全部 sealed 不重复压缩，置 archived 与压缩期间新开段的封口同事务，封口失败拒绝归档（fail-closed）」；`kind='fork_child'` 不建段。摘要内容生成、闲置封口作业、turn 前缀组装与取回工具分别归 #424 / #540 / #541 / #542，当前没有生产路径读段；`sessions.dormant` 仍只翻 status，与话题段语义的关系待裁决（#160 勘误 4）。(#549)
- **e2e 三 provider 真机验收（M6.9-WP3）**：CalDAV（iCloud 国行，日历 `e2e-test`，读写两段）6/6、Google 5/5、Graph 5/5 全部通过；新增直连 access token 路线（`access_token_env`）绕开 OAuth 三件套，写作用域放宽为「集合路径或显示名任一含 e2e/test」，显示名必须与远端 `displayname` 逐字一致，写段还会对解析出的真实集合再自证一次。真机暴露并修掉三处缺陷：Google 对格式非法的 `syncToken` 回 400，必须映射成 `CursorExpiredError`（否则游标永远推进不了）、`CalDAVSupport.run_id` 未记忆化导致清理拒删自建资源、e2e 入口超时假绿（Windows 上 `Process.kill` 杀不掉 `crystal` 包装进程，改为 `kill_tree` 且超时直接判失败）。默认运行预算提到 900s（首次编译约 7–8 分钟）。(#548)
- **e2e 静态隔离门禁**（M6.9-WP2，[#534](https://github.com/ShiningRay/sebas/issues/534)）：新增 `tools/tests/e2e/test_spec_hermetic.rb`——`spec/` 里不许出现 `LiveHttpTransport.new`、不许 `require` 指向 `e2e/`、URL 字面量主机必须落在白名单（回环 + `*.test`/`*.example`/`*.invalid`/`example.com`，协议不限且大小写不敏感）；例外按检查项分项（`# spec-external-ok:` 只放行 URL 主机、`# spec-transport-ok:` 只放行传输实现、`# spec-require-ok:` 只放行 require），三类都必须写非空理由、且须是行首整行注释（字符串字面量里的 marker 不算），检查每次打印例外清单。另校验 `e2e/cases/` 能被 `crystal spec --dry-run` 编译（编译并加载顶层代码、不执行任何 example）。`tools/tests/run.rb` 新增 `e2e` 域，`Makefile` 新增独立 `e2e` 目标（不并入 `check`——真实服务用例永远不可能在 CI 上跑）。`changes_detect.sh` 新增 `e2e` 输出（覆盖面含检查器自身与 `Makefile`/`ci.yml`），`ci.yml` 新增独立 `e2e static` job：纯 `e2e/` 改动不再触发三平台 `spec` 矩阵，同时仍进静态检查覆盖。既有 spec 加 10 处带理由的例外（8 处 URL、2 处传输装置），断言未改。(#547)
- **e2e 执行面骨架**（M6.9-WP1，[#533](https://github.com/ShiningRay/sebas/issues/533)）：新增顶层 `e2e/`——`config.example.yaml`（每个 provider 默认 `enabled: false`，凭据只写环境变量名）、`bin/run`（Ruby 入口：读配置 → 校验字段/凭据变量名/写作用域 → 拼 `crystal spec e2e/cases/<tag>_spec.cr --tag <tag>` → 汇总 JUnit 与退出码，支持 `--list`/`--dry-run`/`--report`/`--provider`）、`support/`（配置加载、脱敏、清理登记、`schema: 1` 报告）、`cases/` 与 `reports/` 目录；退出码按契约 §3 区分 `0` 全过 / `1` 有用例失败**或没跑成**（编译失败、超时被 KILL、`--tag` 下 0 个 example、全部 example 都是 `pending` 都算；只有「JUnit 存在 + 进程成功 + ≥1 example 真跑过 + 无失败」才判绿）/ `2` 配置错误 / `3` 一条都没启用（**不当绿**）；写路径两层防护（`allow_write` 默认 false，开启后目标集合/日历/邮箱必须含 `e2e`/`test`否则拒绝启动），`*_env` 必须是环境变量名（填凭据本身判配置错误且不回显），报告只在传 `--report` 时落盘；e2e 不读 `~/.sebas` 生产凭据；`.gitignore` 忽略 `e2e/config.local.yaml` 与 `e2e/reports/`。用例本体归 M6.9-WP3、静态检查归 WP2。(#545)
- **Google/Graph 回放载荷外置为 fixture 并加请求形状基线**（M6.8-WP3，[#530](https://github.com/ShiningRay/sebas/issues/530)）：两份**适配器录制回放** spec 的内联载荷迁到 `spec/fixtures/calendar/{google,microsoft}/`（每目录一份 `_meta.json` 记来源/命名规则/代表流程说明，Graph 链接用 `{{base}}` 占位），回放桩抽到 `spec/support/recorded_{google,graph}_transport.cr` 并在读入时校验 JSON；新增 `_shapes.json` 请求形状基线与 `recorded_fixture_shape_spec.cr`，钉住 Google calendarList 分页（Bearer + `pageToken`）、Google events 增量（`syncToken`，并用禁项钉住绝不传 `singleEvents`）与 Graph `calendarView/delta`（时间窗 + `Prefer: IdType/odata.maxpagesize` + Authorization）；每目录 `_manifest.json` 与磁盘双向比对，并由 `fixture_hits.cr` 在 `Spec.after_suite` 里对账**回放命中**（清单里每份载荷必须真被回放过，或在 `never_served` 里登记理由；只跑部分用例时用 `SEBAS_FIXTURE_HITS=advisory` 降级提示），本轮据此删掉 5 份从不被回放的死载荷、把「请求必须被拒」改成硬 `raise`。迁移范围仅限「录制型」载荷——`revaluation_spec.cr`/`privacy_failure_spec.cr` 等合成最小桩与 404 空响应对照保留未迁。只动 `spec/`：两份 spec 由 797/897 行降到 644/747 行（非空 564/660），42 个 calendar 用例例数与断言不变。(#544)
- **CalDAV 进程内假服务与 L3 真传输 spec**（M6.8-WP2，[#529](https://github.com/ShiningRay/sebas/issues/529)）：新增 `spec/support/fake_caldav_server.cr`（进程内 Crystal `HTTP::Server`，随机端口、最小 RFC 4918/4791 面：`PROPFIND` Depth 0/1、`calendar-query`/`calendar-multiget`/`sync-collection`、HEAD 强 ETag；`recorded_requests`/`responded` 只记方法、路径、Depth/Content-Type 等非敏感头与状态码，`Authorization` 只落是否存在一位，不落凭据），配 `spec/orchestration/calendar/caldav_live_transport_spec.cr` 六例：集合枚举与能力矩阵、query 不内联正文时 multiget 补拉、初始 sync-token→增量→墓碑、令牌过期 **410** 与吊销/伪造 **403** 各自触达且重建拿到新 token 后能继续、`If-Match` 412/ETag 不符/弱 ETag、CRLF 注入被拦与 handler 异常记 500、`drop_connections`/超时映射 `network_error`。属 #528 定义的 L3「协议层最小子集」，不改变 CalDAV 的 `experimental_unverified` 状态（L4 真机按 #86 顺延 v0.4.1）。(#543)
- **TUI 三分区与归档只读**（M6.7-WP4，[#413](https://github.com/ShiningRay/sebas/issues/413)）：左栏按 `Active` / `Fork (running)` / `Archived` 三分区渲染，Archived 默认折叠只显示计数、`Ctrl-A` 展开；归档会话与运行中的分身会话在主区给出 `[ARCHIVED]`/`[FORK]` 横幅并禁止输入（Enter 给出原因且保留草稿，`submit` 双防线不发出 `tui.input`），dormant 的 TUI 会话仍可发送；归档会话不做增量对账（服务端拒绝 `after_cursor`）、切换过去时整体回放一次；收到 `event.session.archived` 立即重排分区并转只读；新增 `Ctrl-P` 从分身退回上一次选中的非分身上游会话。服务端未暴露 `archived_at`/`archived_path`/父会话键、`lifecycle.touch` 不把 dormant 翻回 active、`on_archive` 生产未接线，界面按缺失显式降级并记录在 #525。(#526)
- **TUI 端到端接线与 M6 门禁记录**（M6.5-WP7，[#270](https://github.com/ShiningRay/sebas/issues/270)）：新增 `sebas tui --config <path> [--peer <peer>]` 子命令，按同一份配置解析 `tui/local/<peer>` 的 binding 反解 agent、拼出 `agent:<agent>:local:tui:<peer>` 后交给既有 TUI（`sessions.ensure` 预登记空会话，首次启动即可输入）；配置文件缺失、配置被拒、gateway 未启动、缺 tui binding、`--config` 缺值全部 fail-closed 并给出可操作提示。新建 `docs/design/review/m6-gate.md`：门禁调度四条实测、§14 M6 展开六条勾稽、M6.5 提案 §8 六条、真实二进制端到端证据（18 帧中 17 帧含 agent 回复、`transcripts` 成对落库、`q` 退出不影响 gateway）与未实测项。`tui-acceptance.md` 的临时入口改为 `sebas tui`。(#520)
- **对话式 TUI 审批问答与控制命令（M6.5-WP6）**：待决策审批以模态卡片覆盖对话流，显示工具、参数摘要与时限，`y` 走 `approvals.approve`、`n` 走 `approvals.deny`、`Esc` 推迟当前卡片、`↑↓` 切换；卡片集由 `approval.requested`/`approval.decided` 事件与启动时、每个 5 秒 tick 的 `approvals.pending` 快照共同维护，断线期间新增的补出、已决的移除，被推迟的请求离开 pending 一次后才再弹；模态期间输入框禁用；`/steer` `/stop` `/flush` 原样作为 `tui.input` 内容发送，TUI 端零解析。(#519)
- **对话式 TUI 前端（M6.5-WP5）**：`sebas tui` 的会话列表按最近活跃倒序（同刻按会话键），主区对话流由 `sessions.read` 历史与 `transcript.appended` 增量拼成，`transcript.id` 是全局自增、不能按相邻判定连续，偶发跨会话跳号即按 `after_cursor` 对账，5 秒周期兜底补齐静默丢失且按游标去重；底部输入框只对 TUI 会话可编辑，Enter 经 `tui.input` 发送；自写 ANSI 渲染、raw 模式键位解码与终端尺寸探测，不引入外部依赖。CLI 接线与端到端验收归 M6.5-WP7（#270）。(#518)
- **TUI 本地渠道**（M6.5-WP4，[#267](https://github.com/ShiningRay/sebas/issues/267)）：`src/channels/tui/bridge.cr` 提供 `TuiChannelAdapter`，agent 出站经 `message.send` 推 `tui.output`；`tui.input` 先按 `tui/local/peer` 实时解析 binding 并校验 `session_key` 五段与帧内 `peer`，再以 `client_submission_id` 幂等落库（迁移 v11 新增 `tui_submissions`，唯一键 `(peer, client_submission_id)`，同键不同文报 `client_submission_conflict`）；bus 消费按落库时冻结的 `session_key` admission、不按热换后的 binding 重路由，启动时在消费前重放 `pending` 提交；新增 `tui.submissions.get`、`sessions.ensure`（只预登记空历史会话，不写 transcript、不触发 turn）与 `tui.admission` 终态事件；`CHANNEL_TYPES` 登记 `tui`，`apply_config` 覆盖 tui 账号增删。(#517)
- **控制命令**：`/stop` 与 `/flush` 在 gateway 入口统一识别（email 与 TUI 同口径，命令本身不进批次）——`/stop` 由 `TurnRegistry` 置停止标记、运行时在 provider 调用前、工具启动前与工具轮结束三处边界收口，turn 落 `stopped` 终态；`/flush` 只封存当前发送者所属的 collecting 桶，不提供 flush_all 用户入口。(#516)
- **对话式 TUI 事件流与增量对账**（M6.5-WP2，[#265](https://github.com/ShiningRay/sebas/issues/265)）：`Store#append_transcript` 返回 `transcripts.id` 作为持久游标并在提交后发 `transcript.appended`（载荷 `session_key`/`cursor`/`role`/`content`/`created_at`，`write_join_report` 亦在事务提交后补发）；`sessions.read` 的 entries 每项追加 `cursor`，支持 `after_cursor` 只返 `id >` 该值的行（id 升序、追平返空、非法值 `error_response`，归档回放仍拒游标）；`Approvals::Center` 增 `on_event` sink，在放行后与裁决出口分别发 `approval.requested` / `approval.decided`（迟到批准仍发 `approved=false`，每请求仅一次终态），全部在 `@mutex` 临界区外投递（临界区内回调 sink 会重入 checked Mutex 抛 `Sync::Error::Deadlock`，sink 需查 `pending_requests`）；`IPC::CAPABILITIES` 增 `tui.subscribe`，`Gateway#wire_event_sinks` 把 store 与 approvals 接到 `EventTap`，协议帧编码留在组合根。(#515)
- **fork 生产装配注入 lifecycle**（M6.7-WP1b，[#505](https://github.com/ShiningRay/sebas/issues/505)）：`Gateway` 构造 `Orchestration::Engine`、`handle_fork_command` / `register_dialog_fork_tool`（`ForkTool`）与 `Engine#fork_join_action` 三处生产构造点均把 `Lifecycle::Store` 透传给 `Fork::Executor`，成员登记即写 `kind='fork_child'` 的 sessions 行，分身在 Join 之前对管理面可见；未注入的调用方行为不变（跳过 touch 并 warn，Join 事务补行兜底）。e2e 以成员轮观测到的 active 分身会话数作正向断言、审批拦截分支作负向对照。(#512)
- **对话式 TUI 提案定稿**（M6.5-WP1b，[#507](https://github.com/ShiningRay/sebas/issues/507)）：`docs/design/proposals/tui-conversational-console.md` 状态行由「Proposal（待评审）」转 accepted-design 并补修订记录；§9 三处「需回写」改为指向 §11；新增 §11「契约回写记录」逐条对齐 09 §9.2 帧契约与 caps `tui.subscribe`、05 §5.1 渠道枚举含 `tui`、14 M6.5 验收条目，并登记 `tui.submissions.get` / `tui.admission` 未在原回写清单单列的偏差；§8 验收项留待 M6.5-WP7 端到端验收打勾。纯文档。(#507)
- **对话式 TUI 契约回写**（M6.5-WP1，[#264](https://github.com/ShiningRay/sebas/issues/264)）：`spec/05-multi-account.md` §5.1 补 `channel_type` 枚举（`email` / `wecom` / `lark` / `telegram` / `tui`），写明 `tui` 无外部适配器与凭据、走本机 NDJSON over IPC 并复用 binding → scheduler → pool 全链路与审批闸、审计 ledger、幂等三件套；`09-admin-protocol.md` §9.2 的 TUI 对话帧与 `14-roadmap.md` M6.5 验收条目经逐条比对确认无缺口；提案正文的状态定稿与回写记录因 Proposal 文档作者门禁（仅 Maintainer/Scribe）不在本 PR 内改。(#506)
- **分身归档对 TUI 可观测**（M6.7-WP3，[#412](https://github.com/ShiningRay/sebas/issues/412)）：新增 `event.session.archived` 事件帧（载荷 `session_key` / `kind` / `fork_id` / `archived_path` / `reason ∈ joined / manual / dormant_expired`），三个发布点全部在持锁路径外：join 事务提交后由 `Fork::JoinWriter` 逐成员发布（`on_archive` sink，Duplicate 幂等路径零事件）；`Sessions::Lifecycle::Store#archive` 出口发布（默认 `manual`，可显式 `dormant_expired`，字段派生自 sessions 行）；`gc_archived` 每行提交后二次发布同 `session_key` 事件并带新 `archived_path`（归档原因经 memo `archive:<key>:reason` FWW 回读，存量行缺失回退 `manual`）。sink 异常 observe 隔离、协议帧编码由组合根闭包完成（组件层不依赖 admin）、未装配时 nil 跳过不阻断主流程（生产装配随 #505 走线）；spec 9 例含「sink 内 store 读取不池死锁」的持锁路径外口径断言。(#513)
- **Join 事务提交即归档分身会话**（M6.7-WP1，[#410](https://github.com/ShiningRay/sebas/issues/410)）：`Store#write_join_report` 增 `fork_id` / `member_session_keys` 形参，归档并进同一事务（成员会话键先 `ON CONFLICT DO NOTHING` 补行、再 `UPDATE sessions SET status = 'archived' WHERE fork_id = ? AND kind = 'fork_child'`），settled（含 `result=failed`）/expired/cancelled 三终态全覆盖，且不触发 `session.end` hook 与归档前压缩；`Fork::Executor` 增可选 `lifecycle` 参数，成员登记即 `touch(…, "fork_child", fork_id)`（未装配时 warn 跳过、由 Join 事务补行兜底）；迁移 v10 补 `idx_sessions_fork` 并按 memo `join:<fork_id>:written` 回填补行与补归档（`C2 = C1`、`C3 = 0`）；含三终态归档、幂等重入、事务回滚注入与回填计数 spec。(#504)
- **修复 #494 会话查询 review 发现**（[#502](https://github.com/ShiningRay/sebas/issues/502)）：`sessions.read` 归档回放将 `resolve()` 纳入 `ArchiveUnavailable` 映射并按严格契约校验条目三项字段（缺失/非字符串一律 `archive file missing or corrupted`，不再 `|| ""` 静默补空串），`resolve` 去除不可达守卫并将 `base_dir` realpath 失败改为 fail-closed；`sessions.list` 排除式 status（如 `status=!dormant`）从缺省 active+dormant 出发减集——archived 仍必须显式点名，不得经排除表达式被静默带出（仅显式 `status=*` 才全量）；统一 `docs/design/proposals/tui-runtime-metrics.md` 的 IPC 快照命令名为 `llm.metrics.snapshot`，修正 `docs/design/plan/schedule/dag.md` 中 `#268` 误标为本期包。
- **fork/join 快照、执行与汇聚基线**（M6.6-WP7，[#357](https://github.com/ShiningRay/sebas/issues/357)）：`src/orchestration/fork/executor.cr` 新增默认 `nil` 的零开销可选只读分段计时回调 `stage_observer`（未挂载不改变任何生产行为）；新增 `bench/src/fork_join_{types,reconciler,harness,cli}.cr`（均 ≤ 370 行，不接入生产 `src/main.cr`）与 `bench/bin/bench-run-fork-join`、`bench/scenarios/fork-join.json`：基于真实 `SnapshotBuilder` / `Fork::Executor` / `Expectations` / `JoinWriter` / `Capability` / `Approvals::Center` / `Tools::Executor` / `FakeProvider` / `Store` 按 `1/3/8/16` 成员数与 `success`/`failure`/`partial`/`timeout` 全四路径独立建库分段采样（真实端到端 `total_ms` + `snapshot_ms`/`semaphore_wait_ms`/`execute_ms`/`judge_ms`/`join_write_ms`/`dispatch_overhead_ms`/`memo_replay_ms`），完整对账成员任务树、五段成员会话键、全表 `store.session_keys` 零跨会话回写、L1/L2/L3 三层回写（含成员 `task_id` 无重复双射与 `role=system`）、`JoinWriter#write` 二次重放 `Duplicate` 与 `Expectations#recover == 0`，严格验证默认只读能力衰减（含落库 payload 一致）、显式越权剔除与 L3 无人值守 `approval denied` 门拒绝；新增 `spec/orchestration/fork/fork_join_benchmark_spec.cr`（4 组回归含重复 `join.report`、跨会话回写与 L3 重复成员三项负向篡改门槛），更新 `bench/README.md` 并附 `bench/reports/wp7-fork-join-report.md` 60 次首轮 `ad_hoc` 实测报告。 (#492)
- **管理面会话查询按 status/kind 过滤与归档回放**（M6.7-WP2，[#411](https://github.com/ShiningRay/sebas/issues/411)）：`sessions.list` 新增可选 `status`/`kind`（逗号分隔或数组，`*` 不限、`!value` 排除，非法元素一律 error_response），事实来源由 transcripts 去重键改为 sessions 表并把「只有转录、从未 touch」的历史会话按 active/user 隐式并入，缺省 status 收紧为 active+dormant、archived 须显式请求（行为变更，调用方要全量须传 `status=*`）；`sessions.read` 在 `archived_path` 非空时按 GC 导出 JSON 的数组原序回放（与 SQLite 路径同 schema、只读不写库、不重排、不带 cursor，传 `after_cursor` 即 error_response，缺失/损坏/越界统一 `archive file missing or corrupted: <path>`），路径校验沿用 CWE-22 词法 expand + CWE-59 realpath 复核两层口径；迁移 v9 为 sessions 补 `idx_sessions_status` / `idx_sessions_kind` 索引。(#494)
- **#458 本地优先网页搜索与正文抓取排入 M7.6**：Proposal #458 定稿为 accepted-design，新增 M7.6 五包 6.5–11 pd（#480–#484，期子卡 #479）：Crystagiri/钉扎 spike、`web` 配置与传输守卫、抓取与确定性正文提取、SearXNG 搜索 provider、装配与热更新验收；M7 扩为 25 包 / 31–50.5 pd，#90 增加 #484 为发版前置。工具默认关闭、不进 `default_registry`、不含浏览器。同步 M7 WBS、B.1 DAG、B.2 周排期、B.3 门禁、B.9 排期与总览索引，并补齐 M7.5 运行指标的排期文档（#449）。(#485)
- **coordinator 白名单增加第二开发者显式映射**（#410 前置）：`.github/agents.yml` 的 `coordinators` 追加 `coordinator_id: shallowseeko` → `github_login: shallowseeko` 显式映射，使第二台 Windows 工作机（hostname/IP 会漂移，故用 GitHub 登录名作稳定 id）能以 Implementer 身份发/改 `<!-- sebas-lease -->` 租约评论；白名单仍是显式闭集，未列入者照旧 fail-closed，既有 `192.168.2.181 → ShiningRay` 映射不变。(#486)
- **1/10/50/100 会话容量扫描基线**（M6.6-WP6，[#356](https://github.com/ShiningRay/sebas/issues/356)）：新增 `bench/src/capacity_{types,sweep,cli}.cr`（均 ≤ 385 行，不接入生产 `src/main.cr`）与 `bench/bin/bench-run-capacity`、`bench/scenarios/capacity-sweep.json`：基于真实 `E2EHarness` 封装多档位容量扫描编排，每档每轮完全独立隔离 SQLite 库、预热、open-loop 注入与排空对账；严格区隔 `sessions` / `active_sessions` / `execution_concurrency` 与 `per_session_rate_msg_per_sec`（总速率 = `sessions × per_session_rate`）；完整输出输入/完成速率、端到端与 Pool 等待分位延迟、最老排队等待、总/单会话拒绝率、热点下非热点会话 `p95`、RSS/SQLite 变化与最终未决队列；异常档触发有界重跑并保留全部尝试全量披露（绝不挑选最佳值，任一轮正确性失败必使整档与总扫描失败）；新增 `spec/agents/capacity_sweep_spec.cr`（4 组回归含热点拒绝与异常重跑门槛），更新 `bench/README.md` 并附 `bench/reports/wp6-capacity-report.md` 首轮 1/10/50/100 `ad_hoc` 实测报告（零延迟对照、固定 50ms 在 100 会话拐点归因与热点拒绝隔离）。 (#490)
- **崩溃恢复成本与正确性基线**（M6.6-WP5，[#355](https://github.com/ShiningRay/sebas/issues/355)）：新增 `bench/src/recovery_{types,reconciler,seeder,harness,cli}.cr`（均 ≤ 415 行，不接入生产 `src/main.cr`）与 `bench/bin/bench-run-recovery`、`bench/scenarios/recovery.json`：支持真实 OS 强杀活跃 SQLite WAL 进程后重启（`real_process_kill`：`--phase seed-and-hold` → `Process.kill("KILL", pid)` → 新进程 `--phase recover`）与进程内模拟重启（`simulated_reopen`）；按 `small`/`medium`/`large` 历史量档位确定性构造已完成历史 + 5 类未完成批次（`queued`/`collecting`/`running` 未启动/`running` 已完成丢回调/`running` `dispatched` 分已发 `memo=done:` 与未知态 `memo=intent`）+ 中断任务，接入真实 `Tools::MessageSendTool`（`tool-send:<key>` 持久 memo 三明治）与跨进程 `CountingChannelAdapter`（`deliveries.jsonl`）；重启后独立单调时钟域分段测量开库、`store.recover!`、`Recovery.recover_stale`、intent 幂等重放、`registry.recover_dispatch` 与排空耗时及 RSS/SQLite 尺寸变化；两阶段确定性对账核验 `Running→Queued` 清空 `dispatched_at`/`settled_at`、零重复成员、零游离批、零错误/篡改 `settled_at`、允许重派恰一次执行与已完成/未知态外部副作用零违规重发；新增 `spec/sessions/scheduling/recovery_benchmark_spec.cr`（4 组回归含负向篡改门槛），更新 `bench/README.md` 并附 `bench/reports/wp5-recovery-report.md` 9 次真实强杀重启首轮 `ad_hoc` 实测报告。 (#489)
- **FakeProvider 端到端突发与持续低频基线**（M6.6-WP4，[#354](https://github.com/ShiningRay/sebas/issues/354)）：扩展 `src/providers/fake_provider.cr` 新增受控失败 `failure_every : Int32? = nil` 与调用计数 `calls`（默认 `nil` 向后兼容）；新增 `src/agents/e2e_types.cr`、`src/agents/e2e_tracker.cr`、`src/agents/e2e_reconciler.cr`、`src/agents/e2e_harness.cr`（`E2EHarness` / `E2EReconciler` / `E2EConfig` / `E2EResult` / `E2EReconciliation` / `PoolMetrics` / `ResourceSamples` / `ProviderProfile` / `WindowBucket`）装配真实 `Store`（SQLite WAL）+ `Registry`/`SessionScheduler` + 单进程单调 `StageClock` + `Pool`（`max_concurrency` 信号量 + per-session 串行 worker）+ `AgentRuntime` + `Tools::Executor` + `FakeProvider`，支持 `burst` 与 `sustained`（测量窗外预热、独立输入/完成速率、秒级窗口与前后半窗漂移比）两类严格 open-loop 负载，显式区隔零延迟对照与固定延迟（不把固定 provider 延迟称为平台性能），`drain_time_ms` 严格自末条注入计至排空，确定性对账核验同会话保序、跨会话零串扰（SQLite 成员 + 全表 `session_keys` transcript 标记）、Pool 并发峰值上限、全终态收敛（零遗留 `running`/`pending`）、`dispatched_at`/`settled_at` 阶段墙钟、副作用与调用数一致、同 `event_id` 重投探测及受控失败终态（`failed`），并采样 RSS（缺失写 `null` + 原因）与 SQLite 主库+WAL 尺寸增量；新增 `bench/src/e2e_cli.cr`、`bench/bin/bench-run-e2e`（前置 `safe_run_id?` / `open_loop` / 必填负载参数 / `baseline` 与 `contamination` 策略校验）、`bench/scenarios/e2e-burst.json`、`bench/scenarios/e2e-sustained.json`、`spec/providers/fake_provider_spec.cr`、`spec/agents/e2e_harness_spec.cr`；更新 `bench/README.md` 固定机器运行指南并附 `bench/reports/wp4-initial-report.md` 首轮 12 轮 `ad_hoc` 实测报告。 (#488)
- **持久 admission 突发基线运行器与确定性对账**（M6.6-WP3，[#353](https://github.com/ShiningRay/sebas/issues/353)）：新增 `src/sessions/scheduling/admission_burst_harness.cr`（`AdmissionBurstHarness` / `BurstConfig` / `BurstEventSample` / `LatencyPercentiles` / `BurstFailure` / `ReconciliationReport`）：使用真实 SQLite WAL + Registry/SessionScheduler + 单进程单调 `StageClock`，按 `seed` 确定性生成负载并与 admission/drain 段严格分开计时报告；open-loop 注入不等待前一条完成，空 dispatch callback 仅入本地排空队列绝不调用 LLM，结束全部批次合法 `batch_done` settle 绝不遗留人为 `running` 批次；同 `event_id` 重投探测断言全部返回 `duplicate` 不新增成员；确定性 SQLite 对账核验输入/批次/成员行数与 `admitted` 一致、全 `done`、零遗留 `running`/`pending`、孤儿空批/跨会话串扰/被拒执行/缺失阶段墙钟/重复未去重等任何违背均判 `correctness_passed = false`；支持容量压测（`expect_capacity_rejections`）与非预期拒绝必失败门槛；分位延迟严格单调非降。新增 `bench/scenarios/admission-burst.json` 可复现 open-loop 突发场景配置、`bench/src/admission_burst_cli.cr` 独立 Crystal harness CLI（退出码 0/1/2，不接入生产 `main`）与 `bench/bin/bench-run-admission-burst` Ruby 运行器（校验 run-config-v1 → 执行 harness → 采集构建与匿名环境元数据 → 经 `Generator.build_result` 生成通过 `result-v1` 校验的摘要，可选原子落盘仓库外 `--artifacts-root` 并保留最近 5 轮）；新增 `spec/sessions/scheduling/admission_burst_harness_spec.cr` 3 组完整回归；同步回写 `bench/README.md`。 (#478)
- **外部日历/TODO 隐私档、六元可观测性、四失败态视图与连接器停用**（M6.3-WP2，[#85](https://github.com/ShiningRay/sebas/issues/85)）：新增 `src/orchestration/calendar/privacy_view.cr`（`PrivacyView` / `ExternalObjectView` / `BusyWindow` / `FailureSummaryView` / `DeactivateConnectorResult` / `ProjectionPolicy`）：跨账户默认收紧为 `busy_only`（未知隐私档 fail-closed 降级），`busy_only` 物理不读 `RawSnapshot` 与 `resource_href` 绝不透出标题/地点/描述/参与者，容量估算专用 `busy_windows` 仅输出忙碌时间段（含全天按集合时区投影）不反推详情；每对象完整输出六元可观测字段（`source`/`writer`/`access`/`sync_direction`/`privacy_profile`/`last_reconcile_status`）；`stale`/`conflicted`/`partial_failure`/`unknown` 四失败态与 `revoked` 各自具备独立结构化桶位与风险行，接入 `TodayView.build` 风险段与 `CommitmentAdmin`（`today.view` 透出 `external_failures`，IPC/HTTP 双入口新增 `external.objects.list` / `external.failures.list` 读命令与受 CWE-306 认证硬闸保护的 `external.connectors.disable` 写命令）；停用连接器强制要求用户显式选择 `projection_policy`（`keep`/`cleanup`），同事务置集合停用与关联 `revoked`、撤销未投递提醒与 `scheduled` Delivery、完整保留本地 `Commitment` 与历史记录并写 `ledger` 审计；新增 `spec/orchestration/calendar/privacy_failure_spec.cr`（含 HTTP 401 鉴权实测）；同步回写 `docs/design/spec/13-module-layout.md`。 (#477)
- **外部变化驱动重估链路与「旧计划 → 新建议 → 原因」三段展示**（M6.3-WP1，[#84](https://github.com/ShiningRay/sebas/issues/84)）：新增 `src/orchestration/calendar/revaluation.cr`（`RevaluationPipeline` / `RevaluationProposal` / `PlanSnapshot` / `WorkSessionSnapshot`）：消费 `SyncEngine` 派发的 `EvaluationTrigger`，严格仅按显式 `ExternalLink` 判定受影响 `Commitment`（禁启发式推断），绝不自动改写 `WorkSession` 或自动关闭/改期 `Commitment`；外部改期/取消/完成触发条件、准备窗口与跨账户匿名忙碌容量重算（严守 `busy_only` 隐私护栏，不透出外部事件标题/描述/参与者），精准撤销失效的未投递 `pending` Reminder（→ `cancelled`）与 `scheduled` Delivery（→ `superseded`）且不篡改历史 `sent` 记录、不误撤无变化静默（T26）下的有效提醒；经 `ChangeCoalescer` 合并的短时批量变化仅执行一次评估并按 `batch_id` 幂等去重；已接受/已发生/临近开始工作会话默认锁定禁自动移动，涉及他人会议/邀请/取消/改期默认 `requires_confirmation` 并输出「旧计划 → 新建议 → 原因」三段展示与 `accept/modify/undo` 选项；`stale`/`conflicted`/`partial_failure`/`unknown` 态禁自动重排且保留原待对账提醒，`revoked` 态撤销未投递提醒并保留本地 `Commitment`；新增 `spec/orchestration/calendar/revaluation_spec.cr`（5 组端到端与三段展示契约测试）；同步回写 `docs/design/spec/13-module-layout.md`。 (#476)
- **Microsoft Graph REST API v1.0 只读适配器**（M6.2-WP3，[#83](https://github.com/ShiningRay/sebas/issues/83)）：新增 `src/orchestration/calendar/microsoft_graph_adapter.cr`（继承 `ReadOnlyCalendarAdapter` 五操作，零写回/双向同步方法，产品面标 `experimental_unverified` 待 M6.4 真机 round-trip）：所有请求强制携带 `Prefer: IdType="ImmutableId"` 并显式保留 `account/mailbox` 作用域；`list_collections` 同源翻页枚举日历（`calendars`）与 To Do 清单（`todo/lists`）；`probe_capabilities` 落完整 11 格三值能力矩阵（Calendar 支持 VEVENT、To Do 支持 VTODO、支持 `graph_delta_link` 与 subscription 提示、不支持通知代完整变更日志）；`calendarView/delta` 强制绑定时间窗（`calendar_view_scope` 构造唯一 `cursor_scope`），时间窗变化自动使旧 `deltaLink` 失效并触发全量重建，中间页强制不前推游标；HTTP `410` 与 `SyncStateNotFound`/`ErrorInvalidSyncStateData`/`ResyncRequired` 抛 `CursorExpiredError` 驱动重建，`403` 区分限流（`UnknownSyncError`）与撤权（`AuthRevokedError`）；重复系列 `seriesMaster`/展开场次 `occurrence`/单次例外 `exception`（以 `originalStart` 锚定）按复合键独立成行不按 `iCalUId` 归并；To Do 任务独立建模（`kind="todo"`/`busy=nil`/`uid=nil`），外部 To Do 完成不自动关闭关联 `Commitment`；全天 `isAllDay` 不绑时区，内置 Windows→IANA 时区映射配合 `TimeSemantics` 处理 DST 缺口与秋季重复，`RawSnapshot` 原样留存结构化 `recurrence`/`reminder`/`extensions`；`parse_change_notifications`（含 `clientState` 防伪造）与 `register_subscription`/`delete_subscription`/`renew_subscription_if_needed` 承载仅带资源 ID 的变更通知与过期重建且不触碰游标；`check_conditional_write_precondition` 仅发只读 `GET` 核对 `@odata.etag`/`changeKey`；强制同源校验所有 `@odata.nextLink`/`@odata.deltaLink` 防跨源 SSRF 凭据外泄并执行 CWE-319 HTTPS 脱敏与 `OpenSSL::SSL::Error`/`token_provider` 异常隔离；新增 `spec/orchestration/calendar/microsoft_graph_adapter_spec.cr`（6 组录制回放与端到端测试）；同步回写 `docs/design/spec/13-module-layout.md`。 (#475)
- **Google Calendar REST API v3 只读适配器**（M6.2-WP2，[#82](https://github.com/ShiningRay/sebas/issues/82)）：抽出共享 `src/orchestration/calendar/http_transport.cr`（`HttpResponse`/`HttpTransport`/`LiveHttpTransport`）供 CalDAV/Google 等适配器复用；新增 `src/orchestration/calendar/google_calendar_adapter.cr`（继承 `ReadOnlyCalendarAdapter` 五操作，零写回/双向同步方法，产品面标 `experimental_unverified` 待 M6.4 真机 round-trip）：`list_collections` 跨页枚举并映射读写角色、`probe_capabilities` 落完整 11 格三值能力矩阵（无 VTODO、支持 `syncToken` 与 `watch` 提示、不支持通知代完整变更日志）、`fetch_page`/`fetch_delta` 仅在无 `nextPageToken` 末页才返回 `google_sync_token`（分页中断或局部错误绝不前推）、HTTP `410 Gone` 抛 `CursorExpiredError` 驱动全量重建与差集删除、`403` 区分限流配额（`UnknownSyncError`）与权限撤销（`AuthRevokedError`）、`parse_watch_headers`/`register_watch`/`stop_watch`/`renew_watch_if_needed` 承载 watch 变化提示与过期重建且不触碰游标、重复实例完整保留 `id`/`iCalUID`/`recurringEventId`/`originalStartTime` 三层身份与全天不绑时区及 DST 边界语义、`RawSnapshot` 原样留存 `reminders`/`extendedProperties`/`recurrence` 未知字段、`check_conditional_write_precondition` 仅发只读 `GET` 核对强 ETag（拒用 `sequence`/`syncToken` 作写版本）并强制 CWE-319 HTTPS 与脱敏报错；新增 `spec/orchestration/calendar/google_calendar_adapter_spec.cr` 录制回放与端到端契约测试；同步回写 `docs/design/spec/13-module-layout.md`。 (#474)
- **批次阶段墙钟与单调时钟采样**（M6.6-WP2，[#352](https://github.com/ShiningRay/sebas/issues/352)）：迁移 v8 为 `session_batches` 追加可空 `dispatched_at`/`settled_at` 批次阶段墙钟（Queued→Running 同一 UPDATE 写 dispatched_at、Running→Done/Failed 既有收敛事务写 settled_at、Running→Queued 回退同语句清空二者并由重派重写，不新增每事件 UPDATE，仅作对账不作精确差值）；新增 `src/sessions/scheduling/stage_clock.cr` StageClock 单进程单调时钟域内存采样 API（admission/dispatch/settle 关联 run/scenario/event/batch/attempt，多次 attempt 分样本不覆盖，requeue 收口保留缺失原因，dispatch 早于 admission 与 settle 早于 dispatch 均判 clock_regression，跨进程样本禁精确差值，采样失败显式进 failures 不生成零延迟伪数据，measurement 投影对齐 result-v1）；SessionBatchRow 与批次查询透出墙钟列；SessionScheduler/Registry 可选 stage_clock 接线（默认 nil 零开销、独立于 SSE tap），覆盖 queue/debounce admission、派发、交接失败回退与收敛点。(#460)
- **修复 `Retry-After` 非有限或越界值抛 `OverflowError` 被吞成永久错误**（[#472](https://github.com/ShiningRay/sebas/issues/472)）：`HttpProvider.retry_after` 原对 `Infinity`/`inf`/`NaN`/`1e21` 等值调用 `Float#seconds` 抛 `OverflowError`，异常被 HTTP 层兜底 rescue 转成不可重试的 `provider response failed`，使本应重试并切备用的 429 变成直接失败。现只接受有限、非负且不超过一天（`MAX_RETRY_AFTER=86400s`）的秒数，HTTP 日期路径同样封顶，`OverflowError` 一并归为不可用；补回归覆盖七类异常输入与上界边界。
- **LLM 有界重试与有序备用模型**：参考 OpenClaw/Hermes/Autobot，Provider 层对 408/409/425/429、5xx 和网络/超时错误按模型独立重试，默认三次，指数退避带抖动并识别 `Retry-After`；支持同 provider 与跨 provider `fallbacks`，跨厂商密钥从各自 vault 命名空间解析；认证/参数/本地响应错误不盲目重试，回退不重放工具流程且不改主模型；补配置校验、环回 HTTP 故障矩阵与设计文档。
- **运行基准结果契约、生成器、环境元数据采集与验证器**（M6.6-WP1，[#351](https://github.com/ShiningRay/sebas/issues/351)）：新增 `bench/schema/result-v1.schema.json` 与 `bench/schema/run-config-v1.schema.json` 版本化 JSON schema；新增 `bench/lib/sebas_bench/`（`metadata.rb` 采集完整 40 位 commit/tree 状态/构建参数/Crystal 与 SQLite 版本/二进制与 lockfile SHA-256 及匿名系统后台负载，首批显式不采温度与电源、缺失标 `null` 并写原因；`validator.rb` 确定性校验结构、来源、dirty 构建禁入 `baseline`、污染三态禁 `clean: true` 及隐私红线拦截凭据/真实消息/进程命令行，不设 p95 或吞吐绝对数值门槛；`generator.rb` 摘要生成与仓库外逐事件 JSONL 原子落盘并保留最近 5 轮，禁止写进 `bench/results/`）；新增 `bench/bin/bench-gen`、`bench/bin/bench-verify`、`bench/examples/` 占位示例、`bench/results/README.md` 与 `bench/README.md`；`tools/tests/run.rb` 与 `tools/tests/README.md` 接入 `bench` 域并新增 `tools/tests/bench/` 离线契约与回归测试；同步回写 `docs/design/proposals/runtime-benchmark.md` §5。(#440)
- **CalDAV 只读适配器与 RFC 5545 无损解析器**（M6.2-WP1，[#81](https://github.com/ShiningRay/sebas/issues/81)）：新增 `src/orchestration/calendar/ics_parser.cr`（RFC 5545 折行复原、引号感知参数解析、`VALARM` 嵌套子组件严格隔离、未知 `X-*`/`IANA` 属性与 `RRULE`/`RDATE`/`EXDATE`/`DURATION`（防 Int64 溢出）完整保留、复用 `TimeSemantics.resolve_wall` 精确处理 TZID/秋季重复 `ambiguous_local_time`/春季缺口不平移/全天 `VALUE=DATE` 禁绑时区与全天/浮动结束边界 `wall_end`）；迁移 v7 只追加 `external_mirror_instances.wall_end` 列并扩展 `SyncEngine` 观测窗交集判定支持全天与浮动事件；新增 `src/orchestration/calendar/caldav_adapter.cr`（继承 `ReadOnlyCalendarAdapter` 五操作，零写回/双向同步方法；可注入 `HttpTransport` 与生产 `LiveHttpTransport` 带 CWE-319 严格 scheme 白名单与脱敏报错、严格同源 SSRF 校验防跨源凭据外泄与 `@origin` 路径拼接；真实 WebDAV/CalDAV XML 解析与 `NONET` XXE 禁用、按 2xx `propstat` 过滤；RFC 4791 §9.7.1 分组件单 `comp-filter` 查询；RFC 6578 空 token 初始 `sync-collection` 取得权威游标；缺 `calendar-data` 自动 `calendar-multiget` 或记 `item_errors` 防误删；只读 `HEAD If-Match` 强 ETag 比较拒绝弱 `W/` 与展开例外独立条件写均返回 `ConflictError` 不覆盖）；新增 `spec/orchestration/calendar/caldav_adapter_spec.cr` 6 例固定响应录制回放与安全/端到端测试；同步回写 `13-module-layout.md` 与 `time-semantics-storage.md` §6。(#437)
- **外部日历与 TODO 增量同步引擎骨架与对账**（M6.1-WP2，[#80](https://github.com/ShiningRay/sebas/issues/80)）：新增 `src/orchestration/calendar/adapter.cr` 统一只读适配器契约（`ReadOnlyCalendarAdapter` 五操作 `list_collections`/`fetch_page`/`fetch_delta`/`probe_capabilities`/`preserve_raw`、11 项三值 `CapabilityMatrix` 零空格与自动 `delta_mode` 降级、同步异常层次，显式禁止暴露全字段写与双向同步接口）；新增 `src/orchestration/calendar/sync_engine.cr` 增量同步引擎与 `ChangeCoalescer` 短时批量合并器（首次全量分页→不透明三元组游标增量→410 `CursorExpiredError` / `cursor_scope` 变更先清旧游标再全量重建；游标仅在全轮分页零错误提交后前推，中途崩溃/重复页/`partial_failure`/`unknown`/`conflicted` 严禁前推游标与差集删除；时间窗全量扫描 `window_full_scan` 的差集删除严格限定 `[window_start, window_end]` 观测域，窗口外与无时间对象不误删；订阅过期/漏通知经 `handle_watch_hint` 增量对账收敛；短时批量变化按显式 `ExternalLink` 去重合并为单条 `EvaluationTrigger` 派发，绝不直接改 `Commitment` 或发通知）；`external_mirror_store.cr` 补 `external_links_for_resource`/`external_links_for_collection` 只读查询；新增 `spec/orchestration/calendar/sync_engine_spec.cr` 8 例假 provider 契约测试覆盖三项验收、重复页、观测域边界（含半/倒置时间窗阻断）、多页 410 与探针隔离、批量合并与全部失败态；同步回写 `13-module-layout.md`。(#435)
- **外部日历与 TODO 只读镜像及 ExternalLink 四表仓储**（M6.1-WP1，[#79](https://github.com/ShiningRay/sebas/issues/79)）：迁移 v6 追加 `EXTERNAL_MIRROR_SCHEMA_V6`（`store.cr` DDL 唯一定义处，接 `SchemaMigrator` 有序单事务前推，存量 v5 库零手工升级）：`external_collections`（第 1 类作用域 + 第 5 类同步游标 + 第 6 类变更订阅 + 隐私档默认 `busy_only` + M6 `sync_direction` DB CHECK 锁定 `inbound_read_only`）、`external_mirror_resources`（第 2 类定位 + 第 4 类资源版本 + 资源级 `RawSnapshot` 本地留存与 SHA-256 校验，与游标物理分表互不覆盖）、`external_mirror_instances`（五元组复合主键 `(provider, account_id, collection_id, resource_id, original_recurrence_key)` 禁 UID 跨平台归并 + 第 3 类重复身份，支持无 `iCalUId` 的 Graph To Do 与全天事件禁绑时区 CHECK）、`external_links`（显式指向镜像五元组，重复关联保留原 id，DB CHECK 强制 `calendar-adapter-contract.md` §6.1 `last_reconcile_status`↔`sync_state` 映射）；新增 `src/platform/store/external_mirror_store.cr` 仓储（游标/订阅独立更新与 410 清除、`upsert_external_resource_with_instances` 单资源多实例原子差集收口、`replay_external_raw` SHA-256 复验重放、`revoke_collection!` 同事务停用集合并置关联 `revoked` 而不删本地 Commitment）。新增 `spec/platform/store/external_mirror_store_spec.cr` 9 例覆盖三项验收、外键闭合、v5→v6 升级、反蔓延护栏、墓碑父资源守卫与故障回滚；同步回写 `13-module-layout.md` 与 `time-semantics-storage.md` §6。(#427)
- #403 M6.7 分身生命周期归档排期：4 包 #410–#413（期子卡 #409）；分身创建时补写 `sessions` 行（`Executor` 调 `Lifecycle#touch`），Join 完成即归档且覆盖全部存储终态（`settled` 含 `result=failed`、`expired`、`cancelled`），并回填存量分身行；`sessions.list` 默认只收 active/dormant、支持 `kind` 排除，已 GC 归档会话经 `archived_path` 按原序回放，TUI 三分区（Fork 区含 dormant 组）与归档只读；M6 变为 36.5–64 pd。(#415)
- **外部日历与 TODO 适配器契约、同步元数据与能力矩阵定稿**（M6.0-WP1，[#78](https://github.com/ShiningRay/sebas/issues/78)）：新增 `docs/design/proposals/calendar-adapter-contract.md` 并在 `docs/design/README.md` 登记，收敛 CalDAV / Google Calendar / Microsoft Graph 三 provider 共享只读适配器契约（`list_collections` / `fetch_page` / `fetch_delta` / `probe_capabilities` / `preserve_raw`），显式禁止暴露全字段写或双向同步接口（M7 受控投影预留 §9）；定义六类同步元数据与五元组复合主键（禁 UID 跨平台主键、版本与游标分列存储、分页全轮无错完成才前推游标、410 清游标全量重建）；给出 11 项×3 provider 三值能力矩阵（零空格/零「假设支持」，10 格「不宣称」逐项明确降级后果），差集删除对账限定同观测域（时间窗降级扫描下窗口外对象不得推断删除）；定义 `stale`/`conflicted`/`partial_failure`/`unknown` 四失败态与 `ExternalLink.sync_state` 映射、跨账户默认 `busy_only` 隐私档、对象六元可观测字段及连接器停用边界；`docs/design/README.md` 提案索引补齐 4 篇缺登记文档并修正计数（18→21 篇）。(#425)
- **#493 本地命令执行排入 M8.4**：Proposal #493 定稿为 accepted-design，新增 M8.4 四包 9–14 pd（#496–#499，期子卡 #495）：配置面与 hardline 双闸、命令执行器与进程治理、审批接线与工具面装配、三平台验收与文档回写；M8 扩为 23 包 / 53–87.5 pd，#144 增加 #499 为发版前置。裁决口径 Q1=B（argv + shell 双模、shell 单独开关默认关）、Q2–Q6 取 A（allowed_commands + token 级 hardline 双闸、协作式取消、顶层 `approval:` 首版一律 L3、单 workspace root、64 KiB 截断不落盘）。工具默认关闭、不进 `default_registry`，同步 M8 WBS、B.1 DAG、B.2 周排期、B.3 门禁、覆盖矩阵与总览索引。(#500)
- **#522 日历适配器测试分层排入 M6.8**：Proposal #522 定稿为 accepted-design，新增 M6.8 三包 2–4.5 pd（#528–#530，期子卡 #527）：测试分层契约 §10 与 m6-gate 口径回写（0.5–1 pd）、CalDAV 进程内假服务与真传输集成 spec（1–2 pd，L3）、Google/Graph fixture 外置与请求形状基线（0.5–1.5 pd，L2）；M6 扩为 30 包 / 38.5–68.5 pd（3 期子卡），总览更新为 244.5–397.5 pd / 148 包 / 49–80 周（理论），v0.4.0 tag 由 M6-W14 移至 M6-W16。裁决口径 D1=L3 默认随 `crystal spec` 全跑（`--tag` 仅本地开关）、D3=分层口径落契约 §10 与 `m6-gate.md` 双处、Google/Graph 不造状态机 mock；L2/L3 证据不写为「已验证」，`experimental_unverified` 与 #86 真机 round-trip 门禁不变。三包无原生依赖边，建议 WP1 → WP2 → WP3 顺序执行；同步 M6 主分册、B.1 DAG、B.2 周排期、B.3 门禁、覆盖矩阵与总览索引。(#531)
- **#523 e2e 执行面排入 M6.9**：Proposal #523 定稿为 accepted-design，新增 M6.9 三包 3.5–7.5 pd（#533–#535，期子卡 #532，原生边 #533 → {#534, #535}）：e2e 目录/入口/配置契约骨架（凭据只存环境变量名、`allow_write`/`assert_test_scope`、退出码 0/1/2/3 含「全未启用 ≠ 绿」）、静态隔离检查与 CI 接线（hermetic 四断言 + changes_detect 流程层 + lint job 编译检查，Q1=A）、首批 caldav/google/graph 用例与机读报告（`schema: 1` 手写不进 git，Q3=A；脱敏硬约束）；与 #522 并存（Q2=A），契约 L1–L4 表补 L4 → `e2e/` 行；#86 人工验收口径不变（Q4=A）。M6 扩为 33 包 / 42–76 pd（4 期子卡），总览更新为 248–405.5 pd / 151 包 / 50–82 周（理论），v0.4.0 tag 由 M6-W16 再移至 M6-W18。e2e 不接入 CI、不进 `make check`；email/telegram 用例随 M8.1。同步 M6 主分册、M6.8 分册 tag 定档、B.1 DAG、B.2 周排期、B.3 门禁、覆盖矩阵与总览索引。(#536)

## [0.3.0] - 2026-12-01

- **修复 auto-release minor 轨 m-gate「未实测阻断」探测的正则误报**（[#422](https://github.com/ShiningRay/sebas/issues/422)）：`auto-release.yml` 的 m-gate 校验用 `grep '阻断.*未实测\|未实测.*阻断'` 直接匹配门禁文档，2026-12-01 v0.3.0 minor 发版（Actions run 46707984269）被 `m5-gate.md` 风险复核结论「三项显式未实测项……不阻断发版」误命中——子串匹配吃到了「不阻断」中的「阻断」，发版链在 Verify m-gate 步骤失败退出。改为「还原双重否定 → 剥单重否定 → `grep -c` 完整计数」三段式：先把「不能/不可/并非/不是 不阻断」还原为阻断（双重否定仍拦截），再剥掉否定表述（不/不会/不再/不应/不得/不构成/不视为/不算/无/未 + 阻断），「未实测且不阻断」的结论句不再误报；弃用 `grep -q`（命中即退会经 SIGPIPE 截断上游 sed，在 pipefail 下把「命中」翻成非零、跳过拒绝分支），`grep -c` 读完整输入，执行错误（rc≥2、计数为空、sed 报错）一律 fail-closed 拒绝发版。新增 `tools/tests/workflows/test_auto_release_mgate_check.rb`：从 workflow YAML 提取实际生效 pattern 与决策块，行为矩阵覆盖否定结论放行、双重否定拦截、真阻断拦截、>100KiB 首行真阻断拒绝（SIGPIPE 回归）、执行失败 fail-closed，并对 m4/m5-gate 两份真实门禁文档做 Ruby 复算 + 真 shell 双口径端到端回归，守卫被删或漂移即测试失败。(#421)
- **管理面 create 支持 needs_clarification：解析 missing_fields/clarify_by 并前置校验**（M5.3-WP2，[#414](https://github.com/ShiningRay/sebas/issues/414)）：`commitments.create` 的 `CREATE_STATES` 一直允许 `needs_clarification`，但既未解析 `missing_fields` / `clarify_by` 参数（硬编码为 `nil`），也未做前置校验——必然撞上 `commitments` 表的 CHECK 约束（missing_fields 非空且不等于 '[]'、clarify_by 非空），DB 异常穿透到 `handle` 外层（只 rescue `StoreError` / `ArgumentError`）后变成 **500**，管理面无法创建澄清态承诺，而该状态是 T02/T07 澄清补全流程的入口。修复：`create` 解析两字段并传给 `Draft`，新增 `param_strings` 保证形状非法即 400；`clarification_field_error` 前置校验——澄清态要求 `missing_fields` 非空且 `clarify_by` 为合法 RFC3339，非澄清态携带这两列一律 400（避免「有缺失字段却不在澄清态」的矛盾行）。spec 9 例覆盖成功回读与五类拒绝（缺 missing_fields / 空数组 / 缺 clarify_by / 坏时间 / 非澄清态误带），反向验证：把两字段改回 `nil` 后新用例立即报错，恢复后通过。全量 `crystal spec` 703 examples 0 failures、`./bin/ameba` 233 inspected 0 failures。(#414)
- **DevWatch 指纹改为逐字段比较，修复 mtime^size 位运算碰撞漏报变更**（[#401](https://github.com/ShiningRay/sebas/issues/401)）：`src/plugins/dev_watch.cr` 原用 `modification_time.to_unix_ms ^ size` 把两个维度压成单个 Int64 作为变更指纹，存在数学碰撞——因 `9 ^ 16 = 25`，mtime 相差 25ms 且 size 从 9 变到 16 时两次快照指纹完全相同，`changed` 判定「无变更」，改动被静默吞掉。`sebas plugin dev <dir>` 的重载提示因此会漏报，且 `plugin_lifecycle_spec.cr` 的 DevWatch 用例在 Windows CI 稳定失败（`detected.should be_true` got false），间歇阻断 main 必检。改为 `record Fingerprint, mtime_ms : Int64, size : Int64` 逐字段比较，碰撞消失。回归用例走真实 `snapshot` 路径断言两个维度独立可读；反向验证：把指纹改回 `mtime ^ size` 后该用例立即失败（`mtime_ms` 被污染），恢复后通过。(#401)
- **插件复杂化演进 P2：显式初始化生命周期动作、版本化缓存边界与性能分解测量**（M4x，[#26](https://github.com/ShiningRay/sebas/issues/26)）：`LIFECYCLE_ACTIONS` 扩至 `install/enable/disable/upgrade`（不进 `tool_actions`、不被 hook 隐式触发），新增 `LifecycleExecutor` 与 `PluginConfigLoader` 接入 `PluginService` 及 `sebas plugin` 生产入口（`install` 幂等、严格按已批准 capability 执行且失败不回滚安装，新增 `run-install` 重跑命令；`enable` 预检 `config_schema` 与宿主 driver、重复启用幂等且失败不激活；`disable` 尽力释放不阻断禁用并失效缓存；`activate`/`upgrade` 仅在版本升级时触发，先校能力批准与 enable 预检再进排空/检查点事务，失败保旧）；新增 `VersionedCacheStore`（按 `(plugin_id, active_version, config_digest, host_scope, key)` 隔离，禁止跨代误清，强制正 TTL/容量/单值上限，键分词与值形态双层拦截敏感上下文/prompt/凭据），经 `cache_store.{get,set,delete}` 接入 `GatewayPlugins` 并以真实插件配置驱动 `config_digest` 自动失效；`CallMetrics` 完整归口组装/启动/冷启动与加载/handler/capability RTT/收尾（含迟到帧审计与注册前崩溃）耗时，新增 `PluginBenchmark` 与 `sebas plugin bench` 基线对照测量命令；回写 `12-plugin-layer.md` §12.3/§12.10 并补注 `gate-results.md` B.7 消项。(#397)
- **M5 门禁记录与 v0.3.0 发版闸**（M5.4-WP1，[#77](https://github.com/ShiningRay/sebas/issues/77)）：新增 `docs/design/review/m5-gate.md`，承载 design.md §14 M5 九条验收逐条勾稽、M5.0/M5.4 两处期级门禁的独立文档、M5.1–M5.3 期内子门禁证据、B.3 五项与「调度四条」（`make format-check` + `make spec` 702 examples 0 failures + `make lint` 233 inspected 0 failures + `make release` 成功）、`check_docs` FAIL 0、`verify docs` 与 `verify anchors` 均通过。**冻结口径三条件齐备**：#70 属「Source 扩展 + 接口冻结断言」形态（`inject_reminder`/`inject_work` 全仓无生产调用方，主循环接线归 #4/#5），①门禁文档单列「未并入 admission」及影响面、②产品面显式标注双面覆盖（Today：`today.cr` 的 `ADMISSION_NOTICE` 常驻 `View#risks` 首位；提醒：`commitment_admin.cr` 的 `deliveries.list`/`checkpoints.list` 响应顶层 `channel_notices`，两处均经反向验证——移除后对应用例立即失败）、③记入 `design.md` §15.1 第 14 条。§15.1 条目编号顺延重排（原 14–23 → 15–24）。如实登记三项未实测项：真实 v0.2.0 生产库升级、管理面 API 端到端、`plugin_lifecycle_spec.cr:216` 已知 flake。结论 **M5 门禁 Go，v0.3.0 准予发版**。(#77)
- **修复 cron 归位回归 spec 硬编码 `2026-12-01 10:07Z` 致墙钟越过后全仓假红**（Refs [#75](https://github.com/ShiningRay/sebas/issues/75)）：`upsert_wake_schedule` 的 `ON CONFLICT(id) DO UPDATE` 不覆盖 `created_at`，原用例试图经 upsert 回写 `created_at=2026-12-01T10:00:00Z` 实际未生效，真实 UTC 时间越过 `2026-12-01 10:07Z` 后 `created_at > now` 使展开窗为空并触发 0 次。现改为基于持久化 `schedule_row.created_at` 动态计算下一 `*/5` 槽位 + 2 分钟作为扫描钟，彻底消除时间腐坏。
- **单源依赖迁移脚本归一 CRLF 换行并补迁 14 张漏迁卡**（Refs [#315](https://github.com/ShiningRay/sebas/issues/315)）：`tools/migrate_single_source_deps.rb` 的 `extract_automation` 与 `replace_automation_block` 改用 `SebasAgents::JsonBlock.normalize` 先归一 `\r\n`/`\r` 再匹配围栏，修复 #331 迁移时因 Windows 换行符静默跳过 14 张卡（含 M4x 全部 7 张 open 卡）的缺陷；补 `if __FILE__ == $PROGRAM_NAME` 守卫与 `tools/tests/process/test_migrate_single_source_deps.rb` 3 例 CRLF/CR/多块回归测试。
- **runner_wp5 后代进程清理用例的 watchdog 预算改为常量并放宽到 3000ms**（M5，[#368](https://github.com/ShiningRay/sebas/issues/368)）：该用例用 `global_timeout_ms: 400` 触发 watchdog，但同时要求子进程在超时前写出 `GRANDCHILD-PID` 诊断行——解释器冷启动（Windows 新二进制首跑、Defender 实时扫描）一旦超过 400ms，诊断行永不出现，用例退化成 `pid_line=nil` 假红。本机用包装脚本注入 600ms 启动延迟实测：预算 400ms → `diagnostics` 为空；预算 3000ms → 诊断行正常，树终止断言成立；issue 建议的「诊断行前置、不等请求」写法在 400ms 下同样拿不到，竞争在解释器启动而非脚本语句顺序。预算提为 `RunnerWp5Helpers::TIMEOUT_BUDGET_MS = 3_000_i64` 并由「迟到输出丢弃」用例共用（该用例 300ms 下同样可能赶不及消费 registered，会「通过但没测到」），新增 `elapsed < 10s` 断言确保仍是 watchdog 路径而非自然结束。反向验证：改回 400ms 后慢启动立即复现失败。(#368)
- **scope 覆盖探针改用门禁正则 + 问题消息带可粘贴建议**（M5，[#392](https://github.com/ShiningRay/sebas/issues/392)）：`check_card_metadata.rb` 的 `tools_tests_covered?` 原先只试固定样本 `tools/tests/x_test.rb`，把合法的域目录声明（`tools/tests/sebas_process/`）误判成「未覆盖测试」——#390 实测因此被判 `ok=false`，而 verify 的正则 `\Atools/(?:tests/[^/]+/)?test_[^/]*\.rb\z` 本来认可域目录。本次把该正则提为 `PathChecks::TOOLS_TEST_FILE` 常量，门禁自身与建卡期校验共用同一判据；覆盖判定改为用该正则判条目本身及其目录补全，`tools/`、`tools/tests/`、`tools/tests/<域>/`、`tools/test_x.rb` 均算覆盖，`tools/agents/lib/` 不算。问题与提示消息追加「可粘贴：[…]」完整 scope 数组（缺失项已存在时不重复追加），把漏声明 → 停摆 → 人工补 scope 的三次往返压成一次复制。(#392)
- **建卡期覆盖性校验接入主入口**（M5，[#384](https://github.com/ShiningRay/sebas/issues/384)）：#381 第 2 条交付的 `check_card_metadata.rb#check_scope_coverage` 只定义未接线——`run` 的 work_package 分支只调 `check_shape`/`check_kind`/`check_edges`，实际自检从不执行覆盖性规则，「改 src/ 未声明 spec/」仍能建卡。本次在 `check_shape` 之后补调用（先过 `legal_scope?`，避免非法 scope 让 `normalize` 上抛 `InvalidPlan` 把自检变成异常栈），并补走公开入口 `run` 的接线回归：原测试只 `send` 私有方法，规则算得对但没人调，全量测试因此全绿。实测移除接线后新用例失败、恢复后通过。(#384)
- **scope 两类条目语义与建卡期覆盖性校验**（M5，[#381](https://github.com/ShiningRay/sebas/issues/381)）：`Scope.normalize` 条目分两类——以 `/` 结尾为目录前缀（原语义向后兼容），不带 `/` 为单文件精确匹配（修复旧实现无条件补尾斜杠致「改声明内文件仍越界」的死配置）；匹配统一走 `covers?`（目录×目录前缀互含、文件×文件相等、文件×目录包含即冲突），`violations`/`conflict?`/`overlap_detail` 同源；`check_card_metadata.rb` 新增建卡期覆盖性校验——改 src/ 未声明 spec/、改 tools/ 未声明 tools/tests/ 报错（verify --pre 无豁免 blocker 的前置拦截），src/ 未声明 docs/ 与单文件条目降级为提示，主入口补 `$PROGRAM_NAME` 守卫供测试加载；三处文档同步（parallel-implementers §6.1、quickstart scope 预算节、scribe 建卡自检）。(#382)
- **承诺与提醒闭环 M5.3 落地：一句话捕获、管理面命令闭集、cron 归位回归锁、文档与端到端主线**（M5.3-WP1–WP4，[#76](https://github.com/ShiningRay/sebas/issues/76)）：一句话捕获（`src/orchestration/capture*.cr`，确定性中文文法五话术族；outcome 缺失即 Rejected 不入库；澄清态必带 missing_fields+clarify_by；T07 补全重判 + `clarify_complete!` 原子补全与 dormant→waiting_condition 矩阵边）——承诺与提醒管理面（`src/admin/commitment_admin.cr`，命令闭集 commitments/checkpoints/deliveries/today.*，IPC 读匿名写认证与 HTTP token 闸 401 双入口同一语义；状态迁移只经矩阵入口越权 409；snooze 必须形成新时间或条件）——cron 归位回归锁（`spec/orchestration/cron_wake_regression_spec.cr` 四例：无双调度/重启不丢/不漏不重/event_id 口径等价旧 cron:<wf>:<next_at_ms>）——端到端主线（`spec/orchestration/commitment_e2e_spec.cr`：创建→唤醒→提醒→静默→完成→关闭未来唤醒，迟到提醒为零）+ 文档落点注记（14-roadmap、06-session-memory §6.4、README）。(#378)
- **Today 视图与 Projection/WorkSession 投影、日终四操作与延期历史**（M5.2-WP4，[#72](https://github.com/ShiningRay/sebas/issues/72)）：迁移 v5 延期历史表 `commitment_transitions`（op 文法 complete/reschedule/narrow/to_inbox；前后状态/旧新计划时间/原因/操作时刻）；`day_end_operation!` 原子日终操作——同事务 guarded 状态迁移 + reschedule 改期 + 延期历史写入（崩溃不留「已迁移未记录」半状态），**改期唯一路径**：due_at 变更仅经 reschedule 操作，且显式拒绝 overdue（T25 口径：如改期则新开 Commitment——矩阵 overdue 自环 T26 续眠合法但改期语义在本层拒绝，不擅自延后硬期限）；`commitment_history(commitment_id)` 延期历史唯一读取接口（#74 today.view 消费，归属裁断：不得另实现取数口径）；新增 `src/orchestration/today.cr` 纯函数六段视图（当前事项/下一固定承诺——排除今日任务段避免同项两段重复/今日任务/Projection——不落外部日历、计划与实际分列 actual 首版 nil/WorkSession——与 Projection 分别查询首版空集，Pin 写路径归管理面/Inbox）；**容量缺口显式化**——超容量任务按 due_at 序可指认列出并附四操作选项（不静默超载、不自动改期），风险段列 overdue/at_risk。spec 9 例：六段取数、容量缺口、风险段、四操作各留一条可指认历史、改期唯一路径与越权拒绝，及四项 review 整改（to_inbox 后今日任务候选排除 Inbox 态、T29 退回 Inbox 状态边 ready/active/at_risk→dormant——语义文档 §3.2 同步补行、操作↔目标态配对校验防假收口、墙钟截止承诺 reschedule 冻结拒绝 due_wall/due_at 互斥 + 并发守卫含计划时间比较）。按卡面风险条款不交付 UI（渲染与命令接线归 #74）。(#363)
- **NotificationDelivery 状态机与渠道投递**（M5.2-WP3，[#71](https://github.com/ShiningRay/sebas/issues/71)）：迁移 v4 追加 `notification_deliveries.message_id` 列（渠道回执持久落点）；`DELIVERY_TRANSITIONS` 七态表（scheduled→sent/superseded/expired/unknown、sent/seen→seen/actioned、unknown→expired、终态无出边；**无 completed 态**——sent/seen/actioned 是 Delivery 状态不自动关闭 Commitment（§3.3），完成判定归评估器）+ `valid_delivery_transition?` 纯函数；`transition_delivery!` 前置表校验（不变式 1 触发器仍在 DB 级兜底防御直写；既有触发器用例口径同步更新——superseded→sent 由表前置拦截，拒绝语义不变）；`mark_delivery_sent!` scheduled→sent 同语句落 message_id/sent_at（接线 `ChannelAdapter#send`，卡面「落 message_id」）；重试与提醒预算——`consume_reminder_budget!` 将 reminder.escalate_budget 作剩余重试次数递减至 0；新增 `src/orchestration/delivery.cr`：`Delivery.decide` 纯函数裁决（adapter 缺失→unknown、成功→sent、失败且预算>0→retry、预算==0→expired）+ `Dispatcher`（adapter/now 显式注入；send 异常→unknown 不盲目重试（§6.4）；投递面不触碰 commitments 行——投递结果不污染承诺状态）。spec 6 例（假 adapter 注入）：七态判定与越权拒绝、成功落 message_id/sent_at、无 adapter 标 unknown、错误重试递减预算、耗尽 expired、sent→seen→actioned 确认链与终态越权拒绝；time-semantics-storage.md §6 补已发布版本序列注记。(#362)
- **统一 admission 注入入口：Source 扩展 reminder/work、旁路拒收与审计**（M5.2-WP2，[#70](https://github.com/ShiningRay/sebas/issues/70)）：调度面保留 source 文法（`RESERVED_SOURCES`/`INJECTABLE_SOURCES` 判定函数；渠道输入为动态 channel_type，保留值不得冒充）；Registry 新增 `inject_reminder`/`inject_work`/通用 `inject` 入口——提醒投递与工作输入与用户消息走同一 `Scheduler#admit`（同一批次聚合、同一字节预算 SealThenNew/Reject、同一去重与容量守卫，§5.4「通知与工作输入不得绕过统一 admission」）；非保留注入值冒充注入 fail-closed 拒绝并留 `admission.inject_rejected` 审计，注入成功留 `admission.inject` 条目（绕过入口的直写无该条目即审计差异，且撞批次状态守卫被拒）。按卡面范围约定主循环接线归 #4/#5（gateway_dispatch 调度轨已就绪），本包交付接口就绪 + 冻结断言；优先级与去重不复制实现。spec 5 例：同 admission 机制与字节预算、同源聚合同批、work 注入与 duplicate 去重、冒充拒收审计、旁路直写被拒与审计差异。(#361)
- **Checkpoint 评估器与静默策略**（M5.2-WP1，[#69](https://github.com/ShiningRay/sebas/issues/69)）：新增 `src/orchestration/evaluator.cr`——评估五选一（保持休眠/更新计划/提醒/请求审批/行动）+ 完成收口（commitments-calendar-integration.md §5.3 + §3.3 提醒纪律）；判定优先级：终态收口 > 暂候 > 无变化静默（同因 reason + 同上下文版本 + 同计划版本不重推）> 观察值直判 > 期限临近 > 新事实 > 兜底静默；上下文差异以显式字段快照比对为界（卡面风险条款：条件观察值走 met/failed/needs_user/plan_invalidated/ready_to_act 文法，不做语义 diff）；升级四条件（新事实=版本单调前进 / 不可逆期限临近=now ≥ due_at−prepare_window，首版整数秒、解析失败 fail-safe 不升级 / 计划失效 / 需用户决定）；met 仅 active/at_risk/overdue 直接收口，其余态转用户确认不越 §3.2 转移矩阵；Applier 副作用面——checkpoint 幂等写（确定性 id 同因同版本一行）、投递各投一次（同因同版本不重推，跨版本 supersede 更新原通知，不变式 1 读侧 guard + DB 触发器兜底）、完成收口取消未决提醒与未投递（迟到提醒为零）；store 扩展 insert_checkpoint?/pending_delivery_for/pending_reminders_for/cancel_reminder!。spec 10 例覆盖三验收条款（无变化连续三轮零投递、有变化按升级规则各投一次、完成后再到点无提醒）与三项 review 整改：期限跨入升级窗口不受静默去重抑制（「已提醒过」与「尚未进窗」分开，跨窗提醒一次后继续去重）、副作用先行 checkpoint 收尾（评估行反映真实投递结果，中途崩溃按下轮重放继续不假成功）、投递/提醒 id 纳入 plan_version（计划版本独立前进不被旧计划投递 id 抑制）。(#360)
- **Run 持久恢复与副作用幂等**（M5.1-WP4，[#68](https://github.com/ShiningRay/sebas/issues/68)）：新增 Run 恢复层（`src/orchestration/run_recovery.cr`，纯函数裁决，复用 intents/tasks/leases/memo 基座无新表）——中断 run 先分类再续跑：动作 memo 恢复态四分（无 memo=未开始、`done:`=已完成跳过、`failed:`=确定性失败、非终态值=中断，未知前缀从严按中断），Run 结果三态 Success/Failed/`outcome_unknown`；effectful（含未标注 replay，§7.3「未标注一律不重跑」）中断判 `outcome_unknown` 不自动重放——任务 result 写结构化标记（终态保护 guard UPDATE）+ 账本 `run.recover`/`run.outcome_unknown` 双留痕，走人工/下一检查点复核；safe 中断清态重跑收口；续跑段复用 tasks/leases 租约（他机持有即跳过不双续；逐动作 lease 心跳保活，失守即停）。动作执行权经 memo 原子认领（INSERT OR IGNORE 恰一胜）——租约过期接管/并发恢复竞态下恰一进程执行，effectful 认领失败 fail-closed 判 outcome_unknown；`failed:` memo 拒绝恢复重跑（消除 memo_replace(failed) 与 fail_task 间崩溃窗口的跨循环重复投递）。顺手修正 `execute_phases` 把 memo `running` 当完成静默跳过并推进 checkpoint 的缺陷（中断动作被吞成 done，改 fail-closed 不静默）；gateway 补装配 `Orchestration::Ledger`（原传 nil 生产不记账，§7.4 全记入口径）。spec 11 例：强杀重启同 Run 不重复投递副作用、effectful 禁续跑/safe 重跑裁决、租约互斥、memo 认领恰一胜、failed 拒重跑、outcome_unknown 终态保护与三态读回。(#350)
- **WakeSchedule/Occurrence 持久调度**（M5.1-WP3，[#67](https://github.com/ShiningRay/sebas/issues/67)）：迁移 v3 追加 `WAKE_SCHEMA_V3` 两表（time-semantics-storage.md §5 草案收尾两表；唯一偏差 `catch_up_policy` 列——验收②要求按策略补跑而草案无配置落点，趁 v3 未发布入列）；`TriggerManager` cron 从进程内 `@cron_jobs` 内存表（重启即丢）改为持久调度——workflow cron 表达式登记 `wake_schedules` 行（`sched:cron:<wf>` 幂等 upsert），扫描循环经 `Scheduler`（`src/orchestration/scheduler/persistent_scheduler.cr`）窗口展开 + 原子 claim 触发，event_id 形状与旧一致（`cron:<wf>:<slot 毫秒>`）；Occurrence 稳定身份 `schedule_id + slot`（`inst:<utc>` / 缺口实例 `gap:<wall>@<tz>`）重叠窗口重展开 INSERT OR IGNORE 去重（§4.4）；`once` 支持 wall: 墙钟 spec 经 `TimeSemantics.resolve_wall`——缺口落 invalid 行携恢复信息（§4.5）、歧义取 UTC 较早者（§2 口径②）；原子 claim（guarded UPDATE + 过期租约回收）跨连接恰一胜（验收①）；停机补跑三策略（验收②）：catch_up 逐条重放、coalesce 簇收敛为一条代表行（认领期 merge_due_siblings 合并兄弟）、skip 落 skipped 标记不唤醒；clock 全参数注入（验收③ 不漏不重）。顺手修正 `Cron.full_size` 恒等自比的潜在缺陷（DOM/DOW 双受限时 OR 分支永不可达）并公开 `Cron.matches?` 供批量展开复用。spec 8 例覆盖三项验收 + 边界回归（半分钟登记的整分边界行）。(#348)
- **承诺与提醒四表仓储**（M5.1-WP2，[#66](https://github.com/ShiningRay/sebas/issues/66)）：迁移 v2 追加 `COMMITMENTS_SCHEMA_V2`（store.cr DDL 唯一定义处，time-semantics-storage.md §5 草案前四表：commitments/checkpoints/reminders/notification_deliveries + 索引 + 触发器；wake_schedules/occurrences 留 M5.1-WP3）；不变式 1「同一意图最多一个未决通知」DB 级强制——`uq_deliveries_scheduled` 部分唯一索引快路径（scheduled 永远至多一条）+ 三个触发器（插入判定、已有替代者不得转未决、更新期同意图未决计数），sent/seen 的 supersedes 豁免由触发器表达；`needs_clarification` 必带非空 missing_fields 与 clarify_by、due_wall/due_tz 成对、墙钟与 UTC 互斥均 CHECK 约束；新增 `commitments_store.cr` 仓储：create/get/update/`transition_commitment!` 状态迁移单一入口（九态 from→to 合法对按语义契约 §3.2 转移矩阵判定，completed/cancelled 终态无出边，越权拒绝 + guarded UPDATE 双保险）/按时间窗唤醒查询（过滤 stale 锚与暂停行，UTC 排序键）/按 owner 列举/checkpoint 与 reminder 持久化/投递状态迁移与同事务替代（先置旧 superseded 再插新 supersedes=旧——快路径索引对 scheduled 无豁免，次序颠倒即撞唯一索引）。spec 9 例覆盖三项验收：并发插入第二条未决通知 DB 拒绝、completed→active 越权拒绝、needs_clarification 缺字段写不进去。(#347)
- **store schema 版本化与增量迁移**（M5.1-WP1，[#65](https://github.com/ShiningRay/sebas/issues/65)）：幂等建表 `SCHEMA.each` 改为「v1 基线快照 + 有序迁移列表」——新增 `SchemaMigrator`（`src/platform/store/schema_migrations.cr`），版本承载 SQLite `PRAGMA user_version`，启动时依序应用 `(当前版本, 列表尾]`；每版本严格单事务（逐条单语句执行 → 写新版本号 → COMMIT），任一步失败整体回滚——结构变更与版本号同事务原子，半途崩溃不留脏态、重启不重放已提交语句；新库直达最新，存量旧库（user_version=0）零手工动作升级（CREATE IF NOT EXISTS no-op、存量列补齐 ALTER 按需生效、duplicate column 幂等跳过），连续两次 migrate 幂等；版本列表 fail-closed 校验（正整数、严格升序且唯一；只追加，禁改已发布版本）。spec 7 例：新库直达最新、连续 migrate 幂等、重启不重放、存量 v1 库样本升级可重跑、注入失败点回滚且版本号不前进（DDL 与数据写入双验证）、user_version 写入随事务回滚撤销钉子、坏版本列拒绝且零副作用。(#346)
- **元数据单源化迁移收口审计**（M5，[#315](https://github.com/ShiningRay/sebas/issues/315)）：全仓只读复核——open 带 Automation 卡 59 张（51 work_package + 8 恰一 kind label），多 label / legacy kind / legacy depends_on / 非空 external 残留均为 0；policy 无 depends_on/gate:/external 活跃读取；七轮真实合并全走新队列与 main 必需检查等待器；live 分流复核（tracking/proposal 排除、#77 阻塞于在途 #334）；未验证项与复查方式入档（后续期边激活前跑 check_card_metadata 自检、assignee 双人并行未发生）。(#345)
- **per-coordinator 容量与显式身份、assignee 工作分区**（M5，[#315](https://github.com/ShiningRay/sebas/issues/315)）：容量只约束本 coordinator 的在途卡（本机 runs/ 记录为准），他机在途卡不占配额也不构成 invalid_plan；本 coordinator 超额 → wait（排队）；恢复自身在途优先于容量排队。写路径（claim/heartbeat/queue --apply 与 ref 锁凭据）必须显式 `SEBAS_COORDINATOR_ID`（同机 hostname 隐式分桶废除，缺失 fail-closed），id 须在 `.github/agents.yml` coordinators 有 `github_login` 映射（哈希新形态 + 字符串旧形态折叠；错误映射 fail-closed）；`next`/`plan` 候选按 assignee 分区（空=任何人可做，非空不含本 coordinator login 则排除，分区只作过滤不作认领锁）；Triager 的 MAINTAINER 硬编码废除，指派目标按映射解析（缺失回退 maintainers 首位）；保留租约凭据、scope 冲突预算与集中合并队列，无新增权限。同机双 coordinator 离线实测分区隔离、错误映射与缺 env fail-closed。(#344)
- **external 字段退场与后续期欠账清偿**（M5，[#315](https://github.com/ShiningRay/sebas/issues/315)）：#70 的 `external:8` 按实际引用迁移为真实前置 `blocked_by` #4/#5（写边专用端点并回读；automation 卡面残留 `depends_on`/`external` 全删，正文依赖声明同步）；`external` 非空残留判结构非法（空数组历史形态照常接受）；M6/M7/M8 欠账清偿——16 张卡（#78–#86、#92、#87–#90、#93、#138）补齐新形态 Automation order 与 kind label（#92/#93/#138 期父卡 kind:tracking），正文「依赖卡：」显式声明的真实前置写入 `blocked_by` 边并回读（#78←#91、#79←#65/#78、#80–#83 链、#84←#81/#82/#83、#85←#84、#86←#85/#270、#87←#92、#88←#87、#89←#88、#90←#88/#89）；外部条件 E.1-9 不建卡不伪造边，激活前由 Maintainer 确认（risks.md 同步完成条件）；新增建卡/更新自检 `tools/check_card_metadata.rb`（恰一个 kind、合法 order、external 残留、Proposal/人工卡分流、依赖写边回读双向核对）。(#343)
- **调度元数据单源化：依赖只认 blocked_by，kind 走互斥 label，删除正文对账**（M5，[#315](https://github.com/ShiningRay/sebas/issues/315)）：执行依赖唯一事实源改为 GitHub 原生 `blocked_by`（单卡上限 100，超限 fail-closed；依赖闭包/成环检测/独立小修判定/阻塞判读全部单源，跨期闭包按需补取的前置自带自己的边）；kind 由互斥 label 表达（`kind:design`/`kind:manual`/`kind:tracking`，无 label 即 work_package，多 label 判 invalid）；删除 `dependencies.rb` 正文解析约 190 行与 selection 启发式、471 行专用格式测试——正文任意编辑不改变调度；删除三方对账与 `depends_on`/`gate:`（残留声明判结构非法）；迁移期 `external` 数组为唯一声明并停止判定阻塞（#315/#332 迁移）；scope 缺省只限本卡不并行，在途缺 scope 不再冻结候选；写边走依赖专用端点并回读（`tools/migrate_single_source_deps.rb` 双读审计 168 张、对齐迁移 107 张、分叉 fail-closed 留 #332、幂等重跑）；`not_planned` UI/判定差异实证（UI 画勾仍阻塞，回归锁定）。(#342)
- **Evidence 迁移历史审计回填**（M5，[#313](https://github.com/ShiningRay/sebas/issues/313)）：权威设计文档新增 §9 实施审计——历史分布（81 张含 `json evidence` 块、open 仅误登记的 #162、closed 94 COMPLETED/0 NOT_PLANNED，无批量伪造关闭）、行为复核（#327 无 Evidence 解锁实测、macos 别名缺失触发的锁内 timeout 拦截实证 fail-closed、#336/#337/#338 三轮真实合并逐轮 green）、活跃引用面零残留、近八周质量基线（196 commit / revert 2 / 同 issue 多 PR 口径局限已注明）与「质量改善未验证」声明及复查方式、回滚补充（#328 后整体回退不再安全，回退需求应转为新串行点上修缺陷）。(#339)
- **Evidence 登记实现与信任入口清退**（M5，[#313](https://github.com/ShiningRay/sebas/issues/313)）：删除 `tools/evidence_register.rb`、`tools/evidence_register_twophase.rb`、`.github/workflows/evidence-register.yml`、`policy/evidence.rb` 与 `tools/tests/evidence/` 四个测试及 `test_gateway_source_ref.rb`；gateway 删除全仓评论索引（`issue_comment_index`/`ref_body`/`ref_author`/`resolve_authors`/`resolve_bodies`/`discover_records`，Proposal 裁决回读本就走 `fetch_ref` 直取）与快照的 `source_authors`/`gates`/`externals`/`trusted_bots`/`source_bodies` 字段；`trusted_bots` 键保留——verifier 摘要身份门（#312）仍消费，注释改为现役用途；path_checks 删除 `policy/evidence.rb` SOURCES 守卫；digest 机器评论判定只按 GitHub 身份；verify.yml 核验清单、ci.yml 注释、AGENTS.md 目录清单同步；含历史 Evidence 的 fixture 仍可作不可变文本读取但不影响任何调度/合并判定（test_evidence_gate 契约锁定）。(#338)
- **Evidence 退场的文档契约归档：三层证据体系权威设计文档与流程文档同步**（M5，[#313](https://github.com/ShiningRay/sebas/issues/313)）：新增 `docs/design/proposals/remove-evidence-state-machine.md`（accepted 状态：决议、安全依赖顺序、main 必需检查串行点、三层证据、保留约束、历史不可变边界、对原 Proposal 的四条勘误——阶段顺序被裁决替换、案例编号不充当实现清单、magpie 数量论据未采信、pre 门禁项已在 #326 删除——与逐包回滚边界）；implementer-loop/implementer/quickstart/merge-queue/verifier/maintainer/pr-gate/proposal-lifecycle/README 同步无 Evidence 口径（前置完成标准改原生语义、三层证据契约表、链上步骤 evidence→main_checks、`main CI 漏跑后的恢复`改写为等待器口径）；删除 `evidence-registration.md`（随登记 workflow 停用失效）；Proposal↔设计文档↔四个工作包回链完整。(#337)
- **Evidence 状态机退出阻塞链，合并队列串行点改为 main 必需检查等待器**（M5，[#313](https://github.com/ShiningRay/sebas/issues/313)）：前置完成只认 `state=CLOSED` 且 `state_reason=COMPLETED`（`not_planned` 冒充完成仍拒绝），依赖解锁、`verify merge --pre`、CLI 合并动作、`merge_queue`、`queue --auto` 与选卡器不再读取或写入 Evidence（历史 Evidence 块降级为不可变档案，`gate:`/`external:` 残留声明阻塞并提示迁移去向）；新增 `MainChecks` 纯判定等待器（green/pending/failed/timeout 四态全 fail-closed：分支保护必检清单 + commit check-runs 与 statuses，同名 context 两路都须通过且 check runs 认 `name`、statuses 认 `context`，同名多份运行先按绑定 App 筛选再按时间戳取最新（歧义只属于最大时间戳且可被唯一更新运行替换，无法定序保持未放行），check run 必须显式 `status=completed` 且结论成功（commit status 认 `state=success`），分支保护 App 绑定项只认该 App 的 check run（读取 REST 嵌套 `app.id`，不得由无来源 status 替代），检查集合分页收齐并以 `total_count` 对账防截断假绿，缺项超 30 分钟、结论失败/取消、commit 无法匹配、数据形状非法均停队给出人工恢复路径，等待起点取运行记录 `merged_at` 并以 commit committer date 兜底；macos 必检按 ci.yml 事件矩阵认 push 侧别名 `spec / macos-ci`（真机实测：分支保护名单为 PR 侧名，main push 落名不同，缺别名会永久超时）），`plan`/`queue` 经 `pending_main_checks` 只为确有待确认合并的记录抓取（常态零额外请求），合并成功后 `merge_commit`/`merged_at` 落运行记录（快照 `mergeCommit` 兜底）；锁内仓库级复核改用免缓存 `fetch_main_sha` 现读 tip；`evidence-register.yml` 触发守卫 `if: false` 停用（文件清退留待死代码包）。(#336)
- **CI build-relevant 判定改为 push 增量粒度，纯文档增量跳过矩阵**（M5，[#310](https://github.com/ShiningRay/sebas/issues/310)）：changes 任务检测逻辑抽到 `.github/scripts/changes_detect.sh`（行为矩阵单测 11 例：增量含 src 跑全量、增量仅 docs/CHANGELOG 跳过、基线不可用 fail-open、`.github/` 恒判 relevant），pull_request synchronize 用 `before..after` 两点 diff 另判 `code_incremental`，PR 级 `code` 保留原语义；spec×3+ameba 构建步门禁改为 `code == 'true' && code_incremental != 'false'`，changelog/docs-only 增量 push 跳过且 Skip 步占位置绿（分支保护不阻塞也不伪造）；消除「PR 含 src 后任何 push 都全量重跑」的粒度失效；增量纯文档 push 实测跳过 spec×3+ameba 全量重跑；跳过带守卫——上一构建相关 head 须已有成功 CI 记录，缺证（查无/未完成/被取消/base 已推进）一律仍跑全量（#335 review 两轮防必检假绿）。(#335)
- **CHANGELOG 改为 worker 随初始 PR 携带，合并队列从追加者改为核验者**（M5，[#309](https://github.com/ShiningRay/sebas/issues/309)）：worker 开 PR 时自带 `[Unreleased]` 条目变更，正文用 sebas-changelog marker 块声明同文条目；队列读 PR diff 的 CHANGELOG.md 增行只读核验（缺失 / 文本不一致 / 空块卡在 changelog 步由 worker 补提交，通过即落 merge），删除追加路径 `append_changelog!`/`append_entries` 与 `--changelog` 选项，不再写任何分支文件或主仓工作区；比对归一化全角括号 `（#N）`→`(#N)` 并吞括号前空白（修 #304 幂等失效）；`CHANGELOG.md` 为流程固定件不进 scope 预算（`Scope.without_shared_process_paths`）；#305 的写入缺口随设计移除消解。(#330)
- **受控多文件包（插件演进 P1）**（M4x，[#25](https://github.com/ShiningRay/sebas/issues/25)）：manifest 声明 `features: ["multi-file-v1"]` 后包根白名单扩展 `lib/**/*.rb`；静态 require_relative 闭包安装期校验（缺失/成环/越界/动态加载 fail-closed）；运行时宿主按闭包序内联、剥离 require_relative（mruby 无该语义）；lib/ 未声明特性与未知特性均拒绝；开发仓库 spec/、examples/ 不进包。(#25)
- **`.sebas-plugin` 包格式与插件生命周期产品化**（M3-WP6，[#18](https://github.com/ShiningRay/sebas/issues/18)）：ZIP 包白名单（manifest.json/plugin.rb/README.md，路径穿越/符号链接/大小写变体/额外套件拒绝）、压缩炸弹随解压流式限额、`installed/<id>/versions/` + `current.json` 原子版本指针与 `registry.json`、安装默认禁用（同版本异摘要拒绝、重复安装幂等）、升级只增版本不动指针且保留配置/数据（api 主版本不兼容拒绝、新增 capability 未批准不激活）、不兼容迁移关闸排空在途调用后取检查点（失败恢复检查点解封，不要求 activate）、被引用卸载 fail-closed、默认卸载保留配置/数据、purge 需显式确认；`sebas plugin validate/pack/dev/install/enable/disable/upgrade/activate/rollback/uninstall/list/get` 与管理面共用 PluginService。(#18)
- **合并队列自动触发（阶段 4）**（M4x-Parallel-WP4，[#222](https://github.com/ShiningRay/sebas/issues/222)）：`queue --auto` 在条件齐备（CI 全绿且 CLEAN、`verify merge --pre` 通过、终验结论为「通过」、Evidence 预登记就位）时自动推进合并链，沿用既有权限模型与合并锁；终验「有条件通过」（verifier 摘要 `unverified>0` 或摘要缺失）恒交 Maintainer；执行失败按 fail-closed 回退，同一张卡自动失败达 2 次停轮，人工成功一步重置；`.github/agents.yml` 新键 `auto_merge_enabled`（缺省 false，关停时行为与阶段 3 一致）；`plan` 输出追加 `merge_queue` 状态。(#222)
- **修复 Crash-recovery drill 编译在 CI 三平台失败**（[#308](https://github.com/ShiningRay/sebas/issues/308)）：drill 单文件编译子集缺 `plugins/capabilities` 显式 require，gateway_plugins 的类型注解引用未定义类型；补 require、加编译期守卫，release 构建另加 `--error-trace`。(#311)
- **应用根目录 `~/.sebas` / `SEBAS_HOME` 路径契约落地**（M5.0-WP3，[#278](https://github.com/ShiningRay/sebas/issues/278)）：默认配置 `<home>/config.yaml`、省略 `gateway.data_dir` 取 `<home>/data`；相对 `data_dir`/`persona_file`/`plugins.dir` 以实际配置文件目录为基准；空白 `SEBAS_HOME` 拒启；一个版本的旧布局受限回退（只警告不搬移文件）；热更新不重读 `SEBAS_HOME`、`data_dir` 变更 restart-required；POSIX 权限过宽只告警。(#304)
### Added
- **跨机 ref 锁：claim 写段原子互斥**（[#306](https://github.com/ShiningRay/sebas/issues/306)，recovery §4 实现口径更新）：
  - 以 GitHub git-ref 创建为 CAS 原语（`refs/locks/sebas/lease-<issue>` 逐卡、`refs/locks/sebas/merge` 全局）：
    并发 `POST /git/refs` 同名 ref 服务端恰一个 201、另一个 422——两个（跨机）coordinator 同时
    `claim` 同一张卡时不再双双通过租约预检，第二实例退出码 2 并输出持有者凭据。
  - claim / unclaim / mark-review / queue 的写段受锁保护；锁是命令级的（秒级），任务期所有权仍由
    租约凭据承担，F9 语义不动；dry-run 演练整体跳过锁。
  - 残锁接管：同机 pid 判死过宽限（30s）接管；异机过 TTL 接管；锁龄 ≥ TTL 时同机「存活 pid」也接管
    （Windows pid 回收护栏）。TTL 由 `.github/agents.yml` 新键 `lock_ttl_minutes` 设定（缺省 60 分钟，
    非法值 fail-closed）；释放先回读凭据，不删他人锁并上报。
  - claim 新增活状态复查：目标卡已 `status=In progress` 且无可对账本机认领时拒绝（旧式/手工认领不再可绕过）。
  - 写守卫新增 `:create_lock_commit` / `:create_ref` / `:delete_ref` 三条意图，ref 名限
    `refs/locks/sebas/` 前缀；测试 `tools/tests/process/test_ref_lock.rb`（含真双线程争锁）。
- **代码卡并行与合并队列**（M4x-Parallel-WP3，[#221](https://github.com/ShiningRay/sebas/issues/221)）：
  - 逐租约动作：`next`/`plan` 对每张在途卡分别求值（归属校验 → 失败检查/thread/BEHIND → wait → `merge_ready`），`wait` 不占算力、`needs:human` 只停本卡；`plan` 输出 `leases`。
  - scope 冲突预算生效：前缀互相包含即冲突，缺 scope 独占容量；`plan` 与 `claim` 同口径（`claim` 不再能绕过预算）。共享文件靠声明进 scope 进入预算。
  - 合并队列：`queue` 只读规划队首与链上步骤（`verify_pre → changelog → merge → evidence → release`），`queue --apply` 只推进一步「合并」；`gh pr merge --squash --match-head-commit` 绑定已核验 head，base 三次核对。
  - CHANGELOG 改由队列追加：PR 正文 marker 块携带条目，按 `(#PR)` 引用幂等识别；`scribe.md` §5 同步修订。
  - 写守卫新增 `:merge_pr` / `:update_branch` 两条独立意图，形态完整匹配才放行（多余参数如 `--admin` 一律拦）。
- **故障矩阵收敛与越界/心跳判据**（[#221](https://github.com/ShiningRay/sebas/issues/221) §5/§6，[#294](https://github.com/ShiningRay/sebas/pull/294)）：
  - F14 越界检测：`Scope.violations` 判 PR 变更文件是否落在租约 `scope` 内，越界即转 `needs_human`。
    - 缺清单、非数组、条目解析不出路径按**不可判定**处理（fail-closed），与 scope 无关——缺 scope 不能成为放过畸形输入的借口。
    - **租约缺 scope 不算越界**：那是认领侧的「独占容量」，若在越界侧再判一次，存量缺 scope 的租约就会永久 `needs_human`（既不许开新卡也不许合并已有 PR）。
    - 重命名同时查原路径与新路径；队列自有的 `CHANGELOG.md` 由 `Scope.without_queue_owned` 先行剔除，空路径条目不被剔除。
  - F5 心跳：`RunRecord#heartbeat!` / `#heartbeat_expired?`——缺 `last_heartbeat_at` 不判过期（兼容老记录），非法/空时间戳判过期；写入用 `O_CREAT|O_EXCL` 跨进程锁，活跃持有者跳过且不删锁，pid 已退出则接管（`ESRCH` 才算残留，`EPERM` 视为活跃）。
  - F15 合并中途崩溃：`reconcile_merging` 先于 settled 判定，逐条对账每条 `phase=merging` 记录。已合并且 base 明确为 main → `release_ready`；base 缺失/非 main → `invalid_plan`；PR 仍 open → 重走核验，但卡已 completed 时属矛盾态 → `invalid_plan`；已关闭未合并 → `invalid_plan`。
  - `release_ready` 动作写入 `role_prompts`、`implementer.md`、`implementer-loop.md`；`merge-queue.md` 新增故障矩阵覆盖表（F1–F15 逐条对到实现与测试，并说明 F13 为何不入表）。
  - 合并队列补 `update_branch` 步骤：BEHIND 的 PR 由队列同步 main，改 head 后强制重核验；
    合并准入收紧为 `merge_state_status=CLEAN`（DIRTY/BLOCKED/UNKNOWN 一律回 `verify_pre`）。
  - head 核验绑定：运行记录新增 `verified_head`，`queue --apply` 的 `verify_pre` 步骤跑
    `verify merge --pre` 并落记录；`update_branch` 与 CHANGELOG 追加改 head 后清空它。
  - F5 心跳落地：`claim --apply` 写首个心跳；新增 `heartbeat <issue> --apply --pid <pid>`
    子命令（锁内复核 lease_id/phase）；`Policy::Worker.state` 用「心跳过期 + 本机 pid 不存在」
    双证据判失联，跨机/缺 host/证据不足一律不自动接管。
  - `verifier_queue_depth` 改为「待核验的 `merge_ready` 数」，不再数 open PR。
- **CI 并发语义按事件区分**（[#221](https://github.com/ShiningRay/sebas/issues/221)）：`ci.yml` 的 `cancel-in-progress` 改为只在 `pull_request` 事件为 true。main 侧不再互相取消——被顶掉的 main CI 会让 Evidence 停在 `merged_into_main: false`、后继卡永久 blocked。理由与边界见 [pr-gate.md](docs/design/process/pr-gate.md)。
- **插件沙箱与 22 钩子（M3-WP5）**（[#17](https://github.com/ShiningRay/sebas/issues/17)）：
  - 钩子契约：§12.11 22 钩子闭集目录 + payload schema 机读权威（键集闭/枚举/可空/结构化错误/深度封顶；敏感 hook 需 manifest `hooks.sensitive`；`session.compact.after` 摘要文本属敏感；`task.end.error` 支持 object|null）。
  - 派发语义：gate/transform 同步链（deny fail-closed、替换重过 schema）、observe 隔离且异步派发（独立 fiber，慢插件不阻塞主流程——§12.11「可并发但不得阻塞」）、priority 稳定序、按 fiber 链隔离的递归深度、预算 outcome 化（链中耗尽判 deny；累计耗时后置复查时间维度；agent turn 级共享同一 Budget 实例，跨派发累计）、idempotency memo。
  - 宿主注入：22/22 全量接线（gateway/消息/Agent/LLM/工具/会话/记忆/任务八域；per-turn executor 与热更新路径同步刷新；插件面装配失败 all-or-nothing 归零并经 `config.reload` 结果的 `degraded` 维度体现；`message.received` 在持久去重通过后、路由前派发；`session.start` 以原子插入结果触发，并发首触不双发；工具异常转结构化结果后仍走 `tool.call.after`）。
  - runner 隔离：终态前置进程树清扫（POSIX pgrep 树遍历 + 调用级进程组长立组与组级 SIGKILL 兜收养态后代、失败区分「无后代/枚举失败」、pgrep 无匹配按空数组；Windows 调用级 Job Object FFI，终态先于诊断等待终止）、终态后有界帧校验（跨读取块行重组）、迟到输出时间/字节双预算排水（剩余预算施加到读取本身，后代持管道不悬挂）、OS 资源约束（POSIX ulimit 全成功才 exec（失败 exit 126 停启动留诊断）+ 包装前解释器可启动性检查保持装配错误语义；Windows Job 内存上限；生产装配经 `plugins.memory_mb/cpu_seconds` 配置承载）。
  - capability：双重白名单第二关 + scope 宿主注入 + 受控 memory.backend（幂等重放同 key 同 id，不重复副作用；幂等键由 task 重放身份与 plugin_id、内容指纹共同编码派生，检查与提交同临界区；驱动实例跨配置重载复用，gateway 进程生命周期内保留记录；最终字段提交前定形——标签过滤、条目与 after payload 同源；`memory.remember.before` 走 transform 派发使 `modify!` 生效）。
  - 压缩：SessionCompactor 接口与 CompactionRunner 协议（无生产压缩器，hook 语义先行；摘要唯一提交方=调用方 commit 回调，提交成功才派发 compact.after，重复归档幂等不重触发）。
  - DSL：`deny!`/`modify!`；manifest `hook_priorities`（向后兼容）。
- **流程工具容量配置化**（recovery §5 / Q3 前置片，[refs #221](https://github.com/ShiningRay/sebas/issues/221)；Maintainer 2026-11-27 指令提升）：
  - `capacity` 配置：`.github/agents.yml` 新增 `capacity` 键设定在途租约上限，缺键即 1（行为与单卡一致）；仅接受正整数，显式 null/浮点等非法值 fail-closed。
  - 路由与认领：快照承载 `capacity`；routing/claim/resume 判定按容量计数，超容量 invalid；容量内多卡的续做路由对准本地记录持有的卡。
  - 异机租约（F6）：容量未满时不阻塞新候选、不误续跑他人 PR；容量已满且在途卡缺本地记录时 routing 报 wait（占容量等待，不接管）——F7「无有效凭据」的判定需要租约评论事实，留在 claim 的租约预检做（对不上即 invalid_plan）。
  - `plan` 输出：新增 `capacity`（快照容量）与 `capacity_used`（在途卡数）。
  - 迁移窗口：v1 记录仍活动时有效容量钳回 1（Q10=B）；默认记录损坏不吞异常，命令 fail-closed 拒绝；`aborted` 遗留记录属认领未确认异常态，迁移拒绝自动搬迁（F3/F4 对账前置），不随迁移解除容量钳制。
  - 试点豁免：docs-only 双卡豁免仅在容量 1 时生效（试点上限两张语义不变）。
  - `plan` 追加 `capacity_limit`（同 `capacity`）——`used/limit` 并存便于观察背压；注意 `limit - used` 不等于可派活数（docs-only 试点豁免会让差值为 0 仍可认领）。
- **流程工具 per-issue 租约与运行记录迁移**（M4x-Parallel-WP2，[#220](https://github.com/ShiningRay/sebas/issues/220)）：`claim --apply` 发带 `<!-- sebas-lease -->` marker 的协调评论作租约凭据（comment id 即 lease_id，作者须 `.github/agents.yml` `coordinators:` 白名单；写入序 claiming→评论→标签+回读→claimed，失败按 lease_id 对账恢复不双开）；Automation 可选 `scope` 路径前缀预算（前缀互相包含即冲突，缺 scope 独占容量，本期容量恒 1 待命）；`.sebas-agent/run.json` 迁移至 `runs/<issue>.json` schema 2（非活动自动搬、活动 fail-closed 待人工、迁移期容量 1）；unclaim 释放租约先置 released（F12 幂等）。
- **流程工具 plan 子命令**（M4x-Parallel-WP1，[#218](https://github.com/ShiningRay/sebas/issues/218)）：`sebas-process plan` 只读多候选视图——与 `next` 同快照同策略同评估结果，输出全部就绪候选（`issue/title/order/scope_conflict/selected`，capacity 固定 1）、带枚举码的排除集（`depends_on_unmet/has_pr/needs_human/already_in_progress` 等）与 `verifier_queue_depth`（待验收 PR 数，验收背压可观察，[Proposal §7](docs/design/proposals/parallel-implementers.md)）；首选与 `next` 恒等，不改任何写行为。
- **M3-WP4 插件层产品化**：每动作裁剪 mruby 子进程 runner（合成 prelude+plugin.rb 程序、stdin 单行 request、NDJSON 帧协议、watchdog 超时 kill、崩溃隔离、结构化错误）；`on_action`/`on_hook` 声明式 DSL 与 `capability` 同步 host-call（帧字段闭集、manifest 双重授权、未声明/未注册/重复注册拒绝）；manifest fail-closed 校验（id/SemVer/api_version/钩子闭集/超时上限）；`plugins:` 配置段接入 gateway（`plugin.<id>.<action>` 进宿主工具面，生命周期动作不进）；沙箱解释器 gembox 扩展 `sebas_read` 与自研 `mruby-sebas-json`（`mruby-sandbox` workflow 构建发布 + 插件验收 spec 注解释器直跑）（[#16](https://github.com/ShiningRay/sebas/issues/16)）。
- **M4x Agent 分类与标签**：`AgentConfig` 新增 `category`/`tags`（词法 `[a-z0-9][a-z0-9-]*` 1..64，loader 先验后换逐条校验，重复标签报错不去重）；`AgentInstance` 首建时固化元数据（热更新不刷新存量实例，避免人格/标签漂移）；IPC 新增 `agents.list` 只读命令（读当前 `Config.agents` 真相源，按 id 字典序，未分类输出 JSON `null`）（[#261](https://github.com/ShiningRay/sebas/pull/261)）。
### Documentation
- #366 M5.5 Lesson 经验档案与规则固化：4 包 #369–#372 纳入 v0.3.0；`lesson` + `kind:manual` 不入选卡，`LESSONS.md` 只读索引，规则只落现有落点；不做自动计数或完成门禁。
- #349 M6.6 运行性能基线设计与排期：7 包 #351–#357；首批持久 admission 与 FakeProvider 突发/低频，后续恢复、容量扫描、fork/join；M6.4-WP1 发版前置同步更新。

## [0.2.0] - 2026-11-26
### Added
- **M3-WP7 Telegram 渠道扩展点定稿**：`CHANNEL_TYPES` 登记 `telegram`，配置 schema 新增
  `channels.telegram.accounts[]`（`bot_token` 必填、`api_base_url`/`token_ref` 可选，loader 逐条校验），
  绑定路由与账号解析自动生效；`InboundMessage` 补 `message_id`（尾置默认 nil，旧适配器零改动，
  回放路径随 JSON 保真）。适配器接线属 M8.1-WP3，接入前发送时查无适配器 fail-loud。
- `sebas version` / `--help` 首行带构建来源的 git 提交：输出 `sebas X.Y.Z (<git rev>)`。rev 由
  `src/version.cr` 的编译期宏**直接解析 `.git` 的 HEAD**取得（覆盖 packed-refs、detached、
  worktree、submodule、bare；不调用 git，故无 shell 与平台差异），无 `.git` 的构建可用
  `SEBAS_BUILD_REV` 注入，读不到时退化为 `unknown` 且不中断构建；`release verify` 冒烟校验
  同步接受带 rev 与不带 rev 两种形态。
- **M4x-Comm-WP1 message_agent 工具面接线**：`message_agent` 进 `agent_turn` 衰减工具面（受 `agent.tools.allow` 白名单约束，装配未接线时工具不可见）；
  防环上限改由 `gateway.collaboration.max_hops` 配置（默认 4，loader 校验 ≥ 1，热更新即生效）；hops 不再由模型自报——投递时按收方会话键落库链路跳数，
  下一跳从工具 ctx 继承，回执形如 `queued <delivery_id> hops=<n>`；inbox 按 `to_agent` 分片，收方只取本 agent 的消息（[#185](https://github.com/ShiningRay/sebas/pull/185)）。
- **流程工具 accept-proposal**：一条命令完成 Proposal 的 `accepted-design` 裁决（发公开评论、登记裁决证据、复用 `Triager.plan` 校验并落地状态标签）；`--milestone` 顺带记录排期意图，不替代 Scribe 拆 `plan` 工作包。默认 dry-run，`--apply` 才写 GitHub。
- **M4.1 fork/join 影分身最小闭环**：生产装配补齐与入队键一致性（[#135](https://github.com/ShiningRay/sebas/pull/135)）、expectations 表 + mode 判定器 +
  恢复扫描（[#136](https://github.com/ShiningRay/sebas/pull/136)）、fork 快照组装与分身执行体（[#150](https://github.com/ShiningRay/sebas/pull/150)）、JoinWriter 分层回写 + 四时机语义（[#152](https://github.com/ShiningRay/sebas/pull/152)）、
  fork/join 触发面与全链 e2e（[#153](https://github.com/ShiningRay/sebas/pull/153)）。
- **M4.2-WP1 能力衰减**：分身生效工具集 = 声明 ∩ 父 `tools.allow`；越界声明静默剔除并在回执列明，
  默认只读档不含写副作用工具与 secrets（[#168](https://github.com/ShiningRay/sebas/pull/168)）。
- **M4.2-WP2 副作用分级与 join 冲突处理**：`SideEffect` 四值（ReadOnly/FileWrite/NetWrite/Irreversible）
  承载副作用级、与审批 `Risk` 正交；`EffectsLedger` 随 `ToolContext` 收集并落成员任务 payload；
  Join 以文件指纹双基线判冲突，冲突进父裁决清单、join 侧不自动 merge（[#169](https://github.com/ShiningRay/sebas/pull/169)）。
- **会话调度**：持久 busy 队列 + per-session 调度（WP2，[`e2e51c8`](https://github.com/ShiningRay/sebas/commit/e2e51c8)）、debounce 批次策略——六类 seal 条件
  与分桶结构化批次（WP3，[#158](https://github.com/ShiningRay/sebas/pull/158)）。
- **Provider 适配层**：引入 `crystal_llm` 依赖（ruby_llm 的 Crystal 移植，走 `ShiningRay/crystal-llm`
  fork）与 `CrystalLLMProvider`；每实例复制独立 `CrystalLLM::Context`，多 agent 的 api_key/base_url 互不污染（[#157](https://github.com/ShiningRay/sebas/pull/157)）。
- **流程工具 sebas-process**：可执行 Agent 工具链与 Ruby 文档门禁（[#96](https://github.com/ShiningRay/sebas/pull/96)）、认领写远端锁并引导流程标签（[#99](https://github.com/ShiningRay/sebas/pull/99)）、
  元数据缺口可见化（[#118](https://github.com/ShiningRay/sebas/pull/118)）、以 trusted bot 身份自动登记 Evidence（[#117](https://github.com/ShiningRay/sebas/pull/117)）、两阶段 Evidence 登记解合并前死锁（[#127](https://github.com/ShiningRay/sebas/pull/127)）、
  确定性核验作 CI 第五项必检（[#128](https://github.com/ShiningRay/sebas/pull/128)）、Verifier 独立 job（[#129](https://github.com/ShiningRay/sebas/pull/129)）、路径联动/安全不变量/CWE 汇总三类检查（[#133](https://github.com/ShiningRay/sebas/pull/133)）。

### Changed
- **`subagent.ask` 自 DSL 白名单移除**（M4x-Comm-WP3）：白名单有、Engine 无执行分支且工具注册表
  无该工具，工作流会在 run 中途才以 `unknown tool` 失败（前序动作副作用已发生）。现在校验期即报
  `unknown tool`（fail-closed），且 `load_workflows` 注册前统一过 `Validator.validate`（此前生产
  装载从不校验，非法工作流注册成功、运行期才失败）；`SubagentManager` 构件保留待求助原语设计复用；
  「装配类验收须含生产可调用性与端到端可达证据」立为验收口径（implementer-loop §2.3 / roadmap §14），
  M3 门禁记录加补注不改原结论。
- 工作包 Automation 新增 `kind=design`：Scribe 设计细化卡不进 Implementer 选卡，也不计为元数据缺口；`tracking` / `manual` 语义不变。Implementer 选卡只认 `kind=work_package`。
- Gateway 的 `http.port` / `ipc.port` 接受 `0`（内核分配空闲端口，listen 后回写实际端口）；spec 统一改用随机端口，
  本机常驻 `sebas gateway` 或并行跑多个 spec 进程不再撞 18790/18791。
- Gateway 的调度适配与批次执行拆分为 `GatewayDispatch` module（[#165](https://github.com/ShiningRay/sebas/pull/165)）。
- 文档门禁体量口径扩为三项：物理行 ≤ 400、等效屏幕行 ≤ 400（100 列视口，CJK 记 2 列）、单行显示宽度 ≤ 400 列。`check_docs.rb` 此前只数换行符，长段落能绕过阈值；新增 `--display-columns` / `--max-line-columns` 选项，传 `0` 表示该项不设上限；`docs/design/review/` 存档豁免后两项。`read_lines` 改用 `lines(chomp: true)`，与 `verify docs` 的行数口径对齐（[#188](https://github.com/ShiningRay/sebas/pull/188)）。
- Verifier 与 Reviewer 合并为单一角色并真接入 checker（[#132](https://github.com/ShiningRay/sebas/pull/132)）。
- Ruby 版本钉至 3.4.13，守卫改从 `.ruby-version` 推导下限，不再写死常量（[#104](https://github.com/ShiningRay/sebas/pull/104)）。
### Fixed
- 工作包依赖节标题写成「依赖关系」这类变体时，`prose_dependencies` 返回 `nil`，正文与 `Automation.depends_on`、
  原生 `blocked_by` 的核对被整段跳过且不报警（看着绿灯，实际没校验）。现在 `kind=work_package` 遇到标题不合规
  直接判 `invalid_plan` 并列出变体标题；非工作包不查，变体节内无 `#N` 引用也不报，避免把说明文字误判成依赖声明。
- `sebas gateway` 启动失败时静默退出（无输出、退出码 1）。两处叠加：① 各模块日志常量写成
  `Sebas::Log.for("sebas.<layer>")`，在源 `sebas` 下再拼一层得到 `sebas.sebas.<layer>`，而 CLI 只绑定了
  `sebas` 这一个源，`Log::Builder#matches` 按整段前缀匹配，全部子源日志被静默丢弃（配置拒启、IMAP 连接失败、
  健康变化一概无输出）。现统一改为 `Sebas::Log.for("<layer>")`，绑定改为 `sebas,sebas.*`；② `-c` 未被识别为
  `--config` 的别名，传 `-c x.yaml` 时静默回退到 cwd 的 `config.yaml`。日志统一走 STDERR，`--config`/`-c`
  缺值时报错退出。回归用例 `spec/platform/cli/cli_spec.cr`。
- `.gitignore` 的 `main` 规则误伤 `agents/main/`（人格目录），改为 `/main` 只忽略仓库根的构建产物。
- email 渠道真机收发两处缺陷：① IMAP/SMTP 命令行原用 `IO#puts`（行尾裸 LF，RFC 3501 §2.2 / RFC 5321 §4.1.1.4
  要求 CRLF），Gmail/QQ/Outlook 的 IMAP 对 LF 命令行不响应直到读超时、QQ SMTP 对 LF 的 EHLO 直接 502；
  现统一 `print(line, "\r\n")`，并把正文裸 LF 归一为 CRLF 后再点填充（否则多行正文的行首点号漏填、DATA 分帧非法）。
  ② 收信游标 `last_uid` 硬编码 `"0"` 且是循环内局部变量——有历史邮件的邮箱会把整个 INBOX 逐封当新邮件重放并回信，
  重连后再次重放，且单批只取最老 10 封使新邮件永远排不上；现首连以 SELECT 的 `UIDNEXT - 1` 为基线跳过历史、
  游标提为进程内字段跨重连保留、`drain_inbox` 循环取批直到空。Gmail 实测：332 封历史的邮箱只投递新到的一封，
  重启静置 25s 零重放（Fixes #20）。
- email 收信五处健壮性补齐：① 游标与 `UIDVALIDITY` 绑定，服务端换 UID 命名空间后作废重建，
  而非沿用旧游标筛选新邮件（RFC 3501 §2.3.1.1）；② 每次连上后、进 IDLE 前先补收一次，避免
  「断线期间到信、重连后无新信」永久漏收（IDLE 只报状态变化，不重发已通报状态，RFC 2177）；
  ③ 过滤发件人为本账号的邮件——自投递/副本同步会让 agent 与自身无限对聊（真机实测出现
  连续自对聊累积）；④ SELECT 未返回 `UIDNEXT` 时不再退回 UID 0 取信（那会把历史整批重放），
  改为本次会话不投递并记 warn；⑤ `event_id` 纳入 `UIDVALIDITY`（`email:<账号>:<uidvalidity>:<uid>`），
  否则换命名空间后 UID 复用会撞 `intents.id` / `session_inputs.event_id` 主键，新邮件被当重复
  投递静默丢弃。重连退避改为可注入参数，便于测试。
- Crystal 最低版本由 `>= 1.19.0` 修正为 `>= 1.22.0`：`src/platform/keys/vault.cr` 用了 1.22 才进入 stdlib 的
  `OpenSSL::Cipher#gcm_tag`，旧下限会让本地构建报误导性的 `undefined method 'gcm_tag'`。`Makefile` 新增
  `crystal-version-check` 前置目标，低于下限立即失败并给出修法；所有编译/检查目标支持 `CRYSTAL=` 覆盖。
- `cli/gateway.cr` 补齐 fork 组件 require，修复三平台 release build 与 drill 编译（[#167](https://github.com/ShiningRay/sebas/pull/167)）。
- fork 常量引用补 `::Sebas` 全限定，修复 main release build（[#156](https://github.com/ShiningRay/sebas/pull/156)）。
- 调度准入按生效配置快照解析（[`96ae049`](https://github.com/ShiningRay/sebas/commit/96ae049)）、`admit_new_batch` 守卫路径显式 `DB::Rollback`（[`94f8798`](https://github.com/ShiningRay/sebas/commit/94f8798)）、
  容量拒绝日志升 error 以避免事件被静默丢弃（[`fef2a89`](https://github.com/ShiningRay/sebas/commit/fef2a89)）、按 code review 十三条加固准入/恢复/路径（[`be61096`](https://github.com/ShiningRay/sebas/commit/be61096)）。
- sebas-process 重试瞬时 GitHub API 失败（[#98](https://github.com/ShiningRay/sebas/pull/98)）、从真实 GitHub payload 解析 Automation 块（[#97](https://github.com/ShiningRay/sebas/pull/97)）、
  一次性关闭 [#106](https://github.com/ShiningRay/sebas/issues/106) 的五个流程缺口（[#112](https://github.com/ShiningRay/sebas/pull/112)）。

### Documentation
- `design.md` 按章拆为 `spec/` 与 `plan/`，新增索引与文档门禁（[#94](https://github.com/ShiningRay/sebas/pull/94)）。
- fork/join 影分身分析与 M4 计划（[#59](https://github.com/ShiningRay/sebas/pull/59)）、源码锚点重校（[#60](https://github.com/ShiningRay/sebas/pull/60)）。
- commitments 与日历集成提案（[#61](https://github.com/ShiningRay/sebas/pull/61)）、M5–M7 计划（[#62](https://github.com/ShiningRay/sebas/pull/62)）。
- M4.0-WP2 定稿吸收回写与失效引用修正（[#134](https://github.com/ShiningRay/sebas/pull/134)）、M8 渠道扩展（Slack + Telegram）提案与 WBS（[#137](https://github.com/ShiningRay/sebas/pull/137)）、
  Agent 分类与标签元数据模型提案（[#151](https://github.com/ShiningRay/sebas/pull/151)）、设计提案走 issue 治理（[#155](https://github.com/ShiningRay/sebas/pull/155)）。
- 多任务并行开发提案定稿候选：每卡独立租约与集中合并收口，附恢复、迁移与验证续篇（[#191](https://github.com/ShiningRay/sebas/pull/191)）。
- Gmail 路线裁决落盘（[#23](https://github.com/ShiningRay/sebas/issues/23)）：继续应用专用密码 + IMAP IDLE / SMTP，不迁 Gmail API；
  兜底轮询 5 分钟、假活判定、指数退避 5s→60s 与已知边界写入 §5.4，并给出切换 API 的六条触发条件；
  同步消除 plan 与 spec 各处的「待用户决策」残留。
- 流程工具验收报告（[#100](https://github.com/ShiningRay/sebas/pull/100)）、合并前门禁口径改为 `verify merge --pre`（[#119](https://github.com/ShiningRay/sebas/pull/119)）、
  LLM 语义核验可行性评估——结论不做（[#131](https://github.com/ShiningRay/sebas/pull/131)）。

### CI
- macOS runner 缺 `openssl@3`/`pkg-config` 时幂等自举安装（[#166](https://github.com/ShiningRay/sebas/pull/166)）、OpenSSL 定位排除无版本后缀软链（[#164](https://github.com/ShiningRay/sebas/pull/164)）。
- 新增 `.coderabbit.yaml` 注入仓库约定（[#120](https://github.com/ShiningRay/sebas/pull/120)）。

## [0.1.0] - 2026-11-19

首个公开版本。里程碑口径以 `README` 与 `docs/design/review/*-gate.md` 为准。

### Added
- **M0 单账号闭环**：email 账号接入（IMAP IDLE / SMTP）、agent 池、SQLite 持久层（intent/task/checkpoint）、
  基础工具执行器、NDJSON 管理面 TUI；强杀后从 checkpoint 续跑。
- **M1 多账号与热更新**：Account/Agent/Binding 三正交路由；企业微信、飞书/Lark 渠道；TokenProvider 与限流；
  凭据保护（AES-256-GCM 静态加密 + OS keyring/主密钥文件降级）；配置免重启热更新（先验后换 + Atomic 整根替换）。
- **M2 编排**：触发→条件→动作 DSL 解析与校验、持久工作流引擎、统一触发器（cron/事件/webhook/账号）、
  审批中心（fail-closed）、账本与预算熔断、lease、runs 视图（replay + audit）。
- **M3 协作与插件**：多 agent 协作与 `message_agent` 防环、subagent 信号量、mrb.cr 插件沙箱可行性预研与降级结论。
### Documentation
- 设计与开发计划：`docs/design/design.md`、`docs/design/development-plan.md`。
- 里程碑门禁证据：`docs/design/review/m0-gate.md
[0.3.0]: https://github.com/ShiningRay/sebas/releases/tag/v0.3.0
[0.4.0]: https://github.com/ShiningRay/sebas/releases/tag/v0.4.0
[0.5.0]: https://github.com/ShiningRay/sebas/releases/tag/v0.5.0
[0.6.0]: https://github.com/ShiningRay/sebas/releases/tag/v0.6.0
[0.8.0]: https://github.com/ShiningRay/sebas/releases/tag/v0.8.0
