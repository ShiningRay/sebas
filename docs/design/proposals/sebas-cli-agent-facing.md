# Sebas CLI：人类与 Agent 双模命令行工具（Proposal）

> 状态：**accepted**（2026-12-02 定稿）；2026-12-21 按 Maintainer 指令由 M7 改排 **M12.5 · v0.10.0**；实现进度以 [#419](https://github.com/ShiningRay/sebas/issues/419) 与期子卡 [#1053](https://github.com/ShiningRay/sebas/issues/1053) 的工作包为准。
> 裁决：[Maintainer 2026-12-02 accepted-design 与 M7 排期](https://github.com/ShiningRay/sebas/issues/419#issuecomment-7330287249)；原始指令见[「通过，排M7」](https://github.com/ShiningRay/sebas/issues/419#issuecomment-7330221545)。
> 修订记录：2026-12-02 初稿（draft）；同日按 Triager 研判修正传输层、P0 命令面与环境变量命名，并落地 Q1–Q5 裁决；
> 2026-12-21 排期修订：按 Maintainer 指令改排 M12.5，补落地基线与认证/M10.5 事实注（不改行为裁决，工作包见 WBS [#1053](https://github.com/ShiningRay/sebas/issues/1053)）；
> 2026-12-27 WP0 [#1054](https://github.com/ShiningRay/sebas/issues/1054) 按 Maintainer 裁决 A 定案 `messages.send` admission（新增保留 source `cli`，统一 `Registry#inject`），并回写 WP1–WP3 已交付基线与 WP4/WP5 未实现事实（协议细节以 spec 09 为准）；
> 2027-01-01 WP4 [#1058](https://github.com/ShiningRay/sebas/issues/1058) 交付 `messages.send`（A 路径）：`Registry#inject_cli`、命令层幂等短窗、CLI `sebas message send`，REGISTRY 基线 84→85（manifest/计数同步）；
> 同日 WP5 [#1059](https://github.com/ShiningRay/sebas/issues/1059) 交付 P2：仓库内 `docs/skills/sebas-cli/SKILL.md`（frontmatter 触发词，只写已实现命令）与 `sebas doctor` 客户端自检；logs/usage/secrets/cron/memory 仍只是方向。
> 关联：
>
> - [src/platform/cli/cli.cr](../../../src/platform/cli/cli.cr)（现行 CLI 骨架）
> - [src/admin/ipc/server.cr](../../../src/admin/ipc/server.cr)（IPC 命令面）
> - [src/admin/ipc/protocol.cr](../../../src/admin/ipc/protocol.cr)（帧与握手）
> - [src/admin/tui/client.cr](../../../src/admin/tui/client.cr)（既有 IPC 客户端）
> - [spec/09-admin-protocol.md](../spec/09-admin-protocol.md)（管理面协议）
> - [agent-category-tags.md](agent-category-tags.md)（`agents.list` 字段来源）
> 本文职责：定义 CLI 的目标、边界、传输与发现、输出与退出码契约、命令树与 IPC 帧映射、SKILL.md 形态。工作包拆分由 Maintainer 另行指令，不写进本文。

## 1. 背景与问题

现行 CLI（[cli.cr](../../../src/platform/cli/cli.cr)）只分发 `help` / `version` / `gateway` / `plugin` / `crashwrite`，
帮助文本同口径，其中 `crashwrite` 是强杀演练辅助。由此产生两个缺口：

1. **人类管理员**无法在命令行列出 Agent、查看会话、发送消息、处理审批，只能裸调 HTTP 或 IPC。
2. **其他 Agent 工具**（Claude Code、Codex、OpenClaw、Hermes 等）无法把 Sebas 当标准化外部工具调用——
   没有可发现、可解析、退出码稳定的命令行面。

参照生态：`gh` 以 `--json` / `--jq` / `--template`、固定退出码与 `gh api` 逃生门成为 Agent 常用工具；
Hermes 的 `hermes_cli/subcommands/` 覆盖会话、记忆、调度、渠道、插件、安全、运维全功能面；
OpenClaw 以 CLI 作为 Agent 间通讯入口之一。Sebas 作为多账号可编排平台，CLI 是被调用的基础设施，不是配件。

## 2. 目标与非目标

### 2.1 目标

- **双模**：同一套命令同时服务人类（表格）与 Agent（JSON、稳定字段、固定退出码、SKILL.md 发现）。
- **功能面完整**：P0 覆盖既有 IPC 命令；P1 补齐管理面缺口（消息发送、Agent 详情/创建、账号列表）。
- **架构一致**：CLI 只做 IPC 客户端，不直连 SQLite，不复制 TUI/HTTP 的业务判定。
- **可诊断**：`--verbose` 输出帧往返；错误统一走 stderr JSON。

### 2.2 非目标

- 不实现 TUI、Web 管理面，不改 TUI/HTTP 的既有行为。
- 不把 `sebas plugin` 迁入新命令树，插件生命周期保持现入口。
- 不实现 GraphQL、shell completion、包管理器式插件市场。
- 不新增协议语义；CLI 是 `spec/09-admin-protocol.md` 的消费方，不另立事实源。
- 不做跨 gateway、跨主机的批量编排（多机协作由既有协调流程承担）。

## 3. 架构决策

### 3.1 只走 IPC

CLI 统一连接 gateway 的 IPC 服务，不直连 SQLite。理由：热更新后 CLI 立刻读到新配置；
写命令的 token 认证与 IPC 同源；不产生第二个状态源。

### 3.2 传输与发现（按实现修正）

现行 IPC **不是 UNIX socket**：服务端用 `TCPServer` 绑定回环，构造期拒绝非回环地址；
地址与 token 写入 `<data_dir>/ipc/discovery.json`（字段 `protocol` / `version` / `transport` / `host` / `port` / `token`）。
因此：

- **三平台同构**：POSIX 与 Windows 都走 TCP 回环 + token，不存在「Windows 回退方案」待批准的问题。
- **不新增 `SEBAS_SOCKET`**：该名字会误导成 unix 路径。改用 `SEBAS_DISCOVERY` 指向 discovery 文件。
- **复用 `Admin::TUI::Client`**：它已实现 discovery 读取、hello 握手、按 id 匹配响应、原始行读取与超时。
  CLI 在其上加命令分派与输出层，**不另写握手**。
- `data_dir` 由配置决定（省略 `gateway.data_dir` 时取 `<home>/data`，见 [sebas-home.md](sebas-home.md)），
  CLI 必须用与 gateway 相同的路径解析规则定位 discovery，不得自行拼 `~/.sebas/ipc`。

### 3.3 输出模式（Q1=A）

按 `isatty` 自动切换，与 `gh` 同款：

| 场景 | 默认输出 | 显式覆盖 |
|---|---|---|
| stdout 是 TTY | 人读表格 | `--json` 强制 JSON |
| stdout 不是 TTY（管道、Agent 调用） | JSON | `--pretty` 强制表格 |
| 带 `--jq` | JSON，经过滤器后输出 | — |
| `--verbose` | 正常输出 + stderr 打印请求/响应帧 | — |

JSON 字段直接取 IPC 响应 payload，不重命名、不裁剪；新增字段不算破坏性变更。
表格模式只做人读渲染，不承诺列宽与颜色；颜色在非 TTY 或 `NO_COLOR` 下关闭。

### 3.4 退出码（固定语义）

| 码 | 含义 | 触发条件 |
|---|---|---|
| 0 | 成功 | IPC `ok=true` |
| 1 | IPC 返回错误 | `ok=false` 且不属于下列更具体类别 |
| 2 | 参数错误 | 缺必填参数、互斥 flag 冲突、`--input` JSON 非法 |
| 3 | 连接失败 | discovery 文件缺失/非法、`ECONNREFUSED`、握手失败 |
| 4 | 鉴权失败 | 写命令在未认证连接上被拒，或 token 不匹配 |
| 5 | 资源未找到 | CLI 可判定的不存在：discovery 指向的端口无服务时**不**算此码；仅限 IPC 明确回 not found 的命令语义 |
| 6 | 超时 | 单命令响应超时（默认 30s，`--timeout` 可调） |

**错误码分类的现状边界（必须如实实现）**：IPC 错误响应只有 `ok=false` 与字符串 `error`，没有结构化错误码。
P0 因此**不做启发式字符串匹配**：除「未认证」与「连接失败」两类可由客户端状态判定外，其余 `ok=false` 一律归 1。
退出码 5/6 的可用条件：

- 6（超时）由客户端计时器判定，P0 即可用。
- 5（未找到）需**显式登记**的映射表（命令 + 已知错误文案 → 5），随命令逐条添加；未登记文案一律归 1。
- P1 给 IPC 响应补 `code` 字段后，映射表可退役，改为读结构化码。

不得为了让退出码好看而模糊匹配错误文案。

错误输出到 stderr，单行 JSON：

```json
{"error":"run not found","exit":1,"command":"runs.get","detail":""}
```

### 3.5 环境变量

| 变量 | 含义 | 缺省 |
|---|---|---|
| `SEBAS_HOME` | 应用根 | `~/.sebas` |
| `SEBAS_DISCOVERY` | discovery.json 路径 | 按 `SEBAS_HOME` 与配置解析出的 `data_dir` 推导 |
| `SEBAS_TOKEN` | 覆盖 discovery 中的 token | 读 discovery.json（需给 `Admin::TUI::Client` 加可选 token 参数，属 P0 小改） |
| `NO_COLOR` | 关闭表格颜色 | 未设置 |

`SEBAS_CONFIG` **不引入**：现行 `gateway` 子命令用 `--config` / `-c`，配置文件路径已由
[cli.cr](../../../src/platform/cli/cli.cr) 的既有参数契约承担；再加同名环境变量会制造第二优先级。

HTTP 管理面（`SEBAS_HTTP_URL` / `SEBAS_HTTP_TOKEN`）**P0 不引入**：CLI 只走 IPC，
避免两套 token 与两套错误语义。需要 HTTP-only 命令（如 `accounts.list`）时按 P1 先补 IPC 命令，
而不是给 CLI 加第二传输。

### 3.6 输入

- 具名 flag：`--text`、`--session-key`、`--payload` 等，逐命令定义。
- `--input <path>` / `--input -`：从文件或 stdin 读 JSON body，字段与 IPC 帧同名字段一致（对齐 `gh --input`）。
- 同一命令同时给具名 flag 与 `--input` 时，`--input` 优先且冲突字段报参数错误（不静默合并）。

### 3.7 逃生门

```
sebas ipc <command> [--input <path|->] [--param key=value ...]
```

直接构造 IPC 帧，不做业务层校验；响应原样输出。用于新命令先行验证与故障排查。
写命令经逃生门仍需 token；`--param` 与 `--input` 同时出现时按 §3.6 的冲突规则处理。

## 4. 命令树与 IPC 映射

### 4.1 P0：既有 IPC 命令的包装

只包装 `dispatch` 已存在的命令。**不存在的命令不得出现在 P0**：`agents.get` / `agents.clone` 当前没有 IPC 实现，
归入 P1；`templates.clone` 才是现有克隆入口。

> 落地基线注（2026-12-27 WP0 #1054 复核 `origin/main@965380cd`）：本表的「匿名/写」认证列保留为
> 2026-12-02 历史现状，不作实现依据。2026-12-16 起除 `sessions.list` 外需 token；M10.1（#1010 提案，实现
> #1020–#1024）命令/认证/IPC/HTTP 单源已落地（`Service::Commands::REGISTRY` 与 `Commands.auth_required?`），当前表征基线 85 条（WP4 #1058 合入 `messages.send` 后）；
> CLI 认证按服务端单源透传，不恢复本表历史匿名口径。`config.reload` 的既有 IPC 认证缺口仍按 §8 第 8 项另项，
> 不在本期顺手改。WP1 #1055/PR #1265（CLI 核心：发现/输出/退出码 0–6/`--input`/`--jq`/`--timeout`/`--verbose`/`sebas ipc`）、
> WP2 #1056/PR #1267（§4.1 的 39 条 P0 命令/13 组映射与有界 `events.subscribe`，旧 `accounts`/`mcp`/`agents import` 保留）、
> WP3 #1057/PR #1268（`agents.get` IPC、`agents.create` CLI、`accounts list` 双模、IPC error 可选 `code`）均已交付；
> 2026-12-02 后新增管理命令默认仍经 `sebas ipc`，未纳入本表；`fork`/`join` 仍只经逃生门。

| CLI | IPC 帧 | 认证 |
|---|---|---|
| `sebas agents list` | `agents.list` | 匿名 |
| `sebas templates list` | `templates.list` | 匿名 |
| `sebas templates clone <template> <new_id> [--persona-patch <text>]` | `templates.clone` | 写 |
| `sebas sessions list` | `sessions.list` | 匿名 |
| `sebas sessions read <session_key>` | `sessions.read` | 匿名 |
| `sebas sessions steer <session_key> --payload <text> [--turn-id <id>] [--generation <n>]` | `sessions.steer` | 写 |
| `sebas sessions steer get <session_key>` | `sessions.steer.get` | 匿名 |
| `sebas sessions lifecycle [--status <status>]` | `sessions.lifecycle` | 匿名 |
| `sebas sessions dormant [--older-than-days <n>]` | `sessions.dormant` | 写 |
| `sebas sessions archive <session_key>` | `sessions.archive` | 写 |
| `sebas sessions gc [--archive-dir <dir>] --confirm` | `sessions.gc` | 写 |
| `sebas sessions queue get <session_key>` | `sessions.queue.get` | 匿名 |
| `sebas sessions queue flush <session_key>` | `sessions.queue.flush` | 写 |
| `sebas runs list` | `runs.list` | 匿名 |
| `sebas runs get <run_id>` | `runs.get` | 匿名 |
| `sebas approvals list` | `approvals.pending` | 匿名 |
| `sebas approvals approve <id> [--by <name>]` | `approvals.approve` | 写 |
| `sebas approvals deny <id> [--by <name>]` | `approvals.deny` | 写 |
| `sebas commitments list/get/...` | `commitments.list/get/create/update/pause/snooze/complete/cancel` | 读匿名、写认证（沿用 `WRITE_COMMANDS`） |
| `sebas today view` | `today.view` | 匿名 |
| `sebas today dayend` | `today.dayend` | 写 |
| `sebas checkpoints list` | `checkpoints.list` | 匿名 |
| `sebas deliveries list` | `deliveries.list` | 匿名 |
| `sebas health` | `system.health` | 匿名 |
| `sebas config status` | `config.status` | 匿名 |
| `sebas config reload` | `config.reload` | 匿名（现行 IPC 未加认证闸，见 §8 第 8 条） |
| `sebas config scheduling get/validate` | `config.scheduling.get/validate` | 匿名 |
| `sebas config scheduling update/reset` | `config.scheduling.update/reset` | 写 |
| `sebas metrics scheduling` | `metrics.scheduling` | 匿名 |
| `sebas events subscribe [--limit <n>] [--duration <secs>]` | `events.subscribe` | 匿名 |
| `sebas ipc <command> ...` | 任意帧 | 按帧类型 |

`fork` / `join` 在 P0 只经 `sebas ipc` 暴露。理由：两命令的 payload 是结构化对象（任务、成员、模式），
一级命令需要先冻结参数契约；在契约冻结前提供子命令会制造第二个事实源。

### 4.2 P1：新增 IPC 命令补缺口

P1 的每一项都必须先落 `spec/09-admin-protocol.md`，再实现 IPC，最后接 CLI；顺序不可颠倒。

> 落地基线注（2026-12-27 WP0 #1054 复核 `origin/main@965380cd`）：`accounts.list`（M8.8 起已有 IPC）与
> `sebas accounts list` 的 TTY/非 TTY 双模（WP3 #1057）已交付，保留旧 TSV 与 gateway-offline 兜底；
> `agents.create` IPC 由 M10.5 交付（模板/从零与失败回滚），WP3 已补 CLI 入口（实际字段见
> [cli_p1_catalog.cr](../../../src/platform/cli/cli_p1_catalog.cr)，`--persona-patch` 而非 12-02 草案 `--persona-file`）；
> `agents.get` 已由 WP3 #1057 交付（返回 `agents.list` 同形单条、无凭据）；IPC error 可选稳定 `code` 已由 WP3 落地
> （`unauthorized`/`invalid_request`/`not_found`/`conflict` 等，旧 `error` 文案兼容、HTTP 形状不变）。
> `messages.send` 已实现（M12.5-WP4 #1058，按 A 裁决实施；REGISTRY 基线 85）；`docs/skills/` 与 `doctor` 已由 WP5 #1059 交付（2027-01-01）。

| CLI | 新增 IPC | 语义要点 |
|---|---|---|
| `sebas message send <agent_id> --text <text> [--session-key <key>] [--idempotency-key <key>]` | `messages.send` | 异步 ACK，返回 `intent_id` / `status`；不等待 turn 完成 |
| `sebas agents get <id>` | `agents.get` | 返回 `agents.list` 同结构的单条，含 persona 摘要（不含凭据） |
| `sebas agents create <id> [--template|--display-name|--model|--tags|--persona-patch|--avatar|--provider|--memory-window|--tools-allow|--category]` | `agents.create` | 写配置 + 触发热更新；失败不留半配置（M10.5 事务/回滚；WP3 CLI 实际参数） |
| `sebas accounts list` | `accounts.list` | 对齐 HTTP `/api/v1/accounts.list` 的只读视图 |

**`messages.send` 裁决（2026-12-27，Maintainer 选 A，[裁决评论](https://github.com/ShiningRay/sebas/issues/1054#issuecomment-8207218143)）**：

- **admission 路径 A**：公开理由——统一 `Registry#inject` 入口保留 fail-closed source 校验与 admission 审计，
  不冒充任何渠道来源、不绕过调度/批次/容量守卫；新增保留 source `cli`，加入 `Sessions::Scheduling::RESERVED_SOURCES` 与
  `INJECTABLE_SOURCES`（可注入保留值变为 `reminder` / `work` / `cli`；`webhook`/`collaboration`/`steer`/`notice`
  仍只保留不可注入）。`messages.send` 只能经统一 `Registry#inject`（或固定 source/sender 的 `inject_cli` 包装）
  进入 admission；不冒充任何渠道 source、不直调 `scheduling.admit`，不放宽 fail-closed——非保留/非注入 source
  仍拒绝并留 `admission.inject_rejected` 审计。`sender` 固定 `cli`（管理面 token 无 per-user 身份，不虚构用户）；
  admission 时按目标 agent 取 `Policy.resolve_session(gateway.session, agent.session)` 写入 `InputEnvelope`，
  走同一批次/字节预算/容量守卫。
- **协议与错误（spec 09 唯一详表）**：`messages.send`（POST `/api/v1/messages.send`，IPC 同源，默认要 token）；
  参数闭集 `agent_id`（必填）、`text`（必填非空 UTF-8，≤32768 字节）、可选 `session_key`（缺省
  `agent:<agent_id>:internal:cli:local`，与现有 `SessionKey` 五段/内部账号口径一致）、可选 `idempotency_key`；
  成功 HTTP 200/IPC `ok=true` 异步 ACK `{intent_id,status,session_key}`（`accepted|duplicate`，不等待 turn）；
  401 `unauthorized`、400 `invalid_request`、404 `not_found`（未知 agent/会话或不属于目标 agent）、
  409 `conflict`（幂等键异 payload/归档会话/admission 拒绝）。审计沿用 `admission.inject`/`admission.inject_rejected`
  与命令层 `messages.send`（agent_id/生效 session_key/source/sender/intent_id/status），无正文/凭据/秘密。
- **幂等（Q4=A）**：`Idempotency-Key` 可选；作用域 `(agent_id, 生效 session_key, idempotency_key)`；短窗去重为
  进程内有界内存缓存（固定 TTL 300s、容量上限 1024、LRU 淘汰），不新增持久表/迁移；同键同 payload 返回同一
  `intent_id` 且不重复 admission/投递，同键异 payload 409 `conflict` 不投递；缺键不补键、不自动生成、不静默；
  失败/拒绝不缓存成功；重启清空内存窗口（同键重启后按新请求受理，不承诺跨重启去重）。
- **WP4 #1058 可执行边界**：消费侧按输入 `source=cli` 走专用批次分支（参照 notice/collaboration 的 intent
  三明治与恢复路径），追加 cli 来源用户行并跑目标 agent turn、仅落 session 转录，不调用外部渠道 `message.send`
  发送；显式指定既有会话时同样不冒充渠道来源/不向渠道出站。WP4 负责命令/HTTP/IPC 注册与 manifest 基线
  84→85 同步；WP0 不改 `src/`，`messages.send` 在 WP4 合入前保持未实现。

### 4.3 P2：SKILL.md 与可选高级命令

```
sebas doctor                 # 环境自检：discovery、握手、配置可读性
sebas logs [--level <level>] [--source <source>]
sebas usage [--period <period>]
sebas secrets list
sebas cron ...
sebas memory ...
```

P2 只登记方向，**不构成承诺**：日志、用量统计、凭据清单、调度与记忆这五类都需要新的 IPC 命令或
独立数据源，逐项按 P1 流程先设计协议。`doctor` 可完全在客户端实现，优先做。

> 落地基线注（2027-01-01 WP5 #1059 复核）：仓库内 `docs/skills/sebas-cli/SKILL.md` 与 `doctor` 已交付——
> `sebas doctor` 纯客户端自检（配置与路径发现同源、discovery 协议版本、token 只报存在不回显、gateway TCP
> 可达、IPC 握手；失败不报 0，首个失败后其余检查 skipped）。日志 / 用量 / 凭据清单 / cron / memory 仍只是
> 方向，不排实现、不得写成已支持。

## 5. 事件订阅的有界消费（Q5=A）

`events.subscribe` 是握手时协商 caps 后由同连接持续推送，命令本身只回 `{"subscribed": true}`。
CLI 必须给出两种收口，否则调用方超时强杀后无法诊断：

- `--limit <n>`：收到 n 条事件后退出 0。
- `--duration <secs>`：到时退出 0，并输出已收到条数。
- 两者可同时给，先到者生效；都不给时按 `--duration 30` 处理，避免默认无界。

事件行按 NDJSON 原样输出（每行一个 JSON），不缓存、不重排。`--pretty` 对事件流只做缩进美化，
不合并多条。断连不是成功：连接异常退出码 3，已有输出保留。

## 6. SKILL.md

### 6.1 位置与发布

- 仓库内：`docs/skills/sebas-cli/SKILL.md`，随版本走。
- 本机发现：`~/.agents/skills/sebas-cli/SKILL.md`。**发布方式未定**（见 §8 开放问题），
  P2 之前只提供仓库内文件，不做自动安装。

### 6.2 内容结构

按 `using-dida-cli` / `using-bitbucket-cli` 范式：frontmatter 含 `name` 与带触发词的 `description`；
正文分「开工检查」（`sebas version`、`sebas health`）、「输出约定」（isatty 规则、`--json`、`--jq`）、
「必记约束」（退出码表、环境变量、`--input -`、审批 `--by`、事件必须有界）、
「常用操作」（每段代码块都显式带 `--json`）、`references/` 子文档。

SKILL.md **不得**声称 P2 未实现的能力；命令清单以实际 `sebas help` 输出为准。

## 7. 与既有契约的关系

- **协议**：CLI 不新增帧类型；P1 新增的命令必须先更新 [spec/09-admin-protocol.md](../spec/09-admin-protocol.md)。
- **`sebas tui` 归属**：`sebas tui` 由 M6.5-WP7（#270）接线并在 M6 期落地，**不属于本提案范围**。
  本提案的 P0 命令分派必须为它留出不冲突的顶层子命令位，不重复实现启动逻辑。
- **既有子命令保留**：`gateway` / `plugin` / `crashwrite` / `version` / `help` 的现有行为不变；
  `crashwrite` 是强杀演练辅助，不因「CLI 面向 Agent」而删除或改造。
- **TUI**：复用 `Admin::TUI::Client` 的连接能力，不共享渲染与游标逻辑；TUI 行为不变。
- **安全**：写命令沿用 hello token 认证；CLI 不打印 token，`--verbose` 打印帧时对 `token` 字段打码。
  discovery 文件权限沿用既有口径，不因 CLI 放宽。
- **错误视图**：CLI 只转述 IPC 的 `ok` / `error`，不自行补造成功状态。

## 8. 风险与开放问题

| # | 问题 | 现状与处理 |
|---|---|---|
| 1 | `messages.send` 的 admission 路径 | **已裁决（2026-12-27，A）**：新增保留 source `cli`，加入 `RESERVED_SOURCES`/`INJECTABLE_SOURCES`，经统一 `Registry#inject` admission；sender=`cli`、策略快照 `Policy.resolve_session`、幂等短窗内存缓存。裁决：<https://github.com/ShiningRay/sebas/issues/1054#issuecomment-8207218143>；协议见 §4.2/spec 09，已由 WP4 #1058 实现（2027-01-01） |
| 2 | `agents.create` 的配置写入 | 已由 M10.5 交付（模板/从零、原子写与热更新失败回滚）；WP3 已接 CLI；见 §4.2 基线注 |
| 3 | `--jq` 依赖系统 `jq`（Q3=A） | 缺失时退出 2 并提示安装；不内嵌过滤器，不静默降级为原文输出 |
| 4 | 退出码 5 与 6 的可判定性 | WP3 #1057 已为 IPC error 增可选 `code`（`not_found`→5 等）；P0 仍只对可确定类别承诺、不做文案启发式，其余归 1；6 由客户端超时计时 |
| 5 | `fork` / `join` 一级化 | 参数契约未冻结，P0 只走逃生门 |
| 6 | SKILL.md 本机发布 | 手动复制还是安装时写入 `~/.agents/skills/` 未定；写入用户目录需运维口径，不在 P0 承诺 |
| 7 | `logs` / `usage` 数据源 | 当前无对应 IPC 命令与聚合视图，P2 只登记方向 |
| 8 | `config.reload` 的认证现状 | 现行 IPC 对它**未加认证闸**（`dispatch` 直接调 handler），与写命令认证口径不一致。CLI 按现行行为标「匿名」，但这是既有缺口：是否补认证须单独立项裁决，不在本文顺手改协议 |

## 9. 分阶段与验收

**阶段顺序**：P0（既有命令包装 + 输出/退出码/逃生门）→ P1（新增 IPC 命令与协议回写）→ P2（SKILL.md 与 doctor）。

验收以可复现命令为准：

- `sebas help` 列出全部 P0 命令；未知命令退出 2 并给出最接近的候选（或明确无候选）。
- TTY 下 `sebas agents list` 输出表格；`| cat` 与 `--json` 输出 JSON 且为单对象。
- `sebas --json agents list` 的字段与 `agents.list` payload 完全一致（含未分类 agent 的 `category: null`）。
- 写命令在无 token 连接上退出 4；gateway 未启动时退出 3；参数缺失退出 2。
- `sebas runs get nope` 在映射表登记后退出 5；未登记命令的 IPC 错误退出 1。
- `sebas ipc system.health` 与 `sebas health` 输出等价。
- `sebas events subscribe --limit 3` 收满 3 条后退出 0；`--duration 2` 约 2 秒退出 0。
- `--input -` 从 stdin 读 body；同时给具名 flag 时按 §3.6 报参数错误。

**不验收**：任何未实现命令不得出现在 `help` 的已支持段；P2 项不得以占位命令形式暴露。

工作包拆分、估时与依赖由 Maintainer 明确指令后由 Scribe 另行建卡，本文不预设 WP 编号。
