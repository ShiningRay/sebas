# Agent 模板与角色卡同层语义：模板库、实例化契约与治理（Proposal）

> 状态：**accepted**（2026-12-19 定稿）；实现进度以期子卡 #915 为准。
> 落地：WP1 #942（免模板建档）、WP2 #1098（模板库根与治理字段）、WP3 覆盖集与审计载荷（覆盖集八项生效、api_key 拒收、"agent.created" 增 template_version / template_sha256 两基底口径）随 M10.5-WP3 #918 合并；WP4 文档统一、WP5 独立验收进行中。
> Tracking：[Proposal #162](https://github.com/ShiningRay/sebas/issues/162)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/162#issuecomment-7862686000)（模型 B 为 Maintainer 指定）｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/162#issuecomment-7092281723)｜
> [研判 2](https://github.com/ShiningRay/sebas/issues/162#issuecomment-7156398919)。
> 关联：[#161 AMF](https://github.com/ShiningRay/sebas/issues/161)——模板格式未来折回 AMF，本版不依赖；
> [#429 TUI Agent 视图](https://github.com/ShiningRay/sebas/issues/429)——`agents.create` 家族基座；
> [skill-sedimentation.md](skill-sedimentation.md)——fork 角色技能挂点；
> [spec/08 多 Agent](../spec/08-multi-agent.md)、[proposal-lifecycle.md](../process/proposal-lifecycle.md)、
> [M10.5 WBS](../plan/wbs/m10-agent-template-semantics.md)。
> 本文职责：定义模板与角色卡的同层关系、模板库存储与发现、实例化契约与治理边界。
> fork role 接线、AMF 字段定义、`agents.delete` 不在本文。
> 修订记录：2026-12-19 定稿并排入 M10.5（模型 B 指定裁决；Q2–Q9 取建议项，§7 落卡号，§8 转裁决记录）。

## 1. 背景

#162 提出「Agent 模板语义、实例化契约与生命周期」作为独立设计对象：M4.4-WP2（#54，PR #181）把
「模板库 + 角色卡」当一张卡落地，但「模板是不是角色卡」「模板能否继承」「实例化后与模板的关系」
「模板如何治理」四个问题从未被当成契约回答。两轮研判（2026-11-23、2026-11-25）核实：代码先行落地的
语义是「模板 = agent 目录原型；角色卡 = SKILL.md `role:` 标签；人格差异走 persona_patch」——
既不是提案 §1 的模型 A（两层），也不是模型 B（同层）。

2026-12-19 Maintainer 裁决：**按模型 B——模板 = 角色卡（同层）**。同层指概念不分两层：
「模板」与「角色卡」都是「未实例化的 Agent 原型」这一个对象；实例化 = 把原型填充为
`agents.<id>` 配置节点与目录。本契约据此定稿，并收编同日裁决的「免模板从零建档」路径
（`template` 空 = 从零）。

## 2. 现状与差距（2026-12-19 main `e2deb7a` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| 模板克隆：目录全量复制 + persona patch，同名拒绝，失败回滚 | `src/agents/agents.cr`（`clone_from_template`） | 只复制目录，不写 `agents.<id>` 配置；model 等字段无从继承 |
| 模板发现：`disk_ids` 返回 agents_root 下含 SOUL.md 的子目录 | 同上 | 模板与实例不可区分，`templates.list` 混列（研判实测 4） |
| 治理字段：template_version / instantiated_from / deprecated 全无 | 全仓检索零命中 | 版本、废弃、追溯三项空白 |
| 管理面写路径：`agents.create` 写 config + 目录原子发布 + reload + 账本 | `src/agents/agent_admin.cr`（#429） | 空档从零建档在途（本机草稿）；覆盖集只有 model / display_name / tags / persona_patch |
| IPC / HTTP `templates.clone` / `templates.list` | `src/admin/ipc/admin_commands.cr` | list 返回 `disk_ids`，与实例混列 |
| fork 角色技能：SKILL.md `role:` 标签 + fork role 过滤 + 字面 `Role card:` 后缀 | `src/agents/skills/`、`src/platform/cli/gateway_skills.cr` | 机制可用；「角色卡」术语在文档里指向技能层，与模型 B 冲突 |
| AgentConfig 已有 category / tags / display_name | `src/platform/config/schema.cr`（#147 / #148） | create 覆盖集未含 category / provider / memory / tools |

## 3. 目标与非目标

目标：

- 「模板」与「角色卡」在文档与实现中指向同一对象：未实例化的 Agent 原型；fork 技能层的
  `role:` 标签改称「fork 角色技能」，机制不变。
- `templates.list` 只列模板库并带 template_version / description / deprecated；模板与实例可区分。
- 实例化统一走 `agents.create`：覆盖集首版八项；快照语义（实例化后与模板无活链接）；
  同名默认拒绝；账本审计带模板版本与 sha256。
- 示例模板两则可直接照抄，存量迁移有指引。

非目标：

- 不改 fork role 语义与 SKILL.md role 过滤机制（Q7）；fork role 引用模板作人格基底后续另议。
- 不做 `agents.delete`、`--force` 覆盖、模板继承（extends）、远程模板库（add-repo）、
  persona 片段级继承。
- 不引入 AgentConfig 模板节点类型或数据库表；模板真相源是文件系统。
- AMF 字段定义与批量导入属 #161；本版不依赖 #161 定稿。

## 4. 设计

### 4.1 概念定稿：模板 = 角色卡（同层）

- 模型 B：模板就是角色卡，都是「未实例化的 Agent 原型」，不区分两层。一个原型 = 一个目录：
  SOUL.md（人格基底）+ 可选记忆文件 + `template.yml`（治理字段）。
- 实例化 = 把原型填充为 `agents.<id>` 配置节点 + agents_root 目录。实例是运行态，
  与原型无活链接（快照语义，§4.3）。
- 术语修订：「角色卡」从此指原型本身。SKILL.md frontmatter `role:` 标签是 fork 时的技能过滤挂点，
  改称「fork 角色技能」，不再占用「角色卡」一词；机制（M7.4 契约 §4.3 的 allowlist + role 过滤、
  字面 `Role card:` 后缀）原样保留（Q7）。
- 「以现有 agent 为原型再建一个」是同层语义的自然结果：实例也可以充当别人的基底（双源解析，§4.2）。
  模型 A 的「基底 + 可装卸人格 patch」两层隐喻随之废弃；人格差异由 persona_patch 直接追加
  SOUL.md（现状）表达。

### 4.2 模板库存储与发现

- 模板库根：`<data_dir>/templates/`，与 `agents/`、`skills/` 同构；根不存在视为空库，不报错（Q2）。
- 模板条目：`templates/<id>/` 目录 + SOUL.md；`template.yml` 承载治理字段——`template_version`
  （字符串，缺省 v0）、`description`（缺省空）、`deprecated`（布尔，缺省 false）。
  字段缺省容错，文件缺失整目录按缺省处理（Q3）。
- `templates.list` 只扫模板库根，回执带三个治理字段；agents_root 实例不再混列（修复研判实测 4）。
  IPC 与 HTTP 同形。
- 克隆基底双源：`agents.create(template: X)` 与 `templates.clone` 先查模板库根，无 X 再回退
  agents_root 现有目录（含实例）；回执标明基底来源 `library` / `directory`。
  `clone_from_template`、`AgentAdmin`、IPC `templates.clone` 共用同一解析单点。
- 克隆产物剥离 `template.yml`：实例目录不进模板清单（E4）。
- 存量迁移：agents_root 内当模板用的目录可原地保留（双源回退兼容），迁移指引随示例模板给出（WP4）；
  不做自动迁移。
- 发现面取最小组：`templates.list` 按 id 排序即可，不做 category / tags 分组——模板不是
  AgentConfig 节点，#147 的字段不适用于模板层。
- 2026-12-24 修订（M11.2-WP4 #939）：`template.yml` 折回 AMF v1 语法，经与导入共用的
  `AgentManifestParser` 模板容错档解析；`amf`/`id` 与治理字段按 AMF 校验，缺 `amf` 键仍按 v1
  兼容，缺省治理字段仍为 v0 / 空串 / false。模板条目不得内联人格（人格只来自同目录 SOUL.md）；
  解析失败或含人格字段的条目从 `templates.list` 的 `templates` / `entries` 中剔除并记一条 warn，
  不阻塞启动；回执形状与治理字段语义不变。可选实例化缺省字段由解析器接受，但不改变本期实例化语义。

### 4.3 实例化契约

- 统一入口：`agents.create`（管理面写路径：写 `agents.<id>` 子树 + 目录 staging → 原子 rename →
  reload 先验后换 → 账本）。IPC `templates.clone` 保留为裸目录克隆（无配置写入），
  两者语义差异在回执中声明（Q4）。
- 覆盖集首版（八项）：`model`、`provider`（引用 providers.<name>）、`display_name`、`tags`、
  `category`、`persona_patch`、`memory.window`、`tools.allow`（agent 级相对全局白名单收窄）。
  校验复用 `Config::Loader` 同一判据；`api_key` 出现即拒绝——凭据走 providers + vault，
  管理面不收明文（fail-closed，#850 后闭集口径）。
- model 继承链：显式 model → 被克隆模板的 `agents.<id>.model`（directory 基底时）→
  `agents.main.model`；从零建档走 main 缺省。全部缺失时报错文案给出可操作指引。
- 幂等：同名（目录或配置节点任一存在）默认拒绝，不覆盖（Q5）。提案原建议的显式 `--force`
  收窄为不做：无 `agents.delete`，force 覆盖等于隐式删除通路，与 fail-closed 冲突；
  待 `agents.delete` 设计时一并裁决。
- 快照语义：实例化完成后，模板后续更新不影响已实例化 agent（研判实测 2 已验证现状成立）；
  本契约不引入通知 / 刷新机制。
- 从零建档：`template` 空 = `stage_fresh`（默认 SOUL.md + persona_patch 追加），
  收编为契约条款（Q9，2026-12-19 裁决）。
- 审计：以管理面账本为准——`agent.created` 载荷增 `template_version` 与 `template_sha256`
  （library 基底）；directory 基底记 `directory` 与目录 sha256。不写实例侧文件，避免第二事实源（Q6）。
  提案 §3 的 `instantiated_from: <template>@<version>` 由这两项载荷承载。

### 4.4 治理：版本、废弃、回收

- 版本：`template_version` 由维护者改模板时递增；账本记录实例化时的版本与 sha256，
  事后可判「实例化之后模板是否又改过」。
- 废弃（**2026-12-23 修订**）：治理字段 `deprecated` 照常读写并在 `templates.list` 如实展示（默认不过滤）；
  原「默认隐藏（`--all` 可见）与克隆回执提示」三态（E8）经 Maintainer 2026-12-23 裁决**顺延移出 v0.8.0**，不作本期实现与验收承诺，留待后续另行立项排期。
- 回收：不设自动 GC（模板是设计资产，研判 4 同口径）；删除模板目录是文件系统操作，
  不入管理面命令。
- 审批：本地单用户平台无审批流；模板入库 = 放目录 + 写 `template.yml`。
  跨团队分发与远程库不做（AMF `source` 字段预留，#161）。

### 4.5 fork role 与技能挂点的边界

- fork `role` 参数现状做两件事：字面 `Role card: <role>.` 后缀进分身 system prompt；
  SKILL.md `role:` 匹配的 fork 角色技能注入。本契约不改（Q7）。
- 「fork role 引用某张角色卡（模板）作人格基底」是有价值的后续演进（模型 B 下隐喻自然），
  列为开放问题，不在本期设计。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/08-multi-agent.md` | 新增 §8.5「模板库与实例化」契约摘要 |
| `skill-sedimentation.md` §4.3 等处 | 「角色卡」措辞改「fork 角色技能」，机制描述不变 |
| `examples/templates/` | 两则示例模板（代码审查员、发布工程师）+ 存量迁移指引 |
| `docs/design/README.md` 与 proposals 索引 | 本契约条目 |
| CHANGELOG | `[Unreleased]` 条目 |

## 6. 验收口径

每条可在隔离实例复现，HTTP 与 IPC 用同一服务层断言：

- E1 `templates.list` 只列模板库目录并带 template_version / description / deprecated；
  agents_root 实例不出现。
- E2 `agents.create(template: X)` 模板库无 X 时回退 agents_root，回执标明基底来源
  （library / directory）。
- E3 空 template 从零建档：目录含默认人格 + patch 追加段，无模板内容混入；model 缺省继承 main。
- E4 克隆产物目录不含 `template.yml`。
- E5 快照语义：模板内容改写后，已实例化 agent 的 SOUL.md 与配置不变。
- E6 重名拒绝：目录或配置节点任一存在即拒，不覆盖既有目录与配置。
- E7 覆盖集八项各自生效并落入 `agents.<id>` 对应字段；`api_key` 出现回 400。
- E8（**2026-12-23 Maintainer 裁决顺延移出 v0.8.0**，非本期验收项）：原拟 `templates.list` 默认隐藏、`--all` 可见、克隆回执带提示；v0.8.0 验收按 E1–E7 计，E8 后续另行立项排期。
- 对照组：IPC `templates.clone` 与 HTTP 同形；TUI 向导两入口（模板库 / 现有 agent）不回归；
  `agents.update` 既有字段面不回归。

## 7. 工作包切片（M10.5）

2026-12-19 排入 M10 子期 M10.5，期子卡 #915；
WBS 见 [m10-agent-template-semantics.md](../plan/wbs/m10-agent-template-semantics.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 免模板建档收口：template 空档从零建档与 model 继承链 | 0.5–1 pd | #916 |
| WP2 | 模板库根与治理字段：根发现、template.yml、templates.list 区分模板、双源解析 | 1–1.5 pd | #917 |
| WP3 | 实例化参数覆盖集扩展与账本审计载荷 | 1–1.5 pd | #918 |
| WP4 | 术语与文档统一：fork 角色技能改名、spec §8.5 与示例模板 | 0.5 pd | #919 |
| WP5 | 独立验收：E1–E8、多传输走查与 v0.8.0 门禁增补 | 1–1.5 pd | #920 |

合计 4–6 pd。WP1 → WP2 → WP3；WP2 → WP4；{WP3, WP4} → WP5，GitHub 原生 `blocked_by`。
WP5 按 M10 各子期惯例新增。挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-19 Maintainer 指令「按模型 B：模板 = 角色卡（同层）设计，排 M10」，判 accepted-design。
Q1 为 Maintainer 指定裁决；Q2–Q9 取本文建议项与两轮研判推荐，八项未经 Maintainer 逐项指定，
按整体通过取建议项。如需改动在裁决评论下追加说明，Scribe 据此修订。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 模板与角色卡关系 | B：同层，都是未实例化的 Agent 原型（指定） |
| Q2 | 模板库存储 | A：独立根 `templates/`，list 只列模板库；克隆基底双源 |
| Q3 | 模板元数据 | A：`template.yml` 三字段，缺省容错 |
| Q4 | 实例化入口与覆盖集 | A：统一 `agents.create`，八项覆盖集，`api_key` 拒收 |
| Q5 | 幂等 | A：同名默认拒绝；`--force` 不做（提案原建议收窄，理由见 §4.3） |
| Q6 | 实例化审计 | A：账本为准，载荷增 version 与 sha256，不写实例文件 |
| Q7 | fork role 衔接 | A：保持现状；引用模板作人格基底后续另议 |
| Q8 | 与 #161 AMF 边界 | A：模板格式首版目录原型 + `template.yml`，AMF 就绪后折回 |
| Q9 | 免模板建档 | A：`template` 空 = 从零，收编为契约条款 |

## 9. 风险与兼容性

- `templates.list` 回执形状变化（只列模板 + 新字段）：本仓 `src/` 消费点为 IPC / HTTP 路由与
  TUI 向导；`sebas-web` 独立仓未核对，WP2 落地前核对，必要时保留兼容字段过渡。
- 克隆基底双源：模板库优先、agents_root 回退。同 id 同时存在于两处时取模板库（回执标 library），
  行为可预期；不设合并提示。
- 覆盖集扩展是公开行为变化：新增参数此前被闭集校验拒绝（#901 口径），无静默兼容问题；
  `api_key` 继续拒绝。
- 术语修订只动文档措辞，SKILL.md frontmatter `role:` 字段名与解析不变，存量技能文件零迁移。
- WP1 的在途草稿（本机未提交）与本契约条款同源（同日裁决），收口时按 spec 全绿 + 四项门禁重审，
  不推倒重写。

## 10. 未验证与来源

- 代码事实核实：2026-12-19，macOS arm64，origin/main `e2deb7a`；源码阅读 + 研判实测引用
  （研判 2 的五项 scratch 探针输出）。
- 在途草稿：本机工作树未提交改动（`src/agents/agent_admin.cr`、`src/agents/agents.cr`、
  `src/admin/service/commands.cr`、`spec/agents/agent_admin_spec.cr`、
  `spec/admin/web_console_write_spec.cr`），引同一裁决。
- 未实测：`templates/` 根方案、覆盖集扩展、审计载荷均未实现，本文为设计定稿而非实现验证；
  实现后由 M10.5-WP5 按契约 §6 复跑。
- 源码依据：`src/agents/agents.cr`、`src/agents/agent_admin.cr`、`src/agents/skills/skills.cr`、
  `src/admin/ipc/admin_commands.cr`、`src/admin/service/commands.cr`、
  `src/platform/config/schema.cr`、`src/platform/cli/gateway_skills.cr`、
  `src/orchestration/engine.cr`、`src/orchestration/fork/snapshot_builder.cr`。
