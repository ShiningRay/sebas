# TUI Agent 视图与团队管理：Agent 主轴 + 三 Tab 主区（Proposal）

> 状态：**Proposal**（2026-12-01 起草，2026-12-01 v2 修订并入 Today 视图与 Commitments 列表，待评审）。
> 关联：[tui-conversational-console.md](tui-conversational-console.md)（TUI 当前信息架构）、[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)（弱化 Session + 轻量 Agent 团队）、[fork-join-lifecycle.md](fork-join-lifecycle.md)（分身生命周期与 TUI 三分区）、[commitments-calendar-integration.md](commitments-calendar-integration.md)（Today 视图与持久意图）。
> 前置依赖：#146–#149（Agent 分类与标签 + agents.list IPC，M4x 并行轨，已全部 closed）、#52（前台接待）、#53（注册双轨统一）、#54（模板库 + 角色卡）、#403（分身生命周期与 TUI 三分区，accepted-design）、#72（Today 六段视图纯函数 + 日终四操作，已 closed）、#74（commitments/today IPC 命令，已 closed）。
> 本文职责：定义 TUI 从「Session 平铺」演进为「Agent 主轴 + 三 Tab 主区（Agent / Today / Commitments）」的信息架构、Agent 元数据展示、New Agent 向导、Today 六段视图与 Commitments 列表的 TUI 落地。
> 实施 WBS 待本文评审通过后追加。

## 1. 问题与核心判断

### 1.1 现状

[TUI 提案 §6.1](tui-conversational-console.md) 当前左栏是 **Session 平铺**，主区为单一对对话流。

[fork-join-lifecycle.md §5](fork-join-lifecycle.md)（已 accepted-design）补充了三分区（Active / Fork running / Archived 折叠），**仍以 Session 为主轴**。

### 1.2 与设计理念的偏差

[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md) 三根轴：

| 轴 | 定位 | 当前 TUI 体现 |
|---|---|---|
| ① 弱化 Session | 用户面对常驻 Agent，不是新会话 | ⚠️ 未落地 |
| ② 轻量 Agent 团队 | 快速创建形成团队 | ❌ 未落地 |
| ③ Fork/Join 影分身 | 任务结束回写本体 | ✅ #403 已补 |

**[commitments-calendar-integration.md](commitments-calendar-integration.md) 的 Today 六段视图**是 Sebas 日历的「用户产品层」：

> 产品目标不是把日历塞满，而是维持一个**现实、可调整、可信任的计划**：保存意图 → 在合适的时间或条件下醒来 → 获取最新上下文 → 决定静默、提醒或行动 → 跟进到结果明确。

后端 #72 / #74 已交付 `today.view` / `commitments.list` IPC，**但 TUI 没有消费入口**。这是另一个真空洞。

### 1.3 核心判断

> **TUI 的左栏应该是「Agent 列表」，不是「Session 列表」。主区应该是三 Tab：Agent（元数据 + Session 列表）/ Today（六段视图）/ Commitments（持久意图列表）。用户面对的单位是 Agent 与其承诺，不是 Session。**

这带来四个变化：

1. **Agent 是一等界面元素**：独立的元数据展示
2. **Session 折叠**：在 Agent Tab 下显示
3. **Today 视图进入主区**：作为独立 Tab，承载 Sebas 日历的用户产品层
4. **Commitments 列表进入主区**：作为独立 Tab，承载持久意图的查询与状态呈现

## 2. 设计原则

1. **Agent 是用户心智模型**：用户想的是「跟 main 聊聊」「让 coder 看下这段代码」，不是「打开一个 session」。
2. **Session 是触达细节**：同一 Agent 在 TUI/email/telegram 的多个会话，是 Agent 的多个触达通道。
3. **Today 是有限承诺场**：不是日历格、不是逾期堆积，是「今日主动选择的承诺 + 容量缺口 + Inbox」。
4. **Commitments 是持久意图的查询面**：列表 + 状态过滤 + 进入详情，不做新创建（创建走对话 / 捕获话术）。
5. **零 binding 的语义不变**：无 binding 时仍显示 `Run sebas setup`，不进入可输入状态。
6. **#403 三分区不变**：Active / Fork running / Archived 折叠作为 Session 层的呈现规则保留。

## 3. 信息架构

### 3.1 整体布局

```
┌─ Sebas TUI ─────────────────────────────────────────────────┐
│ Agents (Tab 切换)         │ [Agent] [Today] [Commitments]   │
│ ──────────────────────────│ ──────────────────────────────  │
│ ▸ main        [active]    │ (主区内容随 Tab 切换)           │
│   reception   [idle]      │                                 │
│   coder       [active]    │                                 │
│                           │                                 │
│ + New Agent (Ctrl-N)      │                                 │
│                           │                                 │
│                           │ ──────────────────────────────  │
│                           │ > _                             │
└───────────────────────────┴─────────────────────────────────┘
```

快捷键：

- `Tab`：隐藏/显示左栏
- `Ctrl-T`：在主区三 Tab 间循环切换（Agent → Today → Commitments → Agent）
- `↑` / `↓`：在左栏（Agent 列表）或主区当前 Tab 的列表项间移动
- `Enter`：选中 / 进入
- `Ctrl-N`：New Agent 向导（§3.6）
- `Ctrl-E`：编辑 Agent 元数据（仅 Agent Tab，§3.4）
- `Ctrl-A`：展开/折叠 Archived 区（Agent Tab 的 Session 列表内）
- `Ctrl-D`：日终四操作入口（仅 Today Tab，§3.5）

### 3.2 左栏：Agent 列表

数据源：`agents.list` IPC（#148 已交付）。

每条 Agent 显示：

- **agent_id**
- **状态指示**：`[active]` / `[idle]` / `[dormant]` / `[empty]`（规则见 v1 §3.2）
- **可选标签前缀**：tags 中的第一个非空 tag

排序规则：状态优先级 > 最近活跃时间倒序 > agent_id 字典序。

### 3.3 Agent Tab：元数据 + Session 列表

**顶部元数据区**：

```
main · Personal Assistant
──────────────────────────────
persona: agents/main/SOUL.md
model:   deepseek-chat
tags:    工程 / 默认
skills:  code-review, release
```

**中部 Session 列表**：

```
Sessions
 ▸ local/tui/operator   2m ago
   email/foo            1h ago
   telegram/bar         1d ago
 ⑂ fork:a1b2 #1 (joining)
 ▾ Archived (Ctrl-A)
```

- 显示字段：session_key 短形式（省略 `agent:<agent_id>:` 前缀）、最近活跃时间、Fork 子会话缩进、Archived 折叠
- 数据源：`sessions.list {agent_id, status: active|dormant}`（#403 §4.2 已扩展过滤参数）
- 选中具体 Session 进入对话视图（即 #403 §5.2 的归档只读模式 / #52 的对话流模式）

### 3.4 Agent Tab：元数据编辑模式

`Ctrl-E` 进入编辑模式：

- 可改字段：`display_name` / `model` / `tags` / `persona_file`
- 不可改字段：`agent_id`（创建后固定）
- 保存动作：调 `agents.update` IPC（**新增**，§4.2）
- 取消：`Esc` 回退只读

### 3.5 Today Tab：六段视图

数据源：`today.view` IPC（#74 已交付，取 #72 纯函数结果）。

```
Today · 2026-12-01 (周一)
──────────────────────────────
▶ 当前事项
  ⏱ 写 v0.5.0 设计稿 (25:13 / 预计 60m)
  [继续] [暂停]

▶ 下一固定承诺
  15:00 周会 · WorkSession (锁定)

▶ 今日任务（3 项，容量 4h）
  • 写 v0.5.0 设计稿       due 今日      预计 60m
  • Review PR #418        due 今日      预计 30m
  • 回复 Alice 邮件       due 明日      预计 15m

▶ Projection（临时，未 Pin）
  09:00-10:00 写 v0.5.0 设计稿
  10:00-10:30 Review PR #418
  10:30-10:45 回复 Alice 邮件
  容量缺口：+0h / 4h ✅

▶ 容量与风险
  ⚠ 「写 v0.5.0 设计稿」进度 50%，剩余工时可能超预期

▶ Inbox（5 项）
  • 「明年三月提醒我搬家」      等待澄清时间
  • 「会前两周检查材料」        waiting_condition
  • 「等对方回复」              dormant
  ... (其余略)

──────────────────────────────
[Ctrl-D] 日终四操作
```

规则：

- **六段顺序固定**：当前事项 / 下一固定承诺 / 今日任务 / Projection / 容量缺口 / Inbox
- **Projection 是临时预计**：与 #72 §六段视图一致，不落外部日历，Pin 才成 WorkSession
- **容量缺口显式化**：超容量按 due_at 序可指认，附四操作选项
- **空段处理**：「当前事项」为空时显示「无进行中事项」；「Inbox」为空时隐藏整段

**日终四操作**（`Ctrl-D`）：

```
┌─ Day End ───────────────────────────────┐
│ 对象：▸ 写 v0.5.0 设计稿                 │
│ 操作：[C]完成 [R]改期 [N]缩范围 [T]退Inbox│
│ 原因（可选）：> _                        │
│              [Confirm]  [Cancel]         │
└──────────────────────────────────────────┘
```

调 `today.dayend` IPC（#74 已交付），后端写 `commitment_transitions` 表（#72 已交付）留延期历史。

**不做 WorkSession 的 TUI Pin 入口**：Pin 是写外部日历的动作（M7 受控投影范围），不在本期。

### 3.6 Commitments Tab：持久意图列表

数据源：`commitments.list` IPC（#74 已交付）。

```
Commitments · 全部 (12)
──────────────────────────────
Filter: [all] [active] [waiting] [dormant] [at_risk] [overdue]

▸ [active]    写 v0.5.0 设计稿            due 2026-12-01
  [active]    Review PR #418              due 2026-12-01
  [waiting]   等对方回复                  next_check 2026-12-03
  [dormant]   明年三月提醒我搬家          next_check 2026-03-01
  [at_risk]   季度复盘                    due 2026-12-31
  [overdue]   回复 Bob                    due 2026-11-28
  ...

──────────────────────────────
[Enter] 查看详情  [/] 过滤
```

规则：

- **列表项**：状态徽标 + outcome 摘要 + due / next_check 时间
- **状态徽标**：active / waiting_condition / dormant / at_risk / overdue / ready / needs_clarification（对应 #72 状态机 9 态）
- **过滤**：`/` 触发过滤栏，按状态筛选
- **详情视图**（`Enter`）：显示完整 outcome、source、跟进依据、最近 Checkpoint 结果、最近 Delivery 状态、关联 Session / WorkSession 链接
- **不做新创建**：创建走对话或 `commitments.create` IPC（#74 已交付），TUI 不做捕获话术界面——那是 M5.3-WP1（#73）对话侧的事

**不做暂停/恢复/取消的 TUI 按钮**：这些操作走对话或 IPC 命令，TUI 只读列表 + 详情。理由：避免在 TUI 里复制整套 commitments 状态机的写入口。

### 3.7 New Agent 向导

`Ctrl-N` 触发模态向导，**最少 2 步**：

```
┌─ New Agent ────────────────────────────────────────┐
│ Step 1: Choose a template                          │
│  ▸ personal-assistant   通用个人助手 (SOUL.md)      │
│    code-reviewer        代码审查员                  │
│    release-engineer     发布工程师                  │
│    (blank)              空白 Agent                  │
│                                                     │
│ Step 2: Agent ID                                   │
│  > my-agent_                                       │
│                                                     │
│ Optional (Tab to expand):                          │
│  - display_name:  My Agent                         │
│  - model:         deepseek-chat (default)          │
│  - tags:          personal                         │
│                                                     │
│              [Create]  [Cancel]                    │
└─────────────────────────────────────────────────────┘
```

规则：

- **模板列表来源**：#54 `AgentRegistry.list_templates`
- **Agent ID 校验**：小写字母 + 数字 + 连字符，长度 1–64；冲突时提示改名
- **创建动作**：调 `agents.create` IPC（**新增**，§4.2）
- **创建完成**：自动选中新 Agent，主区切到 Agent Tab

## 4. 后端契约扩展

### 4.1 复用既有 IPC

- `agents.list`（#148 已交付）
- `sessions.list {agent_id, status}`（#403 §4.2 已扩展）
- `sessions.read {session_key, after_cursor}`（#403 §4.3 已扩展）
- `today.view` / `today.dayend`（#74 已交付）
- `commitments.list` / `commitments.get`（#74 已交付）
- `checkpoints.list` / `deliveries.list`（#74 已交付）

### 4.2 新增 IPC

#### `agents.create`

```json
{"type": "agents.create", "id": "...",
 "template": "personal-assistant",
 "agent_id": "my-agent",
 "display_name": "My Agent",
 "model": "deepseek-chat",
 "tags": ["personal"]}
```

- **认证**：与既有写命令同口径
- **幂等**：`agent_id` 已存在时返回 `error_response("agent_id already exists")`，不覆盖
- **事务**：基于 #54 `clone_from_template`，目录创建 + SOUL.md 写入 + AgentRegistry 注册在同一事务
- **回执**：`ok_response` 附 `agent_id` + `template` + `created_at`

#### `agents.update`

```json
{"type": "agents.update", "id": "...",
 "agent_id": "my-agent",
 "patch": {"display_name": "New Name", "model": "gpt-4o"}}
```

- **部分更新**：`patch` 字段只更新显式给出的字段
- **不可改字段**：`agent_id` 出现即拒绝
- **热更新**：model 变更即时生效（既有 Config Hot Reload 链路）
- **审计**：写 `store.ledger`

#### `agents.delete`（**非目标**，本期不做）

删除 Agent 涉及 session/transcript/persona 的级联清理，语义复杂，**不在本期范围**。

### 4.3 事件扩展

#### `agent.created` / `agent.updated`（新增）

```json
{"type": "event.agent.created", "ts": "...",
 "payload": {"agent_id": "my-agent", "template": "personal-assistant"}}
```

- 触发点：`agents.create` / `agents.update` 事务提交后
- 不在持锁路径上同步 publish（沿用 #403 §4.2 的 approval 事件规则）
- TUI 收到后刷新左栏

#### `commitment.changed` / `today.updated`（**非目标**，本期不做）

Today Tab 与 Commitments Tab 的实时刷新走**周期轮询**（建议 30 秒）+ 用户手动 `Ctrl-R` 刷新。理由：

- Commitment 状态变化频率远低于 transcript，轮询成本可接受
- 新增事件需要 #72/#74 后端在 Checkpoint 评估、Delivery 投递、日终操作多处发事件，工作量大
- 后续如果需要实时性，再单独立项

## 5. 与既有契约的关系

### 5.1 与 [tui-conversational-console.md](tui-conversational-console.md) 的关系

本文 §3 是对该文档 §6.1 的**重大重构**，不是增量修订。评审通过后：

- 该文档 §6.1 整体被本文替换
- §2 的「零 binding 启动」语义不变
- §3 的 `tui.input` 协议不变
- §5 的控制命令（`/steer` `/stop` `/flush`）语义不变

### 5.2 与 [fork-join-lifecycle.md](fork-join-lifecycle.md) 的关系

#403 的「TUI 三分区」**降级为 Session 层的呈现规则**：

- Active / Fork running / Archived 折叠仍在，但显示位置在「Agent Tab 的 Session 列表」内
- 左栏不再平铺 Session
- **评审通过后 #403 §5.1 需按本文回写**

### 5.3 与 [commitments-calendar-integration.md](commitments-calendar-integration.md) 的关系

本文 §3.5 / §3.6 是该提案 §3.4（Today 与计划—执行—复盘）在 TUI 层的落地。

- 六段顺序、Projection 临时性、容量缺口显式化均遵循该提案
- 日终四操作复用 #72 的 `commitment_transitions` 表
- 不做 WorkSession 的 TUI Pin 入口（M7 受控投影范围）

### 5.4 与 #52 前台接待的关系

- 前台 Agent 在左栏显示为 `front-desk` 条目（tags 含 `front-desk`）
- 选中该 Agent 后看到的是「待分配会话」列表

## 6. 非目标

- 不做 `agents.delete`
- 不做 Agent 的批量导入（#161 AMF 是独立提案）
- 不做 Agent 模板库的 TUI 管理界面
- 不做 Agent 的能力/工具白名单编辑
- 不做 Agent 间的消息路由
- 不做 Web UI 的 Agent 视图
- **不做月历 / 周历 / 日历格视图**——Sebas 刻意不做传统日历界面（[commitments-calendar-integration.md §1](commitments-calendar-integration.md) 核心判断）
- **不做 WorkSession 的 TUI Pin 入口**——Pin 是写外部日历，归 M7 受控投影
- **不做 Commitment 的 TUI 新创建 / 暂停 / 取消按钮**——走对话或 IPC
- **不做 `commitment.changed` / `today.updated` 实时事件**——本期走轮询

## 7. 验收（设计评审口径）

- [ ] Agent 为主轴、三 Tab 主区的信息架构经评审确认
- [ ] 左栏 Agent 列表的显示字段与排序规则经评审确认
- [ ] Agent Tab 的元数据展示与编辑模式经评审确认
- [ ] Agent Tab 的 Session 列表（含 Fork 子会话缩进、Archived 折叠）经评审确认
- [ ] Today Tab 的六段视图与日终四操作经评审确认
- [ ] Commitments Tab 的列表 + 过滤 + 详情视图经评审确认
- [ ] New Agent 向导的最少 2 步流程经评审确认
- [ ] `agents.create` / `agents.update` IPC 契约经评审确认
- [ ] `agent.created` / `agent.updated` 事件的载荷与触发点经评审确认
- [ ] 与 #403 §5.1 的回写点已列明
- [ ] 与 #72/#74 的复用边界（Today 六段 / 日终四操作 / commitments.list）已列明

## 8. 风险

1. **三 Tab 状态机复杂度**：从单一对话视图变为 Agent/Today/Commitments 三 Tab + 各 Tab 内的子状态（编辑模式 / 详情视图 / 过滤栏）。缓解：Tab 切换是顶层状态机，每个 Tab 内部状态独立管理，不交叉。
2. **Today Tab 的数据新鲜度**：走轮询意味着用户可能看到过期数据。缓解：30 秒轮询 + `Ctrl-R` 手动刷新 + 顶部显示「最后更新于 X 秒前」。
3. **空 Agent UX**：刚创建的 Agent 无 Session，主区只有元数据 + 空列表。需要明显的「开始对话」入口——在 Agent Tab 的 Session 列表底部显示「开始新对话（自动创建 Session）」。
4. **Today Tab 的容量缺口交互**：超容量时显示四操作选项，但选择具体哪个 Commitment 走四操作需要进入 `Ctrl-D` 模态——UX 流是否顺畅需要在 WP 中细化。
5. **与 #403 的合并成本**：#403 已 accepted-design 并拆 WP1–WP4，本提案落地时 #403 §5.1 需要重写。缓解：#403 的 WP4（TUI 三分区呈现）尚未开工，可在其开工前并入本提案的呈现规则。

## 9. 后续工作

- 本提案评审通过后，按 §3–§4 拆 WP：
  - WP1：`agents.create` / `agents.update` IPC + 事件 + spec（0.5–1 pd）
  - WP2：TUI 左栏重构（Agent 列表 + 排序 + 选择）+ spec（0.5–1 pd）
  - WP3：TUI Agent Tab（元数据展示 + 编辑模式 + Session 列表）+ spec（0.5–1 pd）
  - WP4：TUI Today Tab（六段视图 + 日终四操作模态 + 轮询）+ spec（1–1.5 pd）
  - WP5：TUI Commitments Tab（列表 + 过滤 + 详情视图）+ spec（0.5–1 pd）
  - WP6：New Agent 向导 + 端到端验收 + 文档回写（含 #403 §5.1 回写）+ spec（0.5 pd）
- 合计估时 **3.5–6 pd**，归 **M7 主线（v0.5.0）**。
- #403 §5.1 的回写并入本提案的 WP6。
- 若 M7 主线容量不足，可将 WP5（Commitments Tab）推迟到 M8——该 Tab 只读，独立性强，不阻塞其他 WP。
