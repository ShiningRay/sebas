# design.md §15 风险与未决问题

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§14](14-roadmap.md) ｜ 下一节：[§16](16-sources.md)

## 15. 风险与未决问题（如实列）

### 15.1 关键依赖未验证（实现前须补研）

1. **企微智能机器人主动发消息 API**：官方接口文档页未逐页核对（渠道笔记未验证 #3）；AIBot 为较新形态，API 有变动风险。
   **2026-12-12 部分核对（#233）**：握手帧（`aibot_subscribe`：`headers.req_id` + `body.bot_id/secret`）、
   心跳（30s `ping`，回执 `req_id` 前缀 `ping_*`，连续 2 次无 pong 判死）、推送（`aibot_msg_callback`）、
   事件（`aibot_event_callback`，`disconnected_event` 为被踢下线）、回复（`aibot_respond_msg`，
   `headers.req_id` 透传回调原值）、主动发送（`aibot_send_msg`：`body.chatid`）、素材上传
   （`aibot_upload_media_*`，单文件 ≤512KB、每次 ≤100 个）已按官方 Node SDK 源码逐项核对并落
   `src/channels/wecom/aibot_longconn.cr`；mock WSS spec 5 例全绿。**真机段（#21）未实测**——
   主动发送的频控与错误码语义仍需真机确认；多媒体下载与 `from.userid` 加密值转换未实现。
2. **Gmail IMAP IDLE 不可靠**为社区长期报告（渠道笔记未实测）。**#23 已裁决定线**：Gmail 继续走 IMAP IDLE + 应用专用密码；
   设计的兜底手段（5 分钟轮询 + 假活判定 + 指数退避）**尚未全部实现**——指数退避已补（2026-12-06），
   轮询与假活判定仍在 M8.1-WP6 / #239；补齐前仍要防「IDLE 静默失效、
   靠轮询兜住」这一残余路径。切换 Gmail API 的触发条件见 [§5.4](05-multi-account.md)（`watch` 推送需 GCP + Pub/Sub；
   `history.list` 轮询需 GCP，免 Pub/Sub）；真实 Gmail 的长期稳定性仍未实测。
3. **Gmail 15 IMAP 连接上限**：来源为第三方引用（Microsoft Q&A/Atlassian），未找到 Google 官方页（渠道笔记未验证 #7）。
4. **企微回调明文布局** `random(16B)+msg_len(4B)+msg+receiveid`：官方描述 + 多第三方实现一致，官方原理小节未逐字核对（渠道笔记未验证 #2）。
5. **飞书单个 API → 频控等级映射**：等级表已有，每个接口属哪级需控制台查询（渠道笔记未验证 #6）。
6. **Crystal 企微加解密自实现**：无官方库，AES-CBC/SHA1/Base64 需对照官方测试向量做对称测试（设计层面可控，实现未验证）。
7. **`naqvis/file_watcher` Windows 实测**：**已冒烟验证（2026-11-18，[review/smoke-ex-w1-03.md](../review/smoke-ex-w1-03.md)）**——watch 单文件路径零事件，须 watch 父目录+按路径过滤；编辑器原子替换（tmp+rename）产生 `Created(tmp)+Deleted(target)+Renamed(target)` 三连，`Deleted` 不得解释为配置被删，去抖窗口内按路径聚合判定；mtime 轮询兜底保留（热更新笔记 §9.3）。
8. **`Atomic(Config)` snippet 编译冒烟**：**已冒烟验证（2026-11-18，[review/smoke-ex-w1-03.md](../review/smoke-ex-w1-03.md)）**——reference type 全部方法（new/get/set/swap/compare_and_set）编译并运行正确，`Atomic#swap` 详注歧义消项；整根替换路线成立（热更新笔记 §9.4）。
9. **企微/飞书换 secret 后旧 access_token 强制失效行为**：未验证；热换渠道凭据若依赖「主动作废」需实测，保守做法=等 TTL 自然过期（≤2h）或维护失效标记（热更新笔记 §9.7）。
10. **mrb.cr 绑定可用，但运行形态已改为子进程**：本地复核 84/84，issue #1 修复已发布 0.2.0/0.2.1；进程内死循环 watchdog 硬边界见 §12.2。裁剪 mruby.exe 在本机 Windows 的链接 blocker 与恢复路径见 [review/m3-plugin-feasibility.md](../review/m3-plugin-feasibility.md)。
11. **Hermes SIGUSR2 reload（#48918/#54941）落地进度**：仅核到 2026-09 PR #66777 提及「在途」，当前是否合并未追（热更新笔记 §9.8）。
12. **OpenClaw runbook 正文未逐字**：docs.openclaw.ai/gateway/ fetch 仅返回导航目录；§11.1 引用的 reload 四模式细节来自 openclawlab.com 与 openclaws.io 两镜像搜索快照（同文互证，未逐字比对官方页）（热更新笔记 §9.1）。
13. **OpenClaw 插件 fault isolation / priority / parallelism 状态机细节**：hooks-plugins 状态机页未取正文；§12.5 生命周期设计未依赖其细节，仅作方向参照（热更新笔记 §9.2）。
14. **提醒未并入统一 admission**（M5，v0.3.0 遗留）：M5.2-WP2（#70）交付的是「Source 扩展 + 接口冻结断言」，
    `inject_reminder` / `inject_work` 接口就绪且语义与 `Scheduler#admit` 同构（冒充注入 fail-closed 并留
    `admission.inject_rejected` 审计），但**生产路径无调用方**——主循环接线归 #4/#5。因此 M5 交付的提醒通道
    走**独立通道**，不与用户消息共用批次与字节预算，`session-input-scheduling.md` §5.4「通知与工作输入不得
    绕过统一 admission」的目标**尚未达成**。影响面：峰值期提醒可能与用户消息争抢投递窗口且不受同一容量守卫
    约束。接上主循环即可生效，无需改设计。产品面标注状态见 [review/m5-gate.md](../review/m5-gate.md) 的
    「冻结口径三条件」节。`inject_reminder` 仅定义于 `src/sessions/scheduling/registry.cr`，全仓无生产调用点，
    复核方式：`grep -rn "inject_reminder\|inject_work" src/`。
15. **CalDAV 只读适配器未做真机 round-trip**（M6.4-WP1 #86，2026-12-04）：Google 与 Microsoft Graph
    已在各自单一集合上跑完整一轮并留证（[review/m6-gate.md](../review/m6-gate.md) §3 脚注 (1)(2)），
    CalDAV 只到回放/契约层面，未对真实服务器验证。按 #86 的口径顺延到 `v0.4.1`；
    在补齐之前，「三 provider 均支持」只能按「两家真机 + CalDAV 回放」表述，
    能力矩阵 CalDAV 行一律记「未实测」。复核方式：
    `crystal spec -e "真机 round-trip"` 在无凭据时 8 例真机用例 pending（两例装置自检照常通过），即说明没有真机证据。
16. **Google「全天跨时区」只证了一半**（M6.4-WP1 #86，2026-12-06 独立核验指出）：已证 `DATE` 型全天事件
    建档后 `wall_start=2026-12-20` 不漂移、`start_at` 为空、`wall_tz=null`；未证「换
    `America/Los_Angeles` 视角回读仍落在同一天」——装置已补该断言，但 token 过期后没再跑。
    门禁表该格按「未实测不计入验收」记待重测，见 [review/m6-gate.md](../review/m6-gate.md) 脚注 (3)。
17. **TUI 三类未实测**（M6.5-WP7 #270）：二进制级审批问答（`y` 批准路径只在真实 gateway +
    真实 `App` + 真实 IPC 的自动化 e2e 中验证）、多终端并发、Linux/macOS 终端手按；
    手动证据脚本未入库，复核按 [process/tui-acceptance.md](../process/tui-acceptance.md) 重跑。
18. **M6.7-WP4 手验清单未执行 + 生产侧归档事件未接线**（#413 / #525）：归档/分身/休眠三条
    横幅与只读拦截只有自动化覆盖；`on_archive` 未进生产装配，真实归档事件在当前 main 不会
    发出，手验须按清单里的 SQL 构造归档状态。按 Maintainer 2026-12-04 裁决属合并后待办。
19. **运行性能基线无正式基线**（M6.6）：`bench/results/` 没有正式基线文件；`bench/reports/`
    的四份报告自标 NOT A BASELINE。门禁口径原本只设结构与正确性门槛、不设未裁决的绝对
    延迟阈值，引用时不得写成「已建立性能基线」。
20. **日历产品面「实验/未验证」标注已接线，契约口径仍滞后**：`src/orchestration/calendar/verification.cr`
    为三值状态的单一事实源（`verified_l4` / `l4_partial` / `experimental_unverified`），
    CalDAV 补 `verification_status` 并标实验，管理面 `external.failures.list` 与 `today.view`
    输出 `provider_verification`（PR #565）。**仍待办**：契约
    `docs/design/proposals/calendar-adapter-contract.md` §6.1/§7 尚未反映 #524 的 auth 退避与
    恢复入口，§10 正文仍在 `docs/528-contract-s10`（`b1ee18a`）等 Maintainer 落稿——提案面
    仅 Maintainer/Scribe 可改，不随本卡越权。
21. **M7 写路径真机写→撤销 round-trip 已补齐**（M7.1/M7.2，E.1#11；2026-12-09 立，2026-12-10 解除）：原风险为——
    投影与撤销只有假 provider 回放证据（`spec/orchestration/calendar/projection_spec.cr` / `projection_revoke_spec.cr`
    / `revaluation_spec.cr` / `privacy_failure_spec.cr` / `spec/admin/projection_admin_spec.cr`，共 36 例），
    真机段需要一个**专职可写 Sebas 日历账户**（E.1#11，用户侧动作；不能复用 M6 的只读授权），故按
    [gates.md](../plan/schedule/gates.md) B.3 第 6 条只能记「回放就绪」、产品面须标「实验/未验证」、且不得据此发 v0.5.0。
    **解除依据**：Maintainer 裁断自建 CalDAV 算 E.1#11 后，2026-12-09 用 Radicale 3.9.3 跑通真机
    「写→读回 200→整批撤销→读回 404→重复撤销幂等」；真机探查新发现的两条缺陷 #647 / #649 裁决为发版前置并已修复合入
    （PR #661 / #660），产品面「实验/未验证」标注（#637）同日落地。证据见 `review/m7-gate.md`
    「v0.5.0 发版判定」与「真机写→撤销 round-trip」节。v0.5.0 准予发版，发版动作由 Maintainer 执行（#652）。
22. **M8 长连接真机与 MCP 互操作未实测**（M8 收口，2026-12-12 立）：企微 AIBot、飞书 WS、Slack Socket Mode
    三形态只有 mock/spec 证据，真机依赖 #21、#22、E.1#13；三渠道真机互不串扰未测（WeCom 两账号隔离例
    已于 2026-12-12 补入 `spec/channels/wecom_spec.cr`，A 账号密文投 B 被 403）；
    MCP 的 HTTP 路由未挂 gateway 监听器（现为 `sebas mcp serve` 独立监听）；官方 TypeScript SDK 1.32.2
    client 已实连（initialize / resources / prompts 通过，`tools/call` 需 gateway IPC 未跑），Python SDK 与
    第三方 server 未测（E.1#15 未就绪）；release 产物本机已运行
    （`sebas version` 输出 `sebas 0.6.0 (2e2e006a5bfc)` 退出 0、`--help` 正常、无配置时 `accounts list` 退出 1；
    Linux 静态链接产物 13,405,856 B 在裸 `ubuntu:24.04` 容器跑 `version` 退出 0），
    发版仍以 tag 触发 CI 与裸容器 smoke 为准。按 [review/m8-gate.md](../review/m8-gate.md)「长连接降级裁决」待 Maintainer 裁定，
    裁定前不计入 M8 期级通过、不得据此发 v0.6.0。
23. **M9 期级已知缺口与未验证项**（M9 收尾，2026-12-19 立；证据 [m9-gate.md](../review/m9-gate.md)）：
    ① **编排写命令八处回执与装载不一致（F1–F8，M9.2 #693 落地后遗留，未修复）**：F1 create 含冒号 `trigger.source`
    回 201 落盘却列入 `skipped: invalid`、hook 404；F2 update 回 200 但引擎保留旧注册、只读面看不出（最重）；
    F3 对非法文件 enable 回 200 仍 invalid；F4 `enabled: false` 或 disable 后 delete 回 404；F5 异名同 id 手写文件
    未对账时谁生效取决于文件名排序；F6 手写文件落盘后 `directory.loaded` 列出但引擎未注册；F7 hook 名裸
    `on` / `off` 等 400 文案误导；F8 手写文件已注册运行但 `enable` / `update` / `delete` 全 404。
    归属 M10.4 六包 #904–#909（期子卡 #903，契约 [workflow-write-consistency.md](../proposals/workflow-write-consistency.md)），
    未开工；修复验收后在本条记解除。
    ② **Web 控制台浏览器探针无 macOS 候选路径**：`tools/web_console_acceptance_probe.mjs` 与
    `tools/web_console_layout_probe.mjs` 的浏览器路径只列 Windows / Linux，macOS 需在候选表补一行
    `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome` 才能跑（收尾核验以临时副本加该行复跑通过，断言未改）；未开卡。
    ③ **Windows / Linux release 产物启动与面板渲染**：收尾核验只在 macOS 复现；Windows 与 Ubuntu 的体积、
    启动耗时取 M9.1-WP7 交付记录（PR #790）与 release.yml 的 tag CI，未在收尾时重测。
    管理面匿名读口径的文档偏差（#853 收紧后 spec 与提案仍写匿名读）已随 M9 收尾 PR 回写，不挂账。
24. **M10 期级冻结未并入与顺延项**（2026-12-23 Maintainer 真机走查后裁决；证据 [m10-gate.md](../review/m10-gate.md)）：
    ① **钉钉渠道（M10.3）本版冻结未并入**：六包自动化代码与 spec 已合并，但真机扫码未通过
    （source 经 #1129 改 `openClaw` 后仍未通过），Maintainer 裁决本期跳过——产品面不宣称钉钉可用，
    后续启用前须重新完成扫码品牌裁决、扫码配对、收发往返、重连与 token 刷新真机验收。
    ② **Telegram Managed Bots 扫码创建顺延**：Telegram 手工 `bot_token` 路径已真机验收收发正常；
    manager 引导 → `t.me/newbot` 深链扫码创建子 Bot 全链未做真机验收，本版不作发版阻断，
    对外不得宣称 Managed 扫码已可用，使用前须自行验证或待后续排期补验。
25. **M11 期级冻结未并入与未验证项**（2027-01-01 Maintainer 裁决照 M10 先例冻结披露；证据 [m11-gate.md](../review/m11-gate.md) 期级总结节）：
    ① **gateway 运行中 cron→回执端到端（#952）**：`report` 块回执通路以 spec 内驱动 Engine 证明（M11.4 验收 23 例），
    cron 触发器在运行中 gateway 自动 fire 的真机链路未验——本版不宣称无人值守 cron 回执可用，真机补验通过前不得宣称。
    ② **M11.8 真实模型身份问答遵循度**：中英 7 问探针矩阵仅验证身份块注入内容（捕获型 Provider，未调用真实 LLM），
    模型实际回复未验——本版不宣称身份问答按硬规则生效，待真实模型环境人工补跑探针矩阵后解除。
26. **M12 期级冻结未并入与未验证项**（2027-01-02 Maintainer 裁决照 M10/M11 先例冻结披露；证据 [m12-gate-summary.md](../review/m12-gate-summary.md) 冻结候选盘点）：
    ① **真实外部 MCP server 兼容性与真实 OAuth 2.1 授权链**：协议/治理链以 fake stdio 与环回 HTTP 证明，真实第三方服务与授权码/设备码/PKCE/刷新链未验——本版不宣称外部 MCP/OAuth 已验证可用。
    ② **公网部署类**：真实 TLS 反代与公网 HMAC 调用方联调、真实 DNS/SSRF/重定向未实测——本版不宣称公网 webhook 已真机验证。
    ③ **浏览器联调类**：sebas-web 对真实 gateway 的联调、生产静态嵌入与移动端未实测；M12.10 跨仓前端段视图回链未留证——本版不宣称 web 段视图端到端已验。
    ④ **生产长时运行类**：真实 provider/health 抖动、真实 IMAP/真实语料、真实强杀崩溃时序、多实例共享 vault/高流量/时钟漂移、真实 mruby 解释器直跑未实测——本版不宣称上述生产场景已验证。
    ⑤ **macOS 腿（CI 暂停）与 POSIX 进程树/父死联动**：沿用仓库两平台口径，恢复后补跑。
    ⑥ **M12.5 `config.reload` 缺口**（[m12-gate.md](../review/m12-gate.md) §15 单记）：CLI `config.reload` 热装载路径缺口如实登记，补齐前不宣称 CLI 全量热更新可用；agents_d ubuntu 抖动（#1321）属 CI 稳定性非功能缺口。

### 15.2 架构与性能风险

15. **fiber 数量**：N 账号（连接+监督+心跳）× M 并发会话 worker × subagent——个人规模（≤20 账号、≤100 并发会话）理论可控，但**未做压力测试**（autobot 笔记亦未运行时验证队列行为）。缓解：worker/subagent 全局上限 + 每会话队列。
16. **飞书长连接非广播**：单机无碍；未来多实例部署每条消息只到一个 client，横向扩展受限（渠道笔记 b1 硬限制）——多实例是本期非目标，仅记录。
17. **SQLite 单写者**：单进程内写串行化；CLI 等旁路工具以只读方式访问（Pi readOnly 挂载模式）；若未来多进程，学 Hermes 恢复防呆而非重蹈（Hermes 教训 5）。
18. **3 秒/5 秒回调硬约束**：企微 POST 5 秒、飞书 3 秒、Gmail 无此约束——回调路径必须「验签+落库+入总线」即返回，业务全异步；落库写延迟需实测。
19. **出口 IP 共享**（企微可信 IP）：多企微账号共用出口 IP，云厂商浮动 IP 变更须同步各应用配置（渠道笔记 a6）。
20. **token Header 4KB**（飞书新版 JWT）：HTTP 客户端默认 header 上限需确认。
21. **热更新纪律绕过**：若有新代码绕过「每 turn 取快照」直接持有 Config 引用跨 turn，会出现半新半旧状态——靠代码评审/ameba 自定义 lint 规则约束（§11.2 ④ 是纪律不是运行时强制）。

### 15.3 设计取舍的已知代价

22. **v1 编排条件不做图灵完备**：仅声明式谓词（元数据匹配 + all/any/not 组合）——复杂逻辑引导用户写 subagent 工具而非 DSL 图灵完备（降低误配风险，能力边界明示）。
23. **不做 profile 之上的多人鉴权**：个人平台假设（Hermes non-goals 同款）；家庭/团队共用是未来项。
24. **A2A 不引入**：跨机协作留未来（旁证微软原则）；本期 agent 间原生消息已够用。
25. **M10 外部 reconcile 未做真机验证**：applied/not_applied/unknown 三值对账与幂等键去重以本地假服务证明协议与恢复逻辑（§14 边界口径）；真实外部服务（支付/邮件回执类）的 reconcile 语义未实测——显式列入 m10-gate 未验证项，接入真实服务时须逐个真机验证后再声明自动恢复安全。
26. **M10 engine/orchestration 内部会话通知仅账本留痕**：恢复迁移通知走来源会话出站三元组，恢复域内部会话无外部收件人则不投递（§10 口径）——无人值守场景的实际触达依赖 workflow 绑定真实出站渠道账号，未绑定时用户仅能经管理面 recoveries 视图感知。
