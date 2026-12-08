# TUI 实时运行指标：上下文、TTFT、tokens/s 与缓存命中率

> 状态：**accepted**（2026-12-02 定稿）；实现排期 M7.5，工作包 #451–#455。
> Tracking：[#449](https://github.com/ShiningRay/sebas/issues/449)；[裁决评论](https://github.com/ShiningRay/sebas/issues/449#issuecomment-7345404162)。
> 修订记录：2026-12-02 初稿；2026-12-02 按 Q1=A/Q2=A/Q3=A 与 #439 attempt 归属约束定稿。
> 本文职责：定义 TUI 运行指标的语义、数据契约、四层链路与降级规则；实现 WBS 与排期由 M7.5 工作包承载。

## 1. 背景与现状

TUI 需要回答四个运行问题：当前上下文有多大、首个 token 多久到达、模型实际生成多快、前缀缓存是否命中。当前实现无法完整回答：

- 生产 `HttpProvider` 只提供非流式 `complete(messages)`，没有首个 token 时间点。
- `Providers::Completion` 只有 `text/error`，provider 返回的 token usage 被丢弃。
- `AgentRuntime` 的 `llm.request.after` 将 `usage` 固定写成空对象。
- IPC 没有 LLM 请求开始、进度、完成、失败事件，也没有指标快照命令。
- 当前 TUI 只打印原始事件行，没有按会话维护指标状态。
- #439 合入的 `ResilientProvider` 会在一次 runtime 调用内部执行有界重试与备用模型切换；指标必须按 attempt 采集，不能把退避等待或跨模型 token 混算。

因此，这不是单点 UI 改动，而是 Provider → AgentRuntime → IPC → TUI 的纵向功能。

## 2. 目标

首版交付以下可观察结果：

1. TUI 为当前选中会话显示最近一次 LLM 请求的上下文 input tokens；请求进行中不显示本地估算。
2. 请求进行中显示 TTFT 与实时 tokens/s；请求结束后显示 provider usage 校准值。
3. provider 返回缓存 usage 时显示单次缓存命中率，快照同时提供最近 5 次均值。
4. 所有指标明确区分实时估算、provider 权威值与不可用。
5. IPC 断线、事件丢弃或 TUI 重连后，可通过快照恢复当前指标。
6. 重试与备用模型切换按 attempt 归属，最终成功 attempt 的指标作为当前请求结果，retry/fallback 次数独立暴露。
7. 不改变现有工具循环、hook、审批、调度与 transcript 语义。

## 3. 非目标

- 不做 Web UI、历史指标持久化、成本账单或跨会话聚合。
- 不引入 tokenizer 依赖，不承诺本地 token 估算与 provider 完全一致。
- 不推送 prompt、completion 正文或工具参数到指标事件。
- 不因指标展示自动触发 compaction、模型切换或缓存策略调整。
- 不在首版把多轮工具调用合并为一个 turn 级 tokens/s。
- 不替换生产 `CrystalLLMProvider` 装配路线。

## 4. 指标定义

### 4.1 上下文大小

`context_input_tokens` 表示当前 LLM 请求的输入 token 数。

- 请求完成后：优先取 provider 归一化 usage 的 input tokens，标记为权威值。
- 请求进行中：不显示本地估算，等待 provider usage 到达；没有当前值时显示 `n/a`。
- provider 不返回 usage：保留最后一次已知值并标记 `stale`；没有已知值时显示 `n/a`。
- 首版只展示 tokens 绝对值，不展示上下文窗口百分比。模型上下文窗口缺少可靠单源，不按模型名猜测。

### 4.2 TTFT

TTFT 定义为从 provider 请求开始到**首个非空文本 delta** 的耗时。

- 使用单调时钟 `Time.instant`，不使用墙上时钟。
- 请求开始时间在 Runtime 调用 provider 前记录；首个文本时间在流式解析器收到首个非空文本时记录。
- role-only、keepalive、空 delta、usage-only chunk 不计为 TTFT。
- 当前工具调用是模型输出文本中的 JSON 块，本身就是文本 delta，计入 TTFT；未来改用原生 `tool_calls` 字段时再单独定义。
- 非流式 provider 或流式降级路径无法测得 TTFT，显示 `n/a`。

### 4.3 tokens/s

单次请求的生成速度优先使用 provider usage 校准：

```text
generation_ms = finished_at - first_text_at
tokens_per_second = output_tokens / (generation_ms / 1000)
```

- 请求进行中：用已接收文本的本地 token 估算除以 `now - first_text_at`，标记为实时估算。
- 请求完成后：用最终成功 attempt 的 provider `output_tokens` 与真实生成时长计算权威值。
- `generation_ms <= 0`、`output_tokens` 缺失或为非正数时显示 `n/a`。
- 首版不把 TTFT 计入生成时长；UI 同时展示 TTFT，避免把首 token 延迟混进吞吐。
- 重试退避、备用模型切换与失败 attempt 的时间/token 不计入最终成功 attempt 的生成速度；`retry_count` 与 `fallback_count` 独立展示。

### 4.4 缓存命中率

```text
cache_hit_rate = cached_input_tokens / total_input_tokens
```

归一化规则：

| Provider | 全部输入 tokens | 缓存读取 tokens |
|---|---|---|
| OpenAI-compatible | `prompt_tokens` | `prompt_tokens_details.cached_tokens` |
| Anthropic | `input_tokens + cache_read_input_tokens + cache_creation_input_tokens` | `cache_read_input_tokens` |

- 缓存写入 token 计入分母，不计入命中分子。
- provider 未返回缓存字段时显示 `n/a`，不显示 `0%`。
- 分母为 0 或缓存读数非法时显示 `n/a`。
- 事件与 TUI 主栏展示当前/最近一次请求的命中率；快照额外提供最近 5 次已完成请求的均值，样本不足时显示 `n/a`。

### 4.5 状态标记

| 标记 | 含义 |
|---|---|
| 无前缀 | provider 权威值 |
| `~` | 本地实时估算 |
| `stale` | 上次请求的旧值，当前请求尚未产出新值 |
| `n/a` | 当前 provider、协议或响应无法提供 |

缺失数据不得渲染成 0。

## 5. 总体链路

```text
HttpProvider SSE
  → Providers::Usage / Completion metrics
  → AgentRuntime request events
  → IPC llm.* events + llm.metrics.snapshot
  → TUI per-session metrics bar
```

各层职责：

- Provider 只负责协议解析、usage 归一化与时间点采集。
- AgentRuntime 负责请求身份、会话归属、轮次与事件发布。
- IPC 负责低延迟广播与重连快照，不重新计算指标。
- TUI 只负责选中会话的状态展示，不推断 provider 语义。

## 6. Provider 契约

### 6.1 归一化 usage

新增 provider 无关的 usage 值对象，至少包含：

- `input_tokens`
- `output_tokens`
- `cached_input_tokens`
- `cache_creation_input_tokens`
- `thinking_tokens`（可选，首版可保留但不展示）

所有字段均可空；空表示 provider 未报告，不表示 0。

### 6.2 流式接口

在保留 `complete(messages)` 兼容入口的同时，新增流式入口。流式事件至少区分：

- `started`：请求已发出。
- `text_delta`：收到非空文本增量。
- `completed`：响应成功结束，携带归一化 usage。
- `failed`：请求失败或流式中断，携带稳定错误码。

默认实现可调用非流式 `complete` 并只产出 `completed`；生产 `HttpProvider` 必须实现真正的 SSE 流式路径。FakeProvider 可脚本化输出增量，用于确定性测试。

### 6.3 OpenAI-compatible

- 请求增加 `stream: true`；需要 usage 时设置 `stream_options.include_usage=true`。
- 解析 SSE `data:` 行，识别 `[DONE]`、错误帧与最终 usage chunk。
- 首个非空 `choices[].delta.content` 记录首文本时间。
- 最终 usage 映射到归一化字段；最终 chunk 的 `choices` 可能为空，不能因空 choices 提前结束。

### 6.4 Anthropic

- 请求增加 `stream: true`。
- `message_start` 读取初始 usage；`content_block_delta` 的 `text_delta` 记录首文本时间。
- `message_delta` 更新 output usage；`message_stop` 结束。
- 分别读取 `input_tokens`、`cache_read_input_tokens`、`cache_creation_input_tokens`，按 §4.4 计算总输入。

### 6.5 失败与超时

- HTTP 非成功、SSE 错误帧、JSON 解析失败、读超时与中途断流统一转成失败事件。
- 不把已收到的部分文本伪装成成功 completion。
- 流式失败后保留已测得的 TTFT 和实时估算，但 usage 与最终 tokens/s 显示 `n/a`。

### 6.6 ResilientProvider 的 attempt 归属

#439 的生产 provider 可能在一次 `complete` 内重试或切换备用模型。指标契约因此必须满足：

- 每次 attempt 独立记录开始、首文本、结束、usage、模型与错误。
- runtime 请求结果归属**最终成功 attempt**；失败 attempt 不污染最终 TTFT、tokens/s 与缓存命中率。
- 退避等待不计入最终 attempt 的 TTFT 或生成时长。
- `retry_count`、`fallback_count` 与最终 `model` 作为独立字段暴露，便于解释性能变化。
- 全部 attempt 失败时，请求失败事件可保留最后一次 attempt 的已测得指标，但 usage 与最终 tokens/s 显示 `n/a`。

### 6.7 实现落地（#451 / M7.5-WP1）

- `Providers::Usage`（src/providers/stream.cr）承载 §6.1 五字段 + 归一化
  `total_input_tokens`；`from_openai` / `from_anthropic` 分别按 §4.4 口径算总输入与
  缓存命中率，缺字段保持 nil，负数/非数值抛 `UsageError`。
- `StreamEvent` 四类 + `StreamDefaults`：未覆写 `stream` 的 provider 只产
  started/单条 text_delta/completed，usage 为 nil（n/a），兼容原 `complete` 入口。
- `HttpProvider#stream`（src/providers/http_stream.cr）用 `HTTP::Client#exec` +
  `body_io` 逐行解析 SSE：OpenAI 带 `stream_options.include_usage`、识别
  `[DONE]`/错误帧/空 choices 尾块；Anthropic 合并 `message_start` 与
  `message_delta` usage。非成功 HTTP、错误帧、非 JSON、读超时与缺终止标记统一转
  `StreamFailed`，失败不带 usage 但保留已测首文本时间。
- `ResilientProvider`（src/providers/resilience.cr）按 §6.6 记 `AttemptMetrics`，
  `AttemptReport` 派生 `ttft_ms` / `generation_ms` / `tokens_per_second` /
  `cache_hit_rate`（缺数据即 nil）；`retry_count = attempt 总数 − 候选数`；
  已流出非空文本后的失败不再重试；`complete` 保留原行为并额外暴露 `last_report`。
- 测试：spec/providers 54 例（含 127.0.0.1 SSE 桩的 OpenAI/Anthropic 流式矩阵与
  虚拟钟 attempt 归属）。

## 7. AgentRuntime 事件

每次 LLM 请求生成稳定 `request_id`，并与 `session_key`、`turn_id`、`round` 绑定。

### 7.1 `llm.request.started`

载荷包含：

- `request_id`、`session_key`、`turn_id`、`round`
- `provider`、`model`、`message_count`
- `started_at`、可选的 `estimated_input_tokens`

### 7.2 `llm.request.progress`

只发布指标，不发布文本正文。建议节流 200–250ms，并在首个文本 token 时立即发布一次。

载荷包含：

- `request_id`、`session_key`
- `ttft_ms`（首个文本后可有）
- `elapsed_ms`
- `estimated_output_tokens`
- `estimated_tokens_per_second`

### 7.3 `llm.request.completed`

载荷包含：

- `request_id`、`session_key`、`turn_id`、`round`
- `duration_ms`、`ttft_ms`、`generation_ms`
- 归一化 usage
- `tokens_per_second`、`cache_hit_rate`

### 7.4 `llm.request.failed`

载荷包含：

- `request_id`、`session_key`、`turn_id`、`round`
- `duration_ms`、已测得的 `ttft_ms`（如有）
- 稳定 `error_code`，不包含 prompt、completion 或凭据

现有 `llm.request.after` hook 继续保留，`usage` 改为真实归一化 usage；指标事件不替代 hook 语义。

## 8. IPC 契约

### 8.1 capability

新增 `llm.metrics` capability。旧 TUI 不声明该 capability 时不接收 LLM 指标事件；新 TUI 在 hello 中声明，IPC `VERSION` 不变。

### 8.2 事件

复用 `events.subscribe`，新增：

- `event.llm.request.started`
- `event.llm.request.progress`
- `event.llm.request.completed`
- `event.llm.request.failed`

事件只作低延迟提示。`EventTap` 满则丢弃的策略不变，TUI 必须通过快照对账。

### 8.3 快照命令

新增只读命令：

```json
{"type":"llm.metrics.snapshot","id":"...","session_key":"agent:main:local:tui:operator"}
```

返回当前活跃请求；若当前无活跃请求，返回该会话最近一次请求的终态。快照至少包含：

- `session_key`
- `active`：当前是否有活跃请求
- `last_request_id`：最近一次已完成或活跃请求身份
- `request`：当前或最近一次请求的指标快照
- `recent_5`：最近 5 次已完成请求的均值样本与有效数量
- `server_time`

快照保存在进程内的有界注册表，按会话保留最近一次请求与最近 5 次均值；进程重启后允许为空，不承诺历史恢复。TUI 重连后按 `last_request_id` 跳过已应用请求，避免重复累计。

## 9. TUI 展示

### 9.1 指标栏

在对话区与输入区之间增加可折叠指标栏，默认展开：

```text
ctx ~12.4k | ttft 380ms | 42.1 tok/s | cache 76%
```

- `ctx`：当前/最近请求的 input tokens；请求进行中不估算。
- `ttft`：当前请求测得或最近一次权威值。
- `tok/s`：实时估算或最终权威值。
- `cache`：当前/最近一次请求的缓存命中率；最近 5 次均值在展开详情中显示。
- 无数据时显示 `n/a`；旧值显示 `stale`。

交付顺序按 Q2=A：先交 Provider + Runtime + IPC + 快照，TUI 暂可用 CLI 打印验证；指标栏在 M7.3 TUI 布局稳定后接入，不阻塞后端契约交付。

### 9.2 会话隔离

- 只应用 `session_key` 等于当前选中会话的事件。
- 同一会话的新 `request_id` 覆盖旧请求显示；旧 `request_id` 的迟到进度事件必须忽略。
- 切换会话时立即调用 `llm.metrics.snapshot`，不沿用上一会话指标。
- IPC 重连后重新拉快照，再恢复事件应用。

### 9.3 多轮工具调用

每次 provider 调用都是独立请求。TUI 显示当前/最近一次请求，不把工具执行时间计入 tokens/s，也不把多轮 usage 累加成一个速度值。

### 9.4 实现落地（#454，2026-12-08）

指标栏落在 Agent Tab 的正文区底部，按显示行数让对话区收缩，不压输入框：

- 状态层 `src/admin/tui/metrics_state.cr`：按 `session_key` 隔离的 `MetricsBook` +
  `LlmMetrics`，折叠 started/progress/completed/failed 四类事件；`request_id`
  与当前请求不一致即丢弃（迟到进度与旧终态都在内）；`progress` 不写 usage，
  故请求进行中 `ctx` 保持 `n/a`；事件断流超过 `STALE_AFTER`（5 秒）标 `stale`；
  最近 5 次采样窗口的均值只对**有值**字段求平均，失败请求不入窗口。
- 快照对账：切会话、`transcript` 游标断档（丢帧）与重连各拉一次
  `llm.metrics.snapshot`；同一 `last_request_id` 已应用则忽略，不回退新值。
- 渲染层 `src/admin/tui/widget/metrics_bar.cr`：折叠一行 `ctx / ttft / tok/s /
  cache` + 状态后缀（进行中/失败 `stale`），`Ctrl-L` 展开三行（模型、provider、
  轮次、输出 tokens、最近 5 次均值、对账状态）；宽度低于 48 列只留吞吐。
- 未实测：§11.2 的真机验收需要真实 provider 凭据与终端截图，本卡只在无头后端
  上跑通状态与渲染单测（含端到端 gateway 的 `spec/admin/tui/` 用例），真机
  截图与录屏登记为后续验收项。

## 10. 安全与隐私

- 指标事件不包含 prompt、completion、工具参数、API key、endpoint 或凭据引用。
- `provider` 与 `model` 仅用于显示当前请求身份。
- IPC 继续使用现有回环绑定、hello token 与 capability 协商。
- 指标注册表有界，避免长期运行按会话无限增长。

## 11. 验收标准

### 11.1 自动化

- OpenAI-compatible 与 Anthropic SSE 解析单测覆盖首文本、usage-only 尾块、错误帧与断流。
- usage 归一化单测覆盖缓存读写、缺失字段、零分母与非法负数。
- TTFT、generation_ms、tokens/s、cache_hit_rate 计算单测。
- Runtime 事件单测覆盖 `request_id`、轮次、节流与失败路径。
- ResilientProvider 单测覆盖重试、备用模型、最终成功 attempt 归属与 retry/fallback 计数。
- IPC 快照单测覆盖活跃请求、最近终态、最近 5 次均值、未知会话与有界淘汰。
- TUI 状态单测覆盖请求进行中不估算上下文、`stale`、`n/a`、会话切换与迟到事件。

### 11.2 真机验收

- 使用真实 provider 发起至少一次文本回复，TUI 显示 TTFT、tokens/s、上下文 tokens。
- provider 支持缓存时显示非 `n/a` 的命中率；不支持时明确显示 `n/a`。
- 工具调用轮中每次请求分别更新指标，工具执行时间不计入生成速度。
- 重试或备用模型切换时，最终指标只归属成功 attempt，retry/fallback 计数可见。
- 断线重连后指标栏从快照恢复，不保留其他会话数据，不重复累计已应用请求。
- 旧 TUI 不声明 `llm.metrics` 时行为不变。

## 12. 已裁决问题

1. TTFT 定义为首个非空文本 delta；当前工具调用 JSON 属于文本 delta。
2. 事件与主栏展示单次缓存命中率，快照额外提供最近 5 次均值。
3. 先交付 Provider + Runtime + IPC + 快照，TUI 栏在 M7.3 布局稳定后接入。
4. 请求进行中不显示上下文 token 估算，等待 provider usage。
5. 使用独立 `llm.metrics` capability 与 `llm.metrics.snapshot` 命令，不升 IPC `VERSION`。
6. 流式失败允许保留已测得的 TTFT/实时估算，最终 usage 与 tokens/s 显示 `n/a`。

## 13. 与既有文档的关系

- [tui-conversational-console.md](tui-conversational-console.md)：本提案扩展其 UI 信息架构与 IPC 事件，不改变对话入口契约。
- [spec/09-admin-protocol.md](../spec/09-admin-protocol.md)：接受设计后需回写 `llm.metrics.snapshot` 与 LLM 指标事件。
- [spec/04-architecture.md](../spec/04-architecture.md)：接受设计后需回写 provider 流式与 request 指标契约。
- [spec/12-plugin-layer.md](../spec/12-plugin-layer.md)：`llm.request.after` 的 usage 语义与本提案保持一致。
