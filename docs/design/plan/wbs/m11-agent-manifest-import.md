# development-plan M11.2 · Agent Manifest Format（AMF）与批量导入通路：格式标准、`agents.d` 装载与原子导入（9.5–16 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10.5 Agent 模板语义](m10-agent-template-semantics.md) ｜ [M11 全渠道外部对话](m11-external-conversations.md)
> ｜ [M11.3 记忆分层](m11-agent-memory-layers.md) ｜ [M11.4 回执通道](m11-workflow-report-channel.md)
> ｜ [M11.5 transcript 全文检索](m11-transcript-full-text-search.md) ｜ [M11.6 动态压缩](m11-compaction-token-trigger.md) ｜ [M11.7 run 终态封口](m11-compaction-run-terminal-seal.md)
> 契约：[agent-manifest-format.md](../../proposals/agent-manifest-format.md)；
> Proposal [#161](https://github.com/ShiningRay/sebas/issues/161) 已 accepted-design 并排入 M11。
> 期子卡 [#935](https://github.com/ShiningRay/sebas/issues/935)。
> 实现进度（2026-12-24）：WP1–WP5 已合入（#936/#937/#938/#939/#940）；WP6 自动化验收证据汇编（#941，见
> [m11-gate.md](../../review/m11-gate.md) M11.2 段）；未验证项（三平台 watch 粒度、百级导入耗时等）见该段。

## 1. 范围与裁决

M11.2 把 Agent 变成可分发的资产（#161 三份研判确认的方向与分工）：一份 AMF 规范（字段闭集、版本键、
人格来源四选一）；`agents.d/<id>.yml` 作为导入 Agent 的配置真相，主配置同名节点覆盖，目录变更免重启生效；
一次导入一批 Agent，原子批次、任一失败整批不入库；导入与 `agents.create` 共用发布原语；模板库条目改用
AMF 语法。Maintainer 2026-12-19 指令「通过，排M11」，并经询问就配置归属指定取 ii。

- 配置归属（第 2 项，Maintainer 指定）：ii——`agents.d/<id>.yml` 为配置真相，主配置 `agents.<id>`
  节点级覆盖（不做字段合并）。
- 来源形态（第 1 项=A+B）：首版收 A 多文件目录 + B 单 YAML manifest；C / D 后续增量。
- persona 落点（第 4 项）：随导入写 `agents/<id>/SOUL.md`，与 M10.5 的 `agents.create` 共用发布原语。
- 版本键（第 3 项）：`amf: v1`，协商失败拒绝整批。入口（第 5 项）：CLI 先，自动导入作后续增量。
- 回滚（第 6 项）：原子。凭据（第 7 项，因事实变化修正）：AMF 不收 `api_key`，凭据走
  `providers.<name>` + vault。继承与插件解析器（第 8 项）：首版不做。

非目标：目录包与 front-matter 形态、自动导入、AMF 继承 / mixin、插件自定义解析器、自动创建 Binding、
入库、远程模板库、`agents.delete`、Agent 运行期生命周期与工作流 DSL。

边界：

- 第 2 项为 Maintainer 指定；第 1、4 两项研判列为需拍板而未经逐项指定，按整体通过取建议项；
  第 7 项原建议「沿用明文过渡字段」所依据的事实已不成立，按 M10.5 Q4 与 #850 闭集口径修正。
  如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- `agents.create` 仍写主配置（M10.5 不变）；两处落点靠节点级覆盖与统一撞名检查避免静默遮蔽。
- 现有 M11-WP1–WP7（#923）名称、卡不动，M11 标题不改。M11.2 的 Automation order 取 `[11, 2, n]`，
  排在 `[11, 0, n]` 之后；不改变当前 active 主线。
- M11.2 六包因此都是 v0.9.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #916（M10.5-WP1 免模板建档收口）、#918（M10.5-WP3 覆盖集与审计载荷） | M11.2-WP3 开工前 | 原生 `blocked_by` 跨期边；导入与 `agents.create` 共用发布原语，撞名检查落在同一份 `AgentAdmin` |
| #917（M10.5-WP2 模板库根与治理字段）、#919（M10.5-WP4 术语与文档统一） | M11.2-WP4 开工前 | 原生 `blocked_by` 跨期边；`template.yml` 与示例模板改为 AMF 语法 |
| #429（`agents.create` 写路径）、#53（双轨统一） | 已交付 | 目录 staging、原子 rename、reload 先验后换、账本；不建跨期 blocked_by |
| M10 · v0.8.0 主线 | M11 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| 外部依赖 | 无 | 验收用隔离实例与临时目录 |

M10.5 尚未开工。M10.5 若调整拆包，M11.2 的四条跨期边随之更新。

## 3. 工作包

### M11.2-WP1 AMF 规范与解析器：字段闭集、版本键与 AgentConfig 映射单点（1.5–2.5 pd，#936）

- 目标：AMF v1 有唯一的解析与校验入口；非法文档在任何落盘之前被拒，错误定位到
  「来源文件 + Agent id + 字段」。
- 范围：字段闭集 = 元字段 + `AgentConfig` 非遗留字段，未知键、`api_key`、`provider_ref` 拒绝；
  版本键与 id 词法；人格四选一校验；AMF → `AgentConfig` 映射纯函数；解析器严格度分档
  （导入严格 / 模板库容错）；形态 B manifest 与形态 A 单文档共用解析器。
- 交付物：解析器、映射单点、错误定位、spec。
- 依赖：无前置。
- 验收：契约 §6 的 E3、E5、E6 的解析层断言；未知键拒绝；错误串含来源、id 与字段。

### M11.2-WP2 `agents.d/` 装载、覆盖与热更新（2–3 pd，#937）

- 目标：`agents.d/<id>.yml` 成为导入 Agent 的配置真相；主配置同名节点覆盖；目录变更免重启生效。
- 范围：`Config::Loader` 合并 `agents.d/`（主配置同目录、按文件名、文件名即 id、重复 id 报错）；
  节点级覆盖与 info 日志；合并后走既有 `validate`，错误路径带 `agents.d/<file>#<id>.<field>`；
  `ReloadManager` 增 `agents.d/` 目录 watch；`agents.list` 增 `origin`。
- 交付物：合并、覆盖、目录 watch、`origin`、spec。
- 依赖：M11.2-WP1。
- 验收：契约 §6 的 E8、E9、E10；对照组（无 `agents.d/` 时行为不变）不回归。

### M11.2-WP3 批量导入通路：`agents.import` 与原子批次（2.5–4 pd，#938）

- 目标：一次导入一批 Agent，任一失败整批不入库；导入与 `agents.create` 共用发布原语。
- 范围：服务层单点；CLI `sebas agents import <path> [--dry-run]` 经 IPC，HTTP 只收内联 manifest；
  形态 A / B；批次原子（解析 → 校验 → 落盘 → 一次 reload）；撞名（主配置 / `agents.d` /
  `agents_root` / 模板库）与 model 继承链校验；写 `agents.d/<id>.yml` 并发布 `agents_root/<id>/`，
  失败回滚；发布原语单点；`AgentAdmin#update` 写回真相文件；账本 `agent.imported`。
- 交付物：导入服务、CLI 与 HTTP 入口、原子批次、发布原语单点、写回真相文件、撞名检查、账本、spec。
- 依赖：M11.2-WP2；#916（M10.5-WP1）、#918（M10.5-WP3）。
- 验收：契约 §6 的 E1、E2、E4、E7、E11、E12、E13、E15；对照组（`agents.create` 主配置路径与
  M10.5 模板实例化）不回归。

### M11.2-WP4 模板格式折回 AMF（1–1.5 pd，#939）

- 目标：模板库条目改用 AMF 语法，与导入共用同一解析器（M10.5 契约 Q8）。
- 范围：`template.yml` 改用 AMF 语法（版本键、id、治理字段、可选实例化缺省），由容错档解析；
  缺版本键按 v1；解析失败的条目不被 `templates.list` 列出并记 warn；回执形状与治理语义不变；
  示例模板改写；契约 §4.2 修订记录。
- 交付物：模板条目 AMF 化、共用解析器接线、示例模板、契约修订记录、spec。
- 依赖：M11.2-WP1；#917（M10.5-WP2）、#919（M10.5-WP4）。
- 验收：契约 §6 的 E14；M10.5 的 E1–E8 不回归。

### M11.2-WP5 契约与文档回写：spec 03 / 09 / 11、示例与迁移指引（1–1.5 pd，#940）

- 目标：契约条款落进 spec 与示例；从手写主配置迁到 `agents.d/` 有指引。
- 范围：`spec/03` §3.4 配置树与覆盖优先级；`spec/11` §11.3 重应用矩阵与删除条目语义；
  `spec/09` §9.2 `agents.import` 与 `agents.list.origin`；`examples/amf/` 形态 A / B 示例；
  迁移指引；契约实现偏差回写；CHANGELOG。
- 交付物：三份 spec 回写、示例两则、迁移指引、CHANGELOG。
- 依赖：M11.2-WP3、M11.2-WP4。
- 验收：`check_docs` FAIL=0；verify docs 与 anchors 通过；示例可被 `sebas agents import --dry-run` 解析。

### M11.2-WP6 独立验收：E1–E15 验收口径与 v0.9.0 门禁增补（1.5–2.5 pd，#941）

- 目标：对 M11.2 全链做独立验收，证据并入 `m11-gate.md`。
- 范围：隔离实例复跑 E1–E15（IPC 与 HTTP 同形、CLI 走查、三平台 `agents.d/` watch）；对照组回归；
  标准四条与三平台 CI；`check_docs` FAIL=0；回写 `spec/14-roadmap.md` 与 `docs/design/plan/`；
  未验证项清单。
- 交付物：验收记录、`m11-gate.md` 的 M11.2 段、未验证项清单、发布检查清单。
- 依赖：M11.2-WP5。
- 验收：契约 §6 每条有证据或明确标注「未验证」；「批次部分落盘」「`api_key` 进配置或账本」
  「同名并存静默覆盖」「`agents.update` 后 `agents.d` 条目失效」任一复现判 No-Go。

## 4. DAG 与开工三闸

```text
#936（WP1）→ #937（WP2）→ #938（WP3）；#936（WP1）→ #939（WP4）
{#938, #939} → #940（WP5）→ #941（WP6，v0.9.0 发版）
跨期边：#916（M10.5-WP1）、#918（M10.5-WP3）→ #938（WP3）；#917（M10.5-WP2）、#919（M10.5-WP4）→ #939（WP4）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 六包均挂期子卡 #935，#935 挂 Proposal #161；父卡只聚合，不能替代依赖边。
- 四条跨期边指向 M10.5 的工作包，方向后指向前，不构成回依赖；M10.5 未清零前 WP3 / WP4 不可认领。
- WP1–WP3 同改 `src/platform/config/`，WP2 与 WP3 同改 `src/admin/` 与 `src/platform/cli/`，scope 重叠，
  按依赖串行认领。
- M11 排在 M10 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 六包验收逐项进入 `m11-gate.md` 的 M11.2 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「批次部分落盘」「`api_key` 进配置或账本」「同名并存静默覆盖」「`agents.update` 后 `agents.d`
  条目失效」复现判 No-Go。
- v0.9.0 使用 manual minor；M11 清零（含 M11.2 六包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **写命令双落点**：`agents.create` 写主配置、导入写 `agents.d/`。靠节点级覆盖与统一撞名检查避免静默
  遮蔽；`agents.update` 必须写回真相文件（E12），否则一次更新就会让 `agents.d` 条目失效。
- **热更新面扩大**：`agents.d/` 的增删改会改变 `Config.agents`；删除条目后运行中的实例不强制卸载，
  与从主配置删除同语义，文档须明示；三平台 file_watcher 后端的事件粒度未实测。
- **M10.5 未交付**：WP3 / WP4 以跨期 `blocked_by` 表达依赖；M10.5 调整拆包时 M11.2 的边随之更新。
- **模板格式折回修订已定稿契约**：agent-template-semantics.md §4.2 随 WP4 追加修订记录，不改治理语义。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
