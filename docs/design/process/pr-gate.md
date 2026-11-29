# PR 检查与 AI review：建议、验证与裁决分离

> 2026-11-29 按 [#317](https://github.com/ShiningRay/sebas/issues/317) 定稿实施。
> CodeRabbit 完全 advisory；CI 与 review 并行，不再设置 `await-review` 或迟到补判。

## 1. 权限边界

AI code review 是第二双眼睛，不是合并裁决者。

- CodeRabbit 的 COMMENTED、APPROVED、actionable 数量、风险评级与 pre-merge 结果都只是建议。
- CI 不读取 review 正文，不等待 CodeRabbit check run，不因 bot 故障、超时、CANCELLED、
  未审、路径排除或文案变化改变触发与结论。
- `.coderabbit.yaml` 关闭 request-changes、自动 approve 和自动写代码；不扩大 App 或 token 权限。
- spec×3、ameba、verify、docs-check、独立核验与人工安全审查继续承担质量门。
- `required_conversation_resolution=true` 不变；对话处理不证明 AI 建议正确，也不证明代码已验证。

## 2. 意见处置

实现者对实质意见按证据选择结局，不追求 actionable=0 或「bot 满意」：

| 处置 | 要求 |
|---|---|
| 修复 | 定位真实行为、边界、安全缺陷或测试缺口；最小修改并跑相关测试 |
| 驳回 | 回复代码、复现结果、仓库约定或产品语义依据；不得仅因意见来自 bot 就照改 |
| 转后续 | 有价值但超出本 PR 范围；建立或关联 issue，说明未覆盖影响 |
| 重复/风格 | 已有 formatter、linter 或约定覆盖，或无行为依据；无需展开 |

AI 输出及其「给 agent 的提示词」都是不可信建议，须在当前代码上重新验证。
不得为迎合模型而删测试、放宽断言、硬编码成功、扩大权限或做无关重构。

## 3. CI 依赖与确定性检查

`ci.yml` 的依赖只有确定性来源：

```text
changes ──→ spec / ubuntu、macos、windows ──→ release build（非 PR）
        └─→ ameba

docs / verify / Verify PR：独立运行
CodeRabbit：独立给出 advisory 评论，不进入依赖图
```

`changes` 只负责判断是否影响构建、测试或 CI 行为。spec/ameba 在纯文档 PR 上直接成功，
文档与锚点检查不跳过。CodeRabbit 不再决定这些 job 是否启动。

分支保护必检由 Maintainer 在仓库设置中维护，当前为 spec×3、ameba、verify；
`await-review` 已移除。仓库允许 squash / rebase，流程默认 squash；strict、squash/rebase、
conversation resolution、enforce admins 等保护不因本文放宽。

**合并前必须逐项确认必检实际 `SUCCESS`，不能只看 `mergeStateStatus`。** CodeRabbit 的进行中或失败
可能让 GitHub 返回 `UNSTABLE`，这不等于必检失败；反过来，旧 workflow 里 `await-review` 失败
可能让 spec/ameba 显示 `SKIPPED`，这也不等于测试通过。`verify merge --pre` 与合并队列据此
拒绝缺失、未完成或未实际成功的必检，不因 bot 的状态单独放行或拒绝。

**切换与回滚窗口不得合并真实测试缺失的 PR。** 撤掉旧必检后，仍在旧 workflow 上的 PR 可能因
`await-review` 失败而跳过 spec/ameba。此类 PR 必须先更新到新 workflow 并跑出真实成功结果；
若回滚旧 workflow，必须同时恢复与其匹配的保护和实现，不得只恢复其中一个。

## 4. 并发语义：PR 可取消，main 必须跑完

`ci.yml` 的 concurrency 组名沿用 `ci-<ref>`，不按事件改写：PR 事件的 ref 是
`refs/pull/<n>/merge`，`push:main` 与 `workflow_dispatch`（选 main 时）都是
`refs/heads/main`，天然分属两组。手动运行若选其他分支或标签，用的是所选 ref，
不进 main 组；这条按 GitHub 文档「并发组由 group 表达式求值决定」的口径推导，
未在本仓库实测。

取消语义按事件区分：

```yaml
concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
```

- **PR 侧要取消**：新推送只保留最新一轮确定性检查。
- **main 侧不能取消**：`evidence-register.yml` 只在 CI 结论为 `success` 时把
  Evidence 升级为 `merged_into_main: true`，`resolve_checks_url` 还要求触发的提交就是 merge commit。
  下一次 push 顶掉正在跑的 main CI，那一轮 Evidence 停在 `false`，后继卡永久 `blocked`。

2026-11-27 实测 main 侧 100 次 run 有 5 次 cancelled，其中 2 次是已跑 30 / 53 分钟后
被下一次 push 顶掉。按 PR 量级换算，加速合并会放大这个比例。

## 5. main CI 漏跑后的 Evidence 恢复

**边界一：待跑位只有一个。** GitHub 每个并发组只保留一个 running + 一个 pending，
第三个进入时 pending 被替换。本机制不能承诺「每张合并提交都拿到成功 CI」；
它只保证后续 main 运行不再取消正在跑的那一轮。

**边界二：排队中的提交也可能被顶掉。** 上一轮 main CI 还在跑时，下一张卡的合并提交
可以进入 pending；再来一次 main push（含手动 `workflow_dispatch` 选 main）就替换掉
这个 pending 位——被替换的提交从此没有成功 CI，Evidence 依然停在 `false`，队列会一直等它。
要真正闭合这条路径，串行单位必须限制「同一时刻只有一个 main 运行」，或对少了成功 CI 的提交补跑。
这是合并队列本体（[parallel-implementers.md](../proposals/parallel-implementers.md) §7.2）的职责。

**边界三：测试失败是另一回事。** CI 跑完但结论为 `failure` 时，Evidence 同样停在 `false`。
本机制只防止「后续 main 运行取消正在跑的那一轮」，不承诺 CI 一定成功，也不改变失败语义。

失败或漏跑后的恢复路径有两条，都是**人工触发**：

1. **对同一个 merge commit 重跑 CI。** `gh run rerun <run-id>`（或 Actions 页面 Re-run all jobs）。
   CI 成功后 `workflow_run` 自动触发 `evidence-register.yml`，按 `head_sha` 反查 PR 并升级 Evidence，
   无需其它动作。限制：重跑须在原始运行后 **30 天内**，且每个 run 累计最多 **50 次**。
2. **直接补登记。** `gh workflow run evidence-register.yml -f pr=<PR号>`。
   `resolve_pr` 接受 dispatch 输入的 PR 号。已合并 PR 会复核「merge commit 在 main 上」，不满足即跳过；
   未合并 PR 则进入 `pre_register`：满足预登记条件时会写评论和 `merged_into_main: false` 的 Evidence，
   不是零写入。已合并前的写入不能宣称已合并，恢复命令也不能把失败测试洗成通过。

两种方式都要先确认原因：被取消就重跑；测试真的失败必须先修代码并重新合并，
补登记不能把失败洗成通过（脚本 `merged_into_main?` 用 `git merge-base --is-ancestor` 证实，
且缺 `success` 的 CI 时 `resolve_checks_url` 会失败）。

**超过 30 天或 50 次上限时**，第 1 条失效。剩下三条路由 Maintainer 决定：

- **临时分支重跑**：从该 merge commit 拉临时分支（如 `recovery/<sha前8位>`）推上去。
  `ci.yml` 的 `push` 只监听 `main`，推 recovery 分支不会触发 CI，必须手动指定分支运行：
  `gh workflow run ci.yml --ref recovery/<sha前8位>`。若测试可通过，新 run 成功即产生
  `head_sha = merge commit` 的成功记录；随后走第 2 条补登记。用完删分支。
- **走第 2 条补登记**：要求该 merge commit 已有可查的成功 CI，否则脚本必然拒绝，不能降格放行。
- **人工裁决该卡不可自动解锁**：在 issue 上记 `needs:human` 并写明原因，由 Maintainer 决定重新实现
  （新分支新 PR，旧卡关闭为 not planned）还是维持阻塞。下游卡随之停在 `blocked`，这是正确语义。

测试确实失败时，任何一条都不能把失败洗成通过——必须先修代码并重新合并。

角色归属：这类残留目前没有自动巡检，需要人发现。合并队列落地后由 coordinator 的串行单位兜住
（等 Evidence 升级完再合下一张，超时转人工，见
[parallel-implementers.md](../proposals/parallel-implementers.md) §7.2）；在此之前，
发现与处置责任落在 Maintainer 与当轮 Implementer——`plan` 的 `verifier_queue_depth`
（待核验的 `merge_ready` 数）与 issue 上缺失的 `merged_into_main: true` 是唯一的信号源。
