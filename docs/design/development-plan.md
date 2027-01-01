# Seneschal 开发计划（WBS · 排期 · 门禁 · 首迭代）

> 文档职责：回答「怎么建」——M0-M13 工作包分解（WBS）、依赖与排期、里程碑门禁、首迭代逐任务执行清单、覆盖自查与前置风险。
> **2026-11-20 拆分**：原 1051 行单文件按 A–E 节拆入 [plan/](plan/README.md)，本文件保留为总览与索引。各节标题编号未变（`B.3`、`B.9.2` 等仍可直接引用）。
> 不负责什么：「是什么与怎么设计」见 [design.md](design.md) 与 [spec/](spec/README.md)；本文件不重复设计论证，所有模块语义、机制选型、来源依据以 design.md 为准。
> 与 design.md 的关系：本计划 `M*-WP*` 工作包编号引用 design.md §13 目录结构与 §14 路线图验收条目；若实现中范围变化，须回写 design.md 对应章节。格式惯例沿用 Tessell 仓库已验收的 `plan.md`（B 节 WBS）与 `plan-execution.md`（D 节执行分块）。

---

## 规模与版本一览

| 期 | 版本 | 估时 | 包数 | 文件 |
|---|---|---|---|---|
| M0 MVP | v0.1.0（已发布） | 17–25 pd | 9 | [plan/wbs/m0-mvp.md](plan/wbs/m0-mvp.md) |
| M1 多账号+热更新 | v0.1.0（已发布） | 19.5–30 pd | 9 | [plan/wbs/m1-multi-account.md](plan/wbs/m1-multi-account.md) |
| M2 编排完备 | v0.1.0（已发布） | 12.5–19 pd | 6 | [plan/wbs/m2-orchestration.md](plan/wbs/m2-orchestration.md) |
| M3 协作+插件层 | v0.1.0（已发布） | 15–24 pd（+3.5–5 追加） | 6（+2 追加） | [plan/wbs/m3-collab-plugins.md](plan/wbs/m3-collab-plugins.md) |
| M4 Fork/Join 影分身 | v0.2.0 | 27.5–44.5 pd | 18 | [plan/wbs/m4-fork-join.md](plan/wbs/m4-fork-join.md) |
| M5 承诺与提醒闭环 + Lesson 经验档案 | v0.3.0 | 27–44 pd | 20 | [plan/wbs/m5-commitments.md](plan/wbs/m5-commitments.md) + [M5.5](plan/wbs/m5-lessons.md) |
| M6 外部日历只读镜像 + 对话式 TUI + 运行性能基线 + 分身归档 | v0.4.0 | 36.5–64 pd | 27 | [plan/wbs/m6-calendar-mirror.md](plan/wbs/m6-calendar-mirror.md) + [M6.6](plan/wbs/m6-runtime-benchmark.md) + [M6.7](plan/wbs/m6-fork-join-lifecycle.md) |
| M7 受控投影、撤销审计、TUI Agent、Skill 沉淀、运行指标与网页工具 | v0.5.0 | 31–50.5 pd | 25 | [plan/wbs/m7-projection.md](plan/wbs/m7-projection.md) |
| M8 渠道补齐、MCP、命令执行、进程视图、扫码建 Bot 与账号写命令族 | v0.6.0 | 82–134 pd | 44 | [plan/wbs/m8-channels.md](plan/wbs/m8-channels.md) + [M8.3](plan/wbs/m8-mcp.md) + [M8.4](plan/wbs/m8-command.md) + [M8.5](plan/wbs/m8-processes.md) + [M8.6](plan/wbs/m8-commandset.md) + [M8.7](plan/wbs/m8-onboarding.md) + [M8.8](plan/wbs/m8-accounts-admin.md) |
| M9 本机 Web Agent 管理台、展示元数据、编排写命令、能力面、Provider、Models、工作流执行 Agent 与插件管理面 | v0.6.0（随发，不另发 v0.7.0） | 68.5–101 pd | 34 | [plan/wbs/m9-web-console.md](plan/wbs/m9-web-console.md) + [M9.2](plan/wbs/m9-orchestration-write.md) + [M9.3](plan/wbs/m9-capability-view.md) + [M9.4](plan/wbs/m9-provider-admin.md) + [M9.5](plan/wbs/m9-models.md) + [M9.6](plan/wbs/m9-workflow-agent.md) + [M9.7](plan/wbs/m9-plugins.md)（M9.0 设计卡不计入 pd） |
| M10 无人值守任务自动恢复、Admin 命令自动注册、渠道接入、写命令闭环、Agent 模板语义与 /fork 斜杠指令 | v0.8.0 | 74.5–115 pd | 42 | [plan/wbs/m10-unattended-recovery.md](plan/wbs/m10-unattended-recovery.md) + [M10.1](plan/wbs/m10-admin-command-registry.md) + [M10.2](plan/wbs/m10-channel-onboarding.md) + [M10.3](plan/wbs/m10-dingtalk.md) + [M10.4](plan/wbs/m10-workflow-write-consistency.md) + [M10.5](plan/wbs/m10-agent-template-semantics.md) + [M10.6](plan/wbs/m10-console-fork-command.md) |
| M11 全渠道外部对话会话模型与 Agent 会话视图、AMF 与批量导入、Agent 记忆分层（M11.3）、workflow 运行回执通道、transcript 全文检索、接近上下文上限的动态压缩与无人值守 run 终态封口、Agent 身份与运行环境注入（M11.8） | v0.9.0 | 56–92.5 pd | 41 | [plan/wbs/m11-external-conversations.md](plan/wbs/m11-external-conversations.md) + [M11.2](plan/wbs/m11-agent-manifest-import.md) + [M11.3](plan/wbs/m11-agent-memory-layers.md) + [M11.4](plan/wbs/m11-workflow-report-channel.md) + [M11.5](plan/wbs/m11-transcript-full-text-search.md) + [M11.6](plan/wbs/m11-compaction-token-trigger.md) + [M11.7](plan/wbs/m11-compaction-run-terminal-seal.md) + [M11.8](plan/wbs/m11-agent-identity-prompt.md) |
| M12 MCP 能力面接入收尾、webhook 公网暴露安全加固、email 入站正文规范化、Agent 同僚发现与目标校验、Sebas CLI 双模命令行工具、Agent 广播与系统状态通知、上下文管理可插拔（M12.7）、compaction 可观测性（M12.8）、Agent 配置自省（M12.9）、web 会话历史段视图（M12.10） | v0.10.0 | 69.5–113.5 pd | 44 | [plan/wbs/m12-mcp-client-wiring.md](plan/wbs/m12-mcp-client-wiring.md) + [M12.2 webhook 安全](plan/wbs/m12-webhook-ingress-security.md) + [M12.3 email 入站规范化](plan/wbs/m12-email-inbound-normalization.md) + [M12.4 Agent 同僚发现与目标校验](plan/wbs/m12-agent-roster-discovery.md) + [M12.5 Sebas CLI](plan/wbs/m12-sebas-cli.md) + [M12.6 Agent 广播与系统状态通知](plan/wbs/m12-agent-broadcast-notices.md) + [M12.7](plan/wbs/m12-pluggable-context-management.md) + [M12.8](plan/wbs/m12-compaction-observability.md) + [M12.9](plan/wbs/m12-agent-config-self-view.md) + [M12.10](plan/wbs/m12-session-segment-view.md) |
| M13 主程序自动更新与受控重启（版本化受管安装、签名清单、退出码 75 监督器、ready 提交与有界回滚）+ M13.1 上下文检查器 + M13.2 workflow agent.turn 回合原语 + M13.3 LLM 思考开关与强度配置 + M13.4 原生文件工具 + M13.5 SSE 订阅触发器 + M13.6 文件 tail 触发器 | v0.11.0 | 54–83 pd | 29 | [plan/wbs/m13-self-update.md](plan/wbs/m13-self-update.md) + [M13.1](plan/wbs/m13-context-inspector.md) + [M13.2](plan/wbs/m13-workflow-agent-turn.md) + [M13.3](plan/wbs/m13-thinking-config.md) + [M13.4](plan/wbs/m13-file-tools.md) + [M13.5](plan/wbs/m13-sse-subscribe-trigger.md) + [M13.6](plan/wbs/m13-file-tail-trigger.md) |
| **合计 M0–M13** | — | **592.5–938.5 pd** | **356** | 118.5–187.7 周（592.5/5=118.5、938.5/5=187.7），M5.5/M6.5/M6.6/M6.7/M7.3–M7.6/M8.3–M8.8、M9、M10（含 M10.1–M10.6）、M11（含 M11.8）、M12（含 M12.2、M12.3、M12.4、M12.5、M12.6、M12.7、M12.8、M12.9、M12.10）与 M13（含 M13.1、M13.2、M13.3、M13.4、M13.5、M13.6）已纳入单人串行口径，见 B.2 |

> **2026-11-26 范围调整**（Maintainer 裁决）：Telegram 相关任务由 M8 迁入 M3（M3-WP7/WP8 追加包 **3.5–5 pd**，未开工；提案 §4.2 的「调度器 failed 批次重试扩展」无估时无 issue，不计入）；企业微信、飞书相关功能与任务由 M1 欠账迁入 M8（M8.1-WP2–WP4，10–16 pd），M8 另含 WP1 扩展点定稿与 Slack WP5。
>
> **2026-11-27 范围调整**（Maintainer 裁决）：M6 追加 M6.5「对话式 TUI」7 包 **6–9 pd**（提案 [tui-conversational-console.md](proposals/tui-conversational-console.md)）；M6 期名扩为「外部日历只读镜像与重估 + 对话式 TUI」。
>
> **2026-11-30 范围调整**（Maintainer 裁决）：M6 追加 M6.6「运行性能基线」7 包 **8–16 pd**（#349、#351–#357）；后续恢复、容量扫描、fork/join 为 #86 发版前置。契约 [runtime-benchmark.md](proposals/runtime-benchmark.md)。
>
> **2026-11-30 第二次范围调整**（Maintainer 裁决）：M5 追加 M5.5「Lesson 经验档案与规则固化」4 包 **4–6 pd**（#366）；四包随 v0.3.0，发版 tag 移到 WP4 完成后。契约 [lesson-experience-archive.md](proposals/lesson-experience-archive.md)。
>
> **2026-12-02 范围调整**（Maintainer 裁决）：M7 追加 M7.3「TUI Agent 视图与团队管理」6 包 **4–6.5 pd**（#417、#428–#434）；M7 扩为 10 包 / 10–16.5 pd，v0.5.0 发版等 M7.3 验收。契约 [tui-agent-view.md](proposals/tui-agent-view.md)。
>
> **2026-12-02 第二次范围调整**（Maintainer 裁决）：M7 追加 M7.4「Skill 沉淀闭环」5 包 **8.5–13.5 pd**（#441、#442–#447）；M7 扩为 15 包 / 18.5–30 pd，v0.5.0 发版等 M7.4 五包验收。契约 [skill-sedimentation.md](proposals/skill-sedimentation.md)。
>
> **2026-12-02 M8 范围调整**（Maintainer 裁决）：MCP Proposal #456 accepted-design，新增 M8.3 九包 **24–40 pd**；M8 扩为 19 包 / **44–73.5 pd**，v0.6.0 发版须等 M8.3 全部验收。
>
> **2026-12-02 M7.5 范围调整**（Maintainer 裁决）：TUI 实时运行指标 Proposal #449 accepted-design，新增 M7.5 五包 **6–9.5 pd**（#451–#455，期子卡 #450）；M7 扩为 20 包 / 24.5–39.5 pd，v0.5.0 发版须等 M7.5 全部验收。契约 [tui-runtime-metrics.md](proposals/tui-runtime-metrics.md)。
>
> **2026-12-03 M7.6 范围调整**（Maintainer 裁决）：网页搜索与正文抓取 Proposal #458 accepted-design，新增 M7.6 五包 **6.5–11 pd**（#480–#484，期子卡 #479）；M7 扩为 25 包 / 31–50.5 pd，不压缩既有范围。契约 [web-search-fetch.md](proposals/web-search-fetch.md)。
>
> **2026-12-03 M8.4 范围调整**（Maintainer 裁决）：本地命令执行 Proposal #493 accepted-design（Q1=B argv + shell 双模、Q2–Q6 取 A），新增 M8.4 四包 **9–14 pd**（期子卡与工作包见 [m8-command.md](plan/wbs/m8-command.md)）；M8 扩为 23 包 / 53–87.5 pd，v0.6.0 发版须等 M8.4 全部验收。契约 [command-execution.md](proposals/command-execution.md)。
>
> **2026-12-10 M8.6 范围调整**（Maintainer 裁决）：对话层斜杠命令集 Proposal #622 accepted-design，新增 M8.6 五包 **5.5–8 pd**（期子卡与工作包见 [m8-commandset.md](plan/wbs/m8-commandset.md)）；M8 扩为 34 包 / 66.5–107.5 pd（同时并入 2026-12-07 的 M8.5 六包 8–12 pd），v0.6.0 发版须等 M8.6 全部验收。契约 [chat-slash-commands.md](proposals/chat-slash-commands.md)。
>
> **2026-12-15 M8.7 范围调整**（Maintainer 裁决）：渠道扫码建 Bot Proposal #817 accepted-design（Q1=A 首期只做飞书 + 企微、Q2=B setup 与 `accounts create --qr` 同期、Q3=A 新增 `bot_id` 并保留 `corpid` 读回退、Q4=A 默认只允许扫码者单聊、Q5=A wecom 向导缺陷单独开 #818），新增 M8.7 五包 **7.5–12.5 pd**（期子卡 #819，工作包 #820–#825）；M8 扩为 39 包 / 74–120 pd，v0.6.0 发版须等 M8.7 全部验收。契约 [channel-qr-onboarding.md](proposals/channel-qr-onboarding.md)。
>
> **2026-12-16 M8.8 范围调整**（Maintainer 裁决）：账号写命令族 Proposal #692 accepted-design（Q1–Q6 取 A；O2 用 `credential_refs` 与存量明文显式同事务迁移、O3 source-only rotate、O4 显式待补凭据状态、O5 delete 不自动清 vault；Q1 双键缺陷独立开 #844），新增 M8.8 五包 **8–14 pd**（期子卡 #845，工作包 #846–#850）；M8 扩为 44 包 / 82–134 pd，v0.6.0 发版须等 M8.8 全部验收。契约 [accounts-admin-write.md](proposals/accounts-admin-write.md)。
>
> **2026-12-11 M9 入排**（Maintainer 裁决）：Web 管理台 Proposal #650 与 avatar #659 accepted-design，M9 定稿 8 个实现包 **23–33.5 pd**（期子卡 #676，工作包 #677–#683，设计卡 #675 不计 pd）；M9 期名「本机 Web Agent 管理台与展示元数据」，v0.7.0 发版须等 M9 清零。契约 [web-agent-console.md](proposals/web-agent-console.md)。（当日晚 M9.2 并入后为 12 包 / 32.5–47.5 pd，见下条。）
>
> **2026-12-11 M9.2 入排**（Maintainer 裁决）：编排写命令 Proposal [#693](https://github.com/ShiningRay/sebas/issues/693) accepted-design（Q1–Q6 取候选 A），新增 M9.2 四包 **9.5–14 pd**（期子卡与工作包见 [m9-orchestration-write.md](plan/wbs/m9-orchestration-write.md)）；M9 扩为 12 包 / 32.5–47.5 pd，v0.7.0 发版须等 M9.2 全部验收。契约 [orchestration-write-commands.md](proposals/orchestration-write-commands.md)。
>
> **2026-12-11 M9.3 入排**（Maintainer 裁决）：能力面管理视图 Proposal [#697](https://github.com/ShiningRay/sebas/issues/697) accepted-design（Q1–Q4 取候选 A；生效面取 turn 期真值，首期只读，`tools.allow.update` 另立提案），新增 M9.3 四包 **6.5–9.5 pd**（期子卡与工作包见 [m9-capability-view.md](plan/wbs/m9-capability-view.md)）；M9 扩为 16 包 / 39–57 pd。契约 [capability-admin-view.md](proposals/capability-admin-view.md)。
> **2026-12-11 M9.4 入排**（Maintainer 裁决）：Provider 管理面 Proposal [#695](https://github.com/ShiningRay/sebas/issues/695) accepted-design（Q1–Q4 取 A：§9.2 增行、base_url 命令侧强制、delete 被引用拒绝、update 禁改 protocol），新增 M9.4 四包 **7–10 pd**（期子卡与工作包见 [m9-provider-admin.md](plan/wbs/m9-provider-admin.md)）；M9 扩为 20 包 / 46–67 pd。契约 [provider-admin.md](proposals/provider-admin.md)。
> **2026-12-11 M9.5 入排**（Maintainer 裁决）：Models 管理面 Proposal [#696](https://github.com/ShiningRay/sebas/issues/696) accepted-design（Q1–Q5 取 A：§9.2 增 models 域、软警告不硬校验、协议级分派失败即失败、两命令均 token 认证 TTL 600s、不过滤非对话模型），新增 M9.5 四包 **6.5–9.5 pd**（期子卡与工作包见 [m9-models.md](plan/wbs/m9-models.md)）；M9 扩为 24 包 / 52.5–76.5 pd。契约 [models-admin.md](proposals/models-admin.md)。

> **2026-12-11 M9.6 入排**（Maintainer 裁决）：工作流执行 Agent Proposal [#689](https://github.com/ShiningRay/sebas/issues/689) accepted-design（Q1 顶层 `agent : String?`；Q2 未知 agent 装载拒绝；Q3 hook 键不迁移；Q4 四路径同派生、唯一派生点 `Engine#ctx_session_for`；Q5 首期不做 workflow→agent 白名单，安全基线＝agent 自身 `tools.allow`），新增 M9.6 五包 **7.5–11.5 pd**（子卡见 [m9-workflow-agent.md](plan/wbs/m9-workflow-agent.md)）；M9 扩为 29 包 / 60–88 pd。契约 [workflow-exec-agent.md](proposals/workflow-exec-agent.md)。
> **2026-12-11 M9.7 入排**（Maintainer 裁决）：插件管理面 Proposal [#694](https://github.com/ShiningRay/sebas/issues/694) accepted-design（Q1 disable 不 fail-closed、只回执引用；Q2 新增 `capability_diff` 由服务端比对清单；Q3 写命令鉴权随 #675；Q4 rollback 按 spec 两版口径），新增 M9.7 五包 **8.5–13 pd**（子卡见 [m9-plugins.md](plan/wbs/m9-plugins.md)）；M9 扩为 34 包 / 68.5–101 pd。契约 [plugins-admin.md](proposals/plugins-admin.md)。
>
> **2026-12-15 M10 入排**（Maintainer 裁决）：无人值守任务自动恢复 Proposal [#827](https://github.com/ShiningRay/sebas/issues/827) accepted-design（Q7=C 安全错误默认恢复、Q5=A 目标等待用户、Q4=A 不开放等待审批，其余按研判建议复用现有基座），新建 M10 七包 **16–24 pd**（期父卡 #828，工作包 #829–#835）；不改变当前 active 主线，v0.8.0 发版须等 M10 清零。契约 [unattended-recovery.md](proposals/unattended-recovery.md)。
>
> **2026-12-21 M10.1 高优先级入排**（Maintainer 指令「通过 #1010 排M10，优先级高」）：Admin 命令自动注册 Proposal [#1010](https://github.com/ShiningRay/sebas/issues/1010) accepted-design，新增五包 **9–14.5 pd**（期子卡 #1019，工作包 #1020–#1024）；编译期文件发现统一命令、认证、IPC 与 HTTP 路由，Automation order `[10,1,n]` 排在 M10.2–M10.6 之前。M10 扩为 42 包 / 74.5–115 pd，不改变 active 主线，v0.8.0 发版须等 M10 清零。契约 [admin-command-auto-registry.md](proposals/admin-command-auto-registry.md)。
>
> **2026-12-19 M10.2 入排**（Maintainer 裁决）：微信、QQ 与 Telegram 渠道 Proposal [#871](https://github.com/ShiningRay/sebas/issues/871) accepted-design（§12 十二项全取研判建议项：Q2 未获书面许可前只交付 QQ 手工凭据与创建指引，Q9 自托管 manager bot，Q12 Telegram 扫码要求 gateway 运行），新增子期 M10.2 九包 **25–38.5 pd**（期子卡 #874，工作包 #875–#883）；M10 扩为 16 包 / 41–62.5 pd，现有 M10-WP1–WP7 与 M10 标题不动，不改变当前 active 主线，v0.8.0 发版须等 M10 清零。契约 [weixin-qqbot-telegram-channel-onboarding.md](proposals/weixin-qqbot-telegram-channel-onboarding.md)。
>
> **2026-12-19 M10.3 入排**（Maintainer 指令「通过 #873，排 M10」）：钉钉渠道 Proposal [#873](https://github.com/ShiningRay/sebas/issues/873) accepted-design（Q1–Q10 取提案所列建议项：`source=sebas` 落默认托管页、一次性配对码绑定本人、仅 Stream Mode；研判提请逐项拍板的 Q1、Q3、Q9 未经 Maintainer 逐项指定），新增子期 M10.3 六包 **13–21 pd**（期子卡 #886，工作包 #887–#892；WP1 / WP2 / WP3 分别以 M10.2 的 #875 / #876 / #878 为原生前置）；M10 扩为 22 包 / 54–83.5 pd，现有卡名与 M10 标题不动，不改变当前 active 主线，v0.8.0 发版须等 M10 清零。契约 [dingtalk-channel-onboarding.md](proposals/dingtalk-channel-onboarding.md)。
>
> **2026-12-19 M10.4 入排**（Maintainer 指令「通过 #899，排 M10」）：workflow 写命令闭环 Proposal
> [#899](https://github.com/ShiningRay/sebas/issues/899) accepted-design（Q1–Q6 取提案所列建议项，六项未经
> Maintainer 逐项指定），新增子期 M10.4 六包 **3.5–5 pd**（期子卡 #903，工作包 #904–#909；
> 修 M9.2 写命令落地后的八处回执与装载不一致）；M10 扩为 28 包 / 57.5–88.5 pd，现有卡名与 M10 标题不动，
> 不改变当前 active 主线，v0.8.0 发版须等 M10 清零。契约 [workflow-write-consistency.md](proposals/workflow-write-consistency.md)。
>
> **2026-12-19 M10.5 入排**（Maintainer 指令「按模型 B：模板 = 角色卡（同层）设计，排 M10」）：
> Agent Template 语义与治理 Proposal [#162](https://github.com/ShiningRay/sebas/issues/162) accepted-design
> （Q1=B 模型 B 为 Maintainer 指定；Q2–Q9 取提案建议项，八项未经逐项指定），新增子期 M10.5 五包
> **4–6 pd**（期子卡 #915，工作包 #916–#920；模板库独立根与治理字段、实例化统一 `agents.create`、
> SKILL.md `role:` 标签改称「fork 角色技能」）；M10 扩为 33 包 / 61.5–94.5 pd，现有卡名与 M10 标题不动，
> 不改变当前 active 主线，v0.8.0 发版须等 M10 清零。契约 [agent-template-semantics.md](proposals/agent-template-semantics.md)。
>
> **2026-12-20 M10.6 入排**（Maintainer 指令「通过 #946 排 M10」）：
> 控制台 /fork 斜杠指令 Proposal [#946](https://github.com/ShiningRay/sebas/issues/946) accepted-design
> （研判 Q1–Q6 取勾选项，Q2 与 Q3 未取研判推荐项），新增子期 M10.6 四包 **4–6 pd**（期子卡 #986，工作包 #987–#990；
> 注册与参数解析、fork_id 前移、白名单准入、会话态闸与异步派发、文档回写、独立验收）；
> 直发豁免审批（Q3=C）、父会话固定当前会话（Q2=B）、spawn 异步执行（Q6=A）；
> M10 扩为 37 包 / 65.5–100.5 pd，现有卡名与 M10 标题不动，不改变当前 active 主线，v0.8.0 发版须等 M10 清零。
> 契约 [console-fork-command.md](proposals/console-fork-command.md)。
>
> **2026-12-19 M9 收尾调整**（Maintainer 裁决）：M9 七个子期 34 包已全部交付，成果已随 v0.6.0 发布
> （CHANGELOG `[0.6.0]` 收 M9.1–M9.7 共 29 条），**不另发 v0.7.0**，该版本号不使用；规模表 M9 行版本列同步改为
> 「v0.6.0（随发）」。M10 标题、包数与 v0.8.0 发版口径不动。M9.2 写命令落地后的八处缺口 F1–F8 归 M10.4
> （#903，六包 #904–#909）修复，登记 [15-risks.md](spec/15-risks.md) §15.1 第 23 条；期级门禁证据见
> [m9-gate.md](review/m9-gate.md)。
>
> **2026-12-19 M11 入排**（Maintainer 指令「通过，排M11」；版本目标 v0.9.0 同日经询问确认）：
> 全渠道外部对话会话模型 Proposal [#923](https://github.com/ShiningRay/sebas/issues/923) accepted-design
> （Q1–Q5 取研判建议项，五项未经 Maintainer 逐项指定），新建 M11 · v0.9.0 七包 **9.5–16 pd**
> （期子卡 #926，工作包 #927–#933）；不改变当前 active 主线，v0.9.0 发版须等 M11 清零。
> 契约 [external-conversation-session-model.md](proposals/external-conversation-session-model.md)。
>
> **2026-12-19 M11.2 入排**（Maintainer 指令「通过，排M11」；配置归属第 2 项经询问指定为 ii）：
> AMF 与批量导入 Proposal [#161](https://github.com/ShiningRay/sebas/issues/161) accepted-design
> （第 2 项为指定裁决；第 1、4 项未经逐项指定取研判建议项；第 7 项因事实变化修正），M11 追加子期 M11.2
> 六包 **9.5–16 pd**（期子卡 #935，工作包 #936–#941；AMF 规范、`agents.d/` 装载与覆盖、原子导入、模板格式折回）；
> M11 扩为 13 包 / 19–32 pd，现有七包与 M11 标题不动，v0.9.0 发版仍须等 M11 清零。
> 契约 [agent-manifest-format.md](proposals/agent-manifest-format.md)。
>
> **2026-12-20 M11.4 入排**（Maintainer 指令「通过，排 M11」）：
> workflow 运行回执通道 Proposal [#948](https://github.com/ShiningRay/sebas/issues/948) accepted-design
> （研判 Q1–Q5 取建议项，五项未经 Maintainer 逐项指定），M11 追加子期 M11.4
> 五包 **4–6 pd**（期子卡 #963，工作包 #964–#968；`report` 块解析与装载期校验、Engine 终态回执、恢复收口回执、文档回写、独立验收）；
> 同日先行入排的 M11.3（[#949](https://github.com/ShiningRay/sebas/issues/949)）七包 **11–18 pd** 一并计入，
> M11 扩为 25 包 / 34–56 pd，现有卡与 M11 标题不动，v0.9.0 发版仍须等 M11 清零。
> 契约 [workflow-report-channel.md](proposals/workflow-report-channel.md)。
>
> **2026-12-20 M11.5 入排**（Maintainer 指令「通过 #950 并排 M11」）：
> transcript 全文检索 Proposal [#950](https://github.com/ShiningRay/sebas/issues/950) accepted-design
> （研判 Q1–Q4 取勾选项，四个勾选不是研判首发态），M11 追加子期 M11.5
> 六包 **9.5–15 pd**（期子卡 #970，工作包 #971–#976；检索原语、索引器、模型侧 `session.search`、管理面 `sessions.search`、文档回写、独立验收）；
> M11 扩为 31 包 / 43.5–71 pd，现有卡与 M11 标题不动，v0.9.0 发版仍须等 M11 清零。
> 契约 [transcript-full-text-search.md](proposals/transcript-full-text-search.md)。
>
> **2026-12-20 M11.6 入排**（Maintainer 指令「通过 #951 排 M11」）：
> compaction 触发补全 Proposal [#951](https://github.com/ShiningRay/sebas/issues/951) accepted-design
> （研判 Q1–Q4 取勾选项，勾选不是研判首发态），M11 追加子期 M11.6
> 五包 **7–11.5 pd**（期子卡 #979，工作包 #980–#984；配置链与估算口径、turn 边界触发与封口、usage 校准、文档回写、独立验收）；
> M11 扩为 36 包 / 50.5–82.5 pd，现有卡与 M11 标题不动，v0.9.0 发版仍须等 M11 清零。
> 契约 [compaction-token-trigger.md](proposals/compaction-token-trigger.md)。
>
> **2026-12-20 M11.7 入排**（Maintainer 指令「通过 #985 排 M11」）：
> compaction 触发补全 Proposal [#985](https://github.com/ShiningRay/sebas/issues/985) accepted-design
> （研判 Q1–Q4 取勾选项，勾选不是研判首发态），M11 追加子期 M11.7
> 五包 **3.5–6.5 pd**（期子卡 #992，工作包 #993、#1213 任务包、#1214 任务包；2026-12-24 收拢，原 #994–#997 并入关闭）；
> M11 扩为 41 包 / 54–89 pd，现有卡与 M11 标题不动，v0.9.0 发版仍须等 M11 清零。
> 契约 [compaction-run-terminal-seal.md](proposals/compaction-run-terminal-seal.md)。
>
> **2026-12-21 M12 入排**（Maintainer 指令「通过，排M12」；版本目标 v0.10.0、order 12、track main 经确认）：
> MCP 能力面接入收尾 Proposal [#1000](https://github.com/ShiningRay/sebas/issues/1000) accepted-design
> （研判 Q1–Q6 取 Maintainer 勾选项），新建 M12 三包 **8–14 pd**（期子卡 #1015，工作包 #1016–#1018；
> 配置模型 → 双 transport 监督/生产装配/桥接 → 只读管理面与独立验收）；不改变当前 active 主线，
> v0.10.0 发版须等 M12 清零。契约 [mcp-client-wiring.md](proposals/mcp-client-wiring.md)。
>
> **2026-12-21 M12.2 入排**（Maintainer 指令「通过 #1003 排 M12」）：
> webhook 公网暴露安全加固 Proposal [#1003](https://github.com/ShiningRay/sebas/issues/1003) accepted-design
> （研判 Q1–Q7 取 Maintainer 勾选项），M12 追加子期 M12.2 五包 **8–12.5 pd**（期子卡 #1025，工作包 #1026–#1030；
> per-hook 凭据与 `trigger.security` → HMAC 验签与防重放 → 限流/告警/观测 → 文档回写 → 独立验收）；
> M12 扩为 8 包 / 16–26.5 pd，现有卡与 M12 标题不动，v0.10.0 发版须等 M12 清零。
> 契约 [webhook-ingress-security.md](proposals/webhook-ingress-security.md)。
>
> **2026-12-21 M12.3 入排**（Maintainer 指令「按推荐方案拆卡并排期」）：
> email 入站正文规范化 Proposal [#1011](https://github.com/ShiningRay/sebas/issues/1011) accepted-design
> （Q1–Q9 取推荐口径），M12 追加子期 M12.3 五包 **9–15 pd**（期子卡 #1037，工作包 #1038–#1042；
> MIME 解析与正文渲染 → 原件留存与 `message.raw` → 体积预检/清理/丢弃可观测 → 文档回写 → 独立验收）；
> M12 扩为 13 包 / 25–41.5 pd，现有卡与 M12 标题不动，v0.10.0 发版须等 M12 清零。
> 契约 [email-inbound-normalization.md](proposals/email-inbound-normalization.md)。
>
> **2026-12-21 M12.4 入排**（Maintainer 指令「通过 #1034，排 M12」）：
> Agent 同僚发现与目标校验 Proposal [#1034](https://github.com/ShiningRay/sebas/issues/1034) accepted-design
> （研判 Q1–Q4 取 Maintainer 勾选项），M12 追加子期 M12.4 五包 **5–8 pd**（期子卡 #1047，工作包 #1048–#1052；
> 目标校验单源 → `agents.list` 只读名册 → system prompt 紧凑名册 → 文档回写 → 独立验收）；
> M12 扩为 18 包 / 30–49.5 pd，现有卡与 M12 标题不动，v0.10.0 发版须等 M12 清零。
> 契约 [agent-roster-discovery.md](proposals/agent-roster-discovery.md)。
>
> **2026-12-21 M12.5 入排**（Maintainer 指令「先检查 #419，看看还有多少工作没有做，没做得进行排期，排M12」）：
> Sebas CLI 双模命令行工具 Proposal [#419](https://github.com/ShiningRay/sebas/issues/419) accepted-design（2026-12-02 定稿，
> 原排 M7 未拆卡；原 Q1–Q5 裁决不改，P1 `messages.send` admission 未决项交 WP0 裁决），M12 追加子期 M12.5
> 六实现包 **10.5–15.5 pd**（期子卡 #1053，工作包 #1055–#1060；前置设计卡 #1054 不计实现包/估时；口径见
> [m12-sebas-cli.md](plan/wbs/m12-sebas-cli.md)）；M12 扩为 **24 包 / 40.5–65.0 pd**，现有卡与 M12 标题不动，
> v0.10.0 发版须等 M12 清零。契约 [sebas-cli-agent-facing.md](proposals/sebas-cli-agent-facing.md)。
>
> **2026-12-21 M12.6 入排**（Maintainer 指令「通过 #1035，排 M12」）：
> Agent 广播与系统状态通知 Proposal [#1035](https://github.com/ShiningRay/sebas/issues/1035) accepted-design
> （研判 Q1–Q9 取提案 / 研判建议口径），M12 追加子期 M12.6 六包 **10–16 pd**（期子卡 #1064，工作包 #1065–#1070；
> 广播核心与持久化 → notice 会话与内部投递 → 管理面命令与配置 → 账号健康事件源 → 文档回写 → 独立验收）；
> M12 扩为 30 包 / 50.5–81 pd，现有卡与 M12 标题不动，v0.10.0 发版须等 M12 清零。
> 契约 [agent-broadcast-notices.md](proposals/agent-broadcast-notices.md)。
>
> **2026-12-23 M13 入排**（「通过 #1112，排 M13」；v0.11.0、order 13、track main 经确认）：主程序自动更新
> Proposal [#1112](https://github.com/ShiningRay/sebas/issues/1112) accepted-design（Q1–Q6 取勾选项），新建 M13
> 五包 **16–27 pd**（期子卡 #1140，工作包 #1141–#1145）；v0.11.0 待 M13 清零。契约 [self-update.md](proposals/self-update.md)。
>
> **2026-12-23 M11.8 入排**（「通过 #1134，排 M11」；Q1–Q9 按提案/研判建议口径）：Agent 身份与运行环境注入
> Proposal [#1134](https://github.com/ShiningRay/sebas/issues/1134) accepted-design，M11 追加子期 M11.8 三包
> **2–3.5 pd**（期子卡 #1147；现行为 #1215 任务包与 #1150 两卡，原 #1148/#1149 收拢关闭）；M11 扩为 44 包 / 56–92.5 pd。契约 [agent-identity-prompt.md](proposals/agent-identity-prompt.md)。
>
> **2026-12-23 M12.7 入排**（「通过 #159，排 M12」；Q1–Q4 逐项确认全 A）：上下文管理可插拔
> Proposal [#159](https://github.com/ShiningRay/sebas/issues/159) accepted-design，M12 追加子期 M12.7 五包
> **11–19 pd**（期子卡 #1153，工作包 #1154–#1158）；M12 扩为 35 包 / 61.5–100 pd。契约 [pluggable-context-management.md](proposals/pluggable-context-management.md)。
>
> **2026-12-23 M12.8 入排**（「通过 #1081，排 M12」；Q1–Q3 取勾选项全 A）：compaction 可观测性
> Proposal [#1081](https://github.com/ShiningRay/sebas/issues/1081) accepted-design，M12 追加子期 M12.8 三包
> **1.5–3 pd**（期子卡 #1159，工作包 #1160–#1162）；M12 扩为 38 包 / 63–103 pd。契约 [compaction-observability.md](proposals/compaction-observability.md)。
>
> **2026-12-23 M12.9 入排**（「通过 #1131，排 M12」；Q1–Q6 逐项确认）：Agent 配置自省
> Proposal [#1131](https://github.com/ShiningRay/sebas/issues/1131) accepted-design，M12 追加子期 M12.9 三包
> **2.5–4 pd**（期子卡 #1163，工作包 #1164–#1166）；本期只读、写入另案；M12 扩为 41 包 / 65.5–107 pd。契约 [agent-config-self-view.md](proposals/agent-config-self-view.md)。
>
> **2026-12-23 M12.10 入排**（「通过 #1080，排 M12」；Q1–Q6 逐项确认）：web 会话历史段视图
> Proposal [#1080](https://github.com/ShiningRay/sebas/issues/1080) accepted-design，M12 追加子期 M12.10 三包
> **4–6.5 pd**（期子卡 #1167，工作包 #1168–#1170）；前端在 sebas-web 独立仓；M12 扩为 44 包 / 69.5–113.5 pd。契约 [session-segment-view.md](proposals/session-segment-view.md)。
>
> 合计按规模表逐行重算：M0 17–25 + M1 19.5–30 + M2 12.5–19 + M3 含追加 18.5–29 + M4 27.5–44.5 + M5 27–44 + M6 36.5–64 + M7 31–50.5 + M8 82–134 + M9 68.5–101 + M10 74.5–115 + M11 56–92.5 + M12 69.5–113.5 + M13 29–46.5 = **569–908.5 pd**；包数 9 + 9 + 6 + 8 + 18 + 20 + 27 + 25 + 44 + 34 + 42 + 41 + 44 + 13 = **340**（M6 的 27、M7 的 25 与 M8 的 44 是工作包数，不含 #263 / #409 / #428 / #442 / #450 / #479 / #527 / #532 / #586 / #651 / #819 / #828 / #845 / #874 / #886 / #903 / #915 / #926 / #935 / #955 / #963 / #970 / #979 / #986 / #992 / #1015 / #1019 / #1025 / #1037 / #1047 / #1053 / #1064 / #1140 / #1147 / #1153 / #1159 / #1163 / #1167 / #1269 / #1273 等各期子卡及不计 pd 的设计卡）。

## 章节索引

| 节 | 文件 | 内容 |
|---|---|---|
| 0 | [输入与证据基线](plan/00-baseline.md) | 输入文档、事实锚、门禁口径 |
| A | [WBS 工作包分解 M0–M13](plan/wbs/README.md) | 各期文件 + 拆包依据 |
| B | [排期与门禁总览](plan/schedule/README.md) | B.1–B.9 的分节入口 |
| B.1 | [依赖 DAG（无环）](plan/schedule/dag.md) | 依赖图、三条跨期长边、图-字段口径 |
| B.2 | [逐周排期（双口径）](plan/schedule/weekly.md) | 下限/上限两张时间线、周号口径、算术自查 |
| B.3 | [里程碑门禁 M-gate](plan/schedule/gates.md) + [M13 分册](plan/schedule/gates-m13.md) | 门禁五项、两条硬约束、Go/No-Go、子门禁效力裁断；M13 主期与子期开工闸见分册 |
| B.4–B.7 | [M0–M3 门禁结论](plan/schedule/gate-results.md) | 四期已验收结论与证据链接 |
| B.8 | [M4 期排期与执行分块](plan/schedule/m4.md) | 提案原号映射、期级排期、周块表、算术自查 |
| B.9 | [M5–M7 期排期与版本计划](plan/schedule/m5-m7.md) | 期级排期、周块表、算术自查、版本计划与 milestone 口径 |
| C | [首迭代执行计划 W1–W2](plan/first-iteration.md) | 逐块任务、交付物、验证方式 |
| D | [覆盖矩阵与开放问题](plan/coverage.md) + [提案映射分册](plan/coverage-proposals.md) + [M12 映射分册](plan/coverage-proposals-m12.md) + [M13 映射分册](plan/coverage-proposals-m13.md) + [M11.8 映射分册](plan/coverage-proposals-m11-8.md) | 16 章→WP、提案 §→WP（D.1.2–D.1.48，四册）、开放问题 1–10 |
| E | [外部依赖与前置风险](plan/risks.md) | 外部依赖与实测风险 1–42、§15.1 前置冒烟 |

## 状态

本文档为**规划态**：全部任务均为后续获授权执行时的验收标准，本文未执行任何代码工作。

- M0–M3 已实现并通过门禁（结论见 [B.4–B.7](plan/schedule/gate-results.md)）。
- **M3 追加包（2026-11-26）**：M3-WP7（ChannelAdapter 扩展点）**已完成**（PR #236 / 5e48db5）；M3-WP8（Telegram 适配器）**未开工**，且其前置「调度器 failed 批次重试扩展」尚无独立 issue。
- **M4**：M4.0–M4.4 代码与文档工作包已全部完成并经 PR 合入 main，milestone 仅剩 1 张 manual 卡（#19 E.1 父卡，待 Gmail 裁决收口后关闭）；v0.2.0 发版待该卡清零。
- **M5–M7** 已拆成 GitHub issue 但**未开工、无实现证据**——对应的 issue 编号与 milestone 见 [B.9.5 版本计划](plan/schedule/m5-m7.md)。M7 已排四个子期：M7.3 #428（#429–#434）、M7.4 #442（#443–#447）、M7.5 #450（#451–#455）、M7.6 #479（#480–#484）。
- M8 范围于 2026-11-26 重定为「渠道补齐（WeCom + Lark + Slack）」，Telegram 已迁出。
- **M9 于 2026-12-11 定稿入排**：Proposal #650 / #659 accepted-design（Q1–Q9 全取候选口径），
  8 个实现包 23–33.5 pd（期子卡 #676，工作包 #677–#683，设计卡 #675）；同日 M9.2 编排写命令
  Proposal #693 accepted-design（Q1–Q6 取候选 A）并入，四包 9.5–14 pd（WP1–WP4，无独立设计卡）；
  M9 共 12 包 / 32.5–47.5 pd；同日 M9.3 能力面管理视图 Proposal #697 accepted-design（Q1–Q4 取候选 A，
  首期只读）并入，四包 6.5–9.5 pd（WP1–WP4）；同日 M9.4 Provider 管理面 Proposal #695 accepted-design（Q1–Q4 取 A：补 §9.2 行、命令侧强制 base_url、delete 被引用拒绝、update 禁改 protocol）并入，四包 7–10 pd（WP1–WP4，无独立设计卡）；M9 共 20 包 / 46–67 pd，v0.7.0 发版待 M9 清零。契约
  [web-agent-console.md](proposals/web-agent-console.md)、
  [orchestration-write-commands.md](proposals/orchestration-write-commands.md)、
  [capability-admin-view.md](proposals/capability-admin-view.md)。
- **M9 同日继续并入（2026-12-11）**：M9.5 Models 管理面（#696）四包 6.5–9.5 pd、M9.6 工作流执行 Agent
  （#689）五包 7.5–11.5 pd、M9.7 插件管理面（#694）五包 8.5–13 pd 依次并入；M9 共 **34 包 /
  68.5–101 pd**，v0.7.0 发版待 M9 清零。契约 [models-admin.md](proposals/models-admin.md)、
  [workflow-exec-agent.md](proposals/workflow-exec-agent.md)、[plugins-admin.md](proposals/plugins-admin.md)。
- **M10 于 2026-12-15 定稿入排**：#827 accepted-design，期父卡 #828，七包 #829–#835 /
  16–24 pd；未开工，v0.8.0 发版待 M10 清零。契约 [unattended-recovery.md](proposals/unattended-recovery.md)。
- **M10.1 于 2026-12-21 高优先级定稿入排**：#1010 accepted-design，期子卡 #1019，五包 #1020–#1024 /
  9–14.5 pd，编译期文件发现统一命令、认证、IPC 与 HTTP 路由；order `[10,1,n]` 排在 M10.2–M10.6 之前。
  契约 [admin-command-auto-registry.md](proposals/admin-command-auto-registry.md)。
- **M10.2 于 2026-12-19 定稿入排**：#871 accepted-design，期子卡 #874，九包 #875–#883 /
  25–38.5 pd；未开工，v0.8.0 发版待 M10 清零。契约
  [weixin-qqbot-telegram-channel-onboarding.md](proposals/weixin-qqbot-telegram-channel-onboarding.md)。
- **M10.3 于 2026-12-19 定稿入排**：#873 accepted-design，期子卡 #886，六包 #887–#892 /
  13–21 pd，复用 M10.2 的共享前置；未开工，v0.8.0 发版待 M10 清零。契约
  [dingtalk-channel-onboarding.md](proposals/dingtalk-channel-onboarding.md)。
- **M10.4 于 2026-12-19 定稿入排**：#899 accepted-design，期子卡 #903，六包 #904–#909 /
  3.5–5 pd，修 M9.2 写命令落地后的八处边界缺口；未开工，v0.8.0 发版待 M10 清零。契约
  [workflow-write-consistency.md](proposals/workflow-write-consistency.md)。
- **M10.5 于 2026-12-19 定稿入排**：#162 accepted-design（模型 B 指定裁决），期子卡 #915，五包 #916–#920 /
  4–6 pd，落模板库独立根与治理字段、实例化统一 `agents.create`；未开工，v0.8.0 发版待 M10 清零。契约
  [agent-template-semantics.md](proposals/agent-template-semantics.md)。
- **M11 于 2026-12-19 定稿入排**：#923 accepted-design（Q1–Q5 取研判建议项），新建 M11 · v0.9.0，期子卡 #926，
  七包 #927–#933 / 9.5–16 pd，落外部对话目标隔离、群绑定独占、来源投影与面板展示；未开工，v0.9.0 发版待 M11 清零。
  契约 [external-conversation-session-model.md](proposals/external-conversation-session-model.md)。
- **M11.2 于 2026-12-19 定稿入排**：#161 accepted-design（第 2 项 ii 为 Maintainer 指定裁决），作为 M11 子期追加六包
  #936–#941 / 9.5–16 pd（期子卡 #935），落 AMF 规范、`agents.d/` 装载与主配置节点级覆盖、原子导入与模板格式折回；
  M11 扩为 13 包 / 19–32 pd，未开工，v0.9.0 发版待 M11 清零。契约 [agent-manifest-format.md](proposals/agent-manifest-format.md)。
- **M11.3 于 2026-12-20 定稿入排**：#949 accepted-design（Q1–Q6 取研判评论勾选项，勾选由 Maintainer 亲手修改），
  作为 M11 子期追加七包 #956–#962 / 11–18 pd（期子卡 #955），落五层记忆文件原语、启动注入、HISTORY 追加与
  每日笔记入 FTS5、巩固 fiber 与管理面 `memory.*` 命令；M11 扩为 20 包 / 30–50 pd，未开工，v0.9.0 发版待 M11 清零。
  契约 [agent-memory-layers.md](proposals/agent-memory-layers.md)。
- **M11.4 于 2026-12-20 定稿入排**：#948 accepted-design（研判 Q1–Q5 取建议项，五项未经 Maintainer 逐项指定），作为 M11 子期追加五包
  #964–#968 / 4–6 pd（期子卡 #963），落 `report` 块解析与装载期校验、Engine 终态回执、恢复收口回执、文档回写与独立验收；
  与同日先行入排的 M11.3（#949）七包合计，M11 扩为 25 包 / 34–56 pd，未开工，v0.9.0 发版待 M11 清零。
  契约 [workflow-report-channel.md](proposals/workflow-report-channel.md)。
- **M11.5 于 2026-12-20 定稿入排**：#950 accepted-design（Q1–Q4 取研判评论勾选项，四个勾选不是研判首发态），作为 M11 子期追加六包
  #971–#976 / 9.5–15 pd（期子卡 #970），落检索原语、游标驱动索引器、模型侧 `session.search`、管理面 `sessions.search`、
  文档回写与独立验收；M11 扩为 31 包 / 43.5–71 pd，未开工，v0.9.0 发版待 M11 清零。
  契约 [transcript-full-text-search.md](proposals/transcript-full-text-search.md)。
- **M11.6 于 2026-12-20 定稿入排**：#951 accepted-design（Q1–Q4 取研判评论勾选项，勾选不是研判首发态），作为 M11 子期追加五包
  #980–#984 / 7–11.5 pd（期子卡 #979），落配置链与估算口径、turn 边界触发与封口、usage 校准、文档回写与独立验收；
  M11 扩为 36 包 / 50.5–82.5 pd，未开工，v0.9.0 发版待 M11 清零。
  契约 [compaction-token-trigger.md](proposals/compaction-token-trigger.md)。
- **M11.7 于 2026-12-20 定稿入排**：#985 accepted-design（Q1–Q4 取研判评论勾选项，勾选不是研判首发态），作为 M11 子期追加五包
  #993、#1213 任务包、#1214 任务包 / 3.5–6.5 pd（期子卡 #992；原 #994–#997 收拢关闭），落 M11.7 全范围与独立验收；
  M11 扩为 41 包 / 54–89 pd，未开工，v0.9.0 发版待 M11 清零。
  契约 [compaction-run-terminal-seal.md](proposals/compaction-run-terminal-seal.md)。
- **M10.6 于 2026-12-20 定稿入排**：#946 accepted-design（Q1–Q6 取研判评论勾选项，Q2 与 Q3 未取研判推荐项），作为 M10 子期追加四包
  #987–#990 / 4–6 pd（期子卡 #986），落 `/fork` 注册与参数解析、fork_id 前移、白名单准入、会话态闸与异步派发、文档回写与独立验收；
  直发豁免审批，chat-slash-commands.md 的「明确不做 /fork」一条随之修订；M10 扩为 37 包 / 65.5–100.5 pd，未开工，v0.8.0 发版待 M10 清零。
  契约 [console-fork-command.md](proposals/console-fork-command.md)。
- **M12 于 2026-12-21 定稿入排**：#1000 accepted-design（Q1–Q6 取 Maintainer 勾选项），新建 M12 · v0.10.0，
  期子卡 #1015，三包 #1016–#1018 / 8–14 pd，落 `mcp.servers`、双 transport 生产装配、Agent/workflow default-deny、
  generation 热更新与 IPC/CLI/sebas-web 只读管理面；未开工，v0.10.0 发版待 M12 清零。
  契约 [mcp-client-wiring.md](proposals/mcp-client-wiring.md)，WBS [m12-mcp-client-wiring.md](plan/wbs/m12-mcp-client-wiring.md)。
- **M12.2 于 2026-12-21 定稿入排**：#1003 accepted-design（Q1–Q7 取 Maintainer 勾选项），作为 M12 子期追加五包
  #1026–#1030 / 8–12.5 pd（期子卡 #1025），落 per-hook 凭据与 `trigger.security`、HMAC 验签与防重放、
  per-hook 限流与观测、文档回写与独立验收；M12 扩为 8 包 / 16–26.5 pd，未开工，v0.10.0 发版待 M12 清零。
  契约 [webhook-ingress-security.md](proposals/webhook-ingress-security.md)。
- **M12.3 于 2026-12-21 定稿入排**：#1011 accepted-design（Q1–Q9 取推荐口径），作为 M12 子期追加五包
  #1038–#1042 / 9–15 pd（期子卡 #1037），落 MIME 解析与正文渲染、原件 opt-in 留存与 `message.raw`、
  体积预检/保留期清理/丢弃可观测、文档回写与独立验收；M12 扩为 13 包 / 25–41.5 pd，未开工，
  v0.10.0 发版待 M12 清零。契约 [email-inbound-normalization.md](proposals/email-inbound-normalization.md)。
- **M12.4 于 2026-12-21 定稿入排**：#1034 accepted-design（研判 Q1–Q4 取 Maintainer 勾选项），作为 M12 子期追加五包
  #1048–#1052 / 5–8 pd（期子卡 #1047），落目标校验单源、`agents.list` 只读名册、system prompt 紧凑名册、
  文档回写与独立验收；M12 扩为 18 包 / 30–49.5 pd，未开工，v0.10.0 发版待 M12 清零。
  契约 [agent-roster-discovery.md](proposals/agent-roster-discovery.md)。
- **M12.5 于 2026-12-21 定稿入排**：#419 accepted-design 原排 M7 未拆卡，改排 M12.5 后作为 M12 子期追加
  六实现包 #1055–#1060 / 10.5–15.5 pd（期子卡 #1053，设计前置 #1054 不计估时），落 CLI 框架与 P0 命令树、
  P1 agents.get/messages.send 缺口、SKILL.md/doctor 与独立验收；M12 扩为 24 包 / 40.5–65.0 pd，未开工，
  v0.10.0 发版待 M12 清零。契约 [sebas-cli-agent-facing.md](proposals/sebas-cli-agent-facing.md)。
- **M12.6 于 2026-12-21 定稿入排**：#1035 accepted-design（研判 Q1–Q9 取提案 / 研判建议口径），作为 M12 子期追加六包
  #1065–#1070 / 10–16 pd（期子卡 #1064），落广播核心与持久化、notice 会话与内部投递、管理面命令与配置、
  账号健康事件源与合并限流、文档回写与独立验收；M12 扩为 30 包 / 50.5–81 pd，未开工，v0.10.0 发版待 M12 清零。
  契约 [agent-broadcast-notices.md](proposals/agent-broadcast-notices.md)。
- **M13 于 2026-12-23 定稿入排**：#1112 accepted-design（Q1–Q6 取 Maintainer 勾选项），新建 M13 · v0.11.0，
  期子卡 #1140，五包 #1141–#1145 / 16–27 pd，落受管安装与更新协议模型、签名清单与安全暂存、
  监督器与退出码 75 受控重启、update 命令与自动策略、Release 签名清单与验收；未开工，v0.11.0 发版待 M13 清零。
  契约 [self-update.md](proposals/self-update.md)，WBS [m13-self-update.md](plan/wbs/m13-self-update.md)。
  M13.1 契约见 [context-inspector.md](proposals/context-inspector.md)。
  - M13.2 契约见 [workflow-agent-turn.md](proposals/workflow-agent-turn.md)。
- **M11.8 于 2026-12-23 定稿入排**：#1134 accepted-design（Q1–Q9 按提案 / 研判建议口径），作为 M11 子期追加三包
  （期子卡 #1147；现行为 #1215 任务包 + #1150 / 2–3.5 pd，原 #1148/#1149 收拢关闭），落身份事实与注入接线、探针验收与文档回写；
  M11 扩为 44 包 / 56–92.5 pd，未开工，v0.9.0 发版待 M11 清零。
  契约 [agent-identity-prompt.md](proposals/agent-identity-prompt.md)，WBS [m11-agent-identity-prompt.md](plan/wbs/m11-agent-identity-prompt.md)。
- **M12.7 于 2026-12-23 定稿入排**：#159 accepted-design（Q1–Q4 经 Maintainer 逐项确认全 A），作为 M12 子期追加五包
  #1154–#1158 / 11–19 pd（期子卡 #1153），落契约与配置选择、内置 ContextBuilder 与宿主 token 预算、
  每轮重算接线、SessionCompactor 与审计重放、插件派发与示例策略；M12 扩为 35 包 / 61.5–100 pd，
  未开工，v0.10.0 发版待 M12 清零。契约 [pluggable-context-management.md](proposals/pluggable-context-management.md)，
  WBS [m12-pluggable-context-management.md](plan/wbs/m12-pluggable-context-management.md)。
- **M12.8 于 2026-12-23 定稿入排**：#1081 accepted-design（研判 Q1–Q3 取 Maintainer 勾选项全 A），作为 M12 子期追加三包
  #1160–#1162 / 1.5–3 pd（期子卡 #1159），落统一封口日志与 compactor/扫描日志、sessions.list 两字段、
  验收与文档回写；M12 扩为 38 包 / 63–103 pd，未开工，v0.10.0 发版待 M12 清零。
  契约 [compaction-observability.md](proposals/compaction-observability.md)，WBS [m12-compaction-observability.md](plan/wbs/m12-compaction-observability.md)。
- **M12.9 于 2026-12-23 定稿入排**：#1131 accepted-design（Q1–Q6 经 Maintainer 逐项确认：Q1=A 仅自身生效视图、
  Q2=A 本期只读/写入另案、Q4=A 默认开启+记审计、Q6=A 旁路另案），作为 M12 子期追加三包
  #1164–#1166 / 2.5–4 pd（期子卡 #1163），落脱敏自身生效配置视图投影器、config.view_self 工具注册与裁剪/审计、
  验收与文档回写；M12 扩为 41 包 / 65.5–107 pd，未开工，v0.10.0 发版待 M12 清零。
  契约 [agent-config-self-view.md](proposals/agent-config-self-view.md)，WBS [m12-agent-config-self-view.md](plan/wbs/m12-agent-config-self-view.md)。
- **M12.10 于 2026-12-23 定稿入排**：#1080 accepted-design（Q1–Q6 经 Maintainer 逐项确认：Q1=A 新增 sessions.segments + segment_seq、
  Q2=A 归档 v2 信封并兼容旧数组、Q3=A 默认要 token、Q5=A 前端在 sebas-web 仓、Q6=A 允许匿名 sessions.list 新字段），
  作为 M12 子期追加三包 #1168–#1170 / 4–6.5 pd（期子卡 #1167），落管理面段取数与 68 条 manifest 基线、
  归档 v2 导出与回放、验收与跨仓回链；M12 扩为 44 包 / 69.5–113.5 pd，未开工，v0.10.0 发版待 M12 清零。
  契约 [session-segment-view.md](proposals/session-segment-view.md)，WBS [m12-session-segment-view.md](plan/wbs/m12-session-segment-view.md)。
- **M6 范围于 2026-11-27 扩充**：追加 M6.5「对话式 TUI」7 包（M6.5-WP1–WP7），期名扩为「外部日历只读镜像与重估 + 对话式 TUI」。提案 [tui-conversational-console.md](proposals/tui-conversational-console.md)。
- **M6 范围于 2026-11-30 扩充**：追加 M6.6「运行性能基线」7 包 #351–#357，期名扩为「外部日历只读镜像与重估 + 对话式 TUI + 运行性能基线」。Proposal [#349](https://github.com/ShiningRay/sebas/issues/349)，本批工作包未开工。
- **M6 范围于 2026-12-02 扩充**：追加 M6.7「分身生命周期归档与只读界面」4 包 #410–#413（期子卡 #409）**2.5–5 pd**；
  Proposal [#403](https://github.com/ShiningRay/sebas/issues/403) 定稿，Q1–Q4 全 A 案。
  同期 review 追加 WP1 的「分身会话行写入点」（`Executor` 调 `Lifecycle#touch`），WP1 由 0.75–1.5 上调为 1–2 pd。
  M6 变为 **36.5–64 pd、27 工作包 + 2 期子卡（#263、#409）**。契约 [fork-join-lifecycle.md](proposals/fork-join-lifecycle.md)。
