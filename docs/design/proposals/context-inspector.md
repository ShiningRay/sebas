# 上下文检查器：模型上下文内容与逐段来源检视（sessions.context）

> 状态：**accepted**（2026-12-26 定稿）；实现进度以 M13.1 期子卡 #1269 为准。
> Tracking：[Proposal #1254](https://github.com/ShiningRay/sebas/issues/1254)；期子卡 [#1269](https://github.com/ShiningRay/sebas/issues/1269)。
> 工作包：WP1 [#1270](https://github.com/ShiningRay/sebas/issues/1270)、WP2 [#1271](https://github.com/ShiningRay/sebas/issues/1271)、WP3 [#1272](https://github.com/ShiningRay/sebas/issues/1272)。
> 裁决：[accepted-design 与 Q1–Q4](https://github.com/ShiningRay/sebas/issues/1254#issuecomment-8082401289)｜
> [改排 M13 补充裁决](https://github.com/ShiningRay/sebas/issues/1254#issuecomment-8082447789)｜
> [Triager 研判](https://github.com/ShiningRay/sebas/issues/1254)。
> 关联：[会话与记忆](../spec/06-session-memory.md)、[管理协议](../spec/09-admin-protocol.md)、
> [安全模型](../spec/10-security.md)、[上下文管理可插拔](pluggable-context-management.md)（#159）、
> [Agent 配置自省](agent-config-self-view.md)（#1131）、[话题段压缩](topic-segment-compaction.md)、
> [动态压缩触发](compaction-token-trigger.md)、[主程序自动更新](self-update.md)。
> WBS：[m13-context-inspector.md](../plan/wbs/m13-context-inspector.md)。
> 修订记录：2026-12-26 初稿。Maintainer 先裁「通过 1254 排 M12」，随后改裁「改到m13」：
> 归宿由 M12.11 改为 M13.1，Q1–Q4 维持推荐默认（A/A/A/B）不变。

## 1. 背景与事实边界

2026-12-26 在 `origin/main` `4d3c1efd` 复核源码、提案与 issue 状态（未重跑产品 spec）：

- Provider 接口只接收消息列表：`Provider#complete` / `#stream`（`src/providers/providers.cr`）签名仅收
  `messages : Array(Message)`，不单独传 tools 参数；工具能力由 `tool_protocol_prompt`
  （`src/platform/cli/gateway_dispatch.cr`）以 fenced JSON 文本协议写进 system prompt。
- 当前 `turn_system_prompt`（`src/platform/cli/gateway_skills.cr`）已收 `config` 参数，实际拼接顺序固定为：
  身份块（非空时）→ 三层记忆 SOUL / MEMORY / USER（`memory_injection_text`）→ 技能索引与更新提示 →
  工具协议 → `roster` 名册段（当生效工具面 `registry.find("agents.list")` 存在时，`AgentRoster.prompt(config.agents)`）→
  前台转介（`front_desk` 时）→ `inbound_drops`（`inbound_drops_prompt` 非空时）。各段以 `\n\n` 连接。
- history 由 `turn_history`（`src/platform/cli/gateway_topic.cr`）调 `TopicPrefix.build`
  （`src/platform/cli/topic_prefix.cr`）组装：有 sealed 段且非分身时 = 最近 `prefix_segments`（默认 3）段摘要
  （拼成一条 `role="system"` 消息）+ 当前 open 段原文按 `memory.window`（默认 50）截尾；否则全部原文截尾。
  原文行映射统一经 `TranscriptMessages`（`src/agents/transcript_messages.cr`）：`agent→assistant`、`tool→user`，
  带来源的行前置首行 `[source ...]` 标记。
- **真实路径上的写副作用（preview 绝不能直接调用）**：
  - `skill_index_notice`（`src/platform/cli/gateway_skill_review.cr`）每次调用先写 `seen[session_key]` 再判返回值，
    预览直调会吃掉下一真实 turn 的「技能索引已更新」提示。
  - `inbound_drops_prompt`（`src/platform/cli/gateway_inbound_drops.cr`）读出未通知 `inbound_drops` 行后立即调
    `mark_inbound_drops_notified` 标记已通知，且提示不写 transcript；预览直调会消费一次性提示。
  - `token_trigger_messages` 命中阈值会真实调用 `SegmentSealer.seal` 封口。
- **配置快照不统一**：`identity_injection_text` 与 `memory_injection_text` 仍内部读 `Config::CURRENT.get`；
  `token_trigger_messages` 虽把 `config_snapshot` 传给 `turn_system_prompt`，其 `Settings.resolve` 仍读
  `Config::CURRENT.get`（`src/platform/cli/gateway_topic.cr`）。
- **轮内与转写不一致**（`src/agents/runtime.cr`）：ReAct 轮内发给 provider 的工具结果是 `role="user"`、正文
  `"tool result (<tool>): <outcome>"`，落 `transcripts` 的却是 `role="tool"`、正文 `"<tool>: <outcome>"`；
  中间轮 assistant 工具调用文本与 steer drain 文本不直接落 `transcripts`（最终回复由 `gateway.cr` 在
  `runtime.run` 返回后写 `role="agent"`）；工具轮达 `MAX_TOOL_ROUNDS`（8）后第 9 次请求在副本末尾追加
  round limit user 提示，不改主 `messages`。
- **插件注入**（`src/plugins/hook_dispatcher.cr`）：`llm.request.before` 非空 `system_append` 被宿主前置为独立
  第一条 system 消息。`gate` 按订阅者同步链式替换 payload（`current = verdict.payload || current`，
  `transformable: false`），有 `memo`（按 `idempotency_key`）与 `budget`；多插件接力时最终字符串不能只归给一个插件。
- **provider wire 改写**：OpenAI（`complete_openai` / `stream_openai`）原样发送 `[{role, content}]`；Anthropic
  （`complete_anthropic` / `stream_anthropic` 与 `normalize_anthropic_messages`）把所有 system 用 `\n\n` 提为
  顶层 `system`、非 assistant 归 `user`、相邻同角色用 `\n\n` 合并，空轮次或首条 `assistant` 时补 user `(continue)`，
  固定 `max_tokens: 4096`。
- 管理面命令经 `Commands::REGISTRY` 单源派生 IPC 同名与 HTTP `/api/v1/<name>`（`src/admin/service/command_definition.cr`），
  `CommandDefinition` 的 `anonymous` 默认 `false`。`spec/admin/commands_manifest_spec.cr` 在 `4d3c1efd`
  基线为 **80** 条；新增 `sessions.context` 时按合并时 `origin/main` 最新基线 +1 同步。

## 2. 目标与非目标

目标：

- 给运维者一个按 `session_key` 检视「模型上下文包含什么、每段来源是什么、什么没进来、占多少 token、
  是否将触发压缩」的只读管理面命令 `sessions.context`。
- 同时提供严格零副作用的 `preview`（重建预览）与忠实还原单次请求的 `observed`（实发请求快照）两种视角，
  响应显式标注 `mode`，绝不混称。
- 来源精确到段、行、文件与 `parts[]` 字符区间；未进上下文的内容（被窗口/条数/段数/预算/白名单排除）单列原因。
- 给出按 provider 协议归一的线上 `wire` 形态，合并或提升后的每段内容可回溯到原始 `messages` 下标。

非目标：

- 改变真实 turn 的 prompt 文本、工具面、压缩触发规则、`session.compact.*` 或 `llm.request.*` hook 契约。
- 把 `sessions.context` 注册为 Agent 工具，或允许匿名读取（Q3=A）。
- `observed` 快照落盘或跨重启持久化；对捕获上下文做「零重新执行检索/插件」的可重放审计（归 #1157）。
- 实现 #159 的 `ContextBuilder` / `SessionCompactor` 插件扩展点；本检查器不依赖也不阻塞 #159。
- 主仓内实现 `sebas-web` 前端面板或独立 `sebas` CLI 子命令（前端在 `ShiningRay/sebas-web` 独立仓另立卡/PR；
  CLI 可经既有 `sebas ipc` 调用管理命令）。

## 3. 裁决记录

Maintainer 指令「按推荐方案提 Proposal issue」形成推荐默认；随后明确指令「通过 1254 排 M12」，
最后改裁「改到m13」。定稿口径如下：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | `preview` + `observed` 双视角都做 | 按 WP1→WP2→WP3 分包交付；WP1+WP2 合入后即可用 `preview` |
| Q2=A | `observed` 内存 ring buffer 默认开启 | 每会话 8 次、全局 300 次、单请求 512 KiB 上限；FIFO 淘汰并计 `dropped_count`；不落盘、重启清空 |
| Q3=A | 仅运维者管理面调用 | 命令 `sessions.context`（IPC + HTTP GET），`anonymous: false` 强制 token 鉴权；不进 Agent 工具表 |
| Q4=B | `observed` 下插件链只读逐订阅者 trace | 记录各插件处理前后 `system_append`（或 sha256 与增量），不改 `gate` 替换与 memo 语义；`preview` 不执行插件 |
| 排期 | 纳入 M13（v0.11.0）子期 M13.1 | 原 M12.11 排期作废；Automation order `[13, 1, n]`，排在 M13 主期 `[13, 0, n]` 之后；active 主线仍为 M11 |
| 纠正 1 | 命令 manifest 基线动态对齐 | 以合并时 `origin/main` 的 `commands_manifest_spec.cr` 实际条数 +1（`4d3c1efd` 时为 80→81） |
| 纠正 2 | system 来源闭集补全 | 包含 `roster` 与 `inbound_drops`；`inbound_drops_prompt` 与 `skill_index_notice` 均须拆纯函数供 preview 使用 |

## 4. 视图模式与响应结构

### 4.1 两种模式

- **`preview`**：以查询时刻 DB 段/转写、`inbound_drops` 未通知行、磁盘记忆文件和**同一配置快照**重建
  「现在发起普通 turn 首轮会拼出的 `messages`」。严格零副作用：不调 `SegmentSealer.seal`（只调纯函数
  `TokenTrigger.evaluate`）、不写 `skill_index_seen`、不标记 `inbound_drops.notified_at`、不执行插件 gate、
  不写 transcript/DB。
  - `hook_system_append` 在 preview 中不生成伪造正文，只给 `limitations` 说明与当前订阅 `llm.request.before`
    的插件 id 列表（`hook_subscribers`）。
  - 可选 `simulate_incoming_text` 把模拟输入文本按 user 角色追加在重建 history 尾部参与预检，**不落库**。
- **`observed`**：读取进程内 ring buffer 中某次真实 provider 请求的快照。定位参数可选 `request_id`；
  不传时取该会话最近一条快照。响应附带 `capture.requests`（近期可切换请求索引：`request_id` / `turn_id` /
  `round` / `model` / `started_at` / `status`）与 `capture.dropped_count`。会话无快照或 capture 关闭时返回
  明确 `captured: false` 与原因（`not_captured` / `capture_disabled`），不当成空上下文成功预览。

### 4.2 响应骨架（`schema_version: 1`）

顶层与主要分区字段闭集如下（JSON 友好、键序稳定；未适用字段显式 `null`，不静默省略）：

| 字段 | 内容 |
|---|---|
| `schema_version` / `mode` / `generated_at` | 常量 `1`；`preview` 或 `observed`；RFC3339 生成时刻 |
| `session_key` / `agent_id` / `model` / `provider_protocol` | 目标会话与 agent；生效模型名；`openai` 或 `anthropic`（按 provider 适配协议判定） |
| `summary` | `message_count`、`total_chars`、`tokens_est`（全部消息合计）、`by_origin`（按 `origin_kind` 聚合的 token 与条数）；`observed` 另附 `usage_input_tokens`（可空）与 `estimate_ratio`（可空） |
| `compaction` | `enabled`、`prefix_segments`、`memory_window`、token 阈值解析值（`ratio` / `context_window` / `threshold_tokens`）及各自来源层（`default` / `global` / `agent`）；`open_segment`（`segment_id`/`seq`/`first_transcript_id` 或 null）、`sealed_count` |
| `compaction.token_trigger` | `preview` 预检：`would_trigger`、`estimate`、`calibrated`、`threshold`、`min_tokens`、`checks`（四条件逐项布尔与原因码）；`observed` 为 null |
| `messages` | 按模型输入顺序的消息数组，每项含下表字段 |
| `wire` | 线上归一结构（§6）；每项带 `source_indices` |
| `excluded` | `include_excluded` 为真时返回未进上下文的条目与原因列表，否则为 `[]` |
| `limitations` | 字符串数组；preview 固定声明不含轮内增量、不执行插件 `system_append` 及 `simulate_incoming_text` 是否模拟 |
| `capture` | `observed` 模式给 `enabled`、`captured`、`request_id`、`turn_id`、`round`、`status`、`dropped_count`、`requests[]`；preview 为 null |

`messages[]` 每项字段：`index`（从 0 起）、`role`（宿主传给 provider 的 role）、`origin_kind`、`origin_ref`、
`origin_detail`、`chars`（原文总字符数）、`tokens_est`（`TokenEstimate` 估算原正文）、`content`、
`content_truncated`（按 `max_chars_per_item` 截断时 true）、可选 `parts`（system 消息子段明细）或
`segments`（`segment_summary` 消息包含的各段明细）。`include_content=false` 或 `max_chars_per_item=0` 时
`content` 为 `""` 且 `content_truncated` 如实反映是否省略正文。

`parts[]` 每项含：`kind`（取 §5 中 system 类 `origin_kind`）、`origin_ref`、`start_char` / `end_char`
（该段正文在拼接后 system 字符串中的半开字符区间，不含段间分隔符 `\n\n`）、`chars`、`tokens_est`。
`segment_summary` 的 `segments[]` 每项含：`segment_id`、`seq`、`topic_title`、`first_transcript_id`、
`last_transcript_id`、`has_open_items`、`summary_chars`、`summary_tokens_est`。

`excluded[]` 每项含：`excluded_kind`（闭集 `prefix_segments` / `memory_window` / `memory_budget` /
`memory_inject_disabled` / `identity_inject_disabled` / `tools_allow` / `front_desk`）、`origin_ref`、
`origin_kind`、`tokens_est`（该未纳入项估算 token，工具排除项可为 null）、`detail`（说明文字）。

## 5. 来源闭集与标注规则

`messages[].origin_kind` 为以下 **17 值闭集**（同一消息只属于一个主 `origin_kind`，system 内部差异由
`parts[].kind` 细分；下表「来源类别」仅供阅读分组，不是响应字段值）：

| `origin_kind`（来源类别） | 触发与 `origin_ref` 形态 | `origin_detail` 要点 |
|---|---|---|
| `identity`（system） | 身份块非空时出现；ref 为 `identity:agents.<id>` | `identity.inject.enabled`/`time` 来源层、channel、时钟模式 |
| `memory_soul`（system） | 对应 `memory/injection.cr` 分层明细；ref 为文件路径 `SOUL.md` | 文件是否存在、`sha256`、预算及来源层、原始估算 token、`omitted_tokens` |
| `memory_memory`（system） | 同上；ref 为 `MEMORY.md` 路径 | 同上 |
| `memory_user`（system） | 同上；ref 为 `USER.md` 路径 | 同上 |
| `skills_index`（system） | 技能索引与提示；ref 为 `skills:<agent_id>` | 可见技能名列表、白名单过滤、是否带更新提示与新增技能名 |
| `tools_protocol`（system） | `tool_protocol_prompt`；ref 为 `tools:registry` | 生效工具名清单、各排除工具及原因（复用 `Tools::ViewProjection` / `Face` 差集） |
| `roster`（system） | `AgentRoster.prompt`（生效面含 `agents.list` 时）；ref 为 `roster:config.agents` | 名册条目数与截断说明（按当前配置快照生成，不重读全局） |
| `reception_referral`（system） | `Reception.referral_prompt`（`front_desk` 时）；ref 为 `reception:referral` | 前台转介常量段 |
| `inbound_drops`（system） | 未通知 drops 纯格式化；ref 为 `inbound_drops:<row_ids>` | 各行 `event_id`、`reason`、`bytes`、`peer`、`created_at`；标注一次性提示不写 transcript |
| `hook_system_append`（system） | 仅 `observed` 且 `system_append` 非空时作为首条 system；ref 为 `hook:llm.request.before` | Q4=B：按订阅顺序列各插件 `plugin_id` 与改后 `system_append`（或 sha256）与增量；`preview` 只列订阅插件名单 |
| `segment_summary`（history） | `TopicPrefix.summary_message`；ref 为 `segments:seq=...`（逗号分隔 seq） | 附 `segments[]` 明细；指出包含最近 N 段摘要 |
| `transcript_row`（history） | 来自 `transcripts` 的原文行；ref 为 `transcript:<id>` | `transcript_id`、`created_at`、原始 `role`、映射后 `provider_role`（`agent→assistant`、`tool→user`）、`source` 结构、是否带 `[source ...]` |
| `runtime_assistant`（轮内） | 本轮模型中间输出（仅 `observed`）；ref 为 `turn:<turn_id>:round:<n>` | 轮次序号；说明中间工具调用文本未直接落 transcripts |
| `runtime_tool_result`（轮内） | ReAct 回注 user 消息；ref 为 `transcript:<tool_id>`（关联到对应 tool 行时）或 `runtime:round:<n>` | 工具名与轮次；说明本轮包装 `"tool result (...)"` 与下 turn 历史 `<tool>: ...` 的差异 |
| `runtime_unavailable_tool`（轮内） | 工具不可用反馈 user 消息（仅 `observed`）；ref 为 `runtime:unavailable_tool:round:<n>` | 对应 `ErrorText.tool_unavailable_feedback`；关联 transcript 中 `unavailable tool:` 行（若有） |
| `runtime_steer`（轮内） | 轮边界 drain 注入（仅 `observed`）；ref 为 `steer:<turn_id>:<index>` | 来源 `steer_center.drain`；未直接作为 transcript 行写入 |
| `runtime_round_limit`（轮内） | 第 9 次请求临时追加（仅 `observed`）；ref 为 `runtime:round_limit:<turn_id>` | `MAX_TOOL_ROUNDS`（8）耗尽提示，只存在于该次请求 |

补充规则：

- `messages[]` 的角色映射与 `[source ...]` 首行标记必须来自 `TranscriptMessages`，不得另写转换逻辑。
- `TopicPrefix` 选择出的行与段直接携带对象 id 回填 `origin_ref`；不从正文内容反推 id。
- `observed` 中业务首段 system 用 turn 组装时保留的 `Part` 区间生成 `parts[]`（当 hook 前置了
  `system_append` 时，`hook_system_append` 是独立第 0 条 system 消息，不挤占业务 system 消息内部区间）。
- 配置来源层闭集沿用 `SelfConfigView`：`default` / `global` / `agent`（无法归属时 `unavailable`），
  不输出原始 YAML 或整份配置。

## 6. 线上 wire 投影

响应 `wire` 按目标 provider 的线上协议给出归一结构，并附 `provider_protocol` 字段：

- **OpenAI 协议**（`provider_protocol: "openai"`）：`wire` 为 `{"messages": [...]}`，每项含
  `role`、`content`、`source_indices`（指向 `messages[].index` 的单元素数组）。所有 `system`
  （含中间的 `segment_summary`）保留在原位置。
- **Anthropic 协议**（`provider_protocol: "anthropic"`）：`wire` 为
  `{"system": <合并字符串或 "">, "system_source_indices": [...], "turns": [...], "max_tokens": 4096}`。
  - `system` 把所有 `role="system"` 按序用 `\n\n` 连接（规则同 `normalize_anthropic_messages`）；
    `system_source_indices` 按连接顺序列出参与合并的消息 `index`。
  - `turns` 按序处理非 system 消息：`assistant` 保持 `assistant`，其余归为 `user`；相邻同角色用 `\n\n`
    合并为一条，`source_indices` 汇总参与合并的原 `messages[].index`（按序去重）。
  - 若合并后 `turns` 为空或首条 `turns[0].role == "assistant"`，在 `turns` 开头补
    `{"role": "user", "content": "(continue)", "origin_kind": "provider_adapter_placeholder", "source_indices": []}`。
  - `provider_adapter_placeholder` 只出现在 `wire.turns` 的补位项，不进入 `messages[]`，因此不计入 §5 的 17 值闭集。

## 7. sessions.context 管理面命令与安全契约

### 7.1 命令与入参

- 命令名 `sessions.context`，经 `Commands::REGISTRY` 单源注册：IPC 同名命令与 HTTP
  `GET /api/v1/sessions.context` 共享同一服务层实现；`anonymous: false`，不加入任何匿名白名单。
- 入参（全部经显式类型/范围校验，非法值返回 400 结构化错误，不静默回退默认值）：

| 参数 | 必填 | 默认与闭集 | 说明 |
|---|---|---|---|
| `session_key` | 是 | 非空字符串 | 会话不存在返回明确错误（404/400 按命令服务既有错误口径），不返回空成功上下文 |
| `mode` | 否 | 默认 `preview`；闭集 `preview` / `observed` | WP2 阶段 `observed` 尚未开放时显式返回结构化 `mode_not_supported`，绝不静默降级成 `preview`；WP3 全量开放 |
| `request_id` | 否 | 字符串，仅 `observed` | 指定快照 id；不存在返回明确错误；preview 传入非空值视为非法参数 |
| `include_content` | 否 | 布尔，默认 `true` | false 时正文置空，仅返回元数据与来源 |
| `max_chars_per_item` | 否 | 非负整数，默认 `4000` | 0 表示不带正文；单条超上限按字符数截断并置 `content_truncated: true` |
| `include_excluded` | 否 | 布尔，默认 `true` | false 时 `excluded` 返回 `[]` |
| `simulate_incoming_text` | 否 | 字符串（≤4000 字符），仅 `preview` | 模拟下一条 user 输入参与 token 预检；模拟文本只进入 `compaction.token_trigger` 计算基数与 `simulated_input_chars` 字段，**不改变 `messages[]`、不落库**，保证 `preview.messages` 恒为当前已存在上下文、可直接做逐字节对照 |

### 7.2 配置链 `context_inspect.capture.*`（WP3）

- 配置位置：顶层 `gateway.context_inspect.capture`（仅全局一块，不做 per-agent 分叉，避免同一 ring buffer
  跨 agent 混配容量语义）。字段闭集：`enabled`（布尔，默认 `true`）、`per_session`（正整数，默认 `8`）、
  `max_requests`（正整数，默认 `300`）、`max_request_bytes`（正整数，默认 `524288`）。
- loader 与 AMF `AgentManifestMapper` 相关校验：未知键、非布尔 `enabled`、非正整数或非整数容量一律拒绝装载，
  保留旧配置。热更新后新容量约束立即作用于后续写入；存量超出新上限时在下一次写入时按 FIFO 收敛（或读取时按新上限截断展示并如实计 `dropped_count`）。
- 单请求序列化字节超过 `max_request_bytes` 时整条不缓存并累计 `dropped_count`；`enabled: false` 时零内存写入。

### 7.3 安全、日志与不变式

- 权限：HTTP 无 token 返回 401（沿用 `http/server.cr` 统一鉴权）；IPC 走既有管理面认证；不进匿名白名单。
- 脱敏：绝不输出 provider `base_url`、api_key/token/密码/私钥/vault 明文或环境变量值。
- 日志与账本：命令调用只记 `session_key`、`mode`、条数、总估算 token 与结果状态（及拒绝原因类别）；
  消息正文、记忆正文、hook trace 正文与 `system_append` 正文一律不写日志或账本。
- 工具面不变式：`sessions.context` 不进入 `Tools::Registry` / `Tools.default_registry` /
  `Reception::READ_ONLY_TOOLS` / fork `DEFAULT_READ_ONLY` / workflow `KNOWN_TOOLS`。
- 命令表征基线：`spec/admin/commands_manifest_spec.cr` 的计数与 `MANIFEST` method+path 快照按合并时
  main 基线同步 +1。

## 8. 单一事实源改造与捕获挂接

### 8.1 零副作用纯组装抽取（WP1）

1. **system 分段纯函数**：抽出返回 `Array(SystemPart)`（`kind`、`text`、`origin_ref`、`origin_detail`）的
   纯组装函数；`turn_system_prompt` 变为按原顺序取非空 `text` 以 `\n\n` 连接，保证真实 turn 输出逐字节不变。
2. **`skill_index_notice` 拆分**：拆为纯计算 `notice_text(previous_seen, index, names)` 与状态写入
   `record_seen`；真实路径先读旧值算提示再写新值（保持 `previous.nil?` 返回 `""` 语义不变），preview 只读不写。
3. **`inbound_drops_prompt` 拆分**：抽出纯格式化 `format_inbound_drops(rows)` 与只读查询复用
   `unnotified_inbound_drops(session_key, 100)`；真实路径格式化后立即 `mark_inbound_drops_notified`，
   preview 只读并格式化、**绝不调用标记已通知**。
4. **`Memory::Injection` 分层明细**：新增 `assemble_detailed` 返回每层文本、生效预算、原始估算 token、
   `omitted_tokens` 与文件 `sha256`；原 `assemble` 委托它拼接，字节输出与现状一致。
5. **`TopicPrefix` 行/段选择原语**：拆出返回 `sealed_segments` 与 `open_rows`（`Array(TranscriptRow)`）的
   选择纯函数，`TopicPrefix.build` 与投影器共用，直接持有 `segment_id` / `transcript_id`。
6. **统一配置快照入参**：`agent_turn` 起始的 `config_snapshot` 下传给 `identity_injection_text`、
   `memory_injection_text` 与 `token_trigger_messages` 的 `Settings.resolve`（替换内部各自读 `Config::CURRENT.get`）。
   真实 turn 行为在快照不变时与现状一致；preview 传入同一快照保证同源。

### 8.2 `observed` 捕获与 request_id 统一（WP3）

- `request_id` 生成从 `complete_provider` 上提到 `llm_request`（规则保持 `<turn_id>:r<round>:<seq>`，
  `@request_seq` 递增序列不变），同时传给 `RequestMetrics::Tracker` 与捕获器，保证指标事件与快照同 id。
- 捕获点在 `llm_request` 内 `effective`（含 `system_append` 前置）确定之后、provider 调用之前；请求结束后
  回填 `status`（`completed` / `failed` / `denied`）与真实 `usage`（可空）。捕获器异常只 `Log.warn`（不记正文），
  不影响请求主流程。
- 轮内来源回溯：宿主在 `AgentRuntime` 内知道每次 `messages` 追加的原因（assistant 输出、工具回注、
  不可用反馈、steer drain、round limit 副本），捕获时直接给每条消息附带「来源标签」随快照保存，
  不靠事后字符串猜测；工具结果可关联到本次追加刚落库的 `tool` transcript 行 id。

### 8.3 插件链只读 trace（Q4=B，WP3）

- `HookDispatcher` 增加可选只读 trace 回调（默认 `nil`，仅对指定 hook 名或当前链生效）；在 `gate` 的
  订阅者循环内，于 `interpret` 得出非 deny verdict 后、推进 `current` 时记录该订阅者的 `plugin_id`
  与该步后的 `system_append`（摘要或按上限截断的文本）及是否替换。
- trace 不新增订阅者、不改变 `memo.fetch` / `memo.record` 时机、不改变 `budget` 计数与 `deny` 短路语义；
  trace 回调自身抛错只 warn 并忽略该条 trace，绝不让 hook 变 deny。
- `preview` 永不调用 `gate`；只从当前插件注册表读取订阅 `llm.request.before` 的插件 id 列表展示。

## 9. 工作包切片与依赖

M13 子期 **M13.1**（挂在 GitHub milestone `M13 · v0.11.0 主程序自动更新与受控重启`，`order` 首行 13、`track: main`
均不变），Automation order `[13, 1, n]`。三个实现包串行，合计 **5–7.5 pd**；期子卡 #1269（`kind:tracking`）只聚合、
不计实现包数或 pd。`sebas-web` 前端在 `ShiningRay/sebas-web` 独立仓另立卡/PR，不进主仓 scope、不阻塞主仓闭环。

| WP | 工作包 issue | 估时 | 契约节 | 主要验收 | Automation `order` |
|---|---|---|---|---|---|
| WP1 | #1270 无副作用纯组装抽取与 preview 上下文投影器 | 2–3 pd | §4–§6、§8.1 | E1–E7 | `[13, 1, 1]` |
| WP2 | #1271 `sessions.context` 管理面命令与鉴权接线 | 1–1.5 pd | §4、§7（除 capture 配置） | E10 及命令面回归 | `[13, 1, 2]` |
| WP3 | #1272 `observed` 捕获、插件链 trace 与独立验收收口 | 2–3 pd | §4、§7.2、§8.2–§8.3、§10–§11 | E8–E9 并复核全量 | `[13, 1, 3]` |

依赖关系（均以 GitHub 原生 `blocked_by` 为唯一事实源）：

- WP1（#1270）：无前置（`blocked_by` 为空）。
- WP2（#1271）：`blocked_by` **#1270（WP1）**、**#1144（M13-WP4 update 命令）**、**#1168（M12.10-WP1 sessions.segments 命令）**。
  后两条为跨里程碑文件冲突前置：同改管理命令注册与 `commands_manifest_spec.cr` 基线，须等它们落地后再 +1 同步。
- WP3（#1272）：`blocked_by` **#1271（WP2）**。
- 层级：Proposal #1254 的 sub-issue 为期子卡 #1269；期子卡 #1269 的 sub-issue 为 #1270、#1271、#1272。
- 开工三闸：M11 仍为当前 active 主线 milestone（M13 为后续主线路径），故本期卡虽 `status=Todo` 且已挂 milestone，
  仍须满足 active milestone 闸与全部原生前置完成证据后才可认领开工；本文不指令 Implementer 开工。

## 10. 验收口径

| 编号 | 验收条目 |
|---|---|
| E1 | 结构闭集与稳定性：`schema_version == 1`、`mode` 显式、17 个 `origin_kind` 闭集与 `excluded_kind` 闭集齐全、system `parts[].kind` 合法；同输入投影（除 `generated_at`）深度相等、键序稳定 |
| E2 | `preview` 零副作用硬断言：调用前后 `transcripts` 行数与内容、`session_topic_segments` 状态与摘要、`sessions.status`、内部 `skill_index_seen`、`inbound_drops.notified_at` 完全不变；fake 插件 `llm.request.before` 调用次数为 0、hook budget 不变 |
| E3 | 与真实 turn 首轮逐字节一致：同一配置快照、无新消息干扰、禁用/无插件 `system_append` 时，`preview.messages` 的 `{role, content}` 序列与真实 turn 首轮 provider 入参逐字节相等；覆盖技能索引首次（`previous=nil`）/digest 未变/digest 变更且有新增技能三态，覆盖有/无未通知 `inbound_drops` 两态（且调用后真实 turn 仍能收到 drops 提示） |
| E4 | system 来源与预算正确：覆盖身份开关、SOUL/MEMORY/USER 缺失/空白/超预算 `omitted_tokens` 精确、技能列表与更新提示、`tools.allow` 裁剪与 `tools_protocol` 一致、`roster` 出现条件（生效面含 `agents.list`）、前台转介条件、`inbound_drops` 非空条件与行字段；`parts[]` 区间拼回完整 system 正文 |
| E5 | history 与 `excluded`：超 `prefix_segments` 的更老 sealed 段进入 `excluded` 且 seq/计数正确；超 `memory.window` 的 open 段原文行进入 `excluded` 且 `transcript_id` 正确；角色映射与 `[source ...]` 标记与 `TranscriptMessages` 一致；`fork_child` 与无 sealed 段回退路径正确；`segment_summary` 的 `segments[]` 明细完整 |
| E6 | token 预检与模拟：四条件逐项布尔/原因与 `TokenTrigger.evaluate` 一致；低于阈值、不足 `min_tokens`、无 open 段、`fork_child`、模型不一致校准失效各有用例；`simulate_incoming_text` 只改变预检计算基数与 `simulated_input_chars`，不修改 `messages[]`、不落库 |
| E7 | `wire` 投影与回溯：OpenAI 保留中间 system 原位；Anthropic 合并全部 system 至顶层（含 `system_source_indices`）、相邻同角色 `\n\n` 合并、空轮次或首 assistant 补 `(continue)`（`source_indices: []`、`origin_kind` 为 `provider_adapter_placeholder`）；各 `wire` 项 `source_indices` 可完整还原输入内容 |
| E8 | `observed` 捕获与 trace：捕获首轮 + ReAct 工具轮 + steer + 上限轮 + 非空 `system_append`（前置首条 system）；`origin_kind` 准确区分 `runtime_assistant` / `runtime_tool_result` / `runtime_steer` / `runtime_round_limit` 与 `transcript_row`，并体现轮内 `tool result (...)` 与下 turn `<tool>: ...` 差异；`request_id` 与 `llm.request.*` 指标事件一致；trace 按订阅顺序记录各插件贡献且不改 `gate` 替换/memo/deny 短路行为 |
| E9 | ring buffer 有界与降级：超 `per_session` / `max_requests` 触发 FIFO 淘汰、超 `max_request_bytes` 整条丢弃，`dropped_count` 精确累计并在响应可见；`capture.enabled=false` 或重启后请求 `observed` 返回 `captured: false` 明确原因而非伪造空上下文；捕获器内部异常不影响 turn 结果 |
| E10 | 鉴权、参数、日志与门禁：HTTP 无 token 401、不在匿名白名单、IPC 认证拒绝；非法 `mode`、不存在的 `session_key` / `request_id`、负 `max_chars_per_item`、超长 `simulate_incoming_text`、preview 传 `request_id` 均回结构化错误；`mode_not_supported` 在 WP2 显式返回不静默降级；日志/账本不含正文或凭据；Agent 工具面不变；`commands_manifest_spec.cr` 与最新基线一致；spec、format、ameba、docs-check、verify docs/anchors 全过，证据入 `m13-gate.md` M13.1 段 |

## 11. 契约回写与文档门禁

- 实现期回写：`docs/design/spec/06-session-memory.md`（上下文检视模型与 preview 零副作用口径）、
  `docs/design/spec/09-admin-protocol.md`（`sessions.context` 入参/出参与鉴权、manifest 计数）、
  `docs/design/spec/10-security.md`（正文敏感级别、鉴权与日志无正文、只读 trace 隔离）、
  `docs/design/spec/13-module-layout.md`（新模块路径）与 `CHANGELOG.md`。
- 证据归档：`docs/design/review/m13-gate.md` 的 M13.1 段（E1–E10 逐项映射证据、允许明确「未实测」、不得编证据）。
- 门禁：标准四条 + 两平台 CI（spec / ameba / verify）+ `ruby tools/check_docs.rb` FAIL=0（无新增 WARN）+
  `verify docs` 与 `verify anchors`。引用文档用 `§节号` 或文件路径，不用行号。

## 12. 风险与未验证

- **组装抽取回归风险**：`turn_system_prompt` 分段与两个一次性提示拆纯函数若改变真实 turn 顺序或 `previous.nil?`
  语义，会破坏 E7 兼容承诺；以「真实 turn 首轮逐字节对照」和既有注入 spec 兜底。
- **跨 PR 并发漂移**：M12.3/M12.4/M12.8 等子期持续改动 system prompt 段、工具面与命令 manifest 基线；
  WP2 已通过原生 `blocked_by` 对齐 #1144 与 #1168，WP1 实现时须基于其开工时最新 `origin/main` 重核
  `turn_system_prompt` 分段闭集（若再增新段，必须同步补 `origin_kind` 小版本兼容扩展并回写本契约）。
- **插件 trace 开销与隐私**：Q4=B 仅在捕获开启时对 `llm.request.before` 记录快照所需的 `system_append` 摘要/文本，
  不得把 trace 暴露给插件或写入日志；高并发 turn 下 ring buffer 的内存上限（300 × 512 KiB 理论极值约 150 MiB，
  实际受单会话与全局条数及正文大小约束）未在真实长会话压测下实测。
- **token 估算偏差**：`TokenEstimate` 为 CJK 1 / 其余 4 字符启发式估算，与真实 provider tokenizer 存在偏差；
  `preview` 的预检在复用 `UsageCalibration` 样本后与宿主判定一致，但不承诺等于未来真实 usage。
- **未实测声明**：本契约初稿来自 `origin/main` `4d3c1efd` 读码与 GitHub issue/milestone 核对，未在运行中的
  gateway 实例做端到端探针；外部真实 OpenAI/Anthropic 端点报文以现有适配器纯函数逻辑与 fake provider 验证为准，
  真实网络往返未在定稿阶段实测。外部与实测风险跟踪见 [risks.md](../plan/risks.md) E.1-37。
