# design.md §4 总体架构

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§3](03-core-concepts.md) ｜ 下一节：[§5](05-multi-account.md)

## 4. 总体架构

### 4.1 分层职责

| 层 | 职责 | 关键设计 |
|---|---|---|
| **渠道适配层** | 维持每账号连接，收发消息，协议转换 | 每**账号**一个 adapter fiber + 监督 fiber；`abstract class ChannelAdapter` 扩展点；两形态归并（§5.2） |
| **入站事件总线** | 有界队列、事件路由、背压 | buffered Channel + 事件结构体显式携带 `(account_id, channel_type, peer)` 上下文 |
| **路由/编排层** | binding 查表、触发器求值、编排 Task 调度 | 路由是纯函数（配置快照原子替换）；编排引擎见 §7 |
| **Agent 执行池** | 执行 agent turn（LLM 调用 + 工具循环） | per-session worker fiber：同一会话保序、跨会话并行；全局并发上限 |
| **工具层** | 工具注册、执行、审批、Skills | 注册表声明 `replay` 语义与 `risk` 级别（类型级字段）；SKILL.md 免重编译扩展 |
| **Provider 层** | LLM 网关 | provider 配置层（#214：`providers.<name>` 承载密钥/base_url/protocol，多 agent 共享；显式 protocol 解耦厂商与 wire 格式）；实例池（每 agent 绑不同 provider/model，热更新按配置重建，密钥轮换下个 turn 生效）；规格表编译期常量兜底缺省 base_url；可靠性外壳先对短暂错误有界重试，再推进 `agents.<name>.fallbacks`，不重放工具流程、不改写主模型选择 |
| **持久层** | 会话/任务/事件账本/审批/配置快照 | SQLite WAL 单写者；JSONL 转录归档；keyring |
| **管理面** | TUI + HTTP API 双入口 | §9 |

### 4.2 Crystal 实现要点（机制落到具体用法，均有 autobot 实证先例）

#### 4.2.1 Provider 重试与备用模型

参考 OpenClaw 的两阶段恢复、Hermes 的抖动退避与 Autobot 的单请求重试，Sebas 将可靠性收敛在 Provider 层，不改变 Agent ReAct 循环。

| 项目 | 当前契约 |
|---|---|
| 尝试顺序 | 主模型 → 按 `agents.<name>.fallbacks` 声明顺序逐个备用候选 |
| 单候选预算 | `retry.max_attempts` 含首次调用，默认 3，合法范围 1..10；各候选独立计数 |
| 可恢复错误 | HTTP 408/409/425/429、5xx，以及 socket、I/O、连接/读取超时 |
| 永久错误 | 401/403/其他 4xx、成功响应 JSON/结构错误、本地传输守卫：不重试也不切备用 |
| 退避 | 指数增长并加抖动；`initial_delay_ms`/`max_delay_ms` 有界，默认 1000/8000 |
| Provider 等待提示 | 识别 `Retry-After` 秒数和 HTTP 日期；非有限、负数或超过 86400s 视为无提示；超过 `max_delay_ms` 时停止等待当前候选 |
| 备用模型 | 同 provider 可省略 `provider`；跨 provider 必须显式声明且从各自 vault 命名空间取密钥 |
| 状态边界 | 回退只作用于当前补全，不改 agent 主模型；下一次补全重新从主模型开始 |
| 副作用边界 | 只重发当前单次补全，不自动重放已执行的工具或整个 turn |
| 可观测性 | 重试等待与备用切换写日志；最终错误保留逐候选失败摘要，不记录凭据或响应正文；每次补全经 `llm.request.*` 事件上报指标，`retry_count`/`fallback_count` 与最终 `model` 独立暴露（M7.5，#452/#455） |

旧配置无需增加字段即获得默认三次短暂错误重试；`fallbacks` 缺省为空，不自动发现或选择备用模型。

**上游内容级错误与工具面边界**：部分聚合端点会把「模型请求了本会话未提供的工具」作为普通
`content`（HTTP 200）返回，而不是错误状态。Sebas 在 Runtime 的普通轮识别这类受控文案
（`Providers::ErrorText`），不把上游英文原文当最终回答透传，也不回显响应正文：把该文本作为
assistant 消息保留，追加固定 user 回注（工具调用未执行；只能用系统提示列出的工具或直接回答），
再进入下一轮模型调用，让模型自我纠正。回注占用一次工具轮；轮数耗尽后仍收到该文案才返回中文
失败提示，并由 `turn_status`/`e2e_harness` 记为 provider 失败轮。普通已解析工具调用的失败走
`tool result (…): error: …` 回注，不在本分支。

主 turn 的工具协议提示（`tool_protocol_prompt`）声明：本会话只存在清单列出的工具、没有
shell/bash/terminal（除非列出）、能力问题只按清单回答、禁止 native tool/function calling；
默认工具面不因 `tools.allow: ["*"]` 增加 `command.exec`，需要命令执行时须显式开启
`command.exec` 并走审批。提示同时声明主 turn 的终答由 gateway 自动发回当前会话来源，
不得调用 `message.send` 回复当前会话（只用于异 peer/账号）；Runtime 为主循环 `ToolContext`
置 `auto_deliver_final_reply=true`，`message.send` 对解析后 `(channel, account, peer)` 与
`MessageSource.from_session_key` 来源三元组相同的调用返回永久拒绝 `self_send_blocked`
（gateway 自动投递时构造的 ctx 保持 false，内部会话键无外部来源不受影响），避免用户同时
收到工具消息与自动投递终答两条。失败提示口径由 `Providers::ErrorText.provider_failure_reply?`
统一，避免 Runtime 与 e2e 漂移。

**传输守卫（CWE-319）**：provider 请求默认只允许 `https://`，以及环回地址（`localhost` / `127.0.0.1` / `::1`）的 `http://`。指向非环回主机的明文 HTTP 会被本地守卫拒绝，错误归为永久错误：不重试、不切备用。

确实无法提供 TLS 的局域网或自建 relay，可在对应 provider 上显式设置 `allow_insecure_http: true` 放行；装配时写一条 WARN 日志提示「api_key 将明文过网」。该开关不改变环回放行规则，也不影响其他 provider。

| Crystal 特性 | 用在哪 | 先例（autobot 笔记 §9 实证 14 条） |
|---|---|---|
| **fiber + spawn** | fiber-per-account（连接监督）、per-session worker、subagent | `cli/gateway.cr:76` 命名 fiber；`channels/manager.cr:49-61` 每渠道一 fiber；`agent/subagent.cr:83` 每任务一 fiber |
| **buffered Channel（有界队列）** | 事件总线、结果传递；满时 send 阻塞=协作式背压，无需锁 | `bus/queue.cr:12-15` capacity=100 |
| **select + timeout** | 消费循环可停机、OAuth 回调等待、审批等待 | `bus/queue.cr:32-43`、`auth.cr:102-108` |
| **编译期宏** | 配置 schema 样板生成（N 渠道 × N 账号 × 校验） | `config/schema.cr:506-517` `{% for %}` 批量生成 provider 匹配 |
| **union alias + case/in** | 事件类型分派（InboundMessage / OutboundEvent / TriggerEvent…） | `bus/events.cr:122` + `channels/manager.cr:194-197` |
| **abstract class** | ChannelAdapter / Provider / Plugin / ToolObserver 扩展点 | `base.cr:19`、`provider.cr:14`、`plugin.cr:40` |
| **record（值语义）** | 事件、DTO、Task checkpoint | `bus/events.cr:116-122` record TurnEnded |
| **typed rescue 转值** | 错误不炸进程：工具错误转 `ToolResult.error`，LLM 错误转 Response | `http_provider.cr:83-87`、`registry.cr:75-123` |
| **无限重连循环惯用法** | 账号连接生命周期：`@running` flag + while + begin/rescue/sleep（指数退避） | `zulip.cr:44-60`、`slack.cr:41-64` RetryBackoff 5s→60s |
| **显式消息传递** | 上下文经结构体传递，**不用隐式全局可变状态**（Hermes contextvar 教训的反面：scope 由类型/构造器保证） | Hermes §8 反面教训 2：「隐式 scope 的漏」 |

#### 4.2.2 web 工具面的契约定案（M7.6-WP2 #482 / WP3 #483）

`web.fetch` 与 `web.search` 的输入输出契约见 [proposals/web-search-fetch.md](../proposals/web-search-fetch.md) §6；该提案对若干行为留白，
实现时按下列口径定案，后续改动须显式改这一节，不要靠读代码反推。

| 未规定项 | 定案 | 理由 |
|---|---|---|
| `count` 如何到达 provider | 不映射为 provider 请求参数；按页取回后在工具侧 `results.first(count)` 切片 | SearXNG JSON API 没有条数参数，请求 `pageno` 只会改变命中的页而不是条数 |
| 搜索结果的 `truncated` | 仅表示「provider 给的比这次要的多、被切掉了」；与 `web.fetch` 的 `truncated`（正文字符切片）同名不同义 | 两个工具的“截断”来源不同，混用会让模型误判数据完整性 |
| 非法 JSON / 缺 `results` | `provider_configuration_error`（提示检查 `search.formats`） | 这是实例配置问题，不是可达性问题；归到 `provider_unavailable` 会让运维去查网络 |
| 失败返回形态 | `ToolResult.error("<短码>: <消息>")`，与 `web.fetch` 同口径；消息不含搜索词与完整 URL | 契约 §13 禁记搜索词，错误文本会进日志与 tool result，按同等敏感处理 |
| 输出外壳 | 成功：开标记 `[UNTRUSTED_WEB_SEARCH provider=...]` + JSON + 闭标记；失败不带标记 | 与 `web.fetch` 同构，下游只需认一种包裹方式 |
| 「本机/私网目标不缓存」是否适用于搜索 | **不适用** | 那条规则约束的是抓取目标 URL；搜索 provider 默认就是本机 SearXNG（§7 默认 `127.0.0.1:8080`），照此推理会把搜索缓存整个关掉 |
| `language` 怎么进缓存键 | 键里放「请求带的 language（缺省为空）」，配置默认语言通过 provider 指纹入键 | 指纹含 `base_url` / `categories` / `language`，配置一改键全变；请求侧语言是另一个维度，必须独立入键 |
| `web.limits` 是否约束搜索 | 本包不实现客户端限流；只把 provider 的 429 映射为 `rate_limited` 且不重试 | `max_concurrent` / `requests_per_minute` 目前全仓无消费者，假装生效比不生效更危险 |
| `ProviderHealth` | 首版不做网络探测，`health` 只表示配置具备发起搜索的条件 | 每次 turn 都探测本机实例没有收益，可达性由失败矩阵在现场给出 |
| 搜索缓存类型 | 与抓取缓存分开（`SearchCache` / `FetchCache`）：条目形状与键成分都不同 | 合成一个类型会让「哪些字段参与键」变成隐式约定；两个实现都很短，重复成本低 |
| 装配状态 | **已接线**（M7.6-WP4 #484 / PR #631）：`GatewayWebFace#register_web_face` 每个 turn 按 `@config.web` 当前快照注册，注册后仍受 `agent.tools.allow` 裁剪；不进 `Tools.default_registry`（Q1=A）。搜索与抓取缓存经 `Tools::Web::Face` 跨 turn 复用，`web.cache` 指纹变化才重建 | 每 turn 重建注册表是热更新生效的实现方式；缓存若跟着重建，「同一 URL / 查询命中缓存」会静默失效 |
| 接线前置：工具参数脱敏 | 接线前必须把 `query` **与** `url` 加入 `Registry::SENSITIVE_KEYS`（`src/tools/registry.cr`） | `Executor` 的 `args=` 行会原样打印参数：搜索词与 `web.fetch` 的完整 URL（含 path 与 query）都属 §10/§13 禁止入日志的内容；只加 `query` 会漏掉 `web.fetch` |

### 4.3 进程模型
- **单常驻进程**为主：渠道连接、编排引擎、agent 池、HTTP API、IPC server 全在一个进程（OpenClaw 单 Gateway 模式；Hermes 教训：多进程共享单 SQLite 是运维痛点——本平台单进程天然规避，CLI/TUI 以客户端身份连入而非直开数据库）。
- 并发模型去 autobot 全局单 Loop（autobot B3：`cli/gateway.cr:76` 唯一 agent-loop fiber，一个慢 turn 阻塞所有会话含 cron/subagent 汇报）：**per-session worker 池**——会话首次入站时按 session_key 分配/复用 worker fiber，保证同会话顺序，跨会话/跨账号并行；worker 池有全局上限（防 fiber 失控，§8.3）。
- **无 JS Proxy 的应对**（Pi 笔记推论 §7.8）：文档 patch 不做自动记录，采用 **op-list 路线**——编排 DSL 的动作即操作序列，文档状态是其物化视图；agent 记忆文件用整文件写替换（autobot `memory.cr` 已是此模式）。
