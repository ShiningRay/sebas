# MCP 协议支持：Sebas 作为 Client 与 Server 的双向接入

> 状态：**accepted**（2026-12-02 定稿）；实现排期 M8，工作包见 [m8-channels.md](../plan/wbs/m8-channels.md) M8.3。
> Tracking：[#456](https://github.com/ShiningRay/sebas/issues/456)；[裁决评论](https://github.com/ShiningRay/sebas/issues/456#issuecomment-7346370760)。
> 修订记录：2026-12-02 初稿；2026-12-02 按六项建议裁决定稿并排入 M8。
> 协议基线：MCP `2026-07-28` 稳定版；兼容 `2025-11-25` / `2025-06-18` 客户端。
> 本文职责：定义 MCP 接入的架构、协议边界、安全治理与验收口径；WBS 与排期由 M8.3 工作包承载。

## 1. 背景与现状

Sebas 当前没有 MCP client/server、MCP transport 或 MCP 依赖。现有扩展路径是 mruby 插件 action 与宿主 capability driver，工具统一经 `Tools::Registry` / `Tools::Executor` 执行。

MCP 生态已经形成大量外部工具服务器。Sebas 需要两类能力：

1. **作为 Client / Host**：连接外部 MCP server，把其 tools、resources、prompts 安全接入 Agent。
2. **作为 Server**：向 IDE、其他 agent 或 MCP 宿主暴露经授权的 Sebas 工具与只读上下文。

`2026-07-28` 是当前稳定修订版，核心从「连接握手 + 会话」改为**无状态请求 + 每请求元数据**：`server/discover` 取代 `initialize`，Streamable HTTP 移除 `Mcp-Session-Id` 与 GET 流端点，授权对齐 OAuth 2.1。实现不能只照搬旧版 SDK 示例。

## 2. 目标

首版交付以下可观察结果：

1. Sebas 可配置并连接多个 MCP server，支持 stdio 与 Streamable HTTP 两种 transport。
2. 外部 MCP tools 以 `mcp.<server_id>.<tool_name>` 注册进现有工具面，复用白名单、审批、hook、台账与预算。
3. MCP resources 与 prompts 可被 Agent 以只读工具或上下文 provider 使用，不绕过 session/account scope。
4. Sebas 可启动 MCP server，向外部 client 暴露显式授权的 tools、resources、prompts。
5. 支持 `2026-07-28`，并对旧版 client/server 提供有限兼容；旧 HTTP+SSE transport 不作为新实现目标。
6. MCP 连接、凭据、调用与热更新全部 fail-closed；单个 server 故障不拖垮 gateway。
7. 三平台可编译、可运行；Windows stdio 进程树终止有与插件 Runner 同级的回收保证。

## 3. 非目标

- 不实现 MCP Apps 的 iframe/UI 渲染；只预留扩展协商与内容透传边界。
- 不首版实现 MCP Tasks 扩展；任务仍由 Sebas 自有 Task/Workflow 状态机承载。
- 不把 Sebas 变成通用聊天网关；MCP server 不暴露任意 agent turn 或 prompt 执行入口。
- 不支持旧版独立 HTTP+SSE transport、WebSocket transport 或动态下载 MCP server 代码。
- 不自动安装 MCP server、不自动信任工具描述、不根据远端 annotation 自行提升权限。
- 不承诺 MCP 工具天然幂等；远端不支持幂等时，副作用调用未知状态不自动重放。

## 4. 协议基线与兼容矩阵

### 4.1 现代协议 `2026-07-28`

- JSON-RPC 2.0；请求在 `params._meta` 携带协议版本、client info 与 client capabilities。
- `server/discover` 返回服务器身份、能力与支持版本；列表接口可带 `ttlMs` / `cacheScope`。
- Streamable HTTP 每请求独立 POST；现代请求带 `MCP-Protocol-Version` / `Mcp-Method`，命名调用带 `Mcp-Name`。
- 无协议级 session；服务器不得依赖 `Mcp-Session-Id`。长任务使用显式句柄或 Tasks 扩展。
- 授权按 OAuth 2.1 protected resource 模型实施；服务器是 resource server，不自行签发用户令牌。

### 4.2 兼容策略

| 方向 | 建议支持 | 说明 |
|---|---|---|
| Sebas Client → 新 server | `2026-07-28` | 先发 `server/discover`，按返回值固定版本 |
| Sebas Client → 旧 server | `2025-11-25` / `2025-06-18` | discover 不支持时回退 `initialize` 握手 |
| Sebas Server → 新 client | `2026-07-28` | 无状态请求，按请求元数据校验版本 |
| Sebas Server → 旧 client | `2025-11-25` | 支持 `initialize` / `notifications/initialized` 与 session header |
| 旧 HTTP+SSE transport | 不支持 | 仅 Streamable HTTP；SSE 可作为 POST 响应流 |

版本协商必须由协议层统一实现，transport 不自行猜测版本。未知版本返回结构化错误，不静默降级。

### 4.3 协议层实现（M8.3-WP2 #463）

已按 §4.1/§4.2 落地纯函数协议层，transport 与网关接线归后续包：
- 版本：`src/mcp/protocol/version.cr` 维护支持集（`2025-06-18` 归一为 `2025-11-25`）；
  `negotiation.cr` 提供服务端选版（未知版本抛 `unsupported_protocol_version`）与客户端交集取最新。
- 帧：`frame.cr` 严格 JSON-RPC 2.0——顶层字段闭集、`jsonrpc` 必须为 `"2.0"`、id 仅字符串/整数、
  请求禁带 `result/error`、通知不得回应；单帧上限 1 MiB、单连接总量 16 MiB。
- 类型：`types.cr` 覆盖 discover/initialize、工具/资源/模板/提示词列表、内容块与 `tools/call` 结果；
  非文本内容只给 MIME 与字节摘要，不回显 base64；列表信封的 `ttlMs/cacheScope` 在旧版本出现即拒绝。
- schema 与错误：`schema.cr` 只接受约定子集（type/properties/required/additionalProperties/items/enum/最小最大/长度/pattern），
  未知关键字与类型一律 `schema_violation` 拒绝；`errors.cr` 为闭集码表（-32700/-32600/-32601/-32602/-32603/-32002/-32800），
  错误对象不夹带敏感 data。

## 5. 总体架构

```text
MCP Client Manager ── Stdio / Streamable HTTP ──▶ External MCP Servers
        │
        ├── ToolCatalog ──▶ McpTool ──▶ Tools::Registry / Executor
        ├── ResourceCatalog ──▶ 只读 resource.read 工具 / ContextProvider
        └── PromptCatalog ──▶ prompt.get 工具 / 显式模板选择

External MCP Clients
        │
        └── Stdio / Streamable HTTP ──▶ MCP Server Facade
                                              │
                                              ├── ToolExporter ──▶ Tools::Executor
                                              ├── ResourceProvider ──▶ scoped read models
                                              └── PromptProvider ──▶ approved templates
```

新增 `src/mcp/` 模块，分为五层：

1. `protocol/`：JSON-RPC、MCP 类型、版本协商、schema 校验、错误码与内容块。
2. `transport/`：stdio 与 Streamable HTTP 的 client/server 实现。
3. `client/`：server 注册表、连接监督、发现、目录缓存、调用与取消。
4. `server/`：外部 client 鉴权、scope、工具导出、resource/prompt provider。
5. `bridge/`：MCP 与 `Tools::Registry` / `ToolContext` / 审批 / 台账的适配。

MCP 不直接访问 Store、Vault 或 AgentRuntime；所有副作用经现有执行门。

## 6. 配置模型

新增顶层 `mcp` 配置；缺省为空，表示 MCP 全关闭。

```yaml
mcp:
  servers:
    filesystem:
      enabled: true
      transport: stdio
      command: mcp-server-filesystem
      args: ["/work"]
      cwd: /work
      env: { LANG: C.UTF-8 }
      timeout_ms: 30000
      idle_timeout_ms: 300000
      max_concurrent_calls: 4
      max_response_bytes: 1048576
      tool_policy: default-deny

    remote:
      enabled: true
      transport: streamable-http
      url: https://mcp.example.com/mcp
      auth:
        mode: oauth
        client_id: sebas
        scopes: [tools:read, tools:call]
        token_ref: mcp/remote/token
      timeout_ms: 30000
      max_concurrent_calls: 4
      max_response_bytes: 1048576

  server:
    enabled: false
    transport: streamable-http
    http_path: /mcp
    auth:
      mode: token
      token_ref: mcp/server/token
    expose:
      tools: [memory.search, session.read]
      resources: []
      prompts: []
```

实现注（2026-12-12）：gateway 已挂 `/mcp`（`mcp.server` + vault `token_ref`，独立鉴权先于 Admin token 闸；`expose.tools` 过滤 `tools/list`，resources/prompts 按空集返回）。
约束：

- `command` 与 `args` 是 argv，不经 shell；`cwd` 必须存在且为目录。
- stdio 只继承显式 `env` 与必要系统变量，不继承整个宿主环境；秘密只写 `token_ref` / vault。
- HTTP MCP 默认仅允许 HTTPS；环回地址可显式允许 HTTP。禁止 URL userinfo、自动跟随重定向与私网/链路本地地址，除非单独授权。
- `timeout_ms`、`idle_timeout_ms`、并发与响应字节数必须有正数上限；非法值在配置加载期拒绝。
- `tool_policy: default-deny` 表示发现后不自动注册任何工具；`agents.<name>.tools.allow` 再按 Agent 裁剪。

## 7. MCP Client

### 7.1 连接与监督

每个配置 server 一个 `McpClient` 与监督 fiber，状态机：

```text
disabled → connecting → ready ⇄ degraded → stopped
```

- gateway 启动时并发连接已启用 server，单个连接失败只记 `degraded`，不阻塞启动。
- 断线使用指数退避与抖动；重新连接后重新发现目录，不复用旧能力快照。
- stdio server 是**连接生命周期内的常驻子进程**，不是每次调用启动；空闲超时、配置删除或 gateway 停止时回收进程树。
- Streamable HTTP 使用独立请求客户端；不在 fiber 间共享非线程安全 `HTTP::Client`。
- 每个 server 限制并发调用；超限进入有界队列或立即返回 `busy`，不得无界 spawn。

### 7.2 stdio 进程管理

复用 `Platform::ProcessTree`，必要时从插件 Runner 提取通用 `ManagedProcess`，不复制第二套 kill 逻辑。
- stdin/stdout 只传 MCP JSON-RPC 消息；stdout 非协议输出视为协议违规并终止连接。
- stderr 独立 fiber 排空，保留受限诊断尾部；不得写入 Agent 上下文。
- POSIX spawn 后 `setpgid`，停止时递归杀后代并清扫进程组；Windows 使用调用级 Job Object。
- 请求超时只取消该调用；连续超时、协议违规或进程退出才销毁连接并触发重连。
- gateway 异常退出时 POSIX 不承诺父死联动；Windows Job 的 `KILL_ON_JOB_CLOSE` 作为额外兜底。
- **实施注（#464）**：`src/mcp/transport/stdio_client.cr` 管 spawn/环境白名单/stderr 尾部/`stop` 回收；`src/mcp/client/stdio_client.cr` 管握手（discover→initialize 回退）、四类发现、按 id 派发与退避重连；假 server 用 `spec/support/mcp_fake_server.cr` 编译。
- **实施注（#590，M8.5-WP4）**：连接就绪后登记进 `Platform::ProcessRegistry`（`source=mcp:<command>`、argv 合成命令行、`cwd` 取 `chdir`、`timeout_ms` 取预算、`owner_ref` 恒 null）；`stop`/`degrade!`/重连前注销，重连后新 `id` 不复用。**两维状态**：进程级 `state` 仍为 `running|terminating`，活动级新增 `activity=idle|busy`（登记即 idle，`request` 在途 busy，全部结束回 idle；只展示不回收）；`processes.list` 同返。

### 7.3 Streamable HTTP

- 每请求独立 POST，按协议版本设置 `MCP-Protocol-Version` / `Mcp-Method` / `Mcp-Name`；不支持旧 GET 流端点，服务端推送用现行 subscription/listen 语义。请求体/响应体/单 SSE 事件/事件数/总时长均有界（1 MiB / 4 MiB / 1 MiB / 1000 / 120s，#465）。
- 取消通过关闭请求与 fiber 实现；旧版本可发 cancellation notification，远端不支持取消时标记 `outcome_unknown`，不伪报已取消。
- 401 走统一 OAuth/token 刷新流程，不得回退无鉴权重试；429 仅只读方法有界重试（2 次，优先 `Retry-After`），写调用直接失败。
- 护栏：默认拒绝私网/回环/链路本地目标（`allow_private` 仅测试显式打开）、不跟随 3xx、TLS 校验走默认上下文；实现见 `src/mcp/transport/streamable_http_client.cr` 与 `src/mcp/client/http_client.cr`。

### 7.4 发现、缓存与目录

- 连接建立后调用 `server/discover`，再按能力调用 `tools/list`、`resources/templates/list`、`resources/list`、`prompts/list`。
- 列表缓存遵循 `ttlMs` / `cacheScope`；缓存键必须包含 server、协议版本与授权 scope。
- `list_changed` 通知使对应目录失效；无法验证通知来源时只重新拉取，不直接应用远端增量。
- 工具名冲突、非法字符、重复 URI 模板或超长描述默认隐藏该条目并记发现错误，不静默改名。

## 8. 工具桥接

### 8.1 注册与命名

- 每个 MCP tool 注册为 `mcp.<server_id>.<tool_name>`；server ID 由配置键保证稳定。（#467 落地：`src/mcp/bridge/`，`Registry#register!` 冲突抛 `Tools::ConflictError`，远端 annotations 只作提示）
- 工具名仅接受无空白、无控制字符、无反引号的稳定标识；非法工具不进入工具面。
- 重名直接拒绝注册并报告冲突，不使用“后者覆盖”或自动加后缀。
- MCP tool description 按受限长度进入 system prompt，并明确标记为外部不可信数据；不得伪装成系统指令。

### 8.2 执行语义

`McpTool#run` 调用 client，client 完成 JSON Schema 预校验后发送 `tools/call`，再映射为 `ToolResult`。

默认元数据：

| 字段 | 默认值 | 理由 |
|---|---|---|
| `replay` | `Effectful` | 远端幂等性不可信 |
| `risk` | `High` | 外部能力默认高风险 |
| `side_effect` | `NetWrite` | 外部调用可能产生网络副作用 |
| `approval` | 按宿主策略 | `Irreversible` 覆盖必须走 L3 审批 |

远端 `readOnlyHint`、`destructiveHint`、`idempotentHint`、`openWorldHint` 只是提示。只有宿主配置显式覆盖，才可降为 `ReadOnly` / `Safe`；不可逆工具必须审批。

### 8.3 结果与错误

- `content[]` 的 text 合并为受限文本；`structuredContent` 序列化为 JSON 文本。
- 图片、音频等非文本块不注入 prompt，只返回 MIME、字节数与摘要；首版不引入二进制存储。
- 结果按 `max_response_bytes` 截断并标记 `truncated`；完整内容不写 transcript。
- MCP `isError=true` 映射为工具业务错误；JSON-RPC 错误映射稳定错误码；超时、取消、断线区分 `timeout` / `cancelled` / `outcome_unknown`。
- 副作用调用在未知状态下不自动重试；只读调用可按版本能力有界重试。

### 8.4 Resources 与 Prompts

为避免目录爆炸，每个 server 最多注册四个通用工具：

- `mcp.<server>.resource.list`
- `mcp.<server>.resource.read`
- `mcp.<server>.prompt.list`
- `mcp.<server>.prompt.get`

`resource.read` 可读取当前 client 已发现的具体 URI，或由已发现 resource template 展开且仍通过 session/account scope 检查的 URI；两种都受字节上限约束。`prompt.get` 返回消息模板，不自动执行。资源正文与 prompt 内容均按外部不可信文本处理。（#468 落地：`src/mcp/client/catalog.cr` 做 URI/模板解析、scope 与字节上限；`src/mcp/bridge/resource_tools.cr`、`prompt_tools.cr` 提供四个工具；超限拒绝而非截断）

## 9. MCP Server Facade

### 9.1 入口

- HTTP：复用 gateway 现有监听器，新增独立 `/mcp` 路由与独立鉴权，不复用 Admin token。
- stdio：新增 `sebas mcp serve`，作为薄 IPC client 连接本机 gateway；不直接打开 SQLite，保持单写者进程模型。
- Server 只暴露 `mcp.server.expose` 白名单；默认关闭，默认不暴露任何工具。（#469 落地：`src/mcp/server/` 的 `TokenAuth`+`Facade`+`HttpHandler`；`sebas mcp serve` 经 IPC `mcp.tools.call` 复用 gateway Executor，principal 缺省即拒）

### 9.2 外部身份与 scope

每个 OAuth client / token principal 映射到显式 `McpServerPrincipal`：

- `agent_id` / `account_id` / 固定 `session_key`
- `allowed_tools` / `allowed_resources` / `allowed_prompts`
- `approval_mode` / `unattended`

请求的 JSON-RPC id 派生 `event_id`；principal 不允许由工具参数覆盖。未配置 principal 的凭据一律拒绝。

### 9.3 工具导出

- 导出工具必须提供 `inputSchema` 与受限 `outputSchema`；无 schema 的内置工具只在显式配置 schema 后导出。
- 外部 `tools/call` 经 `Tools::Executor` 执行，完整复用 hook、L3 审批、副作用台账与预算。
- MCP 结果同时返回 text `content[]` 与可空 `structuredContent`；工具失败返回 `isError=true`，鉴权失败返回 HTTP 401/403。
- 不暴露 `fork`、`message_agent`、任意配置改写或原始 transcript，除非单独批准并配置 scope。

### 9.4 Resources 与 Prompts

- Resource provider 只返回 scoped read model；首版不提供任意文件路径读取。
- Prompt provider 只返回已审核模板；模板可引用资源，但不得执行工具或扩大权限。
- `resources/read` 与 `prompts/get` 必须校验 principal 白名单，不能只验证“服务器已启用”。

## 10. 授权与安全

### 10.1 OAuth 2.1

MCP HTTP server 是 OAuth protected resource；授权服务器独立发现，Sebas 不实现用户密码库。

- 使用 RFC 9728 protected resource metadata 与 RFC 8707 resource indicator，防止 token 被转发到其他资源。
- 校验授权服务器 `iss`（RFC 9207）；client credentials 与签发它的授权服务器绑定，不可跨 AS 复用。
- 授权码 + PKCE；回调只允许环回地址，state 一次性绑定 client、resource 与 PKCE verifier。
- 建议支持预注册 client 与 Client ID Metadata Documents；不实现已弃用的 Dynamic Client Registration。
- access/refresh token 写入 vault，配置只保存 `token_ref`；日志、错误、transcript 与指标不得包含令牌。
- scope 按 server / tool / resource / prompt 最小化；远端 scope 不足时 fail-closed，不自动扩大。（#466 落地：`src/mcp/auth/` 与 `src/platform/keys/mcp_token_store.cr`，vault 命名空间 `mcp/<server>/<digest>`，配置只存 `token_ref`）

### 10.2 威胁与护栏

| 威胁 | 护栏 |
|---|---|
| 恶意工具描述 / prompt injection | 外部内容标记为不可信；工具描述限长；不得改变系统指令或权限 |
| 工具投毒与描述漂移 | 发现时记录 schema/description 摘要；变化后重新审批或隐藏 |
| SSRF / DNS rebinding | HTTPS 默认、解析后 IP 检查、禁止自动重定向、私网显式白名单 |
| 凭据泄漏与混淆代理 | vault token_ref、resource indicator、issuer 校验、禁止 URL userinfo |
| confused deputy | principal 由宿主凭据映射；工具参数不能指定 agent/account/session |
| 资源耗尽 | 并发、队列、超时、响应字节、stderr、目录条目与缓存总量均有界 |
| 副作用重放 | 默认 Effectful；未知状态不自动重试；远端幂等提示不能替代宿主账本 |
| 跨会话数据泄漏 | resource/prompt 读取绑定 principal scope；默认不暴露原始 transcript |

### 10.3 stdio 安全

- 配置中的 command/args 视为受信任运维输入，但仍按 argv 执行，不经 shell。
- 不继承宿主秘密环境；仅允许显式非秘密 env 与必要平台变量。
- MCP server 子进程不是安全沙箱；OS 资源限制与进程树回收只能防失控，不能防恶意读取同用户文件。
- 需要运行不可信 server 时，应放进容器/VM；Sebas 不声称 mruby 插件沙箱适用于任意 MCP 进程。

## 11. 生命周期与热更新

- MCP server 配置是数据类热换；无效配置在 `Loader.validate` 阶段拒绝，保留旧配置。
- 运行时连接失败不等于配置非法：该 server 进入 `degraded`，其他 server 与 gateway 继续工作。
- 热更新采用 generation 快照：新配置先完成校验与新连接尝试，再原子切换 manager 引用；旧 generation 服务在途调用，结束后回收。
- 删除 server 时停止接收新调用，等待在途调用至 drain deadline；超时终止 stdio 进程树或关闭 HTTP 请求。
- 凭据轮换下个新调用生效；正在执行的调用不改变其认证上下文。
- gateway 停止顺序：停止 MCP 接入 → drain/终止调用 → 关闭 transport → 关闭 manager；不承诺远端副作用回滚。

## 12. 可观测性与运维

新增只读管理命令：

- `mcp.servers.list` / `get`：server、transport、状态、协议版本、延迟、最近错误、目录数量与安全配置摘要；未知 server `not_found`。
- `mcp.bridge.tools.list`：当前桥接 MCP 工具全名、来源 server、风险、审批策略、schema 摘要、可见性/排除原因；既有 `mcp.tools.list` 保留 Server Facade 语义，不混用。
- `mcp.calls.get`：按 request id 查询状态、耗时、错误码与受限摘要；未知 id 返回 `not_found`，不返回凭据或完整正文（M12-WP3 偏差/剩余范围见 `m12-gate.md`；真实外部服务未验）。

指标至少包括连接成功率、重连次数、调用数、超时数、取消数、未知结果数、队列深度、响应字节与目录缓存命中。MCP 工具调用复用 `tool.call.before/after` hook；连接事件新增 observe hook，失败不阻断主流程。

## 13. 失败矩阵

| 场景 | 行为 |
|---|---|
| discover / initialize 失败 | server `degraded`，有界重连；不注册旧目录 |
| 工具 schema 不合法 | 隐藏该工具，其他工具可用 |
| 工具调用超时 | 取消等待；副作用结果标 `outcome_unknown`，不自动重放 |
| 协议违规 / stdout 污染 | 销毁连接，保留脱敏诊断，触发重连 |
| OAuth 401 | 刷新一次；失败则 `degraded`，不无鉴权重试 |
| 远端 429 | 尊重 `Retry-After`，仅只读调用有界重试 |
| 配置删除 server | 拒绝新调用，drain 后回收 |
| gateway 崩溃 | POSIX stdio 后代可能残留；Windows Job 关闭时终止；启动不自动接管未知进程 |

## 14. 实施阶段

阶段顺序为建议拆包，不代表排期批准。

1. **WP0 · 协议与依赖 spike**：整理 `2026-07-28` 与旧版 fixture；评估 Crystal JSON Schema 校验依赖；用官方 Python/TypeScript SDK 做互操作基线。
2. **WP1 · 协议核心**：JSON-RPC 类型、版本协商、内容块、错误码、schema 校验、transport 接口。
3. **WP2 · stdio Client**：进程监督、发现、调用、取消、进程树回收与故障注入。
4. **WP3 · Streamable HTTP Client + OAuth**：无状态请求、SSE 响应、PKCE、token_ref、SSRF/TLS 护栏。
5. **WP4 · 工具桥接**：Registry/Executor 适配、resources/prompts、审批、台账、结果截断与预算。
6. **WP5 · Server Facade**：HTTP `/mcp`、`sebas mcp serve` IPC 桥、principal/scope、工具导出。
7. **WP6 · 硬化与三平台验收**：热更新、指标、互操作、Windows Job、故障矩阵与文档回写。

## 15. 验收标准

### 15.1 协议与互操作

- 通过官方或社区 conformance fixture 覆盖 discover/initialize、tools、resources、prompts、通知、错误与取消。
- Sebas Client 至少连接一个 stdio server 与一个 Streamable HTTP server；反向由官方 Python 与 TypeScript client 调用 Sebas Server。
- 同一 server 在新旧协议客户端下行为符合版本矩阵；旧 HTTP+SSE 明确返回不支持。

### 15.2 安全与治理

- 未配置 server / principal / tool allowlist 时默认不可见、不可调用。
- OAuth issuer、resource、PKCE、scope 与 token_ref 全部有负例；秘密不出现在日志、配置快照、transcript。
- SSRF、重定向、DNS rebinding、超大响应、恶意工具描述与 schema 漂移均有测试。
- 所有写副作用经 Executor；L3 不可逆工具未审批时拒绝。

### 15.3 生命周期与平台

- stdio 子进程、孙进程在超时、停止与 gateway shutdown 时均被回收；Windows 使用 Job Object。
- 热更新不丢在途调用身份；新调用使用新 generation；删除 server 有界 drain。
- macOS / Linux / Windows 三平台 spec、互操作冒烟与 release build 通过；未实测项明确登记。（#470：互操作由 `spec/mcp/interop_spec.cr` 按官方 client 调用序列与帧形状验收 2025-06-18/2025-11-25；示例与用法见 `examples/mcp/`；未实测项见 `docs/design/review/m8-gate.md` WP9 段。）

## 16. 已裁决问题

1. **范围**：同时交付 Client 与 Server；Server 默认关闭。
2. **旧版兼容**：Client 支持 `2026-07-28`、`2025-11-25` 与 `2025-06-18`；Server 首版兼容 `2026-07-28` 与 `2025-11-25`。
3. **JSON Schema**：先在 M8.3-WP1 spike；无论选 shard 或受限 validator，未知关键字一律 fail-closed。
4. **OAuth 注册**：支持预注册 client 与 CIMD；不做 Dynamic Client Registration。
5. **资源暴露**：resources/prompts 协议层开放；默认 expose 列表为空。
6. **MCP Apps / Tasks**：首版只预留扩展点，不实现 UI 与 Tasks。
7. **JSON Schema 路线（M8.3-WP1 裁决）**：**不引第三方 shard**，WP2 在 `src/mcp/protocol/` 内实现受限 validator；支持子集为
   `type` / `properties` / `required` / `additionalProperties` / `items` / `enum` / `minimum` / `maximum` / `minLength` / `maxLength` / `pattern`，
   其余关键字（含 `$ref`、`oneOf`、`allOf`）一律 fail-closed 拒收，不静默忽略。理由是 shard 生态缺少可长期托付的维护者，
   而 MCP 只用到 JSON Schema 的很小子集；引入全量实现会把三平台构建面一起拉大。
8. **协议 fixture**：`spec/fixtures/mcp/protocol/<version>/` 下 3 版本 × 6 类共 18 份样本，由
   `spec/mcp/protocol_fixtures_spec.cr` 固化形状与版本差异（`ttlMs` / `cacheScope` 只出现在 `2026-07-28`；`2025-06-18`
   客户端请求在响应里回落到 `2025-11-25`）。任何协议改版都必须先改 fixture 再改实现。
9. **SDK 版本与 hash**：本卡执行环境离线且未安装官方 Python / TypeScript SDK，**「fixture 可被官方 SDK 消费」尚未实测**；
   固定版本与 hash 的记录方式推迟到引入 SDK 的那一包，不在此处伪造结论。

## 17. 来源

- [MCP `2026-07-28` Specification](https://modelcontextprotocol.io/specification/2026-07-28)
- [Key Changes / Changelog](https://modelcontextprotocol.io/specification/2026-07-28/changelog)
- [Streamable HTTP Transport](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)
- [stdio Transport](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio)
- [Authorization](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization)
- [Tools](https://modelcontextprotocol.io/specification/2026-07-28/server/tools)
- [Resources](https://modelcontextprotocol.io/specification/2026-07-28/server/resources)
- [Prompts](https://modelcontextprotocol.io/specification/2026-07-28/server/prompts)
- [MCP Python SDK v1 → v2 Migration](https://py.sdk.modelcontextprotocol.io/migration/)
