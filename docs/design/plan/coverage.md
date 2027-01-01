# development-plan D. 覆盖矩阵与开放问题

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md) ｜ 上一节：[C](first-iteration.md) ｜ 下一节：[E](risks.md)

## D. 覆盖矩阵与开放问题

### D.1 design.md 16 章 → WP 映射（设计覆盖完整性自查）

| design.md 章节 | 实现承载 WP |
|---|---|
| §1 执行摘要 / §2 目标与非目标 | 全局：各 M-gate（非目标=不建，无 WP） |
| §3 三正交+路由+配置树 | M0-WP2（配置骨架）→ M1-WP1（数组化+路由）→ M5.0-WP3（#274 应用根目录与配置内相对路径）→ M11-WP2（路由对话形态维度与群绑定独占）→ M11.2-WP2（`agents.d/` 装载与主配置覆盖）→ M12-WP1（`mcp.servers` 与双 transport 配置）→ M12.3-WP2（`inbound_raw` 配置与校验）→ M12.6-WP3（`notices` 配置段）→ M13-WP1（`update` 配置块与受管安装模型）→ M13.3-WP1（`agents.<name>.thinking` 配置与校验）→ M13.4-WP1（`files` 配置与 workspace 根） |
| §4 分层架构+Crystal 要点 | M0-WP5（总线/worker）→ M0-WP3（持久层）→ 各渠道/管理面 WP 分层落位 |
| §5 多账号（生命周期/三渠道） | M1-WP1~WP7 → M10.2-WP3–WP5/WP7（微信、QQ 新渠道与 Telegram Managed Bots）→ M10.3-WP1–WP3（钉钉 Stream 渠道）→ M11-WP1（外部对话目标与全渠道入站规范化）→ M12.3-WP1（email MIME 解码与入站正文规范化） |
| §6 会话与记忆 | M0-WP3（FTS5+JSONL 双写）→ M0-WP6（记忆读写工具）→ M0-WP6b（SKILL.md 加载器，A7）→ M11-WP1/WP3（会话键 peer 即对话目标、来源投影）→ M11.5-WP1–WP6（会话消息自动入 FTS5、会话内检索与管理面全局检索）→ M11.6-WP1–WP5（活跃会话在 turn 边界按 token 阈值封口）→ M11.7-WP1/WP2 任务包/WP4 任务包（无人值守 run 终态即封口：run 起始登记、终态出口挂接与小段无摘要封口）→ M12.3-WP1–WP2（入站正文与原件的边界、原件留存与 `message.raw`）→ M12.6-WP2（notice 会话 kind 与收件箱）→ M11.8-WP1 任务包/WP3（身份块字段闭集、IdentityFacts 单一投影与 turn 注入顺序）→ M12.7-WP2/WP4（ContextBuilder 每轮上下文组装、SessionCompactor 与摘要版本/审计重放）→ M12.8-WP1–WP3（成功封口日志与 sessions.list 封口计数/最近封口时间）→ M12.10-WP1–WP3（sessions.segments 段视图、sessions.read segment_seq 与归档 v2 段回放）→ M13.1-WP1–WP3（上下文检查器 preview/observed 投影与来源/wire 溯源） |
| §7 编排 | M2-WP1~WP6 → M9.2-WP1–WP4（编排写命令）→ M9.6-WP1–WP5（workflow 执行 Agent）→ M10-WP1–WP7（无人值守恢复与对账）→ M10.4-WP1–WP6（workflow 写命令闭环：校验同源、写后对账、文件可管与列表语义）→ M11.4-WP1–WP5（workflow 运行回执通道：`report` 块校验、终态回执与恢复收口单报）→ M12.2-WP1–WP5（webhook 入站安全：`trigger.security`、HMAC 验签与防重放、per-hook 限流与观测）  → M13.2-WP1–WP5（workflow agent.turn 回合原语：DSL 校验与回合会话派生、Engine 桥接、Gateway 串行回合与 report run.reply）→ M13.4-WP1–WP4（原生文件工具：共享路径策略、只读工具与 file.edit）→ M13.5-WP1–WP5（SSE 订阅触发器：`trigger.type: sse` 与 `TriggerSse` 校验、SseParser / SseSubscriber、`trigger_cursors` 与 admission 接线、`agent.turn` `input` 键、端到端验收）→ M13.6-WP1–WP4（文件 tail 触发器：`trigger.type: file` 与 `TriggerTail` 校验、`triggers.file_roots` 路径策略、TailFollower、`tail_loop` 与 admission 接线、端到端验收） |
| §8 协作 | M3-WP1~WP3 → M10.5-WP1–WP5（Agent 模板与角色卡同层：模板库、实例化契约与治理）→ M10.6-WP1–WP4（`/fork` 斜杠指令：对话层命令直发 fork）→ M12.4-WP1–WP3（message_agent 目标校验单源、`agents.list` 只读名册与 system prompt 紧凑名册）→ M12.6-WP1–WP4（broadcast/notice 模型、notice 会话、事件源与聚合回执） |
| §9 管理面 | M0-WP7（NDJSON）→ M1-WP9（HTTP）→ M1-WP8（reload 命令）→ M2-WP6（runs API）→ M3-WP6（插件生命周期 API）→ M9.1（Web 管理台）→ M9.2–M9.5、M9.7（管理命令，见 D.1.15–D.1.21）→ M10.1-WP1–WP5（编译期文件发现、命令/认证/IPC/HTTP 单源与漂移回归）→ M10-WP2/WP4（恢复投影与处置）→ M10.2-WP1/WP8（onboarding.verify 与渠道入口）→ M10.3-WP4/WP5（配对码命令与钉钉入口）→ M10.4-WP2–WP4（写前查重与写后对账、删除与定位前置、`workflows.list` 四段语义）→ M11-WP3/WP5（`sessions.list` 结构化来源与面板分组只读视图）→ M11.2-WP3/WP5（`agents.import` 与 `agents.list.origin`）→ M11.5-WP4（`sessions.search` 全局检索）→ M12-WP3（MCP IPC/CLI/sebas-web 只读管理面）→ M12.2-WP3（`metrics.hooks` 只读命令）→ M12.3-WP2/WP3（`message.raw` 工具面与 `inbound.drops.list` 只读命令）→ M12.4-WP2（模型面 `agents.list` 与管理面同名同义）→ M12.5-WP1–WP4（CLI 双模客户端、P0 包装、P1 agents.get/messages.send 与错误码）→ M12.6-WP3（notices.broadcast / notices.list）→ M13-WP4（`update.status` 只读投影与 update CLI）→ M12.8-WP2（`sessions.list` 的 `sealed_segment_count` 与 `last_sealed_at`）→ M12.9-WP2（`config.view_self` 自身生效配置只读工具）→ M12.10-WP1/WP2（`sessions.segments`、`sessions.read` `segment_seq` 与归档段视图回放） → M13.1-WP2/WP3（`sessions.context` 上下文与逐段来源只读检视）→ M13.3-WP3（`agents.list` 的 `thinking` 只读字段与 `agents.update` 的 thinking patch） |
| §10 安全模型 | M0-WP6（registry risk/replay）→ M1-WP7（keyring）→ M2-WP4（审批）→ M3-WP5（沙箱）→ M9.6-WP1/WP4（workflow `agent` 装载校验 fail-closed）→ M10-WP3–WP7（恢复防重、对账与负例）→ M10.2-WP1–WP9（验证码与上下文秘密、端点白名单、默认访问与许可闸）→ M10.3-WP1–WP6（未配对 fail-closed、配对码一次性、`sessionWebhook` 保护）→ M11-WP2/WP4（群绑定独占 fail-loud、名称缓存不进凭据与 LLM）→ M12.2-WP1–WP3（webhook per-hook 凭据、HMAC 验签、时间窗、per-hook 限流与审计）→ M12.3-WP2–WP3（原件 opt-in 留存与权限、当前会话隔离、不可信标记、丢弃记录）→ M12.4-WP1–WP3（名册字段闭集、allow 裁剪、front desk 边界、净化与有界预算）→ M12.5-WP1–WP4（CLI token 打码、写命令认证/不假成功、messages.send 不放宽 source 校验）→ M12.6-WP1–WP4（广播权限、token、限流、会话隔离与正文上限）→ M13-WP1/WP3（清单签名与内嵌公钥、受管路径与状态 fail-closed、回滚边界、日志脱敏）→ M11.8-WP1 任务包（身份块字段闭集、隐私与无秘密/路径注入）→ M12.7-WP1–WP5（宿主不可删段、capability 最小授权、诊断脱敏与失败 fail-closed）→ M12.8-WP1/WP3（封口日志不写正文/摘要全文/凭据）→ M12.9-WP1–WP3（脱敏字段闭集、无秘密/连接串/其他 agent 信息、tools.allow 与前台只读裁剪、读调用审计）→ M13.3-WP2/WP3（thinking 安全降级不制造 400、WARN 不记正文、旁路隔离）→ M13.4-WP1/WP3（workspace 路径与 protected paths、FileWrite 台账）→ M13.5-WP1/WP3（SSE 目标网段与 scheme 护栏、vault 凭据与 query 脱敏）→ M13.5-WP4（触发正文不可信包裹与缺 memo fail-closed）→ M13.6-WP1/WP3（`triggers.file_roots` fail-closed 白名单、`SEBAS_HOME` 与非常规文件拒绝、打开期 realpath 复检） |
| §11 配置热更新 | M1-WP8（+EX-W1-03 前置冒烟）→ M5.0-WP3（启动根目录与数据路径固定，变更须重启）→ M9.2-WP2（workflow 热重载）→ M9.4-WP2（providers 写管线先验后换）→ M10.2-WP2/WP6（热更新启停与 Telegram 凭据迁移）→ M10.3-WP2（Stream 长连接启停幂等）→ M11.2-WP2（`agents.d/` 目录 watch）→ M12-WP2（MCP Manager、双 transport 与 generation 热更新）→ M12.2-WP2（`trigger.security` 随 workflow 热重载生效）→ M12.3-WP2（`inbound_raw` 配置热更新）→ M12.4-WP1–WP3（`@config` 换引用后目标校验与名册生效）→ M12.6-WP3（notices 配置热更新）→ M13-WP1（`update` 配置块装载校验）→ M11.8-WP1 任务包（`identity.inject` 配置继承与开关解耦）→ M12.7-WP1/WP3（context 配置互斥选择与热更新版本快照）→ M13.3-WP1/WP3（`agents.<name>.thinking` 热更新与 turn 开始快照）→ M13.4-WP1/WP4（`files` 配置热更新与 turn 快照）→ M13.5-WP3（sse 订阅随 workflow 热重载按指纹建断连）→ M13.6-WP3（file 订阅随 workflow 与 `file_roots` 热更新按指纹建停） |
| §12 插件脚本层 | M3-WP4（子进程/DSL/精确 action+hook 派发）→ M3-WP5（21 hook 注入与沙箱）→ M3-WP6（包与生命周期）→ M9.7-WP1–WP4（`plugins.*` 九命令与 capability 确认闸门）→ M12.7-WP1/WP5（ContextBuilder / SessionCompactor 显式扩展点与插件派发）→ M13.1-WP3（`llm.request.before` 只读链 trace） |
| §13 目录结构 | 全 WP 的模块归属总表（A 节各包「范围」字段已逐一对齐 §13 目录；**skills/ 归 M0-WP6b、providers/ 归 M0-WP5 实例池骨架——原隐含承载现显式声明**）；M12.3 新增 `src/channels/email/mime.cr`、`src/tools/message_raw_tool.cr` 与 inbound raw/drop 存储；M12.4 新增 `src/agents/agent_roster.cr` 与 `src/tools/agents_list_tool.cr`；M12.5 新增 CLI 公共命令/输出/错误模块与 `docs/skills/sebas-cli/`（按 WP1–WP5 范围逐包落位）；M12.6 新增 `src/orchestration/notices/`、`src/platform/store/notice_store.cr` 与 `src/platform/cli/gateway_notices.cr`；M13 新增 `src/platform/update/`（受管安装、状态机、清单验签、下载暂存、监督器与恢复）；M11.8 新增 `src/agents/identity_prompt.cr`；M12.7 新增 `src/agents/context_builder.cr`、`src/sessions/compaction/session_compactor.cr` 与规范化上下文审计存储（按 WP1–WP5 落位）；M12.9 新增自身生效配置视图投影器与 config.view_self 工具（按 WP1–WP2 落位）；M12.10 新增 `sessions.segments` 命令与 SessionArchive v2 段格式（按 WP1–WP2 落位）；M13.3 新增 `Providers::ThinkingOptions` 与逐候选 wire 映射 helper（`src/providers/`）；M13.4 新增 `src/tools/files/`（共享路径策略与四个文件工具）；M13.5 新增 `src/orchestration/triggers/sse_parser.cr` 与 `sse_subscriber.cr`、`src/orchestration/dsl/trigger_sse.cr`、`src/platform/cli/gateway_triggers.cr` 与 `trigger_token_command.cr`、`src/platform/store/trigger_cursor_store.cr`、`src/platform/keys/trigger_secret_store.cr`；M13.6 新增 `src/orchestration/dsl/trigger_tail.cr`、`src/orchestration/triggers/file_path_policy.cr` 与 `tail.cr` |
| §14 路线图 | 本计划 A/B 节本体（验收勾稽） |
| §15 风险 | E 节前置冒烟+各 WP 风险栏+M-gate 第 5 条 |
| §16 来源对照表 | 本文 0 节证据纪律（引用不升级） |
| 附录 5 项待决策 | 第 1 项已定名 Seneschal；附录 5 首批能力已定为工具/钩子/定时/受控 `memory.backend`，risk 只能由宿主策略调整（design.md §12.9）；附录 2 首渠道 email 已落地 |

自查：16 章全部有承载；§14 各期验收逐条落进 WP 验收，跨文档定位统一使用 design.md §14 对应期次，避免行号随修订漂移。[推演]

### D.1.1 提案 §→WP 映射（2026-11-20 追加，承诺与日历提案覆盖自查）

| 提案章节 | 实现承载 WP |
|---|---|
| §1 核心判断 / §2 七原则 | 全局：M5–M7 各期门禁（原则=不建，无 WP） |
| §3.1 最小捕获（Outcome/Source/跟进依据） | M5.3-WP1 |
| §3.2 九态生命周期 | M5.0-WP1（定稿）→ M5.1-WP2（落库） |
| §3.3 提醒纪律（一个未决通知/不重推/Snooze 形成新时间） | M5.1-WP2（DB 约束）→ M5.2-WP1（静默）→ M5.2-WP3（Delivery） |
| §3.4 Today 六段视图 + 日终四操作 | 语义与计算归 M5.2-WP4（取数口径/排序/容量缺口/四操作状态迁移/延期历史）；命令暴露与渲染归 M5.3-WP2（`today.view`/`today.dayend`） |
| §4.1 十对象 | M5.0-WP1（语义）→ M5.1-WP2（四对象落库）→ M5.2-WP3（Delivery）→ M6.1-WP1（ExternalLink）→ M7.0-WP1（Projection） |
| §4.2 四类时间表示 / RRULE 原文保留 / DST | M5.0-WP2 |
| §5 cron 退到唤醒基础设施层 | M5.1-WP3（持久调度）→ M5.3-WP3（归位） |
| §6 三种接入深度 / 所有权矩阵 / 外部变化只触发评估 / 隐私与失败四态 | M6.0-WP1（能力矩阵与失败语义）→ M6.3-WP1（重估链路）→ M6.3-WP2（隐私落地）→ M7.0-WP1（深度 3 契约） |
| §7 canonical superset + 三 provider + 同步元数据六类 | M6.0-WP1 → M6.1-WP1/WP2 → M6.2-WP1/WP2/WP3 |
| §8 非目标 | B.3 第 7 条拒绝口径 |
| §9 首闭环七条 + 必须验证边界六条 | M5.4-WP1（第 1/2/4/5 条）、M6.4-WP1（第 3 条与边界六条）、M7.2-WP1（第 6 条） |
| §10 来源清单 | 本文各 WP 的 [来源: 仓库:path:line] 锚点（不单独设 WP） |

自查：提案 §1–§10 全部有承载；§9 七条首闭环保留第 7 条（「承认无解」的用户体验）由 M5.2-WP1 评估器的「请求审批/保持休眠」分支承接，不另设包。[推演]

### D.1.2 起：各提案 §→WP 映射（已拆出）

各提案的章节 → 实现工作包映射自 2026-12-20 起拆为四册：D.1.2–D.1.29 位于
[coverage-proposals.md](coverage-proposals.md)，D.1.30–D.1.36 位于
[coverage-proposals-m12.md](coverage-proposals-m12.md)（含 D.1.39–D.1.42），D.1.37 位于
[coverage-proposals-m13.md](coverage-proposals-m13.md)，D.1.38 位于
[coverage-proposals-m11-8.md](coverage-proposals-m11-8.md)：
本文件物理行数逼近 400 行上限，按「按章拆分、章号不变」拆出。小节号沿用；本文件与各计划文档里「见 D.1.x」的提法指向该分册，
新增提案的映射追加在分册末尾。

### D.2 开放问题（计划视角发现，**不发明新设计决策**——设计变更归属 design.md 修订）

| # | 问题 | 建议归属 |
|---|---|---|
| 1 | ~~Gmail 路线（附录 3）~~ **已定（2026-11-26，E.1-4 / #23）**：继续应用专用密码 + IMAP IDLE / SMTP，M0-WP4 不增估时、不引入 GCP 外部依赖。兜底三项中**指数退避 5s→60s 已完成**（2026-12-06 随 #570 合并 `ff380f2`），兜底轮询 5 分钟与假活判定**仍待实现**，列入后续邮箱实现包；切换 API 的触发条件见 [spec/05-multi-account.md](../spec/05-multi-account.md) §5.4 | 已裁决（#23）；余下实现缺口由 M8.1-WP6（#239）承接 |
| 2 | M0 期最小审批交互未在 design.md §14 M0 验收中显式列出，但 M0-WP6 发消息工具若 risk:high 触发审批，TUI 最小问答是 M0-WP7 隐含需求——已计入 WP7 范围，若用户希望 M0 全自动（approval.mode=off）则 WP7 减 0.5 pd | design.md 附录 4（审批默认模式）联动；本计划按「M0 含最小审批问答」排期 |
| 3 | TUI 选型（termisu vs 自写）需 M0-WP7 开工前 spike 定案，design.md 仅给候选未定 | M0-WP7 内含 0.5 pd spike，决策记录回写 design.md §16#33 |
| 4 | 企微 AIBot 主动发消息 API 未逐页核对（§15.1.1）：若开工首日核对发现 API 形态与笔记不符，回调备选升级为主路——估时已含回调完整实现，不扩 M1 区间，但 M1-WP4 的 demo 验收口径（长连接免公网卖点）可能降级 | M1-WP4 开工首日核对任务；结论回写 design.md §15.1.1 |
| 5 | ~~平台名【占位】~~ **已解决**：定名 **Seneschal**（[naming.md](../naming.md) 14 候选撞名全核实）；若推翻，替换 design.md 与本文标题/附录中的「Seneschal」字样 | lead 裁断记录（naming.md） |
| 6 | **真实日历账户未就绪**：M6.4 的「至少两 provider 真机 round-trip」需要真实 Google/Graph/CalDAV 只读账户（E.1#9）。若 W1 期未申请，M6 只能交「引擎+回放」，v0.4.0 顺延——排期上表现为 M6.4 从 0.5 周膨胀到「无限等待」，**不可用估算吸收** | E.1#9（用户侧动作）；本计划按「M6 开工前两周申请」排期，逾期即触发 v0.4.0 顺延 |
| 7 | **CalDAV 与其他 provider 的顺序**：三 provider 可并行（B.1 无相互边），但 CalDAV 是「不受厂商 API 变更影响」的长期底座。若首要目标是稳定性应优先 CalDAV（M6-W3），若首要目标是先接自家账户应优先 Google/Graph。**排期表按 CalDAV→Google→Graph 顺序**，可在 W3 前调换而不改总估时 | 用户偏好；本计划按 CalDAV 优先 |
| 8 | **provider 估时普遍偏乐观**：M6.2 三包各 3–5 pd 基于「契约已定+回放测试」假设；实际 OAuth/scope 审批、分页边界、410 重建各可能 +1–2 pd。若三包同时上限，M6 由 20–34 上探至 30–40 pd（+1–2 周） | M6 期风险池（B.9.1 已按上限列）；不加缓冲到包内，超期则拆 v0.4.1 |
| 9 | **M5.2-WP2 与调度轨的耦合**：admission 接线依赖 #4/#5 完成或接口冻结（E.1#8）。若调度轨拖期，M5 的提醒投递无法与用户消息共用批次预算——降级方案是「提醒走独立通道并显式标注未并入 admission」，但会破坏提案 §2「先评估再打扰」的一致性 | #4/#5 轨道进度；本计划按 E.1#8 冻结口径排期，逾期则 M5 门禁列未验证项（冻结态不挡 v0.3.0，三条件见 M5.4-WP1） |
| 10 | **M7 写权限账户与 M6 只读账户不通用**：M7 需写 scope 且要一个专职 Sebas 日历（不复用主日历）。若沿用 M6 的只读授权结论，M7.1-WP1 会卡在真机段——该包只能用假 provider 回放，v0.5.0 无法发版 | E.1#11（用户侧动作）；本计划按「M7 开工前两周申请」排期，逾期 M7 门禁列未验证项、不发 v0.5.0 |
