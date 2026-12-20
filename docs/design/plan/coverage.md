# development-plan D. 覆盖矩阵与开放问题

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md) ｜ 上一节：[C](first-iteration.md) ｜ 下一节：[E](risks.md)

## D. 覆盖矩阵与开放问题

### D.1 design.md 16 章 → WP 映射（设计覆盖完整性自查）

| design.md 章节 | 实现承载 WP |
|---|---|
| §1 执行摘要 / §2 目标与非目标 | 全局：各 M-gate（非目标=不建，无 WP） |
| §3 三正交+路由+配置树 | M0-WP2（配置骨架）→ M1-WP1（数组化+路由）→ M5.0-WP3（#274 应用根目录与配置内相对路径）→ M11-WP2（路由对话形态维度与群绑定独占）→ M11.2-WP2（`agents.d/` 装载与主配置覆盖） |
| §4 分层架构+Crystal 要点 | M0-WP5（总线/worker）→ M0-WP3（持久层）→ 各渠道/管理面 WP 分层落位 |
| §5 多账号（生命周期/三渠道） | M1-WP1~WP7 → M10.2-WP3–WP5/WP7（微信、QQ 新渠道与 Telegram Managed Bots）→ M10.3-WP1–WP3（钉钉 Stream 渠道）→ M11-WP1（外部对话目标与全渠道入站规范化） |
| §6 会话与记忆 | M0-WP3（FTS5+JSONL 双写）→ M0-WP6（记忆读写工具）→ M0-WP6b（SKILL.md 加载器，A7）→ M11-WP1/WP3（会话键 peer 即对话目标、来源投影） |
| §7 编排 | M2-WP1~WP6 → M9.2-WP1–WP4（编排写命令）→ M9.6-WP1–WP5（workflow 执行 Agent）→ M10-WP1–WP7（无人值守恢复与对账）→ M10.4-WP1–WP6（workflow 写命令闭环：校验同源、写后对账、文件可管与列表语义）→ M11.4-WP1–WP5（workflow 运行回执通道：`report` 块校验、终态回执与恢复收口单报） |
| §8 协作 | M3-WP1~WP3 → M10.5-WP1–WP5（Agent 模板与角色卡同层：模板库、实例化契约与治理） |
| §9 管理面 | M0-WP7（NDJSON）→ M1-WP9（HTTP）→ M1-WP8（reload 命令）→ M2-WP6（runs API）→ M3-WP6（插件生命周期 API）→ M9.1（Web 管理台）→ M9.2–M9.5、M9.7（管理命令，见 D.1.15–D.1.21）→ M10-WP2/WP4（恢复投影与处置）→ M10.2-WP1/WP8（onboarding.verify 与渠道入口）→ M10.3-WP4/WP5（配对码命令与钉钉入口）→ M10.4-WP2–WP4（写前查重与写后对账、删除与定位前置、`workflows.list` 四段语义）→ M11-WP3/WP5（`sessions.list` 结构化来源与面板分组只读视图）→ M11.2-WP3/WP5（`agents.import` 与 `agents.list.origin`） |
| §10 安全模型 | M0-WP6（registry risk/replay）→ M1-WP7（keyring）→ M2-WP4（审批）→ M3-WP5（沙箱）→ M9.6-WP1/WP4（workflow `agent` 装载校验 fail-closed）→ M10-WP3–WP7（恢复防重、对账与负例）→ M10.2-WP1–WP9（验证码与上下文秘密、端点白名单、默认访问与许可闸）→ M10.3-WP1–WP6（未配对 fail-closed、配对码一次性、`sessionWebhook` 保护）→ M11-WP2/WP4（群绑定独占 fail-loud、名称缓存不进凭据与 LLM） |
| §11 配置热更新 | M1-WP8（+EX-W1-03 前置冒烟）→ M5.0-WP3（启动根目录与数据路径固定，变更须重启）→ M9.2-WP2（workflow 热重载）→ M9.4-WP2（providers 写管线先验后换）→ M10.2-WP2/WP6（热更新启停与 Telegram 凭据迁移）→ M10.3-WP2（Stream 长连接启停幂等）→ M11.2-WP2（`agents.d/` 目录 watch） |
| §12 插件脚本层 | M3-WP4（子进程/DSL/精确 action+hook 派发）→ M3-WP5（21 hook 注入与沙箱）→ M3-WP6（包与生命周期）→ M9.7-WP1–WP4（`plugins.*` 九命令与 capability 确认闸门） |
| §13 目录结构 | 全 WP 的模块归属总表（A 节各包「范围」字段已逐一对齐 §13 目录；**skills/ 归 M0-WP6b、providers/ 归 M0-WP5 实例池骨架——原隐含承载现显式声明**） |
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
