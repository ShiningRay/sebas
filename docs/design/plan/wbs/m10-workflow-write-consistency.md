# development-plan M10.4 · workflow 写命令闭环：校验同源、写后对账与文件可管（3.5–5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.2 渠道接入](m10-channel-onboarding.md)
> ｜ [M10.3 钉钉渠道](m10-dingtalk.md) ｜ [M9.2 编排写命令](m9-orchestration-write.md) ｜ [M10.6 /fork 斜杠指令](m10-console-fork-command.md)
> 契约：[workflow-write-consistency.md](../../proposals/workflow-write-consistency.md)；
> Proposal [#899](https://github.com/ShiningRay/sebas/issues/899) 已 accepted-design 并排入 M10。
> 期子卡 [#903](https://github.com/ShiningRay/sebas/issues/903)。

## 1. 范围与裁决

M10.4 修 M9.2（#693）落地后的八处边界缺口（契约 §1.2 的 F1–F8）：`workflows.create / update / delete / enable`
的回执与装载事实不一致。四项契约——写前校验与装载同源、写前查重与写后对账、删除与定位前置、
`workflows.list` 四段语义。Maintainer 2026-12-19 指令「通过 #899，排 M10」；Q1–Q6 取提案所列建议项。

- 校验前移（Q1=A）：抽 `WorkflowDirectory.classify` 单文件判定纯函数，`scan` 与写前校验共用，判定顺序不变。
- 对账失败的文件处置（Q2=A）：create 删除新文件；update / enable 保留文件，回执带原因。
- `delete` 前置（Q3=A）：文件存在即可删；非终态 run 检查保留。
- `workflows.list`（Q4=A）：`directory.loaded` 收敛为引擎注册，新增 `pending[]` 与 `retained[]`。
- 对账入口（Q5=A）：不在本子期加 `workflows.reload`，不做目录监听。
- 文档归宿（Q6=A）：修订折回 `orchestration-write-commands.md`，新文档转 `implemented` 并指向它。

非目标：改 DSL 工具白名单、幂等键规则与无人值守审批口径；`runs.*`、cron 对账、Web / TUI 界面；
按文件名定位的命令。

边界：

- Q1–Q6 按提案建议项落地，未经 Maintainer 逐项指定；如需改动在裁决评论下追加说明，
  Scribe 据此修订本文件与工作包。
- WP6 独立验收按 M10 各子期惯例新增；提案 §9 原列 WP1–WP5。
- 现有 M10-WP1–WP7、M10.2 九包与 M10.3 六包名称、卡不动，M10 标题不改。M10.4 的 Automation order 为
  `[10, 4, n]`，排在无人值守恢复七包 `[10, 0, n]`、M10.2 九包 `[10, 2, n]` 与 M10.3 六包 `[10, 3, n]` 之后。
- v0.8.0 仍以 M10 清零为准发版，M10.4 六包因此都是发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #708–#711（M9.2 四包） | 已交付 | 写命令与热重载基座，本子期在其上修边界，不建跨期 blocked_by |
| M9 主线（已随 v0.6.0 收尾） | M10 成为 active 主线前 | 排期顺序，不新增跨期代码依赖 |
| 外部依赖 | 无 | 验收用本地隔离实例与脚本化请求；`sebas-web` 独立仓的消费在 WP4 落地前核对 |

## 3. 工作包

### M10.4-WP1 单文件判定单一真源：抽 classify，scan 与写前校验共用（0.5–1 pd，#904）

- 目标：装载分类与写前校验共用同一份单文件判定，`scan` 独有的冒号禁令在写盘前即拒（F1、F2、F3）。
- 范围：从 `WorkflowDirectory.scan` 抽出 `classify(raw, file, agent_ids) : Entry`，判定顺序不变
  （parse → `Disabled` → 冒号 → `Validator` → `Loaded`）；`scan` 改为读盘后调用并做跨文件 `seen` 判定；
  `WorkflowWriter` 的 `parse_source` 改调 `classify`，`Disabled` 另跑 `Validator`；非字符串 source 的文案订正。
- 交付物：`classify` 纯函数、`scan` 与 `parse_source` 改接、错误文案与 spec。
- 依赖：无前置。
- 验收：契约 §8 的 F1、F2、F3、F7 四条；对照组不回归；`scan` 输出重构前后逐条相同。

### M10.4-WP2 写前查重与写后对账：Report.entries、对账规则与失败处置（0.5–1 pd，#905）

- 目标：写命令的回执以对账落点为准，F5 不再出现「谁生效取决于文件名排序」。
- 范围：create 写前现扫查重（同 id 条目即 `conflict` 409）；`Report` 增 `entries`；
  写后按「条目状态、注册状态、revision」三项对账；create 失败删新文件，update / enable 保留；
  ledger 新增 `workflow.not_loaded`。
- 交付物：写前查重、`Report.entries`、对账规则与失败处置、ledger 事件与 spec。
- 依赖：M10.4-WP1。
- 验收：契约 §8 的 F5 两种排序、对账各行与文件处置；对照组不回归。

### M10.4-WP3 删除前置与按 id 定位：文件存在即可删，file_for 找实际文件（0.5 pd，#906）

- 目标：任何 workflow 文件都能被命令删除与定位（F4、F8）。
- 范围：`delete` 前置改为「文件存在」；在途 run 检查保留；`file_for(id)` 现扫目录按 id 定位实际文件，
  `update` / `delete` / `enable` 均走它；ledger `workflow.deleted` 增 `was_loaded`。
- 交付物：删除前置修订、`file_for`、ledger 载荷与 spec。
- 依赖：无前置。
- 验收：契约 §8 的 F4、F8；删除有在途 run 的工作流回 409 并带 `run_ids`。

### M10.4-WP4 workflows.list 四段语义：loaded / pending / retained / skipped（0.5 pd，#907）

- 目标：`directory` 段如实区分已注册、未对账、文件失效但旧注册仍在跑（F6 与 F2 的可见性）。
- 范围：`loaded` 收敛为引擎注册；新增 `pending[]` 与 `retained[]`；`skipped[]` 与 `workflows[]` 形状不变；
  落地前核对 `sebas-web` 的消费。
- 交付物：`directory` 四段语义与 spec。
- 依赖：无前置。
- 验收：契约 §8 的 F6 与「F2 的可见性」；HTTP 与 IPC 同形。

### M10.4-WP5 契约回写：修订折回母提案、spec §9.2 与 CHANGELOG（0.5 pd，#908）

- 目标：文档与 main 上的行为一致。
- 范围：契约 §5 变更清单——`orchestration-write-commands.md` 的匿名口径订正与 §3.2–§3.7 修订；
  `workflow-write-consistency.md` 转 `implemented`；spec §9.2；CHANGELOG。
- 交付物：母提案修订记录、spec 行与 CHANGELOG 条目。
- 依赖：M10.4-WP1、WP2、WP3、WP4。
- 验收：`check_docs` FAIL=0；verify docs 与 anchors 通过；文档与实现逐条对应。

### M10.4-WP6 独立验收：F1–F8 验收口径、IPC 双传输与 v0.8.0 门禁增补（1–1.5 pd，#909）

- 目标：对 M10.4 全链做独立验收，把证据并入 `m10-gate.md`。
- 范围：隔离实例上按契约 §8 复跑 F1–F8 与 §6 失败矩阵（HTTP），补跑 IPC 同形断言；
  竞态与兜底路径各一次；对照组回归；标准四条与三平台 CI；回写 `spec/14-roadmap.md` 与 `docs/design/plan/`。
- 交付物：验收记录、`m10-gate.md` M10.4 段、未验证项清单、文档回写、发布检查清单。
- 依赖：M10.4-WP5。
- 验收：契约 §8 每条有证据或明确标注「未验证」；任一「回执 2xx 但目标未处于声称状态」复现判 No-Go。

## 4. DAG 与开工三闸

```text
#904（WP1）→ #905（WP2）；#906（WP3）与 #907（WP4）无前置
{#904, #905, #906, #907} → #908（WP5）→ #909（WP6，v0.8.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 六包均挂期子卡 #903，#903 挂 Proposal #899；父卡只聚合，不能替代依赖边。
- WP1–WP4 同改 `src/admin/service/` 与 `spec/admin/`，scope 重叠，按 order 串行认领；
  不以「无前置」为由并行改动同一批文件。
- M10 排在 M9 后；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 六包验收逐项进入 `m10-gate.md` 的 M10.4 段，契约 §8 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「回执 2xx 但目标未处于声称状态」复现、对照组回归、`scan` 输出发生变化，均判 No-Go。
- v0.8.0 使用 manual minor；M10 清零（含 M10.4 六包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- `classify` 抽取必须逐条保持判定顺序，尤其是 `Disabled` 先于冒号与 `Validator` 短路：
  reloader 靠二者的区分决定「注销」还是「保留旧注册」。
- `directory` 段形状变化影响消费方；本仓 `src/` 内无其他消费点，`sebas-web` 未核对。
- 对账失败时的文件处置是公开行为变化，只影响原本就不可用或会顶掉别的定义的写入；
  验收须覆盖两种文件名排序。
- 与 M10.2 / M10.3 的收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；
  在途 M8 卡占用这些 scope 时 `claim` 报重叠，属并行限制而非元数据错误。
