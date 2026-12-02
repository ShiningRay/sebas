# development-plan M7 · 受控投影、撤销审计、TUI Agent 视图与 Skill 沉淀（18.5–30 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M6](m6-calendar-mirror.md) ｜ 下一节：[B](../schedule/README.md)

### M7 · 受控投影、撤销审计、TUI Agent 视图与 Skill 沉淀——估时合计 18.5–30 pd（v0.5.0）

> 依据：[proposals/commitments-calendar-integration.md](../../proposals/commitments-calendar-integration.md) §6.1 接入深度 3、§6.4、§9 首闭环第 6 条；[proposals/tui-agent-view.md](../../proposals/tui-agent-view.md) §3–§4、§9（M7.3，#417）。
> 期定位：向**独立 Sebas 日历**（或用户指定目标）写 WorkSession/截止标记，可整体启停、可审计、可整批撤销；不接管外部对象所有权；TUI 以 Agent 为主轴，提供 Agent / Today / Commitments 三 Tab。
> 期门禁：调度四条全绿 + **真机写→撤销 round-trip 实测**（E.1#11 就绪时；未就绪按 B.3 第 6 条降级为回放就绪 + 产品面标注，不发 v0.5.0）+ fail-closed 实测 + M7.3 六包端到端验收 + M7.4 五包端到端验收。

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

**M7.2-WP1 M7 门禁与 v0.5.0 发布**（1–2 pd）
- 目标：期收口。
- 范围：提案 §9 第 6 条验收（明确授权后写入、展示同步与撤销结果）；M7.3 六包验收；M7.4 五包验收；`docs/design/review/m7-gate.md`；tag `v0.5.0`。
- 交付物：m7-gate.md + tag。
- 依赖：M7.1 门禁 + M7.3 六包全部完成 + M7.4 五包全部完成。
- 验收：撤销与 fail-closed 实测留证；三 Tab 与 New Agent 向导端到端验收留证；skill 沉淀全链与审批/恢复路径留证；发版说明列明「不做全字段/全对象双向」。
- 风险：无实质风险。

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
