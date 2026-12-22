# TUI Agent 视图与团队管理：Agent 主轴 + 三 Tab 主区（Proposal）

> 状态：**accepted-design**（2026-12-02 Maintainer 裁决；排期 M7.3，Issue #417）。
> 关联：[tui-conversational-console.md](tui-conversational-console.md)（TUI 当前信息架构）、[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)（弱化 Session + 轻量 Agent 团队）、[fork-join-lifecycle.md](fork-join-lifecycle.md)（分身生命周期与 TUI 三分区）、[commitments-calendar-integration.md](commitments-calendar-integration.md)（Today 视图与持久意图）。
> 前置依赖：#146–#149（Agent 分类与标签 + agents.list IPC，已 closed）、#52（前台接待）、#53（注册双轨统一）、#54（模板库 + 角色卡，已 closed）、#55（sessions 生命周期，已 closed）、#403（分身生命周期与 TUI 三分区，accepted-design；其 `sessions.list` 过滤与 `sessions.read` 归档回放由 #411 承载，未完成）、#72（Today 六段视图 + 日终四操作，已 closed）、#74（commitments/today IPC，已 closed）。
> 本文职责：定义 TUI 从「Session 平铺」演进为「Agent 主轴 + 三 Tab 主区」的信息架构、Agent 元数据展示、New Agent 向导、Today 六段视图与 Commitments 列表的 TUI 落地。新增 IPC/命令范围：`agents.create`、`agents.update`、`sessions.list` 过滤扩展（§4.2）。实施 WBS 见 [M7.3](../plan/wbs/m7-projection.md)，已排期 M7.3。

## 1. 问题与核心判断

### 1.1 现状

[TUI 提案 §6.1](tui-conversational-console.md) 当前左栏是 **Session 平铺**，主区为单一对对话流。[fork-join-lifecycle.md §5](fork-join-lifecycle.md)（已 accepted-design）补充了三分区（Active / Fork running / Archived 折叠），**仍以 Session 为主轴**。

### 1.2 与设计理念的偏差

[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md) 三根轴：① 弱化 Session（用户面对常驻 Agent）→ ⚠️ 未落地；② 轻量 Agent 团队（快速创建）→ ❌ 未落地；③ Fork/Join 影分身 → ✅ #403 已补。

**[commitments-calendar-integration.md](commitments-calendar-integration.md) 的 Today 六段视图**是 Sebas 日历的「用户产品层」：现实、可调整、可信任的计划——保存意图 → 适时醒来 → 获取最新上下文 → 决定静默、提醒或行动 → 跟进到结果明确。后端 #72 / #74 已交付 `today.view` / `commitments.list` IPC，**但 TUI 没有消费入口**。这是另一个真空洞。

### 1.3 核心判断

> **TUI 的左栏应该是「Agent 列表」，不是「Session 列表」。主区应该是三 Tab：Agent（元数据 + Session 列表）/ Today（六段视图）/ Commitments（持久意图列表）。用户面对的单位是 Agent 与其承诺，不是 Session。**

这带来四个变化：**Agent 是一等界面元素**（独立元数据展示）；**Session 折叠**在 Agent Tab 下；**Today 视图进入主区**作为独立 Tab，承载 Sebas 日历的用户产品层；**Commitments 列表进入主区**，承载持久意图的查询与状态呈现。

## 2. 设计原则

1. **Agent 是用户心智模型**：用户想的是「跟 main 聊聊」「让 coder 看下这段代码」，不是「打开一个 session」。
2. **Session 是触达细节**：同一 Agent 在 TUI/email/telegram 的多个会话是其多个触达通道。
3. **Today 是有限承诺场**：不是日历格、不是逾期堆积，是「今日主动选择的承诺 + 容量缺口 + Inbox」。
4. **Commitments 是持久意图的查询面**：列表 + 状态过滤 + 进入详情，不做新创建（创建走对话 / 捕获话术）。
5. **零配置默认可输入**：无需任何 binding，`sebas tui` 即进入可输入状态；缺省 agent 按「显式 binding > `main` > 唯一 agent」解析，多 agent 无 `main` 时报错列出候选与 `--agent`（#571）。Agent 左栏与三 Tab 的完整呈现仍在 #430。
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

- `Tab` 左栏显隐；`Ctrl-T` 三 Tab 循环（Agent → Today → Commitments）；`↑` / `↓` 列表移动；`Enter` 选中 / 进入
- `Esc` 取消编辑 / 回退；`Ctrl-N` New Agent 向导（§3.7）；`Ctrl-E` 编辑元数据（仅 Agent，§3.4）
- `Ctrl-A` 折叠 Archived；`Ctrl-D` 日终四操作（仅 Today，§3.5）
- `Ctrl-P` 折叠/展开 Processes 分区：左栏第三层顶部的全局分区，**与 Agents 同级**（不与 Archived 同级，Archived 是 Session 折叠层）；折叠行贴主输入框上方、0 也显示，展开行为 `proc:<n>`/`source`/`state`；分身回上游迁 `Ctrl-U`。契约见 [m8-processes.md](../plan/wbs/m8-processes.md) 与 `09-admin-protocol.md` §9.2

### 3.2 左栏：Agent 列表

数据源：`agents.list` IPC（#148 已交付）取 id/category/tags；状态所需会话数据来自 `sessions.list` 过滤扩展（**新增**，§4.2）。

每条 Agent 显示：

- **agent_id**
- **状态指示**：按该 agent 的 session 聚合判定，优先级 active > idle > dormant > empty
  - `[active]`：存在 `status=active` 且 `last_active_at` 在 5 分钟内的 session
  - `[idle]`：存在 `status=active` 的 session，但最近活动早于 5 分钟
  - `[dormant]`：无 active session，但有 dormant / archived 记录
  - `[empty]`：sessions 表中没有该 agent 的任何记录
- **可选标签前缀**：tags 中的第一个非空 tag

排序规则：状态优先级（active > idle > dormant > empty）> 该 agent 最近 `last_active_at` 倒序 > agent_id 字典序；`[empty]` 无活跃时间，排最后。

### 3.3 Agent Tab：元数据 + Session 列表

**顶部元数据区**（实施：#431，`src/admin/tui/widget/agent_detail.cr`）：

```
main · Personal Assistant
──────────────────────────────
persona: 未暴露（agents.list 未返回）
model:   deepseek-chat
tags:    工程 / 默认
skills:  未暴露（agents.list 未返回）
```

- `persona_file` / `skills` 不在 `agents.list` 回执字段表内，面板恒渲染「未暴露」而非留白；扩展 `agents.list` 属后续卡（本卡 scope 不含 IPC 层）

**中部 Session 列表**：只列当前选中 agent 的会话（`Sessions (n)` 分组，折叠沿用 §3.2）。

- 显示字段：session_key 短形式（省略 `agent:<agent_id>:` 前缀）、最近活跃时间、Fork 子会话缩进、Archived 折叠
- 数据源：`sessions.list` 的 `agent_id` / `status` / `kind` 过滤（#429 已落地）；TUI 直接消费 `entries` 的 `agent_id` / `status` / `last_active_at`，不另建状态词
- 选中具体 Session 进入对话视图（即 #403 §5.2 的归档只读模式 / #52 的对话流模式）

### 3.4 Agent Tab：元数据编辑模式

`Ctrl-E` 进入编辑模式：可改 `display_name` / `model` / `tags` / `persona_file`，不可改 `agent_id`；保存调 `agents.update`（#429 已交付），`Esc` 回退只读。

- 实施（#431）：`Ctrl-E` 仅在 Agent Tab 改派为编辑入口，其余 Tab 保留「事件尾栏开关」旧语义；键位统一留待后续卡，冲突已登记
- 编辑态：`↑↓` 换字段、字符键改草稿、`Enter` 提交、`Esc` 取消；`patch` 只带与初值不同的字段，无改动时提示「没有改动，已退出编辑」且不发请求；保存失败回显在元数据区下方，草稿保留供重试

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
│ 新计划时间（R 必填，RFC3339）：> _        │
│ 原因（可选）：> _                        │
│              [Confirm]  [Cancel]         │
└──────────────────────────────────────────┘
```

调 `today.dayend {id, op, new_planned_at?, reason?}` IPC（#74 已交付），后端写 `commitment_transitions` 表（#72 已交付）留延期历史。

- **R 改期**：`new_planned_at` 必填，RFC3339（如 `2026-12-03T10:00:00+08:00`），原样传入 `today.dayend`；store 层 `day_end_operation!` 对 reschedule 缺该值时直接拒绝（返回 409）。本提案不引入「固定顺延 N 天」等自动规则，时间一律由用户输入
- **改期拒绝面**：overdue 承诺（#72 T25：改期须新开承诺）由 `state` 可判定，TUI 据此禁用 `[R]` 并在表单上提示原因
- **`due_wall` 墙钟承诺**：其字段不在 `today.view` 行集里（M7.3-WP4 落地注，E 项——回写需改 `src/admin/`，超出本卡 scope），界面无法预判，
  提交后由 store 层 fail-closed 拒绝（409），服务端原话显示在表单错误行，不吞错也不假装成功
- **C/N/T**：`new_planned_at` 留空；op 分别传 `complete` / `narrow` / `to_inbox`（narrow 可另带 `completion_condition`）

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

- **列表项**：状态徽标 + outcome 摘要 + due / next_check 时间（本地时区显示）
- **状态徽标**：active / waiting / dormant / at_risk / overdue / ready / clarify（waiting_condition、needs_clarification 在徽标位取缩写）
- **排序**：overdue → at_risk → ready → active → needs_clarification → waiting_condition → dormant，同级按 due/next_wake 升序、再按 id
- **过滤**：`/` 打开过滤栏，`←→` 预览、`Enter` 应用、`Esc` 取消；`waiting` 匹配 `waiting_condition`
- **详情视图**（`Enter`）：完整 outcome、source、跟进依据、完成条件、最近 3 条 Checkpoint / Delivery、关联 WorkSession
- **不做新创建**：创建走对话或 `commitments.create` IPC（#74 已交付），TUI 不做捕获话术界面——那是 M5.3-WP1（#73）对话侧的事

**落地注（#433）**：数据源 `commitments.list` + `commitments.get` + `checkpoints.list` + `deliveries.list`，30 秒节流轮询 + `Ctrl-R` 强制刷新；「关联 Session」在 #74 的 `row_json` 未暴露 commitment↔session 链接前恒显示「未关联」（E 项，归后续包）；WorkSession 取 `today.view.work_sessions`，M7 首版为空。**不做暂停/恢复/取消的 TUI 按钮**：这些操作走对话或 IPC 命令，TUI 只读列表 + 详情，避免复制整套 commitments 状态机的写入口。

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

- **模板列表来源**：`templates.list` IPC（M4.4-WP4 已交付，读匿名；M10.5-WP2 #917 起改为
  模板库根 `<data_dir>/templates/` 发现单点）：回执 `{"templates": [id...], "entries": [{id,
  template_version, description, deprecated}...]}`——`templates` 兼容保留 id 数组（sebas-web
  `templatesList` 消费 `{templates: string[]}` 不破坏），`entries` 为治理字段视图；
  agents_root 实例不再混列（E1），克隆基底双源解析（模板库优先回退 agents_root，回执
  `source: library / directory`）
- **显示范围**：向导 Step 1 显示模板库条目，文案「以现有 Agent 为原型克隆」保留（双源回退）；
  原「不区分模板与普通 agent 目录」的口径随 #917 废止
- **Agent ID 校验**：小写字母 + 数字 + 连字符，长度 1–64；冲突时提示改名（#434 落地：`agent_wizard.cr` 先比 `agents.list`，服务端再判一次）
- **创建动作**：调 `agents.create` IPC（#429 已交付）；可选字段 Tab 展开，空值不传（#434）
- **创建完成**：自动选中新 Agent，主区切到 Agent Tab（#434 e2e：`spec/admin/tui/wizard_flow_spec.cr`）

## 4. 后端契约扩展

### 4.1 复用既有 IPC

- `agents.list`（#148 已交付，返回 id/category/tags）
- `templates.list`（M4.4-WP4 已交付；M10.5-WP2 #917 起返回模板库根治理字段视图）
- `sessions.read {session_key}`（M1 已交付；`after_cursor` 归档回放属 #403 §4.3 提案，**未实现**）
- `today.view` / `today.dayend`（#74 已交付）
- `commitments.list` / `commitments.get`（#74 已交付）
- `checkpoints.list` / `deliveries.list`（#74 已交付）

### 4.2 新增 IPC

#### `sessions.list` 过滤扩展（`agent_id` / `status`）

现状（`src/admin/ipc/server.cr:230`、`src/platform/store/store.cr:794`）：`sessions.list` 忽略所有请求字段，返回 `store.session_keys`（`SELECT DISTINCT session_key FROM transcripts`）的字符串数组，无 agent、status、last_active_at 维度；`agent_id` 与 `status` 参数**尚未实现**。#403 §4.2 的设计（status/kind/include_archived）也仍是提案。

本提案需要的最小扩展：

```json
{"type": "sessions.list", "id": "...", "agent_id": "main", "status": "active|dormant|archived"}
```

- **数据源改为 `sessions` 表**（#55 已交付）：`session_key / agent_id / kind / fork_id / status / last_active_at / created_at / archived_path`
- **范围差异**：`transcripts` 含全部写入过的会话；`sessions` 仅含经 `lifecycle.touch` 登记的会话（admission / hooks / collaboration 接线 / 前台）。subagent、fork 成员、未接线 collaboration 直投、sessions 上线前的存量键都不在表内——直接切换会让这些会话从 TUI 消失。
- **选择：迁移回填 + 写路径补齐**（推荐），回填 `transcripts` 中缺 `sessions` 行的键：
  - `agent_id` 取键第二段（同 `gateway_collaboration.cr:62`）；`kind` 由 channel 段映射（subagent / fork / collaboration → 同名，其余 user）
  - `status=active`；`created_at` / `last_active_at` 取 MIN/MAX(created_at)
  - 不可解析的键**不跳过**：插入 `agent_id="unknown"` 占位行并记 warn，键与时间仍可查（左栏只列 `agents.list` 已知 agent，这类行在 `sessions.list` 可见但无左栏条目）
  - 写路径补齐：subagent / fork 成员 / collaboration 直投三个调用点补 `touch`，spec 断言新会话必进 sessions 表
  - 验收：迁移后 `sessions.list` 返回的键集合覆盖迁移前全部 `session_keys`（含占位行）
- **兜底（不加迁移时）**：`sessions.list` 合并两源，缺行条目由 transcripts 聚合派生 `last_active_at` / `status`；缺点是派生状态与 `sessions.status` 双轨，仅在无法加迁移时采用。
- **过滤**：`agent_id` 与 `status` 均可选，缺省全量；两者同时出现取交集
- **返回**：条目对象（而非裸字符串），至少含 `session_key` / `agent_id` / `kind` / `status` / `last_active_at`；左栏状态聚合与 §3.3 列表都依赖这些字段
- **兼容**：老客户端按字符串数组解析会破——返回形状变更须与 #403 过滤扩展合并定稿，二选一：`{"sessions": [{...}]}` 新形状（推荐），或保留 `sessions` 字符串数组并另加 `entries` 对象数组；排序 `last_active_at` 倒序，读命令匿名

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
- 后续如果需要实时性，再单独立项（#429 落地偏差见 issue #429 评论）

## 5. 与既有契约的关系

### 5.1 与 [tui-conversational-console.md](tui-conversational-console.md) 的关系

本文 §3 是对该文档 §6.1 的**重大重构**，不是增量修订。本提案已 accepted-design，WP6 落地时：

- 该文档 §6.1 整体被本文替换
- §2 的「零 binding 启动」语义不变
- §3 的 `tui.input` 协议不变
- §5 的控制命令（`/steer` `/stop` `/flush`）语义不变

### 5.2 与 [fork-join-lifecycle.md](fork-join-lifecycle.md) 的关系

#403 的「TUI 三分区」**降级为 Session 层的呈现规则**：

- Active / Fork running / Archived 折叠仍在，但显示位置在「Agent Tab 的 Session 列表」内
- 左栏不再平铺 Session
- 本文 §4.2 的 `sessions.list` 过滤扩展与 #403 §4.2 是同一块后端工作：本文只要 `agent_id` / `status` 最小集，#403 另有 `kind` / `include_archived`，落地时合并定稿一次实现
- **#403 §5.1 的回写并入 WP6（#434）**

### 5.3 与 [commitments-calendar-integration.md](commitments-calendar-integration.md) 的关系

本文 §3.5 / §3.6 是该提案 §3.4（Today 与计划—执行—复盘）在 TUI 层的落地：六段顺序、Projection 临时性、容量缺口显式化均遵循该提案；日终四操作复用 #72 的 `commitment_transitions` 表；不做 WorkSession 的 TUI Pin 入口（M7 受控投影范围）。

### 5.4 与 #52 前台接待的关系

前台 Agent 在左栏显示为 `front-desk` 条目（tags 含 `front-desk`），选中后看到「待分配会话」列表。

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

- [x] Agent 为主轴、三 Tab 主区的信息架构经评审确认
- [x] 左栏 Agent 列表的显示字段与排序规则经评审确认
- [x] Agent Tab 的元数据展示与编辑模式经评审确认
- [x] Agent Tab 的 Session 列表（含 Fork 子会话缩进、Archived 折叠）经评审确认
- [x] Today Tab 的六段视图与日终四操作经评审确认
- [x] Commitments Tab 的列表 + 过滤 + 详情视图经评审确认
- [x] New Agent 向导的最少 2 步流程经评审确认（模板来源 `templates.list` 与显示范围方案经确认）
- [x] `agents.create` / `agents.update` / `sessions.list` 过滤扩展的 IPC 契约经评审确认
- [x] `agent.created` / `agent.updated` 事件的载荷与触发点经评审确认
- [x] 与 #403 §5.1 的回写点已列明
- [x] 与 #72/#74 的复用边界（Today 六段 / 日终四操作 / commitments.list）已列明

## 8. 风险

1. **三 Tab 状态机复杂度**：单一对话视图变为三 Tab + 各 Tab 内子状态（编辑模式 / 详情视图 / 过滤栏）。缓解：Tab 切换是顶层状态机，各 Tab 内部状态独立管理，不交叉。
2. **Today Tab 的数据新鲜度**：轮询可能看到过期数据。缓解：30 秒轮询 + `Ctrl-R` 手动刷新 + 顶部显示「最后更新于 X 秒前」。
3. **空 Agent UX**：新 Agent 无 Session，主区只有元数据 + 空列表。缓解：在 Session 列表底部显示「开始新对话（自动创建 Session）」。
4. **Today Tab 的容量缺口交互**：超容量时显示四操作选项，但选中具体 Commitment 走四操作需进入 `Ctrl-D` 模态——UX 流需在 WP 中细化。
5. **与 #403 的合并成本**：#403 已 accepted-design 并拆 WP1–WP4，本提案落地时 §5.1 需重写。缓解：#403 WP4（TUI 三分区呈现）尚未开工，可在其开工前并入本提案的呈现规则，其 §4.2 过滤扩展与本提案 §4.2 合并落地。

## 9. 实施排期

Maintainer 2026-12-02 裁决 accepted-design，并批准 WP1–WP6 全量纳入 M7；不启用「WP5 延期 M8」的兜底。

- 期子卡：#428；WBS：[M7.3](../plan/wbs/m7-projection.md)。
- WP1：#429 `sessions.list` 过滤扩展 + `sessions` 回填迁移与写路径补齐 + `agents.create` / `agents.update` IPC + 事件 + spec（1–1.5 pd；与 #411 合并落地）。
- WP2：#430 TUI 左栏重构（Agent 列表 + 状态聚合 + 排序 + 选择）+ 三 Tab 骨架 + spec（0.5–1 pd；终端底座与三 Tab 结构位由 M7.8 #580–#584 先行交付，见 [tui-conversational-console.md §6.6](tui-conversational-console.md)）。
- WP3：#431 TUI Agent Tab（元数据展示 + 编辑模式 + Session 列表）+ spec（0.5–1 pd）。
- WP4：#432 TUI Today Tab（六段视图 + 日终四操作模态 + 轮询）+ spec（1–1.5 pd）。
- WP5：#433 TUI Commitments Tab（列表 + 过滤 + 详情视图）+ spec（0.5–1 pd）。
- WP6：#434 New Agent 向导 + 端到端验收 + 文档回写（含 #403 §5.1 回写）+ spec（0.5 pd）。**已交付**：WP1–WP6 全部合入（#429→PR #593、#430→#610、#431→#611、#432→#612、#433→#613、#434 本卡 PR）。
- 合计估时 **4–6.5 pd**；M7 由 4 包 / 6–10 pd / 2 块扩为 10 包 / 10–16.5 pd / 约 4 块。发版卡 #90 必须等 #434 完成；Proposal #417 只保留设计裁决与回链，不聚合子卡。
