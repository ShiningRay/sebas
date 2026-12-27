# design.md §6 会话与记忆

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§5](05-multi-account.md) ｜ 下一节：[§7](07-orchestration.md)

## 6. 会话与记忆

### 6.1 会话管理

- **会话键含账号维度**（§3.3）：`agent:<agent_id>:<account_id>:<channel_type>:<conversation_id>`；尾段 `peer` 是外部对话的稳定投递目标（`ConversationTarget.conversation_id`），不是发送者；群聊取平台群 / 频道 ID，私聊通常等于发送者 ID，TUI 为本地 peer；`thread_id` 只随来源元数据携带，不进键（[§5.11](05-multi-account.md)）。
- **路由粒度按对话形态**（OpenClaw §4.1 借鉴，M11 #923/#928）：DM 默认 per-account-peer 隔离（多账号下必须，OpenClaw 教训 5：DM 默认共享是单用户假设，多人/多账号串台后补课）；group/room 按群隔离且必须命中显式 peer Binding，通配 Binding 不匹配群会话（[§3.2](03-core-concepts.md)）；cron/workflow 每次运行独立会话；webhook 按 hook 隔离。
- **历史会话口径（Q2=A）**：升级前按发送者键落库的 Lark 群消息留在原会话，不合并、不迁移、不提供自动修复，来源投影 `conversation_type: unknown`；升级后同一群以 `oc_<chat_id>` 开新会话。WeCom App 回调无会话标识时键仍为 `from`、形态 `unknown`（[§5.11](05-multi-account.md)）。
- **SQLite 主存储 + JSONL 转录双写**：SQLite（WAL）存平台权威状态（会话消息、任务、事件账本、审批）；JSONL 按会话键分文件作**人可读转录归档**（保留 autobot A4 的运维友好性：文件即会话、0o600 权限、可 grep）。
- **消息来源元数据**（渠道 / 账号 / 会话形态 / 作者 / 标题）：Agent 此前只看到裸正文，无从得知消息经哪个渠道、哪个账号、谁发来。
  - **两层来源**：`Bus::InboundMessage.source` 是适配器经 `ConversationTarget` 选填的补充事实 `SourceContext`（会话形态 `conversation_type`、作者 `sender_id`、线程 `thread_id`、标题 `subject`、发送者显示名 `sender_name`，尾置默认 nil）；完整来源 `MessageSource` = channel / account / peer 三元组 + 补充事实，落 `transcripts.source` 列（迁移 v20，JSON 文本）。写路径只用新键；读路径兼容 #924 的旧 `chat_type` / `sender`，会话形态归一到 `p2p` / `group` / `local` / `unknown`。
  - **全程保真**：调度批次与重放按整记录 `from_json` 反序列化（逐字段手取会丢后来追加的尾置字段）。
  - **存量回填可重入**：外部渠道会话的 user 行按五段键回填三元组，内部渠道（协作 / 分身 / 子任务 / hook）会话不回填；完成标记与回填同事务落 memo——版本已记而回填未完成时每次启动重试，失败只告警。
  - **正文不改写**：构造时由 `Agents::TranscriptMessages` 渲染首行来源标记 `[source channel=… account=… peer=… chat=… sender=… subject=… sender_name=… time=…]`——单行、空值不出现、私聊作者与 peer 相同不重复；值做定界符百分号编码，外部字段伪造不出标记边界。标记键仍兼容 #924 的 `chat=` / `sender=`。
  - **同一映射**：主 turn 历史与 fork 快照共用 `Agents::TranscriptMessages`（快照的 tool 行同样转 user，此前各写一份且口径不一）；`session.read` / `session.topic_read` 行首附同一标记。
  - **来源标记昵称**：渲染前经 `NameLookup` 给副本补 `sender_name`（见 §5.11），未命中回退 ID，库内不改写；入站自带（Email / Telegram / DingTalk）透传，查询 Lark / Slack / Telegram / 企业微信应用回调（未真机联调）；覆盖主 turn、fork 快照与 `session.read` / `session.search` / `session.topic_read`。
  - **读出口**：`sessions.read` 条目、`transcript.appended` 事件与归档文件带出 `source`（新键 `conversation_type` / `sender_id` / `thread_id` / `subject`）；`sessions.list.entries[].source` 带 `channel_type` / `account_id` / `account_name` / `conversation_type` / `conversation_id` / `thread_id` / `title` 与 `last_message`，`sessions.read` 带来源的行另投影 `sender: {id, display_name}`（§9.2）。
- **working-set 内存模型**（Pi §2/§6）：只驻留活跃会话（活跃 transcript + live task + inbox），其余落盘；会话内存上界锚定「模型上下文窗口 + 固定余量」而非消息条数——支撑「数年消息史」。
- **compaction**：接近上下文上限时压缩，summary 落在下一 turn 边界；老消息永远留在存储不删，配 FTS5 事后检索（Pi §3 机制）。活跃会话在 turn 边界按 token 阈值自动封口（M11.6-WP2 #981，契约 [compaction-token-trigger.md](../proposals/compaction-token-trigger.md)；§6.1.1）。

### 6.1.1 话题段与 dormant 语义（M4x-TopicSeg-WP1，#539 已实施）

契约正文见 [proposals/topic-segment-compaction.md](../proposals/topic-segment-compaction.md)（§2 段模型、§3 存储、§4 dormant/archived、§10 封口原子性）；本节只记已落地的实现口径与后续包边界。

- **段是 transcripts 上的逻辑分区**：新表 `session_topic_segments`（迁移 v12，DDL 与读写在 `src/platform/store/topic_segment_store.cr`），原文永不改写/删除。
  - sealed 段覆盖本会话 `first_transcript_id ≤ id ≤ last_transcript_id` 的转写；
  - open 段无尾：`last_transcript_id` 恒为 0，取原文用 `id ≥ first_transcript_id`；
  - 首尾相接：下一段 first = 上段尾 + 1，会话首段 first = 1（存量历史整体落入首段，不留空洞）。
- **至多一个 open 段**：部分唯一索引（`WHERE status='open'`）在 DB 级强制；开段是一条自足的 `INSERT … SELECT`（守卫与取号都在语句内），与 `sessions.status` 翻转同事务。
- **dormant ⇄ active 随段迁移**：`Lifecycle#touch` 对非分身会话保证 open 段存在，并把 dormant 翻回 active——**不可逆口径废止**（#525 第 3 项缺口随之解决）；封口后无 open 段即 dormant。
- **封口按 transcript id 锚点**：`Store#seal_topic_segment(session_key, anchor, summary, ...)` 置 sealed 并写入调用方注入的摘要；锚点须落在段首前一位与转写尾之间（越界抛 `StoreError`，整事务回滚）；提交时锚点后已有新原文（封口期间来了新消息）则紧接开启下一段承接、会话保持 active。摘要**只落段行**，不得再写 `role=compaction` 转写——gateway 的 role 映射只转 agent/tool，其余原样透传给 provider。
- **归档口径**：有 open 段先封口（不带摘要）再走既有归档压缩；段已全部 sealed 则不重复压缩；没有任何段（存量未分段会话 / 分身）维持既有口径。置 archived 与归档压缩期间新开段的封口同事务（`Store#archive_topic_segment`），归档会话不留 open 段；存储层封口失败则拒绝归档（fail-closed），不以裸 UPDATE 放行。GC 回收导出 v2 信封（M12.10-WP2 #1169，契约 [session-segment-view.md](../proposals/session-segment-view.md) §5）：`{schema_version:2, session_key, transcripts（旧条目字段 + id 映射）, segments（段行 12 字段闭集，open 已封口不留 open）}`；`SessionArchive.replay` 兼容旧裸数组 v1 整份回放与 v2（按段视图优先，段摘要 + 段范围原文可定位），v1/空 segments 显式标记无段信息，非法/缺必填 `ArchiveUnavailable`；归档段行保留 SQLite 不删除。
- **分身跳过**（§4.3）：`kind='fork_child'` 不建段、不参与 dormant ⇄ active 的话题段迁移。
- **turn 前缀组装**（WP3 #541，契约 §5）：`Gateway#agent_turn` 的 history 由「尾部 N 条原文」改为 `TopicPrefix.build` 组装——有 sealed 段时 = 最近 N 段摘要列表（一条 system 消息，段标识 + 主题 + 摘要 + 未决项标注）+ 当前 open 段原文（截尾 `memory.window`）；无 sealed 段或分身会话退回现状（全部原文截尾），行为不变。N 取 `prefix_segments`（§7.2，逐字段继承 gateway → agents，默认 3；WP2 #540 已接线）；摘要拼接由宿主完成不经插件；§5.1 示例中的 `session.topic_read` 提示句待 WP4 #542 工具落地后再注入，此前不给模型宣传不存在的工具。摘要文本来自段行（WP1 已写入），本包只读取与组装、不生成摘要。
- **取回工具**（WP4 #542，契约 §6）：`session.topics` 列出本会话 sealed 段（seq / 标题 / 时间范围 / 摘要 / 未决标注，seq 倒序，limit 默认 20）——含超出前缀 N 的更老段；`session.topic_read` 按 seq 取段原文（sealed 段取 `[first, last]` 范围、open 段取段首之后全部，id 升序；`max_entries` 截断分页 + `after_id` 游标）。两者只读、越权口径同 `session.read`（session_key 与上下文不符即拒绝），无段会话返回空而非报错。工具经 `Registry#describe` 进入 system 前缀的工具清单，WP3 未预注入的 §5.1 `topic_read` 提示由工具清单承担。
- **管理面段视图**（M12.10-WP1 #1168，契约 [session-segment-view.md](../proposals/session-segment-view.md) §4）：`sessions.segments`（GET，须 token）返回 sealed 段（seq 倒序、字段闭集含 `transcript_count`）与 open 标记 `{seq, first_transcript_id}`/null；`sessions.read` 可选 `segment_seq` 先按段范围夹取再应用 `after_cursor`（raw 路径不变，非法/不存在 400 `invalid_request`；归档回放不接受）；共用取数原语在 `src/platform/store/topic_segment_view.cr`，模型工具仍限当前会话 `scope_denied`。M12.10 验收（WP3 #1170）见 `docs/design/review/m12-gate.md` §14；sebas-web 前端独立仓段卡片/推送刷新未实测/未留证。
- **会话检索工具**（M11.5-WP3 #973，契约 [transcript-full-text-search.md](../proposals/transcript-full-text-search.md) §4.4）：只读工具 `session.search` 范围固定为当前会话（模型传 `session_key` 与上下文不符即 `scope_denied`，与 `session.read` 同口径），按 `rank` 升序、同分 id 倒序返回每行 `#<cursor> <created_at> [role] <来源标记>: <摘录>`；查询规范化与 `transcripts` 真值校验复用 `SearchText` / `Store#search_transcripts`，reception 默认档与 fork 只读档不含该工具。
- **闲置封口作业**（WP2 #540，契约 §2.2/§7.1）：配置链 `gateway.compaction.idle` → `agents.<id>.compaction.idle`（内置默认 `enabled=true` / `idle_after=30m` / `min_tokens=2000`；`idle_after` 支持 30m/2h/90s，loader 校验非法值）。`src/sessions/compaction/idle_sealer.cr` 是独立 supervisor 子树（30s 周期、不挂 scheduler）：open 段闲置 ≥ `idle_after` 且段内原文 token 估计（CJK 按 1、其余 4 字符≈1，首版启发式）≥ `min_tokens` 时，调压缩器生成摘要并按 `last_transcript_id` 锚点原子封口；`fork_child` / archived 不扫描，失败段保持 open 不阻塞 turn（§10）。**压缩器为 `LLMCompactor`**（M7.9-WP1 #424）：装配侧按 agent 取该 agent 绑定 Provider 生成结构化摘要（关键事实/决策/待办/未决问题），转写超 48000 字符时保尾部、失败上抛由 runner 跳过 `compact.after` 且段保持 open；`CompactionTailCompactor` 退为离线/确定性桩，不再是生产路径。
- **封口与压缩可观测性**（M12.8-WP1 #1160，契约 [compaction-observability.md](../proposals/compaction-observability.md) §4–§5）：
  `Store#seal_topic_segment` 成功提交后打一条统一 info——`session_key`、`segment_id`/`seq`、`anchor`（`last_transcript_id`）、
  `summary_tokens`（有值才带）、`sealed_at`、`source`（`idle`/`new`/`archive`/`unknown`）、`event_id`（有则带；
  缺省 `source="unknown"`、`event_id=nil`）；失败/回滚或无 open 段不记成功日志，不写摘要正文/凭据。
  `Lifecycle#seal_segment` 与 `SegmentSealer.seal` 透传可选 `source`/`event_id`：idle 传 `idle`，`/new` 传 `new`+`event_id`
  （旧 `/new` 独立成功行已删除、回执不变），归档传 `archive`，token 触发/run 终态缺省 `unknown`。
  `LLMCompactor` 摘要成功 info 含 `model`、`input_entries`、`input_chars`（输入文本总字符数）、`summary_tokens`
  （截断 info 保留；失败/空摘要/空输入不打成功日志）；`IdleSealer` 每轮扫描结束打 debug `scanned=N sealed=M`
  （`scanned` 为通过 archived/kind/enabled 过滤后的会话数，`sealed` 为本轮成功封口数），既有启动/崩溃/解析失败/
  单会话失败日志保留。提案 §4.1 示例写 `[event=<event_id>]`，实现按 issue/accepted-design 的字段名口径使用 `event_id`。
- **`sessions.list` 封口投影**（M12.8-WP2 #1161，契约 [compaction-observability.md](../proposals/compaction-observability.md) §6）：
  `SessionQueryRow` 增 `sealed_segment_count`/`last_sealed_at`，`session_query_store` 所有构造路径（含隐式
  active 行）按 `session_key` 聚合 `session_topic_segments` 的 `status='sealed'` COUNT/MAX，无段显式 `0`/`null`；
  `sessions.list.entries` 输出两字段、IPC/HTTP 同形，不新增命令/覆盖索引，`fork_id` 等既有字段不变；WP3 #1162 验收见 `docs/design/review/m12-gate.md` M12.8 段。
- **无人值守 run 登记与终态封口**（M11.7-WP2 #1213，契约 [compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md) §4.1–§4.8）：
  - 适用判定：`Orchestration::RunEndCompaction.applicable?` 纯函数四条件同时满足——workflow 的
    `compaction.seal_on_run_end` 非 false；workflow agent（去空白为空取 `main`）的 `Settings.resolve(...).enabled`
    为真；`trigger.type` 属无人值守闭集 `cron / event / webhook / account`；`ctx_session` 等于
    `RunSession.for(workflow)` 或匹配 hook 会话键 `agent:<owner>:hooks:webhook:<name>`（显式对话会话键不适用）。
  - 起始登记：`Engine#start` / `#replay` 在意图与 run 行落库后、`#resume_interrupted` 续跑段开头，按适用判定对
    本次 `ctx_session` 调 `Lifecycle::Store#touch(session, agent_id, "user")`；重复投递不刷新 `last_active_at`，
    `run_sync` 不登记，`lifecycle` 未装配或登记失败只 warn、不改变 run 启动；hook 准入 `handle_hook_submission`
    改按 `workflow.agent` 取 agent（不受开关管），压缩配置与 provider 指向同一 agent。副作用：归属会话稳定出现在
    `sessions.list`（`agent_id` = workflow agent、`kind=user`、封口后 dormant）。
  - 终态封口：`Engine#emit_run_terminal` 在回执评估之后调第二挂接方 `on_run_terminal_seal`（gateway 经
    `gateway_hooks` 装配，nil = 不接；同步执行）；`Sessions::Compaction::RunTerminalSealer` 五步——无 open 段返回
    `no_open_segment`、空段跳过 `empty_segment` 保持 open、原文估算 < 该 agent `min_tokens` 不调压缩器无摘要直封
    （`sealed_small`，`TopicSegmentSummary.none`）、否则经共用封口出摘要（`sealed`）、锚点取快照最后一条原文 id。
    空段不封避免占满前缀 N 个名额；无摘要段在前缀显示「（摘要未生成）」。
  - 失败与并发：适用判定/压缩器/存储任一步抛错（含并发 `SealConflict`）只 warn、段保持 open、不重试，不改变
    run 终态、账本与回执；每次评估记一条含 run id / 会话键 / 结果 / 段 id 的日志（不落正文）；不新增账本事件、
    hook 事件与管理面命令；粒度单个 run（重放/恢复新 run 各自封口，崩溃续跑同一 run 只封一次）；晚到回写落下一段
    或由下一次登记开的段覆盖。
  - 关闭与默认：`compaction.seal_on_run_end` 缺省 true；关闭用 workflow 的 `compaction.seal_on_run_end: false`
    （不登记、不封口，行为与引入前一致）或该 agent compaction `enabled: false`；装载期非 mapping / 非布尔 / 未知键
    拒绝（disabled workflow 不校验）。默认开启为行为变更：有写入的无人值守 run 终态封口，达到 `min_tokens` 才多一次
    LLM 调用。
- **动态封口 token 配置与阈值解析**（M11.6-WP1 #980，契约 [compaction-token-trigger.md](../proposals/compaction-token-trigger.md) §4.6）：
  `gateway.compaction.token` 与 `agents.<id>.compaction.token` 共用 `CompactionTokenConfig`（`enabled` / `ratio` /
  `context_window` / `threshold_tokens` / `models`，字段可空；`models` 仅 gateway 块参与解析）。`Settings.resolve` 每 turn
  解析：`enabled` / `ratio` 取 agent → gateway → 默认（`true` / 0.8）；`context_window` 取 agent → models → gateway →
  默认 32000；显式 `threshold_tokens` 取 agent → models → gateway，否则 `floor(context_window × ratio)`（默认阈值 25600）。
  loader `validate_compaction` 先验后换校验 `ratio ∈ (0,1)`、窗口/阈值为正整数（含模型级）、`models` 键非空；AMF
  `AgentManifestMapper` 同步闭集校验。
- **token 估算唯一入口**（M11.6-WP1 #980）：`Sessions::Compaction::TokenEstimate`（`src/sessions/compaction/token_estimate.cr`）
  提供文本、文本列表与消息列表估算（`ord ≥ 0x2E80` 每字 1，其余每 4 字符向上取整 1；返回 `Int64`）；
  `IdleSealer` / `LLMCompactor` / `RequestMetrics` 的 `estimate_tokens` 保留签名与返回值、改为委托；代理记忆注入预算复用。
  估算基数为首轮 `messages` 逐条 `content` 之和（不含 role/封装、`llm.request.before` 的 `system_append`、工具轮追加与输出预留）。
- **turn 边界 token 触发封口**（M11.6-WP2 #981，契约 §4.2/§4.3/§4.5）：
  - 落点：`Gateway#agent_turn` 经 `GatewayTopic#token_trigger_messages`，在 system 消息 + history 组装后、
    `AgentRuntime#run` 前同步判定；判定本体是 `Sessions::Compaction::TokenTrigger.evaluate` 纯函数（输入会话 kind、
    首轮 `messages`、open 段与原文行、`Settings.resolve` 的 token 配置、校准样本与 `agent.model`；无样本或模型不一致
    时 ratio=1）。`open_rows` 在函数内按 `id ≥ open.first_transcript_id` 过滤并按 id 升序；`Decision` 回锚点、摘要原文
    与 `estimate` / `calibrated` / `threshold` / `min_tokens`。
  - 四条件：非 `fork_child` 且有 open 段、`token.enabled`、校准后估算（`estimate × ratio`，无样本 1.0）≥ 阈值、open 段至少两条且可封部分（末条之前全部 open 段原文）≥ `min_tokens`（与闲置封口同一配置及继承链）。
  - 锚点与结果：锚点取 open 段倒数第二条原文 id，末条触发消息进新段、会话保持 active；摘要输入为 `[open.first_transcript_id, 锚点]` 原文 content（id 升序）；成功后同 turn 按新状态重取 history，触发封口后的 messages 同时作为 usage 校准的估算基数。
  - 每 turn 至多一次：不重判；触发原因写 info 日志（`reason=token_threshold`，带 anchor/estimate/calibrated/threshold/min_tokens/rows），成功提交记 info；封口后新前缀仍超阈值只记 warn（不重判）；配置每 turn 取 `Config::CURRENT` 快照（热更新下一个 turn 生效）。
- **共用封口过程**（M11.6-WP2 #981）：
  - `Sessions::Compaction::SegmentSealer.seal` 收敛闲置封口、turn 边界 token 触发、`/new` 与 run 终态四路——`CompactionRunner#run` → compactor → commit 回调 `Lifecycle::Store#seal_segment`；runner/compactor 仍由 `wire_compaction` 装配并随热更新复用；M11.7-WP2 #1213 增可选 `min_tokens` 入参（既有三路传 nil，语义不变）。
  - 竞态兜底（契约 §4.5，首版不加封口在途互斥）：封口前与 commit 回调内置 `seal_segment` 前各复核当前 open 段
    仍是快照同一段（`segment_id` 一致），否则抛 `SealConflict` 让 runner 跳过 `compact.after`；既有锚点校验
    `StoreError` 仍是第二道兜底（单条新消息时两路锚点可能相等，仅靠 `first - 1` 下界拦不住空段）。token 路径失败后
    复核当前 open 段：仍是原段则 warn 并按未封口前缀继续，已非原段（另一路已封口）则按新状态重取 history 继续，
    不重复摘要；闲置路径捕获后 warn、段保持 open；`/new` 显式回 `new failed: seal error (...)` 并置 intent failed。
- **usage 校准样本**（M11.6-WP3 #982，契约 §4.4）：
  - 出口：`AgentRuntime#on_usage(session_key, round, model, usage)` 仅成功且 usage 到达时回调（工具轮与上限轮也带
    round；异常只 `Log.warn`）；装配 `on_usage` 或 `metrics_sink` 任一即走流式（仅 `on_usage` 用空 sink tracker，
    不产生 TUI 指标事件），都未装配保持非流式 `complete`；`model` 取成功 attempt 模型，`fallback_count` 经
    `last_usage_fallback_count` 暴露。gateway 每 turn 都装配 `on_usage`，生产 turn 请求因此走流式。
  - 配对与样本表：`UsageCalibration::Samples`（`src/platform/cli/usage_calibration.cr`）按会话键存进程内
    `TokenTrigger::Calibration{model, ratio}`（不持久化）；gateway 按最终首轮 messages 记一次估算，`round == 1` 且
    `fallback_count == 0`、成功模型 == 主模型、`estimate > 0`、`Usage#total_input_tokens` 非缺时
    `ratio = actual / estimate` 夹取到 `[0.5, 4.0]`，最近一次有效样本覆盖，无效首轮保留旧样本；样本 model 与当前
    主模型不一致按无样本处理；`token_trigger_messages` 将样本传给 `evaluate` 与 `over_threshold?`（后者
    `enabled=false` 恒 false、不检查 `min_tokens`/kind）。
- **边界与未决**：
  - 摘要内容生成已落地（`LLMCompactor`，M7.9-WP1 #424）：turn 前缀（WP3 #541）、闲置封口作业（WP2 #540）、取回工具（WP4 #542）与归档触发点共用同一压缩器；分段压缩（超单模型窗口先切片再层级合并）与摘要版本化仍属后续包。
  - `memory.window` 的计数截尾仍先于 token 判定发生（截掉头部不计入估算）；本包不改截尾语义，也不做计数溢出触发。
  - 首版无封口在途互斥；并发靠段 id 复核（`SealConflict`）与锚点校验兜底。默认开启（`enabled=true`、阈值 25600）属行为变更：每次封口额外一次 LLM 调用并同步占用首响时间；关闭用 `gateway.compaction.token.enabled: false` 或 agent 级 `enabled: false`。
  - 窗口小于 32k 的模型须在 `gateway.compaction.token.models.<model>.context_window`（或 `threshold_tokens` / agent 覆盖）配置真实窗口，否则默认阈值高于窗口、触发晚于溢出；比例 0.8 留的余量吸收 turn 内工具轮增长与输出预留。
  - `sessions.dormant`（`mark_dormant`，时间阈值）仍只翻 status、不封口，它与「dormant = 无 open 段」的关系待裁决（[#160](https://github.com/ShiningRay/sebas/issues/160) 勘误 4）；`session.compact.*` payload 未动。
  - 验收 E1–E15 的隔离实例证据归 M11.6-WP5（#984）；本卡只回写文档，未实测真实 provider usage 分布、压缩延迟与封口频率。

### 6.1.2 email 入站正文、原件与丢弃提示（M12.3-WP1–WP3）

- **转录正文是解码后文本**：email 的 `transcripts.content`、Provider 消息与来源字段只使用渠道边界归一后的合法 UTF-8 文本
  （`Mime.render_body`：`text/plain` 优先 / HTML 提取 / 附件元数据 / 截断；charset scrub 见 [§5.4.1](05-multi-account.md)），
  不写原始 MIME、传输编码、HTML 包装或附件二进制。`SourceContext.subject`/`sender_name` 为 RFC 2047 解码后的主题/显示名，
  `peer` 仍是发件地址；`Message-ID`/`In-Reply-To`/`References` 只在 `ParsedMail` 与 `message.raw` 可见，不参与线程/会话键。
  来源标记沿用 §6.1 `[source ...]` 首行（`sender_name` 在 `subject` 后，空值省略，值经 `clean`/百分号编码不可伪造边界），
  `session.read` 等读出口同形。
- **原件旁路与留存提示**：原始 MIME 默认不落盘；仅 `inbound_raw.enabled=true` 且 adapter 在推进游标前成功原子写出
  `data_dir/inbound_raw/sha256(event_id).eml` 时，正文末才追加来源生成的 `[mail raw retained: event_id=<id>; use message.raw to read it]`
  （写盘失败/超限/关闭不附）；原件不自动进 Prompt 或转录。admission accepted（含前台）后才写 `inbound_raw` 索引
  （duplicate/rejected 不写）；存量转录不回填（Q8）。
- **按需读取与 scrub**：`message.raw` 只按 `ToolContext.session_key` 读当前会话留存原件（清单/结构/`part` 分页/附件解出），
  不回退读其它会话或 IMAP；边界、错误码与附件台账见 [§10](10-security.md) §10.9。入站 `content`/`subject`/`sender_name`
  在总线发布、schedule/前台 admission、process 与 `append_transcript` 前统一 scrub（非法 UTF-8→U+FFFD，合法字节不变）；
  `strip_email_quote_junk` 对非法输入不再抛异常。
- **丢弃提示不是转录**：仅 email 的 `no_binding` / `admission_rejected` 写 `inbound_drops` 元数据（无正文）；
  `GatewaySkills#turn_system_prompt` 在当前会话下一轮系统提示末段附一次 `Inbound messages dropped for this session (shown once; not in transcript):`
  列表（含 event_id/reason/bytes/peer/created_at），生成后即置 `notified_at`，不再出现、其它会话不可见、不写入 transcript；
  管理面查询见 [§9](09-admin-protocol.md) §9.2。

### 6.1.3 上下文管理扩展点与请求变换边界（M12.7-WP1 #1154）

- **显式扩展点**：契约类型 `ContextBuilder` / `SessionCompactor` 落于 `src/agents/context/contract.cr`（`Agents::Context` 别名）；
  builder 输入可信 scope/当前输入/只读历史与记忆/模型/预算/宿主不可删段/ReAct，输出结构化 messages、记忆引用与诊断；
  compactor 输入不可变消息范围与预算，输出摘要、保留边界、来源消息 ids 与审计元数据。宿主权威字段（会话键、身份、
  不可删段、预算、记忆范围）不在插件输出内；校验拒绝越界/伪造/预算篡改（`authority_violation` / `budget_exceeded` / `source_mismatch` / `invalid_output`）。
- **配置选择**：`context.builder` / `context.compactor` 取 `builtin`（默认）或 `plugin:<id>`，`context.on_error` 取
  `fail_closed`（默认）或 `builtin`，`context.budget_tokens` 默认 0；继承链为内置默认 → 顶层 `context` →
  `agents.<id>.context` 逐字段覆盖。未知插件/未启用/manifest 未声明 `provides`/capability 未全批准，以及选中同时声明
  `llm.request.before` 的 builder 插件，均装载期 fail-closed 拒绝并保留旧快照；安装/启用/卸载插件不静默替换或悬空引用。
- **请求变换边界**：`llm.request.before` 仅限 Provider 请求前通用变换/观察，不得与 `ContextBuilder` 同时改写同一 messages；
  冲突配置装载期拒绝。`session.compact.before/after` 保持 observe（不能 veto 或替换摘要），不冒充 `SessionCompactor` 扩展点；可替换压缩器经显式契约派发（WP4 运行时/WP5 插件派发）。
- **WP2 内置实现、预算与有界检索（#1155）**：`BuiltinContextBuilder`（`builtin_builder.cr`）默认保持 `memory.window` 尾部
  窗口（缺省 50），输出宿主不可删段→尾部历史→当前输入→ReAct；`expand_window` 仅在显式开启且有正预算时扩窗，与旧
  `TopicPrefix`/`TranscriptMessages` 尾部窗口对照组等价。`Sessions::ContextHistory`（`src/sessions/context_history.cr`）返回
  完整历史/话题段 open 段原文，`WindowSlice` 显式记录丢弃范围，`load_topic` 将 sealed 摘要作为宿主 system 段、open 段
  原文交 builder 按窗口/预算裁剪。`Context::TokenEstimate`/`HostBudget`（`token_budget.cr`）委托既有估算（CJK 1 token/字、
  其余约 4 字符 1 token）；插件估算只记 `advisory_tokens`，宿主重算并截断可选消息，仍超预算或 `allow_truncate=false` 抛
  `budget_exceeded`；诊断只保留预算/估算/截断范围/记忆标识等白名单字段，不复制正文或插件任意 metadata/warnings。
  `Context::BoundedRetrieval`/`MemoryRetrieval`（`bounded_retrieval.cr`、`memory_retrieval.cr`）限定调用次数/超时/条数/字节与
  缓存上界，失败 fail-closed，显式 `on_error: builtin` 有界回退且 `fallback_used`/原错误码可见；日志不含查询/异常正文。
  测试：`spec/agents/context_builtin_spec.cr`、`context_budget_spec.cr`、`context_retrieval_spec.cr`、`spec/sessions/context_history_spec.cr`；E4–E6 见 `docs/design/review/m12.7-wp2-acceptance.md`。
- **WP3 每轮接线、失败回退与请求边界（#1156）**：`GatewayContext`（`src/platform/cli/gateway_context.cr`）在 turn 起始取
  配置/插件版本快照并组装宿主强制段（identity/soul/memory/user/tool/approval/security/roster/referral/drops 与
  `ContextHistory.load_topic` 摘要段）；`Context::TurnRuntime`（`turn_runtime.cr`）在首轮与每次 ReAct 迭代前调用
  ContextBuilder，把宿主段合并回单条 system、摘要独立 system，并将工具调用、`tool result (...)` 与 steer 作为 mandatory
  ReAct 输入传入；`AgentContextExecution`（`agent_execution.cr`）逐轮重算并保留工具/副作用/checkpoint/stop/drain 语义，
  无 `context_runtime` 的 legacy 路径不变。失败默认 fail-closed：回复 `(context error: <code>)`、Provider 不调用、审计记录
  round/builder/版本/错误码且不含正文；显式 `on_error: builtin` 只做一次有界回退，回复尾注
  `[context fallback: builtin after <code>]`、诊断 `fallback_used` 与审计 warn 可见；拒绝删改强制段/ReAct/当前用户输入。
  context 模式下 `llm.request.before` 仅允许 gate/observe，非空 `system_append` 按双路径冲突拒绝（`authority_violation` +
  `context_request_conflict` 审计）且不调用 Provider；同 turn 固定配置/插件版本快照，热更新下一 turn 生效，token 触发重建只换
  话题段/历史。测试：`spec/agents/context_turn_runtime_spec.cr`、`spec/platform/cli/context_wiring_e2e_spec.cr`；E7–E9 见 `docs/design/review/m12.7-wp3-acceptance.md`。
- **WP4 压缩器运行时、规范化上下文审计与重放（#1157）**：`Context::CompactionRuntime`（`src/sessions/compaction/context_compactor*.cr`）
  统一契约压缩器与 builtin 适配（`BuiltinCompactor` 延续旧 `LLMCompactor` 输入/提示词/对照，摘要版本 `llm_prompt_v1` 等）；插件经 resolver seam 提供
  `CompactorSnapshot`，宿主校验输出 schema/长度/预算/来源 hash/保留边界/插件版本快照，失败默认 fail-closed 并写结构化审计（日志 +
  `session_compaction_audits`，不含正文/摘要/异常文本）；显式 `on_error: builtin` 仅一次有界回退且 `fallback_used`/`primary_error_code` 可见，回退失败不触发 after。
  `SegmentSealer`/`CompactionRunner#run_compaction` 透传 `CompactionOutcome`；`Store#seal_topic_segment` 在封口事务内校验 `summary_version`/`source_hash`/`source_message_ids`/前序 summary hash 链并原子写段元数据、memo 与审计行（拒绝无来源覆盖/错链/重复封口）；归档压缩走同一运行时，摘要转写行与审计同事务。
  迁移 v26 只追加（`context_audit_store.cr`/`context_audit_methods.cr`：新建 `context_turn_audits`/`session_compaction_audits`，
  `session_topic_segments` 增版本/hash/来源范围/ids/保留边界/前序 hash/审计列，存量保留）；`Context::TurnAudit`（`turn_audit.cr`）在 Provider 前
  按 `(session_key,turn_id,round)` 落快照（消息引用/内容 hash、摘要 hash、插件版本快照、token 估算、provider 消息 hash），`audit_json` 不含正文/凭据、
  `snapshot_json` 供重放，同键同 hash 幂等、异 hash 拒绝；`Context::Replay` 只读快照重建 `BuiltRound`，零 builder/检索/插件调用，校验不一致 `source_mismatch` fail-closed。
  测试：`spec/sessions/compaction/context_compactor_{runtime,chain}_spec.cr`、`spec/platform/store/context_audit_store_spec.cr`、`spec/agents/context_turn_audit_spec.cr`、`spec/platform/cli/context_audit_e2e_spec.cr`；E10–E12 见 `docs/design/review/m12.7-wp4-acceptance.md`。
- **WP5 插件派发、示例策略与验收（#1158）**：`src/plugins/context_{protocol,plugin_adapters,bridge,gateway_wiring}.cr` 经显式 action
  `context.build`/`context.compact` 走 §12 runner（manifest/global 超时、watchdog、capability ≤64、批准 capability 快照、active 版本目录快照）；
  检索只经 capability `context.retrieval`（每次调用独立有界 FTS5，失败按 Q3）；`examples/plugins/context-strategy` 演示摘要+最近消息+FTS5
  检索与确定性压缩摘要；Gateway resolver seam 缺省自动装配 builder，compactor 经 `CompactionRuntime.resolve` seam；E13–E15 见
  `docs/design/review/m12.7-wp5-acceptance.md` 与 m12-gate M12.7 段。

### 6.2 记忆分层

| 层 | 内容 | 存储 | 写者 / 写口径 |
|---|---|---|---|
| SOUL.md | agent 人格（system prompt 的一部分） | 每 agent 目录，人可读 Markdown | 人、`agents.*` 发布原语；整写替换（`memory.write` 拒写） |
| MEMORY.md | 长期精选事实，会话启动注入 | 每 agent，人可读 Markdown | 巩固 fiber、人、`memory.write`；整写替换 |
| USER.md | 关于用户（owner）的稳定偏好 | 每 agent，人可读 Markdown | 巩固 fiber、人、`memory.write`；整写替换，写入口过敏感过滤 |
| HISTORY.md | 追加式过程日志，grep 可查 | 每 agent（autobot A5 双文件机制保留） | 宿主 turn 收尾追加、人；超行数上限丢最旧 |
| 每日笔记 | memory/YYYY-MM-DD.md，被索引不自动注入 | 每 agent（OpenClaw §4.2 形态） | 人、`memory.write`；整写替换，落盘即入 FTS5 |

- 原则：**记忆主体是纯人可读 Markdown，SQLite 只做检索层**（OpenClaw 借鉴 5：可解释、可手改、可 git 管理）。
- **五层文件与读写原语**（M11.3-WP1 #956，契约 [agent-memory-layers.md](../proposals/agent-memory-layers.md) §4.1）：
  目录沿用 `agents_root/<id>/`；层名闭集 `soul / memory / user / history / note` 与路径解析单点
  `Agents::Memory`（`layer.cr`），每日笔记为 `memory/YYYY-MM-DD.md` 并严格校验真实日期、拒绝路径穿越；
  读取缺失层返回空串、不报错、不建文件；整写一律原子落盘（临时文件 + rename，`0o600`）；HISTORY 单行
  归一化后追加并按 `max_lines` 丢弃最旧；`AgentInstance#memory_read` / `memory_write` 委托同一 `Store`
  且行为不变。
- **启动注入**（M11.3-WP2 #957 + M11.8-WP1 #1215，契约 §4.2）：主 turn 的 `turn_system_prompt` 固定顺序为
  身份块（`identity.inject.enabled` 独立开关，默认开；关闭时整段不出现）→ SOUL → MEMORY → USER →
  技能索引 → 工具协议 → 前台转介；身份块是 system 消息首段。三层记忆各带固定小标题 `## SOUL` /
  `## MEMORY` / `## USER`；层缺失或空白时整层不出现（只有 SOUL.md 的存量 agent 不出现 MEMORY / USER 段、
  不报错）。身份块由 `Agents::IdentityPrompt.build` 纯函数组装（`IdentityFacts.from_config` 单一投影；
  `identity.inject.enabled` 与 `identity.inject.time` 按「内置默认 → 顶层 identity → agents.<id>.identity」
  逐字段继承，装载期拒绝未知键 / 非布尔 / 非法 time 并保留旧配置），与 `memory.inject.enabled` 完全解耦；
  关闭身份块时 system 消息与 #957 组装结果逐字节一致。
- **预算与截断**（Q2）：各层独立 token 预算，解析单点 `Agents::Memory::Settings.resolve`（内置默认
  soul 4000 / memory 2000 / user 1000，`gateway.memory.inject` → `agents.<id>.memory.inject` 逐字段继承；
  `0` 不设限）。估算口径与 `IdleSealer#estimate_tokens` 相同（委托 `Sessions::Compaction::TokenEstimate`：
  CJK 每字 1、其余每 4 字符向上取整 1）；超限保留头部，尾部追加一行截断标注
  `[truncated: N estimated tokens omitted]`（N 为省略的估算 token 数；标注不计入该层预算）。
- **开关与快照纪律**：`memory.inject.enabled` 默认 `true`（全局或按 agent 关闭）；关闭时 `turn_system_prompt`
  与本期之前逐字节一致。注入是行为变更——存量 agent 的 SOUL.md 文案自此进入 prompt。每 turn 读一次文件
  （手改后下一 turn 生效，无需重启），注入文本不写 transcript、不进日志。
- **fork 快照**（E7）：`SnapshotBuilder.build` 的 `system_prompt` 段改用同一组装函数的输出；父 agent 三层在
  首成员执行前读一次并冻结于快照，全部成员共用同一文本；`include` 不含 `system_prompt` 或注入关闭时该段为空。
  其余自组 system 消息的路径（如技能沉淀审查、压缩摘要）不在本期。
- **HISTORY 追加与每日笔记索引**（M11.3-WP3 #958，契约 §4.3/§4.4）：turn 收尾与技能沉淀同一收尾点异步追加
  `HISTORY.md` 一行（RFC3339 时间、会话渠道与对话目标、user / agent 文本各截前 `memory.history.entry_chars`
  字符；tool / system 行不记，`fork_child` 跳过；超过 `memory.history.max_lines` 丢最旧；失败只记日志、
  不改变本轮回复）。每日笔记 `memory/YYYY-MM-DD.md` 以 `kind=note`、`key=<agent_id>:<date>`、正文为文件全文
  入 FTS5；启动时对已注册 agent 做存量回填（memo 标记可重入，失败只告警不阻断），运行期对 `memory/`
  目录做非递归 watch 同步增、改、删（实现为轮询比对 sha256，见契约 §11 实现偏差）。`memory.search` 工具
  入参 `query`（可省略；省略或空白时枚举最近条目并回 `N indexed memory entries` 总数）与可选 `kind`（空白视为未传）；`Store#search_memory` 按 `kind` 精确过滤并缺省排除
  `kind=session`（显式传 `session` 亦为空，见下方检索原语），模型侧
  `kind=note` 条目按调用方 `agent_id`（`session_key` 第二段）的 key 前缀 `<agent_id>:` 归属过滤，缺失
  `agent_id` 时 note 行全部不命中（fail-closed），非 note 行不受影响；FTS5 语法错误按空结果返回并记 warn。
  `memory.search` 传 `kind=session` 与 `memory.save` 传保留 `kind=session` 均回 `invalid_args`（前者不查库、
  后者不写 memo/index，见下条）；`memory.save` 的全局条目不在本期归属收口范围；reception 默认档仍不含
  `memory.search`。
- **巩固 fiber**（M11.3-WP4 #959，契约 §4.5/§4.6）：`MemoryConsolidator` 独立 supervisor 子树（gateway
  run 启动、shutdown 停止、reload 复用实例，默认 30s 扫描），按 Agent 用其绑定的 Provider 实例
  （`Pool#for_agent`）把新增 user / agent 转写消化进 `MEMORY.md` 与 `USER.md`。每 Agent 的 memo 记游标与
  时间：首次启用取当前最大 transcript id、不回填历史；输入只取非 archived、非 `fork_child` 会话中 id 大于
  游标的 user / agent 行（按 id 升序，超 48000 字符上限截尾保最近并记日志）；未巩固消息数达
  `memory.consolidate.window` 或全部会话闲置达 `memory.consolidate.idle_after` 且存在未巩固消息时触发
  （先到者；同 Agent 同时至多一个在途）。模型输出非空且不超上限（MEMORY 32000 / USER 16000 字符）才写回；
  写回前比对读入时的文件指纹，文件在巩固期间被改（人手改）则放弃本次写回并记账本；USER 产出先过敏感过滤
  （只报条数与类别，不回显内容）。模型失败、空输出、无效输出、超限、指纹变化或写回失败均保留旧文件与游标，
  账本记 `memory.consolidation_failed`（只含原因类别，不含正文），同一批消息不自动重试（`blocked_after` memo
  抑制至有新消息到达）；成功后原子整写两份文件、推进游标并记 `memory.consolidated`（游标区间、消息数、
  是否截断、耗时、输出字节数；不含正文）。
- **管理面 `memory.*`**（M11.3-WP5 #960，契约 §4.8）：`memory.list / read / write / status` 四命令，IPC 与
  HTTP `/api/v1/memory.*` 同形；`memory.write` 只接受 memory / user / note（SOUL / HISTORY 拒写 403），写
  USER 过敏感过滤、写 note 落盘即索引、`expected_sha256` 冲突回 409，账本 `memory.written` 不含正文。
  另有一条只读 `memory.entries.list {agent_id, query?, kind?, limit?, offset?}` 列 / 搜 FTS 中的非会话记忆条目
  （`memory.save` 的 `kind=memory` 与每日笔记 `kind=note`；note 按 agent 归属过滤），供 Web 记忆 tab 使用；
  形状、鉴权与错误码见 [spec 09 §9.2](09-admin-protocol.md)。
- **配置链与阈值口径**（M11.3-WP1 #956，契约 §4.7）：`gateway.memory` 与 `agents.<id>.memory` 同构，字段可空、
  由 `Agents::Memory::Settings.resolve` 逐字段继承（内置默认 → `gateway.memory` → `agents.<id>.memory`）：
  `inject.{enabled,soul,memory,user}`（默认开启；预算 0 不设限）、`consolidate.{enabled,window,idle_after}`
  （默认开启；window 默认 50 条，idle_after 默认 30m）、`history.{max_lines,entry_chars}`（默认 2000 / 200）；
  非法值（负预算、非正 window / max_lines / entry_chars、非法时长串）在装载期拒绝。**阈值澄清**：巩固阈值是
  `memory.consolidate.window`；既有的 `memory.window`（`agents.<id>.memory.window`，默认 50，`agents.create`
  的 `memory_window` 参数写入同一字段）是 turn 历史尾部条数（`Gateway#agent_turn` 截尾与 `TopicPrefix`
  使用），语义不变、不在 `memory.*` 继承链内；旧文档把巩固阈值写作 `memory_window` 的用法不再使用，
  勿与 `memory.window` 混用。
- **FTS5 检索**（契约 [transcript-full-text-search.md](../proposals/transcript-full-text-search.md) §4.1–§4.5）：会话与记忆全文索引建在主 SQLite（Hermes FTS5 session search 同路线；旁证建议 4：多账号会话量下 grep 两层不可持续，直接上 FTS5）。
  - **检索原语（M11.5-WP1 #971）**：`search` 虚表保持 `unicode61` 不改 tokenizer；CJK 文本由
    `SearchText.normalize_body`（Han / 假名 / 谚文音节字符与相邻字符间插空格）入库、`SearchText.to_match`
    （相邻 CJK 单字与其余字母数字串各自成带引号短语、短语间 AND，不透传 FTS5 语法）查询；规范化后无短语直接
    返回空结果、不查库。会话索引行 `kind=session`、`key=<session_key>:<transcript_id>`（按最右冒号解析），
    只收 role ∈ {user, agent}；`Store#search_transcripts` 用 `substr` 前缀范围过滤并回 `transcripts` 表做真值
    校验（行缺失 / 会话不符 / 越范围丢弃并 WARN）。`Store#search_memory` 缺省排除 `kind=session`（显式传
    `session` 同样为空），`index_memory` 按 key 删除限定同 `kind`。`index_transcripts` 批量写与 memo
    `transcript_search_cursor` 游标（格式版本 `TRANSCRIPT_SEARCH_FORMAT_VERSION`）同事务提交，只 INSERT
    不逐行 DELETE。会话索引行的 `body` 是规范化后的正文而非原文，结果一律按 `transcript_id` 回 `transcripts`
    表取原文 / 角色 / 时间 / 来源。
  - **后台索引器（M11.5-WP2 #972）**：`Sessions::Search::TranscriptIndexer` 独立 supervisor 子树（run 启动、
    shutdown 停止、reload 复用运行中实例），每 1 s 比较 `MAX(transcripts.id)` 与游标，大于即分批追平：单批至多
    500 行、事务预算 50 ms（超时在当前行截断本批），批间 `Fiber.yield` 并让出至少 20 ms、不持连接；单批失败整批
    回滚、游标不动、只 WARN，同一游标连续失败 3 次后退避指数增长至 60 s、成功后恢复；格式版本不等时清空
    `kind='session'` 行、游标归零后从 0 重建；`drain` 提供同步追平。`Lifecycle::Store#gc_archived` 在删除该会话
    `transcripts` 的同一事务内删除其 `kind='session'` 索引行（`substr` 前缀，事务回滚时索引行保留）。
    `append_transcript` / `write_join_report` 不改。**可见性延迟**：行落库到可检索的延迟为一个索引周期（1 s）加
    排队批次；迁移 / 重建期间可能更久。管理面 `sessions.search` 回 `indexed_through`（memo 游标 id），
    `id ≤ indexed_through` 的行保证已处理，更晚的行可能尚未入索引；`TranscriptIndexer#drain` 提供同步追平入口。
    模型侧 `session.search` 见下条；管理面 `sessions.search` 见 WP4。
  - **模型侧 `session.search`（M11.5-WP3 #973，契约 §4.4）**：只读工具（`SideEffect::ReadOnly` /
    `ReplaySemantics::Safe` / `Risk::Low`），经 `default_registry` 进入默认工具面（受 `tools.allow` 裁剪）；
    范围固定为 `ToolContext#session_key`，模型传 `session_key` 且与上下文不符回 `scope_denied`（与
    `session.read` 同口径）。入参 `query` 必填且不超过 200 字符，`limit` 可选（默认 10、1..20；缺参/非字符串/
    超长/越界均 `invalid_args`）；空串或纯标点规范化后直接回 `(no results)`、不查库。输出每行
    `#<cursor> <created_at> [role] <来源标记>: <摘录>`：`cursor` 即 `transcripts.id`，来源标记与
    `session.read` 同源（`MessageSource#tag`），摘录以首个命中短语在原文中的首次出现位置为中心取 ≤300
    字符窗口、截断处标 `…`、定位不到取正文头部；按 rank 升序、同分 id 倒序；无命中回 `(no results)`。
    保留 kind `session` 收敛：`memory.search` 传 `kind=session` 回 `invalid_args`（不查库），`memory.save`
    传 `kind=session` 回 `invalid_args`（不写 memo/index）；`memory.search` 对 `kind=memory` 的行为不变。
    不变项：reception `READ_ONLY_TOOLS` 仍只有 `session.read`，fork `DEFAULT_READ_ONLY` 不变，workflow
    `KNOWN_TOOLS` 不含 `session.search`。
  - **管理面 `sessions.search`（M11.5-WP4 #974）**：`GET /api/v1/sessions.search`（须 token，不进匿名白名单；IPC 与
    HTTP 同形）。入参 `query`（必填、非空白、≤200 字符）、`session_key`（可选，精确）、`agent_id`（可选，会话键
    第二段）、`limit`（1–100，默认 20）、`offset`（≥0，默认 0）；`session_key` 与 `agent_id` 同时给出时取交集。
    非法参数（缺失、空白、超长、类型错、`limit` / `offset` 越界）返回 400 `error_response`，不静默回退默认。
    出参 `query`、`scope`（`{session_key, agent_id}`，未限定的字段为 `null`）、`indexed_through`（memo
    `transcript_search_cursor.id`）、`truncated`（以 `limit+1` 探测当前页之后仍有命中）、`matches[]`；每项含
    `cursor`（`transcripts.id`）、`session_key`、`agent_id`、`session_kind` / `session_status`（取 `sessions` 表，
    无 `sessions` 行时为 `null`）、`role`、`created_at`、`source`（有来源时与 `sessions.read` 的 `source` 同形，
    无则省略该键）、`excerpt`。摘录以首个命中短语在原文中的首次出现位置为中心取 ≤300 字符窗口（含省略号时
    总长不超过 300），截断侧标 `…`，定位不到取正文头部；查询经 `SearchText.to_match` 规范化并交
    `Store#search_transcripts` 做范围与真值校验（不符行丢弃并 WARN）。只读：不落账本、不触发 hook、不写
    transcript / `transcript.appended`。完整契约见 [transcript-full-text-search.md](../proposals/transcript-full-text-search.md) §4.4。

### 6.3 会话输入调度（Proposal，待实施）

支持持久 queue、可配置 debounce 与工具边界 steer：`batch_mode: queue|debounce` 两态 + `steer.enabled` 正交开关；默认 `queue` 且不启用 steer；停止/审批等控制输入走独立通道，不参与聚合。 **落位**（调度 WP3，#5）：debounce 模式已接线——六类 seal 条件（idle/max_wait/count/bytes/显式 flush/turn_end，Clock 注入单调时钟）+ bucket_key 分桶（sender|session）+ 忙碌期聚合（不饥饿）+ 结构化批次视图（原始 envelope 永久可查）；实现见 `sessions/scheduling/scheduler.cr`（debounce 分支 + seal_due 扫描器 + Registry 转发）与 `registry.cr`。

- 完整契约（状态机与关键时序、参数微调、持久化与恢复、安全边界）：[proposals/session-input-scheduling.md](../proposals/session-input-scheduling.md)。

#### 6.3.1 管理面与运营（M4.5-WP6，#8 已实施）

- **双入口**：IPC `config.scheduling.get/validate/update/reset` + `sessions.queue.get/flush`、`sessions.steer.get`、`metrics.scheduling`；HTTP `/api/v1/` 同名路由——语义一致（同一 handler 实现）。
- **effective 预览与热更新**：`Policy.resolve_session_with_overlays` 链 = builtin → gateway.session → **gateway overlay** → agents.<name>.session → **agent overlay**（overlay 为 partial YAML，持久 `scheduling_overlays` 表）。
  - `expected_revision` 全局单调防并发覆盖（冲突 409）；update/validate 非法范围拒绝且旧配置继续工作。
  - reset 删 overlay 恢复上一层继承。
  - 在途批次固定 admission 快照，overlay 仅对新批次生效（不重启）。
- **SSE 事件**（tap 可观测，事件流非权威存储——管理面重连后以持久状态为准）：`batch.collecting/sealed/started/settled/queued`、`steer.accepted/injected/queued/rejected/expired/dispatched`、`config.scheduling.applied/rejected/validated`。
- **指标**：`metrics.scheduling` 聚合 scheduler 内存计数器（admitted/dispatched/completed/rejected_capacity…）、steer 按状态计数、recovery 批次数；SSE tap 只提供可丢弃事件流，不是权威存储。批次阶段墙钟由 `session_batches` 时间窗提供；当前缺 dispatched/settled 字段，精确段耗时由 [runtime-benchmark.md](../proposals/runtime-benchmark.md) 的单调时钟采样补齐。
- **debounce→queue 一次性收敛**：`sessions.queue.flush` 强制封冻 collecting 桶并立即派发（管理操作，非持久配置）。
- 执行状态与 WP 拆分：[tracking issue #9](https://github.com/ShiningRay/sebas/issues/9)（WP 子卡 #3–#8）。
- 本节仅作指针，不复制契约正文；契约变更先改 proposal 文档走 PR，实现合入后由 WP6 同步回写本文。

#### 6.3.2 控制命令入口（M6.5-WP3，#266 已实施）

`/stop` 与 `/flush` 由 gateway 在入口统一识别（TUI 端零解析，email 同一口径），
命令本身不进批次——否则 `/flush` 会把自己 admit 进它要 seal 的 collecting 桶，
`/stop` 也会排在在途批次之后、晚于它想中止的 turn。落点：
`src/platform/cli/gateway_control.cr`（两个 handler + 回执）、
`gateway_dispatch.cr#schedule_input`（admission 前短路）、
`gateway.cr#process_message`（非调度入口的同一识别点）。

- **`/stop`**：只标记当前活跃 turn（`TurnRegistry#request_stop`），运行时在
  **下一个 provider 调用前**、**工具启动前**与**工具轮结束**三处边界读取该标记并
  收口（未启动的工具落 `cancelled (turn stopped)` 结构化结果，不启动），turn 任务落
  `stopped` 终态（区别于 `done`/`failed`，审计可辨）；回执只声明「已请求停止」
  （`stop requested for turn <id>`），生效以 turn 终态为准；无活跃 turn 回执
  `no active turn`。
- **偏差口径（最小实现）**：与
  [proposals/busy-interrupt-redirect.md](../proposals/busy-interrupt-redirect.md)
  的完整 `interrupt`/`redirect` 语义相比，本包**不做协作式工具取消（在途工具照常
  跑完）、不做 correction_key 去重、不实现 redirect、不发 `interrupt.*` 事件、
  不提供回执状态机（accepted → cancelled 对账）**——标记只在上述边界生效。完整语义
  留在该 proposal 对应的工作包。
- **`/flush`**：只封存当前发送者（可按来源渠道收窄）所属的 collecting 桶
  （`Scheduler#flush_current_bucket`）——**不提供 flush_all 的用户入口**：
  一个发送者不应 seal 他人还在聚合中的批次；无匹配桶回执 `no collecting batch`。
  注意 `session` 分组模式（`group_by: session`）下桶键不含 sender，此时 `/flush`
  加速的是整个会话的混合桶——这是分组语义的直接结果，不额外做发送者拆分。
- **统一入口与会话命令（M8.6-WP1，#653 已实施）**：命令识别收敛到
  `src/platform/cli/command_registry.cr`，在 `schedule_input` 的 TUI 分支**之前**判定
  （TUI 用提交记录冻结的 `session_key`）；命中命令的 TUI 提交直接落 `handled`，不进批次。
  无参命令整条 `strip` 精确匹配，带参命令只支持单行。多行正文与名字段内含 `/` 的
  路径/URL 文本（`/etc/hosts`、`//host/x`）照常按聊天处理；其余单行 `/` 起首文本
  都是命令尝试，**一出错就立即回执，不进批次、不送 LLM、不写 transcript**：
  未注册名字回 `unknown command: /xxx（可用 /help 查看）`；无参命令带参数回
  `error: /stop does not accept arguments（usage: /stop）` 等用法错误；缺失命令名回
  `error: missing command name（可用 /help 查看）`；handler 异常或漏接回 `error: /xxx failed...`。
  `/help` 与 IPC 读命令 `commands.list` 由同一注册表渲染（首版无别名）；
  `/steer` 回 `steer accepted` / `steer queued` / `steer rejected: <reason>`，空参回
  `usage: /steer <text>`。handler 落点 `src/platform/cli/gateway_commands.cr`。
- **`/status`（M8.6-WP2，#654 已实施）**：只读聚合会话 lifecycle、`TurnRegistry`
  活跃 turn 与 stop 标记、pending 批次/字节、queued steer 数、`batch_mode` 与 steer 开关，
  输出单条多行纯文本（字段 `status/lifecycle/batch_mode/steer/turn/stop_requested/
  pending_batches/pending_bytes/in_flight/queued_steers`）；不写 transcript 之外的状态，
  结构化日志只记命令名/session/结果。批次计数为内存计数器，多进程场景只反映本进程。
- **`/new`（M8.6-WP4，#656 已实施）**：把当前 open 话题段封口并在下一条原文处开新段。
  封口走与闲置封口同一路径——`CompactionRunner` 生成段摘要，经
  `Lifecycle::Store#seal_segment` 原子落段行（摘要不写 transcript）；锚点取封口前
  转写尾的快照，封口后没有新原文即 dormant，下条原文从锚点 +1 开新段。活跃 turn、
  归档会话与 fork 只读会话拒绝（回执显式说明原因）；存在 collecting 桶时先隐式
  `/flush` 再封段；空段或 sealer 缺省只封段、不调 LLM；压缩失败与锚点越界回
  `new failed`。**email 入站**在命令判定前剥离引用块与签名（`>` 行、`On ... wrote:`
  之后、`-- ` 之后），剥离只影响判定，正文原样入会话——引用块里的 `/stop` 不会
  触发命令。
- **端到端证据（M8.6-WP5，#657）**：`spec/platform/cli/command_e2e_spec.cr` 五例覆盖
  TUI 活跃 turn 中间的 `/stop`（轮边界生效、turn 落 `stopped`）、email 真实引用块中的
  `/stop` 不触发、未授权 `/approve` 拒绝与白名单命中后生效的对照、未知命令回执
  （不写 transcript / 不进批次 / 不送 LLM）与 TUI 提交记录缺失或损坏时的 fail-closed。
- 归档会话上写类命令（`/stop` `/flush` `/steer` `/new` `/approve` `/deny`）一律拒绝
  （fail-closed + 审计），并立即回 `<command> rejected: session is archived`（不写 transcript）；
  只读命令（`/help` `/status`）放行且不写 transcript，与
  [proposals/fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §9 的
  「归档可查不可写」一致。

### 6.4 时间上下文：承诺与提醒（M5.3 落地）

远期意图以 Commitment 持久化：一句话捕获解析出 Outcome/Source/跟进依据三件套（commitments-calendar-integration.md §3.1），澄清态必带缺失字段与最晚澄清时间（clarify_by 过期走 T09 自动取消）；生命周期九态迁移以转移矩阵为唯一入口（commitments-calendar-semantics.md §3.2）。到点唤醒经持久调度（WakeSchedule/Occurrence，§5.3 链路）与 `commitments_due` 窗口查询驱动 Checkpoint 评估——五选一（休眠/重排/提醒/审批/行动）+ 完成收口，同因同版本不重推（无变化静默）；提醒纪律不变式 1 由 DB 强制（同一意图至多一个未决通知，supersede 更新原通知）。实现落点：`src/orchestration/capture*.cr`（捕获）、`evaluator.cr`（评估）、`store/commitments_store.cr`（仓储）、`src/admin/commitment_admin.cr`（管理面命令闭集，IPC/HTTP 双入口）；端到端主线：`spec/orchestration/commitment_e2e_spec.cr`。
