# A. WBS 工作包分解总览（M0–M13）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 下一节：[0](../00-baseline.md)

> 拆包依据：design.md §13 模块归属 + §14 各期验收条目（**§14 每条验收必须落进至少一个 WP 的验收标准**，映射关系逐条标注）。每包字段：目标/范围/交付物/依赖/验收（可测）/估时/风险。

| 期 | 文件 | 行数 | 估时 | 期级验收主线 |
|---|---|---|---|---|
| M0 | [MVP（单账号闭环）](m0-mvp.md) | 77 | 17–25 pd | 收发全链路、强杀重启续跑、发信幂等 |
| M1 | [多账号完备 + 配置热更新](m1-multi-account.md) | 77 | 19.5–30 pd | 同渠道 N 账号不串扰、运行中改配置生效 |
| M2 | [编排完备](m2-orchestration.md) | 53 | 12.5–19 pd | 崩溃重放幂等、审批超时 deny、预算熔断 |
| M3 | [协作 + 插件脚本层](m3-collab-plugins.md) | — | 15–24 pd（+3.5–5 追加） | max_hops 防环、并发上限、mruby 插件层；追加包为 Telegram 补位 |
| M4 | [Fork/Join 影分身 + Agent 团队 + 会话治理](m4-fork-join.md) | 151 | 27.5–44.5 pd | fork/join 语义、会话元数据与休眠归档 |
| M5 | [持久意图、唤醒与提醒闭环 + 应用根目录 + Lesson 经验档案](m5-commitments.md) | — | 27–44 pd | v0.3.0；九态生命周期、提醒纪律、cron 归位、`~/.sebas` / `SEBAS_HOME`、M5.5 Lesson 流程 |
| M6 | [外部日历/TODO 只读镜像、TUI、运行性能基线](m6-calendar-mirror.md) + [M6.8 测试分层](m6-calendar-test-layering.md) + [M6.9 e2e 执行面](m6-e2e-harness.md) | 160 | 42–76 pd | v0.4.0；三 provider 适配器、变化只触发评估、对话式 TUI、M6.6 可复现运行基线、M6.7 分身归档与只读界面、M6.8 测试分层基线、M6.9 e2e 执行面 |
| M7 | [受控投影、撤销审计、TUI Agent、Skill 沉淀、运行指标与网页工具](m7-projection.md) | — | 39.5–64.5 pd | v0.5.0；写路径启停、整批撤销、审计、TUI Agent 主轴与三 Tab、skill 沉淀闭环、实时运行指标、本地优先网页搜索与正文抓取、M7.8 TUI 渲染底座重构 |
| M8 | [渠道补齐与 MCP 协议支持](m8-channels.md) + [M8.3 MCP](m8-mcp.md) + [M8.4 命令执行](m8-command.md) + [M8.5 进程视图](m8-processes.md) + [M8.6 对话层命令](m8-commandset.md) + [M8.7 扫码建 Bot](m8-onboarding.md) + [M8.8 账号写命令族](m8-accounts-admin.md) | — | 82–134 pd | v0.6.0；企微回调/AIBot 长连接 + 飞书 WS + Slack Socket Mode 多账号收发 + email IDLE 健壮性 + MCP Client/Server 双向互通 + 本地命令执行 + 进程视图（M8.5）+ 对话层斜杠命令集（M8.6）+ 渠道扫码建 Bot（M8.7：飞书设备授权、企微智能机器人）+ 账号写命令族（M8.8：accounts.* 七命令、配置生命周期、credential_refs vault） |
| M9 | [本机 Web Agent 管理台](m9-web-console.md) + [M9.2 编排写命令](m9-orchestration-write.md) + [M9.3 能力面管理视图](m9-capability-view.md) + [M9.4 Provider 管理面](m9-provider-admin.md) + [M9.5 Models 管理面](m9-models.md) + [M9.6 工作流执行 Agent](m9-workflow-agent.md) + [M9.7 插件管理面](m9-plugins.md) | — | 68.5–101 pd（34 包） | 随 v0.6.0（不另发 v0.7.0）；共享命令服务 + `/api/v1/` 接线 + 同源静态面板 + avatar 展示元数据（#659 并入）+ 编排写命令 workflows.* 与 runs.cancel/replay（#693）+ 能力面只读视图 tools.list 与管理面 skills.list/view（#697，写入不排）+ providers.* 六命令与密钥轮换（#695）+ 模型枚举与抓取 models.list/refresh（#696）+ workflow 执行 Agent 字段与四触发路径派生（#689，M9.6）+ 插件九命令与 capability 差集确认（#694，M9.7） |
| M10 | [无人值守任务自动恢复](m10-unattended-recovery.md) + [M10.1 Admin 命令自动注册](m10-admin-command-registry.md) + [M10.2 微信、QQ 与 Telegram 渠道接入](m10-channel-onboarding.md) + [M10.3 钉钉渠道](m10-dingtalk.md) + [M10.4 workflow 写命令闭环](m10-workflow-write-consistency.md) + [M10.5 Agent 模板与角色卡同层语义](m10-agent-template-semantics.md) + [M10.6 /fork 斜杠指令](m10-console-fork-command.md) | — | 74.5–115 pd（42 包） | v0.8.0；Admin 编译期文件发现、类型化 handler、域 adapter 与命令/认证/IPC/HTTP 单源（M10.1：#1010，高优先级）+ 结构化错误、持久恢复、安全动作重试、等待用户、幂等写与对账、受控重计划、故障注入门禁（#827）+ 微信 iLink 与 QQ WebSocket 两个新 Channel、Telegram Managed Bots 扫码创建、onboarding verify 与四项运行时共享前置（M10.2：#871）+ 钉钉扫码 Provider、Stream 长连接运行时、`sessionWebhook` 出站与 owner 配对码（M10.3：#873）+ workflow 写命令闭环：单文件判定同源、写后对账、禁用态与异名文件可管、`workflows.list` 四段语义（M10.4：#899）+ Agent 模板与角色卡同层：模板库独立根与治理字段、实例化统一 `agents.create`、覆盖集八项与账本审计、fork 角色技能术语（M10.5：#162）+ 控制台 `/fork` 斜杠指令：注册表新注册、白名单准入、父会话固定、直发豁免审批与异步执行（M10.6：#946） |
| M11 | [全渠道外部对话会话模型与 Agent 会话视图](m11-external-conversations.md) + [M11.2 AMF 与批量导入](m11-agent-manifest-import.md) + [M11.4 回执通道](m11-workflow-report-channel.md) + [M11.5 transcript 全文检索](m11-transcript-full-text-search.md) + [M11.6 动态压缩](m11-compaction-token-trigger.md) + [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md) + [M11.8 身份与环境注入](m11-agent-identity-prompt.md) | — | 56–92.5 pd（44 包，含 M11.3 记忆分层七包 #949 与 M11.8 身份注入三包 #1134） | v0.9.0；统一 ConversationTarget 与 Lark 群聊按 `chat_id` 隔离、群绑定独占与回复回原群、`sessions.list` 结构化来源与 `sessions.read` 发送者、平台名称缓存、零构建面板分组只读视图、契约与接入检查表回写（#923）；AMF 规范、`agents.d/` 装载与主配置节点级覆盖、原子导入与模板格式折回（M11.2，#161）；workflow 级 `report` 块、`${...}` 模板最小集、Engine 终态回执与恢复收口后按原 Run 粒度单报（M11.4，#948）；会话消息自动入 FTS5、游标驱动回填、模型侧 `session.search` 与管理面 `sessions.search`（M11.5，#950）；turn 边界按 token 阈值自动封口、首轮 usage 校准与 `compaction.token` 配置链（M11.6，#951）；无人值守 run 终态即封口：run 起始登记、终态出口挂接、小段无摘要封口与 `compaction.seal_on_run_end` 关闭开关（M11.7，#985）；M11.8：IdentityFacts 单一投影与 IdentityPrompt 纯函数、`identity.inject` 独立开关、turn system prompt 前置身份块、fork 快照共用与中英探针矩阵人工记录（#1134），E1–E10 逐项有证据，WP3 未过不得发 v0.9.0 |
| M12 | [MCP 能力面接入收尾](m12-mcp-client-wiring.md) + [M12.2 webhook 公网暴露安全加固](m12-webhook-ingress-security.md) + [M12.3 email 入站正文规范化](m12-email-inbound-normalization.md) + [M12.4 Agent 同僚发现与目标校验](m12-agent-roster-discovery.md) + [M12.5 Sebas CLI 双模命令行工具](m12-sebas-cli.md) + [M12.6 Agent 广播与系统状态通知](m12-agent-broadcast-notices.md) + [M12.7 上下文管理可插拔](m12-pluggable-context-management.md) | — | 61.5–100 pd（35 实现包；另有 1 前置设计卡不计） | v0.10.0；`mcp.servers` 配置与失败原子性、stdio/HTTP 生产实连、Manager 与 generation、Agent/workflow default-deny、撞名隔离、IPC/CLI/sebas-web 只读管理面（#1000）；M12.2：per-hook 凭据与 vault、HMAC 验签与时间窗、hmac 去全局 Bearer 并强制 Idempotency-Key、per-hook token bucket 限流、暴露告警与 metrics.hooks/审计（#1003）；M12.3：MIME 树/CTE/charset/2047 解码与正文渲染、原件 opt-in 留存（25 MiB/30 天/0600）、`message.raw` 当前会话只读取用、RFC822.SIZE 预检与丢弃可观测（#1011）；M12.4：目标存在性 config 单源、只读 `agents.list` 名册与 system prompt 紧凑名册、`tools.allow` 裁剪与 front desk 边界（#1034）；M12.5：统一走 IPC 的双模 CLI 框架（发现/参数/输出/`--jq`/退出码 0–6/`sebas ipc`）、§4.1 P0 命令树与有界 `events.subscribe`、P1 `agents.get`/`messages.send`/`agents.create` CLI、`accounts.list` 双模、SKILL.md/doctor 与独立验收（#419）；M12.6：notice 会话与广播核心、`broadcasts`/`broadcast_deliveries`、幂等与聚合回执、`notices.broadcast`/`notices.list` 与配置热更新、账号健康合并限流（#1035）；M12.7：ContextBuilder / SessionCompactor 显式扩展点、context 配置与 manifest provides 互斥、内置实现与宿主 token 预算、每轮重算与请求变换边界、规范化上下文审计/重放、插件派发与示例策略（#159） |
| M13 | [主程序自动更新与受控重启](m13-self-update.md) | — | 16–27 pd（5 包） | v0.11.0；受管安装与更新协议模型、签名清单与安全暂存、退出码 75 监督器与 ready 提交、有界回滚与 schema 兼容边界、update 命令与自动策略、Release 签名清单与验收（#1112，期子卡 #1140，工作包 #1141–#1145） |
| M4x | [插件与平台演进（并行轨）](m4x-platform.md) | — | 按卡估算 | 平台能力扩展；交互式初始化 #145 已细化 |

合计**待整体重排**（M0–M12 全程序；逐期区间见上表，M9 为 34 个实现包 68.5–101 pd，M10 为 42 个实现包 74.5–115 pd（含 M10.1 Admin 命令自动注册五包、M10.2 渠道接入九包、M10.3 钉钉六包、M10.4 写命令闭环六包、M10.5 模板语义五包与 M10.6 `/fork` 斜杠指令四包），M11 为 44 个实现包 56–92.5 pd（含 M11.2 AMF 与批量导入六包、M11.3 Agent 记忆分层七包、M11.4 回执通道五包、M11.5 transcript 全文检索六包、M11.6 动态压缩五包、M11.7 run 终态封口五包与 M11.8 身份注入三包），M12 为 35 个实现包 61.5–100 pd（含主期三包 8–14 pd、M12.2 五包 8–12.5 pd、M12.3 五包 9–15 pd、M12.4 五包 5–8 pd、M12.5 六包 10.5–15.5 pd、M12.6 六包 10–16 pd 与 M12.7 五包 11–19 pd；WP0 设计卡不计），M13 为 5 个实现包 16–27 pd（受管安装与更新协议模型、获取与暂存、监督器与受控重启、管理入口与自动策略、Release 签名清单与验收；期子卡 #1140 不计）。M5 含 M5.0-WP3 路径包 1–2 pd，M6 含 M6.5 TUI、M6.6 基准、M6.8 测试分层与 M6.9 e2e 执行面，M7 含 M7.3–M7.6 四个子期与 M7.8 TUI 渲染底座重构，M8 含 email 两包、M8.3 MCP、M8.4 命令执行、M8.5 进程视图、M8.6 对话层命令、M8.7 扫码建 Bot 与 M8.8 账号写命令族；本行不另造与逐期区间不一致的总数），逐周排期见 [B.2](../schedule/weekly.md)，依赖图见 [B.1](../schedule/dag.md)。

## 期与版本的对应

| 期 | 版本 | milestone |
|---|---|---|
| M0–M3 | v0.1.0（已发布） | 已完成，门禁结论见 [B.4–B.7](../schedule/gate-results.md) |
| M3 追加 | 待定 | `M3 · Telegram 渠道补位`（2026-11-26 由 M8 迁入，order: 3） |
| M4 | v0.2.0 | #2 v0.2.0（Fork/Join 影分身） |
| M5 | v0.3.0 | #3 v0.3.0（承诺与提醒闭环 + `~/.sebas` 路径约定） |
| M6 | v0.4.0 | #4 v0.4.0（外部日历只读镜像与重估 + TUI + 运行性能基线） |
| M7 | v0.5.0 | #5 v0.5.0（受控投影、撤销审计、TUI Agent 视图、Skill 沉淀、运行指标与网页工具） |
| M8 | v0.6.0 | M8 v0.6.0（渠道补齐 WeCom + Lark + Slack + MCP 协议支持 + 命令执行 + 进程视图 + 对话层命令 + 扫码建 Bot + 账号写命令族） |
| M9 | 随 v0.6.0（不另发 v0.7.0） | `M9 · 本机 Web Agent 管理台与展示元数据（随 v0.6.0 交付）`（order 9，track main） |
| M10 | v0.8.0 | `M10 · v0.8.0 无人值守任务自动恢复`（order 10，track main；子期 M10.1 五包高优先级 order `[10, 1, n]`，M10.6 四包 order `[10, 6, n]`） |
| M11 | v0.9.0 | `M11 · v0.9.0 全渠道外部对话会话模型与 Agent 会话视图`（order 11，track main；子期 M11.2 六包 order `[11, 2, n]`、M11.3 七包 order `[11, 3, n]`、M11.4 五包 order `[11, 4, n]`、M11.5 六包 order `[11, 5, n]`、M11.6 五包 order `[11, 6, n]`、M11.7 五包 order `[11, 7, n]`、M11.8 三包 order `[11, 8, n]`） |
| M12 | v0.10.0 | `M12 · v0.10.0 MCP 能力面接入收尾`（order 12，track main；主期三包 order `[12, 0, n]`、M12.2 五包 order `[12, 2, n]`、M12.3 五包 order `[12, 3, n]`、M12.4 五包 order `[12, 4, n]`、M12.5 六实现包 order `[12, 5, n]`；WP0 kind:design 不计实现包；M12.6 六包 order `[12, 6, n]`、M12.7 五包 order `[12, 7, n]`） |
| M13 | v0.11.0 | `M13 · v0.11.0 主程序自动更新与受控重启`（order 13，track main；五包 order `[13, 0, n]`） |
