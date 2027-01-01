# development-plan D. 提案 §→WP 映射分册：M13 系列（D.1.37、D.1.43–D.1.48）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md)
> ｜ 所属：[D 覆盖矩阵](coverage.md) ｜ 前一分册：[D.1.30–D.1.36](coverage-proposals-m12.md) ｜ 下一节：[E](risks.md)
>
> 2026-12-23 为保持主分册不超过 400 行，把 M13 提案映射拆到本分册。小节号顺延 D.1.37（2026-12-26 追加 M13.1 映射 D.1.43 与 M13.2 映射 D.1.44）；
> 16 章 → WP 总表与开放问题仍在 [coverage.md](coverage.md)。

### D.1.37 主程序自动更新提案 §→WP 映射（#1112，2026-12-23 accepted-design）

| [self-update.md](../proposals/self-update.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13 全包；M13-WP5 复核非目标与裁决口径 |
| §4 受管安装布局与登记 / §5 更新协议状态与清单 | M13-WP1（#1141） |
| §6 更新获取、校验与暂存 | M13-WP2（#1142） |
| §7 监督器、排空与 ready / §8 失败、回滚与崩溃恢复 | M13-WP3（#1143） |
| §9 管理入口与自动更新策略 | M13-WP4（#1144） |
| §10 发布清单与签名产物 / §12 验收口径（E1–E16） | M13-WP1–WP4 各自范围；M13-WP5（#1145）核验与 m13-gate |
| §11 契约回写清单 / §13 工作包切片 / §14 风险与未验证 | 期子卡 #1140 与 M13-WP1–WP5（#1141–#1145）；WP5 回写实测段 |
### D.1.43 上下文检查器提案 §→WP 映射（#1254，2026-12-26 accepted-design，入 M13.1）

| [context-inspector.md](../proposals/context-inspector.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13.1 全包（#1270–#1272）；期子卡 #1269 聚合；WP3 复核非目标 |
| §4 视图模式与响应结构 / §5 来源闭集与标注规则 | WP1（#1270）落地 preview 与投影骨架；WP2（#1271）与 WP3（#1272）经 `sessions.context` 暴露 |
| §6 线上 wire 投影 | WP1（#1270） |
| §7.1 / §7.3 sessions.context 命令与安全契约 | WP2（#1271） |
| §7.2 `context_inspect.capture` 配置链 | WP3（#1272） |
| §8.1 零副作用纯组装抽取 | WP1（#1270） |
| §8.2 `observed` 捕获与 `request_id` 统一 / §8.3 插件链只读 trace | WP3（#1272） |
| §10 验收口径（E1–E10） | WP1 覆盖 E1–E7；WP2 覆盖 E10 命令面部分；WP3（#1272）覆盖 E8–E9 并独立验收复核 E1–E10 全量 |
| §9 工作包切片与依赖 / §11 契约回写与文档门禁 / §12 风险与未验证 | 期子卡 #1269 与 WP1–WP3（#1270–#1272）；WP3 回写 `m13-gate.md` M13.1 段与未实测项 |

### D.1.44 workflow agent.turn 提案 §→WP 映射（#1246，2026-12-26 accepted-design，入 M13.2）

| [workflow-agent-turn.md](../proposals/workflow-agent-turn.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13.2 全包（#1274–#1278）；期子卡 #1273 聚合；WP5 复核非目标 |
| §4 DSL 动作与归属会话派生 | WP1（#1274） |
| §5 Engine 编排执行、临界区与重放 | WP2（#1275） |
| §6 Gateway 回合执行器与权限边界 | WP3（#1276） |
| §7 report 模板 `${run.reply}` | WP4（#1277） |
| §8 契约回写与文档 | WP5（#1278）；WP1–WP4 各自契约文件落地段注记在各自 PR 携带 |
| §9 验收口径（E1–E16） | WP1 覆盖 E1–E4；WP2 覆盖 E5–E9；WP3 覆盖 E10–E13；WP4 覆盖 E14–E15；WP5（#1278）覆盖 E16 并独立复核 E1–E15 全量 |
| §10 工作包切片 / §11 风险与未验证 | 期子卡 #1273 与 WP1–WP5（#1274–#1278）；WP5 回写 `m13-gate.md` M13.2 段与未实测项 |

### D.1.45 LLM 思考开关与强度配置提案 §→WP 映射（#1244，2026-12-26 accepted-design，入 M13.3）

| [thinking-config.md](../proposals/thinking-config.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13.3 全包；WP3 复核非目标与裁决口径 |
| §4 配置模型与装载校验（含管理面字段） | M13.3-WP1（#1281）负责 §4.1–§4.2；§4.3 管理面由 WP3（#1283）落地 |
| §5 请求级参数与调用方边界 | §5.1 由 M13.3-WP1（#1281）；§5.2–§5.3 由 M13.3-WP3（#1283） |
| §6 逐候选 wire 映射与 Anthropic 预算联动 | M13.3-WP2（#1282） |
| §7 可观测性与用量 / §8 契约回写清单 | M13.3-WP2（#1282）与 WP3（#1283）共同承载；WP3 回写文档与用量验收 |
| §9 验收口径（E1–E12） | WP1 覆盖 E1–E3；WP2 覆盖 E1、E5–E7、E11；WP3 覆盖 E4、E8–E12 并独立复核 E1–E12 |
| §10 工作包切片 / §11 风险与未验证 | 期子卡 #1280 与 WP1–WP3（#1281–#1283）；WP3 回写 `m13-gate.md` M13.3 段与未实测项 |

### D.1.46 原生文件工具提案 §→WP 映射（#1288，2026-12-26 accepted-design，入 M13.4）

| [file-tools.md](../proposals/file-tools.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13.4 全包；WP4 复核非目标与裁决口径 |
| §4 配置与装配 | WP1（#1291）负责 FilesConfig 与 Loader；WP4（#1294）负责 Face 装配、`tools.allow` 与 excluded |
| §5 共享路径策略 | WP1（#1291）负责 WorkspacePath、protected paths、末级 symlink/reparse 与 file.write 迁移 |
| §6 只读工具 | WP2（#1292）负责 file.list / file.read / file.search |
| §7 file.edit | WP3（#1293）负责精确替换、expected_digest、原子写与 FileWrite 台账 |
| §8 工具声明、错误与观测 | WP1–WP3 各自落声明/错误；WP4（#1294）负责 tools.list、allow 与热更新接线 |
| §9 验收口径（E1–E16） | WP1 覆盖 E3、E8–E10；WP2 覆盖 E4–E7；WP3 覆盖 E11–E14；WP4 覆盖 E1–E2、E15–E16 并复核 E1–E16 |
| §10 工作包切片 / §11 风险与未验证 | 期子卡 #1290 与 WP1–WP4（#1291–#1294）；WP4 回写 `m13-gate.md` M13.4 段与未实测项 |
### D.1.47 SSE 订阅触发器提案 §→WP 映射（#1314，2027-01-01 accepted-design，入 M13.5）

| [sse-subscribe-trigger.md](../proposals/sse-subscribe-trigger.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13.5 全包；WP5 复核非目标与裁决口径，并在 #1313 留共用件口径回链 |
| §4 DSL 与装载期校验 | WP1（#1324）负责 `trigger.type: sse`、`TriggerSse` 键闭集、网段 / scheme 护栏、指纹与 `workflows.list` 脱敏 |
| §5 SseParser 与 SseSubscriber | WP2（#1325）负责解析器、长连接建连、退避重连、空闲判死、停止与代次、注入接口 |
| §6 投递接线、游标表、凭据与对账重载 | WP3（#1326）负责 `trigger_cursors`、会话键与三处闭集、triggers 分支与 memo 旁路、vault 凭据 CLI、对账重载与背压 |
| §7 `agent.turn` `input` 键与 memo 读取 | WP4（#1327）负责键校验、memo 读取、不可信包裹、截断与 fail-closed，并回写 workflow-agent-turn.md |
| §8 契约回写与文档 | WP5（#1328）负责 spec / skill / roadmap / CHANGELOG 回写与 m13-gate M13.5 段 |
| §9 验收口径（E1–E16） | WP1 覆盖 E1–E4；WP2 覆盖 E5–E9；WP3 覆盖 E10–E13；WP4 覆盖 E14–E15；WP5 覆盖 E16 并复核 E1–E15 |
| §10 工作包切片 / §11 风险与未验证 | 期子卡 #1323 与 WP1–WP5（#1324–#1328）；WP5 回写 `m13-gate.md` M13.5 段与未实测项 |

### D.1.48 文件 tail 触发器提案 §→WP 映射（#1313，2027-01-01 accepted-design，入 M13.6）

| [file-tail-trigger.md](../proposals/file-tail-trigger.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M13.6 全包；WP4 复核非目标与裁决口径，并在 #1314 留共用件对齐回链 |
| §4 DSL、配置与路径策略 | WP1（#1331）负责 `trigger.type: file`、`TriggerTail` 键闭集、`triggers.file_roots` 配置、`TailPathPolicy` 与指纹 |
| §5 TailFollower 纯增量读取器 | WP2（#1332）负责完整行 / 攒批 / 截断标注、截断与轮转检测、`from` 三态、积压跳 EOF、编码兜底；`tail_loop` 由 WP3 接 |
| §6 投递接线、对账重载与背压 | WP3（#1333）负责 `tail_loop` 与 watcher 提示、file 分派与 memo 旁路、游标读写、对账重载与 `file_roots` 热更新、并发上限与暂停背压 |
| §7 正文进 Agent（复用 M13.5-WP4） | 不重排；WP4（#1334）端到端验证 `agent.turn` `input` 键读到 file 分支写入的 memo |
| §8 契约回写与文档 | WP4（#1334）负责 spec / roadmap / CHANGELOG 回写与 m13-gate M13.6 段 |
| §9 验收口径（E1–E14） | WP1 覆盖 E1–E4；WP2 覆盖 E5–E8；WP3 覆盖 E9–E13；WP4 覆盖 E14 并复核 E1–E13 |
| §10 工作包切片 / §11 风险与未验证 | 期子卡 #1330 与 WP1–WP4（#1331–#1334）；WP4 回写 `m13-gate.md` M13.6 段与未实测项 |

