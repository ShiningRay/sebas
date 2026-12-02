# development-plan M7 · 受控投影、撤销审计与 TUI Agent 视图（10–16.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M6](m6-calendar-mirror.md) ｜ 下一节：[B](../schedule/README.md)

### M7 · 受控投影、撤销审计与 TUI Agent 视图——估时合计 10–16.5 pd（v0.5.0）

> 依据：[proposals/commitments-calendar-integration.md](../../proposals/commitments-calendar-integration.md) §6.1 接入深度 3、§6.4、§9 首闭环第 6 条；[proposals/tui-agent-view.md](../../proposals/tui-agent-view.md) §3–§4、§9（M7.3，#417）。
> 期定位：向**独立 Sebas 日历**（或用户指定目标）写 WorkSession/截止标记，可整体启停、可审计、可整批撤销；不接管外部对象所有权；TUI 以 Agent 为主轴，提供 Agent / Today / Commitments 三 Tab。
> 期门禁：调度四条全绿 + **真机写→撤销 round-trip 实测**（E.1#11 就绪时；未就绪按 B.3 第 6 条降级为回放就绪 + 产品面标注，不发 v0.5.0）+ fail-closed 实测 + M7.3 六包端到端验收。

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
- 范围：提案 §9 第 6 条验收（明确授权后写入、展示同步与撤销结果）；M7.3 六包验收；`docs/design/review/m7-gate.md`；tag `v0.5.0`。
- 交付物：m7-gate.md + tag。
- 依赖：M7.1 门禁 + M7.3 六包全部完成。
- 验收：撤销与 fail-closed 实测留证；三 Tab 与 New Agent 向导端到端验收留证；发版说明列明「不做全字段/全对象双向」。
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
