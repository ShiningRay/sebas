# docs/design 文档索引

> 导航：[仓库 README](../../README.md) ｜ [设计总览](design.md) ｜ [计划总览](development-plan.md)

本目录是 sebas 的全部设计与计划文档。原先 `design.md`（1026 行）与 `development-plan.md`（1051 行）两件过大、不利检索，2026-11-20 按章/按节拆成 `spec/` 与 `plan/` 两个子目录，两件主文件改为**总览与索引**，条目内容不重复。

## 从哪进

| 你想做 | 进这里 |
|---|---|
| 了解产品形态与设计取舍 | [design.md](design.md) → [spec/](spec/README.md) |
| 知道怎么建、多久、门禁是什么 | [development-plan.md](development-plan.md) → [plan/](plan/README.md) |
| 查当前正在推进的提案 | [proposals/](proposals/) |
| 追溯某个决策的调研依据 | [research/](research/) |
| 看历史门禁/验收/核验记录 | [review/](review/) |
| 开发流程与 Agent 角色分工 | [process/](process/README.md) |

## 设计正文 `spec/`（17 篇，按章拆自 design.md）

[spec/README.md](spec/README.md) 是章节索引。章号与 `§锚` 保持不变——`design.md §12.11` 指向 [spec/12-plugin-layer.md](spec/12-plugin-layer.md) 的对应小节；**行号锚已全部废弃**。

## 开发计划 `plan/`（21 篇，按节拆自 development-plan.md）

[plan/README.md](plan/README.md) 是总入口，四组：

- `plan/00-baseline.md`：输入与证据基线。
- `plan/wbs/`：M0–M13 工作包分解，一期一文件；M6.6 运行基线与 M6.7 分身归档各单列扩展分册。
- `plan/schedule/`：B.1 DAG、B.2 逐周排期、B.3 门禁（M13 系列开工闸见分册 `gates-m13.md`）、B.4–B.7 门禁结论、B.8 M4 排期、B.9 M5–M7 排期与版本计划。
- 顶层八篇：首迭代、覆盖矩阵、提案映射四分册（2026-12-20 自覆盖矩阵拆出，2026-12-21 续拆 M12，2026-12-23 续拆 M13 与 M11.8）、外部依赖。

## 提案 `proposals/`（64 篇）

| 文件 | 行数 | 主题 |
|---|---|---|
| [file-tail-trigger.md](proposals/file-tail-trigger.md) | — | 文件 tail 触发器：`trigger.type: file` + `tail` 子段、`triggers.file_roots` fail-closed 路径策略、TailFollower 完整行攒批与截断/轮转检测、`tail_loop` 与 admission 接线、游标与对账重载（#1313 accepted，M13.6；共用件对齐 M13.5） |
| [sse-subscribe-trigger.md](proposals/sse-subscribe-trigger.md) | — | SSE 订阅触发器：`trigger.type: sse` + `sse` 子段与网段 / scheme 护栏、SseParser / SseSubscriber 长连接与 `Last-Event-ID` 续传去重、`trigger_cursors` 与 admission 接线、vault 凭据 CLI、`agent.turn` `input` 键与不可信包裹（#1314 accepted，M13.5） |
| [workflow-agent-turn.md](proposals/workflow-agent-turn.md) | — | workflow agent.turn 回合原语：DSL 白名单与参数闭集、按 workflow 派生回合归属会话与 M11.7 适用判定、Engine runner/会话锁桥接、Gateway keyed 串行回合执行器复用 agent_turn、report 模板扩 `${run.reply}`（#1246 accepted，M13.2） |
| [context-inspector.md](proposals/context-inspector.md) | — | 上下文检查器：按会话检视模型上下文内容与逐段来源（preview 零副作用重建与 token 预检、observed 内存快照与插件链只读 trace、sessions.context 强制鉴权、OpenAI/Anthropic wire 投影）（#1254 accepted，M13.1） |
| [session-segment-view.md](proposals/session-segment-view.md) | — | web 会话历史段视图（主仓侧）：sessions.segments 命令与 sessions.read segment_seq 夹取、68 条 manifest 基线、SessionArchive v2 信封与 v1 兼容回放、sebas-web 跨仓回链（#1080 accepted，M12.10） |
| [agent-config-self-view.md](proposals/agent-config-self-view.md) | — | Agent 配置自省：脱敏自身生效配置只读视图 config.view_self（四分区字段闭集与来源层、复用 ProvidersView/ToolsView 口径、tools.allow 与前台只读裁剪、读调用审计；写入另案）（#1131 accepted，M12.9） |
| [compaction-observability.md](proposals/compaction-observability.md) | — | compaction 可观测性：成功封口逐段 info 日志（Store 成功分支、source/event_id、/new 合并）、LLMCompactor 成功日志、IdleSealer scan debug 与 sessions.list 的 `sealed_segment_count`/`last_sealed_at`（#1081 accepted，M12.8） |
| [pluggable-context-management.md](proposals/pluggable-context-management.md) | — | 上下文管理可插拔：ContextBuilder 与 SessionCompactor 显式扩展点、context 配置与 manifest provides 互斥、内置实现与宿主 token 预算、每轮重算与请求变换边界、规范化上下文审计/重放、插件派发与示例策略（#159 accepted，M12.7） |
| [agent-identity-prompt.md](proposals/agent-identity-prompt.md) | — | Agent 身份与运行环境注入：IdentityFacts 单一投影、turn system prompt 前置结构化身份块与身份问答规则、`identity.inject` 独立开关与 fork 快照口径（#1134 accepted，M11.8；WP1 #1215 已合入，WP3 #1150 验收与探针矩阵见 m11-gate.md M11.8 段） |
| [self-update.md](proposals/self-update.md) | — | 主程序自动更新：版本化受管安装、签名清单与安全暂存、退出码 75 监督器与 ready 提交、有界回滚与 schema 兼容边界、update 命令与自动策略（#1112 accepted，M13） |
| [thinking-config.md](proposals/thinking-config.md) | — | LLM 思考开关与强度配置：Agent 级 `enabled` / `effort` / `budget_tokens`、请求级 ThinkingOptions 与 Provider 签名、逐候选 wire 映射与 400 安全降级、Anthropic max_tokens 联动、旁路隔离与 fork 继承、最小管理面（#1244 accepted，M13.3） |
| [file-tools.md](proposals/file-tools.md) | — | 原生文件工具：工作区受限的 `file.list` / `file.read` / `file.search` / `file.edit`、`files` 配置与共享路径策略、protected paths、精确替换与 FileWrite 台账（#1288 accepted，M13.4） |
| [agent-broadcast-notices.md](proposals/agent-broadcast-notices.md) | — | Agent 广播与系统状态通知：notice 会话、账号健康事件源、broadcast_id 幂等与逐目标聚合回执（#1035 accepted，M12.6） |
| [agent-roster-discovery.md](proposals/agent-roster-discovery.md) | — | Agent 同僚发现与目标校验：配置真值目标校验、只读 `agents.list` 名册与 system prompt 紧凑名册（#1034 accepted，M12.4） |
| [email-inbound-normalization.md](proposals/email-inbound-normalization.md) | — | email 入站正文规范化：MIME 解码、text/plain 优先与 HTML 提取文本、附件清单、原件 opt-in 留存、`message.raw` 当前会话只读取用（#1011 accepted，M12.3；WP1–WP3 已合入 #1229/#1242/#1250，WP4 文档回写与实现勘误见 §5.7） |
| [webhook-ingress-security.md](proposals/webhook-ingress-security.md) | — | webhook 公网暴露安全加固：per-hook 凭据与 vault、`trigger.security`、HMAC 验签与时间戳窗、per-hook 限流、告警与 `metrics.hooks`（#1003 accepted，M12.2；WP1–WP3 已合入 #1236/#1237/#1238，WP4 文档/示例回写见 #1029，WP5 独立验收待做 #1030） |
| [mcp-client-wiring.md](proposals/mcp-client-wiring.md) | — | MCP 能力面接入收尾：`mcp.servers`、双 transport 生产装配、Agent/workflow default-deny、generation 热更新与 IPC/CLI/sebas-web 只读管理面（#1000 accepted，M12） |
| [admin-command-auto-registry.md](proposals/admin-command-auto-registry.md) | — | Admin 命令自动注册：编译期文件发现、类型化 handler 与域 adapter、命令/认证/IPC/HTTP 单源、67 条表征与漂移回归（#1010 accepted，M10.1 高优先级） |
| [compaction-run-terminal-seal.md](proposals/compaction-run-terminal-seal.md) | — | compaction 触发补全：无人值守 run 终态即封口——cron/webhook/event/account 归属会话终态封口、run 起始登记与 hook 准入 agent 口径统一、低于 `min_tokens` 无摘要直封、workflow `compaction.seal_on_run_end` 关闭开关（#985 accepted，M11.7；#993/#1213 已合入，契约回写与 §11 见 #1214，E1–E18 验收见 m11-gate.md M11.7 段） |
| [compaction-token-trigger.md](proposals/compaction-token-trigger.md) | — | compaction 触发补全：接近上下文上限的动态压缩——活跃会话在 turn 边界按 token 阈值封口、触发消息进新段、启发式兜底并以首轮 usage 校准、`compaction.token` 配置链（#951 accepted，M11.6；WP1–WP3 已合入 #980–#982，契约回写、spec 06/13 与提案 §11 见 #983，WP5 验收待做） |
| [transcript-full-text-search.md](proposals/transcript-full-text-search.md) | — | transcript 全文检索：会话消息自动入 FTS5 与存量回填——CJK 单字预切分、游标驱动索引器、模型侧 `session.search` 限本会话、管理面 `sessions.search` 与 `memory.search` 收敛（#950 accepted，M11.5；WP1–WP4 已合入，契约回写、spec 06/09/13 与提案 §11 见 #975，WP6 验收待做） |
| [workflow-report-channel.md](proposals/workflow-report-channel.md) | — | workflow 运行回执通道：cron/webhook run 终态可配置回报——workflow 级 `report` 块（`on` 闭集 done / failed / stopped）、`${...}` 模板最小集、有活动恢复记录时暂缓而恢复收口后按原 Run 粒度单报、复用 message.send 通道与幂等键（#948 accepted，M11.4；WP1–WP4 已合入，契约回写、spec 与示例见 #967） |
| [console-fork-command.md（M10.6 实现中→已落地，见条目状态）](proposals/console-fork-command.md) | — | 控制台 `/fork` 斜杠指令：注册对话层命令直发 fork——全渠道加 elevated 白名单准入、父会话固定当前会话、直发豁免审批、spawn 异步执行与 fork_id 前移（#946 accepted，M10.6） |
| [env-file-loading.md](proposals/env-file-loading.md) | 128 | `.env` 环境变量来源：`<home>/.env` 定位、真实 ENV 优先、overlay 回滚、与 `config.yaml` 同管线热更新与未展开占位符 fail-closed（#223 accepted，M7） |
| [e2e-harness.md](proposals/e2e-harness.md) | 165 | e2e 执行面：顶层目录、独立入口与配置契约、CI spec 零外部依赖护栏与机读报告，#522 的 L4 落地面（#523 accepted，M6.9） |
| [calendar-test-layering.md](proposals/calendar-test-layering.md) | 133 | 外部日历适配器测试分层：CalDAV 进程内假服务 + 真实传输集成 spec（L3）、Google/Graph fixture 外置与请求形状基线（L2）、L1–L4 证据口径与「什么不算验证」（#522 accepted，M6.8） |
| [command-execution.md](proposals/command-execution.md) | 177 | 本地命令执行：argv + shell 双模、allowed_commands 与 token 级 hardline 双闸、L3 审批与进程树治理（#493 accepted，M8.4） |
| [chat-slash-commands.md](proposals/chat-slash-commands.md) | — | 对话层斜杠命令集：服务端唯一入口、A2 判定与引用剥离、三级权限、注册表驱动 `/help` 与 `commands.list`（#622 accepted，M8.6；2026-12-20 修订「明确不做 /fork」一条，`/fork` 归 console-fork-command.md） |
| [channel-qr-onboarding.md](proposals/channel-qr-onboarding.md) | — | 渠道扫码建 Bot：统一 onboarding 状态机、飞书设备授权与企微智能机器人、`bot_id` 字段与默认访问范围（#817 accepted，M8.7） |
| [weixin-qqbot-telegram-channel-onboarding.md](proposals/weixin-qqbot-telegram-channel-onboarding.md) | — | 微信/QQ/Telegram：扫码绑定与 Managed Bots 创建、Channel 运行时、验证码与许可闸（#871 accepted，M10.2） |
| [dingtalk-channel-onboarding.md](proposals/dingtalk-channel-onboarding.md) | — | 钉钉渠道：设备授权式扫码 Provider、`DingtalkAccount`、Stream 长连接运行时、`sessionWebhook` 出站与一次性 owner 配对码（#873 accepted，M10.3） |
| [workflow-write-consistency.md](proposals/workflow-write-consistency.md) | — | workflow 写命令闭环：单文件判定单一真源、写前查重与写后对账、禁用态与异名手写文件可管理、`workflows.list` 四段语义（#899 accepted，M10.4） |
| [agent-template-semantics.md](proposals/agent-template-semantics.md) | — | Agent 模板与角色卡同层语义：模板 = 角色卡（模型 B）、模板库独立根与治理字段、实例化统一 `agents.create`、快照与同名拒绝、账本审计（#162 accepted，M10.5） |
| [external-conversation-session-model.md](proposals/external-conversation-session-model.md) | — | 全渠道外部对话会话模型与 Agent 会话视图：统一 ConversationTarget、Lark 群聊按 `chat_id` 隔离、群绑定独占、`sessions.list` 结构化来源、面板分组只读视图（#923 accepted，M11；WP1–WP5 已合入，WP6 规格文档回写、提案由 Maintainer/Scribe 跟进，WP7 待验收） |
| [agent-manifest-format.md](proposals/agent-manifest-format.md) | — | AMF 与批量导入通路：AMF v1 字段闭集与人格来源四选一、`agents.d/<id>.yml` 装载与主配置节点级覆盖、原子导入与 `agents.create` 共用发布原语、模板格式折回 AMF（#161 accepted，M11.2；WP1–WP4 已合入，契约回写与 `examples/amf/` 示例/迁移指引见 #940） |
| [agent-memory-layers.md](proposals/agent-memory-layers.md) | — | Agent 记忆分层落地：五层 Markdown 读写单点、turn 启动注入与独立预算、HISTORY 追加与每日笔记索引、巩固 fiber 的双触发与失败语义、管理面 `memory.*` 命令闭集（#949 accepted，M11.3；WP1–WP5 已合入，契约回写与示例见 #961，实现偏差已回写提案 §11（#961 清单随 #975 落笔）） |
| [accounts-admin-write.md](proposals/accounts-admin-write.md) | — | 账号写命令族：accounts.* 七命令、服务层共享、enabled/待补凭据状态、`credential_refs` vault 与 source-only 轮换（#692 accepted，M8.8） |
| [unattended-recovery.md](proposals/unattended-recovery.md) | — | 无人值守任务自动恢复：结构化错误、持久恢复、Attempt 谱系、结果对账与受控重计划（#827 accepted，M10） |
| [mcp-protocol-support.md](proposals/mcp-protocol-support.md) | 377 | MCP 双向接入：Client/Server、stdio/Streamable HTTP、工具桥接与 OAuth 2.1 治理（#456 accepted，M8.3） |
| [web-search-fetch.md](proposals/web-search-fetch.md) | — | 本地优先的网页搜索与正文抓取：SearXNG + HTTP 提取，明确排除浏览器（#458 accepted，M7.6） |
| [calendar-adapter-contract.md](proposals/calendar-adapter-contract.md) | — | 外部日历与 TODO 适配器契约、六类同步元数据、三值能力矩阵与隐私/失败语义（M6.0-WP1，#78） |
| [runtime-benchmark.md](proposals/runtime-benchmark.md) | — | 运行性能基线：调度、持久化、恢复、容量与 fork/join（#349 accepted，M6.6） |
| [fork-join-lifecycle.md](proposals/fork-join-lifecycle.md) | — | Fork/Join 分身生命周期：Join 即归档 + 归档/休眠/分身会话只读界面（#403 accepted，M6.7） |
| [sebas-cli-agent-facing.md](proposals/sebas-cli-agent-facing.md) | 302 | CLI 双模命令面：IPC 客户端、isatty 输出、退出码契约与 SKILL.md（#419 accepted，2026-12-21 改排 M12.5） |
| [skill-sedimentation.md](proposals/skill-sedimentation.md) | 200 | Skill 沉淀闭环：生产接线、技能工具面、后台 review、渐进式披露与 curator 治理（#441 accepted，M7.4） |
| [lesson-experience-archive.md](proposals/lesson-experience-archive.md) | — | Lesson 经验档案、反例与规则固化（#366 accepted，M5.5） |
| [ai-code-review-principles.md](proposals/ai-code-review-principles.md) | 124 | AI code review：建议、确定性验证与人工裁决分离（#317 accepted，#319 实施中） |
| [remove-evidence-state-machine.md](proposals/remove-evidence-state-machine.md) | 166 | Evidence 状态机清退，改用三层证据体系（#313 accepted，随 #315 落地） |
| [schedule-metadata-slimming.md](proposals/schedule-metadata-slimming.md) | 98 | 调度元数据瘦身：kind→label、依赖→blockedBy 单源化（#315 accepted） |
| [sebas-home.md](proposals/sebas-home.md) | 109 | `~/.sebas` / `SEBAS_HOME` 应用根目录与测试主目录隔离（#274 accepted-design，M5 待实现） |
| [interactive-setup.md](proposals/interactive-setup.md) | 228 | 交互式初始化：Provider + Agent + 本地 TUI 首次配置（#145） |
| [tui-agent-view.md](proposals/tui-agent-view.md) | 400 | TUI Agent 视图与团队管理：Agent 主轴 + Today/Commitments 三 Tab 主区（#417 accepted，M7.3） |
| [tui-conversational-console.md](proposals/tui-conversational-console.md) | — | 对话式 TUI：本地 channel、控制命令与审批交互（M6.5） |
| [tui-runtime-metrics.md](proposals/tui-runtime-metrics.md) | 329 | TUI 实时运行指标：上下文、TTFT、tokens/s 与缓存命中率（#449 accepted，M7.5） |
| [fork-join-semantics.md](proposals/fork-join-semantics.md) | 391 | fork/join 影分身语义 |
| [parallel-implementers.md](proposals/parallel-implementers.md) | 385 | 多任务并行开发：每卡独立租约与集中合并收口（#190 定稿候选，未定稿） |
| [commitments-calendar-integration.md](proposals/commitments-calendar-integration.md) | 338 | 承诺与日历整合：Calendar 作为持久意图与时间上下文层（M5–M7 输入） |
| [commitments-calendar-semantics.md](proposals/commitments-calendar-semantics.md) | 314 | 承诺与提醒实现契约：九态生命周期、十对象字段表与四不变式（M5.0-WP1，#63） |
| [time-semantics-storage.md](proposals/time-semantics-storage.md) | 311 | 时间语义与存储迁移契约：四类时间、DST 缺口/歧义确定期望、DDL 草案与有序迁移（M5.0-WP2，#64） |
| [m8-channel-expansion-slack-telegram.md](proposals/m8-channel-expansion-slack-telegram.md) | 237 | M8 渠道扩展（Slack + Telegram）——对标 Hermes/OpenClaw |
| [session-input-scheduling.md](proposals/session-input-scheduling.md) | 216 | 会话输入调度（队列/debounce/正交 steer） |
| [fork-join-shadow-clone-architecture.md](proposals/fork-join-shadow-clone-architecture.md) | 185 | 影分身架构 |
| [fork-join-shadow-clone-positioning.md](proposals/fork-join-shadow-clone-positioning.md) | 161 | 影分身定位 |
| [parallel-implementers-recovery.md](proposals/parallel-implementers-recovery.md) | 141 | 多任务并行开发续篇：恢复、迁移与验证（未定稿） |
| [agent-category-tags.md](proposals/agent-category-tags.md) | 109 | Agent 分类与标签：元数据模型与管理面查询 |
| [busy-interrupt-redirect.md](proposals/busy-interrupt-redirect.md) | 84 | 忙时插话与转向 |

## 调研 `research/`（8 篇）

| 文件 | 行数 | 主题 |
|---|---|---|
| [channels-wecom-lark-email.md](research/channels-wecom-lark-email.md) | 277 | 企业微信 / 飞书 / email 渠道调研 |
| [weixin-qqbot-telegram-channel-research.md](research/weixin-qqbot-telegram-channel-research.md) | — | 微信/QQ/Telegram：扫码协议、Managed Bots、SDK 许可、运行时与 Sebas 集成约束 |
| [autobot-architecture.md](research/autobot-architecture.md) | 269 | autobot 架构与可复用件（A1–A10） |
| [crystal-hot-reload.md](research/crystal-hot-reload.md) | 237 | Crystal 热重载机制 |
| [openclaw.md](research/openclaw.md) | 225 | OpenClaw 旁证 |
| [hermes-agent.md](research/hermes-agent.md) | 218 | Hermes Agent 旁证 |
| [pi-durable.md](research/pi-durable.md) | 145 | Pi 持久化/恢复旁证 |
| [prior-art-notes.md](research/prior-art-notes.md) | 108 | 旁证汇总 |

## 核验与记录 `review/`（15 篇）

| 文件 | 行数 | 主题 |
|---|---|---|
| [verification.md](review/verification.md) | 382 | 三轮设计核验记录 |
| [m8-gate.md](review/m8-gate.md) | 323 | M8 门禁证据主文件（M8.0–M8.6；M8.7/M8.8 拆分文件见下两行） |
| [m8-gate-m87.md](review/m8-gate-m87.md) | 91 | M8.7 扫码 onboarding 验收（#820–#825） |
| [m8-gate-m88.md](review/m8-gate-m88.md) | 83 | M8.8 账号写命令族验收（#845–#850） |
| [m9-gate.md](review/m9-gate.md) | 188 | M9 门禁证据（M9.1–M9.7，随 v0.6.0 交付；F1–F8 已知缺口） |
| [m11-wp5-sebas-web-consumption.md](review/m11-wp5-sebas-web-consumption.md) | — | M11-WP5 sebas-web 消费只读核对：SessionEntry / TranscriptEntry 尚未消费 source / last_message / sender，增量字段兼容，分组视图待该仓跟进（#931） |
| [plugin-evolution.md](review/plugin-evolution.md) | 193 | 插件层演进评估 |
| [development-plan-verification.md](review/development-plan-verification.md) | 140 | 开发计划核验 |
| [acceptance.md](review/acceptance.md) | 128 | 首轮验收报告 |
| [m3-plugin-feasibility.md](review/m3-plugin-feasibility.md) | 89 | mruby 插件层可行性 |
| [m1-gate.md](review/m1-gate.md) | 81 | M1 门禁证据 |
| [acceptance-round2.md](review/acceptance-round2.md) | 76 | 第二轮验收 |
| [m2-gate.md](review/m2-gate.md) | 72 | M2 门禁证据 |
| [m3-gate.md](review/m3-gate.md) | 70 | M3 门禁证据 |
| [smoke-ex-w1-03.md](review/smoke-ex-w1-03.md) | 61 | 首迭代冒烟记录 |
| [m0-gate.md](review/m0-gate.md) | 58 | M0 门禁证据 |

`review/` 下的报告是**存档证据**，其中出现的行号是当时那一版文件的行号，检索时按「行版」口径读，不再回改。

## 开发流程 `process/`（15 篇）

| 文件 | 主题 |
|---|---|
| [process/README.md](process/README.md) | 流程索引与核心原则 |
| [process/oneline.md](process/oneline.md) | 一句话开工速查表：每个角色与 Coordinator 执行模式各一行，直接粘进 Harness |
| [process/quickstart.md](process/quickstart.md) | 克隆后用 `tools/sebas-process` 起各角色 Agent |
| [process/coordinator-dispatch.md](process/coordinator-dispatch.md) | Coordinator 派发模式：持久 Worker 连续派卡与容量（一卡一 PR） |
| [process/work-package-bundling.md](process/work-package-bundling.md) | 工作包打包（B 模式）：强耦合小卡合成一张任务包卡（子项清单、单 PR） |
| [process/worktree-build-cache.md](process/worktree-build-cache.md) | 多 worktree 共用依赖与 Crystal 编译缓存的用法与规范 |
| [process/implementer-loop.md](process/implementer-loop.md) | 单卡选卡、续跑与收口契约 |
| [process/development-workflow.md](process/development-workflow.md) | 开发工作流总纲：分支模型、里程碑、issue、验收、发版 |
| [process/maintainer.md](process/maintainer.md) | Maintainer（人）：决策与裁决 |
| [process/implementer.md](process/implementer.md) | Implementer（AI）：实现与交付 |
| [process/verifier.md](process/verifier.md) | Verifier（AI）：独立核验与终验（#124 起 Reviewer 并入） |
| [process/triager.md](process/triager.md) | Triager（AI）：issue 研判 |
| [process/scribe.md](process/scribe.md) | Scribe（AI）：文档与记忆 |
| [process/lessons.md](process/lessons.md) | Lesson 落点清单与状态索引（#370） |
| 仓库根 [`LESSONS.md`](../../LESSONS.md) | Lesson 只读索引（状态从标签派生，check_lessons.rb 重建） |
| [process/release-manager.md](process/release-manager.md) | Release Manager（AI）：发版执行 |

## 其他

- [naming.md](naming.md)：平台命名（Seneschal）与 14 个候选撞名核实。
- [fork-join-shadow-clone-analysis.md](fork-join-shadow-clone-analysis.md)：fork/join 影分身分析与问题清单。

## 维护约定

- **引用一律用 `§锚` 或具体文件路径**，不用行号；`tools/check_docs.rb` 会在 CI 拦截行号锚与死链。
- 新增设计内容写进 `spec/` 对应章并在 `spec/README.md` 登记；新增计划内容写进 `plan/` 对应节并在 [plan/README.md](plan/README.md) 登记。
- 单文件体量按三项并列判定：物理行 ≤ 400、等效屏幕行 ≤ 400、单行显示宽度 ≤ 400 列；超过时 `check_docs.rb` 告警。长行应拆子列表、表格或小节，不要用硬折行——Markdown 软换行会渲染成空格。口径见 [process/scribe.md §体量口径](process/scribe.md)。
