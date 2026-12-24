# 工作包打包（B 模式）：多张小卡合成一张大工作包卡

> 性质：排期阶段的工作包粒度约定（Scribe 执行）；不改调度 / 租约 / 合并队列代码。
> 不变量：一张卡 = 一个 issue = 一个 lease = 一个 branch/worktree = 一个 PR = 一个 scope；
> PR 正文只写一个 `Fixes #<N>`。

## 1. 目标

把强耦合、同 scope、同验收面的小工作包在排期阶段合成一张大工作包卡（任务包卡）：
Worker 从头连续做到尾、只提一个 PR；Verifier 按整卡验收一次核验；合并队列一次收口。
减少卡数、PR/CI/合并轮次与协调开销，不改变一卡一 PR 与独立验收。

## 2. 什么时候打包

同时满足才合并：

- **强耦合/顺序依赖**：子项之间必须按顺序实现，拆开反而互相阻塞（如 A→B→C 同一能力）。
- **同 scope 面**：改动路径可归入同一组目录/文件，scope 并集不会无故挡住并行卡。
- **同验收面**：一组验收标准可由一次独立核验覆盖，不需要不同 Verifier 或不同证据链。
- **总估时可控**：单包建议 1–3 pd；超过则拆，或由 Maintainer 裁决。
- **同一 milestone / Proposal 与同一 `order` 计划位**；外部前置一致或均可满足。

## 3. 什么时候不打包

- 跨目录/跨模块且 scope 并集会占用整片并行预算。
- 验收标准互相独立，或风险等级差异大（高风险与低风险混在一张 PR）。
- 可独立交付、独立回滚/独立发版价值高。
- 某项外部依赖未就绪（不要把 blocked 子项拖进就绪包）。
- 预计超过 3 pd、PR 过大或 CI/review 时间显著变长。
- 属于不同 milestone/Proposal，或需要不同 `order` 优先级。

## 4. 卡面写法

- 仍是一张 `work_package` issue（无 kind label；`kind:tracking` / `kind:design` 不替代）。
- 标题沿用 `M<期>-WP<n>` 编号；WBS 只保留这一张包卡，不保留被合并的旧卡。
- 正文在「范围」后增加「## 子项清单」，用 GitHub task list 列子项，每项带交付物/验收证据。
- 「验收」逐项对应子项清单；「交付物」列整包最终产物；「依赖」列整包外部前置。
- `Automation.scope` 取子项改动面并集，且满足覆盖性校验（改 `src/` 声明 `spec/`，
  改 `tools/` 声明 `tools/tests/`）；不把无关目录并入。
- `Automation.order` 一个；估时为子项合计；建卡后跑
  `ruby tools/check_card_metadata.rb <N>` 与 `ruby tools/sebas-process claim <N>` 自检。
- 子项**不单独建 work_package issue**；需要展示进度时由 Worker 在 PR/issue 勾选清单或由
  Scribe 回填，不产生额外租约/PR。

示例：

```markdown
## 子项清单

- [ ] 子项 A：……（交付物：……；验收：……）
- [ ] 子项 B：……（交付物：……；验收：……）
- [ ] 子项 C：……（交付物：……；验收：……）

## 验收

- 子项 A：……（证据：……）
- 子项 B：……（证据：……）
- 子项 C：……（证据：……）
```

## 5. Scribe 执行步骤

1. 按 Maintainer 排期指令更新 WBS：把拟合并的小卡合成一张 WP，估时求和、依赖取外部并集、
   `order` 取一个计划位。
2. 只创建/更新这一张包卡（含子项清单与 Automation），不创建被合并的子卡；已有旧卡按 §7 处理。
3. 回读 `check_card_metadata.rb` / `claim <N>` 自检，回链 Proposal / 设计文档 / 期父卡。
4. 回报任务卡链接、未决外部依赖与开工三闸；不直接指令 Implementer 开工。

## 6. 与 Coordinator / Worker / Verifier / 合并队列的衔接

- **Coordinator**：按普通一张卡 `plan` / `claim` / 派发；子项不单独占 capacity。
- **Worker**：在同一 worktree/branch 内按子项清单连续完成全部子项，只开一个 PR（`Fixes #<N>`）；
  PR 正文逐项报告测试/证据与未测项；不拆多个 PR，不自行创建子卡。
- **Verifier**：按子项清单逐项核验整卡，整卡给一份结论；缺项按阻断/应修分级，不要求拆 PR。
- **合并队列**：整包一次 CHANGELOG 条目、一次核验/合并/收口。

## 7. 存量已拆卡

已存在的多张小卡不自动合并；Maintainer 明确指令后由 Scribe 收拢：关闭被并入卡（not planned，
或按 Maintainer 裁决改 `kind:tracking` 子卡），更新 WBS / 依赖 / Proposal 回链，再按新包卡排期。
