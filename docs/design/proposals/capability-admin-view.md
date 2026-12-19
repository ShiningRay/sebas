# 能力面管理视图：tools.list 与管理面 skills 读侧

> 导航：[提案索引](../README.md) ｜ [WBS M9.3](../plan/wbs/m9-capability-view.md) ｜ 提案 issue：[#697](https://github.com/ShiningRay/sebas/issues/697)
> 状态：**accepted**（2026-12-11 定稿）。排期 M9（M9.3，4 个实现包 6.5–9.5 pd），裁决见
> [#697 裁决评论](https://github.com/ShiningRay/sebas/issues/697#issuecomment-7605508448)。
> 修订记录：2026-12-11 初稿并定稿（Q1–Q4 按候选 A）；首期**只读切片**，`tools.allow.update` 另立提案。
> 2026-12-13 实现落地：三条命令已进 spec §9.2 契约表与命令表（`tools.list` #715、`skills.list` /
> `skills.view` #716；契约行与文档回写 #717）。
> 2026-12-19 收尾修订：文中「读命令匿名 / 匿名可读」是定稿时口径，已随 2026-12-16 Maintainer 收紧裁决（#853）废止——
> HTTP 仅 `sessions.list` 匿名，其余读命令一律要求 token；正文保留定稿表述，现行口径以 [09-admin-protocol.md](../spec/09-admin-protocol.md) §9.3 为准。

## 1. 问题与现状

证据复核（与 #697 正文一致，另有三处修正，见 §2 与 §3.5）：

| 名字 | 实际形态 | 现状 |
|---|---|---|
| `skills.list/view/manage` | agent 工具（`src/tools/skills_tools.cr`） | 已实现，受 `tools.allow` 裁剪，经 Executor 审批门，读正文会写 usage |
| `tools.allow` | 配置字段 `agents.<id>.tools.allow` | 已实现（`Registry#restrict_to`），无管理面写入口 |
| `tools.list` / 管理面 `skills.*` | 管理面命令 | **不存在**，spec §9.2 未声明 |

后果：运维无法回答「这个 agent 实际能用哪些工具、为什么少了 web.fetch」；技能库的使用计数与
stale 状态只有 agent 侧工具能看。

## 2. 裁决（2026-12-11）

| 问题 | 裁决 |
|---|---|
| Q1 生效面口径 | **A**：取 **turn 期真值**。把 `attenuated_registry` + `register_dialog_fork_tool` + front-desk 收窄抽成 `Tools::Face.build`，`agent_turn` 与管理面共用；用双 registry 差集（`["*"]` vs 真 allow）得出 `excluded_by`。 |
| Q2 首期范围 | **A**：只读——`tools.list` + 管理面 `skills.list` / `skills.view`（不记 usage）；`tools.allow.update` 另立提案。 |
| Q3 allow 写入审批（留待另立提案） | **A**：若做，走既有 L3 审批门（与 `skills.manage` 同级，`SideEffect::Irreversible`）；本期不实现，仅在 §6 记录约束。 |
| Q4 spec §9.2 | **A**：补契约行，随 #692–#697 管理面命令族统一补；本提案落 `tools.list` / `skills.list` / `skills.view` 三行（M9.3-WP4）。 |

## 3. 契约

### 3.1 通则

- 命令名与既有管理面同族：`tools.list`、`skills.list`、`skills.view`；入参 `invalid_argument`、
  未知 agent `not_found`、其余 `internal`。
- 只读命令匿名可调（与 `agents.list` / `runs.list` 一致）；不写 usage、不过 Executor、不受
  `tools.allow` 裁剪——管理面是运维视角，与 agent 侧工具权限是两个边界。
- 载荷字段 `null` 而非缺省；命令层不拼展示文案。

### 3.2 `tools.list { agent? }`

返回该 agent 的**实际生效面**（turn 期真值），而非配置白名单：

```json
{"agent": "main",
 "allow": {"raw": ["*"], "normalized": "*"},
 "tools": [{"name": "message.send", "source": "builtin", "side_effect": "external_write", "risk": "medium", "included": true},
           {"name": "web.fetch", "source": "web", "side_effect": "network_read", "risk": "low", "included": false, "excluded_by": "tools.allow"}],
 "excluded": [{"name": "web.search", "source": "web", "reason": "plugin_disabled"}]}
```

- `source` 词表：`builtin` / `skills` / `assembly`（装配期注册，如 web）/ `plugin` / `mcp` / `dialog_fork`。
- `excluded_by` 词表：`tools.allow` / `not_assembled` / `plugin_disabled` / `front_desk_narrowed`。
- `allow.normalized`：`nil` 与 `["*"]` 统一归一成 `"*"`；空数组归一成 `[]`（唯一会清空的取值）。
- `agent` 省略时取主 agent（`config.default` 解析结果），回执明写所选 agent。
- 双 registry 差集：全集用 `allow=["*"]` 装配、生效面用真 allow 装配，差集 → `excluded_by=tools.allow`；
  「全集里根本没有」→ `not_assembled`；`Registry#restrict_to` 是不可逆删除且不记清单，故不能直接拿它
  反推，必须按此重建。

### 3.3 `skills.list`

`Skills::Manager#index` 字段（`name / description / role / path / locked`）叠加 `usage` 与 `stale`：

```json
{"skills": [{"name": "release-flow", "description": "…", "role": "…", "path": "…", "locked": false,
             "usage": {"count": 3, "last_activity": "2026-12-01T08:00:00Z"}, "stale": false}],
 "usage_available": true}
```

- `stale` 必须照搬 `Curator#stale_candidates` 的两条口径：**无 usage 记录不算候选**（缺证据 ≠ 未使用）、
  `locked` / `pinned` 跳过；两条口径只有一处实现，管理面调用同一段判定。
- `usage_available`：`UsageStore#all` 读失败 fail-open 返回空表时置 `false`，避免把「读失败」显示成
  「全部未使用」。

### 3.4 `skills.view { name }`

管理面直读 `Manager#view`：`{name, body, front_matter, role, path, locked}`；不写 usage、不过审批门、
不受 allow 裁剪。`name` 不存在返回 `not_found`。

### 3.5 `Tools::Face.build`

单点装配，签名语义：

```text
Tools::Face.build(channels, collaboration, agent, front_desk : Bool)
  -> {effective : Registry, excluded : Array(ExcludedEntry)}
```

- 内部顺序与 `agent_turn` 现状一致：`default_registry` → `register_skills_face` → collaboration
  → web 面 → dialog fork 面 → front-desk 收窄。
- `agent_turn` 改为调用它（行为不变），`tools.list` 用同一函数；断言同一 agent 两次装配集合一致。
- 「复用 `restrict_to` 同一判定」的说法废弃：`restrict_to` 无返回值、不记被删清单，差集必须重建。

### 3.6 spec §9.2

补三行：`tools.list { agent? }`、`skills.list`、`skills.view { name }`；认证栏与只读命令一致。
同批 #692（accounts.*）等命令由各自提案补行，本提案不代写。

## 4. 非目标

- `tools.allow.update` 与任何 allow 写命令（另立提案）。
- 插件 / MCP 的启用状态管理面（#694、#456）；`tools.list` 只在来源已装配时标 `plugin` / `mcp`，
  未装配来源不虚构条目。
- 前端 Tools / Skills 视图渲染（#676 非目标第 1 条）。
- 变更 agent 侧 `skills.*` 工具行为。

## 5. 与 #676 / #694 / #456 的关系

- #676 的 Web 台只接线 Agent / Today / Commitments 三视图，Tools / Skills 后端被明确排除；
  本提案补的正是该后端，前端接线另批。
- 来源聚合只做「已装配来源」的标注；#694 插件管理面、#456 MCP 工具面落地后自动进入 `source`。

## 6. 风险与约束

- **装配时序**：`Face.build` 必须与 `agent_turn` 走同一依赖注入路径，否则管理面会造出第四种口径；
  抽取时以 spec 断言两处一致。
- **提权面（写入另议）**：`tools.allow` 任何来源导致变空一律拒绝；若日后做写入，须快照 allow 原文、
  回执 `added[] / removed[]` 分列、走 L3；`memory.search` 曾因 CWE-862 被前台摘除，视为数据面先例。
- **usage 读**：读路径无锁，但 Windows 上 `write_all` 先删再 rename 的窗口会让读拿到 fail-open 空表；
  `usage_available` 是兜底，不是概率修复。

## 7. 验收

- `tools.list` 与 turn 期实际下发的工具集合一致（同一 agent 断言）；`excluded_by` 能准确解释
  allow 裁剪、未装配、插件禁用、front-desk 收窄四类。
- `allow` 归一化：`nil` / `["*"]` → `"*"`，`[]` 原样；回执不含秘密。
- `skills.list` 的 `stale` 与 `Curator#stale_candidates` 完全一致（无 usage / locked / pinned 三例）。
- `skills.view` 不产生 `.usage.json` 写入；读一次后 usage 计数不变。
- 三命令 IPC 与 HTTP 形状一致、匿名可读；`crystal spec`、`make lint`、`make release` 全绿。

## 8. 排期

M9.3 四包 6.5–9.5 pd：WP1 `Tools::Face.build` 抽取与双 registry 差集 2.5–3.5；WP2 `tools.list`
1.5–2；WP3 管理面 skills 读侧 2–3；WP4 spec §9.2 契约行 0.5–1。全部以 M9.1-WP1（#677）
共享命令服务为前置。
