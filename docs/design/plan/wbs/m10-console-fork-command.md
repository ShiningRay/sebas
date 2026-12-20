# development-plan M10.6 · 控制台 /fork 斜杠指令：对话层命令直发 fork（4–6 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.2 渠道接入](m10-channel-onboarding.md)
> ｜ [M10.3 钉钉渠道](m10-dingtalk.md) ｜ [M10.4 workflow 写命令](m10-workflow-write-consistency.md)
> ｜ [M10.5 Agent 模板语义](m10-agent-template-semantics.md)
> 契约：[console-fork-command.md](../../proposals/console-fork-command.md)；
> Proposal [#946](https://github.com/ShiningRay/sebas/issues/946) 已 accepted-design 并排入 M10。
> 期子卡 986。

## 1. 范围与裁决

M10.6 在对话层命令注册表上新增一条 `/fork`：会话里直接发起一次 fork 编排，join 结论回写当前会话。
此前 fork 只有对话协议块、Web 表单与 curl / IPC 三条发起路径，管理命令的缺省父会话还是 `fork-cli`。
Maintainer 2026-12-20 在研判评论勾选 Q1–Q6 并指令「通过 #946 排 M10」。

- 渠道范围（Q1=A）：全渠道可发，准入由 `gateway.commands.elevated_allow_from` 白名单管控（契约 §2.1、§2.4）。
- 父会话（Q2=B）：固定为命令所在会话，不提供 `--parent` 覆盖（契约 §2.3）。
- 审批（Q3=C）：直发豁免审批——与提案正文「授权与审批不降级」不同，授权不降级、审批豁免；
  对话协议块路径仍走 L3（契约 §2.4）。
- 在途 turn（Q4=A）：父会话有在途 turn 时拒绝发起，不排队（契约 §2.5）。
- 无参（Q5=A）：回 usage 提示（契约 §2.2）。
- 阻塞模型（Q6=A）：spawn 独立 fiber，立刻回受理回执，`fork_id` 生成前移（契约 §2.6）。

因代码事实修正三处表述（勾选项的结论不变，契约 §7）：管理命令路径全程不调 `approvals.request`，
「L3 审批照走」不成立；`fork_id` 原在 `Executor#run` 内生成，须前移到受理时；命令处理跑在总线唯一的消费
fiber 上，同步执行会停住全部渠道入站，执行须离开该 fiber。

同时修订已接受设计一条：chat-slash-commands.md 把 `/fork` 列在非目标与「明确不做」，按本次「通过」指令
修订为「`/fork` 由 #946 承载，`/join` 仍不做」，修订记录已写回该文档（契约 §2.7）。

非目标：`/join` 斜杠；`--parent` 与管理命令专有的 `--window` / `--tools` / `--files`；改 A1–A6 判定文法与
权限模型；改 fork / join 语义矩阵、JoinWriter 与生命周期归档；跨 agent 直发；受理后的父会话阻塞；
sebas-web `ForksPage` 表单页。

边界：

- 判定顺序、受理三步与回执文案、`parent_task_id` 记 `slash-fork`、受理后失败补发回执，均由 Scribe 按研判
  展开（契约 §7），属落地细化而非新增裁决。如需改动在裁决评论下追加说明，Scribe 据此修订本文件与工作包。
- 管线只改一处：`Executor#run` 接受预生成的 `fork_id`，未传时仍自生成，既有调用方不变。
- 现有 M10-WP1–WP7、M10.2 九包、M10.3 六包、M10.4 六包与 M10.5 五包名称、卡不动，M10 标题不改。
  M10.6 的 Automation order 取 `[10, 6, n]`，排在 `[10, 0, n]` 与 `[10, 2, n]` 至 `[10, 5, n]` 之后；
  不改变当前 active 主线。
- M10.6 四包因此都是 v0.8.0 发版前置。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| 对话层命令框架（#622，M8.6） | 已交付 | 注册表、A2 / A3 与提升命令白名单，作基座不建边 |
| fork 执行管线、JoinWriter 与分身生命周期（M4.x / M6.7） | 已交付 | 执行路径与 join 回写原样复用，不建边 |
| 外部依赖 | 无 | 验收用隔离实例、临时目录、脚本化写入与确定性 provider 桩 |

本子期无跨子期边。

## 3. 工作包

### M10.6-WP1 受理骨架：`/fork` 注册、参数闭集解析与 fork_id 生成前移（1–1.5 pd，987）

- 目标：`/fork` 能被注册表判定并解析出合法参数；`fork_id` 可在受理时生成并注入执行器。
- 范围：`CommandRegistry::SPECS` 增 `fork`（usage、elevated、SingleLine、read_only=false、channels 空）；
  参数解析——`task` 必填，`--count` / `--mode` / `--deadline` / `--role` 闭集与缺省值同管理命令，未知 flag
  （含 `--parent`）与非法值回执并列出合法闭集，无参回 usage；`Executor#run` 增可选的 `fork_id` 参数，
  取号函数单点，未传时自生成；分派表增 `fork` 一行并接 handler（本包只回 usage / 未知参数回执）。
- 交付物：注册项、解析器、取号单点与注入、spec。
- 依赖：无本期前置。
- 验收：契约 §4 的 E5（参数侧）、E7、E8、E10（`fork_id` 未注入时自生成）。

### M10.6-WP2 准入、会话态闸与异步派发：白名单、在途 turn / fork_child / 归档拒绝、spawn 与回执（1–2 pd，988）

- 目标：白名单内的身份能在会话里直发 fork，结论回写当前会话；不阻塞总线；失败对用户可见。
- 范围：判定顺序固定为归档 → 授权 → 参数 → 会话态 → 受理；授权走
  `CommandRegistry.elevated_allowed?`（空 = 全拒，未授权回执并记审计）；`fork_child` 会话与在途 turn
  （`@steer_registry.lease`）拒绝、不排队；父会话固定为命令所在会话；受理三步——生成 `fork_id`、回受理回执
  并收口 intent、`spawn` 独立 fiber 调 `Executor#run`（`parent_task_id` 记 `slash-fork`，agent 与技能文本取
  `main` 的配置）；不调用 `approvals.request`；fiber 内派发阶段异常时 `Log.error` 并向同一会话补发失败回执。
- 交付物：handler 全链、异步执行、受理与失败回执、豁免审批的 spec 锁定。
- 依赖：M10.6-WP1。
- 验收：契约 §4 的 E1–E4、E6、E9、E10（对照组）。

### M10.6-WP3 契约与文档回写：spec 08 / 09 / 13、CHANGELOG（0.5–1 pd，989）

- 目标：`/fork` 落进 spec；实现偏差回写契约；两份契约的引用与现状一致。
- 范围：`spec/08-multi-agent.md` fork 发起路径补 `/fork` 一条；`spec/09-admin-protocol.md` 命令清单补
  `/fork`（对话层命令）；`spec/13-module-layout.md` 落位；`chat-slash-commands.md` 修订记录与实现一致；
  契约实现偏差回写；`docs/design/README.md` 状态；CHANGELOG 条目（含「`/fork` 直发不经 L3 审批，准入只靠
  白名单」的提示）。
- 交付物：spec 回写、CHANGELOG。
- 依赖：M10.6-WP2。
- 验收：契约 §3 清单各项落地；`check_docs` FAIL=0；verify docs 与 anchors 通过。

### M10.6-WP4 独立验收：E1–E10 验收口径、对照组与 v0.8.0 门禁增补（1–1.5 pd，990）

- 目标：对 M10.6 全链做独立验收，证据并入 `m10-gate.md`。
- 范围：隔离实例按契约 §4 复跑 E1–E10；故障注入（白名单为空、在途 turn、派发阶段异常、成员 provider 挂起
  期间的其他渠道入站）；对照组回归（对话协议块路径的 L3 审批、Web 表单与 IPC / HTTP 管理命令 `fork`、
  既有八命令全量 spec）；标准四条与三平台 CI；`check_docs` FAIL=0；回写 `spec/14-roadmap.md` 与
  `docs/design/plan/`；未验证项清单。
- 交付物：验收记录、`m10-gate.md` 的 M10.6 段、未验证项清单、发布检查清单。
- 依赖：M10.6-WP3。
- 验收：契约 §4 每条有证据或明确标注「未验证」；任一「白名单外身份派发了 fork」「`/fork` 产生 pending
  审批」「受理同步等待 fork 终态」「join.report 落到当前会话以外」复现判 No-Go。

## 4. DAG 与开工三闸

```text
#987（WP1）→ #988（WP2）→ #989（WP3）→ #990（WP4，v0.8.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`，正文依赖节只作人读核对，Automation 不写 depends_on。
- 四包均挂期子卡 986，期子卡挂 Proposal #946；父卡只聚合，不能替代依赖边。
- 本子期无跨子期边，不指向前期或其他期。
- WP1 与 WP2 同改 `src/platform/cli/`，WP1 另改 `src/orchestration/fork/`，按依赖串行认领；M10.2-WP2（#876）已合入，
  不再构成 scope 重叠。WP4 的整目录 `spec/` 与在途 #832（M10-WP4）重叠，`claim` 在其清零前报并行限制。
- 只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。

## 5. 期级门禁与发版

- 四包验收逐项进入 `m10-gate.md` 的 M10.6 段，契约 §4 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors。
- 任一「白名单外身份派发了 fork」「`/fork` 产生 pending 审批」「受理同步等待 fork 终态」「join.report 落到
  当前会话以外」复现判 No-Go。
- 各渠道的回执可达性只按实测记录说话；未实测项进入 §15 风险与 release notes。
- v0.8.0 使用 manual minor；M10 清零（含 M10.6 四包）后发布并完成三平台资产、sha256 与裸容器冒烟。

## 6. 风险

- **越权面**：准入只靠 `elevated_allow_from`，白名单配置过宽即等于对白名单身份开放不经审批的直发；
  分身工具回路仍是 unattended deny。
- **回执与终态分离**：用户先看到 `fork accepted`，结论要等 join.report 回写并在下一轮进入上下文；
  受理后的派发失败只有一条失败回执。
- **行为变化**：`/help` 多一条命令；此前发 `/fork` 得到 A3 未知命令回执，现在会被判定为命令。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
