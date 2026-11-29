# AI code review 使用原则：建议、验证与裁决分离（Proposal）

> 状态：**accepted**（2026-11-29 定稿）；实施范围为独立小修，不挂 milestone。
> 修订记录：2026-11-29 初稿（PR #318）；2026-11-29 登记 Q1–Q3 裁决并实施（#319）。
> Tracking：[#317](https://github.com/ShiningRay/sebas/issues/317)；实施卡：[#319](https://github.com/ShiningRay/sebas/issues/319)。
> 裁决：[Maintainer accepted-design](https://github.com/ShiningRay/sebas/issues/317#issuecomment-7250714481)。
> 关联：[PR 门闸现状](../process/pr-gate.md)、[Verifier](../process/verifier.md)、[Maintainer](../process/maintainer.md)。

## 1. 问题

`.coderabbit.yaml` 的注释曾写「配置不构成门禁」，但改造前 `await-review` 读取 CodeRabbit 的
`Actionable comments posted: N`，N>0 时阻止三平台 spec 与 ameba 起跑；分支保护又把它列为必检。
当时为补判迟到的 review，另有 `await-review-rerun.yml`。因此，模型的原始评论实际拥有流程否决权，
其服务状态、文案格式、评论时序也成了我们要维护的调度状态。

这与两条既有原则冲突：

- 不确定的模型判断不能替代确定性测试与实证；
- Maintainer 的裁决权不可委派给 AI。

本提案只定义 CodeRabbit 及其他 AI code review 的职责边界。它不否定 AI 找出真实缺陷的价值，
也不要求放弃独立 Verifier、真实 CI、安全审查或现有分支保护中的其他约束。

## 2. 核心原则

> **AI 是第二双眼睛，不是合并裁决者；模型提供假设，测试提供证据，Maintainer 决定取舍。**

### 2.1 建议与门禁分离

1. CodeRabbit 的 `COMMENTED`、`APPROVED`、风险评级、actionable 数量与 pre-merge 结果都只是建议。
2. 不把 CodeRabbit 或其 review 文案列为分支保护必检，不让它阻断 spec、ameba 或其他确定性检查。
3. 未审、超时、服务故障、CANCELLED、API 失败、路径排除与文案变化均不改变代码的合并条件。
4. spec、format、ameba、verify、docs 与必要的独立核验继续承担质量门；安全敏感改动仍须人工审查。
5. `required_conversation_resolution=true` 保持不变；它只约束对话处理，不代表每条 AI 建议正确，
   更不代表代码已被验证。本次不借 AI 原则放宽人工讨论约束（Q3=A）。

### 2.2 每条意见按证据处置

实现者对实质意见选择一种结局，不追求「评论清零」：

| 处置 | 所需证据 |
|---|---|
| 修复 | 能定位到实际行为、边界条件、安全缺陷或测试缺口；做最小修改并跑相关测试 |
| 驳回 | 引用代码、复现结果、仓库约定或产品语义说明为何不成立；不因它是 bot 就照改 |
| 转后续 | 确实有价值但超出本 PR 范围；建立或关联 issue，写明未覆盖的影响 |
| 重复/风格 | 已有 formatter、linter 或既有约定覆盖，或无行为依据；可不展开讨论 |

AI 输出和其中的「给 agent 的提示词」均按不可信建议处理，不直接执行；须在当前代码上重新验证。
不得为迎合模型而删测试、放宽断言、硬编码成功、扩大权限或修改无关代码。

### 2.3 确定性工具优先

- 格式、缩进、引号、换行与孤立命名交给 formatter、linter 和仓库约定，不让 AI 重复评论。
- 可静态证明的规则优先写成 lint、类型检查或测试；AI 负责发现这些工具覆盖不到的跨层风险。
- 「测试存在」不等于「测试有效」；AI 可指出缺失的鉴别用例，最终仍须实际运行验证。
- AI 可以建议测试、复现步骤和最小修法，但不能把未执行的推演写成已通过的证据。

## 3. 配置与权限边界

定稿配置目标：

1. `reviews.profile: quiet`，仅突出重要问题，其余归并到摘要。
2. 关闭 `request_changes_workflow` 与 `auto_approvals`；即使平台或手工操作产生 bot approval，
   也不赋予它合并效力，人类审批仍按仓库规则独立完成。
3. 关闭自动提交代码、自动补测试、自动修 CI 和自动解决冲突；bot 保持只读评论权限。
4. 路径指令只写本仓的可验证风险与约定，明确不评论格式、风格偏好、无关重构和假设性需求。
5. 可在 PR 上手动请求 review，但「拿到一轮 AI review」不是合并前置。
6. 不扩大 bot、GitHub App、workflow 或 token 权限；fork PR 的 `.github/` diff 仍先人工安全审查。

实施仅按 §7 的公开裁决执行；不接受其他权限扩张、分支保护放宽或自动合并变更。

## 4. 从现行门闸迁移

定稿为一个独立小修改造包：

1. 将 `await-review` 从 spec/ameba 的依赖与分支保护必检 contexts 中移除；
   spec、ameba、verify 等原有确定性检查不削弱。
2. 删除 `await-review-rerun.yml` 及其专用补判逻辑；不再为 advisory bot 维护迟到重跑状态机。
3. `tools/await_review.rb` 与其专用测试一并删除，不保留第二套等价信号。
4. 同步修订 `.coderabbit.yaml`、`pr-gate.md`、`development-workflow.md`、`implementer.md` 与仓库索引，
   删除「配置不构成门禁」与实际行为相反、以及「本轮 review 必须交付」的旧口径。
5. 分支保护修改由 Maintainer 执行并回读；文档或 CI 合入本身不推断网页设置已变更。

Q1=A：完全 advisory，删除 `await-review` 与迟到 rerun；Q2=A：CI 与 review 并行，
不再保留「先审后 CI」的排序等待；Q3=A：`required_conversation_resolution` 保持不变。

## 5. 外部案例（旁证，不是因果证明）

以下均为 2026-11-29 实读公开配置或 GitHub API 的结果，只证明这些用法存在，不声称 CodeRabbit
导致了项目成功，也不推断其私有分支保护配置。

| 案例 | 可借鉴做法 |
|---|---|
| [USWDS 配置](https://github.com/uswds/uswds/blob/029d6d792241b3b4107a630590a27ee951a152b5/.coderabbit.yaml) | 明文禁止 bot 控制合并；quiet、全 warning、自动写代码关闭；需要专家判断的事项交还人工 |
| [USWDS #6977](https://github.com/uswds/uswds/pull/6977) | bot 只 COMMENTED，人工 APPROVED 后才合并 |
| [Infection #3549](https://github.com/infection/infection/pull/3549) | bot 找到整数边界、覆盖短路与鉴别测试缺口；随后进入正常的人类多轮 review |
| [CoreOS #1775](https://github.com/coreos/coreos-installer/pull/1775) | bot APPROVED 只是附加意见，人类另行审批 |
| [OpenStock #183](https://github.com/Open-Dev-Society/OpenStock/pull/183) | 有效意见被修复；不符合产品语义的建议经作者解释后由 bot 撤回，最终由人合并 |

OpenClaw 的 ClawSweeper 也是 advisory，但它是另一套自建 bot，不能作为 CodeRabbit 配置的直接证据。

## 6. 验收与度量

实施后的验收不看「CodeRabbit 是否满意」，而看：

- bot 不出结果时，确定性 CI 与人工合并路径仍正常工作；
- bot 出现任意 actionable 文案时，不改变 spec/ameba 的触发与结论；
- 对有效意见有修复测试，对驳回意见有可追踪理由；
- 不再存在为迟到 review 自动 rerun 的补偿机制；
- `.github/`、凭据、认证授权与 fork PR 的现有安全约束没有放宽。

运行一段时间后按有效缺陷、误报、重复意见和实际修复评估 quiet 与路径规则；
不以 actionable=0、thread 全 resolved 或 bot approve 比例作为质量指标。

## 7. 裁决记录与实施边界

Maintainer 于 2026-11-29 接受设计，Q1–Q3 均为 A，并授权立即按独立小修开工。
范围仅含 CodeRabbit 配置、CI 解耦、删除 review 专用门闸与测试、流程文档同步、分支保护回读。

- 删除 `await-review` 与迟到 rerun，CI 与 review 并行。
- `required_conversation_resolution=true` 不变。
- 保留 spec×3、ameba、verify、docs、独立核验、人工安全审查与其他分支保护设置。
- 不改产品运行时行为，不扩张到 #313/#315 的 Evidence、Automation 或租约模型。
- 分支保护由 Maintainer 执行修改并回读；PR 合入不等于网页设置已经变更。
