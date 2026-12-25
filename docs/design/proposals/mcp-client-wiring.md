# MCP 能力面接入收尾：Client 配置、连接监督与只读管理面

> 状态：**accepted**（2026-12-21 定稿）；实现进度以 M12 期子卡为准。
> Tracking：[Proposal #1000](https://github.com/ShiningRay/sebas/issues/1000)。
> 期子卡：[#1015](https://github.com/ShiningRay/sebas/issues/1015)；工作包 #1016–#1018。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1000#issuecomment-7897305174)｜
> [原始指令](https://github.com/ShiningRay/sebas/issues/1000#issuecomment-7896526787)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1000#issuecomment-7888203639)。
> 补裁决：[Client token_ref 形状](https://github.com/ShiningRay/sebas/issues/1000#issuecomment-7898217980)。
> 上游契约：[mcp-protocol-support.md](mcp-protocol-support.md) §6–§8、§11–§13（#456）。
> 管理面先例：[capability-admin-view.md](capability-admin-view.md)（#697）。
> WBS：[m12-mcp-client-wiring.md](../plan/wbs/m12-mcp-client-wiring.md)。
> 修订记录：2026-12-21 初稿，按研判评论勾选项定稿并排入 M12 · v0.10.0。

## 1. 背景与事实边界

M8.3 已交付 MCP 协议核心、stdio 与 Streamable HTTP transport、Client 基础件、OAuth、目录、桥接与
Server Facade；但 `mcp.servers` 配置、Client Manager、gateway 生产装配与 generation 热更新没有落地，
已有关闭的 M8.3 工作包不承担这些剩余范围。本提案独立承接缺口，不重开或取代 #456。

2026-12-21 在 `origin/main` `aaa53c23` 复核：

- `Platform::Config::McpConfig` 只有 `server`；`Loader.validate` 只校验 `mcp.server.*`。
- `src/mcp/client/`、`src/mcp/transport/` 与 `src/mcp/bridge/` 有基础实现，但生产 gateway 没有
  Client Manager 或目录来源；`Bridge.register` 没有生产调用方。
- gateway 只通过 `GatewayMcpFace.mount` 挂载 Server `/mcp`；`sebas mcp` 只有 `serve` / `token`。
- admin IPC 已有 `mcp.tools.call` / `mcp.tools.list`，后者是 Server Facade 的导出工具名查询，
  不是本期运维目录；二者不得复用同名不同义。
- Web `/mcp` 占位与 CoveragePage `unwired` 位于独立仓 `ShiningRay/sebas-web`，不是主仓文件。
- `Mcp::Auth::Manager` 与 vault 适配可复用，但 `token_ref` 到 HTTP Client 的生产解析仍需接线。

## 2. 目标与非目标

目标：

- 配置文件可声明多个 `mcp.servers`，stdio 与 Streamable HTTP 两个 transport 同批可用。
- gateway 内嵌 `Mcp::Client::Manager`，每个 enabled server 有独立 Client、监督 fiber、目录与状态。
- 外部工具按 `mcp.<server_id>.<tool_name>` 进入工具装配，default-deny、Agent allow、审批、hook、
  台账、预算与结果限制全部生效；workflow 按其 `agent`（缺省 main）经过同一授权闸。
- 热更新按 generation 切换；新增、修改、删除与 gateway 停止都具有有界回收语义。
- IPC、CLI 与 sebas-web 提供只读运维面；配置文件是唯一写真相。

非目标：

- Web 或 IPC 的新增、修改、删除、启停 server 写命令；写侧沿 #899 的闭环思路另案。
- 修改 MCP Server Facade、`mcp.server`、`sebas mcp serve` 的既有协议与鉴权形状。
- 重定义 #456 的协议版本、resources/prompts、OAuth、schema 子集或结果映射契约。
- 自动安装 server、动态下载代码、旧 HTTP+SSE、WebSocket、MCP Apps 或 MCP Tasks。
- 把 stdio 子进程宣称为安全沙箱；不可信 server 仍需容器或 VM。

## 3. 裁决记录

Maintainer 指令「通过，排M12」；版本目标 v0.10.0、`order: 12`、`track: main` 经单独确认。
研判评论的勾选由 Maintainer 修改，六项按勾选项定稿：

| 编号 | 裁决 | 落地含义 |
|---|---|---|
| Q1=A | 独立成案 | Refs #456；#456 保持 closed + `proposal:done`，本文件只承接剩余范围与管理面增量 |
| Q2=A | v1 只读 | IPC + CLI + Web 均只读；配置权威是文件，Web 写侧另案 |
| Q3=A | gateway 内嵌 fiber | 复用 ProcessTree / ProcessRegistry；不引入独立 manager 进程或配置开关 |
| Q4=A | 撞名隐藏并记发现错误 | 跨 server 由命名空间隔离；与内置、插件或重复发现撞名时不覆盖、不改名，其他条目继续 |
| Q5=C | 双 transport 同批 | stdio 与 Streamable HTTP 都在 WP2 交付并做全链验收，不分先后批次 |
| Q6=A | 运维命令改名 | 新增 `mcp.bridge.tools.list`；现有 `mcp.tools.list` 原样保留 |
| 补裁决 | slash 别名 + 完整绑定 | 配置保持 `mcp/<server>/<alias>`；alias 不要求等于 16 位 digest，WP2 仍校验 issuer/resource |

以下是对既有契约的必要落实，不另开决策面：MCP default-deny 与既有 `allow=["*"]` 的组合语义；
逐条注册失败隔离；静态 URL 校验与连接时 IP 护栏的分层；Web 经 admin HTTP 使用共享服务。

## 4. 配置模型与装载校验（WP1）

### 4.1 形状

沿用 #456 §6，在既有 `mcp.server` 旁新增 `mcp.servers` mapping；缺省 `{}`，表示没有 Client 接入。
每个 key 是稳定 `server_id`，值支持共同字段与 transport 专属字段：

```yaml
mcp:
  servers:
    local_fs:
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
      tool_policy: default-deny
  server:
    enabled: false
```

`server_id` 与远端工具名复用 `Bridge::Naming`：首字符为 ASCII 字母或数字，后续只允许
ASCII 字母、数字、`_`、`-`，最长 128 字节；通用 resource/prompt 工具沿用既有点分规则。
未知 transport、未知字段、字段类型错误与非法标识在装载期拒绝。

### 4.2 共同约束

- 缺省矩阵：`enabled=true`、双 transport `timeout_ms=30000`、`max_concurrent_calls=4`、
  `max_response_bytes=262144`、`tool_policy=default-deny`；stdio `idle_timeout_ms=300000`，
  HTTP 为无状态请求，不收 `idle_timeout_ms`。
- 所有时长、并发与字节预算必须为正的有限上限；不允许零、负数、无限值或以缺省取消限制。
- `tool_policy` 首版闭集只有 `default-deny`；缺省也为 `default-deny`。
- 每 server 的调用并发有界；超额立即返回 `busy`，不建立无界队列或 fiber。
- 网络读取、协议帧、ToolResult 与 resource 各层取配置值和本层固定硬上限的较小者，并把有效值
  显式传给 ResultMapper / Catalog；配置成更小值必须真实生效，不能只在 Loader 验明正数。
- 配置对象不可变地进入 generation 快照；Manager 不回读一份正在变化的 YAML mapping。

### 4.3 stdio

- `command` / `args` 是 argv，不经 shell；`command` 必填，`args` 缺省空数组。
- `cwd` 若给出必须存在且为目录；相对路径以配置文件所在目录解析，结果固定在配置快照中。
- stdio 环境 = 既有白名单的必要平台变量 + 白名单内显式非秘密覆盖项；显式 env 也不得绕出闭集，
  不得继承整个宿主 ENV。当前“显式 env 整体替换必要变量”的行为须修正。
- stdio 没有 token_ref→env 注入形状；需要秘密环境变量的 server 不在本期支持范围。不得暗示
  可将 vault 秘密写入 args/env，也不新增明文 token 字段。
- 复用 stdio transport 的 stdout 协议校验、stderr 有界尾部、进程树与 ProcessRegistry 登记。

### 4.4 Streamable HTTP 与凭据

- `url` 必填；默认仅 HTTPS。禁止 URL userinfo、fragment、自动重定向与 scheme 非 HTTP(S)。
- 私网、回环、链路本地与保留地址默认拒绝。环回 HTTP 或私网目标的测试例外只由 spec 的
  Manager/transport factory 注入，不新增 `mcp.servers` YAML `allow_private` 开关；生产配置没有该旁路。
  例外仍逐地址检查，只允许环回 HTTP 或明确授权的测试地址，不得沿用当前 `allow_private=true`
  跳过全部 IP 检查的行为，也不得放宽 userinfo、重定向或 TLS 规则。
- Loader 做静态 URL 与字段校验；每次建连仍由 transport 对 DNS 解析结果逐一做 IP 检查，
  防止把域名校验误当成 SSRF 防护。通过校验的地址必须与随后实际 dial 的地址一致，同时保留原
  hostname 的 Host / TLS SNI；仅预先解析一次不能宣称防住 DNS rebinding。IPv6 按地址范围判定，
  不以 `fe80` 字符串前缀代替 `fe80::/10`。配置加载本身不访问网络。
- `auth.token_ref` 沿用 #456 §6 的 `mcp/<server_id>/<alias>` 稳定 vault 别名；第三段是名称而非
  `TokenRef.build` 的 16 位 digest。alias 只接受 `Bridge::Naming` 的标识符，WP1 校验形状、server
  段与配置 key 一致，不把该字符串交给 `TokenRef.parse`。本条按 Maintainer 2026-12-21 补裁决修正
  #456 §10.1 的 `<digest>` 实现注：配置第三段是稳定 alias，内部派生 digest 不要求与之相等。
- WP2 从 metadata 得到 issuer/resource 后，以同一 server/alias 显式构造带完整 issuer/resource 的
  bound ref（或等价对象），再交 TokenStore / Manager；不要求 alias 等于派生 digest。TokenStore 仍须
  校验 bundle 的 issuer/resource，`McpTokenStore` 以 server/alias 命中同一 slash vault 路径。
- OAuth 授权码交换成功后把 TokenBundle 写入该 alias；轮换覆盖同一 alias。既有 `TokenRef.build` 的
  colon+digest 继续作内部规范/展示形，不是 Client 配置语法，也不与 slash 别名互相迁移；空
  issuer/resource 的 parse 结果不得送入 TokenStore。
- 日志、错误、状态快照、管理命令与 Web 均不得回显引用对应的秘密。
- 401 即使 token 未过期也强制刷新一次，仅用新凭据重试原请求一次；失败进入 `degraded`，不得
  退化为无鉴权请求。每次新调用动态取当前凭据；reload 或外部 vault 轮换后的下一次调用不得沿用旧值。

### 4.5 失败原子性

任一 server 的配置错误使整个候选配置装载失败，旧配置与旧 generation 继续服务。配置合法但连接失败
不是装载错误：新 Manager 将该 server 标为 `degraded`，其他 server 与 gateway 正常启动或切换。

## 5. Client Manager 与双 transport（WP2）

### 5.1 状态与监督

新增 `Mcp::Client::Manager`，由 gateway 内嵌持有。每个 enabled server 一个 Client 与一个监督 fiber：

```text
disabled → connecting → ready ⇄ degraded → stopped
```

- 启动时可并发连接不同 server；单 server 失败只进入 `degraded`，不阻塞其他连接或 gateway。
- 断线采用既有 Client 的有界指数退避与抖动；重连后重新 discover，不复用旧目录。
- 每次状态变化更新只读快照：server、transport、状态、协议版本、最近延迟、脱敏最近错误、目录数量、
  generation；不得保存或返回 token、完整响应正文或 stdio 环境值。
- stdio 是连接生命周期内的常驻子进程；HTTP 每请求使用独立客户端。两者都执行相同并发与结果预算。

### 5.2 发现与目录

连接建立后按 #456 §7.4 执行 discover 与 tools/resources/prompts 发现。目录缓存键包含 server、协议版本
与授权 scope；`list_changed` 只使目录失效并重新拉取，不直接信任远端增量。

Manager 是生产目录来源。它向桥接层提供不可变 `RemoteTool` 快照与对应 Caller，不让 Bridge 直接读取
可变 Client 内部状态。schema 非法、名称非法、URI 重复、描述超限或撞名的条目单独隐藏并记录发现错误；
同一 server 的其他合法条目与其他 server 不受影响。

现有基础件只作起点，不能当成上述目录契约已交付：WP2 须补齐 stdio 分页 cursor 与
`ttlMs/cacheScope` 传播、HTTP initialize 回退/状态/目录/stop，以及目录的不可变替换。
`list_changed` 后 tools 与四个通用 resource/prompt 工具都读取新 Catalog，不得保留旧数组。
Catalog 的 scope 缺失必须 fail-closed，ResourceReadTool 不得忽略 ToolContext 而放行资源读取。
RemoteTool 必须保留发现时的 annotations；只读当前 tools 数组而丢掉 annotations 不足以做 HostOverride。

### 5.3 进程与请求回收

- stdio 复用 `Platform::ProcessTree`，连接就绪后登记 ProcessRegistry，停止、degrade 与重连前注销；
  不复制第二套 kill 逻辑。请求超时不等于进程退出，连续超时、协议违规或退出才销毁连接。
- idle 回收只关闭当前 transport，Manager 保留配置；下一次调用可建立新连接，不得落入永久 stopped。
  配置删除或 gateway 停止才是终态。启动、握手或目录发现任一异常都先回收候选 transport 再 degraded。
- HTTP 不支持取消时按既有契约标 `outcome_unknown`；不得伪报远端无副作用。
- 删除、空闲超时、重连与 gateway 停止都有 deadline；超时后 stdio 终止进程树，HTTP 关闭在途请求。
- gateway 停止顺序：停止接收 MCP 新调用 → drain/终止在途调用 → 关闭 transport → 关闭 Manager。

### 5.4 有界调用记录

- 两个 Client 的局部 JSON-RPC id 不能直接充当运维 request id。Manager 为每次调用生成全局唯一于
  当前 retained history 的 opaque `request_id`，并把 server、tool、generation、状态、开始时间、耗时、
  错误码与安全结果摘要写入有界内存记录；默认最多保留最近 1000 条，不新增配置字段。
- 记录覆盖 connecting / completed / failed / timeout / cancelled / outcome_unknown；重启后历史清空，
  旧 id 返回 not_found，不声称持久审计。持久副作用仍以既有 EffectsLedger 为准。
- 摘要只含结果类别、字节数、digest 与 truncated 标记；不含完整正文、token、env 或认证头。
  Caller 必须接收本次调用上下文与 request_id，不能只传局部递增 id 后丢失归属。
- WP2 提供只读查询端口，WP3 的 `mcp.calls.get` 只读该端口，不另建历史副本。

## 6. 工具桥接与权限（WP2）

### 6.1 default-deny 与 allow 的组合

MCP 是额外来源闸。`tool_policy: default-deny` 下，Manager 保留可桥接目录，但不把远端工具默认加入
任何 Agent 的生效面。既有 `agents.<name>.tools.allow` 的 `"*"` 只维持非 MCP 工具的既有语义；
MCP 工具必须以完整名称 `mcp.<server>.<tool>` 显式列入目标 Agent 的 allow 才可见、可调用。

装配时从当前 generation 取不可变目录快照，构造 `McpTool` 并注册进该 Agent 的 Registry，再执行既有
allow 与 front-desk 裁剪。不得先把 MCP 工具写进共享 Registry 后让 `"*"` 隐式放行；也不得因为
default-deny 而丢弃目录，使显式 allow 无对象可装。`Tools::Face` 与管理面读取同一 generation 真值。

### 6.2 冲突与治理

- 跨 server 名称由 `mcp.<server>.<tool>` 隔离；同全名的内置、插件、MCP 或重复发现项发生冲突时，
  隐藏该远端条目并记发现错误。`Bridge.register` 的批量入口须逐条隔离 `ConflictError` / `NamingError`，
  不能因首条失败中断后续合法条目。
- 默认元数据仍是 `Effectful` / `High` / `NetWrite`；远端 annotations 不提权，只有 HostOverride
  可按 #456 §8.2 降级，不可逆工具仍走 L3。
- 调用经 Tools::Executor，复用审批、hook、台账、预算与会话上下文；Caller 只负责协议调用。
- schema 预校验、结果截断、非文本摘要、未知结果不重放与 resources/prompts 四个通用工具沿用既有实现。
- `Face.source_of` / 管理面来源必须把 `mcp.*` 标为 `mcp`，不得落入 base/builtin。ResultMapper 的
  timeout / cancelled / outcome_unknown 必须有稳定结构化 code/category，不得把非协议异常混成一种。

### 6.3 workflow 调用不能绕过授权

- DSL Validator 接受合法的 `mcp.<server>.<tool>` 与四个通用工具全名；语法放行不等于授权。
  不得因 `KNOWN_TOOLS` 只认内置与 `plugin.*` 而在装载期把 MCP 当未知工具，也不得借此默认放行。
- Engine 按 `workflow.agent`（缺省 main）取得该 agent 与当前 MCP generation 对应的有效
  Registry/Executor 投影，再解析和派发工具；该 agent 的 `tools.allow` 未精确列出全名时返回权限错误，
  不进入远端 Caller。不得先查 allow 后仍用不含 MCP 的全局 Registry 得 unknown_tool，也不得使用
  其他 Agent 已投影的全局 Registry 绕过判定。
- workflow 与 agent turn 复用同一 Executor 治理链。`ToolContext` 已有 `session_key` / `event_id` /
  `ledger` / `approvals` / `approval_mode`，但当前 Engine 没有为 workflow 传入有效 ledger/approvals；
  WP2 须构造有效上下文，并新增或派生明确的 agent 与独立 request_id。缺上下文或授权无法判定时
  fail-closed，不降级为只记日志后继续。
- 配置热更新后，新 workflow 调用使用新 generation 与新授权快照；在途调用沿用原身份至 drain。

## 7. generation 热更新（WP2）

1. ReloadManager 先完成全量配置解析与 WP1 校验；失败则保留旧 generation。
2. 为候选配置建立新 Manager 与新连接尝试。运行失败形成 `degraded` 状态，不伪装成配置错误。
3. 新 Manager 的目录与状态快照可读后，原子替换 gateway 当前 generation；其后新调用只用新快照。
4. 旧 generation 停止接收新调用，在 drain deadline 内完成在途调用，再按 §5.3 回收。
5. 删除 server 立即从新生效面消失；旧在途调用保留原身份与认证上下文。凭据轮换只影响新调用。

热更新不能只替换 Config::CURRENT 而留下旧目录；也不能先销毁旧 Manager 再尝试新配置。
`Tools::Face`、IPC 管理面与 Web 读到同一 generation，不允许各自缓存一份永久副本。

当前 ReloadManager 会在 `@on_apply` 前先换 Config::CURRENT。WP2 在 gateway apply 内先 prepare
候选 Manager，再以单个 MCP RuntimeSnapshot 提交配置、目录、授权与 Manager；MCP 读取方只读该快照，
不得在这个窗口内混用新 CURRENT 与旧 Manager。prepare 或 apply 失败时 ensure 停止候选并回收其
transport/进程，ReloadManager 回滚 CURRENT，旧 Manager 与旧 RuntimeSnapshot 继续服务。

“新调用”定义为在 generation 准入闸成功登记的调用。选择 RuntimeSnapshot 与 `begin_call` 必须在同一
同步边界完成；commit 后先 seal 旧代，再开始旧代 drain，seal 后不得再登记新调用。不得发生读取旧快照后
恰逢 seal、仍把调用登记进旧代的竞态。

## 8. 只读管理面（WP3）

### 8.1 IPC 与共享服务

新增只读命令：

| 命令 | 返回 |
|---|---|
| `mcp.servers.list` | server、transport、enabled、状态、协议版本、延迟、脱敏最近错误、目录数量、generation |
| `mcp.servers.get` | 单个 server 的上述状态、安全配置摘要与有界脱敏 `discovery_errors`；未知 `server_id` 返回 `not_found` |
| `mcp.bridge.tools.list` | 当前 MCP 工具全名、来源 server、风险、审批策略、schema 摘要、可见性/排除原因 |
| `mcp.calls.get` | 按 request id 返回状态、耗时、错误码与受限结果摘要；未知 id 返回 `not_found` |

所有命令读 Manager / Bridge 的当前只读快照，不直接打开 SQLite，不为读取主动连接远端或读取 vault。
参数使用 `server_id` / `request_id`，不与帧 `id` 混淆。
现有 `mcp.tools.list` 与 `mcp.tools.call` 的 Server Facade 语义和认证路径不变。新命令进入共享服务，
IPC 与 admin HTTP 只作传输适配。HTTP 沿用默认 token 认证，无 token 返回 401；IPC 沿用普通共享服务
只读命令的现行口径，不擅自新增 MCP 专用认证例外。

### 8.2 CLI

`sebas mcp` 增加 `servers list` 与 `servers get <server_id>` 只读子命令，经既有 IPC client 调共享服务；
未连接 gateway 时明确报 unavailable，不回退到直接读 SQLite，也不打印配置中的凭据或环境值。
原 `serve` / `token` 子命令不变，帮助文本同步登记。

### 8.3 sebas-web

在 `ShiningRay/sebas-web` 独立仓提交配套 PR：HashRouter 的 `#/mcp` 从 NotWiredPage 改为只读视图，
不与 gateway 的协议 `/mcp` 路由冲突。页面展示 server 状态、
transport、协议版本、延迟、最近错误与目录数量，并提供当前桥接工具只读表。浏览器只访问主仓
admin HTTP 映射，不直接连 IPC、SQLite 或外部 MCP server。

空目录、未装配、degraded、命令不可用与字段缺失必须有不同展示；不得把缺失值写成 0 或 healthy。
CoveragePage 只有在真实 API 与视图接线完成后才转为 wired。v1 没有增删改、启停按钮或写表单。
主仓 WP3 聚合两仓 PR 与验收证据，主仓 Automation scope 不包含独立仓路径。

## 9. 失败与安全矩阵

| 场景 | 必须行为 |
|---|---|
| 配置字段非法 | 拒绝整个候选配置，旧 generation 不变 |
| discover / initialize / OAuth 失败 | 单 server degraded，有界重连；不无鉴权重试、不装旧目录 |
| URL userinfo、私网、重定向、DNS  rebinding | fail-closed；每次建连重新检查，秘密不进错误 |
| stdio stdout 污染 / 进程退出 | 销毁该连接并脱敏记录；按监督策略重连 |
| 工具非法或撞名 | 隐藏该条目并记发现错误，其他条目继续 |
| 调用超时 / 取消 / 断线 | 区分 timeout / cancelled / outcome_unknown；副作用不盲重放 |
| 并发或响应超限 | busy 或截断/拒绝按既有契约执行，不产生无界资源 |
| 删除 server / gateway 停止 | 拒绝新调用，有界 drain，再回收 transport 与进程树 |
| 管理面缺数据 | 显式 unknown / unavailable / not_found，不伪造健康或零值 |

任何「MCP 因 allow 通配符默认可见」「token 或 env 秘密进入日志/回执」「首条撞名导致后续合法工具消失」
「删除后新调用仍进入旧 generation」「Web 绕过服务层直读存储」均为 No-Go。

## 10. 契约回写清单

WP1–WP3 随各自 PR 回写实现偏差；WP3 汇总完成：

- `docs/design/spec/09-admin-protocol.md`：新增四条只读命令、HTTP 映射与既有 `mcp.tools.*` 边界。
- `docs/design/spec/10-security.md`：MCP 来源 default-deny、显式 allow、SSRF、凭据与进程边界。
- `docs/design/spec/11-hot-reload.md`：MCP generation、旧调用 drain 与删除语义。
- `docs/design/spec/13-module-layout.md`：Client Manager、生产装配与管理面落位。
- `docs/design/spec/14-roadmap.md`：M12 状态与期级门禁证据。
- `examples/mcp/`：双 transport 的安全示例；不含真实 token、URL 凭据或宿主秘密。
- `mcp-protocol-support.md` 与本文件：实现偏差与剩余范围状态；不回溯改写 M8.3 历史验收。
- `CHANGELOG.md`：用户可见配置、显式 allow、只读管理面与迁移说明。

## 11. 验收口径

WP1、WP2 随包覆盖对应用例；WP3 组织独立 Verifier 对全链复验，证据进入 `m12-gate.md`：

- E1 配置：stdio 与 HTTP 合法样例可装载；未知字段、非法标识、非正预算、错误 transport 均拒绝。
- E2 原子性：多 server 中任一配置非法时旧配置与旧 generation 字节级行为不变。
- E3 stdio 全链：本地 fake server 完成 discover、工具发现、显式 allow 后调用、结果返回与停止回收。
- E4 HTTP 全链：由 spec factory 注入的环回测试 server 完成同一链路；生产配置无 allow_private
  开关；鉴权失败不无鉴权重试，秘密不回显。
- E5 default-deny：未配置 allow 及 `allow=["*"]` 的 Agent 均看不到 MCP；精确列名后仅该 Agent 可用；
  未精确列名的 workflow（含 `workflow.agent` 与缺省 main 两组）不得发出远端请求。
- E6 冲突隔离：内置/插件/重复发现撞名逐条隐藏，后续合法工具仍注册，前半批无误留；
  有界脱敏错误可从 `mcp.servers.get.discovery_errors` 查询。
- E7 监督与目录：单 server degraded 不阻塞其他 server；重连后目录重新发现，旧目录不复活；
  分页/ttl/cacheScope 生效，list_changed 后通用工具不读旧 Catalog，scope 缺失与越权资源读取拒绝。
- E8 热更新：新增、修改、删除分别切换 generation；新调用不进入旧代，旧在途调用身份不丢。
- E9 drain：删除与 shutdown 超时时有界回收 stdio 进程树或 HTTP 请求，无新增调用。
- E10 SSRF：userinfo、重定向、私网/回环/链路本地、完整 IPv6 范围、DNS 解析变化与非法 scheme
  均有负例；实际 dial 地址与通过校验的地址一致。
- E11 治理：L3 未审批拒绝，hook/台账/预算与既有 Executor 一致，未知副作用不自动重放。
- E12 IPC/CLI：四命令 IPC/HTTP 同 JSON，CLI 以人读格式渲染同一结果；未知 server/request 为 not_found，
  调用记录有界且 request_id 无局部冲突，现有 `mcp.tools.*` 对照组不回归。
- E13 Web：空、degraded、unavailable、正常四态可见；无写入口、无直连、无秘密，Coverage 状态属实。
- E14 安全：日志、配置快照、账本、IPC/CLI/Web 与 transcript 均无 token、env 秘密或完整敏感正文。
- E15 三平台：标准四条、三平台 spec/CI 与 release build 通过；Windows Job 与 POSIX 进程树分别留证。
- E16 文档：§10 各项同步，`check_docs` FAIL=0，verify docs 与 anchors 通过。

真实外部 MCP 服务、真实 OAuth 授权、公网部署与 sebas-web 浏览器真机展示没有实测时，必须在
`m12-gate.md` 与发版说明标为未验证，不得用本地 fake server 代替真实服务声明。

## 12. 工作包切片（M12）

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| M12-WP1 | `mcp.servers` 配置模型、双 transport 字段、静态校验、凭据引用形状与失败原子性 | 2–3 pd | #1016 |
| M12-WP2 | Client Manager、双 transport 生产装配、目录、有界调用记录、Agent/workflow 授权、热更新与回收 | 4–7 pd | #1017 |
| M12-WP3 | IPC/CLI/sebas-web 只读管理面、文档回写、独立验收与 M12 主期门禁 | 2–4 pd | #1018 |

合计 8–14 pd。WP1 → WP2 → WP3，使用 GitHub 原生 `blocked_by`；三包挂 M12 期子卡，
期子卡挂 Proposal #1000。#456 与 #697 是已交付基座，不建跨期边；#899 写侧不在本期，不建边。
WP3 通过只代表 M12 主期收口；v0.10.0 还须 M12.2-WP5（#1030）与其余 M12.2 四包清零。
挂 milestone 不代表可提前开工，仍须满足 active milestone、前置完成证据与外部依赖三闸。

## 13. 风险与未验证

- default-deny 要改变 MCP 来源与既有通配符的组合方式；必须保留非 MCP 工具对照组，不能误伤既有面。
- workflow 若继续使用全局 Executor/Registry 而不按 `workflow.agent` 重查授权，会绕过 default-deny；
  DSL 接受 `mcp.*` 与派发前权限检查必须同批交付。
- Manager、Face、Registry 与管理面共享 generation 是新接线；不能以进程内多个永久缓存替代单快照。
- stdio 子进程不是沙箱；POSIX 父死联动不承诺，Windows Job 行为须真机验收。
- transport 当前已有护栏仍需按 E10 复验， Loader 静态检查不能替代 DNS/连接时检查。
- 调用记录只是有界运行态，不替代持久账本；request_id、Catalog 与 RuntimeSnapshot 不得携带秘密。
- Web 在独立仓，主仓 CI 绿不等于浏览器视图已验收；两仓 PR 链接与未验证项必须齐全。
- 本地 fake server 与环回 OAuth 不能证明真实服务兼容；SDK、真实服务与授权矩阵按实测记录说话。

## 14. 实现回写（M12-WP3 #1018，2026-12-25）
- 已交付：WP1/WP2 现状保持不变；WP3 新增共享服务 `mcp.servers.list/get`、`mcp.bridge.tools.list`、`mcp.calls.get`（GET/token，IPC 与 admin HTTP 同 JSON）、CLI `sebas mcp servers list|get <server_id>`、gateway 当前 `RuntimeSnapshot` 注入与 sebas-web 独立 PR 的 `/mcp` 只读视图/Coverage wired；无写命令、无新配置字段。
- 实现偏差：`mcp.bridge.tools.list` 同时列远端工具（`kind=remote`）与通用 resource/prompt 工具（`kind=generic`，schema 摘要 type=generic）；`visible=false` + `excluded_reason` 表示桥接冲突/命名/重复隐藏，MCP 仍需 Agent 精确全名 allow（default-deny）；
  `config` 仅白名单预算/策略/transport/auth 模式与 scopes（不含 env、URL、token_ref、client_id、命令/args）；`summary` 为 `{category,bytes,digest,truncated}` 对象。
- 状态与未验证：WP3 为实现交付，M12 独立 Verifier 终验证据见 `docs/design/review/m12-gate.md`；真实外部 MCP/OAuth 服务、公网部署、真实 OAuth 授权与浏览器真机展示未实测，不得用 fake server 宣称兼容；M12.2-WP5 #1030 与其余 M12.2 清零前 v0.10.0 不发版。
