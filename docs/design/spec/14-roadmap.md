# design.md §14 分期路线图

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§13](13-module-layout.md) ｜ 下一节：[§15](15-risks.md)

## 14. 分期路线图

| 期 | 内容 | 验收要点 |
|---|---|---|
| **M0 · MVP** | 单账号闭环：1 个 email 账号 + 1 个 agent；效应三明治持久层；基础工具（发消息/读邮件）；NDJSON TUI 最小面 | 收发消息全链路；**强制杀进程（POSIX kill -9 / Windows taskkill /F）后重启续跑**（对照 Pi 恢复演练建立自动化用例）；发信幂等键生效（重复投递不重发） |
| **M1 · 多账号完备 + 配置热更新** | 账号数组+binding 路由；TokenProvider；限流桶；keyring 凭据；会话键账号维度；**热更新四正交件**（file_watcher 双通道触发 / 先验后换 / Atomic 换引用 / 组件重应用矩阵，§11）。**渠道范围（2026-11-26 收窄）**：本期交 email 实装 + 企微/飞书协议层与 spec（`crypto.cr` / `app_callback.cr` / `ws_longconn.cr`），生产装配与真机验收迁 M8.1-WP2–WP4 | **同渠道 N 账号并存互不串扰**（多 email 账号并存路由不撞会话；企微/飞书的等价验收由 M8 承接）；协议层 spec 全绿（含 `receiveid` 跨企业拒绝）；token 提前刷新与失效重取；限流桶触发退避；**运行中改配置（加/删账号、改路由、换 provider key）不重启进程生效**；配置写坏（YAML 语法错/binding 引用悬空）保旧运行并报警；改监听端口得到「需重启」明确提示 |
| **M2 · 编排完备** | 触发→条件→动作 DSL；cron/事件/webhook 统一；审批节点（超时 deny/无人值守 deny/hardline）；lease+回收+预算；append-only 账本 | workflow run 崩溃重放幂等；审批超时 deny 实测；预算熔断；runs 回放与审计 |
| **M3 · 协作 + 插件脚本层** | 多 agent 定义与路由；message_agent + max_hops 防环；subagent 信号量；**裁剪 mruby 子进程插件层**（能力白名单+watchdog、manifest/JSON-like 协议、`.sebas-plugin` 包与生命周期，§12） | max_hops=4 拦截互发死循环；并发上限生效；subagent 崩溃后找回同一子任务；死循环可终止不卡宿主；崩溃只影响该次调用；开发脚本热重载生效；安装默认禁用、升级保配置/数据可回滚、被引用卸载拒绝、purge 需确认；22 个首版 hook 精确派发（gateway.start/stop 分别验证）、同步 gate deny、观察失败跳过 |
| **M4 · Fork/Join 影分身** | **fork/join 原语与汇聚**（fork 快照派生 N 分身 + expectations 表 + Join 三层回写 + 能力衰减默认只读，§8.4）；M4.0 定稿与吸收（纯文档）→ M4.1 最小闭环（只读分身 e2e）→ M4.2 写路径与审批接线 → M4.3 对话流自然 fork（前置 ReAct 工具循环）→ M4.4 模板库与会话生命周期治理（v0.2.0 发版闸） | fork e2e：分身并行跑通、回写不丢、键不漂移；L3 审批拦截 fail-open 为零（hardline 之外须 Center 语义拦截）；join 三层回写：冲突不自动 merge 进父裁决清单、partial 标注可见；能力衰减：默认只读分身无写路径、越界声明剔除可观测；父崩溃恢复续判、回写幂等；回收 GC 有人工确认（M4.4） |
| **M5 · 承诺与提醒闭环 + Lesson 流程（v0.3.0）** | M5.0 语义与契约（语义文档、时间语义+DDL+迁移契约、`~/.sebas` 路径）→ M5.1 持久唤醒底座（schema 版本化迁移器、commitments/checkpoints/reminders/deliveries 四表仓储、WakeSchedule/Occurrence 持久调度、Run 恢复）→ M5.2 评估与投递（Checkpoint 评估器静默策略、admission 接线、Delivery 状态机、Today 视图）→ M5.3 捕获/管理面/cron 归位 → M5.4 门禁与 v0.3.0 发版 → M5.5 Lesson 经验档案与规则固化（标签/模板、落点与索引、判例、端到端演练）；契约见 [time-semantics-storage.md](../proposals/time-semantics-storage.md)；期条目与周块详表见 [plan/schedule/m5-m7.md](../plan/schedule/m5-m7.md) 与 [plan/wbs/m5-commitments.md](../plan/wbs/m5-commitments.md) | M5.0 期门禁（文档部分）= 文档评审通过，**不因 spec 未绿判本期 No-Go**（代码质量门禁 format/lint 照常在 CI 执行；调度四条对期门禁的取舍待计划负责人裁决，见 [time-semantics-storage.md §8.2](../proposals/time-semantics-storage.md)）；M5.1 开工闸 = `spec/platform/time_semantics_spec.cr` 全绿且 M5.0-WP2 完工；DST 三边界用例（缺口拒绝返回 needs_user_choice、歧义取 UTC 较早者并标注、全天跨时区不漂移）；不变式 1 由 DB 触发器强制（scheduled/sent/seen 且无替代者至多一条）；停机 3 天 pending 不丢且补跑可指认；两进程并发 claim 同一 Occurrence 仅一胜；`outcome_unknown` 不自动重放副作用；路径契约三平台测试隔离真实主目录；Lesson 不入选卡且规则落现有落点 |
| **M6 · 日历镜像、对话式 TUI 与运行基线（v0.4.0）** | 子期 M6.0–M6.9 依次落地，M6.4-WP1 发版（tag 排 M6-W18）；范围见下方「M6 展开」 | 只读镜像、增量同步、评估触发、TUI 全链路、性能实测、分身归档、测试分层基线、e2e 执行面；逐条见「M6 展开」 |
| **M7 · 受控投影、TUI Agent、Skill 沉淀、运行指标与网页工具（v0.5.0）** | M7.0 投影契约 → M7.1 写路径/撤销/审计 → M7.2 门禁与发版；并行纳入 M7.3 TUI Agent 三 Tab（#417）、M7.4 Skill 沉淀闭环（#441）、M7.5 TUI 实时运行指标（#449）与 M7.6 本地优先网页搜索与正文抓取（#458）、M7.8 TUI 渲染底座重构（#579）；期条目详表见 plan/ | 投影仅写独立 Sebas 日历/清单；撤销覆盖整批且可审计；无权限或结果不确定 fail-closed；三 Tab 与 New Agent 向导验收；skill 全链与审批/恢复验收；指标按 attempt 归属且缺失值不显示 0；网页工具默认关闭、SSRF/重定向拒绝与精确 allowlist 例外验收 |
| **M8 · 渠道补齐与 MCP 协议支持（v0.6.0）** | 既有渠道补到生产可跑 + email 健壮性：企微自建回调接线、企微 AIBot 长连接（§5.5）、飞书 WS 长连接（§5.6）、Slack Socket Mode；**email IMAP IDLE 健壮性**（IDLE deadline + 收尾期限 + 假活判定 + 兜底轮询 + 指数退避，M8.1-WP6）与 **email 配置域**（`smtp.host` + `receive: gmail-api` fail-closed，M8.1-WP7）；四渠道纳入管理面与热更新；**M8.3 MCP Client/Server 双向接入**（stdio + Streamable HTTP、tools/resources/prompts、OAuth 2.1）；**M8.4 本地命令执行**（argv + shell 双模、`allowed_commands` 与 token 级 hardline 双闸、L3 审批、进程树治理，默认关闭）；**M8.6 对话层斜杠命令集**（`CommandRegistry` 服务端唯一入口、未知命令显式回执、`elevated_allow_from` fail-closed 审批、`/new` 封段）；**M8.7 渠道扫码建 Bot**（飞书设备授权 + 企微智能机器人扫码，onboarding 内核、`bot_id` 字段与 `corpid` 读回退、setup 与 `accounts create --qr` 双入口；实现已随 #820–#823 交付，期验收证据见 [m8-gate-m87.md](../review/m8-gate-m87.md)）；**M8.8 账号写命令族**（accounts.* 七命令、`credential_refs` vault、source-only 轮换与 Q1 双键修复；实现已随 #846–#849 交付，验收证据见 [m8-gate-m88.md](../review/m8-gate-m88.md)） | 同渠道 N 账号互不串扰（WeCom / Lark / Slack 各两账号）；长连接跑通且不新增公网 IP 依赖；出站真实可发；运行中增删改账号不重启生效；**email IDLE 全程（含 DONE 收尾）≤29 分钟、收尾期限到点断连、兜底轮询 ≤5 分钟、退避 5s→60s 封顶；`receive: gmail-api` 不再静默降级**；MCP 双向互通、权限/审批/进程树/热更新/三平台验收通过；命令执行默认关闭、白名单与 hardline 双闸、超时杀树与 64 KiB 截断验证通过；对话层命令四类 e2e（TUI `/stop` 时序、email 引用不误触发、未授权审批拒绝、未知命令回执）通过；M8.7 两平台各一次真实扫码跑通、五条失败路径无残留、默认访问仅扫码者本人（未跑通不得宣称扫码接入可用）；M8.8 七命令双传输同形、同名跨渠道双键隔离、失败回滚、凭据不回显且 status 无副作用；标准四条 + docs-check 全绿。**降级例外**：AIBot 或飞书 WS 若经 Maintainer 书面裁决降级为回调/webhook 形态，**不阻塞 v0.6.0 发版**，但须在 gate 文档记「长连接未实现」并在 release notes 注明该渠道形态（详见 [m8-channels.md](../plan/wbs/m8-channels.md) 期级验收的降级例外节） |
| **M9 · 本机 Web Agent 管理台与展示元数据（随 v0.6.0 交付）** | 本机单用户 Web Agent 管理台（#650）含 Agent 展示元数据 avatar（#659）：共享命令服务与 `/api/v1/` 接线 → 同源静态资产与安全骨架 → avatar → 只读视图 → 对话提交与状态找回 → 写操作与审批决策 → 三平台打包与浏览器端到端（M9.1 七包，设计卡 M9.0-WP1 #675）；**M9.2 编排写命令**（`workflows.list/create/update/delete/enable` 与 `runs.cancel/replay`、`runs.list` 状态过滤，#693）；**M9.3 能力面管理视图**（只读切片：`Tools::Face.build` 单点装配、`tools.list` 报 turn 期真值与四类排除原因、管理面 `skills.list/view`，#697）；**M9.4 Provider 管理面**（`providers.*` 六命令，rotate-key 只写 vault，#695）；**M9.5 Models 管理面**（`models.list/refresh` 与 agents 写路径软警告，#696）；**M9.6 工作流执行 Agent**（`workflows/*.yaml` 可选 `agent`，cron / webhook / event / account 四触发路径按它派生执行上下文，#689）；**M9.7 插件管理面**（九个 `plugins.*` 命令、capability 服务端差集确认闸门、uninstall 引用与 purge，#694）。合计 34 包，子期 WBS 见 [m9-web-console.md](../plan/wbs/m9-web-console.md) 等。**发版**：七个子期成果已随 v0.6.0 发布，不另发 v0.7.0（2026-12-19 裁决） | 三平台 release 产物可启动并渲染面板，浏览器端到端五探针在无网络环境跑通，产物体积与启动开销有实测数字；Web 与 IPC/HTTP 共用业务语义，不绕过 gateway 直连 SQLite，不复制 admission、审批或配置写路径；workflow 以 `data_dir/workflows/*.yaml` 为唯一事实源，写命令产出与手写 YAML 同形，删除/禁用/改型运行期热生效；`tools.list` 生效面不扩权（`tools.allow.update` 不在本期）；`models.list` 失败显式返回 `unsupported` / `unauthorized` / `unreachable`；不写 `agent` 时行为与此前完全一致，未知 agent 拒绝装载（fail-closed），归属会话由单点派生、hook 键五段、工具面按 `tools.allow` 裁剪不扩权；首装 `enable` 不无条件登记全量 capability，disable 只回执引用不阻断，fail-closed 只在 uninstall；标准四条 + docs-check 全绿。**已知缺口**：M9.2 写命令落地后八处回执与装载不一致（F1–F8）归 M10.4 修复，不回溯改判 M9 |
| **M10 · 无人值守任务自动恢复（v0.8.0）** | 七包：结构化工具错误 → 恢复裁决/持久状态/只读投影 → 安全动作自动恢复 → 等待用户与通知处置 → 幂等写与结果对账 → 受控重计划与跨层期限 → 故障注入和 M-gate；复用 tasks.parent_id、occurrences、memo、lease、replay scope 与 Delivery，详见 [m10-unattended-recovery.md](../plan/wbs/m10-unattended-recovery.md)；**M10.1 Admin 命令自动注册**（五包：编译期 handler 文件发现、统一 registry 与 HTTP 路由单源、旧权威清理，#1019/#1010，详见 [m10-admin-command-registry.md](../plan/wbs/m10-admin-command-registry.md)）；**M10.2 微信、QQ 与 Telegram 渠道接入**（QQ 扫码绑定已有机器人随 #1125 追加交付）（子期九包：onboarding verify 与运行时共享前置 → 微信配置与 iLink 扫码 → 微信长轮询运行时 → QQ WebSocket 运行时 → Telegram 凭据模型与 Managed Bots → 入口与文档 → 独立验收，详见 [m10-channel-onboarding.md](../plan/wbs/m10-channel-onboarding.md)）；**M10.3 钉钉渠道**（六包：扫码 Provider 与配置模型 → Stream 长连接运行时 → `sessionWebhook` 出站 → owner 配对码 → 入口与文档 → 独立验收，详见 [m10-dingtalk.md](../plan/wbs/m10-dingtalk.md)）；**M10.4 workflow 写命令闭环**（六包：单文件判定同源 → 写前查重与写后对账 → 删除前置与按 id 定位 → `workflows.list` 四段语义 → 契约回写 → 独立验收，详见 [m10-workflow-write-consistency.md](../plan/wbs/m10-workflow-write-consistency.md)）；**M10.5 Agent 模板与角色卡同层语义**（五包：免模板建档收口 → 模板库根与治理字段 → 覆盖集与审计载荷 → 术语与文档统一 → 独立验收，详见 [m10-agent-template-semantics.md](../plan/wbs/m10-agent-template-semantics.md)）；**M10.6 控制台 /fork 斜杠指令**（四包：受理骨架 → 准入、会话态闸与异步派发 → 契约与文档回写 → 独立验收，详见 [m10-console-fork-command.md](../plan/wbs/m10-console-fork-command.md)）。**主线七包 #829–#835 已于 2026-12-20 全部合并（末包 #835 故障矩阵/m10-gate）**，M10.1–M10.6 自动化验收已收口，真机验收与冻结口径见 m10-gate.md；**发版**：v0.8.0 按「M10 全部 issue completed」冻结口径待 Maintainer 人工执行，未实测项见 `m10-gate.md` 未验证节 | 安全 transient 可跨重启自动恢复；原 Run/memo/账本和幂等键稳定；并发恢复不双执行；未知效应不盲重放、不跳过未生效动作；预算耗尽进入 needs_attention；审批默认 deny 不变；Proposal 九项主线、标准四条、两平台 CI（macOS 自托管腿 #1095 暂停期间）与 docs-check、verify 全过，证据归 `m10-gate.md`；M10.2 真机口径（2026-12-23 Maintainer 修订）：微信扫码绑定与文本往返、QQ 扫码绑定与收发、Telegram 手工 bot_token 收发均已真机验收；Telegram Managed Bots 扫码创建未验、裁决顺延不作本期阻断（不得宣称可用）；多账号不串号、无 Binding 不落 front desk、三类落库窗口故障注入可恢复，`UNLICENSED` npm connector 不进发布物；M10.3 钉钉：Maintainer 2026-12-23 裁决真机扫码未通过、本版冻结未并入（满足三条件、文档标注不可用，不作 v0.8.0 阻断，不得宣称可用），自动化门禁（配对前不放行、落库后 ACK 等 spec）仍须全绿；M10.4 另须 F1–F8 验收口径逐项有证据，任一「回执 2xx 但目标未处于声称状态」不得复现；M10.5 另须 E1–E7 验收口径逐项有证据（E8 deprecated 双态 2026-12-23 Maintainer 裁决顺延移出本期）——`templates.list` 不列实例、克隆产物无 `template.yml`、快照不漂移、同名拒绝、`api_key` 拒收；M10.6 另须白名单外身份派发不了 fork、`/fork` 不产生 pending 审批、受理不同步等待 fork 终态、join.report 只落当前会话，E1–E10 逐项有证据 |
| **M11 · 全渠道外部对话会话模型与 Agent 会话视图、AMF 与批量导入、Agent 记忆分层、workflow 运行回执通道、transcript 全文检索、接近上下文上限的动态压缩与无人值守 run 终态封口（v0.9.0）** | 四十一包——#923 七包：统一 ConversationTarget 与全渠道入站规范化（Lark 群聊按 `chat_id` 建会话）→ 群绑定独占与出站回复 → 管理面来源投影（`sessions.list` `source` / `last_message`、`sessions.read` `sender`）→ 名称元数据缓存 → 零构建面板分组只读视图 → 契约与文档回写 → 独立验收；详见 [m11-external-conversations.md](../plan/wbs/m11-external-conversations.md)；契约 [external-conversation-session-model.md](../proposals/external-conversation-session-model.md)；**M11.2 AMF 与批量导入**六包（#161）：AMF 规范与解析器 → `agents.d/` 装载、覆盖与热更新 → 原子导入通路 → 模板格式折回 AMF → 契约与文档回写 → 独立验收，详见 [m11-agent-manifest-import.md](../plan/wbs/m11-agent-manifest-import.md)，契约 [agent-manifest-format.md](../proposals/agent-manifest-format.md)；**M11.3 Agent 记忆分层**七包（#949）；**M11.4 workflow 运行回执通道**五包（#948）：`report` 块解析与装载期校验 → Engine 终态回执 → 恢复收口回执 → 契约与文档回写 → 独立验收，详见 [m11-workflow-report-channel.md](../plan/wbs/m11-workflow-report-channel.md)，契约 [workflow-report-channel.md](../proposals/workflow-report-channel.md)；**M11.5 transcript 全文检索**六包（#950）：检索原语 → 索引器 → 模型侧 `session.search` → 管理面 `sessions.search` → 契约与文档回写 → 独立验收，详见 [m11-transcript-full-text-search.md](../plan/wbs/m11-transcript-full-text-search.md)，契约 [transcript-full-text-search.md](../proposals/transcript-full-text-search.md)；**M11.6 compaction 触发补全**五包（#951）：配置链与估算口径 → turn 边界触发与封口 → usage 校准 → 契约与文档回写 → 独立验收，详见 [m11-compaction-token-trigger.md](../plan/wbs/m11-compaction-token-trigger.md)，契约 [compaction-token-trigger.md](../proposals/compaction-token-trigger.md)；**M11.7 run 终态封口**三卡（#985）：WP1 关闭开关与适用判定 → WP2 任务包（run 起始登记与终态封口）→ WP4 任务包（契约与文档回写、独立验收），详见 [m11-compaction-run-terminal-seal.md](../plan/wbs/m11-compaction-run-terminal-seal.md)，契约 [compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md) | 同一外部对话的多个发送者共用一个 Session、不同对话相互隔离；群聊回复发回来源对话；同一 Agent 不得同时服务群与私聊（装载期 fail-loud）；来源字段缺失显式 `null` / `unknown`；外部渠道会话在 Web 只读；E1–E17 逐项有证据，真机未跑通不得宣称 Lark 群聊可用或平台名称可取；M11.2 另须导入批次原子（任一失败零落盘）、`api_key` 不进配置与账本、主配置覆盖 `agents.d/` 不静默遮蔽、`agents.update` 写回真相文件，E1–E15 逐项有证据；M11.4 另须有活动恢复记录时不发回执、同一事件同一状态不双发、投递失败不改 run 终态，E1–E13 逐项有证据；M11.5 另须模型侧只命中当前会话、`memory.search` 命中不到会话行、回填不阻塞启动与 turn 写入，E1–E16 逐项有证据；M11.6 另须触发消息不被封进摘要、封口失败不阻塞 turn、usage 出口未装配时请求路径不变，E1–E15 逐项有证据；M11.7 另须对话会话不被封口、封口失败不改变 run 终态与回执、无写入的 run 不留空段、关闭开关后不登记不封口，E1–E18 逐项有证据；标准四条、三平台 CI、docs-check 与 verify 全过，证据归 `m11-gate.md`；**M11.8 身份与环境注入**两卡（#1134）：IdentityFacts 与 IdentityPrompt 纯函数、`identity.inject` 独立开关、turn system prompt 前置身份块、fork 快照共用与中英探针矩阵人工记录，E1–E10 逐项有证据，WP3 未过不得打 v0.9.0 tag |

| **M12 · MCP 能力面接入收尾 + M12.2 webhook 公网暴露安全加固 + M12.3 email 入站正文规范化 + M12.4 Agent 同僚发现与目标校验 + M12.5 Sebas CLI 双模命令行工具 + M12.6 Agent 广播与系统状态通知（v0.10.0）** | 主期三包：#1016 `mcp.servers` 配置与失败原子性 → #1017 双 transport、Client Manager、Agent/workflow default-deny、目录桥接与 generation → #1018 IPC/CLI/sebas-web 只读管理面、文档与独立验收；契约 [mcp-client-wiring.md](../proposals/mcp-client-wiring.md)，WBS [m12-mcp-client-wiring.md](../plan/wbs/m12-mcp-client-wiring.md)；**M12.2** 五包（#1003）：per-hook 凭据与 `trigger.security` → HMAC 验签与时间窗 → per-hook 限流、告警与 `metrics.hooks` → 文档回写 → 独立验收；契约 [webhook-ingress-security.md](../proposals/webhook-ingress-security.md)，WBS [m12-webhook-ingress-security.md](../plan/wbs/m12-webhook-ingress-security.md)；**M12.3** 五包（#1011）：MIME 解码与正文渲染 → 原件 opt-in 留存与 `message.raw` → 体积预检/清理/丢弃可观测 → 文档回写 → 独立验收；契约 [email-inbound-normalization.md](../proposals/email-inbound-normalization.md)，WBS [m12-email-inbound-normalization.md](../plan/wbs/m12-email-inbound-normalization.md)；**M12.4** 五包（#1034）：目标校验单源 → 只读 `agents.list` 名册 → system prompt 紧凑名册 → 文档回写 → 独立验收；契约 [agent-roster-discovery.md](../proposals/agent-roster-discovery.md)，WBS [m12-agent-roster-discovery.md](../plan/wbs/m12-agent-roster-discovery.md)；**M12.5** 六实现包（#419）：CLI 核心/发现/输出/退出码 → P0 命令树与有界事件 → P1 已定缺口（agents.get/agents.create CLI/accounts 双模/错误码）→ P1 messages.send（待 WP0 admission 裁决）→ SKILL.md/doctor 与回写 → 独立验收；契约 [sebas-cli-agent-facing.md](../proposals/sebas-cli-agent-facing.md)，WBS [m12-sebas-cli.md](../plan/wbs/m12-sebas-cli.md)；**M12.6** 六包（#1035）：广播核心与持久化 → notice 会话与内部投递 → 管理面命令与配置 → 账号健康事件源与合并限流 → 文档回写 → 独立验收；契约 [agent-broadcast-notices.md](../proposals/agent-broadcast-notices.md)，WBS [m12-agent-broadcast-notices.md](../plan/wbs/m12-agent-broadcast-notices.md) | stdio 与 Streamable HTTP 生产实连；MCP 不被 allow `"*"` 隐式放行，未授权 workflow 零远端请求；撞名逐条隔离；热更新与删除有界 drain；秘密不回显；现有 `mcp.tools.*` 不变；E1–E16、标准四条、三平台 CI、docs-check 与 verify 通过，证据归 `m12-gate.md`；WP3 未过不得发 v0.10.0；M12.2 另须无 security 的 hook 行为不变、hmac 验签 fail-closed、时间窗与 Idempotency-Key 强制、rotate 即失效、per-hook 限流不串扰，E1–E16 逐项有证据，WP5 未过不得发 v0.10.0；M12.3 另须 email 入站正文为合法 UTF-8 可读文本、原件默认不落盘且 `message.raw` 仅当前会话与不进前台档、超限/非 UTF-8 不静默丢失、丢弃记录且下一轮提示一次，E1–E16 逐项有证据，WP5 未过不得发 v0.10.0；M12.4 另须重启后配置内 agent 直投成功、配置外/已删 agent fail-closed、名册字段闭集且受 tools.allow 裁剪、front desk 不见名册、system prompt 有界，E1–E12 逐项有证据，WP5 未过不得发 v0.10.0；M12.5 另须仅走 IPC、双模输出与 0–6 退出码、P0 映射完整、写/审批不假成功、事件有界、P1 幂等与回滚、SKILL.md 不超卖，E1–E12 逐项有证据，WP6 未过不得发 v0.10.0；M12.6 另须 notice 会话与主会话/collaboration 隔离、广播幂等与部分失败如实、账号健康合并限流、无 agent 触发工具，E1–E16 逐项有证据，WP6 未过不得发 v0.10.0；**M12.7 上下文管理可插拔**五包（#159）：ContextBuilder / SessionCompactor 显式扩展点、context 配置与 manifest provides 互斥、内置实现与宿主 token 预算、每轮重算与请求变换边界、规范化上下文审计/重放、插件派发与示例策略，E1–E15 逐项有证据，WP5 未过不得发 v0.10.0；**M12.8 compaction 可观测性**三包（#1081）：Store 成功分支统一封口 info（source/event_id，/new 合并）、LLMCompactor 成功日志、IdleSealer scan debug、sessions.list 的 sealed_segment_count/last_sealed_at，E1–E9 逐项有证据，WP3 未过不得发 v0.10.0；**M12.9 Agent 配置自省**三包（#1131）：脱敏自身生效配置只读视图 config.view_self（四分区字段闭集与来源层、复用 ProvidersView/ToolsView 口径、tools.allow 与前台只读裁剪、读调用审计；写入另案），E1–E9 逐项有证据，WP3 未过不得发 v0.10.0；**M12.10 web 会话历史段视图**三包（#1080）：sessions.segments + sessions.read segment_seq、68 条 manifest 基线、SessionArchive v2 信封与 v1 兼容回放、sebas-web 跨仓回链，E1–E9 逐项有证据，WP3 未过不得发 v0.10.0 |
| **M13 · 主程序自动更新与受控重启（v0.11.0）** | 五包：#1141 受管安装与更新协议模型（布局、current/pending、清单验签）→ #1142 更新获取与暂存（验签下载、安全解包、version 冒烟）→ #1143 监督器与受控重启（退出码 75、排空、ready 提交与有界回滚）→ #1144 管理入口与自动策略（update 命令、只读投影、空闲/窗口闸）→ #1145 Release 签名清单与跨平台验收；契约 [self-update.md](../proposals/self-update.md)，WBS [m13-self-update.md](../plan/wbs/m13-self-update.md)；**M13.1 上下文检查器**三包（#1254，期子卡 #1269，WP #1270–#1272，order `[13, 1, n]`）：纯组装抽取与 preview 投影（含 `roster`/`inbound_drops`）→ `sessions.context` 鉴权命令与 manifest 基线 → `observed` 内存快照、插件链只读 trace 与独立验收；契约 [context-inspector.md](../proposals/context-inspector.md)，WBS [m13-context-inspector.md](../plan/wbs/m13-context-inspector.md)；**M13.2 workflow agent.turn 回合原语**五包（#1246，期子卡 #1273，WP #1274–#1278，order `[13, 2, n]`）：DSL 校验与回合会话派生 → Engine runner/锁桥接与临界区 → Gateway 串行回合执行器（与 report `${run.reply}` 扩展并行）→ 独立验收与契约回写；契约 [workflow-agent-turn.md](../proposals/workflow-agent-turn.md)，WBS [m13-workflow-agent-turn.md](../plan/wbs/m13-workflow-agent-turn.md) | 仅用户级受管安装可更新；清单验签先于解析下载；仅受监督 gateway 排空退出 75；ready 前不接收入站；仅 `rollback_ok_to` 明确兼容才自动回退，否则停下告警；E1–E16、标准四条、两平台 CI、docs-check 与 verify 通过，证据归 `m13-gate.md`；WP5 未过不得发 v0.11.0；M13.1 另须 preview 零副作用且与真实首轮逐字节一致、来源闭集完整、`sessions.context` 强制鉴权且日志无正文、`observed` 仅内存不落盘、trace 不改 `gate` 语义，E1–E10 逐项有证据，WP3（#1272）未过不得打 v0.11.0 tag；M13.2 另须纯工具 workflow 零变化、缺省 effectful 不盲重放、同会话串行且封口不串段、Pool 满载不死锁、工具面按 allow 衰减且未知 agent 不回退 main、report 幂等投递，E1–E16 逐项有证据，WP5（#1278）未过不得打 v0.11.0 tag；**M13.3 LLM 思考开关与强度配置**三包（#1244，期子卡 #1280，WP #1281–#1283，order `[13, 3, n]`）：ThinkingConfig 与 Loader 校验、请求级 ThinkingOptions 与 Provider 签名、逐候选 wire 映射与安全降级、Anthropic max_tokens 联动、主 turn / fork 接线与旁路隔离、管理面与独立验收；契约 [thinking-config.md](../proposals/thinking-config.md)，WBS [m13-thinking-config.md](../plan/wbs/m13-thinking-config.md)；M13.3 另须：缺省配置下请求体逐字节不变、旁路无 thinking 字段、跨厂商 fallback 不因 thinking 参数 400、Anthropic 预算联动、E1–E12 逐项有证据；WP3 未过不得发 v0.11.0；**M13.4 原生文件工具**四包（#1288，期子卡 #1290，WP #1291–#1294，order `[13, 4, n]`）：files 配置与共享路径策略、file.list / file.read / file.search、file.edit 与 E1–E16 验收；契约 [file-tools.md](../proposals/file-tools.md)，WBS [m13-file-tools.md](../plan/wbs/m13-file-tools.md)；**M13.5 SSE 订阅触发器**五包（#1314，期子卡 #1323，WP #1324–#1328，order `[13, 5, n]`）：`trigger.type: sse` 与 `TriggerSse` 校验、SseParser / SseSubscriber 长连接与 Last-Event-ID 续传去重、`trigger_cursors` 与 admission 接线、凭据 CLI 与对账重载、`agent.turn` `input` 键与 E1–E16 验收；契约 [sse-subscribe-trigger.md](../proposals/sse-subscribe-trigger.md)，WBS [m13-sse-subscribe-trigger.md](../plan/wbs/m13-sse-subscribe-trigger.md)；**M13.6 文件 tail 触发器**四包（#1313，期子卡 #1330，WP #1331–#1334，order `[13, 6, n]`）：`trigger.type: file` 与 `TriggerTail` 校验、`triggers.file_roots` 路径策略、TailFollower、`tail_loop` 与 admission 接线、端到端验收（`agent.turn` `input` 键复用 M13.5-WP4）；契约 [file-tail-trigger.md](../proposals/file-tail-trigger.md)，WBS [m13-file-tail-trigger.md](../plan/wbs/m13-file-tail-trigger.md) |

**M6 展开**（2026-12-02；表格行只留主干，范围与验收细节移此）：

- **M6.0 适配器契约**：能力矩阵模板、失败语义与隐私档模板。
- **M6.1 镜像与同步引擎**：ExternalLink 表 + 增量同步引擎；只读镜像不写外部对象。
- **M6.2 三 provider 适配器**：Google / Microsoft / CalDAV，各自独立、彼此无依赖。
- **M6.3 变化驱动重估**：外部变化触发**评估**而非直接通知/重排；隐私与失败语义。
- **M6.4 真机验证**：真实 provider 往返链路上复验时间边界（与 M5.0 本地语义 spec 分开）；发版动作拆出、排在 M6.9 之后。
- **M6.5 对话式 TUI**：TUI 作为新 channel 接入完整对话链路；验收 = `sebas tui` 会话列表→对话→审批→控制命令全链路通过。
- **M6.6 运行性能基线**（7 包）：先 admission/FakeProvider 突发与低频，后恢复、容量、fork-join；验收 = 结果结构可验证、后续三包有实测证据，不以未裁决的绝对延迟阈值卡发版。
- **M6.7 分身生命周期归档**（4 包）：分身创建时补写 `sessions` 行；Join 完成即归档（`settled` 含 `result=failed`、`expired`、`cancelled` 全覆盖）并回填存量；`sessions.list` 默认只返 active/dormant；已 GC 归档会话经 `archived_path` 按原序全量回放；TUI 三分区（Fork 区含 dormant 组）且归档只读。
- **M6.8 日历适配器测试分层**（3 包，#522）：L1–L4 分层基线落契约 §10 与 m6-gate 口径（WP1）；CalDAV 进程内假服务 + 真实 `LiveHttpTransport` 集成 spec（WP2，L3，默认随 `crystal spec` 全跑）；Google/Graph fixture 外置 + 请求形状基线（WP3，L2）。L2/L3 证据不得写为「已验证」，不改变 `experimental_unverified` 与真机门禁。
- **M6.9 e2e 执行面**（3 包，#523）：顶层 `e2e/` 目录、`bin/run` 入口与配置契约（凭据只存环境变量名，不读 `~/.sebas`）；静态隔离检查守护 `spec/` 零外部依赖，`--dry-run` 编译检查进 lint job（Q1=A）；首批 caldav/google/graph 用例与机读报告（`schema: 1` 手写不进 git，Q3=A）；不接入 CI 与 `make check`，#86 人工验收口径不变（Q4=A）。
- **发版前置**：M6.5-WP7 端到端手动验收 + M6.6-WP5–WP7 完成 + M6.7 验收 + M6.8 验收 + M6.9 验收；全部通过后才在 M6-W18 打 v0.4.0 tag。
- 逐包排期见 [plan/wbs/m6-calendar-mirror.md](../plan/wbs/m6-calendar-mirror.md)、[m6-runtime-benchmark.md](../plan/wbs/m6-runtime-benchmark.md)、[m6-fork-join-lifecycle.md](../plan/wbs/m6-fork-join-lifecycle.md)、[m6-calendar-test-layering.md](../plan/wbs/m6-calendar-test-layering.md)、[m6-e2e-harness.md](../plan/wbs/m6-e2e-harness.md)。

> **2026-11-26 调整**：M1 的企微/飞书真机集成（原挂 E.1 未闭环）与 M8 原 Telegram 两张卡互换归属——企微、飞书迁入 M8，Telegram 迁入 M3 追加包（M3-WP7/WP8）。~~M5–M7 的期条目仍只在 plan/ 承载，本表暂未展开~~（2026-11-27 随 M5.0-WP2 #64 展开为上表 M5–M7 三行，概括口径；逐包排期仍以 [plan/schedule/m5-m7.md](../plan/schedule/m5-m7.md) 与 `plan/wbs/` 为权威）。
>
> **2026-11-27 调整**：M6 追加「对话式 TUI」（M6.5-WP1–WP7，6–9 pd），TUI 作为新 channel 接入完整对话链路；验收与发版前置见上方「M6 展开」。提案 [tui-conversational-console.md](../proposals/tui-conversational-console.md)。

> **2026-11-30 调整**：M5 追加 M5.5 Lesson 经验档案（#366，4 包 4–6 pd），复用 retrospectives，规则只落既有落点；不建自动计数或完成门禁。
>
> **2026-11-30 调整**：M6 追加 M6.6 运行性能基线（#349，7 包 8–16 pd），首批持久 admission 与 FakeProvider 端到端，后续恢复、容量扫描和 fork/join 均纳入 v0.4.0 完成边界。契约见 [runtime-benchmark.md](../proposals/runtime-benchmark.md)，WBS 见 [m6-runtime-benchmark.md](../plan/wbs/m6-runtime-benchmark.md)。
>
> **2026-12-02 与 2026-12-03 调整**：M7 依次追加 M7.3 TUI Agent 视图（#417，6 包 4–6.5 pd）、M7.4 Skill 沉淀闭环（#441，5 包 8.5–13.5 pd）、M7.5 TUI 实时运行指标（#449，5 包 6–9.5 pd）与 M7.6 本地优先网页搜索与正文抓取（#458，5 包 6.5–11 pd）。M7 扩为 25 包 / 31–50.5 pd；v0.5.0 发版须等四个子期全部验收。运行指标契约见 [tui-runtime-metrics.md](../proposals/tui-runtime-metrics.md)，网页工具契约见 [web-search-fetch.md](../proposals/web-search-fetch.md)。
>
> **2026-12-07 调整**：M7 追加 M7.8 TUI 渲染底座重构（子期卡 #579，六包 #580–#585，合计 8.5–14 pd）。
>
> 内容：termisu 0.7.0（MIT、零传递依赖）替换自写终端层，加薄 backdrop 适配层与 widget 层，补输入层（括号粘贴 / SGR 鼠标 / 修饰键）、transcript markdown 渲染与三 Tab + 指标栏 + 进程分区承载骨架。
>
> 影响：三 Tab 同屏最小可用宽度 48 列；M7 扩为 31 包 / 39.5–64.5 pd，v0.5.0 发版须等 M7.8 六包一并验收。契约见 [tui-conversational-console.md](../proposals/tui-conversational-console.md)，证据见 [m7-gate.md](../review/m7-gate.md)。
>
> **2026-12-12 调整（M8.0-WP1 终审 #139）**：M8 渠道清单终审——产品面 5 类（email / WeCom / Feishu / Lark / Slack），`channel_type` 4 种（Feishu 归 `lark` 的 platform）；Slack 接入方案定稿于 [spec/05](05-multi-account.md) §5.7（Telegram 顺延 §5.8，仍属 M3 轨）。M5–M7 行欠账已于 2026-11-27 补齐，本期无新增欠账；M8 行范围与验收维持 2026-11-26 口径。
>
> **2026-12-02 调整**：M6 追加 M6.7 分身生命周期归档与只读界面（#403，4 包 2.5–5 pd，期子卡 #409）。Join 完成即归档，`sessions.list` 默认只返回 active/dormant，已 GC 归档会话经 `archived_path` 全量回放，TUI 左栏三分区且归档会话只读。契约见 [fork-join-lifecycle.md](../proposals/fork-join-lifecycle.md)，WBS 见 [m6-fork-join-lifecycle.md](../plan/wbs/m6-fork-join-lifecycle.md)。
>
> **2026-12-04 调整**：M6 追加 M6.8 日历适配器测试分层（#522，3 包 2–4.5 pd，期子卡 #527）。CalDAV 补进程内假服务 + 真实传输集成 spec（L3），Google/Graph 补 fixture 外置与请求形状基线（L2），分层口径落契约 §10 与 m6-gate；`experimental_unverified` 与真机门禁不变，v0.4.0 tag 由 M6-W14 移至 M6-W16。契约见 [calendar-test-layering.md](../proposals/calendar-test-layering.md)，WBS 见 [m6-calendar-test-layering.md](../plan/wbs/m6-calendar-test-layering.md)。
>
> **2026-12-04 调整（二）**：M6 追加 M6.9 e2e 执行面（#523，3 包 3.5–7.5 pd，期子卡 #532，三包 #533–#535）。顶层 `e2e/` 承载真实外部服务测试，`spec/` 零外部依赖由静态检查守护，`--dry-run` 编译检查进 lint job；首批 caldav/google/graph 用例与机读报告作 gate 辅助引用面，不接入 CI，#86 人工口径不变；v0.4.0 tag 由 M6-W16 再移至 M6-W18。契约见 [e2e-harness.md](../proposals/e2e-harness.md)，WBS 见 [m6-e2e-harness.md](../plan/wbs/m6-e2e-harness.md)。
>
> **2026-12-01 落地**：M5.3 四包（#73–#76）完成——一句话捕获与 needs_clarification（#374）、承诺与提醒管理面命令闭集 IPC/HTTP 双入口（#375）、cron 归位回归锁（映射层已随 M5.1-WP3 承载，#376）、文档收敛与端到端主线（本包）；CHANGELOG [Unreleased] 收敛为 [0.3.0]，v0.3.0 发版闸在 M5.4-WP1（#77）。端到端主线：`spec/orchestration/commitment_e2e_spec.cr`（创建→唤醒→提醒→静默→完成→关闭未来唤醒）。
>
> **2026-11-27 M5 路径追加**：#274 将 `~/.sebas` / `SEBAS_HOME` 纳入 v0.3.0，见 [sebas-home.md](../proposals/sebas-home.md)。验收覆盖默认路径、显式优先级、旧 CWD 配置受限回退、热更新不换数据根，以及三平台测试对真实主目录的隔离；实现承载为 M5.0-WP3，发版门禁为 M5.4-WP1。`persona_file` 当前只有 loader 校验、没有运行期读取消费者，本项只统一校验基准。
>
> **2026-12-15 M10 入排**：#827 accepted-design，M10 · v0.8.0 新建七包 #829–#835 /
> 16–24 pd（期父卡 #828），复用既有恢复基座；不改变 active 主线，#252/#824 独立。
> 契约 [unattended-recovery.md](../proposals/unattended-recovery.md)。
>
> **2026-12-19 M10.2 入排**：#871 accepted-design（§12 十二项全取研判建议项），M10 追加子期 M10.2 九包 #875–#883 /
> 25–38.5 pd（期子卡 #874）；M10 扩为 16 包 / 41–62.5 pd，现有七包与 M10 标题不动，v0.8.0 仍以 M10 清零为准发版。
> 契约 [weixin-qqbot-telegram-channel-onboarding.md](../proposals/weixin-qqbot-telegram-channel-onboarding.md)。
>
> **2026-12-19 M10.3 入排**：#873 accepted-design（Q1–Q10 取提案所列建议项，其中 Q1、Q3、Q9 未经 Maintainer
> 逐项指定），M10 追加子期 M10.3 六包 #887–#892 / 13–21 pd（期子卡 #886；WP1 / WP2 / WP3 以 M10.2 的
> #875 / #876 / #878 为原生前置）；M10 扩为 22 包 / 54–83.5 pd，现有卡名与 M10 标题不动，v0.8.0 仍以 M10 清零为准发版。
> 契约 [dingtalk-channel-onboarding.md](../proposals/dingtalk-channel-onboarding.md)。
>
> **2026-12-19 M10.4 入排**：#899 accepted-design（Q1–Q6 取提案所列建议项，六项未经 Maintainer 逐项指定），
> M10 追加子期 M10.4 六包 #904–#909 / 3.5–5 pd（期子卡 #903），修 M9.2 写命令落地后的八处回执与装载不一致；
> M10 扩为 28 包 / 57.5–88.5 pd，现有卡名与 M10 标题不动，v0.8.0 仍以 M10 清零为准发版。
> 契约 [workflow-write-consistency.md](../proposals/workflow-write-consistency.md)。
>
> **2026-12-22 M10.6 自动化验收**：WP1 #1102 9b9152a（/fork 注册、参数闭集、取号单点）/ WP2 #1103 ebc6a9e（判定顺序+三闸+spawn 异步派发，直发豁免 L3 审批）/ WP3 #1104 fbb38d52（契约回写）全链合并，契约状态行补落地注记；隔离实例真机复跑 E1–E10（E8 commands.list 真机、E5/E7/E10 spec 交叉），No-Go 四红线（白名单外派发/产生 pending 审批/受理同步等待终态/join.report 落错会话）均未复现，证据归 `m10-gate.md` M10.6 段。**M10 全部子期（M10.2–M10.6）实现与自动化验收收口**，v0.8.0 待 Maintainer 人工走查后发版。
>
> **2026-12-22 M10.5 自动化验收**：WP1 #942（免模板建档）/ WP2 #1098 50bfc6e（模板库根与治理字段）/ WP3 #1099 6b72c04（覆盖集八项与审计载荷）/ WP4 #1100 8ab1884（术语统一与示例模板）全链合并，契约状态行补落地注记；隔离实例真机复跑 E1–E7 + 对照组 + IPC discovery token 同形全过，E8 deprecated 双态未实现（不触 No-Go 红线，另开研判卡建议已记），证据归 `m10-gate.md` M10.5 段。
>
> **2026-12-22 M10.4 自动化验收**：WP1–WP5 五包全链合并（#1089 d7ae768 / #1090 ce1c6d2 /
> #1091 08e37ad / #1094 a87e611 / #1096 6606c3f），契约状态转 implemented；隔离实例真机
> 复跑 F1–F8 + 对照组 + IPC 四段同形全过，竞态两路径由 spec 注入证据覆盖，证据归
> `m10-gate.md` M10.4 段（未验证清单三项随段留档）；「回执 2xx 但目标未处于声称状态」
> 未复现，No-Go 红线未触发。
>
> **2026-12-19 M10.5 入排**：#162 accepted-design（Q1=B 模型 B 为 Maintainer 指定；Q2–Q9 取提案建议项，
> 八项未经逐项指定），M10 追加子期 M10.5 五包 #916–#920 / 4–6 pd（期子卡 #915），落模板库独立根与治理字段、
> 实例化统一 `agents.create` 与 SKILL.md `role:` 标签术语改称「fork 角色技能」；
> M10 扩为 33 包 / 61.5–94.5 pd，现有卡名与 M10 标题不动，v0.8.0 仍以 M10 清零为准发版。
> 契约 [agent-template-semantics.md](../proposals/agent-template-semantics.md)。
>
> **2026-12-20 M10.6 入排**：#946 accepted-design（Q1–Q6 取研判评论勾选项，Q2 与 Q3 未取研判推荐项），
> M10 追加子期 M10.6 四包 #987–#990 / 4–6 pd（期子卡 #986），落 `/fork` 注册与参数解析、fork_id 前移、
> 白名单准入、会话态闸与异步派发；直发豁免审批，chat-slash-commands.md 的「明确不做 /fork」一条随之修订；
> M10 扩为 37 包 / 65.5–100.5 pd，现有卡名与 M10 标题不动，v0.8.0 仍以 M10 清零为准发版。
> 契约 [console-fork-command.md](../proposals/console-fork-command.md)。
>
> **2026-12-19 M9 收尾调整**（Maintainer 裁决）：M9 七个子期 34 包已全部交付，成果已随 v0.6.0 发布
> （CHANGELOG `[0.6.0]` 收 M9.1–M9.7 共 29 条；M8 执行面收尾晚于 M9 交付，minor 转正时一并带走），
> **不另发 v0.7.0**，该版本号不使用；M10 标题与 v0.8.0 发版口径不动。M9.2 写命令落地后的八处缺口
> F1–F8 已排 M10.4（#903，六包 #904–#909），登记 [15-risks.md](15-risks.md) §15.1 第 23 条。
> 期级门禁证据见 [m9-gate.md](../review/m9-gate.md)。
>
> **2026-12-19 M11 入排**：#923 accepted-design（Q1–Q5 取研判建议项，五项未经 Maintainer 逐项指定），
> 新建 M11 · v0.9.0 七包 #927–#933 / 9.5–16 pd（期子卡 #926），落外部对话目标隔离、群绑定独占、
> 来源投影与面板展示；不改变 active 主线，v0.9.0 以 M11 清零为准发版。
> 契约 [external-conversation-session-model.md](../proposals/external-conversation-session-model.md)。
>
> **2026-12-19 M11.2 入排**：#161 accepted-design（第 2 项 ii 为 Maintainer 指定；第 1、4 项未经逐项指定取研判建议项；
> 第 7 项因事实变化修正），M11 追加子期 M11.2 六包 #936–#941 / 9.5–16 pd（期子卡 #935），落 AMF 规范、
> `agents.d/` 装载与主配置节点级覆盖、原子导入与模板格式折回；M11 扩为 13 包 / 19–32 pd，现有七包与 Milestone 标题不动，
> v0.9.0 仍以 M11 清零为准发版。契约 [agent-manifest-format.md](../proposals/agent-manifest-format.md)。
>
> **2026-12-20 M11.3 入排**：#949 accepted-design（Q1–Q6 取研判评论勾选项，勾选由 Maintainer 亲手修改；Q3 勾选 A + C 按 C 落地），
> M11 追加子期 M11.3 七包 #956–#962 / 11–18 pd（期子卡 #955），落五层记忆文件原语、启动注入、HISTORY 追加与
> 每日笔记索引、巩固 fiber 与管理面 `memory.*` 命令；M11 扩为 20 包 / 30–50 pd，现有十三包与 Milestone 标题不动，
> v0.9.0 仍以 M11 清零为准发版。契约 [agent-memory-layers.md](../proposals/agent-memory-layers.md)。
> **2026-12-20 M11.4 入排**：#948 accepted-design（研判 Q1–Q5 取建议项，五项未经 Maintainer 逐项指定），
> M11 追加子期 M11.4 五包 #964–#968 / 4–6 pd（期子卡 #963），落 `report` 块解析与装载期校验、Engine 终态回执、
> 恢复收口回执与文档回写；与同日先行入排的 M11.3（#949）七包合计，M11 扩为 25 包 / 34–56 pd，现有卡与 Milestone 标题不动，
> v0.9.0 仍以 M11 清零为准发版。契约 [workflow-report-channel.md](../proposals/workflow-report-channel.md)。
> **2026-12-20 M11.5 入排**：#950 accepted-design（Q1–Q4 取研判评论勾选项，四个勾选不是研判首发态），
> M11 追加子期 M11.5 六包 #971–#976 / 9.5–15 pd（期子卡 #970），落检索原语、索引器、模型侧 `session.search`、
> 管理面 `sessions.search` 与文档回写；M11 扩为 31 包 / 43.5–71 pd，现有卡与 Milestone 标题不动，
> v0.9.0 仍以 M11 清零为准发版。契约 [transcript-full-text-search.md](../proposals/transcript-full-text-search.md)。
> **2026-12-20 M11.6 入排**：#951 accepted-design（Q1–Q4 取研判评论勾选项，勾选不是研判首发态），
> M11 追加子期 M11.6 五包 #980–#984 / 7–11.5 pd（期子卡 #979），落配置链与估算口径、turn 边界触发与封口、
> usage 校准与文档回写；M11 扩为 36 包 / 50.5–82.5 pd，现有卡与 Milestone 标题不动，
> v0.9.0 仍以 M11 清零为准发版。契约 [compaction-token-trigger.md](../proposals/compaction-token-trigger.md)。
> **2026-12-20 M11.7 入排**：#985 accepted-design（Q1–Q4 取研判评论勾选项，勾选不是研判首发态），
> M11 追加子期 M11.7 五包 / 3.5–6.5 pd（期子卡 #992；2026-12-24 按 B 模式收拢为 #993、#1213 任务包、#1214 任务包，原 #994–#997 并入关闭），落关闭开关与适用判定、run 起始登记与 agent 口径、
> run 终态封口与文档回写；M11 现行为 41 包 / 56–92.5 pd（含 M11.8），现有卡与 Milestone 标题不动，
> v0.9.0 仍以 M11 清零为准发版。契约 [compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md)。

> **2026-12-21 M12 入排**：#1000 accepted-design（研判 Q1–Q6 取 Maintainer 勾选项；版本目标 v0.10.0、
> order 12、track main 经确认），新建 M12 三包 #1016–#1018 / 8–14 pd（期子卡 #1015），落 `mcp.servers`、
> 双 transport 生产装配、Agent/workflow default-deny、generation 与 IPC/CLI/sebas-web 只读管理面；
> 不改变 active 主线，v0.10.0 以 M12 清零为准发版。契约 [mcp-client-wiring.md](../proposals/mcp-client-wiring.md)。

> **2026-12-24 M12-WP1 Client 配置模型（#1016）**：`mcp.servers` 新增 `McpConfig#servers` 与
> `McpClientServerConfig` / `McpClientAuthConfig`；Loader 原始 YAML + typed 双层静态校验覆盖未知键、
> 非法 server_id、非正预算、`tool_policy=default-deny`、stdio argv/cwd/env 白名单、Streamable HTTP
> HTTPS/userinfo/fragment/回环私网链路本地与保留地址负例、`mcp/<server>/<alias>` 稳定 token_ref
> （不调用 `TokenRef.parse`）；失败原子性保留旧配置与旧快照；配置文档见 spec 03/13。
> 验收 E1/E2/E10 静态负例与旧 `mcp.server` 对照组通过；真实连接/Manager/管理面归 WP2/WP3。

> **2026-12-24 M12-WP2 Client 监督与生产装配（#1017）**：`Mcp::Client::Manager` 每 server 监督 fiber 与
> 状态/目录快照，stdio 复用 ProcessTree/ProcessRegistry、HTTP 独立请求客户端与连接时 `DestinationGuard`
> （userinfo/重定向/私网回环链路本地保留范围/DNS rebinding 重检）；目录分页/ttl/cacheScope、
> `list_changed` 重新发现、Catalog scope fail-closed；`Bridge` 逐条隔离与四个通用 resource/prompt 工具；
> OAuth bound ref/刷新一次/鉴权失败 degraded；`tools.allow` 精确全名 default-deny 与 `Face` MCP 投影；
> DSL/Engine 按 `workflow.agent` 重查精确 allow 并传入有效 ledger/approvals/request_id；
> `RuntimeSnapshot` generation 热更新、旧代 seal/drain、删除/shutdown 回收与有界调用记录。WP3 #1018
> 只读管理面仍待开工；真实外部 MCP/OAuth、公网与 Web 验收未实测，不在本包宣称。

> **2026-12-25 M12-WP3 只读管理面与文档回写（#1018，PR #1234 + sebas-web PR #25）**：共享服务新增 `mcp.servers.list/get`、
> `mcp.bridge.tools.list`、`mcp.calls.get`（GET + token，IPC/HTTP 同形）与 CLI `sebas mcp servers list/get`；
> gateway 注入当前 `RuntimeSnapshot`，sebas-web 独立 PR 将 `/mcp` 占位改为只读视图并把 Coverage 转为 wired；
> §10 文档/示例/CHANGELOG 与 `m12-gate.md` 证据已回写。WP3 实现交付待独立 Verifier 终验，不宣称 M12 已完成；
> v0.10.0 仍须 M12.2-WP5 #1030 与其余 M12.2 清零；真实外部 MCP/OAuth、公网与浏览器真机未实测。

> **2026-12-21 M12.2 入排**：#1003 accepted-design（研判 Q1–Q7 取 Maintainer 勾选项），
> M12 追加子期 M12.2 五包 #1026–#1030 / 8–12.5 pd（期子卡 #1025），落 per-hook 凭据与 `trigger.security`、
> HMAC 验签与防重放、per-hook 限流、暴露告警与 `metrics.hooks`；
> M12 扩为 8 包 / 16–26.5 pd，现有卡与 M12 标题不动，v0.10.0 仍以 M12 清零为准发版。
> 契约 [webhook-ingress-security.md](../proposals/webhook-ingress-security.md)。

> **2026-12-25 M12.2-WP1 实现（#1026）**：`DSL::Trigger` 增可选 `security`（`mode` none/hmac、容差 300s/
> 1..3600、`rate_limit` 默认 5/10），解析/纯校验与装载/写命令/热重载同路径并定位
> `workflow.<id>.trigger.security.<field>`；新增 vault 助手 `HookSecretStore`（`hooks/<name>/secret`）与
> CLI `sebas hooks secret set|delete|rotate <name>`（stdin、不回显、不依赖 gateway）。HMAC 验签/防重放、
> 限流告警/metrics 与文档验收仍待 WP2–WP5（#1027–#1030）。

> **2026-12-25 M12.2-WP2 HMAC 验签与防重放实现（#1027）**：`src/platform/keys/hook_hmac.cr` 落地
> HMAC-SHA256（`timestamp.raw body`、时间窗双向边界、`sha256=<64 hex>` 头形态、等长补零常量时间比较）；
> `HookSecretStore#current`/`Vault#current` 每次验签 `reload!`+`get` 锁内串行读盘上当前 secret；
> `src/admin/http/server.cr` 按每请求策略快照分流 `/hooks/<name>`（hmac 不查 Bearer、头形态 401 → 1 MiB
> 413 → 验签/时间窗/当前 secret 401 → Idempotency-Key 400 → 既有 admission/202/429；none/legacy/未知 hook
> 保持原 Bearer/顺序）；Gateway 注入当前注册表策略、验签与 `audit:` 审计回调，rotate 后下一请求即时
> 生效且无需重启。未验证：限流/暴露告警/`metrics.hooks` 与真实公网 TLS 反代联调（WP3–WP5，#1028–#1030）。

> **2026-12-25 M12.2-WP3 限流、暴露告警与观测实现（#1028）**：新增 `src/admin/http/hook_observability.cr`
> （`HookMetrics`：per-hook 独立 token bucket 复用 `Channels::Common::RateLimiter` 口径、八计数器、非回环
> bind 判定、只读 snapshot）；`Admin::HTTP::Server` 在鉴权（hmac 含 Idempotency-Key）通过后、admission 前
> 限流（429 `{"error":"rate limited","retryable":true}`，未鉴权不扣令牌，无 security 不建桶），hmac 与
> mode none 限流/超限体/容量满/secret 缺失等拒绝落 `audit:` warn（无请求体/签名/时间戳原值/secret/
> Authorization）；`GatewayHooks` 在启动/每次 workflow 重载后重建桶并保留计数、非回环 bind 且存在
> effective mode=none webhook 时记一条含 bind/hook 数的 warn（不阻断）；新增只读命令 `metrics.hooks`
> （`Commands` 78 条基线、IPC `CAPABILITIES`/HTTP `/api/v1/metrics.hooks` 同源、需 token、无副作用、
> 重启清零、未装配 503）。未验证：WP4 #1029 文档/示例与 WP5 #1030 独立验收/故障注入、真实公网 TLS 与
> 外部调用方联调、三平台外真机。

> **2026-12-21 M12.3 入排**：#1011 accepted-design（Maintainer 指令「按推荐方案拆卡并排期」，Q1–Q9 取推荐口径），
> M12 追加子期 M12.3 五包 #1038–#1042 / 9–15 pd（期子卡 #1037），落 email MIME 解码与正文渲染、
> 原件 opt-in 留存与 `message.raw`、体积预检/清理/丢弃可观测；M12 扩为 13 包 / 25–41.5 pd，
> 现有卡与 M12 标题不动，v0.10.0 仍以 M12 清零为准发版。
> 契约 [email-inbound-normalization.md](../proposals/email-inbound-normalization.md)。

> **2026-12-25 M12.3-WP2 实现（#1039）**：顶层 `inbound_raw` 配置（默认关闭、1–64 MiB / 1–365 天、Strict
> 校验与热更新保旧）与 v24 `inbound_raw` 索引迁移；email adapter 在游标前原子落盘 0700/0600 的
> `sha256(event_id).eml`、失败不阻断正文且无提示；Gateway 仅 accepted（含前台）写索引，失败/拒绝/重复不写；
> 基础工具面新增 `message.raw`（清单/结构/分页/附件解出、当前会话隔离、`[UNTRUSTED_MAIL_RAW]` 边界、
> 仅附件解出自记账、前台档与只读子任务不可见）；文档回写 spec 03/13/14 与 WBS。WP3 #1040（体积预检/
> sweep/入站 scrub/inbound_drops）、WP4 #1041 文档全量、WP5 #1042 独立验收仍待开工；未实测真实 IMAP、
> 真实邮件语料、三平台真实 keyring/文件权限与清理后行为。

> **2026-12-25 M12.3-WP3 实现（#1040）**：`ImapClient` 按 `RFC822.SIZE` 预检（超限/缺失只取头部并生成合法
> UTF-8 头部占位、绝不发 `BODY.PEEK[]`，adapter 照常推进游标与投递且不落原件/索引）；v25 新增
> `inbound_drops`（元数据）与清理墓碑，`Store#sweep` 负责到期行/文件/附件、孤儿、`.part` 与失败隔离计数，
> Gateway 启动同步 + 周期（默认 1h）执行；入站 scrub 覆盖 bus/schedule/前台/process/transcript 与
> `strip_email_quote_junk`，合法内容逐字节不变；email `no_binding`/`admission_rejected` 落 `inbound_drops`
> 并在同会话下一轮系统提示展示一次；新增只读 `inbound.drops.list`（`Commands` 80 条基线、IPC
> `CAPABILITIES`/HTTP 同源、需 token、limit/session_key 过滤、仅元数据）。WP4 #1041 文档全量、
> WP5 #1042 独立验收仍待开工；真实 IMAP/真实邮件语料与三平台权限/长期 sweep 未实测。

> **2026-12-25 M12.3-WP4 文档回写（#1041）**：MIME/正文渲染与来源标记、`inbound_raw` 配置/v24 索引/文件权限与
> 原子写、`message.raw` 工具面、`RFC822.SIZE` 预检头部占位、v25 `inbound_raw_tombstones`/`inbound_drops`/
> sweep/入站 scrub/下一轮提示与只读 `inbound.drops.list` 已回写 spec 05/06/09/10/13、`examples/config.example.yaml`、
> 提案 §5.7 实现事实勘误与 README；WP5 #1042 独立验收与 m12-gate M12.3 段仍待做（真实 IMAP、真实邮件语料、
> 三平台真实文件权限与 Windows charset 链未实测）。

> **2026-12-21 M12.4 入排**：#1034 accepted-design（Maintainer 指令「通过 #1034，排 M12」，研判 Q1–Q4 取 Maintainer 勾选项），
> M12 追加子期 M12.4 五包 #1048–#1052 / 5–8 pd（期子卡 #1047），落目标校验单源、只读 `agents.list` 名册与
> system prompt 紧凑名册；M12 扩为 18 包 / 30–49.5 pd，现有卡与 M12 标题不动，v0.10.0 仍以 M12 清零为准发版。
> 契约 [agent-roster-discovery.md](../proposals/agent-roster-discovery.md)。

> **2026-12-25 M12.4 进度**：WP1 #1048（Messenger 目标校验配置真值回调 + Gateway 接线）、WP2 #1049
> （`Agents::AgentRoster` 纯投影、`agents.list` 只读工具进默认基础面、allow/前台裁剪与 admin 回执复用）
> 与 WP3 #1050（`turn_system_prompt` 紧凑名册段：turn 配置快照 + 生效工具面含 `agents.list` 时注入，
> 32 条/4 KiB/64 标量/tags 8 截断净化、字节稳定与热更新）已实现；WP4 #1051（文档回写）与
> WP5 #1052（独立验收）待开工。

> **2026-12-21 M12.5 入排**：#419 accepted-design（2026-12-02 定稿，原排 M7 未拆卡），M12 追加子期 M12.5
> 六实现包 #1055–#1060 / 10.5–15.5 pd（期子卡 #1053，设计前置 #1054 不计），落统一 IPC 的双模 CLI、
> P0 命令树、P1 缺口、SKILL.md/doctor 与独立验收；M12 扩为 24 个实现包 / 40.5–65.0 pd，现有卡与 M12 标题不动，
> v0.10.0 仍以 M12 清零为准发版。契约 [sebas-cli-agent-facing.md](../proposals/sebas-cli-agent-facing.md)。

> **2026-12-25 M12.5-WP1 实现（#1055）**：CLI 核心骨架落地——`PathContext`/`HomeResolver` 同源路径与
> `SEBAS_HOME`/`SEBAS_DISCOVERY`/`SEBAS_TOKEN`/`NO_COLOR`、复用 `Admin::TUI::Client` 的 IPC 传输与 0–6 退出码
> （stderr 单行 JSON、显式 not-found 登记）、双模输出/`--jq`/`--input` 冲突/`--timeout`/`--verbose` 脱敏、
> 帮助候选与 `sebas ipc` 逃生门；旧入口回归。证据 `spec/platform/cli/cli_core_spec.cr`、
> `cli_core_e2e_spec.cr`、`spec/admin/tui/client_options_spec.cr`；WP2–WP6 待做。

> **2026-12-26 M12.5-WP2 实现（#1056）**：P0 命令树落地——`cli_p0_{model,runner,catalog,events}.cr` 将 §4.1
> 的 39 条命令/13 组（agents/templates/sessions/runs/approvals/commitments/today/checkpoints/deliveries/
> health/config/metrics/events）映射既有 IPC，复用 WP1 解析/输出/Transport 与 `--input` 冲突校验；认证一律透传
> 服务端单源，`events.subscribe` 支持 --limit/--duration（默认 30s，先到先收口）、NDJSON 原样/--pretty 不合并、
> 断连退 3 保留输出；P1/P2 与 fork/join 不升格（仍经 `sebas ipc`），旧 `accounts`/`mcp`/`agents import` 保留。
> 证据 `spec/platform/cli/cli_p0_{mapping,commands_e2e,events_e2e}_spec.cr` 与 `m12.5-wp2-acceptance.md`；WP3–WP6 待做。

> **2026-12-26 M12.5-WP3 实现（#1057）**：P1 已定缺口落地——新增 `agents.get` 管理命令（GET/IPC 单源，
> 返回 `agents.list` 同形单条、无凭据，未知 id 404 `code=not_found`；registry 80 条）；`P1Catalog` 在 agents 组
> 扩展 `sebas agents get/create`（CLI 映射实际 M10.5 字段，复用 P0Runner，不复制事务/回滚）；`accounts list`
> 接 WP1 输出层（TTY/`--pretty` 保持旧 TSV，非 TTY/`--json` 输出 `accounts.list` payload JSON，无 gateway
> 保留配置兜底）；IPC error 增可选稳定 `code`（认证帧只增 `code=unauthorized`，HTTP 形状不变），CLI ExitMapper
> 按 code 判 4/5、旧帧保留显式登记；P0Catalog 仍 39 条，P1/P2 不升一级命令。证据 `spec/admin/agents_get_spec.cr`、
> `spec/platform/cli/cli_p1{,_gateway_e2e}_spec.cr` 与 `m12.5-wp3-acceptance.md`；WP4–WP6 待做。

> **2027-01-01 M12.5-WP4 实现（#1058，PR #1315）**：`messages.send` 裁决 A 落地——保留注入 source `cli` 与 `Registry#inject_cli`（统一批次/字节预算/容量守卫与 `admission.inject` 审计）；`MessagesService` 参数闭集/错误矩阵/幂等 Q4=A（进程内 TTL 300s/1024/LRU、比较原文、失败不缓存）/命令层账本无正文；POST `/api/v1/messages.send` 默认 token，registry 84→85；消费仅落会话转录、不向渠道出站，intent 三明治与 replay 续跑；CLI `sebas message send`（异步 ACK/可选幂等键）。证据 `spec/admin/messages_send_spec.cr` 与 `spec/platform/cli/{cli_message_send,gateway_cli_messages}_spec.cr`。
>
> **2027-01-01 M12.5-WP5 实现（#1059）**：P2 交付——`docs/skills/sebas-cli/SKILL.md`（frontmatter 触发词、开工检查/输出约定/退出码 0–6/环境变量/`--input -`/审批 `--by`/事件有界，只写已实现命令）与 `sebas doctor` 纯客户端自检（config 同源解析、discovery 协议版本、token 只报存在不回显、gateway TCP 可达、IPC 握手；失败不报 0、首个失败后 skipped）；P0 仍 39 条。证据 `spec/platform/cli/{doctor_command,skill_md}_spec.cr`；WP6 独立验收待做。

> **2026-12-21 M12.6 入排**：#1035 accepted-design（Maintainer 指令「通过 #1035，排 M12」，研判 Q1–Q9 取提案 / 研判建议口径），
> M12 追加子期 M12.6 六包 #1065–#1070 / 10–16 pd（期子卡 #1064），落广播核心与持久化、notice 会话与内部投递、
> 管理面命令与配置、账号健康事件源与合并限流；M12 扩为 30 包 / 50.5–81 pd，现有卡与 M12 标题不动，
> v0.10.0 仍以 M12 清零为准发版。契约 [agent-broadcast-notices.md](../proposals/agent-broadcast-notices.md)。

> **2026-12-25 M12.6-WP1–WP4 实现（#1065/#1066/#1067/#1068）**：WP1/2 落广播/投递与 notice 链路
> （`notices/`、`notice_store.cr`、`gateway_notices.cr`、admission/批次/replay）；WP3 落 notices.broadcast/list
> 与 `NoticesConfig` 热更新；WP4 落 `AccountEvent.previous_kind`、`HealthMerger` 窗口合并/冷却与 Gateway 自动源接线
> （`notices.enabled=false` 停自动源）；独立验收仍待 WP5–WP6。

> **2026-12-23 M13 入排**：#1112 accepted-design（Maintainer 指令「通过 #1112，排 M13」，研判 Q1–Q6 取 Maintainer 勾选项；
> 版本目标 v0.11.0、order 13、track main 经确认），新建 M13 五包 #1141–#1145 / 16–27 pd（期子卡 #1140），
> 落受管安装与更新协议模型、签名清单与安全暂存、监督器与退出码 75 受控重启、update 命令与自动策略、
> Release 签名清单与验收；不改变 active 主线，v0.11.0 以 M13 清零为准发版。契约 [self-update.md](../proposals/self-update.md)。
>
> **2026-12-26 M13.1 入排**：#1254 accepted-design（Maintainer 先指令「通过 1254 排 M12」后改裁「改到m13」，Q1–Q4 取 A/A/A/B），
> 作为 M13 子期 M13.1 三包 #1270–#1272 / 5–7.5 pd（期子卡 #1269），order `[13, 1, n]`；M13 扩为 8 包 / 21–34.5 pd，
> 落 preview 纯组装与来源/wire 投影、`sessions.context` 强制鉴权管理面接线、`observed` 内存 ring buffer 与插件链只读 trace；
> 不改变 active 主线（仍为 M11），M13 标题与 order/track 不变，v0.11.0 以 M13 清零为准发版。契约 [context-inspector.md](../proposals/context-inspector.md)。
>
> **2026-12-26 M13.2 入排**：#1246 accepted-design（Maintainer 先指令「通过1246排M12」后改裁「改到m13」，Q1–Q6 取建议口径），
> 作为 M13 子期 M13.2 五包 #1274–#1278 / 8–12 pd（期子卡 #1273），order `[13, 2, n]`；M13 扩为 13 包 / 29–46.5 pd，
> 落 DSL agent.turn 与回合会话派生、Engine runner/会话锁临界区、Gateway 串行回合执行器与 report `${run.reply}`；
> 不改变 active 主线（仍为 M11），M13 标题与 order/track 不变，v0.11.0 以 M13 清零为准发版。契约 [workflow-agent-turn.md](../proposals/workflow-agent-turn.md)。
>
> **2026-12-26 M13.3 入排**：#1244 accepted-design，三包 6–9 pd，order `[13, 3, n]`，见 [thinking-config.md](../proposals/thinking-config.md)。
>
> **2026-12-26 M13.4 入排**：#1288 accepted-design，四包 8–12 pd，order `[13, 4, n]`，见 [file-tools.md](../proposals/file-tools.md)。
>
> **2027-01-01 M13.5 入排**：#1314 accepted-design，五包 6.5–9.5 pd，order `[13, 5, n]`，见 [sse-subscribe-trigger.md](../proposals/sse-subscribe-trigger.md)。
>
> **2027-01-01 M13.6 入排**：#1313 accepted-design，四包 4.5–6 pd，order `[13, 6, n]`，见 [file-tail-trigger.md](../proposals/file-tail-trigger.md)。
>
> **2026-12-23 M11.8 入排**：#1134 accepted-design（Maintainer 指令「通过 #1134，排 M11」，研判 Q1–Q9 按提案 / 研判建议口径），
> M11 追加子期 M11.8 三包 / 2–3.5 pd（期子卡 #1147；2026-12-24 按 B 模式收拢为 #1215 任务包与 #1150 两卡，原 #1148/#1149 并入关闭），落身份事实与纯函数、配置链、turn 接线与 fork 快照、
> 探针验收与文档回写；M11 现行为 41 包 / 56–92.5 pd，现有卡与 M11 标题不动，v0.9.0 仍以 M11 清零为准发版。
> 契约 [agent-identity-prompt.md](../proposals/agent-identity-prompt.md)。
>
> **2026-12-24 M11.7/M11.8 未开工小卡按 B 模式收拢**（work-package-bundling.md §7）：M11.7 五包 → 三卡（#993、#1213 WP2 任务包、#1214 WP4 任务包）；
> M11.8 三包 → 两卡（#1215 WP1 任务包、#1150）；旧卡 #994–#997、#1148/#1149 not planned 关闭，下游 blocked_by 迁移至新包卡；M11 包数 44 → 41、估时 56–92.5 pd 不变。

> **2026-12-23 M12.7 入排**：#159 accepted-design（Maintainer 指令「通过 #159，排 M12」；研判 Q1–Q4 经 Maintainer 逐项确认全 A），
> M12 追加子期 M12.7 五包 #1154–#1158 / 11–19 pd（期子卡 #1153），落契约与配置选择、内置 ContextBuilder 与宿主 token 预算、
> 每轮重算接线、SessionCompactor 与审计重放、插件派发与示例策略；M12 扩为 35 包 / 61.5–100 pd，现有卡与 M12 标题不动，
> v0.10.0 仍以 M12 清零为准发版。契约 [pluggable-context-management.md](../proposals/pluggable-context-management.md)。

> **2026-12-23 M12.8 入排**：#1081 accepted-design（Maintainer 指令「通过 #1081，排 M12」；研判 Q1–Q3 取 Maintainer 勾选项全 A），
> M12 追加子期 M12.8 三包 #1160–#1162 / 1.5–3 pd（期子卡 #1159），落统一封口日志与 compactor/扫描日志、sessions.list 两字段、
> 验收与文档回写；M12 扩为 38 包 / 63–103 pd，现有卡与 M12 标题不动，v0.10.0 仍以 M12 清零为准发版。
> 契约 [compaction-observability.md](../proposals/compaction-observability.md)。

> **2026-12-25/26 M12.8-WP1/WP2 实现（#1160/#1161）**：Store 封口成功统一 info（`source`/`event_id`；idle/new/archive 三路覆盖，`/new` 旧独立行删除回执不变）、`LLMCompactor` 摘要成功 info、`IdleSealer` debug `scanned=N sealed=M`；
> `sessions.list` 每会话增 `sealed_segment_count`/`last_sealed_at`（`session_topic_segments` 按 `session_key` 聚合 `status='sealed'` 的 COUNT/MAX，无段 0/null，隐式 active 行同，IPC/HTTP 同形，不新增命令/覆盖索引）。
> WP3 #1162 待开工；未起 gateway 实测日志输出与字段、真实 provider 耗时/封口频率及大库聚合耗时（本地 1000 会话/5000 段观察见 PR）。

> **2026-12-23 M12.9 入排**：#1131 accepted-design（Maintainer 指令「通过 #1131，排 M12」；研判 Q1–Q6 经 Maintainer 逐项确认：Q1=A 仅自身生效视图、Q2=A 本期只读/写入另案、Q4=A 默认开启+记审计、Q6=A 旁路另案），
> M12 追加子期 M12.9 三包 #1164–#1166 / 2.5–4 pd（期子卡 #1163），落脱敏自身生效配置视图投影器、config.view_self 工具与裁剪/审计、
> 验收与文档回写；M12 扩为 41 包 / 65.5–107 pd，现有卡与 M12 标题不动，v0.10.0 仍以 M12 清零为准发版。
> 契约 [agent-config-self-view.md](../proposals/agent-config-self-view.md)。

> **2026-12-23 M12.10 入排**：#1080 accepted-design（Maintainer 指令「通过 #1080，排 M12」；研判 Q1–Q6 经 Maintainer 逐项确认：Q1=A 新增 sessions.segments + segment_seq、Q2=A 归档 v2 信封兼容旧数组、Q3=A 默认要 token、Q5=A 前端在 sebas-web 仓、Q6=A 允许匿名 sessions.list 新字段），
> M12 追加子期 M12.10 三包 #1168–#1170 / 4–6.5 pd（期子卡 #1167），落管理面段取数与 68 条 manifest 基线、归档 v2 导出与回放、
> 验收与跨仓回链；M12 扩为 44 包 / 69.5–113.5 pd，现有卡与 M12 标题不动，v0.10.0 仍以 M12 清零为准发版。
> 契约 [session-segment-view.md](../proposals/session-segment-view.md)。

> **2026-12-24 M11 主线七包验收证据（#933）**：M11-WP1–WP7 全部完成/合并（#927–#933）；WP7 自动化证据汇编归 [m11-gate.md](../review/m11-gate.md)，E1–E17 逐项有证据或未验证标注，4 条 No-Go 红线自动化未复现；独立 Verifier 终验与 Maintainer Go/No-Go 待做。M11.2–M11.8 仍在进行（milestone 仍有未完成卡），v0.9.0 仍以 M11 清零为准；未验证项（平台名称查询、Lark 群聊真机往返等）见 m11-gate.md，真机未跑通不得宣称可用。
>
> **2026-12-24 M11.2 自动化验收（#941）**：M11.2-WP1–WP5 全部完成/合并（#936–#940）；WP6 隔离实例复跑 E1–E15、对照组与四条 No-Go 红线复核，106 项检查全过、红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.2 段。未验证项（macOS watch 与 Linux 本机运行时、三平台事件粒度、百级 Agent 导入 reload 耗时、并发/强杀窗口、fork/subagent 独立 e2e）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
>
> **2026-12-24 M11.3 自动化验收（#962）**：M11.3-WP1–WP6 全部完成/合并（#956–#961，PR #1191/#1193/#1197/#1199/#1203/#1206）；WP7 #962（PR #1212）隔离实例复跑 E1–E18、对照组与四条 No-Go 红线复核，新增验收 16 例全过、定向 70 例与邻接 95 例全过、红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.3 段。未验证项（真实模型巩固质量与过滤命中率、多会话巩固输入规模、macOS/三平台 watch 粒度、并发/强杀窗口、Unix 写回失败分支由 CI 覆盖等）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
>
> **2026-12-24 M11.4 自动化验收（#968）**：M11.4-WP1 #964（PR #1184）、WP2 #965（PR #1188）、WP3 #966（PR #1194）、WP4 #967（PR #1196）已合入；WP5 #968（PR #1222）完成隔离实例复跑 E1–E13、故障注入与对照组，新增验收 23 例全过、定向 111 例全过、四条 No-Go 红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.4 段。
> 未验证项（真实渠道出站、cron 自动 fire #952 未修、macOS 腿暂停、真实高并发与多进程强杀窗口等）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
>
> **2026-12-24 M11.5 自动化验收（#976）**：M11.5-WP1 #971（PR #1202）、WP2 #972（PR #1207）、WP3 #973（PR #1208）、WP4 #974（PR #1209）、WP5 #975（PR #1211）已合入；WP6 #976（PR #1223）完成隔离实例复跑 E1–E16、故障注入、性能基线与对照组，新增验收 18 例全过、定向 142 例全过，五条 No-Go 红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.5 段。
> 未验证项（真实高并发/多进程强杀、十万行以上规模、三平台 libsqlite3 折叠差异、macOS 腿暂停等）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
>
> **2026-12-24 M11.6 自动化验收（#984）**：M11.6-WP1 #980（PR #1185）、WP2 #981（PR #1195）、WP3 #982（PR #1210）、WP4 #983（PR #1217）已合入；WP5 #984（PR #1224）完成隔离实例复跑 E1–E15、故障注入、延迟/频率观测与对照组，新增验收 17 例全过、定向 156 例全过、四条 No-Go 红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.6 段。
> 未验证项（真实 provider 首响/压缩耗时、默认阈值 25600 真实封口频率、真实并发与 macOS 腿暂停等）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
>
> **2026-12-24 M11.7 自动化验收（#1214）**：M11.7-WP1 #993（PR #1175）与 WP2 任务包 #1213（PR #1218）已合入；WP4 任务包 #1214（PR #1221）完成契约与文档回写、隔离实例复跑 E1–E18、故障注入与对照组，新增验收 23 例全过、定向 120 例全过、五条 No-Go 红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.7 段。
> 未验证项（真实 provider 终态摘要耗时分布、高并发 cron 段碎片化、TUI/Web 归属会话展示、运行中 gateway cron 真机链路等）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
>
> **2026-12-25 M11.8 自动化验收（#1150）**：M11.8-WP1 任务包 #1215（PR #1225）已合入；WP3 #1150（PR #1226）完成 E1–E10 复核、捕获型 Provider 验收与中英身份探针矩阵/未验证清单，新增验收 4 例全过、定向与全量 spec 结果见 gate，三条 No-Go 红线未复现，证据并入 [m11-gate.md](../review/m11-gate.md) M11.8 段。
> 未验证项（真实模型身份问答遵循度、真实 provider 前缀缓存抖动、真实渠道与三平台 OS 映射实测等）见 gate；独立 Verifier 终验与 Maintainer Go/No-Go 待做，v0.9.0 仍以 M11 清零为准。
> **2027-01-01 M11 收口冻结（Maintainer 裁决，照 M10 先例）**：首轮 6 应修落位；#952 cron→回执端到端与 M11.8 真实模型身份问答冻结披露、不作 v0.9.0 阻断（三条件齐：gate 总结节、README、15-risks §15.1 第 25 条）；阶段二终验与 Go/No-Go 待做。

排期依据：热更新排 **M1**——「加账号」本身就是热更新组件矩阵的一行（账号增删=监督体 fiber 启停，§11.3），M1 核心验收要求账号数组「加了就生效」，四正交件必须同期落地（Hermes 无热重载的教训是「账号体系与重载割裂则用户必烦」）。插件层排 **M3**——可选模块后置：M0-M2 的扩展需求由 SKILL.md（A7）承接（§12.1 分工），主链路先稳。fork/join 排 **M4**——依赖 §8 协作层既有件（subagent 键先例、信号量、busy-interrupt 取消通道）与调度输入接口冻结（M4.1 开工条件 = 调度 WP1/WP2 已合或 admission/envelope 接口冻结，Q5 裁断）；语义定稿已随 M4.0 完成（[fork-join-semantics.md](../proposals/fork-join-semantics.md) 九问裁断 Q1–Q9）。

各期共同门禁：`crystal spec` + `./bin/ameba`（质量门禁现行权威为 [CONTRIBUTING.md](../../../CONTRIBUTING.md) 质量门禁节 + `Makefile` + `.github/workflows/ci.yml`；M4.1–M4.4 统一改用「调度四条」= `make format-check` + `make spec` + `make lint` + `make release`，Q7 裁断；M4.0 纯文档包以评审通过替代命令门禁，见 [gates.md](../plan/schedule/gates.md) B.3）。

**装配类验收口径**（M4x-Comm-WP3 #187，2026-11-26 起）：凡把既有构件接入生产装配路径的工作包，验收须含**生产可调用性与端到端可达证据**——spec 通过不等于生产可达。M3-WP3 教训：subagent 的信号量/找回经 spec 验收，生产装配从未接线，DSL 白名单面 `subagent.ask` 在 run 中途才失败。本口径与 [implementer-loop.md §2.3](../process/implementer-loop.md) 的前置完成标准同源。

**M3 追加包（2026-11-26）**：Telegram 渠道补位（long-poll 接收 + Bot API 发送）由 M8 迁入 M3 槽位，编号 M3-WP7/WP8，详见 [m3-collab-plugins.md](../plan/wbs/m3-collab-plugins.md) 的「M3 追加包」节。该追加不改写 v0.1.0 已发布的 M3 门禁结论，只新增轨道。
