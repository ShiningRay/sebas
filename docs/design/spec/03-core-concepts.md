# design.md §3 核心概念模型

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§2](02-goals-non-goals.md) ｜ 下一节：[§4](04-architecture.md)

## 3. 核心概念模型：Account / Agent / Binding

三正交概念（融合 OpenClaw accountId/agentId/binding 与 Hermes RoutingIdentity 双身份解耦；OpenClaw §3、Hermes §4.2/§8.3）：

### 3.1 三概念定义

| 概念 | 定义 | 不包含 |
|---|---|---|
| **Account（账号）** | 一个渠道账号实例：`{account_id, channel_type, platform/base_url, credentials, token_ref, receive_mode}`。是「连接 + 凭据」的载体，只负责收发消息（渠道笔记设计启示 1） | 不含任何智能/人格/记忆 |
| **Agent（大脑）** | 一个人格化 agent 实例：人格（SOUL/system prompt）+ 记忆 + 会话库 + 工具集 + 模型配置 + 私有 cron + 管理面元数据（分类与标签 `category`/`tags`，配置为真相源，实例首建时固化，见 §3.4；[提案 agent-category-tags.md](../proposals/agent-category-tags.md)）（OpenClaw §9 agentId 语义；Hermes profile 的「完整 agent」减去凭据） | **不含渠道凭据**（与 Hermes profile 的关键差异：凭据归 Account，两轴正交） |
| **Binding（绑定）** | 路由表：把入站事件 `(channel_type, account_id, peer)` 映射到 `agent_id`，most-specific 优先（OpenClaw §9 binding 层级） | 不是配置的唯一真相源（只管路由） |

「哪个账号收」（transport）与「哪个 agent 执行」（runtime）是**两个可独立配置的轴**（Hermes RoutingIdentity：`transport_profile` / `runtime_profile`）。典型用法：两个企微账号（公司 A、公司 B）的消息都路由给同一个工作 agent；或一个 email 账号按发件人分流给两个 agent。

### 3.2 路由规则（most-specific 顺序，简化采用 OpenClaw 层级）

```
exact peer > parent peer > peer wildcard > guild+roles > guild > team > account > channel > fallback(owner)
```

- 同层按配置声明顺序；多字段之间 AND（OpenClaw §9）。
- `account: "*"` 匹配任意账号；省略 account 仅匹配该渠道默认账号（OpenClaw §3 语义细节：defaultAccount 显式配置 > 名为 default 的账号 > 排序第一个）。
- **fail-closed（非 solo）**：`mode: multi` 下无匹配 binding 的入站事件**丢弃**并记审计日志；`solo` 显式改为唯一 agent 兜底（见 [§3.5](#35-运行模式mode)）。
- 出站：动作显式指定 `(channel, account, peer)`；未指定账号时走该渠道默认账号（OpenClaw 出站默认账号规则）。
- **对话形态维度（M11，#923/#928）**：路由入参含 `conversation_type`（`p2p` / `group` / `local` / `unknown`）。非 solo 下 `peer: "*"` 只匹配 `p2p` / `local` / `unknown`，`group` 须命中显式 `peer` Binding，未命中走无 Binding 路径；solo 例外见 §3.5。
- **群绑定独占（非 solo）**：非 solo 下同一 Agent 不能同时是群显式 Binding 与其他任一 Binding 的目标，也不能拥有两个群显式 Binding；Loader 在装载、热更新与写命令同路径拒绝。solo 豁免见 §3.5。
- 群形态以 `ConversationTarget.classify(channel, peer)` 的 `group` 为准；`p2p` / `local` / `unknown` 不触发独占。需要同一人格兼服私聊与群聊时，用模板实例化独立 Agent。
- 群聊规范化与接入检查表见 [§5.11](05-multi-account.md)；实现验收口径见 [external-conversation-session-model.md](../proposals/external-conversation-session-model.md) §6。
- **入站消息调试日志**：`Bus#publish` 在入总线前（早于路由与 Binding 判断，无匹配 Binding 的消息也可见）于 debug 级为每条 `InboundMessage` 输出摘要，含 `channel` / `account` / `peer` / `conversation_type` / `sender_id` / `event_id` / `message_id`，存在时追加 `thread_id` / `team_id` / `ts` / `subject`。
- Lark 的 `peer` 为 `oc_<chat_id>`（群聊）或 `ou_<open_id>`（私聊），`sender_id` 为 `ou_<open_id>`。
- 调试摘要的正文经 `debug_text` 截断到 800 字符并转义为单行，默认 info 级别不输出；debug 日志会包含正文和平台内部 ID，排障后应切回 info。

### 3.3 会话键（含账号维度）

```
session_key = "agent:<agent_id>:<account_id>:<channel_type>:<peer>"
```

修复 autobot 的 `#{channel}:#{chat_id}` 无账号维度跨账号撞车问题（autobot B4：`bus/events.cr:29-31` 两个同渠道账号的同一 chat_id 会撞进同一会话文件）；`agent:` 前缀与 OpenClaw 单 agent 默认 `agent:main:main` 同构。

尾段 `peer` 是外部对话的稳定投递目标（`ConversationTarget.conversation_id`），不是发送者；群聊取平台群 / 频道 ID，私聊通常等于发送者 ID，TUI 为本地 peer；`thread_id` 只随来源元数据携带，不进会话键。详见 [§5.11](05-multi-account.md)。

### 3.4 配置树示例（YAML）

```yaml
# config.yaml —— 顶层：mode / channels / providers / agents / bindings / gateway
channels:
  email:
    accounts:
      - id: personal-gmail            # Account：一个 email 账号
        platform: imap.gmail.com      # IMAP 主机
        receive: imap-idle            # Gmail 与应用专用密码同走 IDLE（#23 裁决，§5.4）
        smtp: { host: smtp.gmail.com, port: 587, tls: starttls }   # 规范主机；缺省回退 platform
        credentials:                   # 值经 ${ENV} 展开；敏感值入 keyring（§10.2）
          user: ${MAIL_USER}
          password: ${MAIL_PASSWORD}   # 应用专用密码（§5.4；M1-WP7 起改 keyring 引用）
      - id: work-outlook
        platform: outlook.office365.com
        receive: imap-idle            # 非 Gmail 邮箱走 IMAP IDLE
        credentials:
          client_id: ${OUTLOOK_CLIENT_ID}
          refresh_token_ref: keyring:email/work-outlook/refresh_token
  wecom:
    accounts:
      - id: company-a
        mode: aibot-longconn          # 智能机器人长连接（优先形态，§5.5）
        credentials:
          corpid: ${WECOM_A_CORPID}
          aibot_secret_ref: keyring:wecom/company-a/secret
      - id: company-b
        mode: app-callback            # 自建应用回调（备选形态）
        callback_path: /cb/wecom/company-b/
        credentials:
          corpid: ${WECOM_B_CORPID}
          agentid: 1000002
          token_ref: keyring:wecom/company-b/callback_token
          aes_key_ref: keyring:wecom/company-b/encoding_aes_key
  lark:
    accounts:
      - id: feishu-main
        platform: feishu.cn           # base_url 必须入账号配置（§5.6）
        receive: ws-longconn
        credentials:
          app_id: ${FEISHU_APP_ID}
          app_secret_ref: keyring:lark/feishu-main/secret
      - id: lark-intl
        platform: larksuite.com       # Lark 与飞书账号体系完全独立
        receive: ws-longconn
        credentials:
          app_id: ${LARK_APP_ID}
          app_secret_ref: keyring:lark/lark-intl/secret

providers:                           # Provider 层（#214）：厂商级配置，agent 按名引用
  deepseek:
    api_key: ${DEEPSEEK_API_KEY}     # 启动时迁入 vault（§10.2）；多 agent 共享一份
    base_url: https://api.deepseek.com
    protocol: openai-compatible      # openai-compatible | anthropic（协议与厂商解耦）
    allow_insecure_http: false       # 默认拒绝远程明文 HTTP；见 §4.2.1 传输守卫
  anthropic:
    api_key: ${ANTHROPIC_API_KEY}
    base_url: https://api.anthropic.com/v1
    protocol: anthropic

agents:                              # Agent：大脑，可多实例
  main:
    provider: deepseek               # 引用 providers.<name>
    model: deepseek-chat             # 裸模型名（不再用 <provider>/ 前缀编码厂商）
    category: general                # 管理面分类（可省；[a-z0-9][a-z0-9-]* 1..64）
    tags: [assistant, triage]        # 管理面标签（多值可省；同词法，重复报错不去重）
    persona_file: agents/main/SOUL.md
    memory:
      window: 50                     # 既有字段：turn 历史尾部条数（默认 50），非巩固阈值
      # 可按 agent 覆盖全局 memory.*（字段可空，逐字段回退）：
      # inject: { enabled: true, soul: 4000, memory: 2000, user: 1000 }
      # consolidate: { enabled: true, window: 50, idle_after: 30m }
      # history: { max_lines: 2000, entry_chars: 200 }
    tools: { allow: ["*"] }
  work:
    provider: anthropic
    model: claude-sonnet-4
    persona_file: agents/work/SOUL.md

bindings:                            # Binding：路由表（数组，most-specific 优先）
  - { channel: email, account: work-outlook, peer: "*", agent: work }
  - { channel: email, account: personal-gmail, peer: "*", agent: main }
  - { channel: wecom, account: company-a, peer: "*", agent: main }
  - { channel: lark,  account: "*",       peer: "oc_review_group", agent: work }

workflows:                          # 编排定义，见 §7.6
  - id: digest-daily
    agent: scribe                   # 可选执行身份；缺省 main，工具面按该 agent 的 tools.allow（§7.6）
    trigger: { type: cron, schedule: "0 9 * * *" }
    actions: [ /* 动作序列，见 §7.6 */ ]

plugins:                             # 插件面（M3-WP4，§12；缺省关闭）
  dir: plugins                       # 开发/源码布局目录；未配置 = 不扫描不注册
  interpreter: mruby                 # 裁剪解释器（mruby-sandbox 构建发布）

gateway:
  http: { bind: 127.0.0.1, port: 18790, auth: token } # 可选 token（§9.1）；省略时读 ENV/.env 的 SEBAS_HTTP_TOKEN
  ipc: auto                          # NDJSON/IPC，见 §9
  collaboration: { max_hops: 4 }     # agent 间传递上限（防环），见 §8.1
  memory:                            # 记忆分层全局默认（M11.3-WP1 #956；可按 agent 覆盖）
    inject: { soul: 4000, memory: 2000, user: 1000 }  # 各层 token 预算；0 = 不设限；enabled 默认 true
    consolidate: { enabled: true, window: 50, idle_after: 30m }  # 巩固阈值与闲置触发
    history: { max_lines: 2000, entry_chars: 200 }     # HISTORY 轮转与单条截断
```

**记忆分层配置 `memory.*`（M11.3-WP1 #956）**：继承链为 内置默认 → `gateway.memory.*` →
`agents.<id>.memory.*`，字段可空逐字段回退，解析单点在 `Agents::Memory::Settings.resolve`
（契约 [agent-memory-layers.md](../proposals/agent-memory-layers.md) §4.7）。字段闭集：
`inject.{enabled,soul,memory,user}`（默认开启；预算默认 4000/2000/1000，`0` 不设限）、
`consolidate.{enabled,window,idle_after}`（默认开启；window 默认 50 条未巩固消息、idle_after 默认 30m）、
`history.{max_lines,entry_chars}`（默认 2000/200）。既有 `agents.<id>.memory.window`（默认 50，`agents.create`
的 `memory_window` 参数写入同一字段）是 turn 历史尾部条数，语义不变且不在 `memory.*` 继承链内；巩固阈值是
`memory.consolidate.window`。非法值（负预算、非正 window / max_lines / entry_chars、非法时长串）装载期拒绝；
热更新见 [§11.3](11-hot-reload.md)。

**MCP Client 配置 `mcp.servers`（M12-WP1 #1016）**：在既有 `mcp.server`（Server Facade，形状不变）旁新增
`mcp.servers` mapping，缺省 `{}` 表示没有 Client 接入；配置在 `Loader` 中一次静态校验后进入不可变快照，
`Manager` 不回读 YAML。每个 key 是稳定 `server_id`，与远端工具名复用 `Bridge::Naming`：ASCII 字母或数字开头，
后续仅 ASCII 字母、数字、`_`、`-`，最长 128 字节。合法双 transport 样例：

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

- **共同约束**：缺省 `enabled=true`、`timeout_ms=30000`、`max_concurrent_calls=4`、
  `max_response_bytes=262144`、`tool_policy=default-deny`（首版闭集仅此值）；stdio 另有
  `idle_timeout_ms=300000`，HTTP 不收 `idle_timeout_ms`。预算必须为正整数，零、负数、浮点/无限值拒绝；
  未知字段、跨 transport 字段、未知 transport 与非法标识在装载期拒绝。
- **stdio**：`command` 必填、`args` 为字符串数组，argv 不经 shell；`cwd` 若给出必须是存在的目录，相对路径以
  配置文件所在目录解析并固定为快照中的绝对路径。`env` 只允许覆盖既有 `StdioTransport::ENV_WHITELIST`
  白名单内的非秘密平台变量（`PATH`/`HOME`/`LANG`/`LC_*` 等），不在白名单的键（如 `OPENAI_API_KEY`）拒绝，
  不继承整个宿主 ENV；stdio 不接受 `url`/`auth`，也不新增明文 token 或 token_ref→env 注入字段。
- **Streamable HTTP**：`url` 必填，静态校验只接受 HTTPS，禁止 userinfo、fragment、非法端口、`localhost`、
  回环/私网/链路本地/保留地址字面量（含完整 IPv6 范围与 IPv4-mapped/NAT64 内嵌地址）；域名不解析 DNS，
  连接时由 transport 对每次实际 dial 地址逐 IP 检查。生产配置没有 `allow_private` 等 YAML 旁路；
  环回/私网测试例外只由 spec 的 Manager/transport factory 注入，配置加载本身不访问网络。
- **auth/token_ref**：`auth` 可选；若声明则 `client_id` 与 `token_ref` 必填，`mode` 缺省且仅允许 `oauth`，
  `scopes` 为字符串数组（元素非空）。`token_ref` 是 #456 §6 的 `mcp/<server_id>/<alias>` 稳定 vault 别名：
  server 段必须等于配置 key，alias 只要求 `Bridge::Naming` 标识符（不要求等于 16 位 digest，如 `token`
  合法）；WP1 只做静态形状校验，不调用会丢失 issuer/resource 的 `TokenRef.parse`、不读 vault、不发起连接。
  不新增明文凭据字段，未知/明文 token 字段按未知键拒绝。
- **失败原子性**：任一 server 配置非法使整个候选配置装载失败，`ReloadManager` 保留旧配置与旧 generation
  快照（旧对象与旧 servers mapping 不变）；配置合法但连接失败属 WP2 的运行态 `degraded`，不是装载错误。
  热更新仍走先验后换，下一 turn/下一次 generation 切换生效，见 [§11.3](11-hot-reload.md)。

**MCP Client 生产装配（M12-WP2 #1017）**：`Mcp::Client::Manager` 位于 gateway 内嵌 fiber，每个 enabled
server 一个监督 fiber：`Connecting → Ready → Degraded → Stopped`（`Disabled` 不启动），单 server 失败只
degraded 并做有界指数退避+抖动重连，不阻塞其他 server 或 gateway；重连前清空旧目录并重新 discover。
状态快照只含 server/transport/状态/协议版本/延迟/脱敏最近错误/目录计数/generation/发现错误，不含 token、
完整正文或 env 值。

- **stdio / HTTP**：stdio 复用 `Platform::ProcessTree` 与 `ProcessRegistry`（就绪登记，停止/降级/重连前
  注销）；HTTP 每请求独立客户端，连接时由 `DestinationGuard` 重新解析 DNS 并校验全部 IP，实际 dial 使用
  通过校验的数值 IP（保留 Host/SNI），拒绝 userinfo/fragment/重定向/私网回环链路本地与保留范围；环回测试
  例外仅由 spec 的 Manager/factory 注入。调用超时只取消该次请求，不等同进程退出；HTTP 不支持可靠取消的
  在途请求标 `outcome_unknown`；未知副作用不自动重放。
- **目录与桥接**：分页 cursor 拉全 tools/resources/templates/prompts 并传播 `ttlMs`/`cacheScope`；
  `list_changed` 只使目录失效并重新拉取（不信任远端增量、旧 Catalog 不复活）；`Catalog` scope 缺失
  fail-closed，`ResourceReadTool` 将 `ToolContext` 传入 scope 判定；发现阶段非法/重复条目逐条隐藏并记
  有界脱敏发现错误，`Bridge.register` 批量入口逐条隔离 `ConflictError`/`NamingError`，不覆盖、不改名、
  不中断后续合法条目。
- **default-deny 与授权**：MCP 工具全名 `mcp.<server>.<tool>`，必须被目标 Agent 的 `tools.allow` 精确
  列出才可见/可调用；既有 `allow=["*"]` 只维持非 MCP 工具语义，不隐式放行 MCP。装配从当前 generation
  目录快照取不可变目录构造工具面，不先写共享 Registry 让 `*` 放行；DSL 接受合法 `mcp.*` 与四个通用
  resource/prompt 工具全名，Engine 按 `workflow.agent`（缺省 `main`）重查精确 allow，未授权返回权限错误且
  不进入远端 Caller；workflow 经既有 Executor 复用审批/hook/台账/预算，并传入有效 ledger/approvals 与
  独立 request_id。
- **generation 与调用记录**：Gateway 当前只持一个 `RuntimeSnapshot`（Manager+config+generation）；
  热更新先 prepare 候选，提交时原子替换快照，再 seal 旧代、有界 drain、回收旧 transport/进程；删除
  server 立即从新投影消失，旧在途调用保留旧 generation/身份至 drain；prepare/apply 失败回收候选并
  保留旧快照。Manager 生成当前 retained history 内全局唯一的 opaque `request_id`，默认保留最近 1000 条
  调用记录（状态/耗时/稳定错误码/安全摘要：结果类别、字节数、digest、truncated，不含正文/token/env/
  认证头）；提供只读查询端口供 WP3 管理面消费。OAuth `token_ref` 以同 server/alias 与 metadata 的
  issuer/resource 构造 bound ref，401 强制刷新一次，失败 degraded 且不无鉴权重试，秘密不进错误/日志/
  快照/记录。

**`agents.d/`（M11.2-WP2 #937）**：与 `config.yaml` 同目录的 `agents.d/` 是 Agent 配置的第二个落点
（契约 [agent-manifest-format.md](../proposals/agent-manifest-format.md) §4.3）：

```text
<config_dir>/
  config.yaml            # agents.<id> 可整节点覆盖 agents.d 同名条目
  agents.d/
    writer.yml           # AMF v1；文件名（去扩展名）即 id
    reviewer.yaml
```

- **文件与合并**：直接子文件 `*.yml` / `*.yaml` 各放一份 AMF v1（一文件一 Agent，文件名即 id；
  `id` 可省，出现须等于文件名）；按文件名排序并入 `agents`。子目录与非 YAML 文件忽略；目录不存在
  视为空；同 id 重复或内容非法在装载期拒绝。
- **覆盖优先级（ii）**：主配置 `agents.<id>` **整节点覆盖**同名 `agents.d` 条目——整个节点以主配置
  为准，不做字段合并——并记 info 日志；被覆盖条目的 `origin` 为 `config`。
- **校验**：合并后的 `agents` 走既有 `Loader.validate` 同一判据；来自 `agents.d` 的错误路径带来源
  `agents.d/<file>#<id>.<field>`。
- **真相分工**：`agents.d/<id>.yml` 是配置字段的真相；`agents_root/<id>/SOUL.md` 是人格的真相。
  `agents.list` 以 `origin`（`config` / `agents.d`）标出条目来源，见 [§9.2](09-admin-protocol.md)。
- **热更新**：目录增/改/删文件走先验后换，删除条目与主配置删除同语义，详见
  [§11.3](11-hot-reload.md)。

### 3.5 运行模式（`mode`）

顶层可选 `mode` 闭集为 `multi`（缺省，多 Agent 编排）与 `solo`；其他值由 Loader 在装载/热更新期拒绝。
`Config#solo?` / `Config#solo_agent_id` / `Config#default_agent_id` 是模式与唯一 agent 的判定入口。

| 维度 | `multi`（缺省） | `solo` |
|---|---|---|
| Agent 集合 | 可多个；`agents` 空时内存补 `main` | 严格 1 个：空补 `main`、1 个沿用；合并 `agents.d` 后 >1 个拒绝装载与热更新 |
| 渠道路由 | Binding most-specific；未命中走原 fail-closed / reception / owner-only 闸 | 唯一 agent 接收全部入站（含群聊与 `weixin`/`qqbot` 未绑定消息），跳过无 Binding 丢弃/前台分支 |
| 显式 Binding | 可指向不同已声明 agent；群绑定独占生效 | 只允许指向唯一 agent（可省略不配）；群聊已显式共享唯一 agent，豁免群绑定独占校验 |
| TUI | 显式 binding > `main` > 唯一 agent | 免 binding 解析唯一 agent；`TuiBindings.accepts?` 只接受唯一 agent |
| workflow 身份 | `workflow.agent` 去空白非空优先，否则 `main` | 新 run 恒取唯一 agent；`workflow.agent` 指向其他 id 在装载/写校验期拒绝（Validator agent 存在性校验） |
| 扫码 onboarding | `--agent` / `agent_id` 缺省落 `main` | 缺省或 Web 表单留空省略 `agent_id` 时落配置合并后的唯一 agent；显式传其他 agent 由 Landing 校验拒绝 |

- **单点派生**：`RunSession.agent_id` / `RunSession.for` / `RunSession.hook` 按配置快照给出 workflow owner、
  engine 会话键与 hook 会话键；`Engine#ctx_session_for`、MCP 分支的 agent 查找、
  `RunEndCompaction.agent_id` / `applicable?` 与 webhook admission 的会话键/lifecycle 归属共用同一口径。
- **热更新与在途边界**：切到 solo 或更换 solo 唯一 agent 走先验后换，合法候选作用于新入站与新 run。
  聊天侧已 admission 批次的会话键是调度保序单位，按既有冻结规则跑完不改投；workflow 侧
  `RunSession.lock_owner` 在 solo 下把显式 `ctx_session`、payload 持久化 session（含重放与续跑）
  中 `agent:` 键的 owner 段统一锁成唯一 agent，保留账号/渠道/peer 或 engine 后缀——历史重放/恢复
  也不会以已移除的旧 agent 段执行（DSL fork 的 parent_agent_id 取自该键因此同为唯一 agent）。
  非 solo 的显式会话与持久化 session 仍原样优先。
- **管理与分身**：`agents.create` / `agents.import` 新增第二个 agent 时因 Loader 拒绝而回滚配置、
  `agents.d` 文件与目录；`agents.update` 修改唯一 agent 自身仍允许，`agents.list` 只返回配置内这一个 agent。
  fork 分身是并行子任务而非第二个配置 Agent，其 provider 与父身份解析在 solo 取唯一 agent
  （`default_agent_id`），不再硬编码找 `main`；`message_agent` 也只能投递给 `config.agents` 内存在的目标。
- **安全代价（显式知情选择）**：solo 同时放开「无 Binding 私聊丢弃」「群聊显式 peer 绑定且独占」与
  「`weixin`/`qqbot` 未绑定 owner-only 丢弃」三道入站闸。任何能向已接入账号发消息的个人或群都可能
  触发该唯一 agent，并接触其工具面与共享 Agent 记忆；非 solo 三道闸完全不变。建议只接可信账号，
  并用 `agents.<id>.tools.allow` 收敛工具权限。

最小配置（`agents` 与 `bindings` 都可省略；密钥用环境变量展开）：

```yaml
mode: solo
providers:
  deepseek:
    api_key: ${DEEPSEEK_API_KEY}
# agents 省略 -> 内存补 main；或只声明一个自定义 id：
# agents:
#   assistant: { provider: deepseek, model: deepseek-chat }
```

**公告广播核心（M12.6-WP1 #1065）**：`Orchestration::Notices` 提供一次广播的持久事实与聚合回执。
`Broadcast` 保存 `broadcast_id`、`kind`、`severity`（info/warning/critical）、可选 `title`、`body`、
`source`、`created_at` 与发射时排序去重的 `targets_snapshot`；首次发射原子写一条 `broadcasts` 行与
每个目标一条 `broadcast_deliveries` 行（`delivery_id=notice:<broadcast_id>:<agent_id>`、会话键
`agent:<agent>:internal:notice:system`），逐目标 admission 由外部回调注入（核心不依赖 Gateway）。
同 `broadcast_id` 同内容指纹重发不新建广播、不改目标快照：已 accepted 目标计 `duplicate` 不再入队，
上次 rejected/skipped 目标重试；同 id 不同内容拒绝为 `broadcast_id_conflict`。部分失败逐目标入账、
不回滚；回执 `broadcast_id/total/accepted/duplicate/rejected/skipped` 的数组按 agent 排序，原因闭集为
`admission_rejected`、`unknown_agent`、`session_archived`。持久层迁移 v23 新增 `broadcasts` 与
`broadcast_deliveries`（`src/platform/store/notice_store.cr`）；`notices.max_targets` /
`notices.max_body_bytes` 超限在发射入口拒绝且不创建广播行（管理面 400 / 自动源记 WARN）。notice 会话
投递、管理面命令与配置热更新、账号健康事件源分别由 M12.6-WP2–WP4 接线。

**email 原件留存与 `message.raw`（M12.3-WP2 #1039，契约 §5.3/§5.4）**：顶层
`inbound_raw` 配置（`enabled` 缺省 false，`max_message_bytes` 缺省 26_214_400、合法 1–64 MiB，
`retain_days` 缺省 30、合法 1–365；Strict 装载校验，热更新失败保旧）控制 email 适配器在
`event_id` 派生后、推进游标前将原件原子写入 `<data_dir>/inbound_raw/<sha256(event_id)>.eml`
（目录 0700/文件 0600，同目录 temp + fsync + rename）；写盘失败只告警、不阻断解码正文投递与
游标推进，且正文末尾提示只在留存成功时出现。持久层 v24 新建 `inbound_raw` 表（`event_id`
主键、`session_key`/`channel_type`/`account_id`/`peer`/`bytes`/`sha256`/`path`/`received_at`，
`(session_key, received_at)` 索引；`path` 为相对 data_dir 的受控路径）；Gateway 仅在 admission
accepted（含前台路径）且原件文件存在时写索引，duplicate/rejected 不写、重复 accepted 幂等。
只读工具 `message.raw` 注册进基础工具面，仅按 `ToolContext#session_key` 查询当前会话：无参清单
（≤50 条）、`event_id` 结构、`part(raw|html|text)` 分页（offset/max_chars）、`attachment`
单个解出到 `<hash>/attachments/<seq>-<净化名>`；输出恒包 `[UNTRUSTED_MAIL_RAW ...]` 边界，
foreign/unknown 同为 `not_found`、`session_key` 越权 `scope_denied`、关闭/过期/缺失/损坏为
`raw_unavailable`；不加入 `Reception::READ_ONLY_TOOLS`，不扩 Fork 默认只读档；声明
`SideEffect::FileWrite` + 自记账，仅实际附件解出记一笔，只读动作不污染副作用台账。

**email 体积预检、清理、入站 scrub 与丢弃可观测（M12.3-WP3 #1040，契约 §5.5）**：`ImapClient` 对每个 UID
先取 `RFC822.SIZE`（`enabled` 与否都生效）；超过 `max_message_bytes` 时不发 `BODY.PEEK[]`，只取
`HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)` 并复用 WP1 头解码产出合法 UTF-8 头部占位
（含原大小/上限、正文与附件未下载说明），照常推进游标与投递且不写原件/索引；缺 `RFC822.SIZE` 走保守
头部占位路径。Gateway 启动同步且周期（默认 1 小时）执行 `Store#sweep`：删到期 `inbound_raw` 行、
`.eml` 与 attachments 目录（文件缺失告警并清行），回收 mtime>24h 的无索引孤儿与残留 `.part`/`.tmp`，
失败隔离并记录计数；被清理的 event_id 墓碑使 `message.raw` 返回 `raw_unavailable`。入站统一 scrub
（`content`/`source.subject`/`source.sender_name`，非法 UTF-8→U+FFFD，合法字节不变）覆盖 bus/schedule/
前台 admission/process_message/transcript，`strip_email_quote_junk` 对非法输入不抛。v25 新建
`inbound_drops` 表（仅元数据，`(session_key, notified_at)` 索引）；仅 email 的 `no_binding` 与
`admission_rejected`（含前台 rejected）写入，duplicate/accepted 与其它渠道不写。`Gateway#agent_turn`
把当前会话未通知 drops 附在系统提示末段（event_id/reason/bytes/peer/created_at）并置 `notified_at`，
每行只提示一次、其它会话不可见、不进 transcript。只读命令 `inbound.drops.list` 注册进 79 条
`Commands::COMMANDS`、IPC `CAPABILITIES` 与 `GET /api/v1/inbound.drops.list`，需管理 token（非匿名），
支持 `limit`（1..200，缺省 50）与可选 `session_key`，只返回元数据、不含正文/原件/凭据。

要点：

- **应用根目录（#274，M5.0-WP3 已实现）**：完整契约见 [proposals/sebas-home.md](../proposals/sebas-home.md)。
    - **根目录与默认路径**：默认 `~/.sebas`，可由 `SEBAS_HOME` 覆盖（空白值拒启不回退；`~` 在路径层展开；相对值以启动目录立即绝对化，解析后进程内不再改变）。默认配置为 `<home>/config.yaml`，配置缺失 fail-fast 并展示实际查找的绝对路径。
    - **相对资源路径**：省略 `gateway.data_dir` 时解析期取 `<home>/data`（不向 YAML 树注入绝对路径）；显式相对值与相对 `agents.<name>.persona_file`、`plugins.dir` 均以实际配置文件目录为基准。显式 `--config` 只决定配置文件，不反向改变根目录或默认数据目录。
    - **旧布局回退**：未传 `--config` 且 `<home>/config.yaml` 不存在、启动目录有旧 `config.yaml` 时，一个版本的受限回退读旧文件并警告（展示配置与实际数据路径；绝不自动复制或搬移）。
    - **热更新**：不重读 `SEBAS_HOME`、不改换数据库/vault/IPC discovery；`data_dir` 变更 restart-required。POSIX 目录权限过宽只告警。

- **端口**：`http.port` / `ipc.port` 可填 `0`，表示由内核分配空闲端口（listen 后回写实际端口）；spec 与同机多实例用它避开默认 18790/18791。

- **渠道配置**：`channels.<type>.accounts[]` 为**数组结构**，每项一个账号一套凭据（autobot B1 的改造方向：`accounts: Array[AccountConfig]`；OpenClaw 的具名账号条目同构）。
- **敏感值**：配置加载沿用 autobot 的 `${VAR}` 展开 + chmod 0o600（autobot A 级件：`config/loader.cr` 机制），但敏感值改为 keyring 引用（`*_ref: keyring:<namespace>/<key>`，§10.2）。
- **provider 配置**（#214）：厂商级密钥 / base_url / protocol 独立于 agent，`agents.<name>.provider` 引用 `providers.<name>`，model 为裸模型名。
- **缺省 Agent**（2026-12-22）：`agents` 缺失或为空对象时，加载期自动生成内存态 `main`——provider 取已声明 providers 的 `deepseek`（没有则名字序第一），模型取厂商默认模型（`Providers::Spec.default_model`，否则 `extra_models` 首项）；无 providers 时用 legacy `deepseek/deepseek-chat`。显式声明任一 agent 不做补全，生成结果不写回 YAML。
- **旧配置迁移**：旧形状（`agents.<name>.api_key` + `<provider>/<model>` 前缀推断、`provider_ref` 兼容字段）仍可加载并在启动时输出迁移指引，不静默失败。
