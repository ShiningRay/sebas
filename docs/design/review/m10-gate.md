# M10 门禁记录（design.md §14 M10 勾稽 / unattended-recovery.md §13–§15）

> 期：M10 · v0.8.0（milestone order 10 / track main）。本文件由 M10-WP7（#835）按卡面交付物
> 起草，承载七包证据勾稽与 §15 九项验收主线对照；执行与验收分离——终验由独立 Verifier
> 进程复核，v0.8.0 发版裁决归 Maintainer（冻结口径见文末）。行版口径：本文写于 2026-12-20，
> `feat/835` 末包分支（base 6556ac1）。

## 门禁执行记录（2026-12-20，本机 Windows lane）

五项本机门禁在末包分支实跑：

| 门禁 | 结果 |
|---|---|
| 恢复域 spec（9 文件合跑：dispatcher 12 / notifier 3 / reconcile 5 / replan 4 / fault matrix 7 / view 6 / writer 6 / store 12 / dsl recovery 5） | 69 examples, 0 failures |
| 全量 spec（分离跑，含三平台 CI 复跑） | 2534 examples, 0 failures, 0 errors, 11 pending（WP6 基线 2526，本包增 8 例：故障矩阵 7 + DSL deadline 1） |
| ameba | 0 issues |
| `crystal tool format --check` | 通过 |
| `ruby tools/check_docs.rb` | FAIL 0（WARN 60 均为 docs/design/review 存档口径） |

`verify docs` / `verify anchors` 随 CI verify job 通过；CI 十项（spec×3 / ameba / verify / docs /
e2e static / changes / verifier / final-verdict）以本 PR checks 为准。

## 包一览（M10 主线七包）

| 工作包 | issue | PR | squash | 域内静态例数（节选） |
|---|---|---|---|---|
| WP1 结构化工具错误 | #829 | #911 | 98d7a49 | tool_result 10 |
| WP2 恢复裁决/持久状态/只读投影 | #830 | #921 | 644a3bb | decision 28、store 12、view 6、query 2 |
| WP3 安全动作自动恢复 | #831 | #943（#944 补合漏合用例） | 55dd390 | dispatcher 12、dsl recovery 5 |
| WP4 等待用户/通知/写命令 | #832 | #991 | 405acf7 | writer 6、notifier 3 |
| WP5 幂等写与结果对账 | #833 | #998 | 02085bc | reconcile 5（run_recovery 12 为 M5.1 前身域） |
| WP6 受控重计划与跨层 deadline | #834 | #1002 | 6556ac1 | replan 4 |
| WP7 故障注入/端到端/M-gate | #835 | 本 PR | 本 PR squash | fault matrix 7 |

## §15 九项验收主线勾稽

| # | 主线 | 证据（文件 → 用例） |
|---|---|---|
| 1 | 安全动作两次 transient 后第三次成功，中途重启不丢恢复计划 | dispatcher_spec「端到端：两次 transient 后第三次成功」+「重启持久：到期计划在重启后仍派发」；fault_matrix「主线①组合：两次 transient 中途重启续跑，第三次成功，谱系恰三」 |
| 2 | 永久 401 不做无效重试，凭据更新后可从原记录继续 | decision_spec「permanent → fail」+ writer_spec「resume：waiting_user 补凭据后派发 Attempt」；fault_matrix「主线②：401 needs_user 等待用户不进扫描，凭据更新后 resume 从原记录续跑」 |
| 3 | 未知效应不自动重复；applied / not_applied / unknown 三路径正确 | reconcile_spec 五例（applied 派发续跑 / not_applied 条件重试 / unknown→waiting_user / 无能力对照 / 键逐字稳定） |
| 4 | 原 Run、memo、账本与幂等作用域全 Attempt 可审计且稳定 | dispatcher_spec「端到端：…原审计完整；谱系 parent_id 连原 Run」+ run_replay_spec「replays into `<orig>:replay:<n>` and dedupes message.send」；fault_matrix「主线④：全 Attempt 审计连续」 |
| 5 | 扫描、崩溃恢复与手工操作并发时只有一个执行者 | store_spec「两个并发 claim 恰一成功」「claim 租约过期可回收」+ dispatcher_spec「认领后崩溃（租约过期）→ 重扫续派不双发」「Attempt 在途重复扫描不双发」「手工 replay 互斥」 |
| 6 | 预算耗尽进入 needs_attention，同因不重复通知 | decision_spec 次数/elapsed/deadline 三态耗尽例；notifier_spec「同因去重」；fault_matrix「主线⑥串联：预算耗尽转 needs_attention 通知恰一次，同因重发被去重」 |
| 7 | 等待用户不占执行 worker，恢复后权限与审批不变 | store_spec「等待用户不进 due_run_recoveries」；writer_spec resume/retry 语义闭集；fault_matrix「主线⑦：needs_attention 用户 retry 派发走同一工具面」+「主线②」扫描面断言 |
| 8 | 通知失败不改变目标或 Run 状态 | notifier_spec「Delivery 失败/抛异常只影响通知本身」 |
| 9 | 未标注存量工作流与 Provider 重试无回归 | dispatcher_spec「permanent / 未分类 / 未标注 replay：不落恢复记录」+「显式禁用恢复的 workflow 不落记录」；decision_spec Q7=C fail-closed 例；resilience_spec 七例全绿（改动面隔离：M10 未触 providers/resilience 与 #252 消费循环） |

## §13 必注入故障对照

| 必注入故障 | 证据 |
|---|---|
| 到期前强杀（重启） | store_spec「due 未到不可 claim」+ dispatcher_spec「重启持久」 |
| Attempt 创建前强杀（claim 后崩，租约过期） | dispatcher_spec「故障注入：认领后崩溃（租约过期）→ 重扫对账续派，不双发」 |
| Attempt 创建后未回写 | dispatcher_spec「故障注入：Attempt 在途重复扫描不双发…终局正确收口」 |
| 执行中强杀 | run_recovery_spec「执行中途强杀后重启：effectful 中断不自动重放」 |
| 结果落库前强杀（响应丢失，回执未落库窗口） | reconcile_spec「响应丢失：对账 applied → 记录证据并派发」 |
| 回执已落库窗口 | reconcile_spec message.send 诚实参考实现（memo done 键命中 → applied） |
| 双 worker 同扫 / 自动 vs 手工竞争 | store_spec 并发 claim 例 + dispatcher_spec 手工 replay 互斥 |
| 次数 / elapsed / deadline 分别耗尽 | decision_spec 三态例 + fault_matrix 主线⑥ |
| 通知渠道失败与重复通知 | notifier_spec 三例 + fault_matrix 主线⑥同因去重 |
| LLM 建议重复副作用 / 越权 / 新增 effectful | replan_spec parse 禁改键 + gate 三值闸例 |

## §14 兼容、安全与隐私勾稽

- 未标注动作/未知错误行为不变、Q7=C 唯一默认变化面：decision/dispatcher fail-closed 例（上表 9）。
- 管理写命令鉴权、写路径复用 lease/claim 与审计：writer_spec「写命令鉴权闭集」+ recoveries_query_spec
  HTTP 401 例；安全面汇总见 [10-security.md §10.6](../spec/10-security.md)。
- 脱敏三面（通知/投影/LLM 输入）：view_spec 脱敏闭集例 + fault_matrix「§14 脱敏钉子」。
- 本地假服务边界：外部 reconcile 未真机验证显式列入下方未实测节与 [15-risks.md §15.3](../spec/15-risks.md) 第 25 条。

## 本期发现并修复的缺陷（WP7 故障矩阵产出）

- **WP4 四类迁移通知接线缺口**：09 §9.2 契约（#832 合并口径）写明恢复通知覆盖 waiting_user、
  无法自动对账、预算耗尽、deadline 风险四类迁移；实现仅接前两类——`needs_attention` 进入迁移
  未传 `notify_reason`，`budget_exhausted` / `deadline_risk` 从未发出。WP7 主线⑥串联用例暴露后
  当包修复（`apply_decision` NeedsAttention 分支补接 `attention_reason`），CHANGELOG 披露，
  notifier 去重口径不变。非「删用例凑绿」：用例先红，修实现转绿。

## 未实测（诚实记录）

- 外部服务 reconcile 真机验证：三值对账与幂等键去重仅以本地假服务证明协议与恢复逻辑（§14 边界）；
  接入真实外部服务时须逐个真机验证后再声明自动恢复安全（15-risks §15.3 第 25 条）。
- 真实 LLM provider 的重计划建议：以脚本化 provider（FakeProvider/FmPromptProvider）证明 prompt
  构造、解析、三值闸与降级路径；真实模型的建议质量未评估（不影响确定性闸的安全语义）。
- 渠道真机项（微信/QQ/Telegram/钉钉扫码与往返）：归 M10.2 / M10.3 各自独立验收，不在本 gate 范围。
- v0.8.0 发布产物校验（sha256、裸容器 `sebas version`）：随发版流程执行，本 gate 不预支。

## 发版口径与裁决

- 冻结三条件：M10 全部 issue completed、标准五项 + 三平台 CI 全绿、本 gate 无未决阻断——前两者
  以本 PR 合并后 GitHub 状态为准；「M10 全部 issue completed」含子期 M10.2–M10.6 各包清零。
- v0.8.0 发版为 Maintainer 人工动作（minor 半自动：Actions `workflow_dispatch` 输入 `minor`），
  本文件不代行裁决；未实测项须进 release notes。

## 判定

Implementer 侧证据齐备：七包全部合并（前六包）+ 本包故障矩阵/文档回写/m10-gate 成文；九项主线
逐项有自动化证据；必注入故障十项全覆盖；本期缺陷一项（通知接线缺口）已修复并披露。结论提交
独立 Verifier 终验；阻断 / 应修 0 项待终验确认。
