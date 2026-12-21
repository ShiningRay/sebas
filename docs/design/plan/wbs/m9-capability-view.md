# M9.3 WBS：能力面管理视图（只读切片，随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[capability-admin-view.md](../../proposals/capability-admin-view.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：[#697](https://github.com/ShiningRay/sebas/issues/697)

## 期目标与口径

- **目标**：给运维一个**可信的生效面**——`tools.list` 报 turn 期真值（含 allow 裁剪、未装配、插件禁用、
  front-desk 收窄四类排除原因），管理面 `skills.list` / `skills.view` 读技能库但不写 usage；
  并把 `Tools::Face.build` 抽成 agent_turn 与管理面共用的单点装配。
- **范围**：只读切片。`tools.allow.update` 不排（提权写入另立提案，Q2=A、Q3=A 仅作约束）。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0。
- **周期**：4 个实现包 6.5–9.5 pd；与 M9.1/M9.2 共用 M9 周块，按单人容量在 B.2 重排。
- **共享前置**：全部包以 M9.1-WP1（共享命令服务，#677）为前置。

## 包总览

| 包 | 主题 | kind | 估时 | 前置 |
|---|---|---|---|---|
| M9.3-WP1 | `Tools::Face.build` 抽取与双 registry 差集 | — | 2.5–3.5 pd | M9.1-WP1 |
| M9.3-WP2 | `tools.list` 命令与来源/排除标注 | — | 1.5–2 pd | M9.1-WP1、WP1 |
| M9.3-WP3 | 管理面 skills 读侧（list + view） | — | 2–3 pd | M9.1-WP1 |
| M9.3-WP4 | spec §9.2 契约行与文档回写 | — | 0.5–1 pd | WP2、WP3 |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
M9.1-WP1 ─┬─> M9.3-WP1 ─> M9.3-WP2 ─┐
          │                          ├─> M9.3-WP4
          └─> M9.3-WP3 ───────────────┘
```

## M9.3-WP1 `Tools::Face.build` 抽取与双 registry 差集

- **目标**：把 `gateway.cr` 里逐 turn 的装配序列（`default_registry` → skills 面 → collaboration →
  web 面 → dialog fork 面 → front-desk 收窄）抽成 `Tools::Face.build`，`agent_turn` 改用之；另建全集
  registry（`allow=["*"]`）与真 allow 的差集，输出 `{effective, excluded[]}`。
- **范围**：`src/tools/`（Face 模块）、`src/orchestration/collaboration/`（装配钩子签名不变）、
  `src/platform/cli/gateway*.cr`、`src/orchestration/fork/`（fork 面装配复用）；spec 断言两处一致。
- **交付物**：`Tools::Face.build` 纯装配函数与 `ExcludedEntry{name, source, reason}`；`agent_turn`
  改为调用方；单测：同一 agent 两次装配集合一致，且 front-desk / web 禁用 / collaboration 失败三种
  分支的排除原因正确。
- **非目标**：改变装配顺序或工具集合；引入全局缓存。
- **验收**：`agent_turn` 行为与改动前一致（既有 spec 全绿）；`excluded.reason` 四类词准确；
  `crystal spec` 全绿。
- **估时**：2.5–3.5 pd。

## M9.3-WP2 `tools.list` 命令与来源/排除标注

- **目标**：`tools.list { agent? }` 返回生效面 + `allow{raw,normalized}` + 每项 `source` / `side_effect` /
  `risk` / `included` / `excluded_by`；`agent` 省略取主 agent 并明写。
- **范围**：`src/admin/service/`、`src/admin/ipc/`、`src/admin/http/`；契约 §3.1、§3.2。
- **交付物**：命令实现与两传输接线、来源映射（builtin / skills / assembly / web / dialog_fork；
  plugin / mcp 未装配不虚构）、allow 归一化函数。
- **非目标**：写命令；Tools 前端视图。
- **验收**：同一 agent 的 `tools.list` 与 turn 期下发集合一致；allow 为空数组时生效面为空且回执
  `normalized: []`；IPC 与 HTTP 形状一致、匿名可读。
- **估时**：1.5–2 pd。

## M9.3-WP3 管理面 skills 读侧（list + view）

- **目标**：`skills.list` = `Manager#index` + usage 计数 + `stale`（照搬 `Curator#stale_candidates` 口径，
  无 usage 不算候选、locked/pinned 跳过）+ `usage_available`；`skills.view` 直读 `Manager#view`，
  不写 usage、不过审批、不受 allow。
- **范围**：`src/agents/skills/`（只读组合，不改写路径）、`src/admin/service/`、两传输接线；契约 §3.3–§3.4。
- **交付物**：两命令、stale 单一实现、`usage_available` 兜底。
- **非目标**：`skills.archive` / `skills.manage` 管理面化；前端视图。
- **验收**：`stale` 与 curator 完全一致（无 usage / locked / pinned 三例）；`skills.view` 前后
  `.usage.json` 不变；`skills.view` 未知名称 `not_found`。
- **估时**：2–3 pd。

## M9.3-WP4 spec §9.2 契约行与文档回写

- **目标**：在 spec §9.2 契约表补 `tools.list` / `skills.list` / `skills.view` 三行（认证栏与只读命令
  一致），并把实现回写进 `docs/design/spec/09-admin-protocol.md` 命令分组；同批 #692–#697 的其余
  行由各自提案补，不在本包代写。
- **范围**：`docs/design/spec/09-admin-protocol.md`、`docs/design/proposals/capability-admin-view.md`
  状态与排期行、WBS 交叉引用。
- **交付物**：三行契约 + 命令分组更新 + 文档一致性自检。
- **非目标**：其他管理面命令的契约行；行号锚（`tools/check_docs.rb` 拦截）。
- **验收**：`ruby tools/check_docs.rb` FAIL=0；`verify docs` 对改动文件 0 blocker；spec 行与实现
  载荷字段一一对应。
- **估时**：0.5–1 pd。

## 交付记录

### M9.3-WP1 `Tools::Face.build` 抽取与双 registry 差集（#714，2026-12-13）

- 新增 `src/tools/face.cr`：`Face.build(channels, collaboration, agent, front_desk,
  *, config, skills_root, web_face, fork_registrar)` 把 `gateway.cr` 里逐 turn 的装配序列
  （基础 → 技能 → 协作 → web → 命令 → fork）收成单点，顺序与改动前一致；`tools.allow`
  裁剪在装配内做（`restrict_to`），front-desk 收窄在最后一道（只留 `session.read`）。
  装配结果 `Face{effective, excluded, web_face, front_desk}`；`excluded[]` 每项
  `{name, source, reason}`，`reason` 词表固定为 `tools.allow` / `front_desk_narrowed` /
  `not_assembled` / `plugin_disabled`，由
  `Face.reason_for` 统一映射，调用方不各自拼口径。`Face.source_of` 是来源单点映射
  （builtin / skills / collaboration / web / dialog_fork / command），plugin / mcp
  因未装配不虚构来源。
- `agent_turn` 改调 `build_tool_face`（`gateway_dispatch.cr`）：依赖注入（`@config` 快照、
  `@skills_root`、`@web_face` 缓存持有者、fork provider 工厂）留在 Gateway，装配顺序在
  Face；删除 dispatch 内并行的三份序列——`attenuated_registry`、
  `restrict_registry_to_read_only`、`register_skills_face`、`register_web_face`，以及
  `gateway_web_face.cr` 的重复装配体。
- 测试走同一装配单点：`spec/support/collaboration_spec_helper.cr` 的 `collab_tool_face`
  改调 `Tools::Face.build`（不再复制序列）；新增 `spec/tools/face_spec.cr` 五例——
  未装配差集 / `tools.allow` 差集 / front-desk 收窄 / `command.enabled` 后不再差集 /
  同 agent 两次装配集合一致且 `to_h` 序列化可读。
- 验证：`crystal spec` 2077 examples, 0 failures, 0 errors（11 pending 为既有真机/平台
  跳过）；`crystal tool format --check` 通过；`ameba` 656 files 0 issues；
  `ruby tools/check_docs.rb` FAIL 0（WARN 58 为既有存档）。`gateway.cr` 守住 400 行闸
  （`gateway_dispatch_spec.cr` 断言）。
- 未做（本包范围外）：`tools.list` 命令与 HTTP 形状（WP2 #715）、管理面 skills 读侧
  （WP3 #716）、spec §9.2 三行契约（WP4 #717）。

### M9.3-WP2 `tools.list` 命令与来源/排除标注（#715，2026-12-13）

- 新增 `src/admin/service/tools_view.cr`：`ToolsView#list` 用同一 `Tools::Face.build_with_allow`
  装两次——全集（`allow=["*"]`、不收窄）与生效面（agent 的 allow + front-desk 收窄）——差集
  即「被 allow 裁掉 / 被前台档收窄」的部分。`Registry#restrict_to` 不可逆且不记清单，只能
  这样重建；`source` 按契约收口为 `builtin / skills / assembly / web / dialog_fork / plugin`
  （`contract_source` 映射 `Face.source_of` 的 base/collaboration/command/fork 等装配来源），
  `excluded_by` 取 `Face::REASONS`。allow 归一化：`nil` 与 `["*"]` → `"*"`、`[]` → `[]`、
  名单原样；省略 `agent` 取主 agent（本仓库约定 `config.agents["main"]`）并在回执明写，
  未知 agent 404 `not_found`，非字符串/空串 400。
- 两传输接线：`Commands` 加 `tools.list`（`COMMANDS` / dispatch / `setter tools_view`，未注入
  回 501），HTTP `COMMAND_ROUTES` 加 `{"GET", "/api/v1/tools.list"} => "tools.list"`（读命令，
  匿名可读），`GatewayHooks#wire_tools_view` 用 `@channels` / `@collaboration_messenger` /
  `@skills_root` 装配（与 turn 期 Face 同源）。IPC 与 HTTP 都经 `Commands#call`，形状单点。
- 测试 `spec/admin/tools_view_spec.cr` 九例：省略 agent 取主并归一 `"*"`；白名单外
  `excluded_by=tools.allow`；`allow: []` 生效面为空且 `normalized: []`；前台档
  `front_desk_narrowed`；未知 agent 404 / 非字符串与空串 400；`side_effect`/`risk` 不越词表；
  `included` 集合与 turn 期 `Face.build` 下发集合逐名一致；`Commands` 未注入 501、注入后与
  视图同形。
- 验证：`crystal spec` 2086 examples, 0 failures, 0 errors（10 pending 为既有真机/平台跳过）；
  `crystal tool format --check` 通过；`ameba` 658 files 0 issues；`ruby tools/check_docs.rb`
  FAIL 0。
- 未做（本包范围外）：`skills.list` / `skills.view`（WP3 #716）、spec §9.2 三行契约
  （WP4 #717）、Tools 前端视图（非目标）。

### M9.3-WP3 管理面 skills 读侧（#716，2026-12-13）

- 新增 `src/admin/service/skills_view.cr`：`SkillsView#list` = `Manager#index` + usage 计数
  + `stale` + `usage_available`；`#view` 直读 `Skills.parse`（不写 usage、不过审批、不受
  `tools.allow`）。`stale` **不重写判定**——直接调 `Curator#stale_candidates`，与自动归档
  同一段代码：无 usage 条目不算候选（缺证据 ≠ 未使用）、locked/pinned 跳过。
- `UsageStore#all_with_status : Tuple(Hash(String, Usage), Bool)`（`all` 委托之）：侧车
  文件缺失 → `{空表, true}`；顶层不是 object / 缺 `skills` 映射 / 解析异常 → `{空表, false}`
  ——管理面据此回 `usage_available: false`，避免把「读不出来」显示成「都没用过」而误导
  批量归档。`usage.count` = use + view + patch，`last_activity` 为 RFC3339 或 null。
- `skills.view { name }` 回 `{name, body, front_matter, role, path, locked}`：`front_matter`
  用 `YAML.parse(...).to_json` 原样转对象；`body` 取 `Skill#instructions`（已 strip）；
  名称缺失/空串 400，目录或 `SKILL.md` 缺失、frontmatter 非法 404 `not_found`。
- 两传输接线：`Commands` 加 `skills.list` / `skills.view`（`COMMANDS` / dispatch /
  `setter skills_view`，未注入 501）；HTTP `COMMAND_ROUTES` 加 `{"GET",
  "/api/v1/skills.list"}` 与 `{"GET", "/api/v1/skills.view"}`（只读、匿名可读）；
  `GatewayHooks#wire_skills_view` 用 `@skills_root` 装配（与 agent 侧 Face 同源）。
- 测试 `spec/admin/skills_view_spec.cr` 六例：`stale` 与 `Curator#stale_candidates`
  逐条一致且无 usage / locked / pinned 三例都不算；计数为三类之和、无记录给 0/null；
  侧车坏掉时 `usage_available=false` 且 stale 全 false；`skills.view` 前后 `.usage.json`
  字节不变；缺失/空名 400、未知技能 404 `not_found`；`Commands` 未注入 501、注入后与
  直调同形。
- 验证：`crystal spec` 全绿（输出见下）；`crystal tool format --check` 通过；`ameba`
  660 files 0 issues；`ruby tools/check_docs.rb` FAIL 0。

### M9.3-WP4 spec §9.2 契约行与文档回写（#717，2026-12-13）

- `docs/design/spec/09-admin-protocol.md` §9.2 契约表新增「能力面（M9.3，#697）」行：
  `tools.list {agent?}`、`skills.list`、`skills.view {name}` 三条均匿名读，形状指回契约
  §3.2–§3.4；命令表口径由 21 条改为 24 条并补入三命令。
- `docs/design/proposals/capability-admin-view.md` 修订记录补 2026-12-13 实现落地行
  （#715 / #716 / #717）。
- 验证：`ruby tools/check_docs.rb` FAIL 0（WARN 58 既有存档）；`verify docs` 对改动文件
  0 blocker。文档-only 包，无源码变更。
