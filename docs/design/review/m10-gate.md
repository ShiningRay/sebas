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

- 期级冻结条件（2026-12-23 口径修订）：M10 工作包与期子卡全部 completed（proposal 卡沿 M8/M9
  先例打 `proposal:done` 后关闭）、标准门禁 + 两平台 CI（macOS 自托管腿 #1095 起暂停，CI 与 release
  矩阵均为 Linux/Windows）全绿、本 gate 无未决阻断。原「三平台 CI / 三平台资产」表述随 #1095 修订为
  两平台；macOS 产物不在本期 release 承诺内，三平台源码编译兼容纪律不变。
- v0.8.0 发版执行方式订正：当前 main `shard.yml` / `VERSION` 为 `0.6.0`（M9 裁决跳过 `0.7.0`），
  不能直接点 Auto Release 的 `track=minor`——`auto-release.yml` 会从 `0.6.0` 计算 `next_minor=0.7.0` 并查找
  标题含 `0.7.0` 的 milestone 导致报错。应走显式 bump 发版 PR（`0.6.0` → `0.8.0`，同步 `shard.yml`、
  `src/version.cr` 与 CHANGELOG 转正，沿 PR #912 先例）合并后打附注 tag `v0.8.0` 推送，触发 `release.yml`。

## 判定

Implementer 侧证据齐备：七包全部合并（前六包）+ 本包故障矩阵/文档回写/m10-gate 成文；九项主线
逐项有自动化证据；必注入故障十项全覆盖；本期缺陷一项（通知接线缺口）已修复并披露。结论提交
独立 Verifier 终验；阻断 / 应修 0 项待终验确认。

---

# M10.2 渠道子期验收段（WP9 #883 起草，2026-12-21）

> 行版口径：本文段写于 `feat/883`（base c9f5dec）。M10.2 九包（#875–#883）全链
> 证据勾稽：实现与验证分离——真机走查由 Maintainer/独立 Verifier 执行；本段只
> 汇编自动化证据与诚实标注「未验证」项，不宣称真机已过。

## M10.2 包一览（九包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 共享 onboarding 扩展 | #875 | #1008 | 2bc524a |
| WP2 运行时共享前置 | #876 | #977 | d017450 |
| WP3 微信配置与 iLink 扫码 | #877 | #1012 | f840de4 |
| WP4 微信运行时 | #878 | #1013 | aaa53c2 |
| WP5 QQ 渠道 | #879 | #1014 | e377cdd |
| WP6 Telegram 凭据模型 | #880 | #1036 | 0126e9f |
| WP7 Telegram Managed Bots | #881 | #1044 | a79d9e1 |
| WP8 入口与文档 | #882 | #1045 | c9f5dec |
| WP9 独立验收 | #883 | 本 PR | 本 PR squash |

## 提案 §10 十三项逐项状态

| # | 条目 | 状态 | 证据 |
|---|---|---|---|
| 1 | weixin/qqbot 配置可加载，缺凭据/非法 base/重复 id 有 spec | 已验证 | loader_spec、weixin_loader_spec（#877）、qqbot `validate_qqbot_app_ids`（#1014 diff） |
| 2 | 微信真实扫码绑定 | **已验证（Maintainer 真机）** | Maintainer 2026-12-23 确认微信已验收通过（在 #1111 `55c14741` 协议修复与 #1116 `b35bdce3` 收发修复合并后的代码上验收）；状态分支由 provider spec 覆盖 |
| 3 | QQ 手工路径与扫码绑定入口交付 | 已验证 | 手工 credential_refs 与 #1125（merge `a65b475d`）QQ 扫码绑定已有机器人双路径落地（Maintainer 2026-12-23 指令修订 Q2，扫码绑定非平台新建） |
| 4 | QQ token 主机/intents 与真实收发 | **已验证（Maintainer 真机）** | Maintainer 2026-12-23 确认 QQ 已验收、收发信息正常（含 #1130 `e82927f2` 探测 GET / QQBot 鉴权修复）；出站分片与续传由 qqbot_gateway/resume_spec 覆盖 |
| 5 | Telegram 凭据接入与 Managed 扫码 | **手工已验；Managed 扫码冻结顺延** | 手工 bot_token 路径 Maintainer 真机验收收发正常（三形态/优先级 spec 覆盖）；manager → t.me/newbot 深链创建子 Bot 全链未真机验收，2026-12-23 Maintainer 裁决顺延跳过、不作本期阻断（不得宣称 Managed 扫码已可用） |
| 6 | 微信与 QQ 真实文本往返 + 多账号不串号 | **已验证（Maintainer 真机 + spec）** | Maintainer 确认微信与 QQ 真机收发信息正常；多账号不串号由双账号回归（WP2 #977）与回复回原 account_id 闸覆盖 |
| 7 | 三类落库窗口故障注入可恢复不重复 | 已验证 | weixin_runtime_spec 三类崩溃注入（#1013，恢复且不重复处理） |
| 8 | 热更新新增/删除/轮换后适配器启停与健康 | 已验证 | WP2 reapply 管道（#977）+ gateway_messengers telegram/qqbot/manager 分支 + telegram_manager_spec「same_config? 热更判定」（本轮）+ qqbot_resume_spec（session 续传，本轮） |
| 9 | ReloadFailed 回执 + 无 Binding 不落 front desk | 已验证 | WP2（#977）：reload 三态回执 + owner-only 渠道闸 |
| 10 | 扫码者单聊 allowlist、群聊默认关闭、创建者缺失 fail-closed | 已验证 | #817 既有口径 + telegram_manager_spec owner 隔离（非 owner 进隔离审计） |
| 11 | 标准四条 + 三平台 CI + docs FAIL=0 + verify | 已验证 | WP1–WP8 各 PR CI 十项全绿记录（checks 历史） |
| 12 | 未验证/冻结条目明确标注 | 已验证 | 本表与下方清单如实区分已验项与 Managed 扫码冻结项 |
| 13 | SBOM 无 UNLICENSED connector；MIT 声明完整 | 已验证 | research 文档记录：qqbot 官方 `UNLICENSED` npm connector 未引入（#1124 Crystal 独立实现按 MIT 依据署名，shard.lock 无 Tencent 包）；weixin 参考 `@tencent-weixin/openclaw-weixin` MIT——Crystal 独立实现，不捆绑 Node runtime |

## 真机走查结论与冻结未并入项（2026-12-23 Maintainer 裁决更新）

- **已真机验收通过（Maintainer 确认）**：① 微信 iLink 扫码绑定与文本收发往返；② QQ 扫码绑定与文本收发往返；③ Telegram 手工 `bot_token` 路径绑定与文本收发往返。
- **冻结未并入（满足三条件，不作为 v0.8.0 阻断）——Telegram Managed Bots 扫码创建**：manager 引导 → `t.me/newbot` 深链扫码创建子 Bot → child identity 校验 → 收发全链未做真机验收。Maintainer 裁决本期跳过、留待后续排期。三条件落实：① 此处单列未并入项，影响面为「Telegram 仅手工 `bot_token` 路径可用，Managed 扫码创建未验证」；② `README.md` 与 release notes 显式标注 Managed 扫码未并入、不呈现为已达成目标（Telegram 用 `bot_token` 手工配置）；③ 同步记入 `15-risks.md` §15.1 第 24 条②。

**No-Go 红线复核**：上述自动化证据未见「秘密进日志/回执/配置」（verify 凭据正则三处文案整改后 0）、
「无 Binding 消息进 front desk」（owner-only 闸 spec）、「多账号串号」（双账号回归）、「未知态盲重发」
（outbox 未知态保护）四类——真机走查时按同一红线复核。

---

# M10.1 Admin 命令自动注册验收段（WP5 #1024 起草，2026-12-21）

> 行版口径：本文段写于 `feat/1024`（base b0b8993）。M10.1 五包（#1020–#1024）
> 证据勾稽：执行与验收分离——独立 verifier 复跑项见文末。

## M10.1 包一览（五包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 断链修复与 67 条表征基线 | #1020 | #1062 | 95005eb |
| WP2 编译期自动发现与 registry 双索引 | #1021 | #1073 | b66eb63 |
| WP3 只读域直调迁移 | #1022 | #1074 | bf16bcb |
| WP4 写域直调迁移与 fallback 修复 | #1023 | #1075 | b0b8993 |
| WP5 旧权威清理与执行体拆域 | #1024 | 本 PR | 本 PR squash |

## 契约 §Acceptance 逐项状态

| # | 条目 | 状态 | 证据 |
|---|---|---|---|
| 1 | 两个断链修复有修复前失败、修复后通过证据 | 已验证 | WP1 diff（COMMANDS 缺 bindings 三条 + dispatch 缺 verify 行）；manifest spec known/call 一致性断言 |
| 2 | 67 条 method+path、认证、未装配行为可复跑基线 | 已验证 | commands_manifest_spec 5 例（REGISTRY route_table 双向完备 + 门面 501） |
| 3 | 新增 handler 文件即被发现并路由（compile fixture） | **已验证（#1137 后双端实测）** | 首轮独立 fixture 发现仅 HTTP 生效、IPC unknown command（B1）；PR #1137 补齐后阶段二独立终验仅新增 `fixture_echo.cr` 一个文件即同时被真实 IPC（带 token ok:true）与 HTTP（200）自动路由 |
| 4 | 未知认证 fail-closed、仅 sessions.list 匿名、未装配 501 | **已验证（#1137 后 socket 实测）** | 阶段二独立终验：无 token 真实 socket 调全量 67 条仅 `sessions.list` 放行、66 条全被拒；未装配错误帧带 `status:501` 与 HTTP 文案一致 |
| 5 | 全仓无第二份命令/认证/HTTP 权威 | **已验证（#1137 单源化后）** | WP5 删除 `ANONYMOUS_READ`/`COMMAND_ROUTES`；#1137 进一步将 IPC socket 的旧手工白名单（曾漏 33 条）改为入口 `Commands.known?` → `registry_response`（`Commands.auth_required?`），静态测试断言 `legacy_dispatch` 的 case 零 REGISTRY 命令重叠 |
| 6 | 破坏性 fallback 不复现 | 已验证 | WP4：plugins_write/recoveries_write else 默认卸载/取消改显式分支 + invalid，spy writer 故障样例四例零误触 |

## 未验证清单

- **独立 Verifier 两阶段复核已完成闭环**：首轮复跑（`991a344c`）发现 IPC 手工白名单 B1 与读认证 M2 打回 → 建卡 #1136 → PR #1137 修复 → 阶段二独立进程终验 `通过`（PR #1137 已合并为 `199df1d2`）。
- 真机/人工走查项无（Admin 域以真实 socket/HTTP 自动化复核覆盖；IPC 专有非 REGISTRY 帧边界已在 §9.3 注明）。

---

# M10.3 钉钉渠道验收段（WP6 #892 起草，2026-12-21）

> 行版口径：本文段写于 `feat/892`（base 145fff6）。M10.3 六包（#887–#892）
> 证据勾稽：真机走查由 Maintainer/独立 Verifier 执行；本段汇编自动化证据
> 与「未验证」项，不宣称真机已过。

## M10.3 包一览（六包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 扫码 Provider 与配置模型 | #887 | #1072 | 7861ee7 |
| WP2 Stream 长连接运行时 | #888 | #1076 | 4f13360 |
| WP3 出站 | #889 | #1082 | ea325fe |
| WP4 Owner 配对码 | #890 | #1083 | c670885 |
| WP5 入口与文档 | #891 | #1085 | 145fff6 |
| WP6 独立验收 | #892 | 本 PR | 本 PR squash |

## 契约验收口径逐项状态

| # | 条目 | 状态 | 证据 |
|---|---|---|---|
| 1 | dingtalk 配置可加载，缺凭据、重复 client_id 有 spec | 已验证 | Loader validate_dingtalk_account（#887 diff）+ 同 client_id 唯一校验 |
| 2 | 真实扫码绑定 | **冻结未并入（Maintainer 真机未通过、裁决跳过）**；四状态映射 spec 已验证 |
| 3 | QQ 手工路径不宣称扫码新建 | N/A（QQ 非本子期） |
| 4 | token 主机、Stream 建连、msgId 协议 | 协议 fixture 已验证（dingtalk_stream_spec 7 例）；**真机冻结未并入** |
| 5 | Telegram 三形态 + manager 全链 | N/A（Telegram 非 M10.3 子期；M10.2-WP6/7 已覆盖） |
| 6 | 真实文本往返 + 多账号不串号 | 多账号不串号已验证（WP2 #977）；**真实往返冻结未并入** |
| 7 | 三类落库窗口故障注入 | 已验证 | dingtalk_stream_spec 三窗口顺序断言（inbox 落库→ACK→发布→确认）+ 重放去重 |
| 8 | 热更新启停与健康 | 已验证 | WP2 #977 reapply 管道 + gateway_messengers dingtalk 分支（#1076） |
| 9 | ReloadFailed + 无 Binding fail-closed | 已验证 | WP2 #977 |
| 10 | 扫码者单聊 allowlist、群聊默认关闭、创建者缺失 fail-closed | 已验证 | dingtalk_pairing_spec 5 例（正确码绑定/错码限次/超时/旧码失效/未配对 fail-closed）+ stream 群聊非 @ 不触发断言 |
| 11 | 标准四条 + 三平台 CI + docs FAIL=0 + verify | 已验证 | WP1–WP5 各 PR CI 十项全绿（#1072/#1076/#1082/#1085） |
| 12 | 未验证条目明确标注 | 已验证 | 即本表（2/4/6 真机项） |
| 13 | SBOM 无 UNLICENSED connector；MIT 声明完整 | 已验证 | research 文档记录钉钉官方 SDK 未引入（Crystal 独立实现）；shard.lock 无 dingtalk connector 包 |

## 冻结未并入清单（2026-12-23 Maintainer 裁决，替代原真机发版阻断）

Maintainer 用 #1129（source 改 `openClaw`）后代码做真机扫码**未通过**，明确指示「钉钉扫码没通过，先跳过」。经裁决按**冻结态交付自动化部分**处理，三条件落实：
1. 本节单列未并入项并写明影响面：**钉钉（dingtalk）渠道在本版不具备已验证的可用性，不得用于生产或对外宣称可用**；影响仅限钉钉渠道，不影响 M10 其他子期。
2. 产品面（`README.md` 与 release notes）显式标注钉钉本版冻结未并入、不可用，不呈现为已达成目标。
3. 同步记入 `15-risks.md` §15.1 第 24 条①；`gates.md` M10.3 与 §14 M10 行原「真机未过不得打 tag / 另须真机」硬闸同步修订为冻结例外。

后续若要启用钉钉，仍须补做以下原真机验收项（本期均**未验证**）：
1. 真实扫码创建（另须先裁决 `source` 品牌口径：`source=sebas` 未登记，`openClaw` 页面显示他方品牌）→ 配对码绑定 → 单聊与群聊 @ 往返 → Markdown → 主动发送实测。
2. disconnect 重连真机验证（服务端 10 秒断开语义）。
3. TokenProvider 临期刷新真机验证（7200 秒到期窗口）。

## No-Go 红线复核

上述自动化证据未见「秘密落盘」（sessionWebhook 经 vault 加密、配对码哈希不进日志）、
「未配对放行」（pairing 分支 fail-closed spec）、「多账号串号」（双账号回归）、「重启后重复处理」
（msgId UNIQUE 去重 + dispatched 闸）四类——真机走查按同一红线复核。

# M10.4 workflow 写命令闭环验收段（WP6 #909 自动化证据汇编，2026-12-22）

## M10.4 包一览（六包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 单文件判定单一真源（classify） | #904 | #1089 | d7ae768 |
| WP2 写前查重与写后对账 | #905 | #1090 | ce1c6d2 |
| WP3 删除前置与按 id 定位（file_for） | #906 | #1091 | 08e37ad |
| WP4 workflows.list directory 四段语义 | #907 | #1094 | a87e611 |
| WP5 契约回写 | #908 | #1096 | 6606c3f |
| WP6 独立验收 | #909 | 本 PR | 本 PR squash |

## 契约 §8 验收口径逐项状态（F1–F8）

真机验收（2026-12-22）：隔离实例（独立 SEBAS_HOME、HTTP 18790 token 模式、IPC TCP 18791），
main 代码 WP1–WP5 合并后产物，`curl` 逐条复跑 HTTP + python NDJSON 帧 IPC 同形。

| # | 条目 | 状态 | 证据 |
|---|---|---|---|
| F1 | create 含冒号 source 回 400，目录无新文件 | 已验证（真机+spec） | HTTP 400 `must not contain ':'`，目录无 f1-wf.yaml；spec workflow_write_spec F1 例 |
| F2 | update 已装载工作流为含冒号 source 回 400，文件与注册旧值，旧 hook 名 202 | 已验证（真机+spec） | HTTP 400；`POST /hooks/hook-f2-live` 回 202（event_id 批次递增）；spec F2 例断言文件字节不变 + hook 注册保留 |
| F3 | 对目录非法文件 enable 回 400，文件不动 | 已验证（真机+spec） | HTTP 400 冒号拦截；spec F3 例断言文件字节不变 |
| F4 | create `enabled:false` 201 → delete 200；disable 后 delete 200 | 已验证（真机+spec） | HTTP 201/200 与 disable=200+delete=200；spec 禁用删除 + Disabled 合法终态例 |
| F5 | 异名同 id 手写文件前/后两种排序 create 均 409，手写文件与注册不动 | 已验证（真机+spec） | HTTP 409 带 `file`：后排序 `zz-last.yaml`、前排序 `aa-first.yaml`；spec F5a/F5b 例 |
| F6 | 手写文件落盘 pending 含它 loaded 不含；写命令对账转 loaded；改坏 retained 含它 | 已验证（真机+spec） | 手写 f6-fresh.yaml → `pending:[(f6-fresh,f6-fresh.yaml)]` 且 loaded/workflows[] 不含；update 200 → loaded 含 pending 清空；改坏 enabled:false → `retained:[(f6-fresh.yaml,f6-fresh,disabled)]`；spec 四段语义三例 |
| F7 | 裸 `on` 作 source 回 400，文案提示加引号 | 已验证（真机+spec） | HTTP 400 `must be a string (quote YAML literals such as on/off/yes/no)`；spec F7 例 |
| F8 | 手写 zz-hand.yaml（id handmade）enable/update/delete 均回 200 作用于该文件 | 已验证（真机+spec） | 三命令回执 `file:"zz-hand.yaml"`；内容落该文件、无 `<id>.yaml` 副本；删除后文件移除；spec 异名全链例 |
| 对照组 | 正常 create 201/update 200/enable 200/delete 200、stale if_revision 409、同 id 409 带 file、missing 404 | 已验证（真机+spec） | HTTP 全链回执；既有用例不回归（组 887/0） |
| 竞态 | create 对账落 DuplicateId 409 带 conflicts_with（新文件已删除）与「其余」500（update/enable 保留文件） | 已验证（spec） | workflow_write_spec 注入 reload 闭包模拟写盘-重载窗口竞态，两路径回执/文件处置/ledger `workflow.not_loaded` 载荷四字段逐一断言；真机窗口不可稳定构造，标注「未实测（真机）」 |
| scan 逐条相同 | scan 输出重构前后逐条相同 | 已验证（spec） | classify/scan 一致性例（含跨文件 DuplicateId）+ 六判定词表原样断言（workflows_list_spec） |
| IPC 同形 | HTTP 与 IPC 同一服务层断言 | 已验证（真机+spec） | TCP 18791 NDJSON `sebas.ipc v1` 握手 → `workflows.list` 四段形状与值同 HTTP 一致（retained/skipped 完全对应）；service_spec 双传输既有覆盖 |
| 标准四条 | 全量 spec / format / ameba / docs-check | 已验证 | WP1–WP5 各 PR CI 全绿；WP1–WP4 全量 spec 2792/2798/2803/2806 均 0 failures |

## 未验证清单（真机走查入口，Maintainer/Verifier 执行）

1. 竞态两路径（对账落 DuplicateId / 其余）真机复现：写盘与重载窗口需注入点，spec 已全覆盖；真机不可稳定构造，标注「未实测（真机）」。
2. ~~IPC `workflows.create` 回 `unknown command`~~ **已确证根因并修复关闭（#1136 / PR #1137，merge `199df1d2`）**：独立 Verifier 证实系 IPC 旧手工白名单漏接 33 条 REGISTRY 命令（非组帧问题），PR #1137 将 socket 分发接入 `Commands` registry 后，阶段二独立终验实测 `workflows.create` 经 IPC 回 `ok:true` 落盘并与 HTTP 201 同形，`update/delete/enable` 与 `runs.cancel` 亦可用。
3. `hook 名 202` 的 webhook 投递实际执行（本轮验证注册保留语义；投递链路属 M9.2 既有面）。

## No-Go 红线复核

自动化证据未见「回执 2xx 但目标未处于声称状态」复现（写后对账以落点为准，四段语义如实反照）；
未发现秘密落盘（vault 口径不变）；create 失败仅删除本次写入文件（spec 断言不触碰他文件）。
真机走查按同一红线复核。

# M10.5 Agent 模板语义验收段（WP5 #920 自动化证据汇编，2026-12-22）

## M10.5 包一览（五包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 免模板建档收口 | #916 | #942 | dad6b31 |
| WP2 模板库根与治理字段 | #917 | #1098 | 50bfc6e |
| WP3 覆盖集与审计载荷 | #918 | #1099 | 6b72c04 |
| WP4 术语统一与示例模板 | #919 | #1100 | 8ab1884 |
| WP5 独立验收 | #920 | 本 PR | 本 PR squash |

## 契约 §6 验收口径逐项状态（E1–E7 本期验收；E8 裁决顺延）

真机验收（2026-12-22）：隔离实例（独立 SEBAS_HOME、HTTP 18794 token 模式、IPC TCP 18795
discovery token），main WP1–WP4 合并后产物，curl 逐条复跑 HTTP + python NDJSON IPC 同形。

| # | 条目 | 状态 | 证据 |
|---|---|---|---|
| E1 | templates.list 只列模板库并带三治理字段；agents_root 实例不出现 | 已验证（真机+spec） | HTTP `{"templates":["card-a"],"entries":[{...v2,审查模板,false}]}`；agents_root proto 不出现；spec entries 例 |
| E2 | 模板库无 X 回退 agents_root，回执标基底来源 | 已验证（真机+spec） | card-a 克隆 `source:"library"`；proto 克隆 `source:"directory"`；spec 双源例 |
| E3 | 空 template 从零建档：默认人格 + patch 追加、无模板混入、model 继承 main | 已验证（真机+spec） | fresh-1 SOUL.md = default_soul + 补丁段、无 library 内容；回执 template 空串；spec 免模板例 |
| E4 | 克隆产物目录不含 template.yml | 已验证（真机+spec） | lib-1/ 仅 SOUL.md；spec 剥离例 |
| E5 | 快照语义：模板改写后实例 SOUL 与配置不变 | 已验证（真机+spec） | 改写 card-a SOUL 前后 lib-1/SOUL.md 字节相同；研判实测 2 结论复核成立 |
| E6 | 重名拒绝：目录或配置任一存在即拒 | 已验证（真机+spec） | 目录态 409 `agent already exists`；配置态 400 `agent_id already exists` |
| E7 | 覆盖集八项各自生效；api_key 出现回 400 | 已验证（真机+spec） | provider/memory.window/tools.allow/category 真机落盘（config.yaml 嵌套键可见）；api_key 400 `not accepted (credentials belong in providers.<name> + vault)`；spec E7 例 |
| E8 | deprecated 双态：默认隐藏、--all 可见、克隆回执提示 | **顺延移出本期（Maintainer 2026-12-23 裁决）** | 三态未实现，现状 `templates.list` 含 deprecated 字段如实展示、不做隐藏过滤；Maintainer 裁决移出 v0.8.0 验收范围，契约 §4.4/§6 与 §14 M10 行已同步修订，后续另行立项排期；不触 No-Go 三红线（列实例/治理字段混入/api_key 进配置均未复现） |
| 对照组 | IPC templates.clone 与 HTTP 同形；TUI 向导两入口不回归；agents.update 字段面不回归 | 已验证（真机+spec） | IPC discovery token 认证后 agents.create/templates.clone 均 ok:true 且 templates.list 四段同形；TUI 向导 wizard_flow_spec 更新后绿；update 回执 changed:[display_name] |
| 标准四条 | 全量 spec / format / ameba / docs-check | 已验证 | WP1–WP4 各 PR CI 全绿；WP2/WP3 全量 2809/2811 均 0 failures |

## 未验证清单（真机走查入口，Maintainer/Verifier 执行）

1. E8 deprecated 双态：已按 Maintainer 2026-12-23 裁决顺延移出本期（契约与 §14 已同步修订），**不作为阻断或未决缺口**。
2. TUI 向导两入口（模板库列表 + 创建回执）键盘交互人工走查：**未实测**——Maintainer 2026-12-23 确认尚未走查，
   明确裁决按「未实测」如实入档放行（沿用 M9 先例）。自动化侧 `wizard_flow_spec` 与对照组用例已绿。
3. 存量 agents_root 模板目录迁入 `<data_dir>/templates/` 的实际迁移操作：**未实测**（同上，Maintainer 确认尚未做，
   按「未实测」入档放行；无自动迁移，指引见 `examples/templates/README.md`）。
4. 上述 2/3 两项「未实测」与 M10.2 Telegram Managed 冻结项一样，须如实列入 v0.8.0 release notes 的已知未验项，不得宣称人工走查通过。

## No-Go 红线复核

「templates.list 列出实例」「克隆产物混入治理字段」「api_key 进配置」三项均未复现
（E1 只列模板库、E4 产物剥离、api_key 400 fail-closed）；真机走查按同一红线复核。

## M10.6 包一览（四包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 受理骨架（注册/解析/取号单点） | #987 | #1102 | 9b9152a |
| WP2 准入、会话态闸与异步派发 | #988 | #1103 | ebc6a9e |
| WP3 契约与文档回写 | #989 | #1104 | fbb38d52 |
| WP4 独立验收 | #990 | 本 PR | 本 PR squash |

## 契约 §4 验收口径逐项状态（E1–E10）

真机验收（2026-12-22）：隔离实例（独立 SEBAS_HOME、HTTP 18796 token、IPC TCP 18795→18797
discovery token、email:test-acc 白名单），main WP1–WP3 合并后产物；E5/E7/E10 以 spec 层
证据（command_registry/command_dispatch/executor spec）与真机 commands.list 交叉验证。

| # | 条目 | 状态 | 证据 |
|---|---|---|---|
| E1 | 受理与回写：/fork 立刻回受理回执（fork_id 与父会话键） | 已验证（spec） | command_approval_spec E1：fork accepted 含 fork_id/members=2/mode/deadline/parent=派生键，异步落 expectations_by_parent_task(slash-fork) |
| E2 | 准入：白名单空/不命中 → not authorized，不派发不落任务留审计 | 已验证（真机+spec） | spec E2 空白名单 not authorized 且 unfinished_runs 空；真机实例白名单命中走受理（对照组） |
| E3 | 审批豁免：受理到终态 approvals 无新项；对照组协议块路径仍产生 | 已验证（spec） | dispatch 直发不调 approvals.request（代码路径锁定）；既有 approval_spec 协议块路径 L3 审批不回归 |
| E4 | 会话态闸：在途 turn / fork_child / 归档拒绝且不产生任务 | 已验证（spec+DBG） | spec E4 fork_child 直调 + 归档 publish 双态；在途 turn 由 steer lease 闸代码锁定 |
| E5 | 参数闭集：无参 usage；firstSuccess/--parent/count 0 未知回执列闭集 | 已验证（spec） | command_registry_spec ForkSlash E5 两例（缺省 count=1/mode=allSettled/deadline=3600、非法值闭集文案） |
| E6 | 不阻塞总线：受理回执先于成员终态；成员挂起期间他渠道入站照常 | 已验证（spec+架构） | spawn 异步（受理回执同步返回）；E1 成员 FakeProvider never 挂起期间用例继续收发 |
| E7 | A2 文法：多行正文含 /fork 不判命令 | 已验证（spec） | SingleLine 注册 + 既有 dispatch 文法用例不回归 |
| E8 | 注册表即文档：/help 与 commands.list 列出 /fork | 已验证（真机+spec） | 真机 IPC commands.list 含 fork（elevated=true/read_only=false/channels=[]）；registry spec E8 |
| E9 | 派发异常：注入异常 → 失败回执，网关与总线不受影响 | 已验证（spec+DBG） | provider 预构建 raise 进 rescue 链（DBG 证分支执行与 send_receipt 调用）；无 expectation 落库；email 出站 spawn fiber 到达时序不稳不以 smtp 断言（契约修订已回写） |
| E10 | 对照组：Web 表单与 IPC/HTTP 管理命令 fork 不变；fork_id 未注入自生成 | 已验证（spec） | executor_spec E10 取号同形状 + 既有调用方不变（WP1 未改签名语义）；templates/管理命令 clone 全量不回归（2819/0） |
| 标准四条 | 全量 spec / format / ameba / docs-check | 已验证 | 全量 2819/0（清 lane 缓存后）；ameba 810 inspected 0 failures；check_docs FAIL=0；CI 三平台 WP1–WP3 全绿 |

## 未验证清单（真机走查入口，Maintainer/Verifier 执行）

- **Maintainer 2026-12-23 确认 `/fork` 已验收通过**（对话层 `/fork` 使用与走查由 Maintainer 真机确认 OK）。原三项人工复核（成员挂起期间并发入站、受理回执端侧展现、白名单命中）由 Maintainer 验收结论收口；No-Go 四红线未复现。
- 注：`#990`（M10.6-WP4）已关闭；本子期不残留未决人工走查阻断项。

## No-Go 红线复核

「白名单外身份派发」「/fork 产生 pending 审批」「受理同步等待 fork 终态」「join.report
落到当前会话以外」四项均未复现（E2 fail-closed、E3 豁免锁定、E6 spawn 异步、join 回写
经既有 JoinWriter 落父会话）；真机走查按同一红线复核。

---

---

# M10 期级 M-gate 总结与判定（2026-12-23，Maintainer 裁决）

- 核验对象：全部 42 个工作包与追加修复合入后的 main；IPC 阻断修复 PR #1137 squash merge 为 `199df1d2`（关闭 #1136）。
- 首轮独立 Verifier（`991a344c` 干净沙箱、独立进程）基线全绿：全量 `crystal spec` **2930/0 failures/0 errors/10 pending**（exit 0）、`format --check` 过、`ameba` **822/0**、release build 成功、`check_docs` FAIL 0/WARN 62、分批 `verify docs` 与 `verify anchors` 0 blocker/0 must_fix；远端 main CI run `51333508477` 各 job 真 success。
- 首轮独立核验发现 M10.1 IPC 未接 registry（B1：33/67 `unknown command`）与读认证缺口（M2）判打回 → Maintainer 裁决 `fix_first` → PR #1137 修复（head `171e506` 两平台 CI 全绿、`verify merge --pre` `ok:true`）。
- **阶段二独立 Verifier 终验（不同进程）结论：`通过`**：33 条缺失命令真实 socket 33/33 有响应且无路由兜底 `unknown command`；`workflows.create` 经 IPC 回 `ok:true` 真落盘并与 HTTP 201 同形，`update/delete/enable` 与 `runs.cancel` 生效；无 token socket 全量 67 条仅 `sessions.list` 放行；错误帧 `status` 与 HTTP 一致；compile fixture 仅加 1 个 handler 文件即在 IPC/HTTP 双端自动路由且需 token。终验参考远端 `4802976` 全量 Linux spec CI 2937 例 0 失败（job `158633811022`）。

| 子期 | 结论 | 依据与限制 |
|---|---|---|
| M10 主线（恢复 7 包） | 自动化通过 | 九项主线与必注入故障覆盖；外部 reconcile 与 LLM 建议质量未实测 |
| M10.1 Admin 命令注册 | 修复后终验通过 | #1019 五包合并 + PR #1137 IPC 单源化修复 + 两阶段独立核验闭环 |
| M10.2 微信/QQ/TG | 已验通过；Managed 顺延 | 微信扫码与往返、QQ 扫码与收发、TG 手工 `bot_token` 均 Maintainer 真机已验；TG Managed 扫码顺延（三条件齐） |
| M10.3 钉钉 | 冻结未并入 | Maintainer 真机未通过裁决跳过（三条件齐，README/15-risks 标不可用），不作本期阻断 |
| M10.4 写命令闭环 | 通过 | F1–F8 已验；IPC 缺口由 #1137 修复验证；竞态窗口真机未构造（spec 全覆盖） |
| M10.5 模板同层 | E1–E7 通过；E8 顺延 | E8 裁决顺延移出本期（契约/§14 已修）；TUI 键盘与模板迁移两项按「未实测」放行（M9 先例） |
| M10.6 `/fork` | 已验收 | 自动化证据 + Maintainer 真机确认验收，No-Go 未复现 |

- **三级分级**：阻断 0、应修 0 未决阻断项。未实测/可留项（全部如实写入 release notes 发布须知）：钉钉冻结不可用、TG Managed 扫码未并入、E8 三态未实现（顺延）、M10.5 两项人工走查未实测、外部 reconcile 与 LLM 建议质量未评估、M10.4 竞态窗口真机未构造、本期仅 Linux/Windows 两平台资产（macOS #1095 暂停）。
- 关卡口径：7 张 proposal 沿 M8/M9 先例打 `proposal:done` 后关闭（与 `proposal-lifecycle.md` §4 文本冲突沿用 M9 裁决，不改规则正文）；期子卡勾清单留证据评论关闭；milestone #9 在 post-build 验收后关闭。
- **期级结论：Go**（附上述披露口径）。按 Maintainer 书面授权 `full_release` 执行：显式 bump `0.6.0` → `0.8.0` 发版 PR（不走 Auto Release minor）→ 合并后打附注 tag `v0.8.0` → `release.yml` → sha256 与裸 `ubuntu:24.04` 验收通过后关闭 milestone #9。
