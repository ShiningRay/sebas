# Agent Manifest Format（AMF）与批量导入通路：格式标准、`agents.d` 装载与原子导入（Proposal）

> 状态：**accepted**（2026-12-19 定稿）；实现进度以期子卡 #935 为准。
> Tracking：[Proposal #161](https://github.com/ShiningRay/sebas/issues/161)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/161#issuecomment-7868691764)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/161#issuecomment-7092088176)｜
> [研判 2](https://github.com/ShiningRay/sebas/issues/161#issuecomment-7092245220)｜
> [研判 3](https://github.com/ShiningRay/sebas/issues/161#issuecomment-7155964061)。
> 关联：[#162 Agent 模板语义](https://github.com/ShiningRay/sebas/issues/162)——模板格式随本期折回 AMF，
> 契约 [agent-template-semantics.md](agent-template-semantics.md)；[#429](https://github.com/ShiningRay/sebas/issues/429)
> `agents.create` 写路径；[spec/03](../spec/03-core-concepts.md) §3.4、[spec/11](../spec/11-hot-reload.md)、
> [proposal-lifecycle.md](../process/proposal-lifecycle.md)、
> [M11.2 WBS](../plan/wbs/m11-agent-manifest-import.md)。
> 本文职责：定义 AMF 的字段闭集与版本键、`agents.d/` 的装载与覆盖优先级、批量导入的原子批次语义，
> 以及模板格式折回 AMF 的口径。实例化语义（快照、同名拒绝、账本）归 agent-template-semantics.md。
> 目录包 / front-matter 形态、自动导入（丢文件即建档）、AMF 继承、插件自定义解析器、远程模板库不在本文。
> 修订记录：2026-12-19 定稿并排入 M11 子期 M11.2（第 2 项为 Maintainer 指定裁决；§7 落卡号，§8 转裁决记录）；
> 2026-12-24 实现偏差与示例回写（M11.2-WP5 #940，见 §11）。

## 1. 背景

#161 指出：Sebas 的 Agent 完全依赖主配置 `agents.<name>` 逐条手写，铺开一个 Agent 团队要在同一文件里
重复写大段 YAML；从其他工具迁移没有批量入口；Agent 集合无法当作可分发的资产。这与「轻量 Agent 团队」的
定位不符。提案把问题拆成两份产物：一份可跨工具交换的 Agent 描述格式（AMF），以及把 AMF 并入运行时的
批量导入通路。

2026-11-23 的三份研判确认方向成立、与 #162 分工成立，并列出八项待裁决；其中第 2 项（配置归属）与
第 4 项（persona 落点）在 #162 定稿后前提已变化。2026-12-19 Maintainer 指令「通过，排M11」，并经询问
就第 2 项指定取 ii。本契约据此定稿，并与同日定稿的 M10.5 模板语义对齐。

## 2. 现状与差距（2026-12-19 main `0115079` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| `agents` 是单一 `Hash(String, AgentConfig)`；字段含 model / provider / fallbacks / retry / persona_file / display_name / avatar / api_key / memory / tools / skills / session / category / tags / compaction | `src/platform/config/schema.cr`（`AgentConfig`） | 无文件级 Agent 描述，只有主配置一个入口 |
| `api_key` 为遗留字段：启动时 `Gateway#migrate_secrets` 迁 vault 后置 nil；凭据走 `providers.<name>` | `src/platform/config/schema.cr`、`src/platform/cli/gateway_secrets.cr`、`Loader#migration_hints` | 研判第 7 项「引用语法尚不存在」已不成立 |
| 配置只有一个 `Loader.load(path)`；`validate` 聚合全部错误，provider 悬空、category / tags 词法、retry / fallbacks 同一判据 | `src/platform/config/loader.cr` | 无 `agents.d/` 合并，错误路径只认 `agents.<name>.<field>` |
| 热更新只 watch `config.yaml` 与 `.env` 所在目录（非递归），先验后换 | `src/platform/config/reload.cr`（`ReloadManager#start_watching`） | 目录级 Agent 配置变更不会触发重载 |
| `AgentAdmin#create`：目录 staging → 原子 rename → 写 `agents.<id>` 子树 → reload 先验后换 → 账本 `agent.created`；同名拒绝 | `src/agents/agent_admin.cr`、`src/agents/agent_config_document.cr` | 只支持从模板单个创建，无批量、无来源文件 |
| `AgentAdmin#update` 只写主配置，`UPDATE_FIELDS` 五项 | `src/agents/agent_admin.cr` | 对 `agents.d` 条目写入主配置会整体遮蔽原文件 |
| 运行层人格只读 `agents_root/<id>/SOUL.md`；`persona_file` 只有装载校验、无运行期消费者 | `src/agents/agents.cr`（`AgentInstance`） | AMF 的人格必须落 SOUL.md 才生效 |
| `agents.list` 读 `Config.agents`，条目九字段 | `src/admin/service/commands.cr`（`agents_list`） | 看不出条目来自主配置还是 `agents.d` |
| CLI 顶层无 `agents` 命令；`templates.clone` / `templates.list` 走 IPC | `src/platform/cli/cli.cr`、`src/admin/ipc/admin_commands.cr` | 无导入入口 |
| fork / subagent 只需 `agent_id` 并 `registry.get_or_create` | `src/agents/subagent.cr` | 导入的 Agent 天然兼容，无需特殊标记 |
| M10.5（已定稿，未开工）：模板库 `<data_dir>/templates/<id>/` + SOUL.md + `template.yml`；实例化统一 `agents.create`；「AMF 就绪后折回」 | [agent-template-semantics.md](agent-template-semantics.md) §4.2–§4.3、Q8 | 模板格式尚未用 AMF 描述 |

## 3. 目标与非目标

目标：

- 一份 AMF 规范：字段闭集、版本键、人格来源约定，可脱离宿主仓库分发。
- `agents.d/` 作为导入 Agent 的配置真相：按文件名装载，主配置同名节点覆盖，目录变更触发热更新。
- 一次导入一批 Agent：原子批次，任一失败整批不入库，错误定位到「来源文件 + Agent id + 字段」。
- 导入与 `agents.create` 共用同一发布原语；导入的 Agent 可被 fork / subagent 直接使用。
- 模板库条目改用 AMF 语法，与导入共用同一解析器（M10.5 Q8 的「折回」）。

非目标：

- 目录包（形态 C）与 front-matter Markdown（形态 D）：后续增量。
- 自动导入（丢文件即建档）：`agents.d/` 的目录 watch 只承担热更新。
- AMF 继承 / mixin；插件注册自定义 AMF 解析器（#159）。
- 自动创建 Binding：导入的 Agent 仍须用户显式在 `bindings[]` 绑定渠道，fail-closed 不变。
- 入库（方案 iii）、独立 Conversation 式的第二真相源、远程模板库与批量分发。
- Agent 运行期生命周期、工作流 DSL、`agents.delete`。

## 4. 设计

### 4.1 AMF v1 文档

AMF 是 YAML 文档；每份描述一个 Agent。导入路径严格：版本键缺失或不被识别即拒绝整批。

```yaml
amf: v1                 # 必填；缺失或非 v1 → 拒绝整批
id: writer              # Agent id（目录名与会话键段，沿用 AgentAdmin::ID_PATTERN）；形态 A 可省略
display_name: 写手
avatar: "✍️"
category: writing
tags: [draft, review]
provider: openai        # 引用 providers.<name>；凭据只经 provider + vault
model: gpt-4o-mini      # 省略时按继承链：template → main
template: base-writer   # 可选：克隆基底（模板库优先、agents_root 回退）
persona_patch: |        # 可选：与 template 搭配
  …
persona: |              # 内联人格；见 §4.2 人格来源四选一
  …
memory: { window: 50 }
tools: { allow: ["*"] }
skills: [planning]
session: {}
compaction: {}
fallbacks: []
retry: {}
source: team-writers   # 预留：分发来源标识，只进账本，无行为
```

- 字段闭集 = 元字段（`amf` / `id` / `source`）+ `AgentConfig` 的全部非遗留字段。每个字段都有
  `AgentConfig` 上的明确目标，不引入运行时专属字段。
- 拒收：`api_key` 与遗留 `provider_ref`，出现即拒绝整批；未知键同样拒绝（闭集校验，#850 口径）。
- 治理字段 `template_version` / `description` / `deprecated` 只在模板库条目中出现（§4.5），
  导入路径视为未知键。
- `persona` / `persona_file` / `template` / `persona_patch` 是建档输入，不写入 `AgentConfig`。

### 4.2 人格来源四选一

运行层只读 `agents_root/<id>/SOUL.md`，所以人格必须在发布时落盘。一份 AMF 的人格来源只能取一种：

| 来源 | 产物 |
|---|---|
| `template`（+ 可选 `persona_patch`） | 克隆基底 SOUL.md 并追加 patch（M10.5 口径） |
| `persona` | 内联正文即 SOUL.md |
| `persona_file` | 发布时读入外置文件写 SOUL.md；字段本身不进配置 |
| 全缺 | 默认 SOUL（M10.5「从零建档」口径） |

同时出现两种及以上 → 拒绝，错误定位到冲突字段。

### 4.3 `agents.d/` 装载与覆盖

- 位置：`<config.yaml 所在目录>/agents.d/`，与主配置同目录，便于一起进版本库；目录不存在视为空。
- 文件：`*.yml` / `*.yaml`，一个文件一份 AMF；文件名（去扩展名）即 Agent id。`id` 可省略，
  出现则必须等于文件名。子目录与非 YAML 文件忽略。
- 合并：按文件名排序并入 `agents` 哈希；同 id 重复出现属配置错误，装载失败。
- 覆盖优先级（ii，Maintainer 指定）：主配置 `agents.<id>` **节点级覆盖** `agents.d` 同名条目——
  整个节点以主配置为准，不做字段合并；被覆盖的文件记一条 info 日志。
- 校验：合并后的 `agents` 走既有 `Loader.validate` 同一判据；来自 `agents.d` 的错误路径带来源
  `agents.d/<file>#<id>.<field>`。
- 热更新：`ReloadManager` 的 watch 目标增加 `agents.d/` 目录（非递归）；新增、修改、删除文件都走
  先验后换，非法内容被拒且旧配置继续生效。删除文件与从主配置删除 `agents.<id>` 同语义。
- 真相分工：`agents.d/<id>.yml` 是该 Agent 配置字段的真相；`agents_root/<id>/SOUL.md` 是人格的真相。
- 可见性：`agents.list` 条目增加 `origin`（`config` / `agents.d`），其余字段不变。

### 4.4 批量导入通路

- 命令：`agents.import`，服务层单点。CLI `sebas agents import <path> [--dry-run]` 经 IPC 由 gateway
  执行（gateway 须运行，同 `accounts create --qr` 口径）；HTTP `/api/v1/agents.import` 只接受内联
  `manifest`，不读服务器路径。IPC 与 HTTP 同形。
- 来源形态首版两种：A——目录下每个 YAML 文件一份 AMF；B——单个 manifest，顶层 `amf: v1` 加
  `agents:` 列表，每份必须带 `id`。
- 批次原子：解析全部 → 校验全部 → 全部通过才落盘 → 一次 reload。任一失败整批拒绝，
  回执列出全部错误，零文件落盘。校验项：字段闭集、版本键、人格四选一、id 词法、批内重复 id、
  与主配置 / `agents.d` / `agents_root` / 模板库撞名、model 继承链可解析。
- 落盘：逐个写 `agents.d/<id>.yml`（规范化后的 AMF）并发布 `agents_root/<id>/`；reload 被拒或
  中途失败时回滚本批已写的文件与目录。
- 与 `agents.create` 共用发布原语：目录 staging、原子 rename、reload 先验后换、账本。`agents.create`
  仍写主配置（M10.5 不变）；创建与导入统一做撞名检查，两侧都不得出现同名并存后静默覆盖。
- 写回真相文件：`agents.update` 修改 `agents.d` 条目时写回 `agents.d/<id>.yml`，不在主配置新增节点。
- 审计：每个导入 Agent 一条 `agent.imported`（来源、批次 id、amf 版本、文件 sha256）；账本与回执不含凭据。
- 回执提示导入的 Agent 尚未绑定渠道。

### 4.5 模板格式折回 AMF

- 模板库条目的 `template.yml` 改用 AMF 语法：`amf`、`id`、治理字段 `template_version` / `description` /
  `deprecated`，以及可选的实例化缺省（model / provider / display_name / tags / category 等）。
  人格仍在同目录 SOUL.md，模板库条目不内联 `persona`。
- 与导入共用同一解析器，严格度按入口分档：导入路径缺版本键即拒绝；模板库路径保持 M10.5 的缺省容错
  （缺版本键按 v1），条目解析失败时不被 `templates.list` 列出并记一条 warn，不阻塞启动。
- `templates.list` 回执形状与治理字段语义不变；M10.5 的示例模板随本期改为 AMF 语法。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/03-core-concepts.md` §3.4 | 配置树增 `agents.d/` 与覆盖优先级 |
| `spec/11-hot-reload.md` §11.3 | 重应用矩阵增 `agents.d/` 目录 watch |
| `spec/09-admin-protocol.md` §9.2 | `agents.import` 与 `agents.list.origin` |
| `agent-template-semantics.md` §4.2 | 模板条目格式折回 AMF 的修订记录 |
| `examples/amf/` | 形态 A 与形态 B 各一则示例 |
| `docs/design/README.md` 与 proposals 索引 | 本契约条目 |
| CHANGELOG | `[Unreleased]` 条目 |

## 6. 验收口径

每条可在隔离实例复现，IPC 与 HTTP 用同一服务层断言：

- E1 形态 A：目录内 N 份 AMF 一次导入 N 个 Agent，文件名即 id。
- E2 形态 B：单 manifest 内 N 份 AMF 一次导入，每份带 `id`。
- E3 版本键：缺 `amf` 或非 `v1` → 整批拒绝。
- E4 原子批次：批内任一 Agent 非法 → 整批拒绝、零文件落盘，回执列出全部错误并定位到
  「来源文件 + Agent id + 字段」。
- E5 凭据：AMF 含 `api_key` 或 `provider_ref` → 整批拒绝；账本与回执不含凭据。
- E6 人格四选一各自产出预期 SOUL.md；两种并存 → 拒绝。
- E7 落点：导入后 `agents.d/<id>.yml` 为配置真相，主配置无该节点，`agents.list` 可见且
  `origin: agents.d`。
- E8 覆盖优先级：主配置与 `agents.d` 同名并存 → 主配置节点级覆盖，日志可见。
- E9 装载校验：`agents.d` 条目 provider 悬空等错误装载期 fail-loud，错误路径带来源。
- E10 热更新：`agents.d/` 增、改、删文件触发先验后换；非法内容被拒且旧配置继续生效。
- E11 导入后免重启可用：配 Binding 后可路由，可作 fork / subagent 目标。
- E12 `agents.update` 修改 `agents.d` 条目后改动落在 `agents.d/<id>.yml`，主配置不新增节点。
- E13 撞名：导入与 `agents.create` 均拒绝与主配置、`agents.d`、`agents_root` 已有 id 撞名。
- E14 模板折回：`template.yml` 以 AMF 语法解析并与导入共用解析器；`templates.list` 回执形状不变。
- E15 账本：每个导入 Agent 一条 `agent.imported`，载荷含来源、批次 id、amf 版本与 sha256。
- 对照组：无 `agents.d/` 时装载行为不变；`agents.create` 主配置路径与 M10.5 模板实例化不回归。

## 7. 工作包切片（M11.2）

2026-12-19 排入 M11 子期 M11.2，期子卡 #935；
WBS 见 [m11-agent-manifest-import.md](../plan/wbs/m11-agent-manifest-import.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | AMF 规范与解析器：字段闭集、版本键、人格四选一、错误定位、AgentConfig 映射单点 | 1.5–2.5 pd | #936 |
| WP2 | `agents.d/` 装载、覆盖与热更新：合并、节点级覆盖、目录 watch、`origin` | 2–3 pd | #937 |
| WP3 | 批量导入通路：`agents.import`、CLI、原子批次、发布原语共用、写回真相文件、撞名检查、账本 | 2.5–4 pd | #938 |
| WP4 | 模板格式折回 AMF：`template.yml` 改用 AMF 语法，共用解析器，示例模板 | 1–1.5 pd | #939 |
| WP5 | 契约与文档回写：spec 03 / 09 / 11、示例、迁移指引 | 1–1.5 pd | #940 |
| WP6 | 独立验收：E1–E15、对照组与 v0.9.0 门禁增补 | 1.5–2.5 pd | #941 |

合计 9.5–16 pd。WP1 → WP2 → WP3；WP1 → WP4；{WP3, WP4} → WP5 → WP6，GitHub 原生 `blocked_by`。
WP3 另以 M10.5 的 #916、#918 为前置，WP4 以 #917、#919 为前置（跨期边，方向后指向前）。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-19 Maintainer 指令「通过，排M11」，判 accepted-design。第 2 项为 Maintainer 指定（同日经询问确认）；
第 1、4 两项研判列为需拍板而未经逐项指定，按整体通过取建议项；第 3、5、6、8 项取研判建议项；
第 7 项因事实变化修正（见下）。§4.3 的合并顺序与错误路径形状、§4.4 的命令面、§4.5 的分档严格度
由 Scribe 按提案与研判展开，属建议项的落地细化而非新增裁决；如需改动在裁决评论下追加说明。

| 编号 | 问题 | 裁决 |
|---|---|---|
| 1 | 来源形态 | A + B 首版；C / D 后续增量（建议项，未经逐项指定） |
| 2 | 与 `agents.<name>` 的关系 | ii：`agents.d/<id>.yml` + 主配置节点级覆盖（**指定**） |
| 3 | AMF 版本号 | 带版本键 `amf: v1`，协商失败拒绝整批 |
| 4 | persona 落点 | 随导入写 `agents/<id>/SOUL.md`，与 `agents.create` 共用发布原语（建议项，未经逐项指定） |
| 5 | 导入入口 | CLI 先；自动导入作后续增量 |
| 6 | 批量失败回滚 | 原子 |
| 7 | 凭据引用 | AMF 不收 `api_key`，凭据走 `providers.<name>` + vault（原建议因事实变化修正） |
| 8 | 继承 / 插件解析器 | 首版不做，写进非目标 |

## 9. 风险与兼容性

- **写命令双落点**：`agents.create` 写主配置、导入写 `agents.d/`，靠节点级覆盖与统一撞名检查避免静默遮蔽；
  `agents.update` 必须写回真相文件，否则一次更新就会让 `agents.d` 条目失效（E12 守住）。
- **热更新面扩大**：`agents.d/` 的增删改会改变 `Config.agents`；删除条目后运行中的实例与归档不强制卸载，
  与从主配置删除同语义，文档须明示。
- **M10.5 未交付**：WP3 依赖其 `agents.create` 写路径与覆盖集，WP4 依赖模板库根与示例模板，以跨期
  `blocked_by` 表达；M10.5 若调整拆包，M11.2 的边随之更新。
- **模板格式折回是已定稿契约的修订**：agent-template-semantics.md §4.2 随 WP4 追加修订记录，不改治理语义。
- 存量用户不受影响：无 `agents.d/` 时装载、热更新、`agents.*` 命令行为不变（对照组）。

## 10. 未验证与来源

- 代码事实核实：2026-12-19，macOS arm64，origin/main `0115079`；源码阅读。
- 未实测：`agents.d/` 目录 watch 在三平台 file_watcher 后端上的事件粒度、大批量（百级 Agent）导入的
  reload 耗时；本文为设计定稿而非实现验证，实现后由 M11.2-WP6 按契约 §6 复跑。
- 源码依据：`src/platform/config/schema.cr`、`src/platform/config/loader.cr`、`src/platform/config/reload.cr`、
  `src/agents/agents.cr`、`src/agents/agent_admin.cr`、`src/agents/agent_config_document.cr`、
  `src/agents/subagent.cr`、`src/admin/service/commands.cr`、`src/platform/cli/cli.cr`、
  `src/platform/cli/gateway_secrets.cr`、`src/platform/cli/gateway.cr`。

## 11. 实现偏差与口径回写（M11.2-WP5 #940）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3 记录实现相对契约的偏差与细化，
供后续实现与 M11.2-WP6 验收对账：

- **`agents.d/` 监听细节**：`ReloadManager#start_watching` 仅在启动时目录已存在才把 `agents.d/`
  加入 watch 目标；目录创建/删除以及文件增删改由目录指纹（文件名 + size + mtime）轮询兜底覆盖。
  watch 事件只匹配直接子文件 `.yml` / `.yaml` 与目录自身，扩展名大小写不敏感；目录不存在视为空。
- **`agents.d/` 严格解析与 `model` 回退**：装载层用 AMF 导入严格档解析每个文件，因此 `amf: v1` 必填、
  治理字段视为未知键；AMF 省略 `model` 时按 `main` 的模型（无 `main` 时取默认 `main` 目标）补全，
  不解析 `template` 的模型（手工迁移建议显式写 `model`；导入路径会按 `template` → `main` 解析并写回）。
  主配置覆盖 `agents.d` 条目时记 info 日志且 `agents.list.origin` 报 `config`。
- **`agents.import` 参数与回执**：服务层参数闭集为 `manifest` / `path` / `dry_run`，`manifest` 与 `path`
  恰给其一（HTTP 传 `path` 在传输层 400）。回执为 `{batch_id, dry_run, imported, agents, count, notice}`，
  `imported` 与 `agents` 同内容；每项 `{agent_id, id, origin: "agents.d", config_path, source, amf,
  sha256, model}`。非 dry-run 除 `agent.imported` 账本（`agent_id` / `source` / `origin` / `batch_id` /
  `amf` / `sha256`）外，还按每个导入 Agent 发 `agent.created` 事件（`template` 空串）。
- **`dry_run` 校验边界**：dry-run 只做解析/映射/撞名/template 与 model 继承/`persona_file` 可读性校验，
  不执行 reload；`provider` 引用存在性等装载级校验只在真实导入的 reload 阶段触发并整批回滚。
  这是验收口径需显式核对的边界（契约 §4.4 原列校验项均在 dry-run 覆盖范围内）。
- **`persona_file` 相对路径基准**：形态 A 为输入目录，形态 B 为 manifest 所在目录，HTTP/内联
  `manifest` 为 `config.yaml` 所在目录；`persona_patch` 单独出现（无 `template`）按冲突拒绝。
- **`agents.update` 写回真相文件**：写回实际装载的 `agents.d/<id>.yml` 或 `.yaml`（不强制改成 `.yml`），
  只改根映射字段、不重写为规范化 AMF，主配置不新增节点；`agents.list.origin` 对合成默认 `main`
  与主配置覆盖条目均报 `config`。
- **模板容错档（§4.5）**：`template.yml` 缺 `amf` 按 v1、缺治理字段按 `v0` / 空串 / `false`；
  条目内联人格（`persona` / `persona_file` / `template` / `persona_patch`）不合法，解析失败或含人格字段的
  条目从 `templates.list` 剔除并记 warn，不阻塞启动。示例与迁移指引落在 `examples/amf/`。
