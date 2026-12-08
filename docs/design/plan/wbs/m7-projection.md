# development-plan M7 · 受控投影、撤销审计、TUI Agent、Skill 沉淀、运行指标与网页工具（39.5–64.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M6](m6-calendar-mirror.md) ｜ 下一节：[B](../schedule/README.md)

### M7 · 受控投影、撤销审计、TUI Agent、Skill 沉淀、运行指标与网页工具——估时合计 39.5–64.5 pd（v0.5.0）

> 依据：[proposals/commitments-calendar-integration.md](../../proposals/commitments-calendar-integration.md) §6.1 接入深度 3、§6.4、§9 首闭环第 6 条；[tui-agent-view.md](../../proposals/tui-agent-view.md) §3–§4、§9（M7.3，#417）；[skill-sedimentation.md](../../proposals/skill-sedimentation.md) §4–§10（M7.4，#441）。
> 续：[tui-runtime-metrics.md](../../proposals/tui-runtime-metrics.md) §4–§12（M7.5，#449）；[web-search-fetch.md](../../proposals/web-search-fetch.md) §5–§15（M7.6，#458）；[tui-conversational-console.md](../../proposals/tui-conversational-console.md) §Desired outcome（M7.8，#579）。
> 期定位：向**独立 Sebas 日历**（或用户指定目标）写 WorkSession/截止标记，可整体启停、可审计、可整批撤销；不接管外部对象所有权；TUI 以 Agent 为主轴，提供 Agent / Today / Commitments 三 Tab 并展示运行指标；TUI 渲染底座按 M7.8 重构（termisu + backdrop + widget）；建立 skill 沉淀闭环；提供本地优先的网页搜索与正文抓取。
> 期门禁：调度四条全绿 + **真机写→撤销 round-trip 实测**（E.1#11 就绪时；未就绪按 B.3 第 6 条降级为回放就绪 + 产品面标注，不发 v0.5.0）+ fail-closed 实测 + M7.3 六包 + M7.4 五包 + M7.5 五包 + M7.6 五包 + M7.8 六包端到端验收。

**M7.0-WP1 投影/撤销批次契约定稿**（1 pd）
- 目标：写出去的每一笔都能整批收回。
- 范围：投影目标（独立 Sebas 日历优先）；批次身份（一次计划批次 = 一个撤销单元）；写幂等键；整体启停开关；审计字段（谁批的、写了什么、结果、撤销状态）；涉及他人默认需确认 [来源: 提案 §6.1、§6.4]。
- 交付物：契约文档短篇（并入 calendar-adapter-contract.md）。
- 依赖：M6.4 门禁。
- 验收：评审通过；每条写操作都能追溯到批次与批准人。
- **写权限账户依赖（CodeRabbit 问：M7 需要哪些 provider 账户）**：M7 与 M6 的账户需求**不同**——M6 只需只读 scope，M7 需**写权限**，因此不能复用 M6 的只读账户授权结论。首版目标为**独立 Sebas 日历**（提案 §6.1 深度 3），最小账户要求：①一个专门的 Sebas 日历（在 Google 或 CalDAV 上新建，**不复用用户主日历**，避免误写个人事务）；②该日历的写 scope（Google `calendar.events` 或 CalDAV 对该集合的写权限）；③撤销验证需要一个可清理的测试日历。以上并入 E.1#11；若 M7 开工前未就绪，M7.1-WP1 只交「写路径 + 幂等 spec（假 provider 回放）」，M7 门禁按 B.3 第 6 条列未验证项，**不发 v0.5.0**。
- 风险：无实质风险。

**M7.1-WP1 独立 Sebas 日历写路径 + 整体启停**（2–4 pd）
- 目标：WorkSession 与截止标记可投影，重复执行不重复写。
- 范围：写路径（新建/更新时间块与截止标记）；幂等键防重复；部分写失败标 `partial_failure` 不显示全量成功；整体启停（停用即不再写，已写按用户选择保留或清理）；能力探测失败则不写并 fail-closed。
- 交付物：写路径 + 幂等/部分失败 spec。
- 依赖：M7.0-WP1。
- 验收：同一 WorkSession 重放不产生第二事件；部分失败可见且可重试；无权限时不写。
- **真机段依赖（E.1#11）**：账户就绪时，用**专职 Sebas 日历**（E.1#11 定义，非用户主日历）跑一轮「写→读回→撤销→读回为空」，证据进 m7-gate.md；未就绪时本包只交假 provider 回放 spec，真机段在 M7 门禁列「未验证」且 **v0.5.0 不发**（与 M6 的 E.1#9 只读账户互不顶替）。
- 风险：外部日历可能拒绝时间块粒度——首版允许多 WorkSession 合并为一块并在映射表记录。[推演]

**M7.1-WP2 批次撤销、审计与管理面**（2–3 pd）
- 目标：撤销覆盖整批，结果可见。
- 范围：整批撤销（逐条撤销 + 失败逐条可见）、审计查询（批次/时间/结果）、管理面命令（`projections.list/revoke`）、无权限或结果不确定 fail-closed。
- 交付物：撤销 + 审计 + 命令集 spec。
- 依赖：M7.1-WP1。
- 验收：撤销一批 5 条中 1 条失败时界面显示 4 成功 1 失败，不报全成功；撤销后映射表状态一致。
- 风险：外部已改动的对象撤销会丢用户手工修改——撤销前做版本比对，不一致标 `conflicted` 交用户决定。[推演]
  - 撤销器 `ProjectionRevoker`（`src/orchestration/calendar/projection_revoke.cr`）以批次为单元，
    只撤 `created` / `updated` / `adopted`，其余成员记 `skipped`；版本比对不符标 `conflicted` 并保留
    `pending`，不覆盖用户改动；远端已不存在记 `already_absent` 视为已撤销。
  - schema v16：`projection_members.sync_state`、`projection_batches.revoked_by` / `revoked_at`；
    `projections.list` 返回成员计数（`written` / `revoked` / `failed` / `conflicted`），
    支持按状态、批次与 `[since, before)` 时间窗过滤。
  - 管理面 `projections.list` / `projections.revoke`（IPC 与 HTTP 双入口同源，
    `src/admin/projection_admin.cr`）；未装配撤销器、投影停用、目标不在允许清单均 503 / 403
    fail-closed，零远端调用。
  - 验收证据：`spec/orchestration/calendar/projection_revoke_spec.cr` 覆盖「4 成功 1 失败」、
    `conflicted`、`skipped`、`absent`、停用零远端与重复撤销幂等；
    `spec/admin/projection_admin_spec.cr` 覆盖命令集过滤、参数校验、双入口鉴权与未装配 503。
  - 未落地：真实 provider 的 `revoke` 尚无 transport 实现，gateway 以 `revoker: nil` 装配，
    线上 `projections.revoke` 恒 503；真机段仍待 E.1#11，M7 门禁按未验证列示。

**M7.2-WP1 M7 门禁与 v0.5.0 发布**（1–2 pd）
- 目标：期收口。
- 范围：提案 §9 第 6 条验收（明确授权后写入、展示同步与撤销结果）；M7.3 六包、M7.4 五包、M7.5 五包与 M7.6 五包验收；`docs/design/review/m7-gate.md`；tag `v0.5.0`。
- 交付物：m7-gate.md + tag。
- 依赖：M7.1 门禁 + M7.3-WP6、M7.4-WP5、M7.5-WP5、M7.6-WP4、M7.8-WP6 全部完成。
- 验收：撤销与 fail-closed 实测留证；三 Tab 与 New Agent 向导端到端验收留证；skill 沉淀全链与审批/恢复路径留证；运行指标全链与重连对账留证；网页工具默认关闭、SSRF 拒绝与热更新留证；TUI 渲染底座 21 条验收与八项特有验收留证（[m7-gate.md](../../review/m7-gate.md)）；发版说明列明「不做全字段/全对象双向」。
- 风险：任一子期验收缺席即 No-Go。

### M7.3 TUI Agent 视图与团队管理——4–6.5 pd（2026-12-02 追加，#417）

> 依据：[tui-agent-view.md](../../proposals/tui-agent-view.md) §3–§4、§9。Maintainer 2026-12-02 裁决 accepted-design，并批准 WP1–WP6 全量纳入 M7；M7 由 4 包 / 6–10 pd / 2 块扩为 10 包 / 10–16.5 pd / 约 4 块。

**M7.3-WP1 `sessions.list` 迁移与 Agent IPC/事件**（1–1.5 pd）
- 目标：补齐 Agent 主轴所需的后端契约。
- 范围：与 #411 合并落地 `sessions.list` 过滤与 `sessions` 表迁移回填；补齐 subagent / fork / collaboration 写路径；新增 `agents.create` / `agents.update` 与 `agent.created` / `agent.updated` 事件。
- 交付物：过滤与迁移、Agent IPC、事件发布点及 spec。
- 依赖：#411（M6.7-WP2）。
- 验收：迁移后键集合覆盖全部历史会话；创建失败不留残骸；更新拒绝改 `agent_id`；事件在事务提交后发布；`crystal spec` 全绿。
- 风险：与 #411 同改 `src/platform/store/`，必须串行合并。

**M7.3-WP2 TUI Agent 左栏与三 Tab 骨架**（0.5–1 pd）
- 目标：左栏改为 Agent 列表，建立三 Tab 顶层状态机。
- 范围：Agent 状态聚合与排序、选择与显隐、`Ctrl-T` 循环切换；预设 `Ctrl-N` / `Ctrl-E` 入口。
- 交付物：Agent 左栏、Tab 骨架与 spec。
- 依赖：#429（M7.3-WP1）、#268（M6.5-WP5）。
- 验收：左栏只列已知 Agent；状态与排序有 spec；Tab 切换不丢内部状态；对话输入不受影响。
- 风险：状态词必须复用 #403 枚举，empty 仅为派生显示。
  - `src/admin/tui/agent_roster.cr` 是状态聚合与排序的唯一定义处：四档 `active > idle > dormant > empty`，
    5 分钟窗口闭区间、时间戳解析失败按不活跃；排序＝状态 → 最近活跃倒序 → `agent_id`。
  - 左栏 `widget/agent_list.cr`（` Agents` / `▸` / `(状态)` / 首 tag / 底部 `+ New Agent`）只排版，
    `agents.list` 未返回时退回 Session 列表；`slots` 是渲染与鼠标命中的同一份布局口径。
  - 三 Tab `ConsoleTab` + `Ctrl-T`，帧首固定两行（`Layout::HEADER_HEIGHT`），切 Tab 不动草稿与选中；
    Today / Commitments 主区暂为占位（归 #431 / #432）；`Ctrl-E` 冲突与 `Ctrl-N` 待 #454 记在契约。
  - 验收证据：`spec/admin/tui/agent_roster_spec.cr` 15 例，`spec/admin/tui/` 全量 123 例全绿；
    未实测真终端手工交互（沿用 #585 的管道 stdin 限制）。

**M7.3-WP3 TUI Agent Tab：元数据、编辑与 Session 列表**（0.5–1 pd）
- 目标：Agent Tab 展示元数据、编辑模式与 Session 列表。
- 范围：元数据区、`Ctrl-E` 编辑、`sessions.list` 消费、Fork 缩进、Archived 折叠、归档只读。
- 交付物：Agent Tab、编辑模式与 spec。
- 依赖：#430（M7.3-WP2）、#413（M6.7-WP4）。
- 验收：编辑只提交显式字段；Session 列表按 Agent 过滤；归档会话保持只读；`crystal spec` 全绿。
- 风险：不得另建一套会话状态或归档回放语义。

**M7.3-WP4 TUI Today Tab：六段视图与日终四操作**（1–1.5 pd）
- 目标：把 #72 / #74 的 Today 能力接入 TUI。
- 范围：六段视图、30 秒轮询、`Ctrl-R` 刷新、`Ctrl-D` 四操作模态、RFC3339 改期与拒绝面。
- 交付物：Today Tab、日终模态与 spec。
- 依赖：#430（M7.3-WP2）。
- 验收：六段顺序与空态正确；四操作参数正确；overdue / `due_wall` 改期禁用；`crystal spec` 全绿。
- 风险：不做 WorkSession Pin，不新增实时事件。

**M7.3-WP5 TUI Commitments Tab：列表、过滤与详情**（0.5–1 pd）
- 目标：提供持久意图的只读查询面。
- 范围：状态徽标、列表、`/` 过滤、详情、轮询与手动刷新。
- 交付物：Commitments Tab、过滤与详情视图及 spec。
- 依赖：#430（M7.3-WP2）。
- 验收：列表、过滤、详情与空态符合设计；`crystal spec` 全绿。
- 风险：不复制 Commitment 状态机写入口。

**M7.3-WP6 New Agent 向导、端到端验收与文档回写**（0.5 pd）
- 目标：闭合 M7.3 实施范围。
- 范围：最少 2 步向导、ID 校验、创建回执、三 Tab 端到端验收、`tui-conversational-console.md` §6.1 与 `fork-join-lifecycle.md` §5.1 回写。
- 交付物：New Agent 向导、`m7-gate.md` 验收记录、文档回写与 spec。
- 依赖：#431、#432、#433（M7.3-WP3–WP5）。
- 验收：创建成功自动选中新 Agent；三 Tab 验收有证据；文档门禁 FAIL=0；`crystal spec` 全绿。
- 风险：不得以文档回写替代端到端实测。

### M7.4 Skill 沉淀闭环——8.5–13.5 pd（2026-12-02 追加，#441）

> 依据：[skill-sedimentation.md](../../proposals/skill-sedimentation.md) §4–§10。Maintainer 2026-12-02 勾选 Q1=A、Q2=A、Q3=A、Q4=A，裁决 accepted-design 并批准纳入 M7；M7 由 10 包 / 10–16.5 pd / 约 4 块扩为 15 包 / 18.5–30 pd / 约 7 个串行执行块；理论工期 3.7–6 周，含溢出顺延按执行块口径约 7 周。

**M7.4-WP1 技能库模型与生产接线**（1.5–2.5 pd，#447）
- 目标：把静态 SKILL.md loader 真正接入 Agent 与 fork 生产链。
- 范围：`<SEBAS_HOME>/skills/` 扁平技能库；loader 校验；`AgentConfig.skills` allowlist；恢复 `agent_turn` 与 `handle_fork_command` 加载/渲染；`role` 角色卡过滤。
- 交付物：技能库模型、生产接线与 spec。
- 依赖：无本期前置；沿用 #54 模板/角色卡语义。
- 验收：Agent turn 与 fork 的 prompt 真实包含允许集合；非法名称、坏 frontmatter、空正文与超限文件有回归测试；`crystal spec` 全绿。
- 风险：不得只测 loader 而漏生产调用点。
  - 根目录 `Skills.root(home)` = `<SEBAS_HOME>/skills/`，由 Gateway 构造期经 `HomeResolver` 解析一次，**不**跟 `gateway.data_dir`（技能是用户手写内容，不是运行时数据）。解析失败**关闭技能库**（空库 + WARN），不退回第二处目录。
  - 校验：名称 `[a-z0-9][a-z0-9._-]*`、≤64；**目录名须与 frontmatter `name` 一致**；frontmatter 必须是合法 YAML mapping；`description` 与正文非空；单文件 64 KiB。坏文件转 `SkillError` 值、逐条隔离。
  - allowlist 三态：`nil` = 该视距全集、非空 = 指定名称、`[]` = 一个都不要。
  - 角色卡隔离：`role=nil`（主 turn）只注入**通用技能**，带 `role:` 的角色卡只进匹配角色的 fork 分身。
  - 未实现（分属后续包）：渐进式披露（§7，WP3 #446）、工具面（§5，WP2 #445）、后台 review（§6，WP3）、usage/curator 治理（§8，WP4 #444）。WP1 仍是全量注入正文。
  - 未覆盖：对话流内 `ForkTool`（`src/tools/fork_tool.cr`）不含在 WP1 的 Automation scope 内，其分身技能面仍为空，留给 WP2/WP3 接线。

**M7.4-WP2 技能工具面、安全与审批**（2–3 pd，#445）
- 目标：提供受限、可审计的技能读写工具面。
- 范围：`skills.list` / `skills.view` / `skills.manage`；create/patch/write_file/remove_file/archive；批量原子回滚；路径、symlink、大小与注入防护；破坏性写审批。
- 交付物：技能工具面、安全校验、审批接线与 spec。
- 依赖：#447（M7.4-WP1）。
- 验收：正常与失败路径全覆盖；批量失败全回滚；`lock` 拒绝写；archive 不永久删除；`crystal spec` 全绿。
- 风险：首版不执行 `scripts/`，不支持远端安装。

**M7.4-WP3 后台 review 与渐进式披露**（2.5–4 pd，#446）
- 目标：从任务中提炼技能，并把全量注入改为按需加载。
- 范围：受限后台 review；候选生成与默认审批；更新优先级；system prompt 紧凑索引；`skills.view` 正文与 references 按需读；变更通知与 cache 稳定。
- 交付物：后台 review、审批流、渐进式披露与 spec。
- 依赖：#445（M7.4-WP2）。
- 验收：review 候选进入审批，批准后落盘并记 ledger；一次性/未验证内容不自动固化；prompt 只含索引；`crystal spec` 全绿。
- 风险：review 触发间隔必须可配置，避免无界 token 成本。

**M7.4-WP4 usage/curator sidecar 治理**（1.5–2.5 pd，#444）
- 目标：为技能库提供 usage、审计与生命周期治理。
- 范围：`.usage.json`、`.ledger.jsonl`、pin/lock、stale/archive/restore；原子写与串行锁；损坏 sidecar 按无证据处理；LLM 合并默认关闭。
- 交付物：usage/ledger、生命周期治理与 spec。
- 依赖：#445（M7.4-WP2）。
- 验收：计数与时间戳正确；pin/lock 语义正确；archive/restore 不丢内容不覆盖；损坏 sidecar 不自动归档；`crystal spec` 全绿。
- 风险：不得把 sidecar 损坏当作可归档证据。

**M7.4-WP5 端到端验收与文档回写**（1–1.5 pd，#443）
- 目标：闭合 M7.4 实施范围并留下可复现证据。
- 范围：任务执行 → review 候选 → 审批 → 落盘 → 按需加载 → usage/archive/restore 全链；Agent turn 与 fork role 两条接线；回写 `spec/12-plugin-layer.md`、M7.4 WBS 与 `m7-gate.md`。
- 交付物：端到端验收记录、`m7-gate.md` 更新、文档回写与 spec。
- 依赖：#446（M7.4-WP3）、#444（M7.4-WP4）。
- 验收：全链与审批拒绝路径有证据；调度四条、verify docs、check_docs 全绿；非目标零越界；#90 在 WP5 完成前保持阻塞。
- 风险：不得以文档回写替代端到端实测。
- **实施记录（#443 回填）**：WP2–WP5 均已交付（PR #608/#619/#621/#622），门禁与端到端证据见 [`m7-gate.md`](../../review/m7-gate.md) 的「M7.4 Skill 沉淀闭环验收」节。

### M7.5 TUI 实时运行指标——6–9.5 pd（2026-12-02 追加，#449）

> 依据：[tui-runtime-metrics.md](../../proposals/tui-runtime-metrics.md) §4–§12。Maintainer 2026-12-02 勾选 Q1=A/Q2=A/Q3=A，裁决 accepted-design 并批准入 M7；M7 由 15 包 / 18.5–30 pd / 约 7 块扩为 20 包 / 24.5–39.5 pd / 约 9 块。

**M7.5-WP1 Provider 流式与 usage/attempt 归一化**（2–3 pd，#451）
- 目标：补齐 TTFT、tokens/s 与缓存命中率所需的原始数据。
- 范围：OpenAI/Anthropic SSE 流式解析（首文本 delta、usage-only 尾块、错误帧、断流与超时）；usage 归一化；`ResilientProvider` 按 attempt 采集指标；FakeProvider 确定性流式脚本。
- 交付物：Provider 流式接口、usage 归一化、attempt 指标与 `spec/providers/` 回归。
- 依赖：无本期前置；#439 的 `ResilientProvider` 已入 main 作为 attempt 归属基线。
- 验收：mock SSE 覆盖首文本、usage-only 尾块、缓存字段、错误帧与断流；缺失 usage 保持 `nil` 不伪造 0，非法负数被拒；重试/备用模型只归属成功 attempt，退避不计入 TTFT/generation_ms；调度四条全绿。
- 风险：不得把失败 attempt 或退避时间混入最终成功 attempt。

**M7.5-WP2 Runtime 请求指标与事件**（1.5–2.5 pd，#452）
- 目标：为每次 LLM 请求建立稳定身份并发布指标事件。
- 范围：`request_id` 绑定 `session_key/turn_id/round`；started/progress/completed/failed 事件；首文本立即发布、后续 200–250ms 节流；`llm.request.after` 的 `usage` 改为真实归一化值；retry/fallback 计数。
- 交付物：Runtime 指标与事件发布、hook usage 接线及 `spec/agents/` 测试。
- 依赖：#451（M7.5-WP1）、#447（M7.4-WP1），避免与 skill 生产接线同时改 runtime。
- 验收：事件身份、轮次、节流与失败路径有单测；正文与凭据不入指标事件；多轮工具调用逐请求独立 `request_id`，工具时间不计入 tokens/s；调度四条全绿。
- 风险：节流窗口过大将丢失 TTFT 精度，须以首 token 不受节流约束兜底。

**M7.5-WP3 IPC capability、事件与快照**（1–1.5 pd，#453）
- 目标：提供实时事件与断线对账快照，使 TUI 在事件丢弃后恢复状态。
- 范围：hello caps 增加 `llm.metrics`（`VERSION` 不变）；转发四类指标事件；只读命令 `llm.metrics.snapshot {session_key}`；进程内有界注册表保留当前/最近请求与最近 5 次均值；快照带 `last_request_id`。
- 交付物：IPC capability、事件、快照命令、有界注册表与 `spec/admin/ipc/` 测试。
- 依赖：#452（M7.5-WP2）、#429（M7.3-WP1），避免与 `sessions.list`/IPC 迁移并行改同一分发面。
- 验收：旧客户端不声明该 cap 时行为不变；快照覆盖活跃请求、最近终态、最近 5 次均值、未知会话与有界淘汰；事件只含身份与数值；调度四条全绿。
- 风险：注册表无界会让长跑进程内存持续增长，条目上限必须硬编码可测。

**M7.5-WP4 TUI 指标栏与重连对账**（1–1.5 pd，#454）
- 目标：按选中会话展示 `ctx / ttft / tok/s / cache`，可展开详情。
- 范围：可折叠指标栏与详情（最近 5 次均值、retry/fallback、最终模型）；请求进行中不估算上下文，缺失值 `n/a`、旧值 `stale`；只应用当前会话事件，迟到进度忽略；切换会话与重连后走快照并按 `last_request_id` 去重。
- 交付物：TUI 指标栏、详情与状态管理、快照对账及 `spec/admin/tui/` 测试。
- 依赖：#452、#453、#430（M7.3-WP2）、#268（M6.5-WP5）。
- 验收：单测覆盖会话切换、迟到事件、`stale`/`n/a`、进行中不估算与重连去重；真机记录证明指标栏不遮挡对话与输入、窄终端可折叠；旧 TUI 行为不变；调度四条全绿。
- 风险：不得另建一套会话状态或复制 M7.3 的布局语义。

**M7.5-WP5 端到端验收与文档回写**（0.5–1 pd，#455）
- 目标：闭合 M7.5 并留下可复现证据。
- 范围：真实 provider 的上下文/TTFT/tokens/s/缓存命中率；重试与备用模型归属；工具调用轮；TUI 断线重连；回写 `spec/04-architecture.md`、`spec/09-admin-protocol.md`、M7.5 WBS 与 `m7-gate.md`。
- 交付物：端到端验收记录、`m7-gate.md` 更新、文档回写与必要 spec。
- 依赖：#454（M7.5-WP4）。
- 验收：全链与失败/重试路径有证据；缺失 usage 不显示 0；门禁四条全绿；非目标零越界；#90 保持阻塞；**#455 已交付**（PR #614–#627，证据见 `m7-gate.md`）。
- 风险：不得把「快照能显示」当作重连对账已实测。

### M7.6 本地优先网页搜索与正文抓取——6.5–11 pd（2026-12-03 追加，#458）

> 依据：[web-search-fetch.md](../../proposals/web-search-fetch.md) §5–§15。Maintainer 2026-12-03 指令「排期 M7」并采纳研判评论 Q1–Q5 全 A 案：独立 `web.enabled` 开关、仅 SearXNG、确定性提取、默认禁私网仅精确 `allowed_hosts`、进程内 15 分钟缓存。M7 由 20 包 / 24.5–39.5 pd / 约 9 块扩为 25 包 / 31–50.5 pd / 约 11 块。
> 期定位：给 Agent 提供本地优先、只读的两层联网能力（搜索发现来源 + 轻量抓取正文），浏览器自动化明确排除。

**M7.6-WP0 Crystagiri spike 与传输守卫可行性验证**（0.5–1 pd，#480）
- 目标：把 parser 选型与连接钉扎从风险项变成已验证事实，再开工生产代码。
- 范围：Crystagiri 在 Crystal 1.22 与三平台的编译/运行；有 `main`/`article` 站点与只有表格布局站点的回退路径实测；`Tag#content` 不剔除 `<script>` 的边界记录；DNS 全解析 + 连接钉扎在 `HTTP::Client` 上的可行路径（不可行则给替代方案与代价）；结论写入提案 §9.2 实现注记。
- 交付物：spike 记录（版本、命令输出、失败路径）与 §9.2 实现注记。
- 依赖：无本期前置（研判评论已实测 macOS 下 Crystagiri 0.3.5 可编译可解析）。
- 验收：三平台编译结论明确，不通过者给阻塞原因与替代 parser；钉扎有可编译最小代码或「不可行 + 替代」结论；结论足以支撑 WP1/WP2 选型；`check_docs.rb` FAIL=0。
- 风险：三平台中 Windows 的 C 工具链最可能先失败，须在 WP1 开工前给出结论而不是留到验收期。

**M7.6-WP1 配置模型与传输守卫**（1.5–2.5 pd，#481）
- 目标：让默认关闭与 SSRF 防护先于任何联网代码生效。
- 范围：新增顶层 `web` 配置（`search`/`fetch` 独立 `enabled` 默认 false、SearXNG 地址、超时、`max_response_bytes`、`max_chars`、`max_redirects`、UA、`accept_language`、`allowed_hosts`、`blocked_hosts`、并发与频率、缓存上限）；`Loader.validate` 拒绝非法值并保留旧配置；新增 `src/tools/web/config.cr` 与 `transport_guard.cr`（scheme 白名单、userinfo 拒绝、`blocked_hosts` 先于 allowlist、全 DNS 答案解析、私网/环回/链路本地/保留/云元数据判定含 IPv6 ULA 与 IPv4-mapped、逐跳重定向复检、连接钉扎）。
- 交付物：`web` 配置 schema 与校验、`TransportGuard`、配置与 SSRF 单测。
- 依赖：#480（M7.6-WP0）。
- 验收：私网、环回、IPv6 ULA、链路本地、云元数据、IPv4-mapped IPv6 与重定向越界全部拒绝且各有单测；`allowed_hosts` 命中私网放行但仍钉扎；`blocked_hosts` 优先；非法配置加载期拒绝并保留旧配置；热更新后新 turn 生效、旧 turn 不受影响；调度四条全绿。
- 风险：不做钉扎只做解析前检查等价于可被 DNS rebinding 绕过，验收须有对应负例。

**M7.6-WP2 抓取、正文提取与进程内缓存 + `web.fetch`**（2–3 pd，#482）
- 目标：在守卫之后完成 HTTP GET、确定性提取与双重截断。
- 范围：`extractor.cr`（`article` → `main` → `[role=main]` → `body`；剔除 script/style/noscript/nav/footer/aside/form 与隐藏节点；保留标题、段落、列表、引用与代码块边界；空提取返回 `empty_extraction` 可带 `js_required_suspected`，绝不回原始 HTML）；`cache.cr`（进程内 TTL、条目数与总字节双上限、本机/私网不缓存、失败不缓存）；`fetcher.cr` 与 `web_fetch_tool.cr`（三类型、`max_chars` 1–50000、`source_truncated` 与 `truncated` 独立计算、`[UNTRUSTED_WEB_FETCH ...]` 标记）；工具声明 `ReplaySemantics::Safe` / `Risk::Low` / `SideEffect::ReadOnly`。
- 交付物：Fetcher、Extractor、Cache、`web.fetch` 工具与离线 fixture 回归。
- 依赖：#481（M7.6-WP1）。
- 验收：HTML fixture 覆盖正文优先、导航/脚本剔除、代码块保留、空提取与隐藏节点且离线可跑；文本/JSON 抓取、字符截断、字节截断、不支持类型与各失败码有 spec；缓存覆盖 TTL、容量淘汰、本地目标绕过、不同 `max_chars` 复用与失败不入缓存；调度四条全绿。
- 风险：正文质量为启发式，须用 fixture 固定行为而不是用真实站点做断言源。

**M7.6-WP3 SearchProvider 接口与 SearXNG + `web.search`**（1.5–2.5 pd，#483）
- 目标：交付搜索能力且不把工具契约绑死在单家 API。
- 范围：`search/provider.cr` 接口与规范化结果；`search/searxng.cr`（`GET {base_url}/search?format=json`、title/url/snippet/engine 映射、缺字段留空不编造）；`web_search_tool.cr`（`query` 1–512、`count` 1–10 默认 5、`language`、`time_range`、`[UNTRUSTED_WEB_SEARCH ...]` 标记）；缓存键含 provider 与配置指纹；失败语义 `provider_unavailable` / `provider_configuration_error` / `rate_limited`（不自动重试）/ 空结果正常返回空数组。
- 交付物：`SearchProvider` 接口、SearXNG 实现、`web.search` 工具与 fixture 测试。
- 依赖：#481（M7.6-WP1）。
- 验收：fixture 覆盖正常、空结果、403、限流、超时与非法 JSON；缓存键随配置指纹变化且失败不缓存；日志只记 provider/状态/耗时/结果数/缓存命中，不记搜索词；调度四条全绿。
- 风险：SearXNG 实例未开 JSON 格式是最常见部署故障，须返回可操作的配置错误而不是笼统失败。

**M7.6-WP4 装配、热更新、白名单与端到端验收**（1–2 pd，#484）
- 目标：把两个工具接进 per-turn 装配并闭合 M7.6。
- 范围：`web.search.enabled` / `web.fetch.enabled` 为真才注册，**不进 `Tools.default_registry`**、不收紧全局 `tools.allow`；注册后仍受 `Registry#restrict_to` 裁剪；核实 reception `READ_ONLY_TOOLS` 与 fork `DEFAULT_READ_ONLY` 不含网页工具；热更新下个 turn 生效、在途请求保留自身配置；日志字段口径；回写提案实施状态、M7.6 WBS 与 `m7-gate.md`。
- 交付物：装配接线、热更新与白名单 spec、文档回写与 M7.6 验收记录。
- 依赖：#482（M7.6-WP2）、#483（M7.6-WP3）。
- 验收：默认关闭时两工具不可见；启用但白名单未放行被移除；热更新无需重启；真机覆盖本地 SearXNG ≥5 条结果、公开文章页正文不含脚本与导航、JS 空壳页返回警告不启浏览器、`127.0.0.1`/私网/元数据被拒且精确 allowlist 例外可用；三平台 spec、format、ameba、verify docs、check_docs 全绿；非目标零越界。
- 风险：进 `default_registry` 会因 `tools.allow` 缺省 `["*"]` 变成默认全开，装配方式必须由 spec 锁死。
- 落地记录（#484）：装配在 `GatewayDispatch#attenuated_registry` 按 `@config.web` 每 turn 注册、注册后 `restrict_to(agent.tools.allow)`；搜索缓存经 `Tools::Web::Face` 跨 turn 复用（仅 `web.cache` 变化时重建）。`web.fetch` 补 §13 日志，`Registry::SENSITIVE_KEYS` 加 `query` 与 `url`。偏差与未实测项（白名单只有注册表层单测、真机 SearXNG ≥5 条未实测、客户端限流未实现、提案回写受作者门禁）见 `review/m7-gate.md` M7.6 节。

### M7.8 TUI 渲染底座重构——8.5–14 pd（2026-12-07 追加，#579）

> 依据：[tui-conversational-console.md](../../proposals/tui-conversational-console.md) §Desired outcome 1–9、§Suggested approach 1–4。Maintainer 裁决见 <https://github.com/ShiningRay/sebas/issues/572#issuecomment-7461098985>（Q1–Q6 全 A 案：引入 termisu 0.7.0、放弃 Crysterm、加薄 backdrop 适配层、宽度契约放宽为「不超过 N 列」、自写 IO 型 Renderer、markdown 走规则法）。M7 由 25 包 / 31–50.5 pd 扩为 31 包 / 39.5–64.5 pd。
> 期定位：把现有自写渲染层换成 termisu 底座 + 自有 widget 层，补齐输入层（括号粘贴、鼠标、修饰键）、transcript markdown 渲染与承载性骨架，使 M7.3 三 Tab、M7.5 指标栏与 #511 进程分区可在同一底座上落地，而不重写这些卡的业务逻辑。
> 依赖链：`#580 → #581 → {#582, #583} → #585`；`#584 ← {#580, #581} → #585`。

**M7.8-WP1 termisu 落地与 backdrop 适配层**（2–3 pd，#580）
- 目标：换底座而不换界面契约——渲染文本、键位语义、无头可测三条同时保住。
- 范围：引入 `omarluq/termisu` v0.7.0（MIT、零传递依赖、无新增 C 库）；删除 `terminal.cr` / `terminal_windows.cr` / `keys.cr`（原始模式、备屏、尺寸、resize、输入解析交给 termisu，语义键位表保留）；新增 `src/admin/tui/backdrop/`（`Termisu::Renderer` 的 18 个 abstract def + Buffer/Cell 适配，termisu 类型不外泄到 widget 层）；宽度迁移为逐字素 `Termisu::UnicodeWidth.grapheme_width`；自写 IO 型 Renderer 作无头后端；R1（无 `TERM` 抛 `Termisu::Error`）与 R3（`size` 返回 `{0,0}`）兜底；`stty` 调用清零。
- 交付物：backdrop 层、无头后端、宽度表与兜底 spec、ambiguous width 决策记录。
- 依赖：无本期前置。
- 验收：CJK/emoji/组合符/区域指示符/框线五类宽度逐字素对齐（整串传 `grapheme_width` 会饱和，须用 `display_width`）；同状态重绘零字节；退出后备屏还原且不清回滚；resize 走 `Event::Resize` 不再每 tick 跑 `stty`；无 `TERM`、`TERM=dumb`、`{0,0}` 三种环境都不崩且不产生 0 宽渲染；三平台 spec/format/ameba/`make release` 全绿。
- 风险：termisu 固定 `AMBIGUOUS_WIDTH = 1u8`，CJK ambiguous-wide 终端下框线字形可能错位——记录为已知限制而非沉默放过。

**M7.8-WP2 widget 层拆分与语义配色**（2–3 pd，#581）
- 目标：把 `render.cr` 从「整帧手拼」拆成可独立断言的 widget，并让配色可整体关闭。
- 范围：拆 `Layout` / `SessionList` / `Transcript` / `InputBox` / `StatusDialog` / `StatusBar` / `TabBar`；`Render.lines` 保持纯函数返回逻辑行（ANSI 与差分仍留在 backdrop）；用边框/内边距规范取代 `overlay_text`/`overlay_row` 的按列切片；审批卡片改 widget；语义色（border/selected/readonly/approval/error/muted/accent）可开关，非 TTY 与 `TERM=dumb` 下自动关色；左栏由 24 列硬编码改为自适应并重定最小可用宽度。
- 交付物：widget 层七个模块、审批卡片 widget、配色开关、行数对照与窄宽渲染记录。
- 依赖：M7.8-WP1。
- 验收：`Render.lines` 纯度与既有文本断言不变（会话名、transcript 行、`> ` 提示、标题）；`render.cr` 不再出现 `overlay_text`/`overlay_row`；非 TTY 下输出零 SGR；窄宽不溢出；各 widget 文件三项体量口径（物理行/等效屏幕行/单行宽度 ≤ 400）全部达标；三平台门禁全绿。
- 风险：配色关闭若只关「调色」而仍发 `\e[37m` 默认色，`零 SGR` 断言会假绿——关闭时须回落到 `Color.default`。

**M7.8-WP3 transcript markdown 渲染与规则法高亮**（1.5–2.5 pd，#582）
- 目标：agent 回复可读，且不为此引入 parser shard 或 tokenizer。
- 范围：`Markdown.to_blocks` 纯函数（段落/标题/列表/围栏代码块，未解析语法的行按字面）；`Transcript` widget 样式渲染（标题去 `#`、粗斜体、列表缩进、代码块不折行以 `…` 截断并标记）；规则法高亮四类（关键字/字符串/注释/数字，未闭合引号按字面到行尾）；CJK/emoji/组合符折行按字素宽度；表格/任务列表/HTML/引用按字面。
- 交付物：`markdown.cr`、`highlight.cr`、渲染与折行 spec。
- 依赖：M7.8-WP2。
- 验收：四类块渲染正确且有 ANSI 帧证据；四类高亮生效且关色后零 ANSI；未覆盖语法按字面显示；CJK/emoji/组合符混排折行不超宽且拼接回原文不变；`console_state.cr` 与 IPC 契约零改动；三平台门禁全绿。
- 风险：块解析是启发式，须用单测固定行为，不以真实站点/模型输出作断言源。

**M7.8-WP4 输入层：括号粘贴、鼠标与修饰键**（1.5–2.5 pd，#583）
- 目标：丢掉「逐字节猜 CSI」的做法，让粘贴与鼠标在真实终端可用。
- 范围：括号粘贴（`PasteStart/PasteEnd`，多行整体进输入框不逐行触发 Enter）；SGR 鼠标（左栏点选会话、滚轮翻 transcript、审批卡 `y`/`n`/`Esc` 可点）；完整键位表含 Ctrl/Alt/Shift 组合；移除 `first_final_index` 与「`0x0D`/`0x0A` 一律 Enter」之外的 CSI 推断，kitty 序列不得误判；既有键位语义全保留；无头路径仍只走 IO Renderer；E2E 用 `Termisu::Testing::Terminal` 单独脚本不进三平台矩阵。
- 交付物：`key_decoder.cr`、SGR 鼠标解码、命中区接线、输入 spec 与 PTY 端到端脚本。
- 依赖：M7.8-WP2。
- 验收：多行粘贴只产生一次发送；粘贴后紧跟的回车按真实回车处理；鼠标点击与滚轮生效且审批卡可点；修饰键与 kitty 序列不误判且不吞后续按键；既有键位回归全绿；`first_final_index` 与 0x0D/0x0A 旁路两条路径已删除；三平台门禁全绿。
- 风险：Windows 无 PTY，PTY 端到端只能在 POSIX CI 覆盖——须在文档写明判据边界，不以 spec 冒充真机。

**M7.8-WP5 承载性验证与文档回写**（1–2 pd，#584）
- 目标：证明三 Tab + 指标栏 + 进程分区能在同一底座同屏承载，且把该结论写进文档。
- 范围：widget 层最小骨架实例（三 Tab 条、指标栏固定段位、`Processes` 折叠分区）；给出最小可用宽度数值与依据；依赖建议清单（给 #430–#434、#454 加前置边属依赖变更，须 Maintainer 裁决，裁决前只出清单不写边）；回写 `tui-conversational-console.md` §6.2 选型结论与 §7 两条被推翻的非目标、`tui-acceptance.md` resize 口径、`13-module-layout.md` 选型注记。
- 交付物：`chrome.cr` 骨架与 spec、最小宽度结论、依赖建议清单、三份文档回写。
- 依赖：M7.8-WP1、M7.8-WP2。
- 验收：三类布局同屏承载附 ANSI 帧；最小可用宽度有数值与算式（48 列 = 左栏 18 + 分栏线 1 + Tab 条 29）；依赖建议清单覆盖 #430–#434 与 #454 且一条边未写（回读 `blocked_by` 证明）；三份文档已回写；`check_docs.rb` FAIL=0。
- 风险：给既有卡加边会改变 active milestone 的 `next` 结果，越权写边等于私自改排期——必须先裁后写。

**M7.8-WP6 端到端验收与证据入库**（0.5–1 pd，#585）
- 目标：把 21 条验收与八项特有验收落成可复核的证据，并把 M7.8 写进排期与路线图。
- 范围：按 `tui-acceptance.md` 21 条逐条实测记录；八项特有验收（静止零重绘、退出后 scrollback、无 TERM 与 TERM=dumb、`{0,0}` 兜底、多行粘贴单次发送、markdown 四类、鼠标、混排对齐）；三平台门禁与 `make release`；依赖树许可证核验（无 AGPL、`shard.yml` 仍 MIT）；回写 `m7-gate.md`、`plan/`、`14-roadmap.md`、`CHANGELOG.md`。
- 交付物：`docs/design/review/m7-gate.md`（M7.8 小节）、排期与路线图同步、CHANGELOG 条目。
- 依赖：M7.8-WP3、M7.8-WP4、M7.8-WP5。
- 验收：21 条与八项均有判据（spec / e2e / 明确标未实测）；三平台门禁全绿；许可证核验结论可复现；`check_docs.rb` FAIL=0；CHANGELOG 条目以 `(#<PR号>)` 结尾。
- 风险：Windows 无 TTY 使「真实终端手按」不可得，须如实标「未实测」并另立跟进项，不得以 spec 冒充。
