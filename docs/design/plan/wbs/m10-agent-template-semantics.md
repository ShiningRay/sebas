# development-plan M10.5 · Agent 模板与角色卡同层语义：模板库、实例化契约与治理（4–6 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.2 渠道接入](m10-channel-onboarding.md)
> ｜ [M10.3 钉钉渠道](m10-dingtalk.md) ｜ [M10.4 workflow 写命令](m10-workflow-write-consistency.md) ｜ [M10.6 /fork 斜杠指令](m10-console-fork-command.md)
> 契约：[agent-template-semantics.md](../../proposals/agent-template-semantics.md)；
> Proposal [#162](https://github.com/ShiningRay/sebas/issues/162) 已 accepted-design 并排入 M10。
> 期子卡 [#915](https://github.com/ShiningRay/sebas/issues/915)。

## 1. 范围与裁决

M10.5 把「Agent 模板」落成同层概念并补齐治理（#162 两轮研判收敛的三项待裁决）：模板 = 角色卡
（同层，「未实例化的 Agent 原型」）；模板库独立根与发现（`templates.list` 只列模板库）；
实例化统一走 `agents.create`（覆盖集扩展、快照语义、同名拒绝、账本审计）；SKILL.md `role:` 标签
改称「fork 角色技能」。Maintainer 2026-12-19 指令「按模型 B：模板 = 角色卡（同层）设计，排 M10」。

- 模板与角色卡关系（Q1=B，Maintainer 指定）：同层不分两层；「角色卡」归原型，SKILL.md `role:`
  标签改称「fork 角色技能」，机制不变。
- 模板库（Q2 / Q3=A）：独立根 `<data_dir>/templates/`（与 `agents/`、`skills/` 同构）；
  `template.yml` 三字段（template_version / description / deprecated）缺省容错；
  `templates.list` 只列模板库；克隆基底双源（模板库优先、agents_root 回退）。
- 实例化（Q4–Q6、Q9=A）：统一 `agents.create`；覆盖集首版八项，`api_key` 拒收（fail-closed）；
  同名默认拒绝、`--force` 不做；快照语义；审计以账本为准（载荷增 version 与 sha256）；
  `template` 空 = 从零建档。
- 边界（Q7 / Q8=A）：fork role 保持现状；AMF（#161）就绪后折回模板格式，不阻塞本期。

非目标：`agents.delete`、`--force` 覆盖、模板继承（extends）、远程模板库、persona 片段级继承、
AgentConfig 模板节点或数据库表。

边界：

- Q1 为 Maintainer 指定；Q2–Q9 按提案建议项落地，未经 Maintainer 逐项指定；如需改动在裁决评论下
  追加说明，Scribe 据此修订本文件与工作包。
- WP5 独立验收按 M10 各子期惯例新增；契约 §7 原列 WP1–WP4。
- 现有 M10-WP1–WP7、M10.2 九包、M10.3 六包与 M10.4 六包名称、卡不动，M10 标题不改。M10.5 的
  Automation order 为 `[10, 5, n]`，排在 `[10, 0, n]`、`[10, 2, n]`、`[10, 3, n]` 与 `[10, 4, n]` 之后。
- v0.8.0 仍以 M10 清零为准发版，M10.5 五包因此都是发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #429（M7.3 AgentAdmin 写路径） | 已交付 | `agents.create` 基座；不建跨期 blocked_by |
| #147 / #148（category/tags 与 agents.list） | 已交付 | 元数据面已有；本子期只扩 create 覆盖集 |
| #181（M4.4-WP2 模板克隆） | 已交付 | `clone_from_template` 与快照语义基座 |
| 外部依赖 | 无 | 验收用本地隔离实例；`sebas-web` 独立仓对 `templates.list` 回执的消费在 WP2 落地前核对 |

WP1 的实现草稿已在本机工作树（2026-12-19 未提交，`AgentInstance.default_soul` 抽取、
`create` 空 template 分支、`agents.create` template 可空接线与两条 spec），与契约条款同源；
开工时以草稿为基线重审后收口，不推倒重写。

## 3. 工作包

### M10.5-WP1 免模板建档收口：template 空档从零建档与 model 继承链（0.5–1 pd，#916）

- 目标：空 template 从零建档成为契约条款；model 继承链收口为单一解析函数。
- 范围：`AgentAdmin.create` 空 template 分支（`stage_fresh`，失败回滚 staging / 发布目录 / 配置条目）；
  model 继承链（显式 → 模板 → main）；回执与账本在两条建档路径同形；IPC / HTTP 同形断言；
  错误路径走既有结构化错误契约。
- 交付物：`stage_fresh`、model 继承解析、回执与账本同形、spec。
- 依赖：无前置。
- 验收：契约 §6 的 E3、E6（重名拒绝面）；失败回滚三处复原；对照组（克隆路径）不回归。

### M10.5-WP2 模板库根与治理字段：templates 根发现、template.yml 与 templates.list 区分模板（1–1.5 pd，#917）

- 目标：模板与实例可区分；`templates.list` 只列模板库并带治理字段（研判实测 4 修复）。
- 范围：`<data_dir>/templates/` 根发现与装配；`template.yml` 解析（三字段缺省容错）；
  `templates.list` 新语义（IPC / HTTP 同形）；克隆基底双源解析单点（模板库优先、agents_root 回退，
  `clone_from_template` / `AgentAdmin` / `templates.clone` 共用）；克隆产物剥离 `template.yml`；
  TUI 向导模板列表切换并保留「从现有 agent 创建」；`sebas-web` 消费核对。
- 交付物：模板库发现单点、`template.yml` 解析、`templates.list` 新语义、双源解析、TUI 切换、spec。
- 依赖：M10.5-WP1。
- 验收：契约 §6 的 E1、E2、E4；对照组不回归。

### M10.5-WP3 实例化参数覆盖集扩展：memory/tools/category/provider 与账本审计载荷（1–1.5 pd，#918）

- 目标：覆盖集扩到契约 §4.3 首版八项，审计载荷可追溯模板版本。
- 范围：create 新增 `provider` / `memory.window` / `tools.allow`（收窄）/ `category`；
  `api_key` 出现即拒绝；校验复用 `Config::Loader` 同一判据；账本与回执载荷增
  `template_version`、`template_sha256`（library 基底）或 `directory` + 目录 sha256（回退基底）。
- 交付物：覆盖集扩展、闭集校验、审计载荷、spec。
- 依赖：M10.5-WP2。
- 验收：契约 §6 的 E7；审计载荷两形态；对照组（`agents.update` 字段面、reload 回滚）不回归。

### M10.5-WP4 术语与文档统一：fork 角色技能改名、spec §8.5 与示例模板（0.5 pd，#919）

- 目标：模型 B 的术语与文档落位，示例可直接照抄。
- 范围：`skill-sedimentation.md` §4.3 等处「角色卡」改「fork 角色技能」；spec/08 新增 §8.5
  「模板库与实例化」契约摘要；`examples/templates/` 两则示例模板（SOUL.md + `template.yml`）；
  存量迁移指引；`docs/design/README.md` 与 proposals 索引。
- 交付物：术语修订、spec §8.5、示例模板两则、迁移指引、索引条目。
- 依赖：M10.5-WP2。
- 验收：`check_docs` FAIL=0；verify docs 与 anchors 通过；示例模板可被 `templates.list` 列出并
  经 `agents.create` 克隆成功（与 WP2 / WP3 交付联动）。

### M10.5-WP5 独立验收：E1–E8 验收口径、多传输走查与 v0.8.0 门禁增补（1–1.5 pd，#920）

- 目标：对 M10.5 全链做独立验收，证据并入 `m10-gate.md`。
- 范围：隔离实例按契约 §6 复跑 E1–E8（HTTP），补跑 IPC 同形断言与 TUI 向导走查；快照语义回归
  （E5）；deprecated 双态（E8）；对照组回归；标准四条与三平台 CI；`check_docs` FAIL=0；
  回写 `spec/14-roadmap.md` 与 `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m10-gate.md` M10.5 段、未验证项清单、发布检查清单。
- 依赖：M10.5-WP3、M10.5-WP4。
- 验收：契约 §6 每条有证据或明确标注「未验证」；「templates.list 列出实例」「克隆产物混入治理字段」
  「api_key 进配置」任一复现判 No-Go。

## 4. DAG 与开工三闸

```text
#916（WP1）→ #917（WP2）→ #918（WP3）；#917（WP2）→ #919（WP4）
{#918, #919} → #920（WP5，v0.8.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 五包均挂期子卡 #915，#915 挂 Proposal #162；父卡只聚合，不能替代依赖边。
- WP1–WP3 同改 `src/agents/`、`src/admin/` 与 `spec/`，scope 重叠，按 order 串行认领；
  不以「无前置」为由并行改动同一批文件。
- M10 排在 M9 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 五包验收逐项进入 `m10-gate.md` 的 M10.5 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「templates.list 列出实例」「克隆产物混入治理字段」「api_key 进配置」复现判 No-Go。
- v0.8.0 使用 manual minor；M10 清零（含 M10.5 五包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- `templates.list` 回执形状变化影响消费方：本仓消费点为 IPC / HTTP 路由与 TUI 向导，
  `sebas-web` 独立仓未核对；WP2 落地前核对，必要时保留兼容字段过渡。
- 覆盖集扩展是公开行为变化：新增参数此前被闭集校验拒绝（#901 口径），无静默兼容问题；
  `api_key` 继续拒绝。
- 双源解析的同 id 两处并存：取模板库（回执标 library），行为可预期，不设合并提示。
- 与 M10.2 / M10.3 / M10.4 的收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，
  按 order 串行；在途卡占用这些 scope 时 `claim` 报重叠，属并行限制而非元数据错误。
