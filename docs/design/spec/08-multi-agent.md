# design.md §8 多 Agent 协作

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§7](07-orchestration.md) ｜ 下一节：[§9](09-admin-protocol.md)

## 8. 多 Agent 协作

### 8.1 Agent 间消息（防环三件套，参数化照抄 Hermes §4.3）

- 工具 `message_agent(agent_id, content, expect_reply?)`：**fire-and-forget**——发送方收 `ack=queued + delivery_id`，对方完成后按 expect_reply 回复。
- **工具面**（M4x-Comm-WP1 #185）：`message_agent` 进 `agent_turn` 的衰减工具面，受 `agent.tools.allow` 白名单约束；装配未接线（messenger 缺失）时工具不注册——工具面即生效面，不出现「白名单有、执行无」。
- **`agents.list` 只读名册工具**（M12.4-WP2 #1049）：注册于 `Tools.default_registry` 基础面
  （`source=base`，不新增 Face 来源词表），元数据 `ReplaySemantics::Safe` / `Risk::Low` /
  `SideEffect::ReadOnly`（无副作用、无审批、无 ledger）；每次调用读 `Config::CURRENT.get.agents`
  （与 admin `agents.list` 同源、不缓存、不读 `AgentRegistry`），经 `Agents::AgentRoster.entries`
  按 id 字典序投影固定四字段：`id` / `display_name` / `category` / `tags`（缺省 `display_name` /
  `category` 为 null、`tags` 为 []），结果 JSON 恒为 `{"agents":[…]}`，空配置 `{"agents":[]}`，
  不含 model / avatar / persona / 凭据 / 会话 / skills。无参数，任何非空或非对象 args 回
  `invalid_args` / Permanent；普通 agent 由 `Tools::Face.build` 按 `agent.tools.allow` 裁剪
  （默认 `*` 可见），前台档收窄仍只留 `session.read`（`Reception::READ_ONLY_TOOLS` 与 Fork
  `DEFAULT_READ_ONLY` 不改），被裁时以 `tools.allow` / `front_desk_narrowed` 进入差集。
- **system prompt 紧凑名册**（M12.4-WP3 #1050，契约 agent-roster-discovery.md §5.4）：每个普通 agent
  turn 在技能索引 / 工具协议之后、前台转介之前注入由 turn 起始配置快照派生的名册（`AgentRoster.prompt`，
  与 `agents.list` 同源 `entries`）；仅当生效工具面含 `agents.list`（allow 裁剪 + 前台收窄后的
  `face.effective`；名册数据取该配置快照，不重读 `Config::CURRENT`）时注入，空名册不注入。固定格式：
  header `## Agent roster`，每行 `- id=<id> display_name=<name> [category=<category>] [tags=<tag,…>]`
  （仅四字段；`display_name` 缺省/空回退 id，`category`/`tags` 为空省略，tags 逗号分隔）。按 id 升序最多
  32 条；超量或整段 UTF-8 超过 4 KiB 时丢尾行，并另起末行 `(+N more; call agents.list)`（N 为未显示
  总数）。`display_name`/`category`/单 tag 超 64 Unicode 标量截断为 63+`…`，每行 tags 最多 8 个
  （超出附 ` (+N)`）；`id` 仅净化不截断。字段先 `scrub` 非法 UTF-8，CR/LF/控制字符/U+2028/U+2029
  替空格并 trim，字段值不可伪造额外名册行；同配置快照/同生效面字节稳定，热更新下一 turn 生效、
  in-flight 不变；不加配置开关/DSL，不改技能索引、工具协议与前台转介文案。
- **目标校验单源**（M12.4-WP1 #1048）：`message_agent` 的目标存在性只认 `Config.agents`——`Messenger`
  注入 `target_exists : Proc(String, Bool)` 回调（Gateway 接线读当前 `@config`，reload 换引用后下一条发送
  生效），不再以内存 `AgentRegistry` 实例判存在；`admit_collaboration` 的 `@config` 校验保持最终权威，
  失败 reload 保留旧快照；校验路径不创建 agent 目录或默认 `SOUL.md`，不调用 `sync_config_agents`。
  `MessageAgentTool` 描述与 `unknown_agent`（Permanent）回执提示先调 `agents.list`（不枚举候选 id、
  错误码与 fail-closed 不变）；既有投递 / `expect_reply` / `max_hops` / 幂等恢复契约不变。
- **投递落点与收方消费**（M4x-Comm-WP2 #186，方案 B 调度 admission）：
  - 内部消息组装成与渠道事件字段对齐的 `Delivery`，经独立 admission 分支入收方协作会话批次（`channel_type=collaboration`）。
  - 收方 turn 在 `agent:<to>:internal:collaboration:<from>` 键下执行，投递键与 turn 读取键同源一致。
  - **不改** `schedule_input` 既有语义：未配置前台 agent 时无 binding 渠道事件丢弃并审计，已配置前台时改投前台接待；未知协作收方一律拒投并审计。
- **transcript 执行期落库**：admission 持久（SQLite 批次）先于 transcript 写入——user 行在收方 turn 执行时写入并带署名与 `[delivery: dm:…]` 标记，intent 三明治标记已消费。hops memo 属 admission 前写入（防投递竞态），admission 拒投时该 memo 已存在、被下一次同会话投递覆盖。
- **幂等与恢复**：delivery_id 含随机分量，独立发送唯一；同 id 重投走 admission duplicate，只消费一次；崩溃后经批次重派（recover_dispatch）与 intent 重放（replay_unfinished 协作分支）续跑，重放不重复注入已落库行。
- **署名**：消息自动带前缀 `Message from 🤖 <agent_id>:`，收方知道来源。
- **防环上限**（配置项 `gateway.collaboration.max_hops`，默认 4）：一轮交换内 agent-to-agent 传递上限，超过拒发——防 agent 互发死循环。跳数来源优先级：工具调用显式 `hops` 参数 > 协作 turn 绑定的本条 delivery 跳数（ctx.collab_hops）> 收方会话 memo 兜底（同会话新链路会覆盖旧值）；回执形如 `queued <delivery_id> hops=<n>`；expect_reply 回投走同一防环口径。
- **收件分片**（messenger 未接线时的直投口径）：inbox 按 `to_agent` 分片，收方只取本 agent 的消息（不串收他人投递）；接线后投递走持久 admission（见上），崩溃可恢复。
- **expect_reply 语义**（#186）：默认 false——单向通知不产生回声链；true 时收方 turn 终答回投发送方（hops 继承、回投自身不可再回投），拒投/超跳审计不炸 turn。
- **广播与系统通知模型**（M12.6-WP1/WP3 #1065/#1067，契约 [agent-broadcast-notices.md](../proposals/agent-broadcast-notices.md) §5.1–§5.4）：
  - 一次广播 = 一条持久 `broadcasts` 行（`broadcast_id` 唯一，指纹覆盖 kind/severity/title/body/source，目标快照为发射时 `Config.agents.keys` 排序去重）+ 每目标一条 `broadcast_deliveries` 行；`delivery_id=notice:<broadcast_id>:<agent_id>` 确定性派生；库表状态闭集 `accepted/rejected/skipped`，原因闭集 `admission_rejected/unknown_agent/session_archived`。
  - 回执 `{broadcast_id,total,accepted,duplicate,rejected:[{agent,reason}],skipped:[{agent,reason}]}`（数组按 agent 排序、`total=accepted+duplicate+rejected+skipped`）；只反映 admission 结果，不代表 LLM 完成；部分失败不回滚、无自动重试。同 id 同内容重发幂等（不新建广播、不改快照；已 accepted 计 duplicate 不再入队，rejected/skipped 重试）；同 id 不同内容冲突（管理面 409 `broadcast_id_conflict`）。
  - 触发面 v1 仅管理员 token 命令 `notices.broadcast` / `notices.list`（§9.2）与账号健康自动源；无 agent-facing 广播工具、不改 `tools.allow`；`notices.enabled=false` 只停自动源，管理员命令仍可用；命令日志只记 broadcast_id/kind/状态计数，不记正文/标题。
- **notice 内部投递**（M12.6-WP2 #1066，契约 [agent-broadcast-notices.md](../proposals/agent-broadcast-notices.md) §5.3）：
  - 每目标独立收件箱 `agent:<to>:internal:notice:system`（`channel_type=notice`、`kind=notice`），与主会话/collaboration 隔离；`SessionKey.kind_for`、`sessions.list` `KINDS` 与调度 `RESERVED_SOURCES` 均含 notice。
  - `Notices::Delivery` 载荷 `channel_type=notice`、`account_id=internal`、`peer=system`、`delivery_id=notice:<broadcast_id>:<agent_id>`；content 首行 `System notice (<kind>/<severity>): <title>`（无标题仅留冒号），尾行 `[notice: <delivery_id>] [broadcast: <broadcast_id>]`，来源 `MessageSource("notice","internal","system")`；字段走既有 UTF-8/控制字符清理口径。
  - `GatewayNotices#admit_notice` 只认 `@config.agents` 与 archived 会话（skipped `session_archived`/`unknown_agent`），其余经统一 `scheduling.admit`（source=notice、sender=system）入批，accepted 后 `Lifecycle#touch(kind=notice)`；duplicate 幂等受理。
  - `run_batch_job` 按 channel_type=notice 分流 `run_notice_batch`：逐 input 解码 Delivery，intent 三明治（record/finish）+ transcript 执行期写入（`[notice: id]` 去重）+ `agent_turn(... task_id=turn:<delivery_id>, event_id=<delivery_id>, collab_hops=0)`；无 expect_reply/无回投；单目标失败只收口该目标 intent，不阻断其他目标；`replay_unfinished` 复用 `process_notice_input` 续跑（已注入/已回复崩溃窗口幂等）。
- **与 message_agent / max_hops 边界**：notice 无 `from_agent`、`expect_reply=false`，不产生回投或回声链；通知 turn `collab_hops=0`，收方后续 `message_agent` 仍按既有 0→1 与 `gateway.collaboration.max_hops` 语义计跳；不改 `message_agent` 的投递、expect_reply、delivery_id、hop memo 或 `max_hops` 行为。

- **账号健康自动源与合并限流**（M12.6-WP4 #1068，契约同上 §5.5）：
  - `Bus::AccountEvent` 增尾置可选 `previous_kind : String? = nil`（旧四参构造与无该键的旧 JSON 兼容）；Supervisor 健康转换事件携带前一状态（首次 nil）。
  - `GatewayNoticeHealth` 只收 `health.*` 且状态 ∈ CONNECT_OK（online/registered/connected）/ CONNECT_FAILED（offline/degraded/stopped/kicked），中间态忽略；
    `HealthMerger` 按 `(channel_type, account_id)` 在 `health_window_ms` 内合并为一条广播（首条 previous 缺失记 unknown、末条状态、transitions 计数、末条时间），
    到期由 Gateway 后台 fiber ≤1s flush，距上次同 key 发射不足 `source_cooldown_ms` 则顺延；`broadcast_id` 由 key+窗口起始确定性派生（同窗口重放幂等），末状态决定 severity（info/warning）。
  - 自动广播 `kind=account.health`、`source=account.health`，正文结构化 JSON 只带 channel、account_id、old/new health、transitions、time（无 token/凭据/正文）；
    超 `max_body_bytes` 或目标超 `max_targets` 时拒绝并记 WARN、不静默截断；`notices.enabled=false` 只停自动源；`consume_bus` 在既有 `account.*` admin tap 与 account-trigger 派发之后观察（异常隔离），不改 account-trigger workflow 与 trigger 匹配行为。

### 8.2 subagent（并行执行单元）

- subagent = **被拥有的会话/任务**（Pi §3：工具在 commit 内创建 ownership 子会话，崩溃重跑经 ownerTaskId 找回同一个）。
- **solo 模式**：配置内只允许一个 Agent（[§3.5](03-core-concepts.md)）；对话 fork、CLI/管理面 fork 与 DSL fork 的分身 provider 与身份均取该唯一 agent，不派生第二个已配置 Agent。
- 受限工具集：剔除 message/spawn 等社交工具、不能递归、不看主会话历史（autobot §8 现成先例：`create_subagent_registry`）。
- 结果以系统消息回注发起方的下一 turn（autobot `announce_result` 模式），但**不再依赖全局单 Loop**——直接投递到该 agent 的会话 worker（B3 修复）。
- **生产接线状态**（M4x-Comm-WP3 #187，2026-11-26）：
  - `SubagentManager`（`src/agents/subagent.cr`，M3-WP3 落地件：ownership 找回 + 命名信号量并发上限）作为内部构件保留，有 spec 覆盖（collaboration_spec 崩溃找回/并发上限两条）。
  - **DSL 面已移除**：`subagent.ask` 不在 `KNOWN_TOOLS`（`dsl.cr`），校验期即报 unknown tool——此前白名单有、Engine 无执行分支且工具注册表无该工具，工作流会在 run 中途以 `unknown tool` 失败（前序动作副作用已发生），违背校验器 fail-closed 的存在意义，故移除。
  - **跨 agent「求助并取结果」编排原语暂缺**：§7.6 的 LLM 摘要类动作当前无可表达原语（fork/join 是并行/汇聚原语，非求助原语）；后续 WP 设计该原语时以本节的 ownership/受限工具集/信号量三件为地基，并在落地时补「装配类验收须含生产可调用性证据」（implementer-loop §2.3）。
  - 多 agent 并行机制的现役形态是 **fork/join 影分身（§8.4）**——分身五段会话键与 subagent 的 `sub:` 任务键同构（channel_type 枚举值不同）。

### 8.3 并发上限（信号量）

- autobot 教训 B8：`agent/subagent.cr:83-85` 每任务一 fiber、零信号量，多账号场景放大成资源失控。
- 本平台：subagent 并发用**命名信号量**（semaphore pool）约束，默认 `max_concurrent = 3`（可配；autobot 曾提议同值未实现）；workflow 可用 `max_concurrent_key` 共享同一个信号量（如「最多 2 个并发摘要任务」；该用法随 `subagent.ask` DSL 面移除【§8.2，#187】暂无入口，语义随构件保留待求助原语落地）。
- agent turn 的 worker 池同样有全局上限；请求超上限进入每会话队列排队（不丢弃、不饿死：队列按会话分片）。

### 8.4 fork / join 影分身（契约摘要）

> 本节是 fork/join 契约的**设计层摘要**；完整语义（输入字段、Join 矩阵逐格策略、expectations 状态机、失败/部分失败细则）见 [proposals/fork-join-semantics.md](../proposals/fork-join-semantics.md)（M4.0-WP1 定稿，九问裁断 Q1–Q9 全落实），架构落位见 [fork-join-shadow-clone-architecture.md](../proposals/fork-join-shadow-clone-architecture.md)。

**fork 原语**：从父会话快照派生 N 个并行分身（N=1 合法），父 agent 等待汇聚（join）。快照 = 父会话 transcripts 窗口 + system prompt + skills 注入的只读拷贝；**不含 secrets、不含在途消息、不含其他会话内容**。`system_prompt` 首段为父身份块（M11.8-WP1 #1215，与主 turn 共用 `Agents::IdentityPrompt.build`），其后为父 SOUL/MEMORY/USER；role 仍由既有 `Role card: <role>.` 后缀表达，不重复进身份字段，且整段在首成员执行前冻结。

- **发起路径 /fork（M10.6 #946，斜杠直发）**：控制台会话直发 `/fork <task> [--count N] [--mode all|any|allSettled] [--deadline 秒] [--role R]`——判定顺序固定（归档 → 授权 → 参数 → 会话态 → 受理），授权走 `gateway.commands.elevated_allow_from`（空 = 全拒）；fork_child 会话、在途 turn、归档会话三态拒绝不排队；**直发豁免 L3 审批（approvals.request 不调用），准入只靠白名单**；受理回执后 spawn 独立 fiber 派发（`parent_task_id=slash-fork`），不阻塞总线，join 结论经既有 JoinWriter 回写父会话；派发异常补发 `fork failed` 回执。父会话固定为命令所在会话（无 `--parent`）。完整参数闭集与判定细则见 [console-fork-command.md](../proposals/console-fork-command.md) §2。

- **分身键（五段结构不动，成员级独立）**：`agent:<父agent_id>:internal:fork:<fork_id>:<member_index>`——与 subagent 的 `(agent_id, "internal", "subagent", key)` 同构（channel_type 枚举值不同）；fork_id 标识一次 fork 调用、member_index 标识同次内的成员序号，**成员各自独立会话与 transcript**（分层回写按成员记录 session/行数范围的前提）；Pool 分片、transcripts 键、调度 admission 三处复用现有机制。每个分身一行 tasks（`kind="fork_child"`、`parent_id=owner_task_id=父任务 id`），复用现有任务树字段。
- **expectations 表（join 汇聚点）**：store 新增表承载 mode（`all`/`any`/`allSettled`）、deadline、成员列表与状态机 `open → settling → settled`（旁路 `cancelled`/`expired`）；成员终态不冗余，判定器读 tasks 聚合（单一事实源）。持久化保证父崩溃恢复续判，回写以 memo 键 `join:<fork_id>:written` 幂等。**落位**（M4.1-WP2）：DDL 与读写方法在 `store`（`expectations` 表 + `expectations_store.cr`），判定器/恢复扫描在 `Orchestration::Fork::Expectations`。`any` 的 result 取 tasks.updated_at 最早的先成功成员——这是成功先后的可持久化证据（秒级精度）：同秒并列时按 members 遍历序取首个（确定性规则，不声称区分真实先后）；如需严格区分同秒先后，存储层需引入单调成功序号（另卡）。 **落位**（M4.1-WP3）：`Orchestration::Fork::SnapshotBuilder`（transcripts 窗口 + persona + skills → 纯消息数组，快照在首成员执行前只读一次固定全成员同源）与 `Executor`（fork_child 任务树登记 → 信号量并发闸（默认 3）串行 turn 落成员级独立会话键 → Expectations 判定；members 预登记全量 + members_final 派发完成标记，deadline 单次计算计入快照耗时）。 **落位**（M4.1-WP5）：KNOWN_TOOLS 加 `fork`/`join`（DSL 白名单，Q3 不动生产 agent_turn）；IPC `fork`/`join` 命令（hello token 认证强制、fork/join 分流、校验异常转 error_response、IPC 强制回环绑定）；Engine fork 动作走编排路径（fork_arg_errors 必填校验 → Executor 实际派发 → JoinWriter 回写，异常收口 expired）；e2e：3 分身→fork_child 任务树→独立会话键→L1 回写父会话。**落位**（M4.1-WP4）：`JoinWriter.write` 三态回写（Written/Duplicate/NonTerminal——open/settling 拒绝，memo 不被未完成报告占住）——L1 join.report 落父会话（outcome 映射 all+failed；any 只合并判定时持久化的先成功者结论，cancelled 排除）、L2/L3 成员键+行数引用；报告行与 memo 同一 SQLite 事务原子提交（`Store#write_join_report`）。
- **Join 语义矩阵**：分身副作用按工具注册表 `risk` 字段分四级（L0 只读 / L1 文件写 / L2 网络写 / L3 不可逆），× Join 时机（正常/超时/失败/取消）16 格逐格有策略。三通则：①副作用已发生不隐瞒（清单必回写）；②文件冲突**不自动 merge**，列入父裁决清单（CONFLICT）；③不完整回写必带 `partial` 成员终态标注。回写分三层：L1 结构化结论进父上下文、L2 全量 transcript 落分身会话（引用不搬运）、L3 可检索三元组索引。
- **能力衰减（默认只读）**：未声明 `tools` 的分身运行在默认只读档（无写副作用工具、不携带 secrets、无 fork 工具）；显式声明时生效集 = 声明 ∩ 父 `tools.allow`，越界声明静默剔除并在回执列明。L3 不可逆操作无论声明与否均叠加 Approvals::Center 审批链（声明≠免审批，fail-closed）。
- **触发权与防递归**：M4.1/M4.2 仅用户显式命令 + DSL 声明，不动生产 `agent_turn`；对话流内自然 fork 属 M4.3（前置 ReAct 工具循环工作包）。**只允许一级 fork**——分身工具面剔除 fork 工具，防递归扇出（collaboration max_hops 防环先例的最强形式）。
- **成本透明**：fork N 分身 ≈ N 倍上下文费；回执必含分身数与快照行数，`join.report` 落父 transcript 可审计；DSL fork 计入 run 预算熔断。
- **身份块与快照（M11.8-WP1 #1215）**：`Executor#snapshot_system_prompt` 在首成员前按父 agent 配置组装身份块（`identity.inject.enabled` 全局 + per-agent 覆盖；关闭时无身份段）与三层记忆，`SnapshotBuilder.build` 再拼现有 fork 后缀；身份块 / 记忆段均冻结于快照、全部成员同源，role 不写入身份字段。

与既有件的关系：分身取消复用 busy-interrupt-redirect 协作式取消语义（§8.2 已落地件，协议不变）；fork 入队是调度（§7.2）的**输入类型扩展**（ForkEnvelope 走同一 admission），fork 轨全部在调度轨之后实施、接口迁就调度。

**生命周期终点**（[fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md) §3，实施 M6.7 #409–#413）：

- 分身创建时即写入带 `kind='fork_child'` 与 `fork_id` 的 `sessions` 行（经 `Lifecycle#touch`）。
- Join 事务提交即归档成员会话：`settled`（含 `result=failed`）、`expired`、`cancelled` 全覆盖；`partial` 只是标注，不是存储状态。
- 无复活入口；abort / crash 走 dormant → 人工归档。

**落位**（M6.7-WP1 #410）：

- `write_join_report` 增 `fork_id` / `member_session_keys` 形参：同一事务内先按成员会话键补行（`ON CONFLICT DO NOTHING`，`touch` 未装配时的兜底），再 `UPDATE … WHERE fork_id = ? AND kind = 'fork_child'`——报告行与归档状态原子可见，任一步失败整体回滚。
- `Executor` 增可选 `lifecycle` 参数：成员任务登记后 `touch(…, "fork_child", fork_id)`，装配了 lifecycle 的构造点可在 Join 之前按 `kind` 查到分身；未装配时跳过并 warn，不阻断 fork。
- 生产三处构造点已接线（M6.7-WP1b #505）：`gateway_dispatch.cr` 的 `handle_fork_command` 与 `register_dialog_fork_tool`（`ForkTool`）、`gateway.cr` 注入 `Engine`（DSL fork）、`engine.cr` 的 `fork_join_action` 透传到 `Executor`，均取 `Gateway#lifecycle_store`；未注入时仍由 Join 事务补行兜底。
- 存量回填取**迁移**形态（v10）：补建缺失的成员会话行，并按 memo `join:<fork_id>:written` 只归档「Join 报告已提交」的分身；同迁移补 `sessions(fork_id, kind)` 索引。
- 回填口径 `C2_after = C1`、`C3_after = 0` 由 `spec/platform/store/fork_session_backfill_spec.cr` 断言。

**落位**（M6.7-WP3 #412）：

- `event.session.archived` 帧三个发布点全部在持锁路径外（与 approval 事件同规则）：Join 事务提交后由 `JoinWriter#on_archive` 逐成员发布（`reason=joined`，Duplicate 幂等路径零事件）；`Lifecycle::Store#archive` 出口发布（默认 `manual`，可显式 `dormant_expired`）；`gc_archived` 每行提交后二次发布同 `session_key` 事件带新 `archived_path`（归档原因经 memo `archive:<key>:reason` 回读，存量行回退 `manual`）。
- 协议帧编码由组合根侧闭包完成（`Admin::IPC.event_line`），组件层不依赖 admin；未装配时 nil 跳过，不阻断 join / archive / GC（生产装配随 #505 走线）；sink 异常 observe 隔离，不回滚已提交 DB 事实。

### 8.5 模板库与实例化（M10.5 #162，契约摘要）

术语（模型 B，2026-12-19 裁决）：**模板 = 角色卡同层**——未实例化的 Agent 原型；实例（agents_root 下含 SOUL.md 的目录）由模板克隆生成，模板后续更新不影响已实例化 agent（快照语义）。SKILL.md `role:` 标签的措辞统一为「fork 角色技能」，机制不变（§8.4 的注入链）。

- 模板库根 `<data_dir>/templates/`（与 agents/、skills/ 同构；根不存在视为空库）；模板条目 = 子目录 + SOUL.md，治理字段在 `template.yml`（template_version / description / deprecated，缺省 v0 / 空 / false）。
- `templates.list` 只列模板库并带治理字段；agents_root 实例不混列；克隆基底双源解析（模板库优先回退 agents_root 现有目录，回执 `source: library / directory`）。
- 实例化统一入口 `agents.create`：覆盖集首版八项（model / provider / display_name / tags / category / persona_patch / memory.window / tools.allow），`api_key` 拒收（凭据走 providers + vault）；同名（目录或配置任一存在）默认拒绝；克隆产物剥离 `template.yml`。
- 审计：`agent.created` 载荷带 `source` 与 `template_version` / `template_sha256`（library 基底）或 `directory` + 目录 sha256（agents_root 回退基底）。
- 契约与治理细节见 [agent-template-semantics.md](../proposals/agent-template-semantics.md) §4/§5。

### 8.6 Agent 自身生效配置视图投影器（M12.9-WP1 #1164）

契约 [agent-config-self-view.md](../proposals/agent-config-self-view.md) §4。WP1 交付纯投影器
`Agents::SelfConfigView`（`src/agents/self_config_view.cr`）：输入 turn 开始时的配置快照、已解析
provider/model `Resolution`、生效 `Tools::Face` 与当前可见技能列表；不读文件、不读 ENV、不返回 raw 文档，
同输入同输出。输出 JSON 友好、稳定排序，顶层带 `schema_version`（当前 1）与自身 `agent_id`；四分区闭集
`model` / `limits` / `tools` / `skills`，各分区带 `source`（`default` / `global` / `agent` / `unavailable`）
与逐字段 `sources`；未知或未装配字段显式 `null` 且 `sources=unavailable`，不静默省略。

- `model`：生效 `model`、`provider`、有序 `fallbacks`（`{provider, model}`）、`api_key.status` 只报
  `configured|missing`（与 `ProvidersView` 共用 `Agents::ProviderSecretStatus`，不读回明文、不返回连接串）。
- `limits`：`memory`（`window` / `inject` / `consolidate` / `history`）、`compaction`（`enabled` /
  `idle_after_seconds` / `min_tokens` / `prefix_segments` / `token`）与 `retry` 的生效值；继承链复用既有
  `Agents::Memory::Settings` / `Sessions::Compaction::Settings`（内置默认 → 全局 → agent 覆盖）；非可空默认值
  字段（如 `memory.window` / `retry.*`）按生效值是否偏离内置默认归层，等值记 `default`。
- `tools`：`allow.raw` / `allow.normalized`、生效工具名 `effective` 与排除原因 `excluded`
  （`{name, source, reason}`）；与 `ToolsView` / `Face` 共用 `Tools::ViewProjection` 差集口径。
- `skills`：`allowlist`（`null` = 不限定，`[]` = 显式关闭）与生效可见技能名 `visible`（按名排序）。
- 脱敏：不返回原始 YAML/整份配置、`${VAR}` 环境值、API key/token/密码/私钥/vault 明文、provider
  `base_url`/连接串、其他 agent 或运维面字段。WP1 只交付投影器与字段面，不注册工具、不接 turn 身份/审计/写入
  （WP2/WP3）。

版本化结构样例（`schema_version: 1`；数组与 `limits.sources` 为节选示意，完整键闭集以投影器输出为准）：

```json
{
  "schema_version": 1,
  "agent_id": "main",
  "model": {
    "source": "agent",
    "sources": {"model": "agent", "provider": "agent", "fallbacks": "default", "api_key": "global"},
    "model": "deepseek-chat",
    "provider": "deepseek",
    "fallbacks": [],
    "api_key": {"status": "configured"}
  },
  "limits": {
    "source": "default",
    "sources": {"memory.window": "default", "compaction.enabled": "default", "retry.max_attempts": "default"},
    "memory": {"window": 50, "inject": {"enabled": true, "soul": 4000, "memory": 2000, "user": 1000}},
    "compaction": {"enabled": true, "idle_after_seconds": 1800, "min_tokens": 2000, "prefix_segments": 3},
    "retry": {"max_attempts": 3, "initial_delay_ms": 1000, "max_delay_ms": 8000}
  },
  "tools": {
    "source": "default",
    "sources": {"allow": "default", "effective": "default", "excluded": "default"},
    "allow": {"raw": ["*"], "normalized": "*"},
    "effective": ["session.read"],
    "excluded": [{"name": "web.fetch", "source": "web", "reason": "not_assembled"}]
  },
  "skills": {
    "source": "default",
    "sources": {"allowlist": "default", "visible": "default"},
    "allowlist": null,
    "visible": ["deploy"]
  }
}
```

### 8.7 config.view_self 只读工具与工具面接线（M12.9-WP2 #1165）

契约 [agent-config-self-view.md](../proposals/agent-config-self-view.md) §5。`Tools::ConfigViewSelfTool`
（`src/tools/config_view_self_tool.cr`）为默认注册的 `ReadOnly`/`Safe`/`Low` 工具 `config.view_self`：输入闭集
仅可选 `section`（`model`/`limits`/`tools`/`skills`）；非法/未知/非字符串 `section` 或 `agent_id`/路径/raw 等参数
返回结构化 `invalid_args`。默认返回完整 `SelfConfigView` 投影，指定 `section` 只返回 `schema_version`、
`agent_id` 与该分区。无 `agent_id` 入参；目标由当前 turn 的已认证 agent 身份派生：`GatewayTurn#agent_turn`
在 turn 起始绑定 `agent_id`/`turn_id` 与捕获同 turn 配置快照、`Face`、`Resolution`、可见技能与密钥状态的
投影闭包；工具校验 `ToolContext#session_key` 的 agent 段一致（不一致 `scope_denied`），未绑定 turn 上下文
fail-closed `context_unavailable`。

工具面：来源为 `config`（`Face::SOURCE_CONFIG`），纳入 `Face` 关闭/排除原因差集；默认随基础面开启，受
`tools.allow` 裁剪（排除原因 `tools.allow`）；前台只读收窄 `Reception::READ_ONLY_TOOLS` 保留 `session.read`
与 `config.view_self`，不授予写能力。读调用写审计日志 `tools.config_view_self`：`agent/session/turn/tool/
section/status`；审计与错误不含视图内容、秘密值或异常文案。不注入 system prompt、不改管理面命令、不提供
`config.update_self` 或其他写入能力。

### 8.8 配置快照、验收与 No-Go 证据（M12.9-WP3 #1166）

- 快照语义：`config.view_self` 的投影闭包在 turn 起始捕获配置快照、`Face`、`Resolution`、可见技能与密钥状态；
  同 turn 内不随热更新变化，热更新下一 turn 生效；并发 turn 各自保持自己的快照，不混用。
- 验收：`spec/agents/m12_9_self_config_view_acceptance_spec.cr`（E1–E4 复核与脱敏负例矩阵）、
  `spec/tools/m12_9_config_view_self_acceptance_spec.cr`（E5–E7 工具/allow/前台/审计）、
  `spec/platform/cli/m12_9_config_view_self_snapshot_acceptance_spec.cr`（真实 Gateway turn、热更新/并发快照与审计）；
  E1–E9 逐项证据与未验证项见 `docs/design/review/m12-gate.md` M12.9 段。
- No-Go 五条（原始 YAML/整份配置、秘密/环境值/连接串、其他 agent/运维字段、未开写开关可写、绕过 allow/前台）
  负例未复现；未实测真实 provider/模型遵循度、常驻生产 gateway/真实渠道、macOS 腿；`config.update_self`/审批、
  system prompt 注入、管理面命令与 `file.write`/`command.exec` 收紧均未交付（WP3 未过不得打 v0.10.0 tag）。
