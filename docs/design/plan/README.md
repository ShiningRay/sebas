# development-plan 分册索引

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md)

`development-plan.md` 原为 1051 行单文件，2026-11-20 按 A–E 节拆到本目录。**节编号未变**——`B.3`、`B.9.2` 这类引用仍然成立，只是内容落在下列文件中。

## 0 与 A 节：WBS 工作包分解

| 文件 | 内容 |
|---|---|
| [00-baseline.md](00-baseline.md) | 0. 输入与证据基线：输入文档、事实锚、估算口径、证据标注纪律 |
| [wbs/README.md](wbs/README.md) | A. WBS 总览：期表（M0–M13）、期与版本对应、拆包依据 |

各期分册（一期一文件，含全部 `M*-WP*` 包）：

- [wbs/m0-mvp.md](wbs/m0-mvp.md) · [wbs/m1-multi-account.md](wbs/m1-multi-account.md) · [wbs/m2-orchestration.md](wbs/m2-orchestration.md)
- [wbs/m3-collab-plugins.md](wbs/m3-collab-plugins.md) · [wbs/m4-fork-join.md](wbs/m4-fork-join.md) · [wbs/m4x-platform.md](wbs/m4x-platform.md)
- [wbs/m5-commitments.md](wbs/m5-commitments.md) · [wbs/m5-lessons.md](wbs/m5-lessons.md) · [wbs/m6-calendar-mirror.md](wbs/m6-calendar-mirror.md)
- [wbs/m6-runtime-benchmark.md](wbs/m6-runtime-benchmark.md) · [wbs/m6-fork-join-lifecycle.md](wbs/m6-fork-join-lifecycle.md)
- [wbs/m7-projection.md](wbs/m7-projection.md) · [wbs/m8-channels.md](wbs/m8-channels.md) · [wbs/m9-web-console.md](wbs/m9-web-console.md)
- [wbs/m10-unattended-recovery.md](wbs/m10-unattended-recovery.md) · M10 无人值守任务自动恢复（#827，7 包 16–24 pd）
- [wbs/m10-admin-command-registry.md](wbs/m10-admin-command-registry.md) · M10.1 Admin 命令自动注册：编译期文件发现、类型化 handler、域 adapter 与 IPC / HTTP 单源（#1010，5 包 9–14.5 pd，高优先级 `[10,1,n]`）
- [wbs/m10-channel-onboarding.md](wbs/m10-channel-onboarding.md) · M10.2 微信、QQ 与 Telegram 渠道接入（#871，9 包 25–38.5 pd）
- [wbs/m10-dingtalk.md](wbs/m10-dingtalk.md) · M10.3 钉钉渠道：扫码创建机器人与 Stream Mode 运行时（#873，6 包 13–21 pd）
- [wbs/m10-workflow-write-consistency.md](wbs/m10-workflow-write-consistency.md) · M10.4 workflow 写命令闭环：校验同源、写后对账与文件可管（#899，6 包 3.5–5 pd）
- [wbs/m10-agent-template-semantics.md](wbs/m10-agent-template-semantics.md) · M10.5 Agent 模板与角色卡同层语义：模板库、实例化契约与治理（#162，5 包 4–6 pd）
- [wbs/m10-console-fork-command.md](wbs/m10-console-fork-command.md) · M10.6 控制台 /fork 斜杠指令：对话层命令直发 fork——注册表新注册、白名单准入、父会话固定、直发豁免审批、spawn 异步执行（#946，4 包 4–6 pd）
- [wbs/m11-external-conversations.md](wbs/m11-external-conversations.md) · M11 全渠道外部对话会话模型与 Agent 会话视图：对话目标隔离、来源元数据与前端展示（#923，7 包 9.5–16 pd）
- [wbs/m11-agent-manifest-import.md](wbs/m11-agent-manifest-import.md) · M11.2 Agent Manifest Format（AMF）与批量导入通路：格式标准、`agents.d` 装载与主配置节点级覆盖、原子导入与模板格式折回（#161，6 包 9.5–16 pd）
- [wbs/m11-agent-memory-layers.md](wbs/m11-agent-memory-layers.md) · M11.3 Agent 记忆分层落地：五层 Markdown 读写、巩固流程与启动注入（#949，7 包 11–18 pd）
- [wbs/m11-workflow-report-channel.md](wbs/m11-workflow-report-channel.md) · M11.4 workflow 运行回执通道：cron/webhook run 终态可配置回报出口——`report` 块、`${...}` 模板最小集、有活动恢复记录时暂缓而收口后按原 Run 粒度单报（#948，5 包 4–6 pd）
- [wbs/m11-transcript-full-text-search.md](wbs/m11-transcript-full-text-search.md) · M11.5 transcript 全文检索：会话消息自动入 FTS5 与存量回填——CJK 单字预切分、游标驱动索引器、模型侧 `session.search` 限本会话与管理面 `sessions.search`（#950，6 包 9.5–15 pd）
- [wbs/m11-compaction-token-trigger.md](wbs/m11-compaction-token-trigger.md) · M11.6 compaction 触发补全：接近上下文上限的动态压缩——turn 边界按 token 阈值封口、首轮 usage 校准与 `compaction.token` 配置链（#951，5 包 7–11.5 pd）
- [wbs/m11-compaction-run-terminal-seal.md](wbs/m11-compaction-run-terminal-seal.md) · M11.7 compaction 触发补全：无人值守 run 终态即封口——run 起始登记与 agent 口径、终态出口挂接、小段无摘要封口与 `compaction.seal_on_run_end` 关闭开关（#985，3 卡 3.5–6.5 pd：WP1 #993 + WP2 任务包 #1213 + WP4 任务包 #1214）
- [wbs/m12-mcp-client-wiring.md](wbs/m12-mcp-client-wiring.md) · M12 MCP 能力面接入收尾：`mcp.servers`、双 transport 生产装配、default-deny 与 generation、IPC/CLI/sebas-web 只读管理面（#1000，3 包 8–14 pd）
- [wbs/m12-webhook-ingress-security.md](wbs/m12-webhook-ingress-security.md) · M12.2 webhook 公网暴露安全加固：per-hook 凭据、HMAC 验签与防重放、per-hook 限流、告警与 `metrics.hooks`（#1003，5 包 8–12.5 pd）
- [wbs/m12-email-inbound-normalization.md](wbs/m12-email-inbound-normalization.md) · M12.3 email 入站正文规范化：MIME 解码与正文渲染、原件 opt-in 留存、`message.raw` 当前会话只读取用、体积预检与丢弃可观测（#1011，5 包 9–15 pd）
- [wbs/m12-agent-roster-discovery.md](wbs/m12-agent-roster-discovery.md) · M12.4 Agent 同僚发现与目标校验：配置真值目标校验、只读 `agents.list` 名册与 system prompt 紧凑名册（#1034，5 包 5–8 pd）
- [wbs/m12-sebas-cli.md](wbs/m12-sebas-cli.md) · M12.5 Sebas CLI 双模命令行工具：配置发现、IPC 复用、isatty/JSON/pretty/jq 输出、0–6 退出码、P0 命令树、P1 缺口与 SKILL.md/doctor（#419，6 实现包 10.5–15.5 pd；前置设计卡 #1054 不计）
- [wbs/m12-agent-broadcast-notices.md](wbs/m12-agent-broadcast-notices.md) · M12.6 Agent 广播与系统状态通知：notice 会话、账号健康事件源、broadcast_id 幂等与逐目标聚合回执（#1035，6 包 10–16 pd）
- [wbs/m13-self-update.md](wbs/m13-self-update.md) · M13 主程序自动更新与受控重启：受管安装与更新协议模型、签名清单与安全暂存、退出码 75 监督器、ready 提交与有界回滚、update 命令与自动策略、Release 签名清单与验收（#1112，5 包 16–27 pd）
- [wbs/m13-context-inspector.md](wbs/m13-context-inspector.md) · M13.1 上下文检查器：preview 零副作用重建与 token 预检、observed 内存快照与插件链只读 trace、sessions.context 强制鉴权与 wire 投影（#1254，3 包 5–7.5 pd）
- [wbs/m13-workflow-agent-turn.md](wbs/m13-workflow-agent-turn.md) · M13.2 workflow agent.turn 回合原语：DSL 白名单与参数闭集、回合归属会话派生、Engine runner/会话锁桥接、Gateway keyed 串行回合执行器与 report `${run.reply}`（#1246，5 包 8–12 pd）
- [wbs/m13-thinking-config.md](wbs/m13-thinking-config.md) · M13.3 LLM 思考开关与强度配置：ThinkingConfig 与 Loader 校验、请求级 ThinkingOptions 与 Provider 签名、逐候选 wire 映射与安全降级、Anthropic max_tokens 联动、主 turn / fork 接线与旁路隔离、管理面与独立验收（#1244，3 包 6–9 pd）
- [wbs/m13-file-tools.md](wbs/m13-file-tools.md) · M13.4 原生文件工具：file.list / file.read / file.search / file.edit 的共享路径策略、有界输出、精确替换、FileWrite 台账与独立验收（#1288，4 包 8–12 pd）
- [wbs/m13-sse-subscribe-trigger.md](wbs/m13-sse-subscribe-trigger.md) · M13.5 SSE 订阅触发器：`trigger.type: sse` 与 `TriggerSse` 校验、SseParser / SseSubscriber、`trigger_cursors` 与 admission 接线、凭据 CLI 与对账重载、`agent.turn` `input` 键、端到端验收（#1314，5 包 6.5–9.5 pd）
- [wbs/m13-file-tail-trigger.md](wbs/m13-file-tail-trigger.md) · M13.6 文件 tail 触发器：`trigger.type: file` 与 `TriggerTail` 校验、`triggers.file_roots` 路径策略、TailFollower、`tail_loop` 与 admission 接线、端到端验收（#1313，4 包 4.5–6 pd）
- [wbs/m11-agent-identity-prompt.md](wbs/m11-agent-identity-prompt.md) · M11.8 Agent 身份与运行环境注入：IdentityFacts 单一投影与 IdentityPrompt 纯函数、identity.inject 独立开关、turn system prompt 前置身份块、fork 快照共用与身份探针验收（#1134，2 卡 2–3.5 pd：WP1 任务包 #1215 + WP3 #1150）
- [wbs/m12-pluggable-context-management.md](wbs/m12-pluggable-context-management.md) · M12.7 上下文管理可插拔：ContextBuilder 与 SessionCompactor 显式扩展点、context 配置与 manifest provides 互斥、内置实现与宿主 token 预算、每轮重算与请求变换边界、规范化上下文审计/重放、插件派发与示例策略（#159，5 包 11–19 pd）
- [wbs/m12-compaction-observability.md](wbs/m12-compaction-observability.md) · M12.8 compaction 可观测性：Store 成功分支统一封口 info、/new 合并、LLMCompactor 成功日志、IdleSealer scan debug 与 sessions.list 的 sealed_segment_count/last_sealed_at（#1081，3 包 1.5–3 pd）
- [wbs/m12-agent-config-self-view.md](wbs/m12-agent-config-self-view.md) · M12.9 Agent 配置自省：脱敏自身生效配置只读视图 config.view_self——四分区字段闭集与来源层、复用 ProvidersView/ToolsView 口径、tools.allow 与前台只读裁剪、读调用审计（写入另案）（#1131，3 包 2.5–4 pd）
- [wbs/m12-session-segment-view.md](wbs/m12-session-segment-view.md) · M12.10 web 会话历史段视图（主仓侧）：sessions.segments 命令与 sessions.read segment_seq 夹取、68 条 manifest 基线、SessionArchive v2 信封与 v1 兼容回放、sebas-web 跨仓回链（#1080，3 包 4–6.5 pd）

## B 节：排期与门禁

| 节 | 文件 | 内容 |
|---|---|---|
| B | [schedule/README.md](schedule/README.md) | 本节入口 |
| B.1 | [schedule/dag.md](schedule/dag.md) | 依赖 DAG（无环）、三条跨期长边 |
| B.2 | [schedule/weekly.md](schedule/weekly.md) | 逐周排期（下限/上限双口径）、周号口径 |
| B.3 | [schedule/gates.md](schedule/gates.md) + [M13 分册](schedule/gates-m13.md) | 里程碑门禁五项、两条硬约束、Go/No-Go、子门禁效力；M13 主期与子期开工闸见分册 |
| B.4–B.7 | [schedule/gate-results.md](schedule/gate-results.md) | M0–M3 门禁结论 |
| B.8 | [schedule/m4.md](schedule/m4.md) | M4 期排期与执行分块 |
| B.9 | [schedule/m5-m7.md](schedule/m5-m7.md) | M5–M7 期排期、周块表、算术自查、版本计划与 milestone 口径 |

## C–E 节

| 节 | 文件 | 内容 |
|---|---|---|
| C | [first-iteration.md](first-iteration.md) | 首迭代执行计划（W1–W2）逐块任务与验证 |
| D | [coverage.md](coverage.md) + [coverage-proposals.md](coverage-proposals.md) + [coverage-proposals-m12.md](coverage-proposals-m12.md) + [coverage-proposals-m13.md](coverage-proposals-m13.md) + [coverage-proposals-m11-8.md](coverage-proposals-m11-8.md) | 覆盖矩阵（16 章→WP）与开放问题 1–10；提案 §→WP 映射分四册（主册 D.1.2–D.1.29，M12 册 D.1.30–D.1.36 + D.1.39–D.1.42，M13 册 D.1.37、D.1.43–D.1.48，M11.8 册 D.1.38） |
| E | [risks.md](risks.md) | 外部依赖与实测风险 1–42 与前置冒烟 |

## 维护约定

- 新增工作包写进对应期分册，并在 [wbs/README.md](wbs/README.md) 的期表里更新估时与行数。
- 新增排期/门禁内容写进 `schedule/` 对应节；不要回填到主文件。
- 引用一律用节号（`B.3`）或文件路径，不用行号。
