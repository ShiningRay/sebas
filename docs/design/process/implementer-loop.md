# 单 Implementer 选卡与工作循环

> 性质：开发流程约定，不是 Sebas 产品内的任务调度器。
> 目标：在 bootstrap 阶段，用 GitHub 作为协作事实源，让一个 Implementer 确定性地选择、续跑和收口工作包。

## 1. 范围与不变量

本流程回答四个问题：现在是否有在途工作、下一张 issue 选谁、何时不能开工、完成后如何重新选择。

首版坚持以下不变量：

1. **同一时刻在途工作卡不超过配置容量（`capacity`，缺省 1；#333 起按 coordinator 分桶），
   每卡一个分支、一个 PR、一个写入 worktree。** 容量只约束本 coordinator 的在途卡
   （本机 runs/ 记录），其他 coordinator 的在途卡不占配额；本 coordinator 超额 → wait
   （排队，不是 invalid）。写操作必须显式 `SEBAS_COORDINATOR_ID`（hostname 隐式分桶废除），
   且在 `.github/agents.yml` coordinators 有 github_login 映射（缺失/错误映射 fail-closed）。
   候选按 assignee 分区：assignee 为空任何人可做，非空且不含本 coordinator 映射的
   github_login 则排除（分区只作候选过滤，不作认领锁）。
   Verifier 和 Reviewer 的只读独立核验不属于另一个 Implementer。
   在途多卡时每张卡各自求值动作（§3.6.1）：等 CI 的那张不拖住另一张，`needs:human` 只停本卡。
2. **GitHub 是当前事实源，本地运行记录只保存执行上下文。**每次选择都重新读取 milestone、issue、依赖和 PR，不使用本地游标猜下一张卡。
3. **父子关系不等于依赖。**sub-issue 只表达分组；`blocked_by`、期门禁和外部依赖分别核验。
4. **缺少元数据不等于没有依赖。**数据不完整、冲突或成环时 fail-closed，交 Maintainer 处理。
5. **模型不决定项目路线。**Coding Agent Harness 只实现选中的工作包；选卡、状态迁移和合并条件由确定性代码执行。
6. **不自动绕到并行轨或后续 milestone。**需要改变排期、依赖或冻结口径时，由 Maintainer 裁决。

## 2. 事实源与启动前元数据

### 2.1 Milestone

沿用 milestone description 的机器可读字段：

```yaml
order: 4
track: main
```

要求：

- milestone 的 `state` 必须为 `open` 或 `closed`；`track` 只允许 `main` 或 `parallel`。主线的 `order` 严格匹配 `\A\d+\z`，并行轨严格匹配 `\A\d+x\z`，解析出的序号均为正整数；不剥掉后缀后混用排序。
- active 主线按 `order` 升序选取 `open_issues>0` 的最前一项。
- 缺字段或非法值均为配置错误，不用 title 或 issue 编号静默兜底。`order` 只在 `track=main` 的 milestone 内要求唯一；`parallel` 不参与 active 主线竞争，其 `order: 4x` 与主线 `order: 4` 合法共存。
- 选择时读取 open 与 closed milestones，寻找 `order` 最小、存在未完成工作的主线 milestone。它仍有 open issue 时按本文选卡；工作卡已清但仍 open 时返回 `handoff_release`；已关闭时继续检查下一主线。所有 open/closed 主线均无剩余工作时才返回 `idle`。
- **「工作卡」口径**：带 `proposal` 标签的、或唯一 kind label 属 `kind:tracking` / `kind:manual` / `kind:design` 的 issue 都不是工作卡；只有它们 remain 时主线即视为工作卡已清。缺 Automation 块的卡**仍算工作卡**——元数据缺口要补，不能靠不计数滑过去。计数与排除共用同一条 `work_card?` 判据（#782）。
- **并行轨回退**：active 主线评估为 `blocked`（无就绪卡）时，按 `order` 数值升序在所有 open 并行轨上再评估一轮，取第一条能选出卡的轨。边界：主线有就绪卡就只用主线；主线清空时的 `handoff_release` 不被并行轨截走；`invalid_plan` 直接上报，不用换轨掩盖配置错误；并行轨也无就绪卡时仍报主线的 `blocked`。

### 2.2 Issue

三个维度全部用 GitHub 原生字段：milestone 表示已排期、`Automation.kind` 表示可认领、
issue status 表示进度（Todo / In progress / In review / Done）。

每张工作包卡带一个可见的 `Automation` 小节，使用 ` ```json automation ` 代码块
（#331 起只剩 order/external；kind 走互斥 label，依赖走原生 blocked_by）：

```json automation
{
  "schema": 1,
  "order": [4, 0, 1],
  "external": []
}
```

字段定义：

| 维度 | 表达 | 含义 |
|---|---|---|
| kind（label） | `kind:design` / `kind:manual` / `kind:tracking`，无 label 即 `work_package` | `work_package` 可执行；`tracking` 父卡；`manual` 人工任务；`design` Scribe 设计细化卡（不进 Implementer 选卡）；**恰一个**，多打判 `invalid_plan` |
| `order` | 数组，例如 M4.0-WP1 为 `[4,0,1]`；只在同一 milestone 内比较 | 计划顺序，字典序；重复判非法 |
| `external` | 仅允许空数组（历史形态） | **字段已退场（#332）**：非空残留判结构非法；外部条件留在 [plan/risks.md](../plan/risks.md) E.1 人读，不建调度边 |
| 依赖（原生） | `blocked_by`（依赖专用端点写入并回读） | **唯一执行依赖事实源**；单卡上限 100 |

`kind=design` 用于仅做设计细化、交付设计定稿候选的工作包（例如把 Proposal 共识整理成
`docs/design/proposals/` 文档）。它由 Scribe 执行，不进 Implementer 选卡，也不触发开工三闸；
文档 PR 合入只代表设计快照入库，设计定稿与实现排期仍是 Maintainer 的独立裁决。

硬依赖唯一事实源是 GitHub 原生 `blocked_by`（#331 单源化）：正文里的链接、数字、标题与自然语言**不改变调度结果**，Automation 也不承载依赖；`depends_on`/`gate:` 残留声明判结构非法。B.1 DAG 图只用于排期展示，不作为独立真值。写边约定见 [scribe.md](scribe.md) 的「依赖写边约定」与 [schedule-metadata-slimming.md](../proposals/schedule-metadata-slimming.md)。

流程标签只剩暂停与元数据两类（`ruby tools/setup_process_labels.rb --apply` 创建）：
`needs:human`（等待人工决策）、`agent:resume`（允许恢复）、`metadata:invalid`（禁止自动开工）。
`agent:in-progress` 已废弃：活动工作卡由 `status=In progress` 标识，在途卡数不超过 `capacity`（缺省 1，见 §1 不变量 1）的约束不变。
普通 assignee 只表示责任人，不能充当 Agent 认领锁。

认领由 `ruby tools/sebas-process claim <issue> --apply` 执行：先写本地记录（`phase=claiming`），
再把 status 写成 `In progress`，回读确认后才转为 `claimed`；回读失败则记 `claim_aborted`
（含 `status_written`），不启动 Harness。提 PR 后 `mark-review` 推进到 `In review`，`unclaim` 写回 `Todo`。
认领/收口/状态迁移的写段受跨机 ref 锁保护（[parallel-implementers-recovery.md §4](../proposals/parallel-implementers-recovery.md)，#306）：
第二个并发实例退出码 2，锁是命令级的，任务期所有权由租约凭据承担。
`claim` **不校验 milestone**（只要求 open、无 `needs:human`/`metadata:invalid`、无其它在途认领与 open PR、
`kind=work_package` 且依赖就绪），所以**独立小修**（type=Task、无 milestone）只能人工点名 claim 开工；
自动选卡不挑它是设计意图，见 [development-workflow.md](development-workflow.md) 四种归宿第 3 条。

### 2.3 前置完成的标准

依赖判定只看 GitHub 原生完成语义（Evidence 已退出阻塞链，[remove-evidence-state-machine.md](../proposals/remove-evidence-state-machine.md)）：

- **issue 前置**：必须是 `CLOSED + state_reason=COMPLETED`；`not planned` 不算完成。
- **代码工作包前置**：完成即满足依赖判定（PR 已合并且 issue 自动关闭时自然达成）；
  装配类工作包的**生产可调用性与端到端可达**仍是过程要求——spec 通过不等于生产可达
  （M3-WP3 教训：构件 spec 验收而生产装配未接线，#187 立此条款；
  [roadmap §14](../spec/14-roadmap.md) 同步承载），由实现者在 PR 描述里如实交代。
- **纯文档工作包前置**：PR 合入即完成判定；要求的评审由 Maintainer 在流程上把关。
- **期门禁前置**：按 M-gate 结论判断，不由子卡关闭数量代替。
- **外部依赖前置**：须有待办 issue 完成或明确的就绪标记；Agent 不猜账号、凭据或接口已经可用。

依赖查询失败或返回不可信时，结果是“未知/未满足”，不是“可开工”。`gate:` / `external:`
残留声明随 Evidence 退场停止判定（阻塞并提示迁移，归 #315/#331–#332 处理）。

### 2.4 三层证据体系

验收证据分三层（契约见 [remove-evidence-state-machine.md](../proposals/remove-evidence-state-machine.md)）：

| 层 | 内容 | 谁负责 |
|---|---|---|
| 硬证据 | CI 必检结论、合并状态、issue `CLOSED + state_reason=COMPLETED`——GitHub 原生事实，无需登记 | 机器强制；选卡、依赖、verify 与合并只认这一层 |
| 软证据 | PR 描述「跑了什么」：验证命令、结果摘要、未实测项 | 实现者自愿书写；写了 review 更容易过，不写不阻塞 |
| 复盘证据 | 教训沉淀（二次修复 / 验证过薄 / 不该合并） | 人写复盘，不进门禁；夜间自动化未实现，不得引用为已上线 |

- 选择器、依赖判定、`verify merge --pre`、合并队列与自动接续**不读取任何 Evidence 块**；
  历史 issue 正文里的 Evidence 块是不可变档案，不改变任何调度行为。
- 软证据不设格式校验：没有固定位置、没有登记人白名单、没有双写一致性要求。
- 独立 Verifier 与人工 review 仍是完整验收的一部分，与三层证据并行不悖。

## 3. 每次运行的完整流程

### 3.0 元数据缺口必须可见

选择器只看 active milestone 内的 issue。一张**有工作包特征但没有 milestone** 的卡（有 Automation 块、或正文依赖节含 `#N`）不会进入候选集，只会表现为笼统的「元数据未补齐」——Maintainer 无从知道要补哪几张。

因此 `blocked` 输出带 `metadata_gaps` 字段：

```json
{"issue": 19, "missing": ["milestone", "automation"]}
```

判定「工作包特征」的两条任一成立即可：存在 Automation 块、正文依赖节含 `#N`。普通 issue（如功能建议）不计入，避免清单被噪音污染。

### 3.1 刷新并对账

先读取远端，再决定动作：

1. 获取 `main` 最新提交和 open/closed milestones。
2. 分页获取主线 milestone 的所有 issues 及其依赖、父子关系和标签，以及跨 milestone 被引用的前置卡；状态必须以远端记录为准。
3. 获取 Agent 管理的 open PR、其 `Fixes #N` 关联、head SHA、checks、merge 状态和未解决 review threads。
4. 读取本地运行记录，核对 issue、分支、worktree、PR 和 base SHA 是否仍匹配。

任何 API 错误都保留为错误，不得转换成空列表。发现多张 `In progress`/`In review`、一个 PR 关联多张工作卡、或本地记录与 GitHub 冲突时停止。

### 3.2 在途工作优先

只续跑本 Implementer 管理的工作，不接管无关开放 PR。

- **已有 PR**：先处理 review、CI、冲突或合并，不开新卡。
- **已认领但无 PR**：检查原分支和 worktree 后续做；重复运行不得创建第二个分支或 PR。
- **CI/review 正常等待**：返回 `wait`，保留活动认领，等待事件或下一次运行。
- **需要人工决策**：先记 `needs:human` 和人工暂停记录；若已有 PR，保持原 PR 和分支归属，等待人工指令，不启动其他工作包。若尚未创建 PR，则保存原 worktree/branch 的暂停记录并释放活动认领，之后可按计划顺序选择其他就绪卡，不并发执行。
- **人工恢复**：仅 Maintainer 在 issue 中写明解决事项并加 `agent:resume` 后，才移除 `needs:human`。已建 PR 的卡恢复原 PR；未建 PR 的卡若暂停记录仍匹配，且当前没有其他活动工作，则恢复原 worktree；否则按普通就绪卡重新认领。`agent:resume` 不表示批准合并或绕过原验收。
- **暂停恢复**：对同时带 `needs:human` 和 `agent:resume` 的卡，先核验 Maintainer 的解决说明与 `source_ref`，再在同一动作中移除两个标签并保留原归属。已建 PR 的卡恢复该 PR；未建 PR 且暂停记录匹配的卡恢复其 worktree；若其他活动工作占用中，则返回 `wait` 而不是换卡。标签状态歧义或说明缺失均返回 `invalid_plan`。
- **PR 已合并**：远端确认 `MERGED`，验证关联 issue 已以 `completed` 关闭，再重新扫描；不能直接按本地记忆递增 WP 编号。

无关 PR 由 Maintainer 或专门流程处理，不得仅因“存在 open PR”永久阻塞工作包选择。

### 3.3 选择在途工作之外的新卡

只有在没有活动工作时才执行：

1. 计算唯一 active 主线 milestone。
2. 取该 milestone 的 open issues，排除 `tracking`、`manual`、`needs:human`、`metadata:invalid` 和已有活动 PR 的卡。
3. 校验所有候选的元数据与依赖声明，检查引用存在、无环、顺序合法。
4. 逐张核验 `blocked_by` 前置完成语义与 `external` 残留声明，过滤未满足项。
5. 对剩余卡按 `order` 字典序升序排列；完全相同的顺序视为计划错误，不用 issue 编号掩盖。
6. 选择第一张，重新读取该 issue 和全部前置，确认状态未变化后认领。

先原子写入 `phase=claiming` 的本地运行记录，再写 `status=In progress` 并回读确认；两者均成功后将阶段改为 `claimed`，才启动 Harness。

中断恢复必须区分两个写入点：有本地记录但无远端标签时，重读卡片满足认领条件后补写标签，否则将记录标为 `claim_aborted`；标签已写但回读结果未知时，按同一 issue/branch 对账，补全记录而不重复认领。两边内容不一致、发现其他活动卡或无法判断时返回 `invalid_plan`，不得启动编码。

### 3.4 完成、解锁与里程碑边界

一张卡的完成事件不是“模型说做完了”，而是：

```text
实现及本地门禁完成
→ PR 创建并可追踪
→ review / CI / 独立验收完成
→ PR 合入 main 并远端复核
→ issue 随 PR 合并自动关闭（completed）
→ 确认父卡已随流程同步更新
→ 删除活动认领（`ruby tools/sebas-process unclaim <issue> --apply`）
→ 重新读取 GitHub，重新选卡
```

`unclaim` 是确定性的收口动作，不是「手动清锁」：它要求 PR 已合并 **且** issue 以 `completed` 关闭，任一不满足即 `refused`（退出码 1）。因此它不可能被用来绕过依赖判定——前置未真正完成时清不掉锁。

后继是否解锁完全由新快照决定。父卡在所有子卡和门禁完成后按流程收口；版本 milestone 在发版产物验收后关闭。Selector 不越过这个边界直接开始下一版本。

### 3.5 拒判遗留的登记位

验收链（Verifier / Reviewer / 人工 review）拒判某条意见时，若该意见指向**超出本卡范围**的实质问题，PR 评论不能作为唯一留痕：

- 必须在目标 issue 的评论中登记（含 marker 结构与影响面），或写入 `docs/design/plan/risks.md` 的 E 项；
- 登记内容至少包含：位置、代价、建议三件（对齐 AGENTS.md 勤勉 ⑧）；
- 「超出范围」不构成免登记理由——拒判只决定本卡不修，不决定问题消失。

### 3.6 verify merge 的两种模式

`verify merge` 有两种口径，混用会得出相反的结论：

| 模式 | 命令 | 结构要求 | 用途 |
|---|---|---|---|
| 合并前自检 | `verify merge <pr> <issue> --pre` | PR 仍 open、issue 仍 open；校验关联 issue、CI 全绿且无未完成检查、review thread 全部解决 | 合并动作前的门禁 |
| 合并后核验 | `verify merge <pr> <issue>` | PR 已合并、issue `completed` | 收口时的完整性核验 |

`--pre` **不能**复用合并后口径：后者要求 `merged?` 与 `completed`，合并前必然 blocker。反之，合并后再跑 `--pre` 会因 issue 已关闭而拒绝执行。

`--pre` 之所以要查 thread，是因为它在合并前就已确定，且无法在合并后补救——带着未解决意见合并，事后再核验只能发现错误，不能撤销（Evidence 已退出合并前置，#326）。第三方审阅（`CodeRabbit`）的进行中状态不参与「未完成检查」判定，见 [implementer.md](implementer.md) §2。

§4.1 的逐租约动作、scope 冲突预算与合并队列见 [merge-queue.md](merge-queue.md)。

### 3.7 卡面契约的时效

工作包卡创建时，契约声明只引**已合入 main** 的文本路径。引用未合并文档时必须显式标注「待合入，开工前以最新合并版为准」。Scribe 对账周期性扫描 OPEN 卡，回填已过时的契约声明（例如「文档未合入 main」在 PR 合并后即失效）。

### 3.8 合并队列自动触发（阶段 4，#222）

阶段 4 在条件齐备时由 coordinator 自动推进合并链（`queue --auto`）：触发条件、
「有条件通过」恒交 Maintainer 的口径、同一轮接续边界、失败回退预算与 `plan` 的
`merge_queue` 观察窗，见 [merge-queue.md §4](merge-queue.md)。开关是
`.github/agents.yml` 的 `auto_merge_enabled`（缺省 false，关停时行为与阶段 3
完全一致；启停操作见 [maintainer.md](maintainer.md)）。

## 4. 输出契约与停止条件

每次选择只返回一个结构化动作：

| action | 含义 | 是否启动 Harness |
|---|---|---|
| `resume_issue` | 续做已认领但尚无 PR 的卡 | 是，沿用原 worktree |
| `resume_pr` | 修复或推进自己的在途 PR | 按需 |
| `claim_issue` | 认领一张新的就绪卡 | 认领成功后启动 |
| `merge_ready` | 在途 PR 为 CLEAN，或仅非必检 CodeRabbit 导致 UNSTABLE，且 thread 清零，进合并队列核对真实必检 | 否（队列推进） |
| `release_ready` | PR 已合并，等 main 必需检查确认后释放租约（#326） | 否 |
| `wait` | 等 CI、review 或其他正常异步事件 | 否 |
| `blocked` | 当前没有就绪卡；列出前置与依赖原因，并在 `metadata_gaps` 列出挂不到 active milestone 的工作包 | 否 |
| `needs_human` | 需要 Maintainer 决策或外部输入 | 否 |
| `invalid_plan` | 元数据、依赖或状态冲突 | 否 |
| `handoff_release` | 工作包已清，进入门禁/发版收口 | 否 |
| `idle` | 所有主线 milestone 均已收口 | 否 |

`next` 只返回单一动作；Coordinator 派发模式使用 `plan`：除 `invalid_plan` 全局停止外，
在途动作（`resume_issue` / `resume_pr` / `merge_ready` / `release_ready` / `needs_human`）
仍作为 `next_action` 返回并保留在 `leases`，剩余容量内可认领的新卡继续列在 `candidates`
（容量已满的 `wait` 无剩余槽位，候选为空）。Implementer worker 不再跑 `next` 自行选卡，
每次只接受 coordinator 明确分配的一张卡（issue + lease_id + branch + worktree + scope）。

Coordinator 可复用同一 Implementer worker 会话连续派卡（一卡一 PR 不变）：worker 完成当前卡
并报告 PR 后等待下一 assignment，Coordinator 在剩余容量内 claim 下一张 scope 不重叠的新卡，
准备独立 worktree/branch 后通过同一 worker 会话发送下一 assignment（如 Orca
`orchestration send --to dispatch:<id>`，不重复 `worker-start`）；只有无可用 worker 或原
worker 失败/退出时才新建。`capacity` 约束在途租约，`worker_capacity` 约束活跃 worker
会话（Coordinator 运行侧，建议先设 2）。

示例：

```json
{
  "action": "claim_issue",
  "milestone": 2,
  "issue": 39,
  "reason": "active 主线内无前置的可执行工作包中计划顺序最小",
  "observed_main": "<commit-sha>"
}
```

`reason` 还应列出被排除卡及原因，便于审计。不要在无候选时只输出“没有任务”。

## 5. 可执行实现

首版用 Ruby 标准库和 `gh` CLI 即可，不必引入 DAG 框架、数据库或消息队列。
Shell 负责简单的 Git/CLI 管道，Ruby 负责状态、JSON 和错误处理。

目录（均已在仓库中，可直接运行）：

```text
tools/sebas-process                    # CLI 入口，默认 dry-run
tools/agents/lib/sebas_agents.rb       # 加载器
tools/agents/lib/sebas_agents/policy/  # 纯函数：milestone、依赖、证据、选卡
tools/agents/lib/sebas_agents/*.rb     # gh 适配器、Verifier、Reviewer、Triager、Release
tools/tests/sebas_process/            # 固定快照的 minitest，按主题分文件
```

核心接口（可直接 `require`）：

```ruby
require_relative "tools/agents/lib/sebas_agents"

# 策略层无副作用；同样快照必须得到同样动作。
action = SebasAgents::Policy::Selection.select_action(snapshot, record: run_record)

# 单卡依赖判定：Ready / Blocked / Invalid
evaluation = SebasAgents::Policy::Dependencies.evaluate(issue, snapshot)
```

命令入口：

```sh
ruby tools/sebas-process next                  # 读取 GitHub，输出单一动作
ruby tools/sebas-process plan                  # 只读多候选视图：就绪候选 + 排除集 + 逐租约动作（#218/#221）
ruby tools/sebas-process claim 39 --dry-run    # 校验可认领
ruby tools/sebas-process claim 39 --apply      # 认领含租约凭据（#220）：协调评论为凭据，按 lease_id 对账恢复
ruby tools/sebas-process queue                 # 只读合并队列：队首与链上步骤（#221）
ruby tools/sebas-process queue --apply         # 推进队首一步（#221）：verify_pre / changelog（只读核验，#309）/ update_branch / merge
ruby tools/sebas-process queue --auto --apply  # 自动触发（#222 §3.8）：auto_merge_enabled 开启时条件齐备即自动推进；不加 --apply 只做 dry-run
ruby tools/sebas-process heartbeat 39 --apply  # 写存活心跳（F5）：长任务期间定期调用
```

心跳只由 worker 自己写：coordinator 代写等于把「我读过它的记录」当成「它还活着」，
F5 就永远判不出来。判失联看两个证据——心跳过期 **且** 本机 pid 不存在。

`policy/` 不执行网络、Git 或模型调用；所有副作用集中在 CLI 与 `CommandRunner`，
并在每个写入点后回读确认。

### GitHub 访问

- milestone：`gh api repos/<owner>/<repo>/milestones`。
- issue：`gh issue list/view --json …`，或 REST 分页获取完整字段。
- 父子关系：`GET /repos/<owner>/<repo>/issues/<n>/sub_issues`。
- 前置关系：快照组装走 GraphQL 别名批量（每批 50 张卡，`fetch_blocked_by_batch`），依赖闭包按需补取走 `fetch_issue`（REST 单 issue）；单卡的 `fetch_blocked_by` 仍保留 REST 读取，并优先命中批量写入的缓存。批量逐卡校验别名节点存在、连接为对象、`totalCount` 为非负整数且不超 `nodes` 长度，任一不满足即 fail-closed——不把「读不到」当「没有前置」。
- PR：清单走 GraphQL 游标分页，只取身份与关联字段；`statusCheckRollup` 按需单查（open PR 与 `verify merge` 的目标 PR），其余留「未取」，不得当成「没有检查」；单查 checks 必须回读 `headRefOid` 并与快照 head 比对，不一致即拒绝（避免混合快照）。
- 未解决 review threads：GraphQL 分页读取 `reviewThreads(first: 100, after: ...) { nodes { isResolved } pageInfo { hasNextPage endCursor } }`，再在本地过滤未解决项；该连接没有 `isResolved` 查询参数。

所有列表处理分页和空值。评论索引现仅服务于 Proposal 裁决回读（triage），不用于任何验收判定。`gh` 非零退出、JSON 解析失败、缺字段均 fail-closed；凭据只由运行环境注入，不写日志、运行记录或文档。

### Harness 适配

Harness 输入至少包含：issue URL 与完整契约、验收清单、允许的目录、worktree、base SHA、质量门禁和禁止事项。输出至少包含：变更摘要、真实执行的命令及结果、PR URL、未实测项和 `needs_human` 原因。

不同 Harness 的 headless 命令通过各自 `--help` 和一次最小试验核实后写入适配器；不要把交互式 UI 命令假定为自动化 API。Selector 不依赖任何特定模型或 Harness。

### Git 与认领

- 每个工作包从最新 `origin/main` 建独立 worktree，不在用户工作目录中写代码。
- 本地运行记录保存在 worktree 之外，原子写入；至少含 issue、branch、worktree、PR、base SHA、阶段和尝试次数。
- 认领与合并的写段由跨机 ref 锁互斥（`refs/locks/sebas/*`，#306）：GitHub git-ref 创建即原子 CAS，
  锁是命令级的，dry-run 不加锁；第二实例退出码 2。长任务的跨机失联仍按 F5 + 转人工处理。
- 首版用单进程 runner；若由 GitHub Actions 或 cron 触发，再用同一 concurrency group 防止运行重叠。
- 标签不是分布式事务。即使只有一个 Implementer，也要在启动 Harness 前回读认领，并在写操作前重读 GitHub。
- 推送前 fetch 并检查远端新提交；不 force-push，不直接写 `main`，不清理用户改动。

## 6. 必测场景

纯函数测试至少覆盖：

1. active milestone 的排序、并行轨排除、缺字段、主线内重复顺序，以及 M4/M4x 同号共存。
2. 并行轨回退：主线 blocked 时补位、主线有就绪卡时不抢位、`handoff_release` 不被截走、
   `invalid_plan` 不被掩盖、并行轨也空时报主线 blocked；主线只剩 proposal/tracking/manual/design
   这类非工作卡时同样返回 `handoff_release`（且不被并行轨截走），缺 Automation 的卡仍计为工作。
3. 父卡、人工卡、无依赖首卡、多前置、跨 milestone 前置和依赖环；前置 open、completed、
   not planned、状态矛盾与 `gate:`/`external:` 残留声明阻塞。
4. 多张就绪卡按 `order` 稳定选择；同顺序和 issue/PR 关系歧义被拒绝；自己的 PR 优先续跑、
   无关 PR 不被接管、pending CI 返回 `wait`。
5. 重复运行不重复认领、不重复建分支或 PR；合并后依据新快照解锁后继；milestone 清零但未发版时
   返回 `handoff_release`；milestone 仍有 open issue 但只剩非工作卡时同样走 `handoff_release`。
6. API 错误、分页遗漏、认领写入失败和 GitHub/本地状态冲突均 fail-closed。

执行器另做故障注入：认领后、PR 创建后、合并后分别中断并重启，验证能续跑而非重复产生副作用。
合并链与逐租约动作的必测场景见 [merge-queue.md](merge-queue.md)。

## 7. 推荐启用顺序

1. **补齐元数据**：先为 active milestone 的工作卡登记 Automation（`order/external`）、kind label 与原生 `blocked_by`；不启动编码。
2. **只读 dry-run**：只输出动作和排除原因，与人工排期对照。
3. **shadow 运行**：连续运行多次，验证结果稳定、无 GitHub 写入、无重复 PR。
4. **单卡试运行**：选择一张低风险文档卡，由 Maintainer 明确批准后允许认领和调用 Harness。
5. **逐阶段开放**：先完成单卡闭环，再开放自动修 CI/review；自动合并和发版仍遵守各自既有权限与门禁。

本流程的交付是确定性的工作循环，不是「让 Agent 自己看板决定做什么」。
