# 文件 tail 触发器：`trigger.type: file` 像 `tail -F` 一样把新增内容持续唤起目标 Agent（Proposal）

> 状态：**accepted**（2027-01-01 定稿）；实现进度以 M13.6 期子卡 [#1330](https://github.com/ShiningRay/sebas/issues/1330) 为准。
> Tracking：[Proposal #1313](https://github.com/ShiningRay/sebas/issues/1313)；期子卡 [#1330](https://github.com/ShiningRay/sebas/issues/1330)。
> 工作包：WP1 [#1331](https://github.com/ShiningRay/sebas/issues/1331)、WP2 [#1332](https://github.com/ShiningRay/sebas/issues/1332)、WP3 [#1333](https://github.com/ShiningRay/sebas/issues/1333)、
> WP4 [#1334](https://github.com/ShiningRay/sebas/issues/1334)。
> 裁决：[accepted-design 与 Q1–Q7](https://github.com/ShiningRay/sebas/issues/1313#issuecomment-8270425965)｜[Triager 研判](https://github.com/ShiningRay/sebas/issues/1313#issuecomment-8265553238)。
> 关联：[编排 spec](../spec/07-orchestration.md)、[核心概念与配置树](../spec/03-core-concepts.md)、[配置热更新](../spec/11-hot-reload.md)、
> [SSE 订阅触发器](sse-subscribe-trigger.md)（#1314，M13.5——本案共用件的先建者）、[workflow agent.turn](workflow-agent-turn.md)（#1246，`input` 键由 M13.5-WP4 扩）、
> [原生文件工具](file-tools.md)（#1288，共享路径策略先例）、[email 入站正文规范化](email-inbound-normalization.md)（#1011，「不静默丢弃」口径）。
> WBS：[m13-file-tail-trigger.md](../plan/wbs/m13-file-tail-trigger.md)。
> 修订记录：2027-01-01 初稿。Maintainer 指令「通过 #1313，排 M13」；研判三项须裁项与 Q1–Q7 按建议项定稿，共用件按 #1314 裁决对齐 M13.5。

## 1. 背景与事实边界

本契约只写代码与配置事实。源码引用一律用文件路径 + 类/方法名与文档 `§节号`，不写行号锚。
基线：定稿时 `origin/main` `09c3169f`（已含 M13.5 契约）。

### 1.1 现状链路

- **触发器白名单只有四类**：`src/orchestration/dsl/dsl.cr` 的 `DSL::Parser` 白名单 `cron` / `event` / `webhook` / `account`
  （spec §7.1 列的是五条触发源，含审批回执；DSL 白名单才是四个）。M13.5 的 `sse` 已定稿未实现。
- **触发正文到不了 workflow 动作**：`TriggerManager#fire_webhook` 的 `payload` 形参从未转交 `Engine#start`；`Engine#action_args` 只展开
  `idempotency_key` 里的 `${trigger.event_id}`。M13.5 §6.3 定稿了三路 `trigger_payload:<event_id>` memo 旁路，§7 定稿了 `agent.turn` `input` 键。
- **禁冒号规则只对 webhook 生效**：`src/orchestration/workflow_directory.cr` 的 `classify` 只在 `trigger.type == "webhook"` 时拒绝含 `:` 的 `source`
  （`event_id` 分隔歧义）。新类型没有现成兜底；而 Windows 绝对路径含盘符冒号（`C:\…`），file 的 `source` 不能套该规则。
- **`file_watcher` 已是依赖**：`shard.yml` 的 `naqvis/file_watcher`；`src/platform/config/reload.cr` 的 `ReloadManager#start_watching` 用目录 watch
  + 路径过滤 + 去抖 + mtime 轮询兜底，注释明写 Windows 须 watch 父目录、原子替换是 `Created+Deleted+Renamed` 三连。
- **全仓无现成实现**：`TailFollower` / `trigger_cursors` 在基线上零命中（`trigger_cursors` 由 M13.5-WP3 #1326 落地，定稿见 sse-subscribe-trigger.md §6.1）。

### 1.2 可复用先例

- M13.5 契约（[sse-subscribe-trigger.md](sse-subscribe-trigger.md)）：`TriggerSse` 子段形态、`trigger_cursors` 表与 `trigger_cursor_store.cr`、
  `RunSession.triggers(workflow, config, type)` 会话键族 `agent:<owner>:triggers:<type>:<wf_id>`、`run_batch_job` 的 triggers 分派点
  （`src/platform/cli/gateway_triggers.cr` 的 `run_trigger_source_batch`，按第 4 段类型分派）、`RESERVED_SOURCES` / `UNATTENDED_TRIGGERS` /
  `INTERNAL_ACCOUNTS` 的扩展方式、`trigger_payload:<event_id>` memo 旁路与 `agent.turn` `input` 键。
- M13.4-WP1（#1291）的共享路径策略 `src/tools/files/path_policy.cr`（`WorkspacePath`：分量级 containment、最深已存在祖先 realpath、
  Windows reparse point fail-closed、protected paths）。
- 投递骨架：webhook 的 `InputEnvelope` → `scheduling.admit` → `record_intent` / `finish_intent` 幂等；`src/sessions/scheduling/policy.cr` 的容量缺省
  `DEFAULT_MAX_PENDING_BATCHES = 32`、`DEFAULT_MAX_PENDING_BYTES = 262144`。

## 2. 目标与非目标

### 2.1 目标

- workflow 声明 `trigger.type: file` + `source`（绝对路径）即可让网关像 `tail -F` 一样跟随该文件：只派发新增的完整行、按窗口攒批、检测截断与轮转、
  持久化游标、经 admission 逐事件唤起 workflow。
- 网关重启后从持久化游标续读：不重读旧内容、不丢停机期间追加的内容（停机积压超 `max_backlog_bytes` 时跳到 EOF 并告警）。
- 日志轮转（rename / copytruncate）后自动按路径重新打开继续跟随；文件暂时不存在时等待出现。
- `triggers.file_roots` 允许根列表做 fail-closed 路径边界；未配置时只拒 `SEBAS_HOME` 目录与非常规文件。
- 事件正文经 M13.5-WP4 的 `agent.turn` `input` 键进入目标 Agent；工作流热重载即时建停；不含 file 触发器的 workflow 与既有触发零变化。

### 2.2 非目标

- `mode: watch`（创建 / 删除事件）；FIFO / 管道跟随；多 workflow 共享同一文件的游标；通用 `${trigger.*}` 插值；`triggers.status` 命令；新增 `sessions.kind`。
- 重排 `agent.turn` `input` 键（归 M13.5-WP4 #1327）；改 `trigger_cursors` 表结构；重构 M13.4 的共享路径策略本体。
- 改 `run_hooks_batch` 显式 batch 分支占 Pool worker 轮询的存量逻辑；为 `mode: watch` 预建分支（只保证分派点可扩展）。
- 服务端 / 文件系统层面的恰好一次：读取与游标提交之间崩溃按至少一次 + 幂等去重处理（§5.3）。

## 3. 裁决记录

Maintainer 2027-01-01 指令「通过 #1313，排 M13」。裁决评论见文首；研判评论指出三项须裁（Q1 / Q5 / 共用件归属），其余按建议默认收敛。
共用件归属已由 #1314 裁决（[评论](https://github.com/ShiningRay/sebas/issues/1314#issuecomment-8268910255)）定为「先落地者建、后者对齐」，
本案为后者。定稿口径：

| 项 | 定稿口径 | 取值来源说明 |
|---|---|---|
| Q1 DSL 形态 | A：`trigger.type: file` + `source`（绝对路径）+ 嵌套 `tail` 子段；`Trigger` record 新增 `tail : TriggerTail?` 一个字段，为将来 `mode: watch` 留位 | 研判须裁项，采纳其建议 A |
| Q2 投递车道与背压 | admission 车道（同 M13.5）；容量满时暂停读取、恢复后从游标继续（文件持久，不丢不重）；不复制 `run_hooks_batch` 占 Pool worker 的分支 | 采纳研判建议；背压取「暂停」而非 M13.5 的「断连」 |
| Q3 正文进 Agent | 走 `agent.turn` 可选 `input` 键 + `<untrusted_trigger_input>` 包裹 + memo 旁路，**归 M13.5-WP4（#1327），本案不重排**；本案只在 file 分派分支写 memo | 采纳研判建议；归属按 #1314 裁决 |
| Q4 位置语义与积压 | `from` 缺省 `end`；`persisted` 无游标时报错；停机积压超 `max_backlog_bytes` 跳到 EOF 并告警 | 采纳研判建议 |
| Q5 路径与不可信输入 | A：新增配置 `triggers.file_roots` 允许根列表，声明即 fail-closed 白名单；未配置时只拒 `SEBAS_HOME` 目录与非常规文件；文件不存在首次 info、之后只在 `gen` 变化时 warn | 研判须裁项，采纳其建议 A |
| Q6 可观测性 | v1 只打 info / warn 日志 + `runs.list`；不加 `triggers.status` | 采纳研判建议 |
| Q7 体量上限 | 按 M13.5 契约 §7.1 已定口径（`input` ≤ 12288 字节、`prompt` + `input` ≤ 16384）；本案 `tail.max_bytes` 缺省取 12288 与之对齐，避免正常事件被截断 | 采纳研判建议并按 M13.5 定稿收敛 |
| 共用件归属 | 对齐 M13.5：`trigger_cursors` 表与列名、会话键族、triggers 分派点、三处闭集扩展方式均沿用；`input` 键不重排 | 按 #1314 裁决「后者对齐」 |
| 排期 | 纳入 M13 · v0.11.0 子期 M13.6；Automation order `[13, 6, n]`，排在 M13 主期与 M13.1–M13.5 之后；active 主线不变 | Maintainer 指令 |

研判带来的三处口径纠正（只修事实描述）：禁冒号规则只对 webhook 生效，file 的 `source` 自带绝对路径校验、不套该规则，`event_id` 仍不嵌路径；
`run_batch_job` 是三分支（hooks / collaboration / notice），file 走 M13.5 的 triggers 分派点；spec §7.1 列五条触发源，DSL 白名单是四个。

## 4. DSL、配置与路径策略（WP1）

### 4.1 `trigger.type: file` 与 `source`

- `DSL::Parser` 白名单加 `file`；`source` 必填且为绝对路径（`Path#absolute?`），规范化后不含 `..` 分量、不含 NUL；装载时文件可以不存在（`tail -F` 语义）。
- 不套 webhook 的冒号规则；Windows 盘符冒号合法。`Trigger` record 新增 `tail : TriggerTail? = nil`，在解析 `security` / `sse` 的同位置经
  `TriggerTailConfig.parse` 得到；非 file 触发器声明 `tail` 段即拒绝。

### 4.2 `tail` 子段键闭集

| 键 | 类型 / 范围 | 缺省 | 说明 |
|---|---|---|---|
| `from` | 闭集 `end` / `beginning` / `persisted` | `end` | 首次登记（无游标）时的起点；已有游标一律续读（§5.3） |
| `flush_interval` | 时长 100 ms–60 s | `500ms` | 攒批窗口：窗口内读到的完整行合并为一个事件 |
| `max_bytes` | 整数 1024–65536 | `12288` | 单事件正文上限（与 `agent.turn` `input` 上限对齐）；超出切多个事件 |
| `reopen` | 布尔 | `true` | 轮转 / 截断后按路径重新打开；`false` 时轮转即停止并告警 |
| `encoding` | 闭集仅 `utf-8` | `utf-8` | 首版只支持 UTF-8；其它编码装载期拒绝 |
| `max_backlog_bytes` | 整数 16384–1073741824 | `1048576` | 首见或重启后积压超过即跳到 EOF 并告警（Q4） |
| `payload` | 闭集 `envelope` / `data` | `envelope` | 投递正文形态（§6.3） |

时长写法与 M13.5 的 `sse` 段同口径（带单位字符串，装载期换算为 `Time::Span`）。未知键、错误类型、越界值在装载期拒绝并定位
`workflow.<id>.trigger.tail.<field>`；装载、`workflows.create` / `workflows.update` 写命令与热重载三路径同口径。
`enabled: false` 的 workflow 不校验 `tail` 段（沿用 disabled 先于校验）。

### 4.3 `triggers.file_roots` 配置与路径策略

- `src/platform/config/schema.cr` 顶层新增 `triggers : TriggersConfig`，首版仅 `file_roots : Array(String) = []`；`src/platform/config/loader.cr` 新增
  `validate_triggers`：每项须为绝对路径、无 NUL、无 `..`；非法配置拒绝并沿用热更新失败保旧。热更新随既有 `ReloadManager` 生效。
- 新 `src/orchestration/triggers/file_path_policy.cr` 纯函数 `TailPathPolicy.check(path, file_roots, sebas_home)`：
  - 声明了 `file_roots`：fail-closed 白名单——realpath 后须落在某个根之内；包含判定与末级 symlink / reparse point 判定复用 M13.4-WP1 的
    `WorkspacePath`（`src/tools/files/path_policy.cr`）。若其 API 不满足，在本文件以同一判据实现最小子集并注明，不另造口径。
  - 未声明 `file_roots`：只拒绝落在 `SEBAS_HOME`（配置目录与数据目录）内的路径。
  - 文件存在且非常规文件（目录 / FIFO / 设备 / socket）一律拒绝；文件不存在放行（打开期再判）。
- 装载期校验语法与白名单；打开期由 WP3 对 realpath 再调同一函数（防登记后 symlink 改指）。

### 4.4 订阅指纹

`TriggerTail#fingerprint(workflow_id)`：对 `(规范化路径, tail 各字段规范化)` 做稳定指纹。WP3 以指纹判断「订阅是否变化」；任何变化整体重建登记并按
`from` 重新适用起点，v1 不做原地热改。

## 5. `TailFollower` 纯增量读取器（WP2）

### 5.1 读取规则

新文件 `src/orchestration/triggers/tail.cr`：`TailFollower#poll(path, cursor, tail)` 返回 `{events : Array(TailEvent), cursor : TailCursor, signal : Symbol?}`，
不依赖 Engine / Store / Gateway、不起 fiber、不做读取以外的副作用。

- 只派发以换行结束的完整行；末尾不完整行留到下一次 `poll`。`\r\n` 与 `\n` 均视为行尾。
- 攒批：一次 `poll` 读到的完整行合并为一个事件，正文最多 `max_bytes`，超出切多个事件并保持顺序；单行超过 `max_bytes` 按字节硬切并在该段末尾标注 `[truncated line]`。
- 截断检测：`File.size(path) < cursor.offset` → `gen += 1`、`offset = 0`；文件身份（POSIX inode / Windows file index + 卷）变化或 rename 后重新出现 → 按路径重新打开、`gen += 1`；
  `reopen: false` 时轮转返回 `:rotated` 信号，由 WP3 停止并告警。
- 文件不存在：返回空事件与 `:missing`，不抛错；再次出现时按 `from` 决定起点（首见 `end` → EOF，`beginning` → 0）。
- 编码：含 NUL 字节的事件跳过并计数；非法 UTF-8 字节替换 U+FFFD，不静默丢整批。
- 积压：首见或重启后 `size - offset > max_backlog_bytes` → 跳到 EOF 并返回 `:backlog_skipped` 与跳过字节数。
- 读取实现：`File.open` + `seek(offset)` 有界读取（单次最多 `max_bytes * 2`）；同一游标重复 `poll` 不产生重复事件。

### 5.2 `tail_loop` 与 `file_watcher`

- `TriggerManager` 增单个 `tail_loop` fiber，`poll_interval` 250 ms 遍历全部已登记 file 触发器各跑一次 `poll`（与 `cron_loop` 的 1 s 节拍分开）；不加每文件一个 fiber。
- 对文件父目录挂 `file_watcher`（`recursive: false`，按目标路径过滤；Windows 须 watch 父目录），`Modified` / `Created` / `Renamed` 事件只触发「立刻 poll 一次」；
  正确性完全由轮询保证（网络文件系统与 Windows 原子替换下 watcher 事件不可靠，`ReloadManager#start_watching` 已有同样教训）。
- `flush_interval` 是攒批窗口而非轮询节拍：一次 `poll` 内读到的行天然成批；窗口用于限制同一文件两次 `poll` 之间的最小间隔。

### 5.3 事件标识、游标与位置语义

- `event_id = file:<wf_id>:<gen>:<byte_start>-<byte_end>`，不嵌路径；run id 形如 `run:<wf_id>:file:<wf_id>:<gen>:<byte_start>-<byte_end>`。
- 游标存 `trigger_cursors`（M13.5 建表，不改列）：行 `id = 'file:<wf_id>'`、`kind = 'tail_offset'`、`cursor` 为 JSON `{"offset": n, "identity": "…"}`、`generation` 即 `gen`。
- 写入时机：事件被 admission **受理后**提交游标；崩溃于「读 → admit → 提交游标」之间重投同 `event_id`，由 `record_intent` 幂等去重 → 至少一次 + 去重。
- `from` 三态：`end`（缺省，首次登记跳到 EOF，只看新增）；`beginning`（首次登记把既有内容按 `max_bytes` 切分读完一次，之后同 `end`）；`persisted`（无游标时报装载错误，用于「绝不误读」场景）。
  已有游标一律续读；路径 / 参数变化重建游标并重新适用 `from`。

## 6. 投递接线、对账重载与背压（WP3）

### 6.1 会话键与闭集

`RunSession.triggers(workflow, config, "file")` 派生 `agent:<owner>:triggers:file:<wf_id>`（M13.5 已建，不改 `run_session.cr`）；
`RESERVED_SOURCES` 加 `file`；`UNATTENDED_TRIGGERS` 加 `file`（`TRIGGER_SESSION_KEY` 正则已覆盖任意小写类型）。`INTERNAL_ACCOUNTS` 已含 `triggers`，不改。

### 6.2 分派分支与 payload 信封

- `run_trigger_source_batch` 增 `file` 分派：逐事件 `record_intent` → `engine.start(workflow, event_id, ctx_session: session_key)` → `finish_intent`；
  显式 `workflow.batch` 合成一 run并交给 `scheduling.batch_done` 收口，不复制 `run_hooks_batch` 占 Pool worker 轮询的分支。
- payload 信封：`payload: envelope` 时为 JSON `{"path": "<source>", "gen": n, "start": s, "end": e, "data": "<lines>"}`；`payload: data` 时仅 `data`。
  `InputEnvelope.new(event_id, session_key, "file", "tail", 0, received_at, nil, payload, policy_snapshot)`。
- 触发正文旁路：`engine.start` 前 `memo_insert("trigger_payload:<event_id>", body)`（已存在不覆盖），供 M13.5-WP4 的 `input` 键消费。

### 6.3 对账重载

`TriggerManager#load_from_registry` 增 `when "file"`：按 §4.4 指纹 diff——新增即登记并首 `poll`；路径 / 参数变化即停旧登记并按新指纹重建游标；
消失 / 停用即停并删游标。`triggers.file_roots` 随配置热更新变化时对已登记项重新校验，越界即停并告警。`WorkflowReloader.reload` 已调 `triggers.reload!`，
写命令与手改文件自动覆盖。

### 6.4 并发与背压

- 全局 file tail 登记数上限 32，超出装载期拒绝并定位 workflow。
- admission 容量满（缺省 32 批 / 256 KiB）时暂停该文件的读取并 warn 落后字节数，容量恢复后从游标继续——文件持久，不丢不重。
- 日志：文件消失首次 info，之后只在 `gen` 变化时 warn；不记文件正文、不记 `SEBAS_HOME` 外的敏感路径成分以外的内容。

## 7. 正文进 Agent（复用 M13.5-WP4）

本案不重排 `agent.turn` `input` 键：键校验、memo 读取、`<untrusted_trigger_input>` 包裹、截断与 `trigger_payload_missing` fail-closed 全部按
[sse-subscribe-trigger.md](sse-subscribe-trigger.md) §7 由 M13.5-WP4（#1327）落地。本案的义务只有两处：file 分派分支写 memo（§6.2），
以及 `tail.max_bytes` 缺省 12288 与 `input` 上限对齐（§4.2）。端到端验证在 WP4。

## 8. 契约回写与文档（WP4）

- `docs/design/spec/07-orchestration.md`：§7.1 触发源清单补为与 DSL 白名单一致的口径并列出 file / sse；§7.6 `trigger` 行加 `file`
  （`tail` 子段键闭集、缺省、`file_roots`、`event_id` 形状、会话键、示例 YAML）。
- `docs/design/spec/03-core-concepts.md`：配置树补 `triggers.file_roots`；`docs/design/spec/11-hot-reload.md`：补 `file_roots` 与 file 订阅的热更新行为。
- `docs/design/spec/13-module-layout.md`：登记 `trigger_tail.cr` / `file_path_policy.cr` / `tail.cr`。
- `docs/design/spec/14-roadmap.md` 与 `CHANGELOG.md` `[Unreleased]` 按 PR 回写；证据归 `docs/design/review/m13-gate.md` 的 M13.6 段。
- Proposal #1314 留一条共用件对齐回链评论，不改其状态。

## 9. 验收口径

全部用临时目录、临时文件、脚本化 Provider 与假渠道适配器确定性测试，不依赖外部网络。覆盖分工：WP1 → E1–E4；WP2 → E5–E8；WP3 → E9–E13；WP4 → E14 并独立复核 E1–E13。

- **E1（合法解析）**：含 `type: file` + 绝对路径 + 合法 `tail` 子段的 workflow 通过 `Parser` + `Validator`；`TriggerTail` 字段逐一等于声明值，缺省值表成立；`triggers.file_roots` 合法配置通过 Loader。
- **E2（反例拒绝）**：相对路径、含 `..` 分量、未知 `tail` 键、越界 `flush_interval` / `max_bytes` / `max_backlog_bytes`、`encoding` 非 `utf-8`、`from` 非闭集、
  声明了 `file_roots` 而路径在根外、路径落在 `SEBAS_HOME` 内、文件存在且为目录 / FIFO / 设备、非 file 触发器声明 `tail` 段——均在装载期拒绝并定位；
  `file_roots` 含相对路径或 `..` 时配置拒绝且热更新失败保旧；写命令与热重载同口径。
- **E3（冒号口径）**：含盘符冒号的绝对路径不被 `WorkflowDirectory.classify` 冒号规则拒绝；webhook 规则不变。
- **E4（路径策略）**：`file_roots` 声明后越界与 symlink 逃逸全拒；未声明时 `SEBAS_HOME` 与非常规文件拒、其余放行；文件不存在放行。
- **E5（完整行与攒批）**：不完整行留尾直到换行；一次 `poll` 多行合并、超 `max_bytes` 切分且保序；超长单行硬切并标注 `[truncated line]`。
- **E6（截断与轮转）**：`size < offset` → `gen` 递增、`offset` 归零；rename 轮转后按路径重建；`reopen: false` 返回 `:rotated`。
- **E7（有界与编码）**：含 NUL 的事件跳过并计数；非法 UTF-8 替换 U+FFFD；单次读取有界；同一游标重复 `poll` 不产生重复事件。
- **E8（位置语义与积压）**：`from` 三态按 §5.3；首见 / 重启后积压超 `max_backlog_bytes` 跳 EOF 并返回跳过字节数；`persisted` 无游标时装载报错。
- **E9（`tail_loop`）**：单个 fiber 按 250 ms 节拍遍历全部登记项；watcher 事件只触发提前 poll，关掉 watcher 结果不变；无每文件 fiber。
- **E10（会话键与闭集）**：会话键 `agent:<owner>:triggers:file:<wf_id>`（solo 锁 owner）；`RESERVED_SOURCES` 含 `file`；`UNATTENDED_TRIGGERS` 含 `file`；`internal_session?` 为真。
- **E11（投递链路与 memo）**：事件经 `scheduling.admit` 落 `session_inputs`（`source=file`、`sender=tail`），`run_trigger_source_batch` file 分支逐事件 `engine.start`，
  run id 形如 `run:<wf>:file:<wf>:<gen>:<start>-<end>`；同 `event_id` 重投不重跑；显式 `batch` 合成一 run；payload 两形态正确；`trigger_payload:<event_id>` memo 在 `engine.start` 前写入。
- **E12（对账重载）**：新增 / 删除 / 停用 / 路径变化即时重建或停止；`file_roots` 热更新后越界项停止并告警；打开期 realpath 复检拦截登记后的 symlink 改指；
  超过 32 个登记装载期拒绝。
- **E13（背压与游标）**：admission 容量满时暂停并 warn 落后字节数，恢复后不丢不重；游标在受理后提交，重启续读；崩溃重投由 intent 去重。
- **E14（端到端与门禁）**：真实 `WorkflowDirectory` 装载 → `TriggerManager` 登记 → 临时文件追加 → 攒批 → admission → file 分支 → `engine.start` → `agent.turn` 带 `input`
  → `user` transcript 含包裹正文 → 终态封口非 `empty_segment` → `report.on: [done]` 时假渠道收到 `${run.reply}`；故障注入覆盖 E6 / E8 / E13 场景；
  对照组（不含 file 触发器的 cron / webhook / sse / 纯工具 workflow）行为零变化；`check_docs.rb` FAIL=0、verify docs/anchors 通过、标准四条通过。

## 10. 工作包切片（M13.6）

| 卡 | 编号 | 类型 | order | 估时 | 直接原生 `blocked_by` |
|---|---|---|---|---|---|
| 期子卡 | #1330 | `kind:tracking`（Task） | `[13, 6, 0]` | 不计 | 无（父挂 Proposal #1313） |
| M13.6-WP1 | #1331 | `work_package`（Feature） | `[13, 6, 1]` | 1–1.5 pd | #1324（M13.5-WP1，同改 `dsl.cr` 兼形态先例）、#1274（M13.2-WP1，同改 `dsl.cr`）、#1291（M13.4-WP1，config schema / loader 与共享路径策略） |
| M13.6-WP2 | #1332 | `work_package`（Feature） | `[13, 6, 2]` | 1.5–2.5 pd | #1331 |
| M13.6-WP3 | #1333 | `work_package`（Feature） | `[13, 6, 3]` | 1–1.5 pd | #1331、#1332、#1326（M13.5-WP3：`trigger_cursors`、分派点、同文件——语义前置兼文件冲突前置） |
| M13.6-WP4 | #1334 | `work_package`（Feature） | `[13, 6, 4]` | 1–1.5 pd | #1331、#1332、#1333、#1327（M13.5-WP4，`input` 键——端到端语义前置）、#1328（M13.5-WP5，同改 m13-gate / roadmap / spec / CHANGELOG） |

合计 4 个实现工作包，4.5–6 pd（提案与研判估的 6–10 pd 含 `input` 键 WP4 1–2 pd，该包归 M13.5 不重排；M13.5 已建车道与闭集，WP3 相应收窄）。
全部挂 milestone `M13 · v0.11.0 主程序自动更新与受控重启`（milestone #12，order 13 / track main）；期子卡 #1330 为 Proposal #1313 的 sub-issue，
四张 WP 为 #1330 的 sub-issues；原生 `blocked_by` 与卡面「依赖」双向一致。M13.6 整体排在 M13.5 之后，不构成排期倒挂。

## 11. 风险与未验证

- **未实测声明**：本契约为定稿与排期产物，未实现任何 `src/` 代码；`file_watcher` 在三平台对「单文件追加」的事件行为、Windows 下替代 inode 的文件身份取法、
  Windows 原子替换（`Created+Deleted+Renamed` 三连）后的跟随、网络文件系统上的轮询可见性均为基于源码控制流的推演，须由 WP2 / WP4 的 spec 实测证实。
- **至少一次的代价**：读取与游标提交之间崩溃会重投同段内容，由 intent 去重兜底；若下游动作是 `effectful` 且已执行，按 #1246 口径不自动重放。
- **路径策略的两面**：`file_roots` 未配置时放行 `SEBAS_HOME` 外的任何常规文件，日志里可能含敏感内容；提示注入防线仍是 `input` 的不可信包裹 + `tools.allow` 衰减
  + 无人值守审批默认 deny，不承诺模型不被注入；建议运维声明 `file_roots` 收窄。
- **依赖 M13.4 与 M13.5 的未落地件**：共享路径策略（#1291）、`trigger_cursors` 与分派点（#1326）、`input` 键（#1327）均未实现；任一接口在落地时调整，
  本案 WP1 / WP3 / WP4 须按合并后的 `origin/main` 真实签名适配，不另行裁决。
- **并发合计重算**：若其他入排 PR 同时改 `development-plan.md` 或 `wbs/README.md` 总计行，合并前须基于最新 `origin/main` 合并重算总计与包数。
