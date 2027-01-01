# development-plan B.3 分册：M13 系列开工闸与 v0.11.0 发版（M13、M13.1–M13.6）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ 所属：[B.3 里程碑门禁](gates.md)（通用五项与 M10–M12 各子期仍在主册）｜ 下一节：[B.4](gate-results.md)
>
> 2027-01-01 为保持 gates.md 不超过 400 行，把 M13 系列各子期的开工闸段落原样迁到本分册；期级门禁口径、B.3 五项与 Go/No-Go 规则仍以主册为准。
> 本分册只记 M13 主期与各子期的 WP 边、跨期前置、order、硬约束与 No-Go 判据；证据归 `docs/design/review/m13-gate.md` 对应段。
> 段落按迁出顺序保留（M13.1、M13.2、M13、M13.3、M13.4、M13.5），新子期在末尾追加。

**M13.1 开工闸与 v0.11.0 发版（2026-12-26 追加）**：#1270→#1271→#1272，另 #1144→#1271、#1168→#1271（同改命令注册与 manifest 基线）。
全部前置为原生 blocked_by（期子卡 #1269 仅聚合）；order `[13, 1, n]` 排在 M13 主期后；active 主线仍为 M11，未过 active 闸不开工。
门禁为标准四条 + docs-check + verify docs/anchors，证据归 `m13-gate.md` M13.1 段。
硬约束：preview 零副作用且与真实首轮逐字节一致（含 `roster`/`inbound_drops`）；`sessions.context` 强制鉴权、不进 Agent 工具、日志无正文；
`observed` 仅内存不落盘且计 `dropped_count`；未实现 mode 显式拒绝不降级；trace 不改 `gate` 语义。
任一「preview 写状态/真封口」「匿名可读」「日志含正文」「静默降级」「trace 改 gate 结果」判 No-Go；#1272 未过不得打 v0.11.0 tag。
**M13.2 开工闸与 v0.11.0 发版（2026-12-26 追加）**：#1274→#1275→{#1276, #1277}→#1278，另 #1066/#1156/#1270 共同 →#1276（文件冲突前置）。
全部前置为原生 blocked_by（期子卡 #1273 仅聚合）；order `[13, 2, n]` 排在 M13.1 之后；active 主线仍为 M11，未过 active 闸不开工。
门禁为标准四条 + docs-check + verify docs/anchors，证据归 `m13-gate.md` M13.2 段（文件未建时由 WP5 按体例建立）。
硬约束：纯工具 workflow 零变化；缺省 `effectful` 不自动重放；同会话串行与终态封口同一临界区不串段；不占 Pool 不死锁；
工具面按 `tools.allow` 衰减且未知 agent 不回退 main；`report` 未配 `on: [done]` 不外发且回执幂等。
任一「缺省中断盲重放」「跨 run 串段」「Pool 满载死锁」「回退 main」「纯工具行为改变」「默认成功外发」判 No-Go；#1278 未过不得打 v0.11.0 tag。
**M13 开工闸与 v0.11.0 发版（2026-12-23 追加）**：#1141（WP1）→ #1142（WP2）→ #1143（WP3）→ #1144（WP4）→ #1145（WP5）。
四条前置均为原生 blocked_by；M13 的 order 为 `[13, 0, n]`，排在 M12 之后，不提前开工。
期级门禁采用 B.3 五项 + 标准四条 + docs-check + verify docs/anchors，证据归 `docs/design/review/m13-gate.md`。
硬约束：仅显式登记的用户级受管安装可更新；清单验签先于解析与下载；仅受监督 gateway 因排空请求退出 75，普通终止仍 0；
ready 前不接收入站；仅清单 `db.rollback_ok_to` 含旧版本才自动回退，不兼容或未知时停下告警；更新不注册为 Agent 工具或斜杠命令。
任一「schema 不兼容仍自动回退」「验签失败仍落 pending」「ready 前接收入站」「六类崩溃注入任一无限重启」复现判 No-Go。
M13-WP5 未过，不得打 v0.11.0 tag。
**M13.3 开工闸与 v0.11.0 发版（2026-12-26 追加）**：#1281（WP1）→ #1282（WP2）→ #1283（WP3）；
WP3 另有跨期文件冲突前置 #1057（M12.5-WP3，同改 src/agents/、src/admin/、src/platform/cli/）。
前置均为原生 blocked_by；M13.3 的 order 为 `[13, 3, n]`，排在 M13 主期、M13.1、M13.2 之后，不提前开工。
期级门禁采用 B.3 五项 + 标准四条 + docs-check + verify docs/anchors，证据归 `docs/design/review/m13-gate.md` 的 M13.3 段。
硬约束：无 `thinking` 配置时请求体逐字节不变；旁路不发 thinking 参数；跨厂商 fallback 不因 thinking 字段触发 400；
热更新按 turn 开始快照生效；Anthropic budget 型 thinking 联动 `max_tokens = max(4096, budget_tokens + 4096)`。
任一「缺省配置请求体变化」「旁路发出 thinking 字段」「跨厂商映射触发 400 并打断 fallback」「热更新影响进行中的 turn」「非法配置被接受」复现即 No-Go。
M13.3-WP3 未过，不得打 v0.11.0 tag。
**M13.4 开工闸与 v0.11.0 发版（2026-12-26 追加）**：#1291（WP1）→ #1292（WP2）→ #1293（WP3）→ #1294（WP4）；
WP1 另有跨期文件冲突前置 #1281 / #1272 / #1141 / #1154，WP4 另有 #1165 / #1145 / #1278。
前置均为原生 blocked_by；M13.4 的 order 为 `[13, 4, n]`，排在 M13 主期、M13.1–M13.3 之后，不提前开工。
期级门禁采用 B.3 五项 + 标准四条 + docs-check + verify docs/anchors，证据归 `docs/design/review/m13-gate.md` 的 M13.4 段。
硬约束：`files.enabled=false` 时四工具不可见；启用后仍只受 `tools.allow` 限定，前台只读与 fork 默认只读档不扩大；
路径越界、末级 symlink/reparse 与 protected paths 全拒；`file.edit` 失配不写且入 FileWrite 台账。
任一「默认关闭仍露出工具」「allow 绕过 files 开关」「路径逃逸或 protected paths 泄露」「失配仍写或部分写」「编辑不入台账」复现即 No-Go。
M13.4-WP4 未过，不得打 v0.11.0 tag。
**M13.5 开工闸与 v0.11.0 发版（2027-01-01 追加）**：#1324（WP1）→ #1325（WP2）→ #1326（WP3）；#1324 → #1327（WP4）；四包 → #1328（WP5）。
WP1 / WP3 / WP4 另有 M13.2 的 #1274，WP3 另有 #1276，WP4 另有 #1275 / #1276（对 WP4 为语义前置）。
前置均为原生 blocked_by；M13.5 的 order 为 `[13, 5, n]`，排在 M13 主期、M13.1–M13.4 之后，不提前开工。
期级门禁采用 B.3 五项 + 标准四条 + docs-check + verify docs/anchors，证据归 `docs/design/review/m13-gate.md` 的 M13.5 段。
硬约束：私网 / 远程明文目标未显式声明不建连；凭据不进 YAML、日志与 `workflows.list` 载荷；重放同 `id:` 不产生第二个 run；
`stop` 或删除 workflow 后不再投递；`agent.turn` 的 `input` 缺 memo 不调 provider；既有四类触发零变化。
任一「未声明即连私网/明文」「凭据泄露」「重放重复 run」「停止后仍投递」「缺 memo 仍调 provider」「既有触发回归失败」复现即 No-Go。
M13.5-WP5 未过，不得打 v0.11.0 tag。

**M13.6 开工闸与 v0.11.0 发版（2027-01-01 追加）**：#1331（WP1）→ #1332（WP2）→ #1333（WP3）→ #1334（WP4）。
WP1 另有 #1324（M13.5-WP1）/ #1274（M13.2-WP1）/ #1291（M13.4-WP1），WP3 另有 #1326（M13.5-WP3，语义前置兼同文件），
WP4 另有 #1327（M13.5-WP4，`input` 键语义前置）/ #1328（M13.5-WP5，同改 gate / roadmap / spec）。
前置均为原生 blocked_by；M13.6 的 order 为 `[13, 6, n]`，排在 M13 主期、M13.1–M13.5 之后，不提前开工。
期级门禁采用 B.3 五项 + 标准四条 + docs-check + verify docs/anchors，证据归 `docs/design/review/m13-gate.md` 的 M13.6 段。
硬约束：`triggers.file_roots` 声明后越界路径与 symlink 逃逸全拒；未声明时 `SEBAS_HOME` 内文件与非常规文件拒；
只派发完整行、截断 / 轮转后按路径继续跟随；游标受理后提交、重投同 `event_id` 不产生第二个 run；容量满暂停不丢事件；
`stop` 或删除 workflow 后不再投递；既有四类触发与 M13.5 的 sse 触发零变化。
任一「越界仍跟随」「重投重复 run」「容量满丢事件」「停止后仍投递」「FIFO / 目录被跟随」「既有触发回归失败」复现即 No-Go。
M13.6-WP4 未过，不得打 v0.11.0 tag。

