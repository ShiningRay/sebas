# development-plan D. 提案 §→WP 映射分册：M10.1 与 M12（D.1.30–D.1.42）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md)
> ｜ 所属：[D 覆盖矩阵](coverage.md) ｜ 前一分册：[D.1.2–D.1.29](coverage-proposals.md) ｜ 下一节：[E](risks.md)
>
> 2026-12-21 为保持主分册不超过 400 行，把 2026-12-21 同日入排的六份提案映射拆到本分册。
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

### D.1.35 Sebas CLI 双模命令行工具提案 §→WP 映射（#419，2026-12-02 accepted-design；2026-12-21 改排 M12.5）

| [sebas-cli-agent-facing.md](../proposals/sebas-cli-agent-facing.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与问题 / §2 目标与非目标 | M12.5 全包；WP6 复核非目标与旧入口兼容 |
| §3.1–§3.4 传输、输出、退出码 / §3.5–§3.7 环境、输入、逃生门 | M12.5-WP1（#1055）；认证与 M10.5 基线注先由 WP0（#1054）回写 |
| §4.1 P0 命令树 | M12.5-WP2（#1056）；仅承诺表列命令，12-02 后新增管理命令不默认升格 |
| §4.2 P1 新增 IPC 与幂等 | M12.5-WP3（#1057：`agents.get`/`agents.create` CLI/`accounts.list` 双模/错误 code）；WP4（#1058：`messages.send`，须 WP0 裁决）；既有 P1 交付由 WP3 对齐 |
| §4.3 P2 方向与 §6 SKILL.md / §7 契约关系 | M12.5-WP5（#1059）：SKILL.md/doctor 与回写；logs/usage/secrets/cron/memory 不排；§6.1 自动发布不做 |
| §5 有界事件订阅 | M12.5-WP2（#1056） |
| §8 风险与开放问题 | WP0（#1054）收口 §8-1；认证现状/新命令范围交回；WP3/WP4 实现 §8-2/4；WP6 复核边界 |
| §9 验收口径 | WP1–WP5 各自验收；WP6（#1060）独立验收 E1–E12 并写 `m12-gate.md` M12.5 段 |

映射自查：§1–§9 全部有 WP 承载；未裁决的 `messages.send` admission 与新增管理命令范围不在实现卡内暗决，
由 WP0 回 Maintainer；可选项 logs/usage/secrets/cron/memory 不构成承诺，不设 WP。

### D.1.36 Agent 广播与系统状态通知提案 §→WP 映射（#1035，2026-12-21 accepted-design）

| [agent-broadcast-notices.md](../proposals/agent-broadcast-notices.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景 / §2 现状与缺口 / §4 目标与非目标 | M12.6 全包；M12.6-WP6 复核非目标 |
| §3 裁决记录 / §5.6 兼容与迁移边界 | M12.6-WP1–WP5 各自范围；WP5 回写 |
| §5.1 链路与不变量 / §5.2 广播核心与持久化 | M12.6-WP1（#1065） |
| §5.3 notice 会话与内部投递链路 | M12.6-WP2（#1066） |
| §5.4 管理面命令与配置 | M12.6-WP3（#1067） |
| §5.5 账号健康事件源、合并限流与安全边界 | M12.6-WP4（#1068） |
| §6 契约变更清单 / §7 工作包切片 | M12.6-WP5（#1069）文档回写；期子卡 #1064 与六包 #1065–#1070 |
| §8 验收口径（E1–E16） | M12.6-WP1–WP5 各自范围；WP6（#1070）独立核验并写 `m12-gate.md` M12.6 段 |
| §9 风险与未验证项 | M12.6-WP6 实测段与未验证清单 |

### D.1.39 上下文管理可插拔提案 §→WP 映射（#159，2026-12-23 accepted-design）

| [pluggable-context-management.md](../proposals/pluggable-context-management.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M12.7 全包；M12.7-WP5 复核非目标与裁决口径 |
| §4 扩展点契约 / §5 配置、manifest provides 与互斥选择 | M12.7-WP1（#1154） |
| §6 内置实现、token 预算与有界检索 | M12.7-WP2（#1155） |
| §7 每轮接线与请求变换边界 | M12.7-WP3（#1156） |
| §8 SessionCompactor、审计快照与重放 | M12.7-WP4（#1157） |
| §9 插件派发、示例策略与文档 / §11 验收口径（E1–E15） | M12.7-WP1–WP4 各自范围；M12.7-WP5（#1158）核验与 m12-gate |
| §10 契约回写清单 / §12 工作包切片 / §13 风险与未验证 | 期子卡 #1153 与 M12.7-WP1–WP5（#1154–#1158）；WP5 回写实测段 |

### D.1.40 compaction 可观测性提案 §→WP 映射（#1081，2026-12-23 accepted-design）

| [compaction-observability.md](../proposals/compaction-observability.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M12.8 全包；M12.8-WP3 复核非目标与裁决口径 |
| §4 统一封口日志 / §5 Compactor 与扫描日志 | M12.8-WP1（#1160） |
| §6 sessions.list 字段与查询 / §7 索引与性能观察 | M12.8-WP2（#1161）；WP3 记录大库观察 |
| §8 契约回写与文档 / §9 验收口径（E1–E9） | M12.8-WP1–WP2 各自范围；M12.8-WP3（#1162）核验与 m12-gate |
| §10 工作包切片 / §11 风险与未验证 | 期子卡 #1159 与 M12.8-WP1–WP3（#1160–#1162）；WP3 回写实测段 |

### D.1.41 Agent 配置自省与受控自改提案 §→WP 映射（#1131，2026-12-23 accepted-design）

| [agent-config-self-view.md](../proposals/agent-config-self-view.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M12.9 全包；M12.9-WP3 复核非目标与裁决口径 |
| §4 自身生效配置视图投影器 | M12.9-WP1（#1164） |
| §5 config.view_self 工具与工具面接线 | M12.9-WP2（#1165） |
| §6 写入另案口径（记录，不在本期实现） | M12.9 全包复核非目标；不建实现 WP |
| §7 契约回写与文档 / §8 验收口径（E1–E9） | M12.9-WP1–WP2 各自范围；M12.9-WP3（#1166）核验与 m12-gate |
| §9 工作包切片 / §10 风险与未验证 | 期子卡 #1163 与 M12.9-WP1–WP3（#1164–#1166）；WP3 回写实测段 |

### D.1.42 web 会话历史段视图提案 §→WP 映射（#1080，2026-12-23 accepted-design）

| [session-segment-view.md](../proposals/session-segment-view.md) 章节 | 实现承载 WP |
|---|---|
| §1 背景与事实边界 / §2 目标与非目标 / §3 裁决记录 | M12.10 全包；M12.10-WP3 复核非目标与裁决口径 |
| §4 管理面段取数（sessions.segments、segment_seq、共用取数、68 条基线） | M12.10-WP1（#1168） |
| §5 归档导出与回放（v2 信封、v1 兼容、段视图回放） | M12.10-WP2（#1169） |
| §6 跨仓协同（sebas-web 独立仓） | M12.10-WP3（#1170）回链；主仓 scope 不含该仓路径 |
| §7 契约回写与文档 / §8 验收口径（E1–E9） | M12.10-WP1–WP2 各自范围；M12.10-WP3（#1170）核验与 m12-gate |
| §9 工作包切片 / §10 风险与未验证 | 期子卡 #1167 与 M12.10-WP1–WP3（#1168–#1170）；WP3 回写实测段 |
