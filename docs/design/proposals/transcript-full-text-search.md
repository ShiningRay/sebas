# transcript 自动入 FTS5：会话全文检索覆盖增量与存量（Proposal）

> 状态：**accepted**（2026-12-20 定稿）；实现进度以期子卡 #970 为准。
> Tracking：[Proposal #950](https://github.com/ShiningRay/sebas/issues/950)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/950#issuecomment-7881552586)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/950#issuecomment-7879260679)。
> 关联：[#949](https://github.com/ShiningRay/sebas/issues/949) Agent 记忆分层、
> [agent-memory-layers.md](agent-memory-layers.md)（每日笔记入同一张 `search` 表）、
> [topic-segment-compaction.md](topic-segment-compaction.md)（会话内取回工具先例）、
> [fork-join-semantics.md](fork-join-semantics.md)（分身只读档）、
> [spec/06](../spec/06-session-memory.md) §6.1 / §6.2、[spec/09](../spec/09-admin-protocol.md) §9.2、
> [M11.5 WBS](../plan/wbs/m11-transcript-full-text-search.md)。
> 本文职责：定义会话消息进 `search` 虚表的范围与键、中文可检索的文本规范化、增量索引与存量回填、
> 检索权限模型（模型侧限本会话、管理面全局）、删除同步与验收口径。
> 修订记录：2026-12-20 初稿，按研判勾选项定稿并排入 M11 子期 M11.5
> （研判 Q1–Q4 取勾选项；§7 落卡号，§8 转裁决记录）；2026-12-24 按 #971–#974 已合入实现回写 §11（M11.5-WP5 #975）。

## 1. 背景

#950 指出：spec §6.2 写明「FTS5 检索：会话与记忆全文索引建在主 SQLite」，§6.1 也写「老消息永远留在存储不删，
配 FTS5 事后检索」；而实现里只有 `memory.save` 显式写入的条目进了 `search` 表，`append_transcript` 不碰它。
结果是历史消息虽永留 SQLite 与 JSONL，模型与管理面都只能按段摘要（`session.topics` / `session.topic_read`）
或尾部窗口（`session.read`）找回，没有关键词检索。

2026-12-20 Maintainer 在研判评论勾选 Q1–Q4 并指令「通过 #950 并排 M11」。定稿前逐项对照 main，三处事实与
提案 / 研判的表述不符：模型回复的 role 是 `agent` 而非 `assistant`（§4.1）；`unicode61` 分词下中文词搜不到
（§4.2）；`sessions.gc` 会删除已归档会话的 transcripts 行（§4.5）。本契约据此落地，勾选项的结论不变。

## 2. 现状与差距（2026-12-20 main `025ce71` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| `search` 为 FTS5 虚表：`kind UNINDEXED, key UNINDEXED, body`，`tokenize='unicode61'` | `src/platform/store/store.cr`（建表语句） | 无会话范围列；分词不支持中文子串（§4.2） |
| 写入只有 `index_memory(kind, key, body)`：先 `DELETE … WHERE key = ?` 再 INSERT；唯一调用方是 `memory.save` | `src/platform/store/store.cr`（`index_memory`）、`src/tools/executor.cr`（`MemorySaveTool`） | `key` 是 UNINDEXED 列，按 key 删除是整表扫描；逐行调用会让回填退化成平方级 |
| 检索只有 `search_memory(query, limit)`：`MATCH` 后 `ORDER BY rank`，无 kind 与会话过滤；FTS5 语法错误降级为空结果 | `src/platform/store/store.cr`（`search_memory`） | 会话行入表后若不加过滤，任何 agent 可全局搜到所有会话原文 |
| `append_transcript` 写 SQLite 行、JSONL 与 `transcript.appended` 事件；`write_join_report` 在事务内直接 INSERT | `src/platform/store/store.cr`（`append_transcript`、`write_join_report`） | 两处都不写 `search` |
| transcripts 的 role 词表：`user`、`agent`（模型回复，构造 provider 消息时映射为 assistant）、`tool`、`compaction`、`system` | `src/agents/transcript_messages.cr`（role 映射）、各 `append_transcript` 调用点 | Q1 的「assistant」在库里是 `agent` |
| `memory.search` 在默认工具面（`tools.allow` 缺省 `["*"]`）与 fork 只读默认档 `DEFAULT_READ_ONLY` 内 | `src/platform/config/schema.cr`（`allow` 缺省）、`src/orchestration/fork/capability.cr` | 收敛必须先于第一条会话行入表 |
| reception 默认档 `READ_ONLY_TOOLS = %w[session.read]`，注释指明不含 `memory.search`（CWE-862） | `src/agents/reception/reception.cr` | 本期不改动 |
| `session.read` 的越权防护：模型给的 `session_key` 与上下文不符即 `scope_denied` | `src/tools/executor.cr`（`SessionReadTool`） | 新工具沿用同一口径 |
| 存量回填先例：memo 标记、失败只告警、下次启动重试；在 `Store` 初始化内同步执行 | `src/platform/store/transcript_source_store.cr`、`src/platform/store/store.cr`（初始化） | Q3=A 要求改到启动后的后台 fiber 分批 |
| Store 连接池 `max_pool_size=1`、`checkout_timeout=5` | `src/platform/store/store.cr`（`initialize`） | 后台批任务不得长时间持连接 |
| 会话状态机 active / dormant / archived；`gc_archived` 导出 JSON 后在同一事务 `DELETE FROM transcripts` 并写 `archived_path` | `src/sessions/lifecycle/lifecycle.cr`（`gc_archived`） | 已回收会话须同步清索引（§4.5） |
| 会话键严格五段 `agent:<agent_id>:<account_id>:<channel_type>:<peer>`，peer 可含 `/` 不含 `:` | `src/agents/pool.cr`（`session_key`）、`src/platform/store/session_query_store.cr`（`SessionKey`） | 从键里切出会话键须按最右一个冒号 |
| `IdleSealer` 是独立 supervisor 子树：自带 start/stop、不挂 scheduler、热更新复用实例 | `src/sessions/compaction/idle_sealer.cr`、`src/platform/cli/gateway_plugins.cr`（`wire_compaction`） | 索引器沿用同一装配形态 |
| 匿名白名单仅 `sessions.list`；新增读命令不得照此类推 | `src/admin/service/commands.cr`（`ANONYMOUS_READ`）、[spec/09](../spec/09-admin-protocol.md) §9.2 | 全局检索命令必须 token |

## 3. 目标与非目标

目标：

- 会话消息（user 与模型回复）自动进 FTS5，中文可按词搜回原文。
- 存量库启动后后台分批回填，断点可续，不拖慢启动、不阻塞 turn。
- 模型侧只能检索当前会话；全局检索只经管理面命令；`memory.search` 命中不到会话行。
- 结果从 `transcripts` 表渲染并标注会话状态；归档会话与 `fork_child` 一并在检索面内。

非目标：

- `memory.save` 全局条目的归属（是否按 agent / account 隔离）：`kind=memory` 行为不变。
  [agent-memory-layers.md](agent-memory-layers.md) §4.4 把该项指向本提案的检索权限模型，但 Q2 只裁决 transcript
  检索；如需收口另案提案。
- 既有 `kind=memory` / `kind=note` 行的中文检索：规范化只作用于 `kind=session` 行与新的查询路径。
- 已 GC 归档会话的检索（正文已随 `archived_path` 导出 SQLite）。
- 检索 GC 导出文件、语义 / 向量检索、OR 与通配语法、按 role 过滤、结果排序调优。
- reception 默认档、fork 只读默认档与 workflow `KNOWN_TOOLS` 的工具面扩张；sebas-web 独立仓的界面。
- 索引器的配置开关：周期、批量与退避取内置常量。

## 4. 设计

### 4.1 索引范围与键（Q1=A、Q4=A）

- 行范围：`role ∈ {user, agent}`。`tool`、`compaction`、`system` 行不入索引——段摘要经 `session.topics` /
  `session.topic_read` 取回，工具回包与 join 报告不在全文检索面。e2e harness 写入的 `assistant` 行不入闭集。
- 不区分会话状态与类型：active / dormant / archived、user / fork_child / subagent / collaboration 一律入索引。
  `fork_child` 的行归属分身会话自身的键，不并入父会话。
- `kind = session`；`key = "<session_key>:<transcript_id>"`，`transcript_id` 即 `transcripts.id`。会话键本身含冒号，
  解析按**最右一个冒号**切分。
- `body` 是规范化后的正文（§4.2），只用于命中。**索引行不是真相**：结果一律按 `transcript_id` 回 `transcripts` 表
  取原文、角色、时间与来源。
- 同一行至多一条索引行：键由不可变的行 id 构成，写入路径保证不重复（§4.3）。

### 4.2 文本规范化与查询规范化（中文可检索）

事实：`unicode61` 把连续的字母数字字符当成一个 token，CJK 表意文字属于字母数字类——中文整句到标点为止是
一个 token。本机 SQLite 3.51.0 实测：`北京` 对「我今天去了北京开会」零命中（§10）。按提案原样落地，中文会话
搜不到任何词。

- 入库规范化 `SearchText.normalize_body(text)`：每个 CJK 字符（Han、假名、谚文音节）与其相邻字符之间插入
  一个空格，其余字符原样保留。例：`我今天去了北京` → `我 今 天 去 了 北 京`。
- 查询规范化 `SearchText.to_match(query)`：同一规则切分后，查询里原本相邻的 CJK 单字组成一个带引号短语，
  其余字母数字串各自成一个带引号短语；短语之间为 AND。例：`北京开会` → `"北 京 开 会"`；
  `OpenAI 发布会，几点` → `"OpenAI" "发 布 会" "几 点"`。
- 查询不再透传 FTS5 语法：引号、`OR`、`*`、括号、冒号一律按字面处理，因而不会产生语法错误；大小写折叠由
  `unicode61` 负责。规范化后没有任何短语的查询（空串、纯标点）直接返回空结果，不查库。
- 命中是子串语义：短语要求各字符在原文中连续。
- 规范化是纯函数、单点定义（`src/platform/store/search_text.cr`），入库与查询共用；CJK 判定按 Unicode 区块，
  不复用 token 估算的 `ord >= 0x2E80` 粗估口径。
- 不改 `search` 表的 tokenizer：改 tokenizer 须重建虚表并连带重索引 `memory` / `note` 行；内建 `trigram` 对少于
  3 个字符的查询不命中（中文词以双字为主）。取舍数据见 §10。
- 首版只处理 CJK；其余不以空格分词的书写系统维持 `unicode61` 原样。

### 4.3 增量索引与存量回填（Q3=A）

组件 `TranscriptIndexer`（`src/sessions/search/transcript_indexer.cr`）：独立 supervisor 子树，同 `IdleSealer`——
自带 start/stop、不挂 scheduler；gateway run 启动、shutdown 停止、reload 复用实例。

- **游标驱动，不设内存队列**。memo `transcript_search_cursor` 记 `{"v": <索引格式版本>, "id": <已索引的最大
  transcripts.id>}`。索引器按周期（默认 1 s）比较 `MAX(transcripts.id)` 与游标，大于游标即分批追平。
- 增量与存量回填是同一条路径：首次启动游标为 0，回填即从 0 追平；进程崩溃后从已提交的游标继续。
- 覆盖全部写入方：`append_transcript`、`write_join_report` 与任何直接写 `transcripts` 的路径都不需要改。
  **append 关键路径零改动**——不加 FTS 写、不加回调、不加锁。
- 单批一个事务：读 `id > 游标` 的至多 500 行（`ORDER BY id`）→ 按 §4.1 过滤 role → 规范化 → 写索引行 →
  写游标。任一步失败整批回滚、游标不动、留待下轮重试。
- 持连接上限：单批事务预算 50 ms，超时在当前行截断本批；批间 `Fiber.yield` 并让出至少 20 ms，**批间不持有
  数据库连接**（连接池只有一个连接，`checkout_timeout` 为 5 s）。
- 可见性延迟：行落库到可检索的延迟为一个索引周期加排队批次。管理面命令回 `indexed_through`（当前游标）：
  `id ≤ indexed_through` 的行保证已处理。
- 失败只 `Log.warn`，不阻断 turn、不阻断启动；同一游标连续失败 3 次后退避至最长 60 s，成功后恢复。
- 索引格式版本：memo 的 `v` 与代码常量不等时，先清空 `kind='session'` 行、游标归零，再分批重建。游标只前进；
  手工回拨会重复索引，禁止。
- 不经 gateway 的写入（spec、一次性 CLI、e2e harness）由下次 gateway 启动后的追平补齐；测试用
  `TranscriptIndexer#drain` 同步追平。

### 4.4 检索权限模型（Q2=A）

存储层单点 `Store#search_transcripts`：入参为规范化后的 MATCH 串、会话键前缀（nil 为全局）、条数与偏移。
SQL 固定为 `search MATCH ? AND kind = 'session' AND substr(key, 1, ?) = ?`——范围用 `substr` 等值比较而非
`LIKE`（会话键含 `_` 与 `%`，通配会放宽范围）。取数后按 `transcripts` 真值校验：解析出的 `transcript_id`
须能取到行，且行的 `session_key` 与范围一致；不符即丢弃并 `Log.warn`。**权限判定只取决于这一步校验**，
不取决于 SQL 过滤。

收敛（先于第一条会话行入表）：

- `Store#search_memory` 缺省排除 `kind='session'`，调用方不传参即安全；`memory.search` 的 `kind` 可选值不含
  `session`，传了即 `invalid_args`。
- `memory.save` 的 `kind` 拒收保留值 `session`：否则可借同键覆盖真实索引行，让不含关键词的行被命中。
- `index_memory` 的按 key 删除加 `kind` 限定（签名不变）：删除不再波及同键的他类行。

模型侧 `session.search`：

- 只读工具（`SideEffect::ReadOnly`、`ReplaySemantics::Safe`、`Risk::Low`），进默认工具面并受 `tools.allow`
  裁剪；不进 workflow `KNOWN_TOOLS`。
- 入参 `query`（必填，不超过 200 字符）、`limit`（可选，默认 10，上限 20）。**范围固定为上下文的会话**，
  不接受模型指定会话——传了 `session_key` 且与上下文不符即 `scope_denied`，与 `session.read` 同口径。
- 输出每行 `#<cursor> <created_at> [role] <来源标记>: <摘录>`：`cursor` 即 `transcripts.id`；来源标记与
  `session.read` 同一渲染（`Agents::TranscriptMessages`）。按 `rank` 排序，同分按 id 倒序。
- 摘录以首个命中短语在原文中的首次出现位置为中心取 300 字符窗口，截断处标 `…`；定位不到取正文头部。

reception 与 fork：

- reception 默认档不变（仍只有 `session.read`）：不含 `session.search`，继续不含任何全局检索。
- fork 只读默认档 `DEFAULT_READ_ONLY` 不变。fork 显式声明且父 `tools.allow` 允许可获 `session.search`，
  范围仍是分身自身会话。

管理面 `sessions.search`（新命令，IPC 与 HTTP 同形；`GET /api/v1/sessions.search`）：

- **须 token**，不进匿名白名单：结果是会话原文，与 `sessions.read` 同级。
- 入参：`query`（必填，不超过 200 字符）、`session_key`（可选，精确）、`agent_id`（可选，会话键第二段）、
  `limit`（1–100，默认 20）、`offset`（不小于 0，默认 0）。`session_key` 与 `agent_id` 同时给出时取交集。
- 出参：`query`、`scope`、`indexed_through`、`truncated` 与 `matches[]`；每项含 `cursor`、`session_key`、
  `agent_id`、`session_kind`、`session_status`、`role`、`created_at`、`source`（有则带）、`excerpt`。
  `session_kind` / `session_status` 取自 `sessions` 表，无行时为 `null`。
- 非法参数（缺失、空白、超长、`limit` / `offset` 越界）`error_response`，不静默回退默认；handler 以返回值
  表达失败，不向分发循环抛裸异常。
- 只读：不落账本、不触发 hook、不写 `transcript.appended`。

### 4.5 删除同步与重建

- `transcripts` 正文列没有 UPDATE 路径（迁移 v20 的回填只写 `source` 列），原文不改写；唯一的删除路径是会话 GC。
- `Lifecycle::Store#gc_archived` 在删除 `transcripts` 行的**同一事务内**删除该会话的索引行（`kind='session'`
  且键以 `<session_key>:` 开头）。该删除是一次扫描，由人工确认触发，可接受。事务回滚时索引行一并保留。
- 已 GC 的归档会话不在检索面：正文已随 `archived_path` 导出；`session_status = archived` 的命中只来自尚未
  回收的归档会话。
- 重建入口只有 §4.3 的格式版本切换。

### 4.6 装配与热更新

- gateway 在 `wire_*` 模块装配（`src/platform/cli/gateway_plugins.cr`），不进 `gateway.cr` 主体；shutdown 与
  `IdleSealer` 一同停止。
- 热更新复用运行中的实例：重建实例会既未 start 也漏 stop（#554 核验 m2）。
- 不新增配置键。

### 4.7 兼容与迁移

- 无 schema 迁移：不新增表与列；游标与格式版本落 `memos`；`search` 虚表的 tokenizer 与列不变。
- `memory.search` 对 `kind=memory` 行为零变化；每日笔记（`kind=note`，[agent-memory-layers.md](agent-memory-layers.md)
  §4.4）与会话行键空间不相交——note 键为 `<agent_id>:<date>`，session 键以 `agent:` 开头、以 `:<整数>` 结尾。
  两期都不改 `Store#index_memory` 签名。
- 默认工具面多一项只读工具：存量 agent 默认可检索自己的会话历史，system 前缀的工具清单随之变化。
- 新增管理面命令一条；无新事件、无新账本事件。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/06-session-memory.md` §6.2 | FTS5 说明展开：会话行的范围、键、规范化与可见性延迟；指向本契约 |
| `spec/06-session-memory.md` §6.1.1 | 取回工具段补 `session.search` 一句（范围与越权口径） |
| `spec/09-admin-protocol.md` §9.2 | 会话行增 `sessions.search`；「会话查询」补入参与出参 |
| `spec/13-module-layout.md` | `search_text.cr`、`transcript_search_store.cr`、`transcript_indexer.cr` 与工具文件的落位 |
| `CHANGELOG.md` | `[Unreleased]` 条目（含「默认工具面新增只读工具」的提示） |

## 6. 验收口径

每条可在隔离实例复现（临时目录、脚本化写入、`TranscriptIndexer#drain`）：

- E1 append 路径零变化：索引器未启动时 append 后立即检索不到该行；`transcripts` 行、JSONL 与
  `transcript.appended` 事件与引入前逐项一致。
- E2 增量：user / agent 行落库后在一个索引周期加追平内可被命中；tool / compaction / system / assistant
  行落库后不被命中。
- E3 存量回填：预置各 role 历史的库启动 gateway，启动完成先于回填完成；回填期间 append 照常、无
  `checkout_timeout`；最终 user / agent 行全部可检索。
- E4 断点续跑：回填中途强杀进程，重启后从已提交游标继续；索引行数恰等于 user / agent 行数。
- E5 批原子性：批内注入失败则整批回滚、游标不动、下轮重试成功；连续失败按退避执行且只告警。
- E6 中文检索：`北京` 命中「我今天去了北京开会」；`北京开会` 命中同句、不命中两词不相邻的句子；
  中英混排、单字、大小写不敏感各一例；含引号 / `OR` / `*` / 括号的查询不报语法错误且按字面处理。
- E7 模型侧范围：会话 S1 内检索命中 S1、命中不到含同一关键词的 S2；`fork_child` 内只命中自身；
  跨会话参数 `scope_denied`。
- E8 收敛：只出现在 transcript 里的关键词经 `memory.search` 返回 `(no results)`；`kind=memory` 条目结果
  不变；`memory.save` `kind=session` 被拒；`memory.save` 用与索引行相同的 key 不删除该索引行。
- E9 工具面不变项：reception 默认档工具清单与引入前一致；fork 未声明时无 `session.search`。
- E10 管理面：全局、按 `session_key`、按 `agent_id` 三种范围结果正确；`session_kind` / `session_status` /
  `cursor` / `source` 齐全，无 `sessions` 行时状态为 `null`；非法参数 `error_response`；HTTP 无 token 被拒。
- E11 真值校验：手工插入键指向不存在或他会话行的伪造索引行，不出现在任何结果中且留 WARN。
- E12 删除同步：`sessions.gc`（`archive_confirm=true`）后该会话从 `sessions.search` 消失且 `search` 表
  无残留；GC 事务回滚时索引行保留。
- E13 摘录：窗口以首个命中短语定位，长度不超过 300 字符，截断处带标注；来源标记与 `sessions.read` 同形。
- E14 生命周期：`config.reload` 后索引器仍在运行且只有一个 fiber；shutdown 后停止。
- E15 性能基线（记录实测值）：十万行存量回填在后台完成，单批持连接不超过 50 ms；常见词全局检索与
  会话范围检索的 p95 由 WP6 按本机基线定达标口径并写入验收记录。
- E16 文档同步：§5 清单各项落地，`check_docs` FAIL=0。
- 对照组：`session.read` / `session.topics` / `session.topic_read`、`memory.search`（`kind=memory`）、
  `sessions.list` / `sessions.read`、归档与 GC 不回归。

## 7. 工作包切片（M11.5）

2026-12-20 排入 M11 · v0.9.0 子期 M11.5（#923 七包取 `[11, 0, n]`，M11.2–M11.4 已占用），期子卡 #970；
WBS 见 [m11-transcript-full-text-search.md](../plan/wbs/m11-transcript-full-text-search.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 检索原语：CJK 规范化、范围检索与真值校验、`search_memory` 缺省排除、事务化批量索引写 | 1.5–2.5 pd | #971 |
| WP2 | 索引器：游标驱动子树、分批与让出、退避、gateway 装配、GC 同事务清索引 | 2–3 pd | #972 |
| WP3 | 模型侧 `session.search` 与权限收敛：工具、`scope_denied`、保留 kind、reception / fork 不变项 | 1.5–2.5 pd | #973 |
| WP4 | 管理面 `sessions.search`：IPC 与 HTTP 同形、状态标注、摘录、参数错误 | 1.5–2.5 pd | #974 |
| WP5 | 契约与文档回写：spec 06 / 09 / 13、CHANGELOG | 1–1.5 pd | #975 |
| WP6 | 独立验收：E1–E16、故障注入、性能基线与 v0.9.0 门禁增补 | 2–3 pd | #976 |

合计 9.5–15 pd。WP1 → WP2、WP1 → WP3、WP1 → WP4，{WP2, WP3, WP4} → WP5 → WP6，GitHub 原生 `blocked_by`；
跨期边 #958（M11.3-WP3）→ WP1，#960（M11.3-WP5）→ WP4。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-20 Maintainer 指令「通过 #950 并排 M11」，判 accepted-design。研判评论 Q1–Q4 取勾选项（四个勾选不是
研判首发态：评论 updated_at 晚于 created_at）。四处按代码事实修正或补入表述，勾选项的结论不变，在裁决评论与
本节标明。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 索引范围 | A：只收 user 与模型回复行。**因事实修正**：模型回复的 role 是 `agent`，闭集为 `{user, agent}` |
| Q2 | 检索权限模型 | A：模型侧 `session.search` 限当前会话；全局检索只给管理面命令 |
| Q3 | 回填节流 | A：启动后后台 fiber 分批回填，memo 断点续跑，每批条数与耗时上限 |
| Q4 | 归档与 fork_child | A：全部入索引，检索时标注会话状态 |
| 提案 | 索引时机 | **因事实修正**：由「append 后入队」改为游标驱动的后台追平——`write_join_report` 不经 append 路径，内存队列崩溃即丢；异步、不阻塞、失败只告警的意图不变 |
| 提案 | 键 | `session_key:transcript_id`，按最右一个冒号解析 |
| — | 中文可检索 | **因事实补入**：单字预切分加短语查询（§4.2）；替代方案与实测数据见 §10 |
| — | 删除同步 | **因事实补入**：`sessions.gc` 会删除已归档会话的 transcripts 行，索引须同步清理（§4.5） |

以下由 Scribe 按研判展开，属落地细化而非新增裁决：规范化规则与查询语法（§4.2）；批大小、周期、让出与退避
常量（§4.3）；`substr` 范围过滤加真值校验的双层口径（§4.4）；`memory.save` 拒收 `session` 与 `index_memory`
删除加 kind 限定（§4.4）；`sessions.search` 的入参与出参形状（§4.4）；GC 在同一事务内清索引（§4.5）。
如需改动在裁决评论下追加说明，Scribe 据此修订。

评审请留意四处：① 中文规范化使 `kind=session` 行的 `body` 不是原文（结果一律回表渲染）；② 默认工具面多一项
`session.search`；③ `memory.save` 全局条目的归属被划在非目标，而 M11.3 契约把它指向本提案；④ 索引体量约为
原文索引的 2.3 倍（§10）。

## 9. 风险与兼容性

- **索引体量**：单字预切分后每行约 0.64 KB（十万行 64 MB），约为原文索引的 2.3 倍；百万行量级约 0.6 GB，
  与 transcripts 同库。体量随消息史线性增长，WP6 记录实测。
- **范围过滤在 MATCH 之后**：会话范围检索的耗时与命中总数成正比。本机十万行、查询词出现在每一行的最坏
  情况 137 ms，五十万行外推约 0.7 s；选择性词在毫秒级。若成为问题，备选是把会话范围标签并入 MATCH 做
  预筛（同实验 7 ms），留作后续增量。
- **最终一致**：落库到可检索有一个索引周期延迟；崩溃后未提交的批重做，不丢不重。
- **单连接争用**：批事务持连接过久会阻塞 turn 写入；50 ms 预算与批间让出是硬约束（E3、E15）。
- **明文暴露面**：索引行与 transcripts 同库同权限，不新增静态暴露；动态暴露面由 §4.4 的收敛守住——收敛与
  第一条会话行同子期落地，WP1 先于 WP2。
- **与 M11.3 同改检索层**：`Store#search_memory`、`memory.search` 与 `src/tools/` 由 M11.3-WP3（#958）先行
  调整，本子期 WP1 以其为跨期前置；`src/admin/` 与 M11.3-WP5（#960）重叠，WP4 同理。
- 其他不以空格分词的书写系统（泰文等）仍搜不到词内子串。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。

## 10. 未验证与来源

- 代码事实核实：2026-12-20，macOS arm64，origin/main `025ce71`；源码阅读。
- 分词实测：本机 SQLite 3.51.0（`ENABLE_FTS5`），十万行、每行 63 个汉字加数字，一次性实验脚本未入库。
  - 命中能力：原文 `unicode61` 下 `北京` 对「我今天去了北京开会」零命中；单字预切分后双字词、多短语 AND、
    中英混排、单字均命中。
  - 索引体量：原文 27.5 MB；单字预切分 64.1 MB；双字预切分 87.2 MB；`trigram` 62.2 MB；单字预切分加范围
    标签 65.1 MB。
  - 耗时：十万行单事务写入 1.16 s；常见词全局计数 7.5 ms；会话范围最坏情况用 `substr` 过滤 137 ms、
    范围标签并入 MATCH 7.1 ms。
  - `trigram` 对 2 字查询 MATCH 零命中（`LIKE` 可命中但走扫描）；双字预切分对单字查询零命中。
- 查询计划：`DELETE … WHERE key = ?` 为 `SCAN … VIRTUAL TABLE INDEX 0:`（整表扫描）；带范围过滤的 MATCH
  查询走 `INDEX 32:M3`。
- 未实测：真实规模库（十万行以上）的回填耗时与查询延迟、三平台 libsqlite3 的 `unicode61` 折叠差异、
  索引器与 turn 并发下的连接等待分布——实现后由 M11.5-WP6 按契约 §6 复跑并记录。
- 源码依据：`src/platform/store/store.cr`、`src/platform/store/transcript_source_store.cr`、
  `src/platform/store/session_query_store.cr`、`src/sessions/lifecycle/lifecycle.cr`、
  `src/sessions/compaction/idle_sealer.cr`、`src/tools/executor.cr`、`src/tools/registry.cr`、
  `src/agents/transcript_messages.cr`、`src/agents/reception/reception.cr`、`src/agents/pool.cr`、
  `src/orchestration/fork/capability.cr`、`src/orchestration/dsl/dsl.cr`、`src/orchestration/fork/executor.cr`、
  `src/platform/config/schema.cr`、`src/platform/cli/gateway.cr`、`src/platform/cli/gateway_plugins.cr`、
  `src/admin/service/commands.cr`、`src/admin/http/server.cr`、`src/admin/ipc/session_query.cr`。

## 11. 实现偏差与口径回写（M11.5-WP5 #975）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3 记录 #971–#974 已合入实现相对契约的偏差与落地细化，
以已合入代码与 PR #1202 / #1207 / #1208 / #1209 正文为准；未新增契约未裁决行为：

- **格式版本与键 / 角色（§4.1/§4.3）**：`TRANSCRIPT_SEARCH_FORMAT_VERSION = 1`，memo 键
  `transcript_search_cursor` 存 `{v, id}`（缺失 / 损坏按 v0/id0 处理并走重置重建）；索引只收
  `TRANSCRIPT_SEARCH_ROLES = {"user", "agent"}`、`kind='session'`、`key=<session_key>:<transcript_id>`
  （按最右冒号解析），`body` 为 `SearchText.normalize_body` 规范化正文而非原文；`search_memory` 缺省排除
  `kind='session'`（显式 `session` 亦为空），`index_memory` 按 key 删除限定 `kind`；`Store#delete_memory(key, kind = nil)`
  可带 kind 删除。
- **索引器常量与运行口径（§4.3/§4.6）**：`TranscriptIndexer`（`src/sessions/search/transcript_indexer.cr`）默认
  `SCAN_INTERVAL=1s`、`BATCH_SIZE=500`、`TRANSACTION_BUDGET=50ms`、`INTER_BATCH_DELAY=20ms`、
  `FAILURE_BACKOFF_THRESHOLD=3`、`INITIAL_BACKOFF=2s`、`MAX_BACKOFF=60s`（构造可注入，便于测试与 WP6）；
  单批预算从读行前计时、至少处理首行、超时在下一行前截断；批间 `Fiber.yield` 后至少让出 20ms 且不持连接；同一游标
  连续失败从第 3 次起按 2s 指数增长退避封顶 60s（批次成功或游标变化清零）；`drain` 忽略退避立即追平；`start/stop`
  以 generation 守卫单 fiber，日志源 `sebas.sessions.search.transcript_indexer`。格式版本不等时同一事务清空
  `kind='session'` 行并写当前版本 / id0 后重建（新库缺 memo 首周期同样走该路径，功能等价）。gateway 在
  `wire_compaction` 调 `wire_transcript_indexer` 装配，`run` 启动、`shutdown` 与 `IdleSealer` 同停、reload 复用运行中
  实例；`Lifecycle::Store#gc_archived` 在同一事务用 `delete_transcript_search_for_session`（`substr` 前缀
  `<session_key>:`）清该会话索引行，回滚保留；`append_transcript` / `write_join_report` 未改。
- **存储检索原语（§4.4）**：`search_transcripts(match, session_key = nil, agent_id = nil, limit = 20, offset = 0)`
  固定 `search MATCH ? AND kind = 'session'` 加 `substr(key, 1, ?) = ?` 前缀（会话范围 `<session_key>:`；agent 范围
  `agent:<agent_id>:`；全局无前缀）；同时给出 `session_key` 与 `agent_id` 时先校验第二段一致否则返回空；
  `match.strip.empty?` / `limit <= 0` / `offset < 0` 直接空结果。SQL 取 `ORDER BY rank, rowid DESC LIMIT ? OFFSET ?`，
  取回后按 `transcripts` 真值校验（键最右冒号解析、行存在、键声明会话与行一致、落在请求范围），不符丢弃并 WARN；
  命中按 rank 升序、同分 transcript id 倒序（SQL rowid 仅用于校验前的候选排序）；FTS 查询异常捕获后 WARN 回空；
  真值校验不重查 role（role 闭集由写入路径保证）。
- **模型侧 `session.search`（§4.4）**：`SessionSearchTool`（`src/tools/session_search_tool.cr`）经
  `Tools.default_registry` 进入默认工具面（受 `tools.allow` 裁剪），`ReplaySemantics::Safe` / `Risk::Low` /
  `SideEffect::ReadOnly`；`query` 必填且 >200 字符回 `invalid_args`（空串 / 纯标点规范化后回 `(no results)`，不查库），
  `limit` 默认 10、范围 1..20 且必须为整数；范围固定 `ToolContext#session_key`，模型传 `session_key` 与上下文不符回
  `scope_denied`（非字符串 `session_key` 按未传回退上下文，与 `session.read` 同口径）。输出每行
  `#<cursor> <created_at> [role] <来源标记>: <摘录>`，来源标记用 `MessageSource#tag`（无来源不附标记）；摘录正文 ≤300
  字符时原样（换行折成空格），超长时按查询短语顺序去掉 CJK 预切分空格后在原文定位（先精确后大小写不敏感），以首命中
  位置为中心取 298 字符窗口并按需加 `…` 前缀 / 后缀，定位不到取头部 299 字符 + `…`（总长 ≤300）。`memory.search`
  显式 `kind=session` 回 `invalid_args`（不查库），`memory.save` 保留 `kind=session` 回 `invalid_args`（不写
  memo / index）；reception `READ_ONLY_TOOLS`、fork `DEFAULT_READ_ONLY`、workflow `KNOWN_TOOLS` 不含 `session.search`
  的不变项由 spec 锁定。
- **管理面 `sessions.search`（§4.4）**：`GET /api/v1/sessions.search`（IPC 与 HTTP 同形），`SessionsSearchHandler`
  默认需 token（匿名集合仍仅 `sessions.list`），命令表 73 条；`TranscriptSearchService` 校验 `query` 必填 / 非空白 /
  ≤200 字符，`session_key` / `agent_id` 可选字符串（显式 null 视作未传，空白 / 类型错 400），`limit` 1..100 默认 20，
  `offset` 0..`Int32::MAX` 默认 0，非法参数 400 `error_response` 不静默回退；HTTP 查询串只把可解析的 `after_cursor` /
  `limit` / `offset` 转整数，其余保持字符串交服务层统一报错。出参 `query` / `scope`（`{session_key, agent_id}`，未限定
  为 `null`）/ `indexed_through`（游标 id）/ `truncated`（以 `limit + 1` 探测当前页之后仍有命中；不表示真值校验丢弃的
  伪造行数）/ `matches[]`：每项 `cursor` / `session_key` / `agent_id` / `session_kind` / `session_status`（取
  `sessions` 表，无行 null）/ `role` / `created_at` / `source`（有来源时带 `MessageSource` JSON，与 `sessions.read` 的
  `source` 同形，不另投影 `sender`）/ `excerpt`（首命中短语在原文首次出现位置为中心，token 正则允许标点间隔，总长含
  `…` ≤300，定位不到取头部）；纯标点查询回 200 空 `matches` 且不执行 FTS（仍读游标）。只读：不落账本、不触发 hook、
  不写 transcript。
- **行为变更、验收与未验证项**：默认工具面新增只读工具 `session.search` 属既定行为变更（§4.7）；`sessions.search`
  只读范围含 `session_key` / `agent_id` 交集与无 `sessions` 行状态 `null`（PR #1209）。独立验收 E1–E16、故障注入与
  十万行性能基线归 M11.5-WP6 #976（尚未执行，§6 的 E15 未实测）；本回写只覆盖 #971–#974 已合入实现。
