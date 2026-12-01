# TUI Agent 视图与团队管理：以 Agent 为主轴的左栏重构（Proposal）

> 状态：**Proposal**（2026-12-01 起草，待评审）。
> 关联：[tui-conversational-console.md](tui-conversational-console.md)（TUI 当前信息架构）、[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md)（弱化 Session + 轻量 Agent 团队）、[fork-join-lifecycle.md](fork-join-lifecycle.md)（分身生命周期与 TUI 三分区）。
> 前置依赖：#146–#149（Agent 分类与标签 + agents.list IPC，M4x 并行轨，**已全部 closed**）、#53（注册双轨统一）、#54（模板库 + 角色卡）、#52（前台接待）、#403（分身生命周期与 TUI 三分区，已 accepted-design）。
> 本文职责：定义 TUI 从「Session 平铺」演进为「Agent 主轴 + Session 折叠」的信息架构、Agent 元数据展示、New Agent 向导与既有 TUI 契约的关系。
> 实施 WBS 待本文评审通过后追加。

## 1. 问题与核心判断

### 1.1 现状

[TUI 提案 §6.1](tui-conversational-console.md) 当前左栏：

```
│ Sessions (Tab 切换)     │
│  ▸ main/local/operator  │
│    main/email/foo       │
│    reception/*          │
│    telegram/bar         │
```

每条 session 键 = `agent:<agent_id>:<account_id>:<channel>:<peer>`。**agent_id 是键的一段，不是界面元素**。

[fork-join-lifecycle.md §5](fork-join-lifecycle.md)（已 accepted-design）补充了三分区（Active / Fork running / Archived 折叠），但**仍以 Session 为主轴**——Agent 不是独立的可选择对象。

### 1.2 与设计理念的偏差

[fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md) 三根轴：

| 轴 | 定位 | 当前 TUI 体现 |
|---|---|---|
| ① 弱化 Session | 用户面对常驻 Agent，不是新会话 | ⚠️ 未落地——左栏仍是 Session 平铺 |
| ② 轻量 Agent 团队 | 快速创建形成团队 | ❌ 未落地——TUI 没有创建 Agent 入口 |
| ③ Fork/Join 影分身 | 任务结束回写本体 | ✅ 已通过 #403 提案补上生命周期 |

**本提案承接轴①与轴②在 TUI 层的落地**。

### 1.3 核心判断

> **TUI 的左栏应该是「Agent 列表」，不是「Session 列表」。Session 是 Agent 的触达通道，应该折叠在 Agent 之下作为子项。用户面对的单位是 Agent，不是 Session。**

这带来三个变化：

1. **Agent 是一等界面元素**：有独立的元数据展示（persona、模型、能力、标签）
2. **Session 折叠**：选中 Agent 后，主区显示该 Agent 的所有 Session（按活跃倒序），用户选择具体 Session 进入对话
3. **New Agent 入口**：基于 #54 模板库 clone_from_template，提供交互式创建向导

## 2. 设计原则

1. **Agent 是用户心智模型**：用户想的是「跟 main 聊聊」「让 coder 看下这段代码」，不是「打开一个 session」。
2. **Session 是触达细节**：同一 Agent 在 TUI/email/telegram 的多个会话，是 Agent 的多个触达通道，不是并列对象。
3. **零 binding 的语义不变**：无 binding 时仍显示 `Run sebas setup`，不进入可输入状态。
4. **#403 三分区不变**：Active / Fork running / Archived 折叠作为 Session 层的呈现规则保留，本提案只改 Agent 层。
5. **创建零重量**：New Agent 默认基于 #54 模板库，最少 2 步（选模板 → 命名）即可创建。

## 3. 信息架构

### 3.1 整体布局

```
┌─ Sebas TUI ─────────────────────────────────────────────────┐
│ Agents (Tab 切换)         │ main · Personal Assistant       │
│ ──────────────────────────│ ──────────────────────────────  │
│ ▸ main        [active]    │ persona: agents/main/SOUL.md    │
│   reception   [idle]      │ model:   deepseek-chat          │
│   coder       [active]    │ tags:    工程 / 默认             │
│                           │ skills:  code-review, release   │
│ + New Agent (Ctrl-N)      │ ──────────────────────────────  │
│                           │ Sessions                        │
│                           │  ▸ local/tui/operator   2m ago  │
│                           │    email/foo            1h ago  │
│                           │    telegram/bar         1d ago  │
│                           │  ⑂ fork:a1b2 #1 (joining)       │
│                           │  ▾ Archived (Ctrl-A)            │
│                           │ ──────────────────────────────  │
│                           │ > _                             │
└───────────────────────────┴─────────────────────────────────┘
```

### 3.2 左栏：Agent 列表

数据源：`agents.list` IPC（#148 已交付）。

每条 Agent 显示：

- **agent_id**：`main` / `reception` / `coder` 等
- **状态指示**：
  - `[active]`：至少有一个 active session 且最近 5 分钟内有 transcript 活动
  - `[idle]`：有 active session 但近期无活动
  - `[dormant]`：所有 session 均 dormant
  - `[empty]`：尚无 session（新创建未对话）
- **可选标签前缀**：tags 中的第一个非空 tag（[来源: #147 Agent category/tags 字段]）

排序规则：

- 主序：状态优先级 active > idle > dormant > empty
- 次序：最近活跃时间倒序
- 同活跃时间按 agent_id 字典序

快捷键：

- `Tab`：隐藏/显示左栏
- `↑` / `↓`：选择 Agent
- `Enter`：选中 Agent 并展示主区
- `Ctrl-N`：触发 New Agent 向导（§3.5）
- `Ctrl-E`：编辑选中 Agent 的元数据（§3.6）

### 3.3 主区顶部：Agent 元数据

选中 Agent 后主区顶部显示：

- **display name**：来自 persona frontmatter 的 `display_name` 字段，缺省用 agent_id
- **persona 路径**：相对 `data_dir` 的路径
- **model**：当前生效模型 ID
- **tags**：#147 定义的 category/tags 字段
- **skills**：#54 SKILL.md frontmatter 中的角色卡列表

**编辑模式**（`Ctrl-E`）：元数据字段进入可编辑状态，修改后调 `agents.update` IPC（**该命令需新增**，见 §4.2）。

### 3.4 主区中部：Session 列表（折叠在 Agent 下）

数据源：`sessions.list {agent_id, status: active|dormant}` IPC（#403 §4.2 已扩展过滤参数）。

显示字段：

- **session_key 短形式**：省略 `agent:<agent_id>:` 前缀（主区顶部已显示 Agent）
  - 例：`local/tui/operator` 而非 `agent:main:local:tui:operator`
- **最近活跃时间**：`2m ago` / `1h ago` / `1d ago`
- **Fork 子会话**：以 `⑂ fork:<id> #<i>` 缩进显示，附 Join 状态 `(joining)` / `(settled)` / `(failed)`
- **Archived 折叠区**：默认折叠，`Ctrl-A` 展开（沿用 #403 §5.1）

**选中具体 Session 后**进入对话视图（即 #403 §5.2 的归档只读模式 / #52 的对话流模式），本提案不修改对话视图本身。

### 3.5 New Agent 向导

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

- **模板列表来源**：#54 `AgentRegistry.list_templates`（已交付）
- **默认选中**：`personal-assistant`
- **Agent ID 校验**：小写字母 + 数字 + 连字符，长度 1–64；冲突时提示改名
- **可选字段**：Tab 展开高级选项；不展开则用模板默认
- **创建动作**：调 `agents.create` IPC（**该命令需新增**，见 §4.2），后端基于 #54 `clone_from_template`
- **创建完成**：自动选中新 Agent，主区显示元数据 + 空 Session 列表，底部输入框提示「开始对话即自动创建首个 Session」

### 3.6 Agent 元数据编辑

`Ctrl-E` 在选中 Agent 时进入编辑模式：

- 可改字段：`display_name` / `model` / `tags` / `persona_file`
- 不可改字段：`agent_id`（创建后固定）
- 保存动作：调 `agents.update` IPC（**该命令需新增**）
- 取消：`Esc` 回退到只读模式，未保存修改丢弃

## 4. 后端契约扩展

### 4.1 复用既有 IPC

- `agents.list`（#148 已交付）：返回 agent_id、category、tags、persona_file、model
- `sessions.list {agent_id, status}`（#403 §4.2 已扩展）：按 Agent 过滤 Session
- `sessions.read {session_key, after_cursor}`（#403 §4.3 已扩展归档回放）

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

删除 Agent 涉及 session/transcript/persona 的级联清理，语义复杂，**不在本期范围**。如需删除，走文件系统手工清理 + `agents.list` 刷新。

### 4.3 事件扩展

#### `agent.created` / `agent.updated`（新增）

```json
{"type": "event.agent.created", "ts": "...",
 "payload": {"agent_id": "my-agent", "template": "personal-assistant"}}
```

- 触发点：`agents.create` / `agents.update` 事务提交后
- 不在持锁路径上同步 publish（沿用 #403 §4.2 的 approval 事件规则）
- TUI 收到后刷新左栏

## 5. 与既有契约的关系

### 5.1 与 [tui-conversational-console.md](tui-conversational-console.md) 的关系

本文 §3 是对该文档 §6.1 的**重大重构**，不是增量修订。评审通过后：

- 该文档 §6.1 整体被本文替换
- §2 的「零 binding 启动」语义不变
- §3 的 `tui.input` 协议不变（session_key 仍是输入目标）
- §5 的控制命令（`/steer` `/stop` `/flush`）语义不变

### 5.2 与 [fork-join-lifecycle.md](fork-join-lifecycle.md) 的关系

#403 的「TUI 三分区」在本提案中**降级为 Session 层的呈现规则**：

- Active / Fork running / Archived 折叠仍在，但显示位置在「选中 Agent 的主区 Session 列表」内
- 左栏不再平铺 Session，因此 #403 §5.1 的「左栏分区」描述需要改写为「主区 Session 列表分区」

**评审通过后 #403 §5.1 需按本文回写**。

### 5.3 与 #52 前台接待的关系

#52 的「匿名/临时会话包装，Session 藏而不删」在 Agent 视图下的语义：

- 未定向消息由前台 Agent 接待
- 前台 Agent 在左栏显示为 `front-desk` 条目（tags 含 `front-desk`）
- 用户选中该 Agent 后看到的是「待分配会话」列表，与普通 Agent 的 Session 列表同形态

## 6. 非目标

- 不做 `agents.delete`（级联清理语义复杂，另立卡）
- 不做 Agent 的批量导入（#161 AMF 格式是独立提案，另立卡）
- 不做 Agent 模板库的 TUI 管理界面（#54 已交付 IPC 命令，TUI 只消费）
- 不做 Agent 的能力/工具白名单编辑（涉及安全边界，需独立设计）
- 不做 Agent 间的消息路由（#184–#187 Agent 间通讯已闭环，与 TUI 视图无关）
- 不做 Web UI 的 Agent 视图（Web UI 是 M4x 平台项，另立卡）

## 7. 验收（设计评审口径）

- [ ] Agent 为主轴、Session 折叠的信息架构经评审确认
- [ ] 左栏 Agent 列表的显示字段与排序规则经评审确认
- [ ] 主区顶部 Agent 元数据展示与编辑模式经评审确认
- [ ] 主区中部 Session 列表（含 Fork 子会话缩进、Archived 折叠）经评审确认
- [ ] New Agent 向导的最少 2 步流程经评审确认
- [ ] `agents.create` / `agents.update` IPC 契约经评审确认
- [ ] `agent.created` / `agent.updated` 事件的载荷与触发点经评审确认
- [ ] 与 #403 §5.1 的回写点已列明

## 8. 风险

1. **左栏复杂度上升**：从「平铺 Session」变为「Agent 列表 + 主区 Session 列表」两层结构，TUI 状态机更复杂。缓解：左栏只维护 Agent 选中态，主区 Session 列表是 Agent 选中态的纯函数。
2. **`agents.update` 的热更新边界**：model 变更是否即时生效？persona_file 变更是否需要重启 turn？需在 WP 实施时逐字段定义。
3. **空 Agent 的 UX**：刚创建的 Agent 无 Session，主区只有元数据 + 空列表。需要一个明显的「开始对话」入口——目前设计是「底部输入框输入即自动创建首个 Session」，但这个交互需要在 WP 中细化。
4. **与 #403 的合并成本**：#403 已 accepted-design 并拆 WP1–WP4，本提案落地时 #403 §5.1 需要重写。缓解：#403 的 WP4（TUI 三分区呈现）尚未开工，可在其开工前并入本提案的呈现规则。

## 9. 后续工作

- 本提案评审通过后，按 §3–§4 拆 WP：
  - WP1：`agents.create` / `agents.update` IPC + 事件 + spec（0.5–1 pd）
  - WP2：TUI 左栏重构（Agent 列表 + 排序 + 选择）+ spec（0.5–1 pd）
  - WP3：TUI 主区 Agent 元数据展示 + 编辑模式 + spec（0.5–1 pd）
  - WP4：TUI 主区 Session 列表（含 #403 三分区呈现规则）+ spec（0.5–1 pd）
  - WP5：New Agent 向导 + 端到端验收 + 文档回写（0.5 pd）
- 合计估时 **2.5–4.5 pd**，归 **M7 主线（v0.5.0）**。
- #403 §5.1 的回写并入本提案的 WP4。
