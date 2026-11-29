# 删除 Evidence 状态机系统：三层证据体系（accepted）

> 状态：**accepted（设计定稿）**。裁决：[ShiningRay/sebas#313 评论 7254928248](https://github.com/ShiningRay/sebas/issues/313#issuecomment-7254928248)（2026-11-29）。
> Proposal 归档：[#313](https://github.com/ShiningRay/sebas/issues/313)（保持 open）。实现工作包：#326 → #327 → #328 → #329（挂期父卡 #91）。
> 本文是唯一权威设计文档；原 Proposal 正文与裁决评论是讨论记录，两者冲突时以本文为准。

## 1. 决议内容

Evidence 状态机（issue 正文 `evidence` JSON 块 + 登记评论 + `merged_into_main` 升级 +
`trusted_bots` 白名单 + 自动登记 workflow）整体退出阻塞链。验收改用三层证据体系：

| 层 | 内容 | 强制性 |
|---|---|---|
| 硬证据 | GitHub 原生事实：CI 必检结论、`gh pr checks --required`、合并状态、issue `CLOSED + state_reason=COMPLETED` | 机器强制，不登记 |
| 软证据 | PR 描述「跑了什么」：验证命令、结果摘要、未实测项 | 自愿，不阻塞合并 |
| 复盘证据 | 教训沉淀（LESSONS 初稿式）：二次修复 / 验证过薄 / 不该合并 | 人写复盘，不进门禁 |

硬证据的机器载体（#326 交付）：依赖解锁只认 `state=CLOSED` 且 `state_reason=COMPLETED`
（`not planned` 冒充完成仍拒绝）；合并队列串行点改为「上一张 merge commit 的 main
必需检查全绿」，由 `MainChecks` 纯判定等待器承担（green/pending/failed/timeout 四态
全 fail-closed，分支保护必检清单 + commit check-runs 与 statuses，缺项超 30 分钟、
结论失败/取消、commit 无法匹配、数据形状非法均停队交人工）。

## 2. 安全依赖顺序（实现口径，替代原提案四阶段）

原提案的「先软关闭、再文档、再删码」顺序有一个合并背压死锁：先禁登记 workflow 而不
解除队列串行点，已合并卡永远等不到升级，队列整体停摆。按安全依赖重排为：

1. **#326 安全切换**：一次解除选卡、依赖解锁、`verify merge --pre`、合并动作、
   合并队列与自动接续的全部 Evidence 读写依赖；登记 workflow 触发入口同包停用
   （job 级 `if: false`）。串行点同步切换为 main 必需检查。
2. **#327 文档契约**（本文）：流程文档与行为一致；原提案勘误；权威归档。
3. **#328 死代码清退**：删除登记工具、workflow 文件、状态机代码、`trusted_bots`
   与专用测试。
4. **#329 历史审计**：只读迁移审计、真实合并复核、回滚边界、`proposal:done` 收口。

每包独立 PR、独立回退；不承诺跨包整体回退。

## 3. 保留不撤的约束

「无 Evidence」不解释为取消验收。以下全部保留：

- PR head 绑定与 `verify merge --pre`（CI 全绿 + 关联 issue + review thread 清零 +
  路径联动/安全不变量检查）；第三方审阅（CodeRabbit）完全 advisory（#317），不恢复门闸。
- 独立 Verifier（只读、独立上下文、两阶段分离进程）与终验复核。
- spec×3 / ameba / verify 五项必检与分支保护、docs-check、CHANGELOG 核验（#309 只读口径）。
- Status + 租约评论的认领模型、scope 冲突预算、集中合并队列（合并链 ref 锁）。
- 人工安全审查边界：`.github/` 变更先审再跑、fork PR 红线、凭据不入口。
- 收口语义：`unclaim` 仍要求 PR 已合并且 issue `completed`。

## 4. 历史 Evidence 的边界

- 历史 issue 正文与评论中的 Evidence 块是**不可变档案**：不改写、不批量伪造关闭、
  不把 `not planned` 计作完成、不因缺块补造。
- 它们不再被任何调度、依赖、verify 或合并路径读取；含历史块的 fixture 仍可作为
  不可变文本读取（#328 起仅剩此用途）。
- 被历史 Evidence 阻塞的 open 卡不由本文处理；逐卡由 Maintainer 裁决归宿。

## 5. 复盘证据的实施边界

复盘证据（LESSONS 初稿）只做**可审阅的初稿**，由人确认后入库；同一教训反复出现时
升进 code-standards 类文档。夜间自动扫描**不在已实现范围内**——本文交付时不存在
任何自动复盘任务；未来实施须另立范围与裁决，不得引用本文声称已上线。

## 6. 对原 Proposal 的勘误

以下以 #326 交付时（main@f1035d05）的最新核查为准，替代原提案正文的相关表述：

1. **案例编号不充当实现清单。**原提案列出的十类失效案例是 2026-11-28 基线上的静态
   盘点；其中双触发时序（案例 3）、trusted_bots 扩展（案例 7）、快合并竞态（案例 8）、
   cancel-in-progress 落空（案例 9）等在 #289/#309/#317 等在途改造后已部分失效或
   形态变化。#326 按最新 main 重新盘点引用面实现，未照抄编号。
2. **阶段顺序已被裁决替换。**原提案「阶段 1 软关闭（只加 `--skip-evidence`/
   `--ignore-evidence` 参数）」被否决：不得以新增 bypass 参数保留两条长期行为分支，
   也不得先单独禁登记 workflow（见 §2）。
3. **magpie 数量论据未独立取证。**「4761 tags / 4563 releases / 每天 60 commits」
   系外部项目的公开数字引用，未在裁决中被采信为设计依据；本项目不据此承诺质量结论。
   质量观察由 #329 以本仓近八周二次修复/回退 PR 基线承载。
4. **`verify merge --pre` 的 Evidence 门禁项已删**（原提案 §3「删除 agents/verifier.rb
   的 Evidence 检查」在 #326 提前完成行为切换，文件与工具本体留待 #328）。

## 7. 与其他工作包的边界

- `gate:` / `external:` 前置声明随 Evidence 退场停止判定（阻塞并提示迁移），
  元数据形态改造（kind→label、依赖→blocked_by 单源）归 #315 系列工作包
  #331–#334，本文不重复。
- `trusted_bots` 白名单删除归 #328；本文交付时该键仍在 `.github/agents.yml`，
  仅不再有自动写入路径。
- `policy/evidence.rb` 的 `SOURCES` 触碰守卫（PathChecks blocker）在 #328 删除
  该文件时一并移除；删除前保持有效。
- `llm-semantic-verification-evaluation.md` 等文档中的 `evidence` 字样多为
  Verifier 报告条目的可复跑命令字段（`item.evidence`），与 Evidence 状态机无关，
  不在清理范围。

## 8. 回滚边界

- **#326**：revert 该 PR 即恢复 Evidence 读取与 Evidence 串行点；历史块仍在，
  读回即生效。`evidence-register.yml` 需同时恢复 job `if` 条件。
- **#327**：纯文档，revert 恢复旧文档表述。
- **#328**：删除代码与文件后回滚需恢复文件本体；恢复后行为与 #326 前不完全等价
  （main 必需检查等待器为新增能力，回退后由 Evidence 串行点替代），须按包重新评估。
- **#329**：审计结论回滚即重跑审计，无代码影响。

## 9. 实施审计（#329，2026-11-30 回填）

以下为迁移完成时的只读复核记录，命令与出处可复跑。

### 9.1 历史分布与完成分流

复跑命令（2026-11-30 实测口径）：

```sh
# 含历史 evidence 块的 issue（4 页全量，去掉 jq 可看原始）：
for p in 1 2 3 4; do
  gh api "repos/ShiningRay/sebas/issues?state=all&per_page=100&page=$p" \
    --jq '.[] | select(.body != null and (.body | contains("\u0060\u0060\u0060json evidence"))) | .number'
done | sort -u | tee /tmp/evidence_issues.txt | wc -l   # => 81

# open / closed 分流：
while read n; do gh api repos/ShiningRay/sebas/issues/$n --jq .state; done \
  < /tmp/evidence_issues.txt | sort | uniq -c             # => 1 open / 80 closed
gh issue list --state closed --limit 400 --json stateReason \
  --jq 'group_by(.stateReason) | map({reason: .[0].stateReason, count: length})'
  # => [{"reason":"COMPLETED","count":94}]（无 NOT_PLANNED）
```

- 含 ` ```json evidence ` 正文块的 issue 共 **81** 张，其中 open 仅 **1** 张
  （#162——历史上被误预登记的 Proposal 卡，保持 open 归档，未被批量关闭）。
- closed issue 分流：`COMPLETED` 94 张、`NOT_PLANNED` 0 张；无「因缺 Evidence 被
  批量关闭或伪造 done」的情况。

### 9.2 行为复核（真实事件）

- **依赖解锁**：#326 合并关闭后，#327 `claim --apply` 直接通过（历史无 Evidence 块
  的合法前置正常解锁）。
- **串行点 fail-closed 实证**：#336 的合并复核中，等待器在锁内拦截——分支保护名单
  为 PR 侧 `spec / macos-latest` 而 main push 落名 `spec / macos-ci`，缺别名时判
  timeout 停队；补别名后同一路径放行。失败/取消/无法匹配 commit 的分支由单元与
  CLI 级测试覆盖（`test_main_checks.rb`、`test_gateway_concurrency.rb`）。
- **真实合并轮次**：#336（merge commit f1035d0）、#337（4f89a84）、#338（3d296df）
  三轮均经 `queue --apply` 完成，锁内 `main_tip_checks` 逐轮 green；等待器读历史
  tip、现读 `fetch_main_sha`，合并成功后 `merge_commit`/`merged_at` 落运行记录。
- **活跃引用面**（复跑：`grep -rEn "evidence-register|EvidenceRegister|policy/evidence|evidence_register" tools/ .github/ docs/ AGENTS.md | grep -v review/`，
  输出仅剩勘误性/清退注记）：登记入口不存在（workflow 文件与登记脚本已删）。

### 9.3 质量观察基线（未验证声明）

复跑：`git log --since=2026-10-04 --oneline origin/main | wc -l`（196）、
`git log --since=2026-10-04 --oneline --grep="Revert\|revert" origin/main | wc -l`（2）、
`git log --since=2026-10-04 --oneline origin/main | grep -oE "#[0-9]+" | sort | uniq -c | awk '$1>1'`（同 issue 多 PR）。
基线窗口固定为 **2026-10-04 至 2026-11-30**（本文合并日），八周；后续对照窗为
**2026-11-30 至 2027-01-25**（满八周后重跑，起止写死，不滚动），两窗同口径可比。
基线窗内 main 共 **196** 个 commit，revert 关键字命中 **2**；同一
issue 多个 PR 的近似计数存在（#221 9 个、#190/#298/#299/#34/#56 各 2 个）——该口径
混入渐进交付，不能等同「二次修复率」，只作基线留档。**「删除 Evidence 后质量改善」
当前无观察期数据，明确标未验证**；复查方式：#329 合入满八周后重跑同一口径对照本节
数字，由 Maintainer 或后续审计卡发起，本文不设自动任务。

### 9.4 回滚补充（替代 §8 的单包视角）

三轮真实合并已落在新串行点上；若 revert #336（恢复 Evidence 串行点），需同时确认
各运行记录 `merge_commit` 字段与 Evidence 的 `merged_into_main` 判定兼容——历史
merged 卡无 Evidence 升级路径（登记工具已删），直接 revert 会把队列重新锁死在
「等升级」上。因此 **#328 合入后，#336–#338 的整体回退不再是安全操作**；逐包回滚
边界仅在 #326–#327 阶段成立。这是有意为之的不归路：回退需求应转为「在新串行点上
修缺陷」，而不是恢复状态机。
