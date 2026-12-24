# 逐租约动作与合并队列

> 契约来源：[parallel-implementers.md](../proposals/parallel-implementers.md) §4.1、§6.1、§7.2；
> 实现见 `tools/agents/lib/sebas_agents/policy/selection.rb`（逐租约动作）与
> `merge_queue.rb`（队列规划）。
> 本文是 [implementer-loop.md](implementer-loop.md) 的续篇：选卡与依赖见正文，本文只讲
> 「多张在途卡怎么各自推进」与「合并怎么串行」。

## 1. 逐租约动作

多租约下 `next` / `plan` 不再「取首卡算一个动作」，而是对**每张在途卡**分别求值：

| 条件 | 动作 | 说明 |
|---|---|---|
| PR 关联多卡 / 目标不是 main / 分支与租约不符 | `invalid_plan` | 归属校验排在一切动作之前，fail-closed |
| 失败检查 / 未解决 thread | `resume_pr` | 与单卡时一致 |
| BEHIND | `merge_ready` | **不是** `resume_pr`：sync main 是合并队列的 `update_branch` 步骤，归队列就保证「update 后必重核验」；判成 `resume_pr` 会让队列看不到这张 PR（队列只收 `merge_ready`），update 永远不执行 |
| 检查未完成 | `wait` | 本卡等，**释放算力**：容量有空位就补位认领 |
| CLEAN，或仅非必检 CodeRabbit 导致的 UNSTABLE 且 thread 清零 | `merge_ready` | 进合并队列逐项核对真实必检；仍需 `--pre` 与独立核验 |
| 本卡带 `needs:human` | `needs_human` | 只停本卡，不阻塞其他租约（Q9） |
| 记录 `phase=merging` | 按 PR 状态对账（F15） | 已合并 → `release_ready`；仍 open → 重新核验；异常 → `invalid_plan` |
| PR 变更文件越出 scope | `needs_human` | 越界即停（F14），交 Maintainer |

多条动作同时存在时按优先级取一条返回：`merge_ready` > `resume_pr` > `resume_issue` >
`needs_human`。合并就绪排最前是因为它有时效——main 每前进一次，在途 PR 就转 BEHIND，
越晚合并越贵。

`plan` 输出 `leases` 数组暴露每张卡的 `issue/action/owned/pr/reason`，便于观察与审计。
派发模式下（Coordinator 用 `plan` 而不是 `next` 选活）：除 `invalid_plan` 全局停止外，
已有在途动作（`resume_issue` / `resume_pr` / `merge_ready` / `release_ready` /
`needs_human`）仍作为 `next_action` 返回，只要还有剩余容量，可认领的新卡继续出现在
`candidates`；`release_ready` 清理已合并租约的同轮即可看到下一批工作。容量已满的
`wait` 没有剩余槽位，`candidates` 为空；若里程碑/并行轨评估出 `invalid_plan`，则
`next_action` 覆盖为 `invalid_plan` 并全局停止。`next` 保持单动作兼容语义不变。

Coordinator 可复用同一 worker 会话连续派卡：worker 完成一张卡并报告 PR 后，只要剩余容量与
scope 允许，Coordinator 即 claim 下一张卡并通过同一会话发送新 assignment；每张卡仍是独立
lease / branch / worktree / PR，前一张 PR 等待 CI/合并不阻止下一张开工。

## 2. scope 冲突预算

`Automation.scope` 是路径前缀数组，判定从保守：任一路径前缀互相包含即冲突
（`src/` 与 `src/bus/x.cr` 冲突，`src/bus/` 与 `src/keys/` 不冲突）。

两条常量（#509）：

- **整目录声明不算错，但会挡住整个域**：`spec/`、`src/` 这种只含一个路径段的
  条目按前缀包含照旧判冲突（在途卡可能真改到子目录里的文件，预算宁可从保守）；
  `next` 的排除原因必须写清「在途 #N 的 `spec/` 是整目录声明，建议收窄到子目录
  后重试」，而不是只丢一句「重叠」。收窄 `scope` 是 Maintainer 的元数据动作，
  模型不代改。
- **`docs/` 整目录是唯一非独占条目**：只有精确等于 `docs/` 的声明不与其他文档
  声明判冲突——文档撞车只是文本冲突，与 `CHANGELOG.md`（§2 末）同属流程固定件
  口径；更窄的 `docs/guide/` 之间仍按前缀判冲突（两张卡改同一份指南是真撞车），
  代码目录一律不适用。

缺 scope 的独占语义（Q4=A 强制）：

- 在途租约缺 scope → 按不冲突处理（#331：缺 scope 的在途卡不冻结其他候选，
  否则一张元数据不全的卡能把整条主线堵死）；
- 候选缺 scope → 只在没有任何在途租约时可认领。

候选缺 scope 时，`next` 的排除原因附带「建议补 scope」：路径取自该卡正文里
反引号中形如仓库路径的片段（去掉 `:行号`/`#锚点` 尾缀，带 scheme 或无 scheme 的
域名、`~`/绝对路径、含空白的句子片段都不算），只作提示——正文不参与调度判定
（[implementer-loop.md §2.2](implementer-loop.md)），工具不会据此自动推断 scope。
正文里一个路径都认不出时退回「建议人工补 scope」。全部就绪卡都卡在缺 scope 时，
`blocked` 的 `reason` 也改成「都缺 scope，无法与在途租约比较」并列出建议路径，
而不是笼统的「均与在途租约 scope 冲突」。

共享文件（`src/store/schema.cr`、`.github/workflows/` 等）靠**声明进 scope** 进入预算：
谁要改谁写进自己的 scope，于是改同一文件的卡自然不并行。这条不依赖人的记性
之外的机制——漏写仍会漏报，所以另有事后检测（worker 推送前自查 diff，coordinator 进
合并队列前用 `pr.files` 复查）。`CHANGELOG.md` 是例外（#309）：它是每张工作包 PR 都
必须携带的流程固定件，不进 scope 预算、由 `Scope.without_shared_process_paths` 从越界
检测里剔除；并行卡都在 `[Unreleased]` 同一位置插条目，后合并者照常 BEHIND 一轮，
冲突面不因此恶化。

`claim` 与 `plan` 用同一套判定：人工 `claim` 不能成为绕过 scope 预算的后门。

## 3. 合并队列

```sh
ruby tools/sebas-process queue              # 只读：entries / head / step / blocked_by
ruby tools/sebas-process queue --apply      # 推进队首一步（update-branch / verify_pre / merge）
```

### 3.1 链上步骤

顺序固定为 **update_branch → verify_pre → changelog → merge → main_checks → release**
（#326 起 Evidence 串行点被 main 必需检查等待器取代）：

| 步骤 | 判定 | 为什么在这一步 |
|---|---|---|
| `update_branch` | `merge_state_status=BEHIND` | main 前进后旧 base 上的核验结论全部作废，必须先 `gh pr update-branch`；它改 head，所以之后必须重跑 `verify merge --pre` 与独立核验 |
| `verify_pre` | 归属、目标分支（必须明确 `main`）、失败检查、未完成检查、未解决 thread、四项必检（macOS 暂停期间）实际成功、当前 head 已有核验记录 | `verify merge --pre` 是合并前唯一能判定的门禁；CLEAN 或仅非必检失败的 UNSTABLE 可继续，DIRTY/BLOCKED/UNKNOWN 不能进入合并 |
| `changelog` | PR 正文声明了条目而 PR 的 diff 里没有与声明一致的 CHANGELOG.md 增行（#309 起为只读核验） | 条目由 worker 随 PR 携带；核验不过卡在本步，由 worker 补提交，通过即直接落 merge |
| `merge` | `gh pr merge --squash --match-head-commit <head>` | head 绑定让 GitHub 拒绝合并未核验的提交 |
| `main_checks` | 上一张 merge commit 的 main 必需检查全绿（`MainChecks` 等待器：green/pending/failed/timeout 四态全 fail-closed） | main 侧每个并发组只有一个 pending 位；前一张的 CI 结论没落地就合下一张会顶掉它 |
| `release` | 释放租约（`unclaim`） | 收口，要求 PR 已合并且 issue completed |

**head 核验绑定**：`update_branch` 改 head，旧 head 上的 `verify merge --pre`
结论随之作废。本机运行记录的 `verified_head` 存「上一次通过 `--pre` 的 head」，
队列要求它与 PR 当前 head 一致才进入 `merge`；update_branch 在改 head 之后把
`verified_head` 清空。没有这道判定，「CI 全绿」就能把新 head 直接合掉——
核验结论绑定的是被核验的 head 本身，不绑定 issue。
（`changelog` 步自 #309 起是只读比对，不再改 head。）

`--apply` 只做**一张、一步**，且只推进队列自己能完成的那两步：

| 队首 step | `--apply` 做什么 |
|---|---|
| `update_branch` | 只做 `gh pr update-branch`；改 head 后强制要求重跑核验，不接着合并 |
| `changelog` | 无可执行动作（#309 起只读核验）：核验不过报 blocked，由 worker 补提交；队列不向任何分支写文件 |
| `merge` | 先 `verify merge --pre`，再绑定 head squash 合并，合并后复核 |
| `verify_pre` | 跑 `verify merge --pre`；通过则把当前 head 写进运行记录的 `verified_head`，之后才能进 `merge` |
| `main_checks` | 不做写：等待器轮询上一张 merge commit 的 main 必需检查，全绿后重跑 `queue` 即解锁 |
| `release` | 不做写：`unclaim` 是收口动作，需 PR 已合并 + issue completed |

**验收串行**（#221 §4 / Proposal §7.4，Q7/Q8=A）：独立 Verifier 的核验与终验由
coordinator **按队列队首逐张发起**，不并行。理由：核验与终验虽只读，但「有条件通过」
仍要回流 Maintainer，并行收益被人工环节吃掉；实际容量上限等于 Verifier 吞吐。
`verifier_queue_depth` 是这条约束的可观察量——它数 `merge_ready` 的 PR（已进入
合并队列、接下来要做核验 / update-branch / 合并的），不是 open PR 数，也不是
「已 CLEAN 的 PR 数」：**BEHIND 的 PR 同样计入**（它要先 `update_branch`，之后还得
重核验，确实占验收通道）。`wait`（等 CI）与 `needs_human` 不计入。

**串行单位**由 `main_checks` 这一步表达（#326）：只要有本机记录处于「PR 已合并、
main 必需检查未全绿」，`queue` 直接以 `step=main_checks` 报队首，不给出任何可合并项。
等待器以分支保护必检清单 + merge commit 的 check runs 与 commit statuses 为事实源，
green/pending/failed/timeout 四态全 fail-closed：缺项超 30 分钟、结论失败/取消、
commit 无法匹配、数据形状非法均停队，轮询可观察、可超时、可人工恢复
（重跑 workflow 出绿即自动解除，或人工确认后释放记录）。等价于「等上一张的
main CI 落地完再处理下一张」的落地。

CHANGELOG 条目由 **worker 随初始 PR 携带**（#309 方案 A，取代 §6.3「队列追加」裁决），
队列只做只读核验：worker 在 PR 里同时改 `CHANGELOG.md`，并在 PR 正文用 marker 块
声明同文条目。

### 3.2 三次核对目标分支

`gh pr merge` 没有绑定 base 的参数：核验之后有人把 PR 的基础分支改到别处，head 不变也会
照合，合进去的分支不触发 main 的 CI。所以 base 要读三次：规划时（快照）、合并前（重读）、
合并后（复核）。这只能缩小窗口，关不掉它。

### 3.3 CHANGELOG 由 worker 携带、队列核验

worker 开 PR 时**自带** `CHANGELOG.md` 条目变更（`[Unreleased]` 段内），并在 PR 正文用
marker 块声明同文条目：

````markdown
<!-- sebas-changelog -->
```
- **条目正文**（必须带 `(#<PR号>)`）
```
````

队列核验（`MergeQueue.verify_changelog`）读快照里 PR 自带 files 的 CHANGELOG.md patch
**增行**，逐条与 marker 条目比对：全部一致 → 直接落 `merge`；有条目没有对应增行 →
报缺失；有本 PR 引用行但文本对不上 → 报不一致。两种都卡在 `changelog` 步，由 worker
补提交后重走核验链（head 变了会先回 `verify_pre`）。比对前做归一化：全角括号
`（#N）` 折算半角、吞掉括号前空白——实测全角写法曾使幂等失效（#304）。

引用识别按条目里的 PR 引用（`(#N)` 或 `/pull/N` 边界），不按纯文本：文本相同的不同 PR
各写各的引用行，互不吞并。声明了 marker 但条目为空也算 pending，卡住不放——避免
「空块 = 已完成」的静默放行。没有 marker 的 PR 队列不核验（漏声明的卡靠 review 拦）。
CHANGELOG 条目随初始 PR 提交，享受本来就要跑的那轮 CI/review，不再产生追加 commit
触发的全量重跑（收益见 #309）。

### 3.4 故障矩阵覆盖

| 编号 | 判据 | 实现位置 | 测试 |
|---|---|---|---|
| F1–F4 | claim 各写入点崩溃 | `claim` 的写后回读与 `aborted` 对账 | `test_lease_coordinator.rb` |
| F5 | worker 进程消失 | `RunRecord#heartbeat!`（锁内复核 lease_id/phase，记录 worker 的 pid）与 `#heartbeat_expired?`；路由侧 `Policy::Worker.state` 双证据：心跳新鲜或本机 pid 存活 → `wait` 不接管；心跳过期且本机 pid 不存在 → `resume_issue`；跨机或**缺 host** → `wait`；证据不足（缺 pid / 旧记录无心跳）→ `wait` 并交人决定 | `test_fault_matrix.rb`、`test_cli_queue.rb` |
| F6 / F7 | 异机租约 / 有标签无凭据 | 逐租约 `owned?` + `claim` 的租约预检 | `test_selection_scheduling.rb`、`test_lease.rb` |
| F8 | 记录与远端认领不是同一张卡 | `routing` 的 orphan 判定（`settled_record?` 排除已合并待释放） | `test_fault_matrix.rb`、`test_queue_regressions.rb` |
| F9 | 同一张卡两份有效凭据 | `Lease.active_lease` 唯一性 | `test_lease.rb` |
| F10 | PR 已建、记录未回填 | `lease_action` 按 `closing_issues` 找 PR；`branch` 与记录一致才续做，不一致 `invalid_plan` | `test_lease_actions.rb` |
| F11 | 别的 PR 关联了本卡 / 一个 PR 关联多张卡 | `lease_action` 的归属校验（多卡、base、分支三项） | `test_lease_actions.rb`、`test_fault_matrix.rb` |
| F12 | 合并后 unclaim 失败 | `unclaim` 幂等 + `release_lease_comment!` | `test_lease_coordinator.rb` |
| F14 | worker 越界写 | `Scope.violations`：非数组 / 缺清单 / 解析不出路径一律不可判定即 `needs_human`；重命名同时查原路径与新路径。**租约缺 scope 不算越界**（那属认领侧的独占容量，见 §2）。流程固定件 `CHANGELOG.md`（worker 按 #309 自带）先由 `Scope.without_shared_process_paths` 剔除 | `test_fault_matrix.rb` |
| F15 | 合并中途崩溃（`phase=merging`） | `reconcile_merging` 逐条对账：已合并且 base 明确为 main → `release_ready`（base 缺失即不可判定）；仍 open → 重核验，但卡已 completed 时属矛盾态 → `invalid_plan`；其余异常 → `invalid_plan` | `test_fault_matrix.rb` |

**F13（main CI 被取消）不在上表**：它的处置是重跑被取消的 CI run 或补登记，属人工动作，
判据与步骤写在 [pr-gate.md](pr-gate.md) 的「并发语义」节。`#289` 已让 main 侧不再互相取消，
所以这条从「必然发生」降为「残余风险」。

### 3.5 写守卫

合并与 `update-branch` 是仓库里仅有的两条能改变 main 的命令，各自需要独立的写意图
（`:merge_pr` / `:update_branch`），且形态必须完整匹配：

- 合并必须同时带 `--repo`、`--squash`、`--match-head-commit <sha>`，多一个参数就不放行
  （挡住 `--admin` 之类的绕过）；
- 意图不可串用：拿 `:add_label` 的意图发合并命令会被拦。

测试断言「子进程是否真的被调用」，不看 `runner.calls`（后者在拦截前就记录，用它断言会把
「被拦」与「被执行」看成同一件事）。

## 4. 自动触发（阶段 4，#222）

阶段 3 的合并链由人工逐步触发（`queue --apply` 每轮一步）。阶段 4 换成条件齐备即
自动推进（`queue --auto`）；门禁不放宽、权限不新增（沿用 `GITHUB_TOKEN` 与分支保护），
每步仍走 `queue --apply` 的同一执行段与合并链 ref 锁。

触发条件（全满足才执行，任一不满足停在队外，不强推）：

1. 队首 PR 下一步就绪：四项必检（macOS 暂停期间）实际成功、其他确定性检查无失败或未完成、thread 清零、head 已核验
   （`next_step` 的既有判定；CLEAN 或仅非必检 CodeRabbit 导致的 UNSTABLE 都可继续）；
2. `verify merge --pre` 退出码 0；
3. 独立核验与终验两关结论为「通过」——终验 check 对「通过」与「有条件通过」同为绿，
   以 verifier 摘要评论（`<!-- verify-pr:summary -->`）的 `unverified` 计数区分；
   该评论只认受信自动化身份（`trusted_bots`）发布的，伪造的同 marker 评论一律无视
   （#312 review，CWE-863），且摘要正文必须含当前 head sha（摘要发布步骤
   continue-on-error，旧 head 的残留结论对新 head 不成立，#312 二轮 review）；
4. `.github/agents.yml` 的 `auto_merge_enabled: true`（缺省 false，关停时整体拒绝，
   行为与阶段 3 完全一致；启停操作见 [maintainer.md](maintainer.md)）。

「有条件通过」（`unverified > 0`）与摘要缺失恒交 Maintainer，不自动合并。同一轮只允许
`verify_pre` 成功后接续下一步（merge 在锁内全量复核）；`update_branch` 作废已核验 head
（重核验是异步的），CHANGELOG 核验只读（#309）失败即停轮，merge 之后是等 main
必需检查的串行单位（#326）——都停轮，等待发生在两次调用之间。失败回退 fail-closed：执行失败计入
`auto_merge_failures`，达 2 次（初次 + 一次重试）自动路径对本卡拒绝，人工
`queue --apply` 成功一步即重置；门拒判（有条件通过、缺摘要）是交人工的正常停轮，
不计入预算。`plan` 输出追加 `merge_queue`（队首 PR、队列长度、阻塞原因），与
`queue` 同一构造点，口径同源。
