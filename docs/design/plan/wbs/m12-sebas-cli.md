# development-plan M12.5 · Sebas CLI 双模命令行工具（10.5–15.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 MCP 能力面接入收尾](m12-mcp-client-wiring.md) ｜ [M12.2 webhook 安全](m12-webhook-ingress-security.md) ｜ [M12.3 email 入站规范化](m12-email-inbound-normalization.md)
> 契约：[sebas-cli-agent-facing.md](../../proposals/sebas-cli-agent-facing.md)；
> Proposal [#419](https://github.com/ShiningRay/sebas/issues/419) 于 2026-12-02 accepted-design，2026-12-21 按 Maintainer 指令改排 M12.5。
> 期子卡：[#1053](https://github.com/ShiningRay/sebas/issues/1053)；设计门：[#1054](https://github.com/ShiningRay/sebas/issues/1054)。

## 1. 范围与落地基线

M12.5 把 accepted #419 从「零工作包停在 M7」补回实现序列，交付统一走 IPC 的双模 CLI：
同一套命令服务人类（TTY 表格）与 Agent（JSON/稳定退出码/`--jq`/`--input`/有界事件/`sebas ipc`），
并补 P1 缺口与 P2 的 SKILL.md/doctor。不重定义已裁决设计；本子期不改 M12 标题与 active 主线。并发已入排的 M12.4 是 #1034 Agent 同僚发现与目标校验（五包 #1047–#1052），本子期按顺序排在其后，不重开也不修改其 `agents.list` 工具语义；CLI 只消费管理面命令。

**2026-12-27 WP0 #1054 在 `origin/main@965380cd` 复核的当前基线（取代 2026-12-21 旧表；旧表仅作历史）：**

| 范围 | 当前事实（2026-12-27） | 判定 |
|---|---|---|
| CLI 现入口 | WP1 #1055/PR #1265 核心、WP2 #1056/PR #1267 的 §4.1 39 条 P0 命令/13 组映射与有界事件、WP3 #1057/PR #1268 的 agents.get/agents.create CLI、accounts list 双模与 IPC error 可选 code 均已交付；旧命令入口保留 | P0/P1 已定项已交付；仅 messages.send（WP4）与 P2（WP5）未做 |
| 通用契约 | WP1 已交付 `--json`/`--pretty`/`--jq`（系统 jq 缺失退 2）/`--input <path\|->`/`--timeout`（默认 30s）/`--verbose` 脱敏、退出码 0–6、stderr 单行 JSON、`sebas ipc` 逃生门、发现/环境变量同源 | 已交付（WP1 #1055） |
| 底层 P0 IPC | `Service::Commands::REGISTRY` 当前 84 条表征基线（WP3 当时 80 条、合并 #1259 后 81；后续 M12.6 notices +2、M12.10 sessions.segments +1 至今 84）；P0 所需入口齐备；`accounts.list`/`agents.create`/`agents.get` 已存在；`config.reload` IPC 仍走既有直分派缺口（§8 #8） | 可包装基座已就绪；WP4 合入 `messages.send` 后预期基线 85（需同步 manifest/计数） |
| P1 | `agents.get`（WP3：单条与 list 同形、无凭据、未知 404 `not_found`）、`agents.create` CLI（WP3：映射 M10.5 实际字段，复用事务/回滚）、`accounts list` 双模（WP3：TTY TSV/非 TTY JSON、无 gateway 保留 offline 兜底）、IPC error 可选 `code`（WP3）已交付；`messages.send` 仍无实现，WP0 已定 A 方案待 WP4 #1058 | 仅 `messages.send` 待 WP4；12-02 后新增管理命令未升格一级（仍经 `sebas ipc`） |
| P2 | `docs/skills/` 与 `docs/skills/sebas-cli/SKILL.md`、`sebas doctor` 均不存在（待 WP5 #1059）；日志/用量/凭据清单/cron/memory 仍只是方向，不承诺 | 未做（待 WP5） |
| 前置裁决 | 2026-12-27 Maintainer 裁决 A：保留/可注入 source 加 cli，统一 Registry#inject；链接 <https://github.com/ShiningRay/sebas/issues/1054#issuecomment-8207218143>；§4.2/spec 09 已回写，WP4 前置解除；§4.1 认证列为 12-02 历史，当前单源 Commands.auth_required?（仅 sessions.list 匿名）；#1010 提案由 #1020–#1024 落地；config.reload 缺口留 §8 #8 | WP0 关账；WP4 按依赖推进 |

基线约束：契约 §4.1 所列命令名与 CLI 语义是承诺；12-02 后新增的工具/技能/Provider/Models/插件/workflow/
recovery/onboarding/bindings/processes/projections/MCP 等管理命令**不默认升格为一等子命令**，仍可经
`sebas ipc` 逃生门。是否纳入由 WP0 交回 Maintainer 裁决并重估本 WBS，不自行扩张。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #419 accepted-design | 已定稿（2026-12-02） | 原始裁决 Q1=A isatty、Q2=A 先落文档、Q3=A 系统 jq、Q4=A 可选幂等键、Q5=A 有界事件；不改写 |
| 既有 CLI 入口 | 已交付 | `help`/`version`/`gateway`/`tui`/`setup`/`plugin`/`crashwrite`/`mcp`/`accounts` 语义不得回归 |
| 管理命令基座 | 已交付（前序 M8–M11） | `Service::Commands`、IPC server、HTTP routes、TUI client 可复用；不建跨期代码边 |
| 系统 `jq`（Q3=A） | 运行时 | `--jq` 依赖 PATH 中 `jq`；缺失退出 2 并提示安装，不内嵌过滤器、不静默降级；开发与验收可用本机 jq 与缺失路径夹具 |
| #1054（WP0，kind:design） | 已完成（2026-12-27） | Maintainer 裁决 A（新增保留 source `cli` 入 `RESERVED_SOURCES`/`INJECTABLE_SOURCES`，统一 `Registry#inject`）；契约 §4.1/§4.2/§8、spec 09 `messages.send` 与 WBS 已回写；WP4 #1058 前置解除；不改 `src/`、不阻塞 WP1–WP3、WP5 |
| 真实 Agent harness / 原生跨平台终端 | 未作为外部前提 | 三平台 CI 与隔离 gateway e2e 可验；未在真实外部 harness/终端手按的项 WP6 如实标「未验证」，不得冒充 |

无外部服务前置。M12 在 M11 清零后才成为 active 主线；M12.4（#1034）先于 M12.5，全部子卡挂 M12，
不改变既有子期顺序，不与 M12.4 并发修改同一批共享文件。

## 3. 工作包

### M12.5-WP0 CLI 契约基线与 `messages.send` 准入裁决（kind:design，不计估时，#1054）

- 目标：用当前事实修正契约基线，交回并记录唯一未决的 P1 `messages.send` admission 选择。
- 范围：接受时的 12-02 认证列与现状差异注记（以当时命令单源为准，不回退旧匿名）；已交付/未交付清单
  回写；准备 A（新增保留 source）与 B（复用既有用户消息入口）两案的语义、幂等、审计与失败边界；由
  Maintainer 裁决并写进 §4.2/spec 09 `messages.send` 协议行。不同时裁决就替 Maintainer 选边。
- 交付物：契约基线注、Maintainer 裁决链接与 protocol 行；无代码。非目标：不改认证缺口、不重开设计。
- 验收：§8 第 1 项有明确结论或保持未决不认领；基线表与代码一致；不改其它命令语义。
- 设计卡不计实现估时、不进入 Implementer 选卡；WP4 原生 `blocked_by` 本卡。

  - 实施记录（2026-12-27，#1054）：Maintainer 裁决 **A**（[裁决评论](https://github.com/ShiningRay/sebas/issues/1054#issuecomment-8207218143)）：新增保留 source `cli`
    入 `RESERVED_SOURCES` 与 `INJECTABLE_SOURCES`（可注入保留值变为 `reminder`/`work`/`cli`），统一经 `Registry#inject`；
    `sender` 固定 `cli`，策略快照 `Policy.resolve_session(gateway.session, agent.session)`，幂等短窗内存缓存（TTL 300s/容量 1024/LRU，
    不新增持久表，重启清空）。回写 `docs/design/proposals/sebas-cli-agent-facing.md` §4.1/§4.2/§8 与头部修订记录、
    `docs/design/spec/09-admin-protocol.md` `messages.send` 协议行与行为口径（参数闭集/默认会话键/错误矩阵/幂等/审计/消费口径）、本 WBS；
    未改 `src/`、其它 proposal 或已定行为。基线按 `origin/main@965380cd` 实核：WP1 #1055/PR #1265、WP2 #1056/PR #1267、
    WP3 #1057/PR #1268 已交付；当前 `Commands::REGISTRY` 84 条（WP4 加 `messages.send` 后预期 85，需同步 manifest/计数）；
    `messages.send`（WP4 #1058）、`docs/skills/` 与 `doctor`（WP5 #1059）未实现；任务卡文字「68 条基线」等旧口径按当前实际 84 条记录；
    `config.reload` IPC 认证缺口保持 §8 #8 另项，未在本卡修改。

### M12.5-WP1 CLI 核心：配置发现、IPC 复用、双模输出与退出码（3–4.5 pd，#1055）

- 目标：交付 P0/P1 共用客户端骨架，一条命令只经 IPC，输出/退出码/错误/调试契约可用。
- 范围：`Config::PathContext`/`HomeResolver` 同源定位 config、data_dir、discovery；`SEBAS_HOME`/`SEBAS_DISCOVERY`/
  `SEBAS_TOKEN`/`NO_COLOR`；复用 `Admin::TUI::Client`（必要时加可选 token/可注入读取与超时，保持 TUI 调用兼容）；
  TTY/`--json`/`--pretty`/`--jq`（系统 jq 缺失退出 2）、`--input <path|->` 与具名 flag 优先级/冲突、
  `--timeout`（缺省 30s）、`--verbose` 脱敏帧、stderr 单行 JSON、退出码 0–6、未知命令候选、
  `sebas ipc <command> [--input] [--param]` 逃生门；旧入口回归。
- 交付物：CLI 公共模块/接口、核心与隔离 gateway e2e spec、redaction 断言、旧入口对照。
- 依赖：无本期前置。范围：`src/platform/cli/`、`src/admin/tui/client.cr`、`spec/platform/cli/`、`spec/admin/tui/`。
- 验收：WBS §6 E1–E4、E7–E8；不伪造成功、不泄漏 token/secret、不因缺 TERM/非 TTY 崩、`--input` 冲突显式拒绝。

  - 实现记录（2026-12-25，#1055）：新增 `src/platform/cli/cli_{errors,redactor,context,args,output,help,ipc,ipc_command}.cr`
    与 `src/admin/tui/client.cr` 可选 token/discovery_reader/connect_timeout/request_outcome；核心单测
    `spec/platform/cli/cli_core_spec.cr`、真实隔离 gateway + loopback fake IPC e2e `spec/platform/cli/cli_core_e2e_spec.cr`
    与 TUI Client 兼容 `spec/admin/tui/client_options_spec.cr`；`--jq` 依赖系统 jq（缺失 exit 2 不降级）。

### M12.5-WP2 P0 命令树：既有命令映射、写命令认证与有界事件订阅（3–4.5 pd，#1056）

- 目标：§4.1 的 `agents`/`templates`/`sessions`/`runs`/`approvals`/`commitments`/`today`/`checkpoints`/
  `deliveries`/`health`/`config`/`metrics`/`events` 全部落到真实 IPC；`fork`/`join` 仍只经 `sebas ipc`。
- 范围：逐项 §4.1 映射（含 sessions steer/get/queue、templates clone、commitments 读写、config scheduling、
  metrics scheduling）；认证按当时命令单源透传，不在 CLI 复制旧匿名表；`config.status` 按当前 IPC 实际
  占位载荷转述、不扩成新协议；`events.subscribe` 的 `--limit`/`--duration`/缺省 30s 与 NDJSON 流、
  断连退出 3；写失败不假成功；12-02 后新增管理命令不纳入一级树（经 `ipc`），旧 `accounts`/`mcp` 保持。
- 交付物：P0 命令模块、flag→payload 对照、读写与事件端到端 spec、无 token/缺参/服务端错误/未知对象用例。
- 依赖：WP1 #1055。范围：`src/platform/cli/`、`spec/platform/cli/`、`docs/`。
- 验收：§6 E5–E6、E9；每个 §4.1 命令有可执行映射与真实回执，事件有界，既有入口不回归。

  - 实现记录（2026-12-26，#1056）：新增 `src/platform/cli/cli_p0_{model,runner,catalog,events}.cr`（§4.1
    39 条命令/13 组 flag→payload 映射、复用 WP1 解析/输出/Transport、`--input` 冲突/必填/类型校验、认证透传
    服务端单源、`events.subscribe` 有界收口/NDJSON/断连退 3）；`cli.cr` 保留旧 `agents import` 并对
    `agents list` 走新树；未改 `src/admin/` 命令语义、既有业务 spec 与提案。新增映射/真实隔离 Gateway e2e/事件
    三份 spec；证据与未验证项见 `docs/design/review/m12.5-wp2-acceptance.md`。

### M12.5-WP3 P1 已定缺口：`agents.get`、`agents.create` CLI、`accounts` 双模与结构化错误码（1.5–2 pd，#1057）

- 目标：补齐不依赖 `messages.send` 裁决的 P1 项与 P1 错误码前置。
- 范围：新增 `agents.get` 命令（IPC 与 HTTP 走同一命令单源，返回 `agents.list` 同结构单条，无凭据；
  未知 id not_found）；`agents.create` CLI 包已交付 M10.5 IPC（参数映射实际字段，不重写事务/回滚）；
  `sebas accounts list` 接统一输出层（保留原入口，不新建 accounts.list IPC、不回显凭据）；
  IPC error 增可选稳定 `code` 字段并保留 `error` 兼容（P1 新命令必带；不扩大到认证协议/旧命令重写）。
- 交付物：命令/协议行、spec 与隔离 gateway e2e（成功、未知、无 token、参数错、热更新失败回滚）。
- 依赖：WP2 #1056。范围：`src/admin/`、`src/agents/`、`src/platform/cli/`、`spec/admin/`、`spec/agents/`、`spec/platform/cli/`、`docs/`。
- 验收：§6 E10 之 agents/accounts 与错误码部分；未知/失败不造成功，旧 IPC/HTTP 错误形状兼容新 code。
- 非目标：不实现 `messages.send`（WP4）、不改 M10.5 模板语义、不新增一等命令范围。

  - 实现记录（2026-12-26，#1057）：新增 `agents.get` 单源命令（`command_executors_flows`/`command_handlers/
    agents.cr`，registry 80 条（合并 #1259 后 81；当前 main `965380cd` 实核 84 条），返回 list 同形单条、无凭据、未知 404 `code=not_found`）；新增
    `src/platform/cli/cli_p1_catalog.cr` 扩展 `sebas agents get/create`（映射 M10.5 实际字段，复用 P0Runner，
    不复制事务/回滚）；`accounts_command.cr` 接 WP1 Output/Transport 实现 `accounts list` 双模（旧 TSV 保留）；
    `Result`/IPC error 增可选 `code`（P1 必带，旧命令按确定类别迁移；CLI ExitMapper 读 code；HTTP 形状不变、
    认证闸不改）；P0Catalog.commands 仍 39 条；新增 admin/CLI/e2e spec；证据与未验证项见
    `docs/design/review/m12.5-wp3-acceptance.md`。

### M12.5-WP4 P1 `messages.send`：可追溯准入与可选幂等键（1–1.5 pd，#1058）

- 目标：按 WP0 选定路径，交付 `sebas message send` 与其新 IPC，实现异步用户消息提交。
- 范围：新增 `messages.send` 单源命令/HTTP 路由与协议行（agent_id/text/可选 session_key/idempotency_key）；
  按 WP0 裁决 A 走新增保留 source `cli`（入 `RESERVED_SOURCES`/`INJECTABLE_SOURCES`，统一 `Registry#inject` 或固定 `inject_cli` 包装），
  **不得**把任意 source 直接传 `Registry#inject` 过门、不得直调 `scheduling.admit`/冒充渠道 source；
  保留来源/审计、权限和审批口径；提供 Idempotency-Key 时服务端短窗去重，重复同 payload 返回同一 intent、
  异 payload 冲突；缺键不自动生成；立即返回 intent/status，不等待 turn 完成、无副作用假成功。
- 交付物：handler/协议/迁移（如需）与 e2e；异步回执、幂等/冲突、来源校验失败、未知 agent、未认证、
  不重复投递与不泄正文的证据。
- 依赖：WP3 #1057 + WP0 #1054（已完成 2026-12-27，前置解除）。范围：`src/admin/`、`src/sessions/scheduling/`、
  `src/platform/cli/`、`src/platform/bus/`、对应 specs、`docs/`。
- 验收：§6 E10 之 messages 部分；契约 §4.2 与 spec 09 裁决（A 路径、异步 ACK、幂等/冲突、审计/脱敏、消费口径）逐项通过；不扩大 source 注入面。

  - 实施记录（2027-01-01，#1058）：`MessagesService`（`src/admin/service/messages.cr`）承载唯一语义——参数闭集
    （`agent_id`/`text`/`session_key`/`idempotency_key`，`type`/`id` 豁免）、错误矩阵（400 `invalid_request`/404
    `not_found`/409 `conflict`/501 `unavailable`）、幂等 Q4=A（进程内 `MessagesIdempotency`：作用域
    `(agent_id, 生效 session_key, idempotency_key)`、TTL 300s、容量 1024、LRU、比较 text 原文、仅成功 accepted
    入缓存、命中只写命令层审计 status=duplicate）与命令层账本（`run_id=message:<intent_id>`，payload 闭集
    agent_id/session_key/source/sender/intent_id/status，无正文）。`MessagesSendHandler`（POST
    `/api/v1/messages.send`，匿名=false）入 registry，基线 84→85（`commands_manifest_spec` 与
    `m12_3_email_fault`/M12.10 两 spec 计数同步）。调度面：`RESERVED_SOURCES`/`INJECTABLE_SOURCES` 增 `cli`
    （`webhook`/`collaboration`/`steer`/`notice` 仍不可注入），`Registry#inject_cli` 固定 source/sender=cli 经统一
    `inject`（`admission.inject` 审计沿用）。Gateway：`GatewayCliMessages#admit_cli_message`（归档/显式会话存在性
    与归属校验、缺省键 accepted 时 touch kind=user、失败不改结果）+ `process_cli_message`（intent 三明治、cli 来源
    用户转录、目标 agent turn、仅落会话转录、不调用外部渠道 `message.send`；task done 短路收口防重放重复）+
    `run_dispatch_batch`（默认批次按输入 `channel_type=cli` 分流，显式既有渠道会话同样不出站）+ `replay_unfinished`
    cli 分支（会话归属回查 envelope 行，无行回落 event_id agent 段派生缺省键）。CLI：`P1Catalog` 增 message 组
    `sebas message send <agent_id> --text <text> [--session-key <key>] [--idempotency-key <key>]`（`--agent-id`/
    `--input`/双模输出/退出码复用 WP1；P0Catalog 仍 39 条）。新增 specs：`spec/admin/messages_send_spec.cr`（注册/
    错误矩阵/admission 映射/payload 形状/幂等/审计闭集）、`spec/platform/cli/cli_message_send_spec.cr`（flag→payload
    映射/`--input`/冲突退 2/404→5）、`spec/platform/cli/gateway_cli_messages_spec.cr`（turn 链路/来源与隔离/显式会话
    与归档守卫/admission 审计/崩溃恢复）。gateway_dispatch.cr 为守 400 等效屏幕行将逐输入分流收进
    `run_dispatch_batch`（体量 366 物理/399 屏幕）。
    偏差：显式 `session_key` 指向内部系统会话（channel 段 notice/collaboration/hooks/subagent/fork 或 account 段
    hooks）按 400 `invalid_request` 拒绝——卡面文字只约束「合法五段且第二段等于 agent_id」，为落实「不改变原 kind/
    不冒充其渠道来源」并保证消费分支可达而收紧，已在此明示。缺省键此前已归档同样 409（spec 只列显式键场景，
    按归档会话不可写原则统一）。gateway_dispatch/gateway CLI 为守体量未加注释性长行。

### M12.5-WP5 P2 与回写：SKILL.md、`doctor`、契约与 CHANGELOG 同步（1–1.5 pd，#1059）

- 目标：交付 P2 的仓库内 SKILL.md 与客户端 `doctor`，并把实现状态/协议/计划/变更日志对齐。
- 范围：`docs/skills/sebas-cli/SKILL.md`（frontmatter name/description 触发词；开工检查、输出约定、
  退出码 0–6、环境变量、`--input -`、审批 `--by`、事件有界、常用操作与 references；不得声称未实现
  的命令或 P2 方向）；`sebas doctor` 客户端自检（discovery 可读/协议版本、握手、配置可读、token 可用
  性但不回显、gateway 可达性），分支退出码可判定且秘密不泄漏；回写契约状态/基线、spec/09 P0/P1 行、
  路线图/README/WBS/CHANGELOG 当前同步项。
- 交付物：SKILL.md 与 references、doctor 实现与 spec、文档回写 PR 证据。
- 依赖：WP4 #1058。范围：`src/platform/cli/`、`spec/platform/cli/`、`docs/`、`CHANGELOG.md`。
- 验收：§6 E11–E12 文档/doctor；帮助、SKILL.md 与实现一致；不把 logs/usage/secrets/cron/memory 方向
  或自动发布到 `~/.agents/skills/` 宣称已做。
- 非目标：不做 SKILL 自动安装、不新增 P2 协议命令、不改业务实现（发现缺口回退开卡）。

  - 实施记录（2027-01-01，#1059）：`DoctorCommand`（`src/platform/cli/doctor_command.cr`，cli.cr 顶层
    `when "doctor"` 分派 + CommandCatalog 帮助/handler 注册）——纯客户端五检查依序执行：config（复用
    `Context.resolve` 同源路径/.env/discovery 覆盖，失败退 3）、discovery（JSON 对象 + protocol/version
    与 `IPC::PROTOCOL/VERSION` 一致，退 3）、token（`SEBAS_TOKEN` 覆盖优先与 Transport 同语义，缺失退 4；
    只报存在与来源，不回显值）、gateway（discovery host/port TCP 可达，非 tcp 记 skipped，退 3）、
    handshake（`TUI::Client` hello/hello_ack，退 3）；首个失败后其余检查记 `skipped`，结果走 WP1 输出层
    （isatty 表格/`--json`/`--jq`），报告 `{ok, checks:[{name,ok,skipped,detail}]}`，检查失败不报 0。
    `docs/skills/sebas-cli/SKILL.md`（frontmatter `name: sebas-cli` + 触发词 description；开工检查/
    输出约定/必记约束（0–6 退出码、SEBAS_HOME/DISCOVERY/TOKEN/NO_COLOR、`--input -`、审批 `--by`、
    事件有界）/常用操作全部显式 `--json`；不写 logs/usage/secrets/cron/memory，不做自动安装）。新增
    specs：`spec/platform/cli/doctor_command_spec.cr`（4 例：help/未知选项 2、无 discovery 3+skipped 序、
    坏 JSON/协议不符 3/无 token 4/不可达 3、回显握手全过 0 且 token 值不落输出）、
    `spec/platform/cli/skill_md_spec.cr`（4 例：路径与 frontmatter、文中命令全部已注册（跳过 flag/
    占位符解析首词）、P2 方向不写成命令、必记约束条目齐备）。文档回写：契约修订记录/§4.2 基线注/
    §4.3 落地基线注、spec 09 P1 行补 `message` 组与 doctor 口径、roadmap 增 WP4/WP5 实现记录、
    CHANGELOG 同期条目。

### M12.5-WP6 独立验收：E1–E12、三平台与 v0.10.0 门禁（1–1.5 pd，#1060）
  - 实施记录（2027-01-01，#1060）：新增 `spec/acceptance/m12_5_cli_acceptance_spec.cr`
    （8 例，隔离真实 gateway + FakeProvider + 真实 `CLI.run`，无 Link 注解依赖）：E1 帮助全集
    与未知命令退 2 带候选；E5 P0 全部 39 条 ipc ∈ REGISTRY（85）∪ `legacy_dispatch` 帧表
    （验收期发现 `templates.*`/`sessions` 生命周期/`commitments`/`config.reload`/`system.health`
    等走 legacy 帧，断言据实修为双源路由快照）；E4 TTY 表格 vs 管道 JSON（TTY 无 `--json` 表格、
    显式 `--json` 强制 JSON）、`--jq`、`--input -` 冲突退 2；E7 退出码 0–6 逐项复现
    （6 用 ack-then-stall 服务器使命令读超时，黑洞 TCP 只到握手段=3 不适用）；E6 tokenless
    discovery 写命令退 4；E8 `--verbose` 打码 + `ipc system.health` ≡ `health`；E9 `--duration`
    有界；E10 CLI `message send` ACK/幂等/冲突 + `sessions read` 回读转录 + `agents get`
    无凭据；E11 doctor 网关在线全过 + SKILL.md 抽查。No-Go 七条负例未复现；
    `config.reload` 认证缺口按契约 §8 #8 单独记录不混同。验收记录
    `docs/design/review/m12.5-acceptance.md`（E1–E12 矩阵/未验证清单/判定）与
    m12-gate.md §15 索引；agents_d ubuntu 抖动配对实验定判与本卡无关，登记 #1321。
    未实测：真实外部 harness、真实终端原生行为、真实在线模型端到端、macOS 腿（暂停）。


- 目标：独立上下文核验 M12.5 全链，将结果与未实测项写入 `docs/design/review/m12-gate.md` 的 M12.5 段。
- 范围：真实隔离 gateway 上按 §6 E1–E12 复跑；独立检查退出码 0–6、TTY/管道/JSON/jq 缺失、`--input -`、
  有界事件、写命令认证/假成功、`sebas ipc` 认证边界、secret/token 脱敏、P0 全映射、P1 幂等/回滚、
  SKILL.md 不超卖、doctor 各分支、旧入口回归；对照矩阵与未验证清单；标准四条、三平台 CI、
  docs-check、verify docs/anchors。结论三级：阻断/应修/可留；不修实现缺陷。
- 交付物：验收记录、`m12-gate.md` M12.5 段、E1–E12 证据索引、未验证清单、发版前置核对。
- 依赖：WP5 #1059。范围：`spec/`、`docs/design/review/`、`docs/design/plan/`、`CHANGELOG.md`。
- 验收：E1–E12 逐项有证据或明确「未验证」；任一 No-Go 复现判阻断；WP6 未过不得打 v0.10.0 tag。

## 4. DAG 与开工三闸

```text
#1054（WP0，kind:design）──────────┐
                                     ▼
#1055（WP1）→ #1056（WP2）→ #1057（WP3）→ #1058（WP4）→ #1059（WP5）→ #1060（WP6，v0.10.0 发版）
```

- WP1 无前置；WP2←WP1；WP3←WP2；WP4←WP3 + WP0；WP5←WP4；WP6←WP5，全部 GitHub 原生 `blocked_by` 并回读。
- 期子卡 #1053 挂 Proposal #419；WP0–WP6 挂 #1053；#1054 仅 kind:design，不参与实现选卡、不计 pd。
- WP1 可先行；WP0 已于 2026-12-27 裁决 A 并完成回写，WP4 前置解除（仍按正常依赖/WP3 完成与流程认领）。五/六包串行避免共享 `cli.cr`、输出层、
  `Admin::Service` 命令面与协议 specs 的并发冲突。
- 外部依赖：系统 `jq` 缺失是预期参数错误路径（exit 2）；无外部服务前置。三平台 CI 可开发验证，真实外部
  Agent harness/原生终端未实测如实标未验证。不改变 M10/M11 主线，不提前占 active milestone。

## 5. 期级门禁与发版

- M12 已排 24 个实现包 / 40.5–65.0 pd（M12.4 Agent 同僚发现五包 #1047–#1052 与 M12.5 Sebas CLI 六包 10.5–15.5 pd；WP0 不计）；M12 清零（主期三包 + M12.2 五包 +
  M12.3 五包 + M12.4 五包 + M12.5 六包）并通过 `m12-gate.md` 各段后打 v0.10.0。
- 本子期硬约束：仅走 IPC；不直连 SQLite、不修改业务判定；读/写都遵守当时命令认证；secret/token 不回显；
  写/审批不假成功；退出码 0–6 无启发式伪造；事件有界 NDJSON；P1 幂等与回滚可复现；文档不超卖。
- 标准四条 + `ruby tools/check_docs.rb` FAIL=0 + verify docs/anchors + 三平台 CI；证据入
  `docs/design/review/m12-gate.md` 的 M12.5 段，未实测项单列。

## 6. 验收口径 E1–E12

| 编号 | 判据（由 WP6 独立复核） |
|---|---|
| E1 | 既有 `help`/`version`/`gateway`/`tui`/`setup`/`plugin`/`crashwrite`/`mcp`/`accounts` 行为与帮助不回归；未知命令不进已支持段 |
| E2 | discovery/config/data_dir 解析与 gateway 同一套路径；`SEBAS_HOME`/`SEBAS_DISCOVERY`/`SEBAS_TOKEN`/`NO_COLOR` 生效且不泄漏 token |
| E3 | 新命令只走 IPC，不直连 SQLite/HTTP；心跳/连接失败与握手失败可区分，缺 TERM/非 TTY 不崩 |
| E4 | TTY 表格、管道 JSON、`--json`、`--pretty`、`--jq`（缺 jq 退出 2 且不降级）、`--input <path|->`、同给具名 flag 的优先级/冲突与 `--timeout` 均符合契约 |
| E5 | 契约 §4.1 命令均有真实 IPC 映射、参数/flag 变换与可解析输出；不存在的命令不伪装成功 |
| E6 | 读/写认证按命令单源：无 token 写失败退出 4；不输出秘密；审批/日终/提交/配置写保持服务端语义且无假成功 |
| E7 | 退出码 0/1/2/3/4/5/6 各有可复现实例；stderr 为单行 JSON；不靠文案启发式伪造 5；未知命令 2 并给候选或无候选 |
| E8 | `--verbose` 打印帧往返但 token/secret 打码；`sebas ipc` 逃生门可读写且不走认证旁路；stdout 不被调试污染 |
| E9 | `events.subscribe` `--limit`、`--duration`、两者同用先到先收口、都缺省 30s、NDJSON 原样；断连退出 3 且保留已输出 |
| E10 | P1：`agents.get` 单条与 list 同形且无凭据；`agents.create` CLI 复用 M10.5 事务/回滚；`agents.get`/`messages.send` 带稳定 error `code`；`messages.send` 按 WP0 路径、异步 ACK、可选幂等键同 payload 同 intent、异 payload 冲突、缺键不补、失败不重复投递、不放宽 source 校验；`accounts list` 双模不回归 |
| E11 | `docs/skills/sebas-cli/SKILL.md` 存在于约定路径，frontmatter/退出码/命令示例与实际 `help` 一致，不声称未实现命令；`doctor` 各分支可判定且不回显秘密 |
| E12 | 独立验收证据覆盖 E1–E11 与标准四条、三平台 CI、docs-check、verify docs/anchors；未实测项如实列，不编造；`m12-gate.md` M12.5 段齐全 |

## 7. 风险

- **契约年代**：12-02 后的认证收紧、M10.5 模板语义、命令数量增长会导致旧表误导；WP0/基线注与当时单源为准。
- **路径/终端差异**：TTY 检测、`~/.sebas`、Windows 文件/终端行为与 Linux/macOS 不同，三平台 CI 与隔离实例证据必需；真实终端手按/harness 未测须标明，不以单测冒充。
- **jq 外部依赖**：系统无 jq 是明确失败路径而非安装器；不得内嵌/静默降级。
- **P1 安全面**：`messages.send` 不得成为任意 source 注入；对 `Registry#inject` 的保留集合（`cli` 入 `RESERVED_SOURCES`/`INJECTABLE_SOURCES`）、幂等去重存储（进程内有界内存缓存，不新增持久表）、审计范围必须按 WP0 明文实现，不自行扩大。
- **文档漂移**：SKILL.md、帮助与命令实现同 PR/同期回写；不把 P2 未承诺项和 12-02 后新增命令写成已交付。
- **并发冲突**：WP1–WP5 共享 `src/platform/cli/` 与 specs，按 WP 串行；不要因并行抢跑合并同一输出/协议文件。
