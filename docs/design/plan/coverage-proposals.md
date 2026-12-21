# development-plan D. 提案 §→WP 映射分册（D.1.2–D.1.32）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md) ｜ 所属：[D 覆盖矩阵](coverage.md) ｜ 下一节：[E](risks.md)
>
> 2026-12-20 自 [coverage.md](coverage.md) 拆出（该文件物理行数逼近 400 行上限）：各提案的章节 → 实现工作包映射。
> 小节号与表格内容原样保留；新增提案的映射按序号追加在本分册末尾，16 章 → WP 的总表与开放问题仍在 coverage.md。

### D.1.2 应用根目录提案 §→WP 映射（#274，2026-11-27 accepted-design）

| [sebas-home.md](../proposals/sebas-home.md) 章节 | 实现承载 WP |
|---|---|
| §1 问题与目标 / §2 解析契约 | M5.0-WP3：resolver、CLI 默认路径、显式路径优先级 |
| §3 实现边界 | M5.0-WP3：Loader/Gateway/插件目录接线与启动资源固定 |
| §4 兼容与迁移 | M5.0-WP3：受限旧布局回退与警告；不自动搬迁 |
| §5 测试主目录隔离 | M5.0-WP3 全部 spec；M5.4-WP1 复核三平台证据 |
| §6 验收与非目标 | M5.0-WP3 + M5.4-WP1；#145/#223 仅作后续消费者 |
| §7 裁决记录 | Proposal #274 与文档 PR；不新建实现决策 |

### D.1.3 MCP 协议支持提案 §→WP 映射（#456，2026-12-02 accepted-design）

| [mcp-protocol-support.md](../proposals/mcp-protocol-support.md) 章节 | 实现承载 WP |
|---|---|
| §1–§3 背景、目标与非目标 | M8.3 全包；M8.3-WP9 复核非目标 |
| §4 协议基线与兼容矩阵 | M8.3-WP1 / WP2 |
| §5 总体架构 | M8.3-WP2–WP8 |
| §6 配置模型 | M8.3-WP3 / WP4 / WP5 / WP8 |
| §7 MCP Client | M8.3-WP3 / WP4 / WP5 |
| §8 工具桥接 | M8.3-WP6 / WP7 |
| §9 MCP Server Facade | M8.3-WP8 |
| §10 授权与安全 | M8.3-WP3–WP9 |
| §11 生命周期与热更新 | M8.3-WP9 |
| §12 可观测性与运维 | M8.3-WP9 |
| §13 失败矩阵 | M8.3-WP3–WP9 |
| §14 实施阶段 / §15 验收 | M8.3-WP1–WP9；#144 发版闸 |
| §16 已裁决问题 / §17 来源 | Proposal #456 与设计文档 PR #457 |

### D.1.4 本地命令执行提案 §→WP 映射（#493，2026-12-03 accepted-design）

| [command-execution.md](../proposals/command-execution.md) 章节 | 实现承载 WP |
|---|---|
| §1–§3 背景、目标与非目标 | M8.4 全包；M8.4-WP4 复核非目标 |
| §4 形态（argv / shell 双模，Q1=B） | M8.4-WP2；shell 二次开关由 M8.4-WP1 与 WP3 共同锁定 |
| §5 配置形状（`command:` / `approval:`） | M8.4-WP1 |
| §6 审批与 hardline 双闸（Q2=A） | M8.4-WP1（规则）与 M8.4-WP3（接线） |
| §7 进程与资源边界（Q5=A、Q6=A） | M8.4-WP2 |
| §8 取消语义（Q3=A） | M8.4-WP3；后续 interrupt 提案再接入 |
| §9 观测与审计（含主路径 ledger 装配） | M8.4-WP2 / WP3 |
| §10 与 M8.3 MCP 的边界 | M8.3-WP6 与 M8.4-WP4 交叉复核 |
| §11 失败语义 | M8.4-WP2 / WP3 / WP4 |
| §12 待实现裁决（三项） | M8.4-WP4 结论回写 |
| §13 验收口径 | M8.4-WP4；#144 发版闸 |

### D.1.5 日历适配器测试分层提案 §→WP 映射（#522，2026-12-04 accepted-design）

| [calendar-test-layering.md](../proposals/calendar-test-layering.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与现状 / §2 目标 | M6.8 全包 |
| §3 分层模型（L1–L4 表、口径红线、选层判据、D1 默认全跑） | M6.8-WP1（契约 §10 落点）+ WP2（L3 实现）+ WP3（L2 实现） |
| §4 CalDAV 进程内最小服务（方法表/可控状态/六组场景/Windows fallback） | M6.8-WP2 |
| §5 Google/Graph fixture 外置与请求形状基线（`_meta.json`、桩抽取） | M6.8-WP3 |
| §6 文档落点与门禁口径（契约 §10 + m6-gate + live-check，D3） | M6.8-WP1 |
| §7 非目标 / §8 已裁决事项（D1–D4） | M6.8 全包复核；WP3 复核「不造状态机 mock」 |
| §9 风险与缓解 / §10 验收口径 | M6.8 全包；#527 期门禁 |

### D.1.6 e2e 执行面提案 §→WP 映射（#523，2026-12-04 accepted-design）

| [e2e-harness.md](../proposals/e2e-harness.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与现状 / §2 目标 | M6.9 全包 |
| §3 目录与入口（bin/run、退出码 0/1/2/3） | M6.9-WP1 |
| §4 配置契约（凭据只存变量名、allow_write/assert_test_scope、不读 `~/.sebas`） | M6.9-WP1 |
| §5 用例分层（首批 caldav/google/graph；email/telegram 随 M8.1） | M6.9-WP3 |
| §6 CI 隔离三层（结构/流程/静态检查；Q1=A lint job 编译检查） | M6.9-WP2 |
| §7 报告与门禁衔接（Q3=A schema:1 手写不进 git；Q4=A 不改 #86 口径） | M6.9-WP3 |
| §8 与 #522 的关系（Q2=A 并存，L4 → e2e/ 行） | 排期 PR 落契约回写；M6.9-WP2 复核引用面 |
| §9 已裁决事项 / §10 非目标 / §11 风险 / §12 验收口径 | M6.9 全包复核 |

### D.1.7 对话层斜杠命令集提案 §→WP 映射（#622，2026-12-10 accepted-design）

| [chat-slash-commands.md](../proposals/chat-slash-commands.md) 章节 | 实现承载 WP |
|---|---|
| §1–§3 背景、目标与非目标 | M8.6 全包；M8.6-WP5 复核非目标 |
| §4 A1 解析入口唯一且在 admission 之前 | M8.6-WP1 |
| §4 A2 命令消息判定与引用剥离 | M8.6-WP1（判定）与 WP4（email 剥离） |
| §4 A3 未知命令显式回执 | M8.6-WP1 |
| §4 A4 三级权限与 fail-closed 白名单 | M8.6-WP2（只读放行）与 WP3（白名单） |
| §4 A5 回执与审计 | M8.6-WP1 / WP2 / WP3 / WP4 |
| §4 A6 注册表与别名口径 | M8.6-WP1 |
| §5 P0 命令集 | WP1（`/help` `/steer`）、WP2（`/status`）、WP3（`/approve` `/deny`）、WP4（`/new`） |
| §5 P1 与非目标 | M8.6 全包复核；P1 另行拆卡 |
| §6 配置形状 | M8.6-WP3 |
| §7 实现规划与 §11 排期 | M8.6-WP1–WP5；#144 发版闸 |
| §8 验收 / §9 裁决结论 | M8.6-WP5；Proposal #622 与本文档 PR |

### D.1.8 渠道扫码建 Bot 提案 §→WP 映射（#817，2026-12-15 accepted-design）

| [channel-qr-onboarding.md](../proposals/channel-qr-onboarding.md) 章节 | 实现承载 WP |
|---|---|
| §1–§2 背景、目标与非目标 | M8.7 全包；M8.7-WP5 复核非目标 |
| §3.1 统一 onboarding 状态机 | M8.7-WP1 |
| §3.2 平台适配器契约 | M8.7-WP2（飞书）、M8.7-WP3（企微） |
| §3.3 凭据与配置落地 | M8.7-WP3（`bot_id` 字段）、M8.7-WP4（落地服务） |
| §3.4 默认访问策略 | M8.7-WP4 |
| §3.5 两条入口 | M8.7-WP4 |
| §4 二维码渲染 | M8.7-WP1 |
| §5 安全与失败语义 | M8.7-WP4、M8.7-WP5 核验 |
| §6 验收口径 | M8.7-WP5；`m8-gate.md` 证据 |
| §7 风险 / §9 未验证 | M8.7-WP5 真机复核后回写 |
| §8 与 #692 的关系 | M8.8-WP4（`accounts create --qr` 收口；M8.7-WP4 已交付 setup 分支） |
| §10 工作包与排期 | M8.7-WP1–WP5；#144 发版闸 |

### D.1.9 无人值守任务自动恢复提案 §→WP 映射（#827，2026-12-15 accepted-design）

| [unattended-recovery.md](../proposals/unattended-recovery.md) 章节 | 实现承载 WP |
|---|---|
| §1–§3 背景、裁决、目标与非目标 | M10 全包；M10-WP7 复核非目标 |
| §4 结构化工具错误 | M10-WP1 |
| §5 恢复记录与 Attempt / §6 确定性裁决 | M10-WP2，WP3 接生产 |
| §7 分层预算与时间 | M10-WP2 / WP3 / WP6 |
| §8 Attempt、幂等与并发 | M10-WP3 / WP5 / WP7 |
| §9 等待用户与审批边界 / §10 管理面与通知 | M10-WP4 |
| §11 结果对账与幂等写 | M10-WP5 |
| §12 受控重计划 | M10-WP6 |
| §13 故障矩阵 / §14 兼容安全 / §15 验收主线 | M10-WP7；m10-gate 与 v0.8.0 发版闸 |
| §16 工作包与排期 | #828 与 #829–#835；原生 blocked_by 链 |

### D.1.10 账号写命令族提案 §→WP 映射（#692，2026-12-16 accepted-design）

| [accounts-admin-write.md](../proposals/accounts-admin-write.md) 章节 | 实现承载 WP |
|---|---|
| §1 事实基线 / §2 裁决 / §3 目标与非目标 | M8.8 全包；M8.8-WP5 复核非目标 |
| §4.1 accounts.status 运行期状态 | M8.8-WP2 |
| §4.2 create/update/delete/enable/disable 与账号生命周期 | M8.8-WP1 |
| §4.3 rotate source-only 与存量明文迁移 | M8.8-WP3 |
| §5 身份、服务层与传输 | M8.8-WP1（服务层）；M8.8-WP2（status 接线） |
| §6 配置写管线与回滚 | M8.8-WP1；M8.8-WP3（迁移同事务） |
| §7 与 #817 / M8.7 的衔接 | M8.8-WP4；#817 #825 真机验收保持原口径 |
| §8 spec 回写 | M8.8-WP5 |
| §9 验收要点 | M8.8-WP1–WP5；m8-gate 证据 |
| §10 定稿结论与落点 | #844 前置、#845 期子卡、#846–#850；#850 为 v0.6.0 发版闸 |

### D.1.11 微信、QQ 与 Telegram 渠道提案 §→WP 映射（#871，2026-12-18 accepted-design）

| [weixin-qqbot-telegram-channel-onboarding.md](../proposals/weixin-qqbot-telegram-channel-onboarding.md) 章节 | 实现承载 WP |
|---|---|
| §1–§2 背景、目标与非目标 | M10.2 全包；M10.2-WP9 复核非目标 |
| §3 拟议配置与账号模型 | M10.2-WP3（微信）、WP5（QQ）、WP6（Telegram） |
| §4 共享 onboarding 扩展 | M10.2-WP1；WP2（`ReloadFailed` 回执） |
| §5 微信 `weixin` 设计 | M10.2-WP3（§5.1 扫码与探测）、WP4（§5.2–§5.3 长轮询与出站）、WP2（§5.4 ingress 兜底） |
| §6.1–§6.4 QQ 设计 | M10.2-WP5；WP8（开放平台创建指引） |
| §6.5 Telegram Managed Bots | M10.2-WP6（凭据模型）、WP7（listener 与落地） |
| §7 持久化、恢复与热更新 | M10.2-WP2（共同约束）、WP4、WP5、WP7 |
| §8 安全边界 | M10.2-WP1–WP8 各自范围；WP9 核验 |
| §9 失败矩阵 | M10.2-WP9 故障注入 |
| §10 验收口径 | M10.2-WP9；`m10-gate.md` M10.2 段与 v0.8.0 发版闸 |
| §11 工作包切片 / §12 裁决项 | 期子卡 #874 与 M10.2-WP1–WP9（#875–#883） |
| §13 未验证与来源 | M10.2-WP9 真机复核后回写 |

### D.1.12 钉钉渠道提案 §→WP 映射（#873，2026-12-19 accepted-design）

| [dingtalk-channel-onboarding.md](../proposals/dingtalk-channel-onboarding.md) 章节 | 实现承载 WP |
|---|---|
| §1–§2 背景、目标与非目标 | M10.3 全包；M10.3-WP6 复核非目标 |
| §3 平台事实 | M10.3-WP1（§3.1–§3.2、§3.4 探测）、WP2（§3.3 Stream 协议）；WP6 真机复核 |
| §4 Onboarding 适配器 | M10.3-WP1 |
| §5 配置与账号模型 | M10.3-WP1 |
| §6 Stream 长连接运行时 | M10.3-WP2 |
| §7.1 出站 | M10.3-WP3 |
| §7.2 默认访问 / §7.3 Owner 配对码 | M10.3-WP4；WP2（ingress fail-closed） |
| §8 持久化、恢复与热更新 | M10.3-WP2、WP4 |
| §9 入口与文档 | M10.3-WP5 |
| §10 安全边界 / §11 失败矩阵 | M10.3-WP1–WP5 各自范围；WP6 核验与故障注入 |
| §12 验收口径 | M10.3-WP6；`m10-gate.md` M10.3 段与 v0.8.0 发版闸 |
| §13 工作包切片 / §14 裁决项 | 期子卡 #886 与 M10.3-WP1–WP6（#887–#892） |
| §15 未验证与来源 | M10.3-WP6 真机复核后回写 |

### D.1.13 workflow 写命令闭环提案 §→WP 映射（#899，2026-12-19 accepted-design）

| [workflow-write-consistency.md](../proposals/workflow-write-consistency.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 根因 / §3 目标与非目标 | M10.4 全包；M10.4-WP6 复核非目标 |
| §4.1 单文件判定单一真源 / §4.6 错误文案 | M10.4-WP1 |
| §4.2 写前查重与写后对账 | M10.4-WP2 |
| §4.3 删除前置 / §4.4 按 id 定位文件 | M10.4-WP3 |
| §4.5 列表语义 | M10.4-WP4 |
| §5 契约变更清单 | M10.4-WP5 |
| §6 失败矩阵 / §7 审计与安全边界 / §8 验收口径 | M10.4-WP1–WP4 各自范围；WP6 核验与竞态路径 |
| §9 工作包切片 / §10 裁决记录 | 期子卡 #903 与 M10.4-WP1–WP6（#904–#909） |
| §11 风险与兼容性 / §12 未验证与来源 | M10.4-WP4（`sebas-web` 消费核对）、WP6（IPC 与三平台验证）回写 |

### D.1.14 Agent 模板语义提案 §→WP 映射（#162，2026-12-19 accepted-design）

| [agent-template-semantics.md](../proposals/agent-template-semantics.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M10.5 全包；M10.5-WP5 复核非目标 |
| §4.1 概念定稿（模型 B 同层）/ §4.5 fork role 边界 | M10.5-WP4（术语）；fork role 机制不动（WP5 复核） |
| §4.2 模板库存储与发现 | M10.5-WP2 |
| §4.3 实例化契约（覆盖集 / 快照 / 幂等 / 审计） | M10.5-WP1（从零建档与继承链）、M10.5-WP3（覆盖集与审计载荷） |
| §4.4 治理：版本、废弃、回收 | M10.5-WP2（template.yml 与 deprecated 双态） |
| §5 契约变更清单 | M10.5-WP4 |
| §6 验收口径（E1–E8） | M10.5-WP1–WP4 各自范围；WP5 核验与多传输走查 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #915 与 M10.5-WP1–WP5（#916–#920） |
| §9 风险与兼容性 / §10 未验证与来源 | M10.5-WP2（`sebas-web` 消费核对）、WP5（多传输与三平台验证）回写 |

### D.1.15 Web 管理台提案 §→WP 映射（#650 / #659，2026-12-11 accepted-design，随 v0.6.0 交付）

| [web-agent-console.md](../proposals/web-agent-console.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与现状 / §2 目标与非目标 | M9.0-WP1（#675，设计定稿）；M9.1 全包复核非目标 |
| §3 架构：语义单源 | M9.1-WP1（#677，共享命令服务与 HTTP 接线） |
| §4 HTTP 契约 | M9.1-WP1（接线）→ WP4（只读视图）→ WP5（对话提交）→ WP6（写操作与审批） |
| §5 静态资产与安全骨架 | M9.1-WP2（#678）；WP7（三平台打包） |
| §6 Agent 展示元数据 avatar | M9.1-WP3（#679） |
| §7 交付切片与工作包映射 | M9.1-WP1–WP7（#677–#683）；期子卡 #676 |
| §8 与既有契约的关系 | M9.1-WP1（不新增第二套语义）、WP6（审批与日终复用既有命令） |
| §9 风险与开放问题 / §10 验收 | M9.1-WP7（五探针、三平台产物、文档回写）；期级证据 `review/m9-gate.md` |

### D.1.16 编排写命令提案 §→WP 映射（#693，2026-12-11 accepted-design，随 v0.6.0 交付）

| [orchestration-write-commands.md](../proposals/orchestration-write-commands.md) 章节 | 实现承载 WP |
|---|---|
| §1 问题与现状 / §2 裁决 / §4 非目标 | M9.2 全包（#708–#711）；WP4 复核非目标 |
| §3.1 写命令通则 / §3.11 认证、审计与最小权限 | M9.2-WP2（#709，写管线） |
| §3.2 `workflows.list` | M9.2-WP1（#708） |
| §3.3–§3.6 create / update / delete / enable / §3.7 热重载 | M9.2-WP2（#709） |
| §3.8 `runs.list` 状态过滤 / §3.10 `runs.replay` | M9.2-WP4（#711） |
| §3.9 `runs.cancel` | M9.2-WP3（#710） |
| §5 与相关提案的关系 / §6 风险与开放问题 | M9.2-WP1–WP4；八处边界缺口由 M10.4 接续（#899，见 D.1.13） |
| §7 验收 / §8 排期 | M9.2-WP1–WP4 各自验收；期子卡 #707 |

### D.1.17 能力面管理视图提案 §→WP 映射（#697，2026-12-11 accepted-design，随 v0.6.0 交付）

| [capability-admin-view.md](../proposals/capability-admin-view.md) 章节 | 实现承载 WP |
|---|---|
| §1 问题与现状 / §2 裁决 / §4 非目标 | M9.3 全包（#714–#717）；只读切片，`tools.allow.update` 不排 |
| §3.1 通则 / §3.5 `Tools::Face.build` | M9.3-WP1（#714，单点装配与双 registry 差集） |
| §3.2 `tools.list` | M9.3-WP2（#715） |
| §3.3 `skills.list` / §3.4 `skills.view` | M9.3-WP3（#716） |
| §3.6 spec §9.2 / §5 与相关卡的关系 | M9.3-WP4（#717，契约行与文档回写） |
| §6 风险与约束 / §7 验收 / §8 排期 | WP2、WP3（不写 usage、不过 Executor）；期子卡 #713 |

### D.1.18 Provider 管理面提案 §→WP 映射（#695，2026-12-11 accepted-design，随 v0.6.0 交付）

| [provider-admin.md](../proposals/provider-admin.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 裁决要点 / §9 非目标 | M9.4 全包（#720–#723） |
| §3 命令面 | WP1（`providers.list` / `get`，#720）→ WP2（`create` / `update` / `delete`，#721）→ WP3（`rotate-key`，#722） |
| §4 校验规则 / §5 写管线 / §6 引用检查 | M9.4-WP2（#721） |
| §7 rotate-key | M9.4-WP3（#722，密钥脱敏） |
| §8 spec §9.2 契约行 | M9.4-WP4（#723） |
| §10 风险 / §11 验收 / §12 排期 | WP1–WP3 各自验收；期子卡 #719（无独立设计卡） |

### D.1.19 Models 管理面提案 §→WP 映射（#696，2026-12-11 accepted-design，随 v0.6.0 交付）

| [models-admin.md](../proposals/models-admin.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 裁决要点 / §8 非目标 | M9.5 全包（#726–#729） |
| §3 命令面 | WP1（拉取，#726）→ WP2（`models.list` / `models.refresh` 接线，#727） |
| §4 拉取与解析 | M9.5-WP1（#726，协议分派与传输守卫） |
| §5 缓存 | M9.5-WP2（#727，600s 进程内缓存） |
| §6 与 agents 软校验 | M9.5-WP3（#728） |
| §7 spec §9.2 契约行 | M9.5-WP4（#729） |
| §9 风险 / §10 验收 / §11 排期 | WP1–WP3 各自验收；期子卡 #725 |

### D.1.20 工作流执行 Agent 提案 §→WP 映射（#689，2026-12-11 accepted-design，随 v0.6.0 交付）

| [workflow-exec-agent.md](../proposals/workflow-exec-agent.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 裁决要点 / §8 非目标 | M9.6 全包（#736–#740） |
| §3 字段与解析 / §6 校验 | M9.6-WP1（#736，DSL 字段、Parser 与 Validator；未知 agent 装载拒绝） |
| §4 派生点（单一来源） | M9.6-WP2（#737，`Engine#ctx_session_for`） |
| §5 webhook 键 | M9.6-WP3（#738，hook 会话键五段） |
| §7 安全边界 | M9.6-WP4（#739，cron / event / account 端到端）与 WP5（#740，spec §7.6 回写） |
| §9 验收 / §10 风险 | WP1–WP4 各自验收；期子卡 #735，排期见 [m9-workflow-agent.md](../plan/wbs/m9-workflow-agent.md) |

### D.1.21 插件管理面提案 §→WP 映射（#694，2026-12-11 accepted-design，随 v0.6.0 交付）

| [plugins-admin.md](../proposals/plugins-admin.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 事实基线 / §3 裁决要点 / §9 非目标 | M9.7 全包（#743–#747） |
| §4 命令面 | WP1（`plugins.list` / `get` / `validate`，#743）→ WP3（install / enable / disable / activate / rollback，#745）→ WP4（`plugins.uninstall`，#746） |
| §5 capability 差集与确认 | M9.7-WP2（#744） |
| §6 状态机与幂等 / §7 错误码 | M9.7-WP3（#745）；WP4（#746，uninstall 引用与 purge） |
| §8 spec §9.2 契约行 | M9.7-WP5（#747） |
| §10 风险 / §11 验收 / §12 排期 | WP1–WP4 各自验收；期子卡 #742 |

### D.1.22 外部对话会话模型提案 §→WP 映射（#923，2026-12-19 accepted-design）

| [external-conversation-session-model.md](../proposals/external-conversation-session-model.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11 全包；M11-WP7 复核非目标 |
| §4.1 ConversationTarget 值对象 / §4.2 peer 语义与各渠道规范化 | M11-WP1 |
| §4.3 出站投递目标 / §4.4 Binding 与群聊独占 | M11-WP2 |
| §4.5 管理面来源投影 | M11-WP3 |
| §4.6 名称元数据与缓存 | M11-WP4 |
| §4.7 面板展示与只读边界 | M11-WP5 |
| §4.8 记忆与隐私边界 | M11-WP2（独占校验）；WP7 复核 |
| §4.9 兼容与迁移 / §4.10 新 Channel 接入检查表 | M11-WP2（热换不迁移）、M11-WP6（迁移指引与检查表） |
| §5 契约变更清单 | M11-WP6 |
| §6 验收口径（E1–E17） | M11-WP1–WP6 各自范围；WP7 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #926 与 M11-WP1–WP7（#927–#933） |
| §9 风险与兼容性 / §10 未验证与来源 | M11-WP4（名称查询真机）、WP5（sebas-web 消费核对）、WP7 回写 |

### D.1.23 AMF 与批量导入提案 §→WP 映射（#161，2026-12-19 accepted-design）

| [agent-manifest-format.md](../proposals/agent-manifest-format.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11.2 全包；M11.2-WP6 复核非目标 |
| §4.1 AMF v1 文档 / §4.2 人格来源四选一 | M11.2-WP1 |
| §4.3 `agents.d/` 装载与覆盖 | M11.2-WP2 |
| §4.4 批量导入通路 | M11.2-WP3 |
| §4.5 模板格式折回 AMF | M11.2-WP4 |
| §5 契约变更清单 | M11.2-WP5 |
| §6 验收口径（E1–E15） | M11.2-WP1–WP4 各自范围；WP6 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #935 与 M11.2-WP1–WP6（#936–#941） |
| §9 风险与兼容性 / §10 未验证与来源 | M11.2-WP3（写命令双落点）、WP6（三平台 watch 与导入耗时）回写 |

### D.1.24 Agent 记忆分层提案 §→WP 映射（#949，2026-12-20 accepted-design）

| [agent-memory-layers.md](../proposals/agent-memory-layers.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11.3 全包；M11.3-WP7 复核非目标 |
| §4.1 五层文件与读写原语 / §4.6 USER.md 隐私最小化 / §4.7 配置 | M11.3-WP1 |
| §4.2 启动注入 | M11.3-WP2 |
| §4.3 HISTORY 追加 / §4.4 每日笔记与检索层 | M11.3-WP3 |
| §4.5 巩固 fiber | M11.3-WP4（§4.6 的过滤接线同包） |
| §4.8 管理面 `memory.*` 命令闭集 | M11.3-WP5 |
| §5 契约变更清单 | M11.3-WP6 |
| §6 验收口径（E1–E18） | M11.3-WP1–WP5 各自范围；WP7 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #955 与 M11.3-WP1–WP7（#956–#962） |
| §9 风险与兼容性 / §10 未验证与来源 | M11.3-WP4（巩固输入规模）、WP7 回写 |
### D.1.25 workflow 运行回执通道提案 §→WP 映射（#948，2026-12-20 accepted-design；D.1.24 归同日入排的 #949）

| [workflow-report-channel.md](../proposals/workflow-report-channel.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11.4 全包；M11.4-WP5 复核非目标 |
| §4.1 字段形态 / §4.5 装载期校验 | M11.4-WP1 |
| §4.2 模板变量最小集 / §4.4 投递、幂等与账本 / §4.6 与审批、hook 门面的关系 | M11.4-WP2 |
| §4.3 与恢复的时序 | M11.4-WP3 |
| §4.7 兼容与迁移 / §5 契约变更清单 | M11.4-WP4 |
| §6 验收口径（E1–E13） | M11.4-WP1–WP3 各自范围；WP5 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #963 与 M11.4-WP1–WP5（#964–#968） |
| §9 风险与兼容性 / §10 未验证与来源 | M11.4-WP3（等待态无回执）、WP5（真实渠道出站与 cron 链路）回写 |
### D.1.26 transcript 全文检索提案 §→WP 映射（#950，2026-12-20 accepted-design）

| [transcript-full-text-search.md](../proposals/transcript-full-text-search.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11.5 全包；M11.5-WP6 复核非目标 |
| §4.1 索引范围与键 / §4.2 文本规范化与查询规范化 / §4.4 存储层单点与收敛 | M11.5-WP1 |
| §4.3 增量索引与存量回填 / §4.5 删除同步与重建 / §4.6 装配与热更新 | M11.5-WP2 |
| §4.4 模型侧 `session.search` 与工具面不变项 | M11.5-WP3 |
| §4.4 管理面 `sessions.search` | M11.5-WP4 |
| §4.7 兼容与迁移 / §5 契约变更清单 | M11.5-WP5 |
| §6 验收口径（E1–E16） | M11.5-WP1–WP4 各自范围；WP6 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #970 与 M11.5-WP1–WP6（#971–#976） |
| §9 风险与兼容性 / §10 未验证与来源 | M11.5-WP2（连接争用）、WP6（性能基线）回写 |
### D.1.27 compaction 触发补全提案 §→WP 映射（#951，2026-12-20 accepted-design）

| [compaction-token-trigger.md](../proposals/compaction-token-trigger.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11.6 全包；M11.6-WP5 复核非目标 |
| §4.1 估算口径 / §4.6 配置链 | M11.6-WP1 |
| §4.2 触发判定 / §4.3 锚点与封口 / §4.5 与闲置封口、`/new` 的关系 | M11.6-WP2 |
| §4.4 usage 校准 | M11.6-WP3 |
| §4.7 兼容与迁移 / §5 契约变更清单 | M11.6-WP4 |
| §6 验收口径（E1–E15） | M11.6-WP1–WP4 各自范围；WP5 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #979 与 M11.6-WP1–WP5（#980–#984） |
| §9 风险与兼容性 / §10 未验证与来源 | M11.6-WP5（实测段）回写 |
### D.1.28 控制台 /fork 斜杠指令提案 §→WP 映射（#946，2026-12-20 accepted-design）

| [console-fork-command.md](../proposals/console-fork-command.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2.8 非目标 | M10.6 全包；M10.6-WP4 复核非目标 |
| §2.1 注册元数据 / §2.2 参数解析 / §2.6 取号单点 | M10.6-WP1 |
| §2.3 父会话映射 / §2.4 准入与审批 / §2.5 会话态闸 / §2.6 执行模型与回执 | M10.6-WP2 |
| §2.7 与 chat-slash-commands.md 的关系 / §3 契约变更清单 | M10.6-WP3 |
| §4 验收口径（E1–E10） | M10.6-WP1–WP2 各自范围；WP4 核验 |
| §5 工作包切片 / §7 裁决记录 | 期子卡 #986 与 M10.6-WP1–WP4（#987–#990） |
| §6 风险与兼容性 / §8 未验证与来源 | M10.6-WP4（实测段）回写 |
### D.1.29 compaction run 终态封口提案 §→WP 映射（#985，2026-12-20 accepted-design）

| [compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与差距 / §3 目标与非目标 | M11.7 全包；M11.7-WP5 复核非目标 |
| §4.1 适用判定 / §4.6 workflow 级关闭开关 | M11.7-WP1 |
| §4.2 run 起始登记与 agent 口径 | M11.7-WP2 |
| §4.3 触发点 / §4.4 封口过程与小段口径 / §4.5 并发与晚到回写 / §4.7 失败语义与可观测性 | M11.7-WP3 |
| §4.8 兼容与迁移 / §5 契约变更清单 | M11.7-WP4 |
| §6 验收口径（E1–E18） | M11.7-WP1–WP4 各自范围；WP5 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #992 与 M11.7-WP1–WP5（#993–#997） |
| §9 风险与兼容性 / §10 未验证与来源 | M11.7-WP5（实测段）回写 |

### D.1.30 Admin 命令自动注册提案 §→WP 映射（#1010，2026-12-21 accepted-design）

| [admin-command-auto-registry.md](../proposals/admin-command-auto-registry.md) 章节 | 实现承载 WP |
|---|---|
| Problem / Desired outcome / 调研与定稿边界 | M10.1 全包；WP5 复核非目标 |
| Suggested approach：自动发现 / 类型化 handler / 域 adapter / 增量迁移 | M10.1-WP1–WP4 |
| Acceptance criteria / Risks and open questions | M10.1-WP1–WP4 各自范围；WP5 独立核验与回写 |
| 排期与容量裁决 | 期子卡 #1019 与 M10.1-WP1–WP5（#1020–#1024） |

### D.1.31 MCP 能力面接入收尾提案 §→WP 映射（#1000，2026-12-21 accepted-design）

| [mcp-client-wiring.md](../proposals/mcp-client-wiring.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M12 主期全包；M12-WP3 复核非目标与裁决口径 |
| §4 配置模型与装载校验 | M12-WP1（#1016） |
| §5 Client Manager / §6 工具桥接与权限 / §7 generation 热更新 | M12-WP2（#1017），含 workflow 授权 |
| §8–§13 管理面、失败矩阵、回写、验收、切片与风险 | M12-WP3（#1018）聚合管理面、独立验收与 m12-gate；WP1/WP2 随包回写；期子卡 #1015 聚合 #1016–#1018 |

### D.1.32 webhook 公网暴露安全加固提案 §→WP 映射（#1003，2026-12-21 accepted-design）

| [webhook-ingress-security.md](../proposals/webhook-ingress-security.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与缺口 / §3 目标与非目标 | M12.2 全包；M12.2-WP5 复核非目标 |
| §4.1 配置形状与装载校验 / §4.2 凭据：vault 与 CLI | M12.2-WP1（#1026） |
| §4.3 请求分类与鉴权顺序 / §4.4 HMAC 签名、时间窗与防重放 | M12.2-WP2（#1027） |
| §4.5 限流 / §4.6 告警与可观测 | M12.2-WP3（#1028） |
| §4.7 热更新与并发 / §4.8 兼容与迁移 / §5 契约变更清单 | M12.2-WP1–WP4 各自范围；WP4 回写 |
| §6 验收口径（E1–E16） | M12.2-WP1–WP4 各自范围；WP5 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #1025 与 M12.2-WP1–WP5（#1026–#1030） |
| §9 风险与兼容性 / §10 未验证与来源 | M12.2-WP5（实测段）回写 |
