# development-plan E. 外部依赖与前置风险

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ [计划总览](../development-plan.md) ｜ 上一节：[D](coverage.md)

## E. 外部依赖与前置风险

### E.1 外部依赖（用户侧动作，不在估时内）

| # | 依赖 | 影响的 WP | 就绪时限 |
|---|---|---|---|
| 1 | 测试邮箱（应用专用密码开启） | M0-WP4 / EX-W2-06 集成验收 | W1 期间 |
| 2 | 企微测试企业+自建应用/AIBot 创建+可信 IP 配置（出口 IP 共享注意 §15.2.18 [来源: design.md §15.2]）；2026-11-26 起由 #21 承载 | **M8.1-WP2 / M8.1-WP3**（原 M1-WP4） | M8 真机段前 |
| 3 | 飞书自建应用（WS 长连接仅自建应用可用 [来源: design.md §16#11]）；2026-11-26 起由 #22 承载 | **M8.1-WP4**（原 M1-WP5） | 同上 |
| 4 | ~~Gmail 路线决策~~ **已定（2026-11-26，E.1-4 / #23）**：继续应用专用密码 + IMAP IDLE / SMTP，不迁 Gmail API。兜底轮询、假活判定、退避口径与切换触发条件见 [spec/05-multi-account.md](../spec/05-multi-account.md) §5.4；只有触发切换才需要 GCP 项目 + OAuth 凭据 | M0-WP4 按密码路线收口；实现缺口由 **M8.1-WP6 / M8.1-WP7**（#239 / #240）承接 | 已就绪 |
| 5 | 调度轨 issue #9 WP1/WP2 已合或 admission/envelope 接口冻结（PR #32 已定型 policy/envelope/Store 单事务 admission；fork 入队为调度输入类型扩展——无渠道入站消息、无 sender/peer，Q5 迁就其接口）。注：WP1（contract+migration+纯函数状态机）已随 185e37b 合入 main，开工条件余 WP2 部分待满足 | M4.1 全期（ForkEnvelope 派发路径） | M4.1 开工前 |
| 6 | M4 语义/架构两提案文档评审（用户过目：fork-join-semantics.md + fork-join-shadow-clone-architecture.md） | M4.0-WP1 定稿 → M4.0-WP2 吸收回写 | M4.0 期内 |
| 7 | 插件演进 issue #24 启动条件（**引用不并卡**：见 [review/plugin-evolution.md](../review/plugin-evolution.md)；其 P3 常驻 Worker 与模板库仅留交叉引用） | M4.4-WP2 模板库 | 无等待（非阻塞） |
| 8 | 调度轨 #4/#5 完成或 `admit_session_input`/envelope 接口冻结（现状：store 侧 DDL 与函数已存在但**全仓零调用者**，gateway 未接线 [来源: 仓库:src/platform/store/store.cr:453]；与 E.1#5 同源，此处按提醒投递视角复列）。**完成条件（#332，2026-11-30）**：#4/#5 均已 `CLOSED+COMPLETED`，E.1-8 的「调度轨完成」分支按实际引用迁移为 #70 的真实前置 `blocked_by`（原 `automation.external:8` 声明删除）；`admission` 接口冻结分支不再单独跟踪 | M5.2-WP2（提醒与工作输入共用 admission）；**#70（M5.1-WP2）** | 已满足（#4/#5 completed，2026-11-30 核验） |
| 9 | 真实只读测试账户：Google Calendar（OAuth 只读 scope）、Microsoft 365 租户（Graph Calendars.Read + Tasks.Read）、一个 CalDAV 服务端（如 Fastmail/Nextcloud 测试账号）。**#332（2026-11-30）**：不建调度卡、不写 blocked_by 边；#86 正文已标注「激活本卡前由 Maintainer 确认」 | M6.2 真机段 / M6.4 验收（**#86**） | **M6 开工前两周**（M6-W1 前） |
| 10 | 承诺与日历语义文档评审（M5.0-WP1 产出 `commitments-calendar-semantics.md`，用户过目） | M5.0-WP2 起全部包 | M5-W1 期内 |
| 11 | **写权限日历账户**（M7 用，与 E.1#9 的只读账户不通用）：一个专门的 Sebas 日历（Google 或 CalDAV 新建，不复用主日历）+ 该集合写 scope + 一个可清理的撤销验证日历 | M7.1-WP1 真机段 / M7.2 门禁 | **M7 开工前两周**（M7-W1 前） |
| 12 | Telegram BotFather 注册 2 个 bot（2026-11-26 由 M8 迁入 M3 轨道；尚无独立 issue） | **M3-WP8** | M3-WP8 开工前 |
| 13 | Slack workspace + 2 个 Socket Mode App | **M8.1-WP5** | M8.1-WP5 开工前 |
| 14 | 科学上网环境（仅本地实测；CI 走 mock） | M8.1-WP5 验收 | 同上 |
| 15 | 官方 Python/TypeScript MCP SDK、本地 stdio / Streamable HTTP 测试 server、OAuth 测试授权服务器 | M8.3-WP1 spike 与 M8.3-WP9 互操作验收 | M8.3-WP1 前 |
| 16 | 微信 iLink 真机资格：可扫码的个人微信与 iLink Bot 身份（2026-12-19 由 M10.2 引入；尚无独立 issue；#871 未做真实扫码） | **M10.2-WP3 / WP4 / WP9** 真机段 | M10.2-WP3 开工前 |
| 17 | QQ 测试机器人：AppID/AppSecret、C2C 与群聊 @ 权限；token 主机须用测试 Bot 在 `api.bot.qq.com` 与 `bots.qq.com` 间确认后固定白名单（尚无独立 issue） | **M10.2-WP5 / WP9** 真机段 | M10.2-WP5 开工前 |
| 18 | Telegram manager bot：BotFather 创建并开启 Bot Management Mode，另需科学上网环境（同 E.1-14）；Managed Bots 契约尚未真机验证（尚无独立 issue） | **M10.2-WP7 / WP9** 真机段 | M10.2-WP7 开工前 |
| 19 | 钉钉真机条件：钉钉组织内可扫码创建机器人的账号；`source=sebas` 的扫码页能否走通与品牌显示、创建物的预置权限与主动发送权限均未实测，注册端点无公开 API 文档页（2026-12-19 由 M10.3 引入；尚无独立 issue；#873 未做真实扫码） | **M10.3-WP1 / WP6** 真机段 | M10.3-WP1 开工前 |
| 20 | 外部对话真机条件：飞书自建应用须在群内且具群消息接收权限（Lark 群聊往返未实测）；各平台群名 / 用户显示名查询接口与所需 scope 均未实测（2026-12-19 由 M11 引入；尚无独立 issue；#923 未做真机验证） | **M11-WP4 / WP7** 真机段 | M11-WP4 开工前 |
| 21 | 回执真实出站条件：复用 E.1-1 的测试邮箱或一个 IM 测试账号（回执在 email / lark / wecom / tui 的真实出站未实测）；cron 触发链路须待 #952 修复才能在运行中的 gateway 端到端验证（2026-12-20 由 M11.4 引入；尚无独立 issue；#948 未做真实出站验证） | **M11.4-WP5** 真机段 | M11.4-WP5 开工前 |
| 22 | 会话全文检索的真实规模条件：十万行以上的历史库（回填耗时、单批持连接时长与查询延迟未实测，定稿只在本机用十万行合成数据测过分词与体量）；三平台 libsqlite3 的 unicode61 折叠差异未实测（2026-12-20 由 M11.5 引入；尚无独立 issue；#950 未做真实规模验证） | **M11.5-WP6** 性能段 | M11.5-WP6 开工前 |
| 23 | token 触发的默认口径未经实测：默认窗口 32000 / 比例 0.8 / 校准夹取 `[0.5, 4.0]` 按经验取值；真实 tokenizer 与启发式的比值分布、触发时压缩调用对首响延迟的影响、大窗口模型在默认窗口下的封口频率均未实测；`memory.window` 的计数截尾先于 token 阈值，典型聊天形态的会话到不了默认阈值（2026-12-20 由 M11.6 引入；尚无独立 issue；#951 未做真实模型验证） | **M11.6-WP5** 实测段 | M11.6-WP5 开工前 |
| 24 | `/fork` 直发的越权面与回执可达性：准入只靠 `elevated_allow_from`，直发不经 L3 审批（按裁决豁免）；email / IM 渠道的受理回执可达性、受理后派发失败的用户可见性、成员 provider 挂起期间其他渠道的入站延迟均未实测（2026-12-20 由 M10.6 引入；尚无独立 issue；#946 只在草稿期跑过协议块路径的真机链路） | **M10.6-WP4** 实测段 | M10.6-WP4 开工前 |
| 25 | 无人值守 run 终态封口的口径未经实测：真实 provider 下终态摘要的耗时分布、高并发 cron 的段碎片化程度、TUI / Web 会话列表对新增归属会话行的展示效果均未实测；默认开启后归属会话进入闲置扫描并出现在 `sessions.list`；cron 链路端到端须待 #952 修复（2026-12-20 由 M11.7 引入；尚无独立 issue；#985 的结论来自读码与仓库外一次性 spec） | **M11.7-WP4 任务包子项 B** 实测段 | M11.7-WP4 开工前 |
| 26 | MCP 收尾实测条件：真实外部 stdio / Streamable HTTP server、OAuth 授权服务器与 sebas-web 浏览器展示均未实测；本地 fake server、环回服务与 E.1-15 的 SDK/fixture 可用于开发验收，但不能冒充真实兼容性。default-deny 的 Agent/workflow 组合、DNS/IP 护栏、进程树与 generation/drain 须以故障注入留证（2026-12-21 由 M12 引入；#1000 仅读码核验） | **M12-WP2 #1017 / WP3 #1018** 实测段 | 对应实测段前 |
| 27 | webhook 入站安全未实测：真实 TLS 反代/公网暴露下的 HMAC 调用方、多实例共享 vault 的 rotate 竞态、真实高流量分布与时钟漂移均未实测；默认 5 rps / 10 burst 是按研判「有界」取的落地值，无流量测量（2026-12-21 由 M12.2 引入；#1003 结论来自读码） | **M12.2-WP5 #1030** 实测段 | M12.2-WP5 开工前 |
| 28 | email 入站规范化与原件留存未真机实测：真实 IMAP 服务的 RFC822.SIZE / HEADER.FIELDS 返回、真实邮件语料的畸形 MIME 与罕见 charset、Windows 上 Iconv/Win32 转码链与打包 DLL、25 MiB 单封解析耗时均未实测；GB2312/Big5/Shift_JIS 仅在合成样本与三平台最小探针留证（2026-12-21 由 M12.3 引入；#1011 仅合成样本与读码核验） | **M12.3-WP1 #1038 / WP2 #1039 / WP3 #1040 / WP5 #1042** 实测段 | 各包开工前 |
| 29 | Agent 同僚名册未做大团队实测：大规模 agent 数下名册 prompt 的 token 成本、`display_name`/`category`/`tags` 截断后的可读性、多语言字段截断、`agents.list` 全量结果对长上下文的影响均未实测；名册仅从配置投影，未对真实多 agent 部署做压测（2026-12-21 由 M12.4 引入；#1034 仅读码核验） | **M12.4-WP3 #1050 / WP5 #1052** 实测段 | 各包开工前 |
| 30 | 广播 / notice 未真机实测：真实账号 health 抖动分布、Supervisor 状态机在真实渠道上的转换频率、真实 provider 下一次广播 = N 个 agent turn 的 token 成本与延迟、真实崩溃时序下合并窗口与 notice replay 的端到端表现均未实测；窗口 30s / 冷却 60s / 目标 100 / 正文 4 KiB 为落地默认值（2026-12-21 由 M12.6 引入；#1035 仅读码核验） | **M12.6-WP4 #1068 / WP6 #1070** 实测段 | 各包开工前 |
| 31 | 主程序更新未真机实测：Crystal + OpenSSL 的 Ed25519 支持、真实 GitHub Release 资产重定向/限流、Windows 运行中 EXE/DLL 文件锁与子进程回收、真实掉电与磁盘写缓存语义、真实负载下的空闲/维护窗口触发均未实测；WP1 算法可行性验证与 WP5 两平台真实 Release 包全链须补齐（2026-12-23 由 M13 引入；#1112 仅读码核验） | **M13-WP1 #1141 / WP3 #1143 / WP5 #1145** 实测段 | 各包开工前 |
| 32 | Agent 身份块的真实模型遵循度未实测：模型是否稳定按身份块与工具清单拒绝自称其他产品/模型/宿主只能用中英探针矩阵人工记录；`timestamp` 模式对前缀缓存命中率的影响、三平台 OS 映射与真实渠道类型取值、#957 注入落地后的实际顺序组合均未实测（2026-12-23 由 M11.8 引入；#1134 仅读码核验） | **M11.8-WP1 任务包 #1215 / WP3 #1150** 实测段 | M11.8-WP3 开工前 |
| 33 | 上下文管理可插拔未实测：保守 token 估算口径与各 provider 真实 tokenizer 的偏差、有界插件检索的调用次数/超时分布与首响延迟影响、反复压缩的摘要语义漂移、插件版本升级后重放旧快照的兼容边界、「摘要+最近消息+FTS5 检索」示例策略在真实语料的召回与成本均未实测；Q2=A 不新增 provider tokenizer/context_window 字段（2026-12-23 由 M12.7 引入；#159 仅读码与研判核验） | **M12.7-WP2 #1155 / WP4 #1157 / WP5 #1158** 实测段 | M12.7-WP5 开工前 |
| 34 | compaction 可观测性未实测：提案与研判只做只读源码核验，未起 gateway 验证成功封口日志实际输出、`/new` 合并后单条日志与回执、`sessions.list` 新字段 IPC/HTTP 输出；大库下 `MAX(sealed_at)` 无覆盖索引的聚合耗时与执行计划未实测（2026-12-23 由 M12.8 引入；#1081 未做真机验证） | **M12.8-WP2 #1161 / WP3 #1162** 实测段 | M12.8-WP3 开工前 |
| 35 | Agent 配置自省未实测：只读视图在真实 Agent 会话中经 `config.view_self` 返回的字段与来源层是否符合预期、模型是否能按视图稳定回答自身配置、真实 `tools.allow`/前台组合下的裁剪与排除原因、读调用审计在真实日志级别下的输出、热更新下一 turn 快照切换均未实测；写入阶段 B 与 file.write/command.exec 旁路收紧按裁决另案（2026-12-23 由 M12.9 引入；#1131 仅读码核验） | **M12.9-WP2 #1165 / WP3 #1166** 实测段 | M12.9-WP3 开工前 |
| 36 | web 会话历史段视图（主仓侧）未实测：sessions.segments / sessions.read segment_seq 未起 gateway 与真实前端验证；sebas-web 独立仓段卡片/展开/刷新在主仓 CI 不覆盖；归档 v1 旧文件回放与 v2 新格式的兼容、段行保留 SQLite 的假设、#951/#985 落地后段数量放大下的列表/夹取性能均未实测（2026-12-23 由 M12.10 引入；#1080 仅读码核验） | **M12.10-WP1 #1168 / WP2 #1169 / WP3 #1170** 实测段 | M12.10-WP3 开工前 |
| 37 | 上下文检查器未真机实测：preview 与真实 turn 在持续演进的 system prompt（如 `roster` / `inbound_drops` 与后续新段）下能否长期保持逐字节一致、`observed` ring buffer 在真实长会话与高并发 turn 下的内存峰值与 GC 影响、插件 `llm.request.before` 只读 trace 在真实多插件链上的增量开销、`TokenEstimate` 与实际 provider 上下文体量偏差，以及外部 OpenAI/Anthropic 端点真实报文均未实测；跨期并发新增管理命令致 manifest 基线漂移风险须靠原生 `blocked_by` 与 rebase 复核控制（2026-12-26 由 M13.1 引入；#1254 仅读码核验） | **M13.1-WP1 #1270 / WP2 #1271 / WP3 #1272** 实测段 | M13.1 各包开工前 |
| 38 | workflow agent.turn 未真机实测：脚本化 Provider 之外的长期真实模型 ReAct 工具链在并发 cron 下的 token 成本、缓存命中率与段摘要语义漂移、长 provider 请求超时时单轮挂起对 run 级锁与停止标记的延迟、真实渠道（email/飞书/企微）下 `${run.reply}` 4000 字符截断与分片的实际送达效果、并发 webhook 批次与 `agent.turn` 长期交错下的恢复表现均未实测（2026-12-26 由 M13.2 引入；#1246 仅读码与本机 DB 核验） | **M13.2-WP3 #1276 / WP5 #1278** 实测段 | M13.2-WP5 #1278 开工前 |
| 39 | LLM 思考开关与强度配置未真机实测：厂商 thinking 字段名 / 取值、`effort` 与 `budget_tokens` 的可组合性、真实流式快照并发、`thinking_tokens` 的跨供应商口径与成本 / 首响影响均未实测；WP2 / WP3 以当期官方文档与环回 HTTP 夹具为准（2026-12-26 由 M13.3 引入；#1244 仅读码核验） | **M13.3-WP2 #1282 / WP3 #1283** 实测段 | M13.3-WP3 开工前 |
| 40 | 原生文件工具未真机实测：`file.search` 在真实大仓库的耗时与内存、跨平台 CRLF/无尾换行的行窗口语义、Windows junction/reparse 与真实工作区路径边界、protected paths 的误伤面、`file.edit` 的并发/权限位行为均未实测；`file.write` 收紧边界后的兼容性需回归（2026-12-26 由 M13.4 引入；#1288 仅读码核验） | **M13.4-WP2 #1292 / WP3 #1293 / WP4 #1294** 实测段 | M13.4-WP4 #1294 开工前 |
| 41 | SSE 订阅触发器未真机实测：标准库 `HTTP::Client` 对长连接 SSE 的 chunked 读取、`read_timeout` 对逐行读的作用粒度、代理后半开连接、Windows 拨号地址复检均未实测；交付语义依赖服务端 `Last-Event-ID` 重放，无 `id:` 时断线窗口丢事件（2027-01-01 由 M13.5 引入；#1314 仅读码核验） | **M13.5-WP2 #1325 / WP5 #1328** 实测段 | M13.5-WP2 #1325 开工前 |
| 42 | 文件 tail 触发器未真机实测：`file_watcher` 对单文件追加在三平台的事件行为、Windows 下替代 inode 的文件身份取法、Windows 原子替换（Created+Deleted+Renamed 三连）后的跟随、网络文件系统上的轮询可见性均未实测；`triggers.file_roots` 未配置时放行 `SEBAS_HOME` 外任何常规文件，日志内容不可信（2027-01-01 由 M13.6 引入；#1313 仅读码核验） | **M13.6-WP2 #1332 / WP4 #1334** 实测段 | M13.6-WP2 #1332 开工前 |

### E.2 §15.1 未验证项中影响 M0/M1 排期的前置冒烟（逐条挑出）

| 条目 | 处置 | 落点 |
|---|---|---|
| 15.1.7 file_watcher Windows 实测 | ✅ **已完成**（2026-11-18）：watch 须对父目录+路径过滤；原子替换为 Created+Deleted+Renamed 三连，去抖聚合；[smoke-ex-w1-03.md](../review/smoke-ex-w1-03.md) | EX-W1-03（结果回写 design.md §15.1.7） |
| 15.1.8 `Atomic(Config)` 编译冒烟 | ✅ **已完成**（2026-11-18）：reference type 全方法可用，详注歧义消项；[smoke-ex-w1-03.md](../review/smoke-ex-w1-03.md) | EX-W1-03（结果回写 design.md §15.1.8） |
| 15.1.6 企微 crypto 官方测试向量 | ✅ 已消项（M1-WP4 已交，`spec/channels/wecom_spec.cr` 覆盖；2026-11-26 复核 6 examples 全绿） | M1-WP4 → 装配与真机改由 M8.1-WP2 |
| 15.1.1 企微 AIBot API 未逐页核对 | **开工首日核对** 0.5–1 pd+demo；不符则回调备选升级（估时内含） | **M8.1-WP3**（原 M1-WP4） |
| 15.1.9 换 secret 旧 token 失效行为 | 保守做法（TTL 自然过期+失效标记）不依赖该行为，不阻塞 | M1-WP3 |
| 15.1.2 Gmail IMAP IDLE 不可靠 | **已裁决定线（#23）**：继续密码路线。设计的兜底手段分两批落地：**指数退避已完成**（2026-12-06 随 #570 合并 `ff380f2`，5s→60s 封顶 + ±20% 抖动 + `SELECT` 后重置，见 §5.4 差距表）；5 分钟轮询与假活判定**尚未实现**，由 **M8.1-WP6**（#239）承接。真实 Gmail 长期稳定性仍未实测，按 §5.4「切换 Gmail API 的触发条件」监控 | M0-WP4 / **M8.1-WP6** |
| 15.1.10 mruby 运行形态与构建 | mrb.cr 84/84 甄别已完成；运行改为每动作子进程。本机新 mruby.exe 链接 blocker 未消项时 WP4~6 仍按降级条款交预研 | M3-WP4 |

不进 M0/M1 关键路径的其余未验证项（15.1.3 Gmail 15 连接、15.1.4 企微明文布局、15.1.5 飞书频控映射、15.1.11 Hermes reload 进度、15.1.12/13 OpenClaw 正文未取）不影响排期，实现到对应模块时按 design.md §15.1 原口径处置。[推演]

---

*（本文档为规划态：全部任务均为后续获授权执行时的验收标准，本文未执行任何代码工作；定名 Seneschal 已落盘（[naming.md](../naming.md)），推翻则按 design.md 附录 替换指引执行。）*
