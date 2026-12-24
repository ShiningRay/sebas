# Agent 记忆分层落地：五层 Markdown 读写、巩固流程与启动注入（Proposal）

> 状态：**accepted**（2026-12-20 定稿）；实现进度以期子卡 [#955](https://github.com/ShiningRay/sebas/issues/955) 为准。
> Tracking：[Proposal #949](https://github.com/ShiningRay/sebas/issues/949)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/949#issuecomment-7880589319)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/949#issuecomment-7879389098)。
> 关联：[#159](https://github.com/ShiningRay/sebas/issues/159) 上下文管理可插拔（本期为内建实现，接口抽取留该提案）；
> [#950](https://github.com/ShiningRay/sebas/issues/950) transcript 自动入 FTS5（[transcript-full-text-search.md](transcript-full-text-search.md)，M11.5）与
> [#951](https://github.com/ShiningRay/sebas/issues/951) token 动态压缩（[compaction-token-trigger.md](compaction-token-trigger.md)，M11.6）；
> [topic-segment-compaction.md](topic-segment-compaction.md)（闲置封口与摘要压缩的既有契约）；
> [external-conversation-session-model.md](external-conversation-session-model.md) §4.8（记忆与隐私边界）；
> [spec/06](../spec/06-session-memory.md) §6.2、[proposal-lifecycle.md](../process/proposal-lifecycle.md)、
> [M11.3 WBS](../plan/wbs/m11-agent-memory-layers.md)。
> 本文职责：定义五层记忆文件的闭集与读写口径、turn 启动注入与预算、HISTORY 追加与每日笔记索引、
> 巩固 fiber 的触发与失败语义、管理面 `memory.*` 命令闭集。transcript 全文检索归 #950，
> 接近上下文上限的动态压缩归 #951，ContextBuilder / SessionCompactor / `memory.backend` 的扩展点归 #159。
> 修订记录：2026-12-20 定稿并排入 M11 子期 M11.3（Q1–Q6 取研判评论勾选项；§7 落卡号，§8 转裁决记录）。

## 1. 背景

#949 指出：spec §6.2 定义了五层记忆（SOUL / MEMORY / USER / HISTORY / 每日笔记），原则是「记忆主体是纯人可读
Markdown，SQLite 只做检索层」；但运行时只落了 SOUL.md 的文件层，且人格不进 prompt，其余四层零消费者，
巩固流程不存在，Markdown 层与 FTS5 检索层不通。Agent 的「长期记忆」实际只剩 transcripts 与话题段摘要。

2026-12-20 的研判确认四项偏差在 main 全部复现、与 #159 / #160 / #950 不重复，并列出六处取舍。
Maintainer 在研判评论逐项勾选后指令「通过排M11」。本契约据此定稿。

## 2. 现状与差距（2026-12-20 main `22d842b` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| SOUL.md 是唯一有文件层的记忆；`memory_read` / `memory_write` 两个通用原语除 `clone_from_template` 写 SOUL.md 外无调用 | `src/agents/agents.cr`（`AgentInstance`） | MEMORY / USER / HISTORY / 每日笔记无读写者 |
| 主 turn 的 system 消息只拼技能索引、工具协议与前台转介 | `src/platform/cli/gateway_skills.cr`（`turn_system_prompt`） | 人格对模型不可见 |
| fork 快照在 include 含 `system_prompt` 时写入父 agent persona | `src/orchestration/fork/snapshot_builder.cr`（`SnapshotBuilder.build`） | 分身与本体的人格可见性不一致 |
| `agents.<id>.memory.window`（默认 50）是 turn 历史尾部条数 | `src/platform/config/schema.cr`（`MemoryConfig`）、`Gateway#agent_turn` 的 `turn_history` | 与 spec §6.2 的 `memory_window`（巩固阈值）同名不同义 |
| `memory_manager` 在 `src/` 零命中；autobot 参照实现只有调研记录 | `docs/design/research/autobot-architecture.md` | 巩固流程不存在 |
| `IdleSealer` 是独立 supervisor 子树，周期扫描、配置链解析单点；`LLMCompactor` 经 `Pool#for_agent` 取该 agent 绑定 Provider | `src/sessions/compaction/idle_sealer.cr`、`settings.cr`、`llm_compactor.cr`、`src/providers/pool.cr` | 巩固可复用同一装配模式 |
| `after_turn_skill_review` 在 turn 收尾异步 spawn，失败只记日志 | `src/platform/cli/gateway_skill_review.cr` | HISTORY 追加可复用同一收尾点 |
| `search` 虚表只由 `memory.save` / `memory.search` 工具驱动；无删除接口、条目无 agent 归属；reception 默认档不含 `memory.search` | `src/platform/store/store.cr`（`index_memory` / `search_memory`）、`src/tools/executor.cr`、`src/agents/reception/reception.cr` | Markdown 层不进索引；按 agent 隔离的笔记入索引后需要归属过滤 |
| `src/admin/` 无任何 `memory.*` 命令 | `src/admin/service/commands.cr`（分派）、`src/admin/http/server.cr`（路由表） | 记忆文件对管理面不可见 |
| 账本流以 `Store#ledger_append` 追加；`AgentAdmin` 以 `agent-admin:<id>` 为流写审计 | `src/platform/store/store.cr`、`src/agents/agent_admin.cr` | 记忆事件无审计 |
| `CapabilityDispatcher::MemoryDriver` 是进程内过渡实现，与 Markdown 层无耦合 | `src/plugins/capabilities.cr` | 不受本期影响 |

## 3. 目标与非目标

目标：

- 五层 Markdown 有唯一的层定义、路径解析与读写入口；人可读、可手改、可 git 管理。
- turn 组装时注入 SOUL + MEMORY + USER，带预算与截断口径；HISTORY 与每日笔记不进 prompt。
- HISTORY.md 在 turn 收尾追加；每日笔记落盘即入 FTS5，且只对所属 Agent 可见。
- 后台巩固用该 Agent 绑定的 provider 把近期会话消化进 MEMORY.md 与 USER.md；失败不动旧文件。
- 管理面提供 `memory.*` 命令闭集：可列、可读、可写、可查状态。

非目标：

- transcript 自动入 FTS5 与存量回填（#950）；接近上下文上限的动态压缩（#951）。
- ContextBuilder / SessionCompactor / `memory.backend` 的插件接口与选择机制（#159）。本期是内建实现，
  接口抽取留 #159。
- 向量库与外部记忆服务；跨 Agent 记忆共享；`memory.save` 工具改造（继续写 FTS 表，不写文件）。
- Web 管理台 React 面板（sebas-web 独立仓）、CLI `sebas memory …` 入口、TUI 记忆视图；模型侧写笔记的新工具。

## 4. 设计

### 4.1 五层文件与读写原语

目录沿用 `agents_root/<id>/`（`AgentInstance#memory_dir` 约定不变）。层是闭集：

| 层 | 路径 | 写者 | 写口径 |
|---|---|---|---|
| soul | `SOUL.md` | 人、`agents.*` 发布原语 | 整写；本期不新增写者 |
| memory | `MEMORY.md` | 巩固 fiber、人、`memory.write` | 整写替换（原子写） |
| user | `USER.md` | 巩固 fiber、人、`memory.write` | 整写替换；写入口过滤敏感内容（§4.6） |
| history | `HISTORY.md` | 宿主 turn 收尾追加、人 | 追加；超上限丢最旧 |
| note | `memory/YYYY-MM-DD.md` | 人、`memory.write` | 整写；落盘即入 FTS5（§4.4） |

- 内建实现在 `src/agents/memory/`（spec 13 的 A5 归属位置）：层名闭集与路径解析单点、读取、原子写、
  HISTORY 追加与轮转、每日笔记列表与文件名校验。
- 读取：层缺失返回空，不报错、不建文件。存量只有 SOUL.md 的 agent 目录不强制迁移。
- 写入：整写一律原子（临时文件 + rename，`0o600`）。`AgentInstance#memory_read` / `memory_write`
  委托到同一实现，行为不变。

### 4.2 启动注入

- 注入点：`turn_system_prompt`。固定顺序为：身份块（#1134 / M11.8，`identity.inject.enabled` 独立开关）
  → SOUL → MEMORY → USER → 技能索引 → 工具协议 → 前台转介。身份块是 system 消息首段，身份块与记忆层解耦：
  `memory.inject.enabled=false` 时身份块仍按 `identity.inject.enabled` 独立生效；`identity.inject.enabled=false`
  时记忆层仍按 `memory.inject.enabled` 独立生效。每层带固定小标题定界；层缺失整层不出现。
- 三层组装是单一纯函数（输入为三层文本与生效预算，输出为注入段）。fork 快照的 `system_prompt` 段
  由 `parent_persona` 改为同一组装函数的输出，冻结于快照；其余自组 system 消息的路径不在本期。
- 预算（Q2）：各层独立 token 预算，估算口径统一委托 `Sessions::Compaction::TokenEstimate`（CJK 按 1、
  其余 4 字符约 1 token；`IdleSealer#estimate_tokens` 保留为委托入口、签名与口径不变）；超限保留头部，
  尾部追加一行截断标注（注明省略的估算 token 数）；预算 0 不设限。
- 快照纪律：每 turn 读一次文件，手改后下一 turn 生效；注入文本不写 transcript、不进日志。
- 行为变更：存量 agent 的默认 SOUL 文案自此进入 prompt。`memory.inject.enabled` 可按全局或
  按 agent 关闭；关闭时 system 消息与本期之前逐字节一致。

### 4.3 HISTORY 追加

- 时机：turn 收尾，与技能沉淀同一收尾点；异步，失败只记日志，不改变本轮回复。
- 条目：一行，含 RFC3339 时间、会话键的渠道与对话目标、user 与 agent 文本各截前 N 字符。
  tool 行与系统行不记；`fork_child` 会话不记。
- 轮转：超过行数上限丢弃最旧条目。
- 不入 FTS5：过程原文的全文检索归 #950。

### 4.4 每日笔记与检索层

- 目录 `agents_root/<id>/memory/`，文件名 `YYYY-MM-DD.md`。
- 落盘即入 FTS5：`kind=note`、`key=<agent_id>:<date>`、正文为文件全文，复用 `Store#index_memory`；
  新增按 key 删除接口，供删除与改名同步。
- 触发：启动时扫描已注册 agent 的 `memory/` 目录做存量回填（memo 标记可重入，失败只告警不阻断启动）；
  运行期对目录做非递归 watch，增、改、删同步索引。
- 归属：`memory.search` 增可选 `kind` 过滤；`kind=note` 的条目按调用方 agent 归属过滤（key 前缀即
  agent_id），模型侧不得命中其他 Agent 的笔记。reception 默认档继续不含 `memory.search`。
  既有的全局 `memory.save` 条目归属不在本期；#950 的检索权限模型只裁决 transcript 检索并把该项列为非目标
  （[transcript-full-text-search.md](transcript-full-text-search.md) §3），如需收口另案提案。
- 与 M11.5 的衔接（#950 / M11.5-WP1 #971 已落地）：会话行 `kind='session'`、键 `<session_key>:<transcript_id>`（以
  `agent:` 开头、以 `:<整数>` 结尾），与 note 行键 `<agent_id>:<date>` 键空间不相交；`Store#index_memory` 的按 key
  删除加 `kind` 限定且签名不变（`DELETE FROM search WHERE key = ? AND kind = ?`），不再波及同键他类行；
  `Store#search_memory` 缺省排除 `kind='session'`（显式 `kind=session` 亦为空），模型侧 `memory.search` 拒收保留
  `kind=session`，会话原文只经 `session.search` / `sessions.search` 按范围检索。

### 4.5 巩固 fiber

- 组件：`MemoryConsolidator` 是独立 supervisor 子树，自带 start/stop 与周期扫描；gateway run 启动、
  shutdown 停止、reload 再装配复用实例（同 `IdleSealer`）。
- 对象与游标：按 Agent 扫描。memo 记「上次巩固读到的最大 transcript id」与时间；首次启用时游标取
  当前最大 id，不回填历史。
- 输入：该 Agent 全部非 archived、非 `fork_child` 会话中 id 大于游标的 user / agent 行，按 id 升序。
  总量超字符上限时截尾保最近并记日志。
- 触发（Q3）：以下任一满足即触发，先到者触发。同一 Agent 同时至多一个巩固在途；触发后新到的消息
  留给下一轮。
  - 未巩固消息数达到 `window`；
  - 该 Agent 全部会话闲置达到 `idle_after`，且存在未巩固消息。
- 模型调用：走该 Agent 绑定的 Provider 实例（`Pool#for_agent`，与 `LLMCompactor` 同一取法），
  不共用全局 provider。输入为当前 MEMORY.md、USER.md 与本轮消息；提示词只输出两份新全文。
- 写回：输出非空且不超上限才原子整写。写回前比对读入时的文件指纹，文件在巩固期间被改（人手改）
  则放弃本次写回并记账本。USER 产出先过敏感过滤（§4.6）。写回成功后推进游标。
- 失败（Q4）：模型调用失败、输出为空或超限、写回失败时，保留旧 MEMORY.md 与 USER.md 原样，
  游标不推进，账本记一条失败（原因类别，不含正文），不阻断 turn。同一批消息不自动重试；
  有新消息到达后可再次触发。
- 账本：`memory.consolidated`（游标区间、消息数、是否截断、耗时、输出字节数）与
  `memory.consolidation_failed`（原因类别）。载荷不含消息正文与模型输出。

### 4.6 USER.md 隐私最小化

- 写入口统一过滤（Q5）：巩固产出与管理面 `memory.write` 写 USER.md 时，逐条匹配敏感内容模式——
  凭证形态（`api_key=` / `token:` / `Bearer` 片段 / 私钥块）、证件与账号形态（身份证、银行卡、手机号）。
  命中则该条不写入，回执或日志给出被过滤的条数与类别，不回显内容。
- 过滤只在写入口。人可直接编辑文件，读取与注入不过滤：文件内容即用户意图。
- 既有 `SENSITIVE_KEYS`（`src/tools/registry.cr`）是按参数名做的日志脱敏，不适用于正文；
  本期新增正文模式集，集中定义在 `src/agents/memory/`。

### 4.7 配置

继承链与闲置封口同构：内置默认 → `gateway.memory.*` → `agents.<id>.memory.*`，字段可空回退，
解析单点。既有的 `memory.window`（turn 历史尾部条数）语义不变；spec §6.2 的巩固阈值落在
`memory.consolidate.window`，两者不再同名。

```yaml
gateway:
  memory:
    inject: { soul: 4000, memory: 2000, user: 1000 }  # 各层 token 预算；0 = 不设限
    consolidate: { enabled: true, window: 50, idle_after: 30m }
    history: { max_lines: 2000, entry_chars: 200 }
agents:
  writer:
    memory:
      window: 50                                       # 既有字段：turn 历史尾部条数
      inject: { enabled: false }                       # 按 agent 关闭注入
      consolidate: { enabled: false }                  # 按 agent 关闭巩固
```

- `inject.enabled` 默认 true；`consolidate.enabled` 默认 true（与闲置封口同一姿态，同为后台 LLM 作业）。
- 非法值（负数、未知时长串）装载期拒绝，判据与 `idle_after` 相同。
- 配置变更经既有热更新生效：下一个 turn 用新预算，下一轮扫描用新触发条件。

### 4.8 管理面 `memory.*` 命令闭集

服务层单点，IPC 与 HTTP（`/api/v1/memory.*`）同形。

| 命令 | 入参 | 回执 |
|---|---|---|
| `memory.list` | `agent_id` | 五层文件的存在、字节、行数、修改时间；每日笔记按日期倒序 |
| `memory.read` | `agent_id`、`layer`、可选 `date` | 全文 |
| `memory.write` | `agent_id`、`layer`、`content`、可选 `date`、可选 `expected_sha256` | 写回后的字节与 sha256 |
| `memory.status` | `agent_id` | 注入生效预算与开关、上次巩固时间 / 游标 / 结果、在途状态、已索引笔记数 |

- `layer` 取值为 §4.1 的五个层名。`memory.write` 只接受 memory / user / note：SOUL 归 `agents.*`
  发布原语，HISTORY 只由宿主追加，二者拒写。写 USER 过敏感过滤；写每日笔记后即索引。
- `expected_sha256` 与磁盘内容不符回 409，保护人手改不被管理面覆盖。
- 鉴权与审计：读命令沿用只读口径；`memory.write` 走 M9.1 写命令管线（鉴权、审计）。
  账本 `memory.written`（agent、层、字节数）不含正文。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/06-session-memory.md` §6.2 | 五层落地口径、巩固触发与失败语义；巩固阈值写作 `memory.consolidate.window`，澄清 `memory.window` |
| `spec/09-admin-protocol.md` §9.2 | `memory.list / read / write / status`；`memory.search` 的 `kind` 与归属过滤 |
| `spec/03-core-concepts.md` 配置树、`spec/11-hot-reload.md` §11.3 | `memory.*` 配置链与热更新 |
| `spec/13-module-layout.md` | `src/agents/memory/` |
| `examples/config.example.yaml` | `memory.*` 示例 |
| `docs/design/README.md` 与 proposals 索引 | 本契约条目 |
| CHANGELOG | `[Unreleased]` 条目 |

## 6. 验收口径

每条可在隔离实例复现（脚本化 provider、临时目录）：

- E1 层闭集：五个层名与路径由单点解析；缺失层读取返回空且不建文件。
- E2 注入：有 MEMORY.md 与 USER.md 的 agent，provider 请求的 system 消息依次含 SOUL、MEMORY、USER
  定界段，其后为技能索引与工具协议。
- E3 缺失层：只有 SOUL.md 的存量 agent，MEMORY 与 USER 段不出现、不报错。
- E4 预算：层超预算时保留头部、尾部有截断标注；预算 0 不截断。
- E5 关闭对照：`inject.enabled: false` 时 system 消息与本期之前逐字节一致。
- E6 手改生效：修改 MEMORY.md 后下一 turn 即读到新内容，无需重启。
- E7 fork 快照：include 含 `system_prompt` 时，快照带三层注入段（冻结）。
- E8 HISTORY：每完成一个 turn 追加一行；超上限丢最旧；追加失败不影响回复。
- E9 笔记索引：写入 `memory/YYYY-MM-DD.md` 后 `memory.search` 可命中；删除后不再命中；
  存量笔记启动回填可重入。
- E10 归属过滤：模型侧 `memory.search` 命中不到其他 Agent 的笔记；reception 默认档无 `memory.search`。
- E11 阈值触发：未巩固消息数达到 `window` 后一轮扫描内触发巩固，MEMORY.md 被整写，游标推进。
- E12 闲置触发：未达 `window` 但闲置达到 `idle_after` 时触发。
- E13 provider 归属：巩固调用的是该 Agent 绑定的 Provider 实例（双 agent 各自的 provider 收到请求）。
- E14 失败语义：模型失败、空输出或超限输出时旧 MEMORY.md 字节不变、游标不推进、账本有失败记录
  且不含正文；同一批消息不自动重试。
- E15 手改保护：巩固期间文件被改则放弃写回并记账本。
- E16 USER 过滤：含凭证、证件、手机号形态的产出不写入 USER.md，回执报类别与条数、不回显内容。
- E17 管理面：四命令 IPC 与 HTTP 同形；`memory.write` 写 SOUL / HISTORY 被拒；写 USER 过滤；
  账本不含正文。
- E18 对照组：未配置 `memory.*` 的存量配置装载、热更新与 turn 历史尾部条数（`memory.window`）
  行为不变。

## 7. 工作包切片（M11.3）

2026-12-20 排入 M11 子期 M11.3，期子卡 #955；
WBS 见 [m11-agent-memory-layers.md](../plan/wbs/m11-agent-memory-layers.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 五层记忆文件原语与配置：层闭集、读取、原子写、HISTORY 轮转、敏感过滤、配置链 | 1.5–2.5 pd | #956 |
| WP2 | 启动注入：`turn_system_prompt` 前置三层、独立预算与截断、fork 快照共用、开关 | 1.5–2.5 pd | #957 |
| WP3 | HISTORY 追加与每日笔记入 FTS5：turn 收尾追加、落盘即索引、回填、归属过滤 | 1.5–2.5 pd | #958 |
| WP4 | 巩固 fiber：双触发、agent 绑定 provider、原子整写与手改保护、失败语义、账本 | 2.5–4 pd | #959 |
| WP5 | 管理面 `memory.*` 命令：`list / read / write / status` 的 IPC 与 HTTP 同形 | 1.5–2.5 pd | #960 |
| WP6 | 契约与文档回写：spec 03 / 06 / 09 / 11 / 13、示例与迁移说明 | 1–1.5 pd | #961 |
| WP7 | 独立验收：E1–E18、对照组与 v0.9.0 门禁增补 | 1.5–2.5 pd | #962 |

合计 11–18 pd。WP1 → WP2；WP1 → WP3；WP1 → WP4；{WP3, WP4} → WP5；{WP2, WP5} → WP6 → WP7，
GitHub 原生 `blocked_by`。无跨期边：记忆目录约定、supervisor 子树、agent 绑定 provider 取法与
turn 收尾挂点均已交付，作复用基座；#159 未排期，不建边；#950 已排入 M11.5，
其 WP1 / WP4 以本子期 #958 / #960 为前置（见 [m11-transcript-full-text-search.md](../plan/wbs/m11-transcript-full-text-search.md)）；
#951 已排入 M11.6，其 WP2 以本子期 #957（启动注入）为前置（见 [m11-compaction-token-trigger.md](../plan/wbs/m11-compaction-token-trigger.md)）。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-20 Maintainer 指令「通过排M11」，判 accepted-design。研判评论的六处勾选由 Maintainer 亲手修改
（见闭环确认评论 7880564217），逐项与研判建议项一致；Q3 勾选 A 与 C 两项，按 C 落地。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 启动注入哪几层 | SOUL + MEMORY + USER；HISTORY 与每日笔记不进 prompt |
| Q2 | 预算与截断口径 | 各层独立预算，超限保留头部并在尾部标注截断 |
| Q3 | 巩固触发条件 | 消息数阈值与闲置两条触发都接，先到者触发（勾选 A + C，按 C 落地） |
| Q4 | 巩固失败处置 | 保留旧 MEMORY.md 原样并记一条账本，不重试、不阻断 turn |
| Q5 | USER.md 隐私边界 | 只收稳定偏好；凭证 / 联系方式 / 证件号写入前过滤并提示 |
| Q6 | 与 #159 的先后 | 先内建五层闭环跑通，再按 #159 抽 `memory.backend` |

以下由 Scribe 按提案与研判展开，属裁决的落地细化而非新增裁决；如需改动在裁决评论下追加说明：

1. Q3 的 A 不取「同步 trim 会话」：会话裁剪已由话题段机制承担（`memory.window` 截尾与闲置封口），
   A 只保留其触发条件。
2. 配置键形状：`memory.inject` / `memory.consolidate` / `memory.history`，巩固阈值写作
   `memory.consolidate.window`，与既有的 `memory.window`（turn 历史尾部条数）分开。
3. 默认值：注入预算 SOUL 4000 / MEMORY 2000 / USER 1000 token，预算 0 不设限；注入与巩固默认开启。
   注入默认开启是行为变更——存量 agent 的默认 SOUL 文案进入 prompt，可按全局或按 agent 关闭。
4. Q4「不重试」的落地：同一批消息不自动重试；有新消息到达后可再次触发。
5. 游标首次取当前最大 transcript id，不回填历史。
6. HISTORY 只由 turn 收尾追加、不入 FTS5；每日笔记索引 key 为 `<agent_id>:<date>`，
   模型侧按归属过滤。
7. 管理面四命令闭集，`memory.write` 只写 memory / user / note 三层。
8. fork 快照的 `system_prompt` 段与主 turn 共用同一组装函数。

## 9. 风险与兼容性

- **注入是行为变更**：存量 agent 的人格文案首次进入 prompt，回复风格可能变化；关闭开关即逐字节回到
  此前（E5）。注入会增大每个 turn 的 system 消息，预算上限控制体积。
- **巩固覆盖人手改**：靠写回前的文件指纹比对守住（E15）；管理面写命令靠 `expected_sha256` 守住。
- **后台 LLM 成本**：巩固默认开启，按 Agent 周期扫描；阈值与闲置条件同时可配，可按 agent 关闭。
- **笔记越权**：每日笔记入全局 `search` 虚表后，靠 key 前缀的归属过滤守住（E10）；既有的
  `memory.save` 全局条目不在本期收口；#950 的检索权限模型把该项列为非目标，收口须另案提案。
- **与 #950 / #951 的衔接**：三者都动检索层或 token 估算。本期复用 `Store#index_memory` 与
  `IdleSealer#estimate_tokens`（现委托 `TokenEstimate`）的估算口径，不新增第二套；#951 排期后若改这些接口，须同步本契约 §4.4；#950（M11.5）只给 `index_memory`
  的删除加 `kind` 限定、不改签名；#951（M11.6）把估算抽成 `TokenEstimate`，`IdleSealer#estimate_tokens` 保留为委托入口、
  签名不变。两者已在 §4.4 同步。
- 存量用户不受影响：未配置 `memory.*` 时，除注入外装载、热更新与 turn 历史截尾行为不变（对照组）。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些
  scope 时 `claim` 报重叠，属并行限制而非元数据错误。

## 10. 未验证与来源

- 代码事实核实：2026-12-20，macOS arm64，origin/main `22d842b`；源码阅读。
- 未实测：多会话 Agent（M11.1 落地后一个 Agent 对应多个外部对话）的巩固输入规模与耗时、
  真实模型下的巩固质量与敏感过滤命中率、`memory/` 目录 watch 在三平台 file_watcher 后端上的
  事件粒度；本文为设计定稿而非实现验证，实现后由 M11.3-WP7 按契约 §6 复跑。
- 源码依据：`src/agents/agents.cr`、`src/agents/reception/reception.cr`、`src/platform/cli/gateway.cr`、
  `gateway_skills.cr`、`gateway_skill_review.cr`、`gateway_plugins.cr`、`src/platform/config/schema.cr`、
  `src/platform/store/store.cr`、`src/platform/store/transcript_source_store.cr`、
  `src/sessions/compaction/idle_sealer.cr`、`settings.cr`、`llm_compactor.cr`、`src/providers/pool.cr`、
  `src/orchestration/fork/snapshot_builder.cr`、`src/tools/executor.cr`、`src/tools/registry.cr`、
  `src/plugins/capabilities.cr`、`src/agents/agent_admin.cr`、`src/admin/service/commands.cr`、
  `src/admin/http/server.cr`。

## 11. 实现偏差与口径回写（M11.3-WP6 #961）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3 记录 M11.3-WP1–WP5 实现相对契约的偏差与口径回写
（PR #1206 清单，本卡 #975 落笔）；只记已裁决 / 已实现事实，不新增契约未裁决行为：

- **身份块已落地（§4.2）**：M11.8-WP1 #1215 已实现身份块，`turn_system_prompt` 固定为身份块 → SOUL → MEMORY →
  USER → 技能索引 → 工具协议 → 前台转介；`identity.inject.enabled` 全局 + per-agent 覆盖，关闭时逐字节退回
  #957 组装结果；fork 快照共用 `IdentityPrompt.build`，role note 语义不变（中英探针与 WP3 文档验收见 #1150）。
- **笔记运行期同步（§4.4）**：非递归目录 watch 以轮询比对 sha256 实现（`NotesWatcher`，gateway 默认 500ms 一轮），
  不依赖 `file_watcher` 事件粒度、三平台一致，只读文件不改磁盘；存量回填 memo 键 `memory:notes:backfill:v1`，
  任一 agent 失败则不落完成标记、下次启动重试，只扫描当前配置已注册 agent。
- **`memory.search` 归属过滤范围（§4.4）**：`owner_agent` 过滤只作用于 `kind=note`（key 前缀 `<agent_id>:`），非 note
  行不受影响；调用方 `agent_id` 取 `session_key` 第二段，缺失时 note 行全部不命中（fail-closed）；
  `Store#search_memory` 捕获 FTS5 语法错误返回空数组并记 warn；M11.5-WP1 #971 后缺省排除 `kind='session'`（显式传
  `session` 亦为空）；`memory.save` 全局条目不在本期归属收口范围。
- **巩固实现细节（§4.5）**：扫描周期 30s；输入字符上限 48000（超限截尾保最近）；输出上限 MEMORY 32000 / USER 16000
  字符；输出解析兼容 JSON（含围栏）与 `MEMORY.md` / `USER.md` 分节回退；失败原因闭集
  `provider_failed / empty_output / invalid_output / output_too_large / fingerprint_changed / write_failed`；
  `blocked_after` memo 抑制同一批消息直到出现更大 id 的新消息，成功后清除；写回先 MEMORY 后 USER，任一步抛错恢复
  两份旧文件；账本 `memory.consolidated` 另带 `messages_included`、`memory_bytes`、`user_bytes`、`user_filtered`、
  `user_filtered_categories`（均不含正文）；gateway 在 `wire_compaction` 装配并复用 consolidator 实例，reload 只更新
  provider 解析闭包。
- **配置链范围（§4.7）**：`Settings.resolve` 只解析 `inject` / `consolidate` / `history` 三组字段（内置默认 →
  `gateway.memory` → `agents.<id>.memory`）；既有 `memory.window` 不在该链内，仍由 `Gateway#agent_turn` 以
  `agents.<id>.memory.window`（默认 50）读取，`gateway.memory.window` 不被消费（schema 共用 `MemoryConfig`）；
  Loader `validate_memory` 校验负预算、非正 `window` / `max_lines` / `entry_chars` 与非法 `idle_after`，重载失败保留旧配置。
- **管理面鉴权与回执（§4.8）**：按 2026-12-16 收紧裁决，`memory.list / read / status` 与 `memory.write` 一样要求
  token（唯一匿名命令仍为 `sessions.list`），与 §4.8「读命令沿用只读口径」旧表述不同，实现以 spec 09 §9.2 与
  `CommandRegistry` 为准；`memory.read` 额外回 `exists` / `bytes` / `sha256`（缺失层 `sha256` 为空串摘要），
  `memory.list` 的 `note` 层给汇总与 `count`，`memory.write` 回执另带 `filtered` / `filtered_categories` / `indexed`；
  `memory.status` 的 `consolidation` 读 memo 键与账本最近结果，`inflight` 读进程内 consolidator 实例
  （`MemoryConsolidator.current` 类入口，gateway 每进程单实例）；`memory.written` 账本 note 另带 `date`，审计失败只告警
  不回滚。四命令并入后基线 72 条，M11.5-WP4 #974 并入 `sessions.search` 后现为 73 条（spec 09 §9.3）。
- **文件原语（§4.1）**：`AgentInstance#memory_write` 委托 `Store#write_file`，改为临时文件 + rename 原子写（`0o600`），
  `memory_read` 仍缺失返回 nil；`Store#write(Layer::User, ...)` 与 `write_user` 统一过 `Sensitive` 过滤；HISTORY
  追加全局互斥并单行归一化。
