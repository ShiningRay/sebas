# development-plan D. 提案 §→WP 映射分册：M10.1 与 M12（D.1.30–D.1.34）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md)
> ｜ 所属：[D 覆盖矩阵](coverage.md) ｜ 前一分册：[D.1.2–D.1.29](coverage-proposals.md) ｜ 下一节：[E](risks.md)
>
> 2026-12-21 为保持主分册不超过 400 行，把 2026-12-21 同日入排的五份提案映射拆到本分册。
> 小节号与映射内容保持不变；16 章 → WP 总表与开放问题仍在 [coverage.md](coverage.md)。

### D.1.30 Admin 命令自动注册提案 §→WP 映射（#1010，2026-12-21 accepted-design）

| [admin-command-auto-registry.md](../proposals/admin-command-auto-registry.md) 章节 | 实现承载 WP |
|---|---|
| Problem / Desired outcome / 调研与定稿边界 | M10.1 全包；WP5 复核非目标 |
| Suggested approach：自动发现 / 类型化 handler / 域 adapter / 增量迁移 | M10.1-WP1–WP4 |
| Alternatives considered | M10.1-WP1–WP4 逐项复核取舍；WP5 核对未采纳路径不进入实现 |
| Acceptance criteria / Risks and open questions | M10.1-WP1–WP4 各自范围；WP5 独立核验与回写 |
| 排期与容量裁决 | 期子卡 #1019 与 M10.1-WP1–WP5（#1020–#1024） |

### D.1.31 MCP 能力面接入收尾提案 §→WP 映射（#1000，2026-12-21 accepted-design）

| [mcp-client-wiring.md](../proposals/mcp-client-wiring.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M12 主期全包；M12-WP3 复核非目标与裁决口径 |
| §4 配置模型与装载校验 | M12-WP1（#1016） |
| §5 Client Manager / §6 工具桥接与权限 / §7 generation 热更新 | M12-WP2（#1017），含 workflow 授权 |
| §8–§13 管理面、失败矩阵、回写、验收、切片与风险 | M12-WP3（#1018）聚合管理面、独立验收与 m12-gate；WP1/WP2 随包回写；期子卡 #1015 聚合 #1016–#1018 |

### D.1.32 webhook 公网暴露安全加固提案 §→WP 映射（#1003，2026-12-21 accepted-design）

| [webhook-ingress-security.md](../proposals/webhook-ingress-security.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与缺口 / §3 目标与非目标 | M12.2 全包；M12.2-WP5 复核非目标 |
| §4.1 配置形状与装载校验 / §4.2 凭据：vault 与 CLI | M12.2-WP1（#1026） |
| §4.3 请求分类与鉴权顺序 / §4.4 HMAC 签名、时间窗与防重放 | M12.2-WP2（#1027） |
| §4.5 限流 / §4.6 告警与可观测 | M12.2-WP3（#1028） |
| §4.7 热更新与并发 / §4.8 兼容与迁移 / §5 契约变更清单 | M12.2-WP1–WP4 各自范围；WP4 回写 |
| §6 验收口径（E1–E16） | M12.2-WP1–WP4 各自范围；WP5 核验 |
| §7 工作包切片 / §8 裁决记录 | 期子卡 #1025 与 M12.2-WP1–WP5（#1026–#1030） |
| §9 风险与兼容性 / §10 未验证与来源 | M12.2-WP5（实测段）回写 |

### D.1.33 email 入站正文规范化提案 §→WP 映射（#1011，2026-12-21 accepted-design）

| [email-inbound-normalization.md](../proposals/email-inbound-normalization.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与缺口 / §4 目标与非目标 | M12.3 全包；M12.3-WP5 复核非目标 |
| §3 裁决记录 / §5.6 来源、热更新与兼容边界 | M12.3-WP1–WP4 各自范围；WP4 回写 |
| §5.1 链路与不变量 / §5.2 MIME 解析与正文渲染 | M12.3-WP1（#1038） |
| §5.3 配置、原件留存与索引 / §5.4 `message.raw` | M12.3-WP2（#1039） |
| §5.5 体积预检、清理、入站 scrub 与丢弃可观测 | M12.3-WP3（#1040） |
| §6 契约变更清单 / §7 工作包切片 | M12.3-WP4（#1041）文档回写；期子卡 #1037 与五包 #1038–#1042 |
| §8 验收口径（E1–E16） | M12.3-WP1–WP4 各自范围；WP5（#1042）独立核验并写 `m12-gate.md` M12.3 段 |
| §9 风险与未验证项 | M12.3-WP5 实测段与未验证清单 |

### D.1.34 Agent 同僚发现与目标校验提案 §→WP 映射（#1034，2026-12-21 accepted-design）

| [agent-roster-discovery.md](../proposals/agent-roster-discovery.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与缺口 / §4 目标与非目标 | M12.4 全包；M12.4-WP5 复核非目标 |
| §3 裁决记录 / §5.5 兼容与热更新边界 | M12.4-WP1–WP4 各自范围；WP4 回写 |
| §5.1 链路与不变量 / §5.2 目标校验单源 | M12.4-WP1（#1048） |
| §5.3 `agents.list` 只读名册工具 | M12.4-WP2（#1049） |
| §5.4 system prompt 紧凑名册 | M12.4-WP3（#1050） |
| §6 契约变更清单 / §7 工作包切片 | M12.4-WP4（#1051）文档回写；期子卡 #1047 与五包 #1048–#1052 |
| §8 验收口径（E1–E12） | M12.4-WP1–WP4 各自范围；WP5（#1052）独立核验并写 `m12-gate.md` M12.4 段 |
| §9 风险与未验证项 | M12.4-WP5 实测段与未验证清单 |
