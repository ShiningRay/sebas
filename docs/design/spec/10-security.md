# design.md §10 安全模型

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§9](09-admin-protocol.md) ｜ 下一节：[§11](11-hot-reload.md)

## 10. 安全模型

### 10.1 fail-closed 清单（默认贯穿，Hermes §6/§8 借鉴 4）

| 场景 | 默认行为 |
|---|---|
| 路由无匹配 binding | 非 solo（缺省 `multi`）：丢弃 + 审计日志；显式 `solo`：直达唯一 agent（见 §3.5） |
| 回调无对应 adapter / 验签失败 | 404 / 401-403（Hermes） |
| 企微回调 receiveid(corpid) 不匹配 | 拒绝（防跨企业混串，渠道笔记 d3） |
| secret 无 scope（工具试图读不属于当前账号/agent 的凭据） | **raise 拒绝**（Hermes `UnscopedSecretError`；本平台经类型系统：凭据句柄构造时绑定账号命名空间，拿不到别人的句柄） |
| 审批超时 / 无人值守 | **deny**（Hermes 层 2 三键） |
| 审批卡展示不全的命令 | 只提供 Deny（Hermes 细节级借鉴） |
| 配置未加载时的 admin 列表 | 空列表=无管理员=拒绝（Hermes） |
| 重复凭据注册 | park 拒绝启动，不崩溃（Hermes） |
| 云端 SDK ambient 凭据链 | 不使用；账号无完整凭据则该 provider 拒绝（Hermes §2） |
| MCP 工具默认可见性 | **default-deny**：目标 Agent `tools.allow` 必须精确列出 `mcp.<server>.<tool>`；`allow=["*"]` 不隐式放行 MCP，workflow 按 `workflow.agent` 重查 |
| MCP 发现非法/重复/撞名条目 | 逐条隐藏并记有界脱敏发现错误，不覆盖既有工具、不中断后续合法条目 |
| MCP HTTP 目标/重定向/DNS 变化 | 静态 HTTPS + 连接时对全部解析地址重校验，实际 dial 用通过校验的数值 IP；禁 userinfo/fragment/重定向/私网回环链路本地与保留范围 |
| MCP 401/鉴权失败 | 刷新令牌一次（有界）再试；失败进入 degraded，不无鉴权重试，token/响应正文不进错误、日志、快照或调用记录 |

> `mode: solo` 还会显式放开群聊显式绑定独占与 `weixin`/`qqbot` owner-only 无绑定丢弃；这是操作者选择的
> 便利模式而非默认安全基线，影响面与收敛建议见 [§3.5](03-core-concepts.md)。非 solo 上表默认不变。

### 10.2 凭据保护

- **从明文 YAML 迁到 OS keyring / 静态加密**（autobot B10 教训：明文 YAML+.env 仅 chmod 0o600）：
  - 首选 OS 凭据库：Windows Credential Manager / macOS Keychain / Linux secret service，主密钥托管于此；
  - 存量静态加密：AES-256-GCM 加密 secret 文件，主密钥入 keyring（OWASP Secrets Management 参考路线，渠道笔记 d1 工程建议）。
- **命名空间隔离**：key 按 `(渠道类型, 账号ID)` 命名空间（渠道笔记 d1）；LLM provider 密钥按 `("provider", 名称)` 命名空间（#214，agent 级遗留密钥仍走 `("agent", 名称)`）；日志全程脱敏 token/secret（autobot 已有 `LogSanitizer.redact_credentials` 可搬，A9）。
- **支持轮换**：企微/飞书 secret 均可在管理后台重置，OAuth refresh token 可撤销；管理面提供 `accounts.rotate-credential`；provider 密钥轮换（#214）改 `providers.<name>.api_key` 热更新即生效——一次轮换覆盖全部引用该 provider 的 agent，下一 turn 使用新密钥。
- **轮换 source-only 与不回显口径**（M8.8-WP3 #848；M8.8-WP5 #850 端到端核验后回写）：`accounts.rotate-credential` 只收**来源引用**（`file:<path>` / `env:<NAME>` / `stdin`，file/env 由 gateway 就地读取），任何通道（HTTP 载荷、CLI 位置参数）出现明文 secret 一律 400 拒收——明文值只进 vault，永不出现在回执、日志、错误或响应里（端到端实测：轮换值在全部输出/日志/配置中零出现）。存量明文账号首次 rotate 是**显式迁移**：同一配置写事务内整组明文迁 `credential_refs`（vault 先写，Loader 先验被拒或原子写失败时逆序恢复 vault 快照，配置与 vault 都回滚）；Q4 缺凭据账号首填同样落 refs（只写 vault 会让重启丢凭据）。vault 写入失败 fail-closed（不产生半态）；账号命名空间 `keyring:<channel>/<account_id>/*` 隔离，跨渠道同名账号轮换互不串扰，`accounts.delete` 不自动清理 vault 命名空间（显式警告，防误删共享凭据）。
- **最小权限**：企微应用可见范围最小化、secret 按能力拆分；飞书应用按需申请 scope；Gmail 走应用专用密码（#23 裁决）时不涉 OAuth scope，若日后切 Gmail API 须用细粒度受限 scope 而非完整邮箱 scope（渠道笔记 d2、[§5.4](05-multi-account.md)）。
- 官方底线遵守：secret/token 只存服务端（本平台进程），不入前端/安装包/日志（渠道笔记 d1 三家一致原文）。

### 10.3 审批链

分层（借鉴 Hermes 八层中适用于个人平台的子集）：

1. **用户鉴权**（谁可对话）：渠道级 allowlist（autobot `allowed?` 的 `"*"`/ID 管道匹配机制保留，A 级件）→ 全局 allowlist → **默认 deny**。
2. **危险命令审批**：`approval.mode: smart|manual|off` + `timeout deny` + `deny`（用户 fnmatch 黑名单）+ `command_allowlist` + **hardline blocklist 不可 override**（§7.5）。
3. **文件写安全**：protected paths 硬拒（`~/.ssh/`、`~/.aws/`、`.env`、token 缓存等；Hermes 层 3）。
4. **MCP/外部工具**：精确控制加载哪些工具（`tools.allow` 精确全名，`*` 不隐含放行 MCP）；远程 annotations
   不降低默认 Effectful/High/NetWrite；调用统一经既有 Executor 的审批/hook/台账/预算，L3 未批拒绝，未知
   副作用不自动重放；工具花费上限是预算不是提示。

### 10.4 Sandbox 策略（Windows 个人部署）

- **应用层策略**而非内核沙箱：Windows 无 bubblewrap；autobot 的 bwrap/docker 路线在 Windows 不可用（旁证 §三.5）。
- 机制：workspace_only 路径校验（工作区外的写需审批）+ 系统敏感目录屏蔽 + 外部内容一律按 untrusted 包装（OpenClaw 借鉴 8：joinIntro 零工具、网络读取 taint 当前 turn）。
- **诚实文档化**：sandbox 自认非完美边界，写清「做不到什么」（OpenClaw 反面教训 4：read-only mount 只防改不防读等局限要在文档明示）。
- Gateway 默认 localhost-only；远程走 Tailscale（§9.1）。

### 10.5 扫码 onboarding 的设备码、凭据落地与端点白名单（M8.7-WP5 #825 核验）

契约：[channel-qr-onboarding.md](../proposals/channel-qr-onboarding.md) §5/§6。本节为 #825 验收后回写的现行口径。

- **端点白名单写死，两处校验**：飞书 `ALLOWED_HOSTS = {accounts.feishu.cn, accounts.larksuite.com}`
  （`src/platform/onboarding/feishu.cr`），企微 `{work.weixin.qq.com}`（`wecom.cr`）；适配器**构造期**与
  **每轮 poll** 都校验，越界抛 `EndpointNotAllowedError` 且不发请求、不回退别的主机。探测端点同样写死
  （`open.feishu.cn`/`open.larksuite.com` 的 tenant_access_token、`wss://openws.work.weixin.qq.com` 握手，
  `probe.cr`），不复用用户可配 `api_base_url`；本流程无用户可配 base URL。
- **设备码生命周期（两平台不同）**：飞书 `device_code`（RFC 8628，514 字符量级）只存适配器内存，
  终端展示的 `verification_uri_complete` 仅含 `user_code`——设备码不出进程（实测：真实 begin + 3 轮 poll
  的全部输出中设备码出现 0 次）。企微 `scode` 是**二维码载荷本身**：`auth_url = …/ai/qc/c?s=<scode>`，
  终端/管理台按协议必须展示该 URL 才能扫码；因此企微侧的重放面=「见到二维码/URL 的人可重新打开建
  机器人页」，真正的凭据签发仍需扫码人（租户管理员）在手机端完成身份授权。`scode` 与 `bot secret`
  不进日志、回执与异常消息（`wecom.cr` 头注约束，实测成立）。企微 `query_result` 对仅持有 `s` 的
  第三方在他人授权后是否返回凭据，属平台侧行为，**未实测**（[m8-gate-m87.md](../review/m8-gate-m87.md) 列风险）。
- **面板与验证码（M10.2-WP8 #882）**：零构建面板（`src/admin/web/static/`）的 onboarding 区只把验证码放进单次
  请求体——输入框 `type=password`、提交后立即清空、不进 localStorage/sessionStorage、不回显；回执不回显
  token 与 secret（服务端本就不回传）。attempt_id 只存本页内存，刷新即失效。
- **凭据落地顺序与形状**：凭据（lark `{app_id, app_secret}` / wecom `{bot_id, aibot_secret}`）轮询成功后
  仅存内存 → `Landing` 先写 vault（AES-256-GCM，主密钥走 OS keyring、不可用时 0600 master.key 回退）→
  配置只写 `keyring:<channel>/<account>/<name>` 引用并 `write_atomic` 0600 发布；配置中实测 0 明文，
  vault 密文实测不含敏感明文子串。失败按引用回滚，只回滚本次 attempt 自写内容（§5 契约）。
- **answers.json 禁止秘密**：解析期任何键名匹配
  `/api[_-]?key|token|secret|passwd|password|credential|private[_-]?key/i` 即拒绝
  （`answers.cr` `reject_secret_keys`，实测 `answers.secret` 拒绝）；`credential_refs` 整块豁免但要求
  全值 `keyring:` 前缀。setup **从不写出** answers.json（只读输入），扫码凭据不进 answers 流。
- **失败路径零残留**：取消（幂等）、过期（平台侧或刷新 3 次耗尽）、拒绝、poll 传输异常均终止于
  `cancelled/expired/denied/failed`，流程未到 `authorized` 前不触碰 vault 与配置（实测三路径运行前后
  data_dir 逐文件哈希零变化）；探测失败不回滚已写账号，回执 `Unverified`「已保存、连接未验证」且
  探测明细不进配置与日志（`probe.cr` 契约，实测回执文案与 vault/配置内容相符）。
- **默认访问范围 fail-closed**：扫码新建账号仅当平台返回创建者标识时写一条 `bindings[]`
  （peer=创建者，飞书为 `open_id`）；企微现版不解析创建者标识 → 一律不写绑定并回执提示
  「不会放行任何发送者」，不降级为全开放（`landing.cr`，实测两路）。运行期由路由双键解析兜底：
  入站 peer 不匹配 binding 即丢弃并记审计（§10.1 首行；群聊 `chatid` 不等于创建者 `open_id`，天然不匹配）。

### 10.6 恢复与无人值守安全（M10，#829–#835）

- **缺省行为不变**：未标注 `replay` 的动作、未分类错误与未启用恢复的 workflow 保持原行为；
  Q7 安全集合（`replay: safe` + 结构化 transient）是唯一默认变化面——恢复自动重放永不触碰
  未标注或 effectful 无稳定键的动作（派发前置复核 fail-closed 转 `needs_attention`）。
- **写路径复用既有互斥**：自动恢复、手工 `runs.replay` 与四个 `recoveries.*` 写命令共用同一
  原子 claim/租约与账本审计——同一恢复记录至多一个执行者，在途一律 409；用户终态（skipped/
  superseded）后不再自动派发。
- **鉴权闭集**：全部 `recoveries.*` 写命令（IPC/HTTP 双入口）强制 token 认证（CWE-306 口径，
  认证闭集有自动化证据）；匿名白名单不含任何恢复写命令（§9.1 收紧口径不变）。
- **脱敏三面同构**（通知、投影、LLM 输入）：通知只携带闭集原因词（载荷键 reason/recovery_id/
  message）；`recoveries.list/get` 投影键 ⊆ 脱敏白名单（run 参数正文含 password 不外泄）；
  重计划 prompt 只含错误码、checkpoint 摘要与工具元数据（id/replay），不含动作参数原文。
  三面均有断言证据钉住（fault matrix §14 钉子用例）。
- **模型无裁决权**：LLM 建议经确定性三值闸（§7.6 受控重计划），FORBIDDEN_KEYS（工具白名单/
  审批/hardline/执行身份/幂等键）解析层剥除；建议重试已判 `outcome_unknown` 副作用被拒——
  重复副作用的裁决权始终归确定性纯函数（§6）。
- **真机边界（诚实口径）**：本地假服务与脚本化 provider 只证明协议与恢复逻辑，不替代外部
  服务真机声明——未实测的外部 reconcile 路径显式列入 m10-gate 未验证项与 release notes。

### 10.7 MCP Client 凭据、进程与只读管理面（M12，#1016–#1018）

- **凭据边界**：`mcp.servers` 配置不存明文 token；`auth.token_ref` 只接受 `mcp/<server>/<alias>`
  稳定别名（非 digest），运行时经 vault 解析为带 issuer/resource 的 bound ref；stdio `env`
  仅接受白名单键、不继承宿主秘密；401 只刷新一次并重试一次，失败进入 `degraded`，不改无鉴权请求。
- **进程与网络边界**：stdio 子进程复用 `ProcessTree` / `ProcessRegistry`（Windows Job / POSIX 进程组）
  有界回收，不宣称 stdio 是安全沙箱；HTTP 每次连接由 `DestinationGuard` 校验 userinfo、HTTPS、
  全量解析 IP 与重定向，实际 dial 使用通过校验的地址。
- **只读管理面（M12-WP3 #1018）**：IPC/HTTP 四命令 `mcp.servers.list/get`、`mcp.bridge.tools.list`、
  `mcp.calls.get` 均为 `GET` 且要求 token；只读当前 generation `RuntimeSnapshot`/Manager，不直接打开
  SQLite、不读取 vault、不为读取主动建立远端连接；`config` 仅返回预算/策略/auth 模式摘要，
  不返回 env、URL、token_ref、client_id 或命令；发现错误与 schema 摘要均有界脱敏；
  既有 `mcp.tools.*` Facade 语义与认证路径不变；Web 只经 admin HTTP 读取，无写入口。

### 10.8 Webhook 入站安全（M12.2，#1026–#1029；WP4 文档回写完成）

- **凭据与隔离**：per-hook secret 只存 vault 命名空间 `hooks/<name>/secret`（<name> 为 `trigger.source`
  原文）；workflow 配置不出现 secret/token/hash；`sebas hooks secret set|delete|rotate` 只从 stdin 读值、
  不回显、不写 argv/日志；`rotate` 即时覆盖旧值，无宽限窗。（WP1 #1026）
- **HMAC 验签（WP2 #1027）**：`trigger.security.mode: hmac` 的 `/hooks/<name>` 不依赖全局管理 Bearer，
  改用 `X-Sebas-Timestamp`（ASCII 十进制 Unix 秒）+ `X-Sebas-Signature`（`sha256=<64 位小写 hex>`）
  对 `<timestamp 原文>.<原始请求体字节>` 做 HMAC-SHA256；时间窗双向且边界相等通过（容差来自当前
  policy 快照，缺省 300s、可配 1..3600）。头形态、时间窗、签名或 secret 不可用统一 401
  `{"error":"unauthorized"}`，不在 body 区分原因；`mode: hmac` 强制非空 `Idempotency-Key`（缺/空白 400，
  不进入 admission），带 key 重放沿用既有 202 duplicate 去重。请求顺序：头形态（401）→ 1 MiB 限读（413）
  → 验签/时间窗/当前 secret（401）→ Idempotency-Key（400）→ 既有 admission/去重/202/429。
  比较走 `Crypto::Subtle.constant_time_compare` 的等长补零路径，签名长度不符也先比较再判长度。
- **当前 secret 与热更新**：每次验签 `reload!` + `get` 读取 vault 盘上当前值（锁内串行，避免并发半更新）；
  `sebas hooks secret rotate` 成功后旧 secret 下一次请求即 401、新 secret 即生效，无需重启 gateway；
  缺失/读取失败 fail-closed 401，审计 reason `secret_unavailable`。`trigger.security` 随 workflow
  装载/写命令/热重载生效，每请求只取一次策略快照；非法 security 重载被拒且保留旧注册。
- **per-hook 限流（WP3 #1028，契约 §4.5）**：`security` 段存在（mode none/hmac）即按 hook 建独立
  token bucket（复用 `Channels::Common::RateLimiter` 口径：容量 `burst`、每秒回填 `rps`，缺省
  5.0/10，非阻塞判定）；鉴权（hmac 含 Idempotency-Key 检查）通过后、admission 前取令牌，失败请求
  不消耗令牌；超限回 429 `{"error":"rate limited","retryable":true}` 且不进入 admission；无 `security`
  的 hook 不建桶、不新增限流；`mode: none` 保留原 401→413 顺序后限流；桶按 hook 隔离、workflow
  重载重建（旧桶清零，计数器保留）。验签失败/越窗/缺 key/限流/超限体/容量满/secret 缺失等拒绝各记
  一条 `sebas.gateway` `audit:` `Log.warn`（只含 hook/reason/status，不落请求体、签名、时间戳原值、
  secret 或 Authorization）；reason 码闭集为 `invalid_timestamp` / `invalid_signature` /
  `timestamp_out_of_window` / `secret_unavailable` / `missing_idempotency_key` / `rate_limited` /
  `payload_too_large` / `capacity_exceeded`（hmac 及 mode none 的限流/超限体/容量拒绝）；不新增表、
  不写 run ledger；无 security legacy 拒绝保持无新增审计（兼容边界 §4.8）。
- **暴露告警与 `metrics.hooks`（WP3 #1028，契约 §4.6）**：HTTP bind 非回环（`127.0.0.0/8`、`::1`、
  `localhost` 之外）且存在 effective mode=none 的已装载 webhook 时，启动后与每次 workflow 重载后
  各记一条 `Log.warn`（含 bind、hook 数与名单，形如 `webhook exposure warning: non-loopback
  bind=<bind> hook_count=<n> hooks=<names> effective_mode=none`），不阻断；回环或全 hmac 不告警。新增只读命令
  `metrics.hooks`（IPC 与 `/api/v1/metrics.hooks` 同形，管理面 token 闸，registry/IPC caps/HTTP 路由
  同登记），按 hook 返回 mode、rate_limit 与八计数器（requests/accepted/duplicate/auth_rejected/
  missing_idempotency_key/rate_limited/payload_too_large/capacity_exceeded）；进程内、重启清零、
  查询无副作用、未知 hook 不建行、未装配 503 不伪报空态。
- **兼容边界与未验证**：无 `security` 与 `mode: none` 的既有 401/413/404/202/429 顺序、缺省随机
  event_id 与容量/去重语义不变，`metrics.scheduling` 不变；HMAC/限流不替代公网传输加密（公网暴露
  仍须 TLS 反代，见契约 §9）；WP4 文档/示例回写已完成（#1029；示例见
  [examples/workflows/webhook-hmac.yaml](../../../examples/workflows/webhook-hmac.yaml)），WP5 独立验收/故障注入
  （#1030）仍待；真实公网/TLS 与外部调用方签名联调、三平台外的真机未实测。

### 10.9 Email 入站原件留存与 message.raw（M12.3-WP1–WP3）

- **默认关闭与配置边界**：`inbound_raw.enabled` 缺省 false；关闭时不创建 `inbound_raw/`、不写原件/索引/提示，
  但 `max_message_bytes` 仍作为取信预检与解析上限（缺省 26_214_400 字节，实际校验 1..67_108_864；`retain_days`
  缺省 30，1..365）。未知键/错误类型/越界在装载期拒绝并定位 `inbound_raw.<field>`；热更新失败整体保留旧配置，
  启用/变更在 reload 成功后下一次入站生效，非法候选不改运行中 adapter。
- **落盘权限与路径护栏**：仅启用且 ≤`max_message_bytes` 的 email 原件落在 `<data_dir>/inbound_raw/`；
  目录 0700、文件 0600、同目录临时文件 + fsync + rename 原子写；文件名 `<sha256(event_id)>.eml`（不直接用
  `event_id` 作路径）；附件解出到 `<hash>/attachments/<序号>-<净化名>`（同 0700/0600；basename、去控制符与
  Windows 非法字符、折叠 `..`、80 字节截断、缺省 `attachment-<n>.bin`）；所有表内相对路径受 `inbound_raw/`
  根约束，拒绝绝对路径/盘符/`..`/反斜杠绕过/控制字符，不接受外部路径；SQLite 只存索引元数据，不存 BLOB。
- **保留期与清理**：到期判定 `received_at + retain_days days <= now`；Gateway 启动同步一轮后按默认 1h
  （`inbound_raw_sweep_interval` 属性，非 YAML 配置）周期 sweep，shutdown 唤醒停止；删除到期 `.eml`、附件目录与
  `inbound_raw` 行（文件缺失只 warn 并清行；单文件失败隔离并计数，文件/目录清理失败不先删行）；回收无索引孤儿
  `.eml`/附件目录（mtime >24h）与残留 `.part`/`.tmp`；清理后写仅含 `event_id`/`swept_at` 的
  `inbound_raw_tombstones`（v25），使 `message.raw` 对已清理项回 `raw_unavailable`（未知/跨会话仍 `not_found`）。
  到期但未 sweep 的行由 `message.raw` 自行按 `raw_unavailable` 拒绝，并校验文件 bytes 与 sha256。
- **不可信原文与读取边界**：`message.raw` 全部成功输出包 `[UNTRUSTED_MAIL_RAW ...]...[/UNTRUSTED_MAIL_RAW]`，
  头部/正文中的边界前缀改写为 `[UNTRUSTED_MAIL_RAW_LITERAL`；字段去 CR/LF 与 `[]` 并截断 200 字符；原件不可信，
  不自动进 Prompt/转录，不内联 base64，附件一次只解一个且只返回路径/文件名/MIME/字节数/sha256；仅按
  `ToolContext.session_key` 读取，跨会话不可读/不可枚举（`not_found`），关闭/到期/清理/缺失/校验失败为
  `raw_unavailable`，参数传不同 `session_key` 为 `scope_denied`，无 part/附件为 `part_unavailable`，参数非法为
  `invalid_args`，附件写失败为 `io_error`。前台档与 Fork 只读默认不可见；仅实际附件解出按 `FileWrite` 记一笔台账。
- **无秘密回显与日志**：留存/清理/`message.raw` 失败日志只含 `event_id`、异常类或计数，不记录正文、附件、凭据或
  原始 MIME；`inbound_drops` 只存元数据，`inbound.drops.list` 不返回正文/原件/凭据；`message.raw` 不回显
  base64/附件内容；CLI/管理面既有零秘密回显口径不变。入站 scrub（非法 UTF-8→U+FFFD，合法字节不变）覆盖
  bus/schedule/前台 admission/process/transcript/命令解析。
- **可见性与未验证**：工具面可见性口径见 [§9](09-admin-protocol.md) §9.2，入站规范化见 [§5.4.1](05-multi-account.md)，
  契约见 [email-inbound-normalization.md](../proposals/email-inbound-normalization.md) §5/§5.7。删除只保证索引与
  文件移除，不承诺介质级擦除；30 天是建议策略而非具体合规承诺。真实 OS 文件权限（Windows/macOS 与 POSIX 差异）、
  真实 IMAP/真实邮件语料、25 MiB 级性能阻塞、长期 sweep 与平台密钥环故障未实测。

### 10.10 Agent 名册与 system prompt 注入边界（M12.4，#1048–#1051）

- **字段闭集与低敏**：模型工具 `agents.list` 与 prompt 名册共用 `Agents::AgentRoster.entries`，仅输出
  `id` / `display_name` / `category` / `tags` 四字段（缺省 `display_name`/`category` 为 null、tags 为
  []），按 id 升序；不含 persona、凭据、会话、模型密钥、`model`、`avatar`、`skills` 或磁盘内容。字段
  来自配置投影，不读 `AgentRegistry`、不读会话，工具结果与 prompt 名册同源。
- **净化与防伪造**：字段值只作数据；非法 UTF-8 经 `scrub` 替换为 U+FFFD；CR/LF/控制字符与
  U+2028/U+2029 替换为空格并 trim；`display_name` 为空回退 id；`category`/tags 为空省略；字段值无法
  伪造额外名册行或 Markdown 标题。
- **有界预算**：prompt 名册最多 32 条、整段 ≤ 4096 UTF-8 字节、`display_name`/`category`/单 tag 超
  64 Unicode 标量截断（63+`…`）、每行 tags 最多 8 个（超出 ` (+N)`）；超量或超预算丢尾行并另起末行
  `(+N more; call agents.list)`；空名册不注入；无配置开关/DSL，输出不随会话/时间变化（同快照同生效面
  字节稳定）。
- **裁剪与前台边界**：`agents.list` 属默认基础面 `source=base`，受 `agent.tools.allow` 裁剪；生效面
  不含 `agents.list`（allow 排除或前台收窄）时工具不可见、prompt 名册段也不注入；前台
  `READ_ONLY_TOOLS` 仍只 `session.read`，Fork 默认只读档不变；可见性取 turn 起始配置快照与
  `face.effective`，热更新下一 turn 生效，in-flight 不变。
- **目标校验 fail-closed**：目标存在性只认 `Config.agents`：`Messenger` 注入 `target_exists` 回调，
  Gateway 读当前 `@config.agents.has_key?(id)`；`admit_collaboration` 的 `@config.agents[to]?` 复核为最终
  权威；未知/已删目标回 `unknown_agent`（Permanent），不写 intent、不入队、不建目录/SOUL；校验路径不调
  `sync_config_agents`；热增/热删后下一次发送立即生效。管理面 `agents.list` 需 token 且回执形状不变；
  模型工具仅四字段子集，二者不共用执行通道。
- **未验证**：大规模 agent 数（>32 / 大字段）的真实 token 成本、prompt cache 命中与真实 provider 多轮
  工具行为未实测；未新增独立权限/加密机制，边界依赖 `agent.tools.allow`、前台收窄与配置权限。

### 10.11 系统通知与公告广播安全边界（M12.6，#1065–#1068）

- **触发面与权限**：v1 仅系统自动源（账号健康状态迁移）与管理员 token 命令 `notices.broadcast` /
  `notices.list`；不提供 agent-facing 广播工具，不改 `tools.allow` 与 `message_agent` 工具面；
  `notices.enabled=false` 只停自动源，管理员命令始终可用。
- **管理面鉴权**：两命令均需管理面 token（IPC/HTTP 共用 `Commands#call`；handler 默认匿名=false；
  `ANONYMOUS_READ` 不变，唯一匿名读仍是 `sessions.list`）；无/错 token 回 401（IPC 认证错误），
  未注入 `NoticesService` 回 501 `not wired`；未知/非法参数 400，同 id 不同内容 409
  `broadcast_id_conflict`，未知广播 404 `not_found`。
- **限流与上限**：`notices` 配置严格校验（默认 `enabled=true`、健康窗口 30s、同来源冷却 60s、
  目标上限 100、正文上限 4096 字节）；健康事件只收 CONNECT_OK / CONNECT_FAILED 状态，中间态忽略，
  同 key 窗口合并并按冷却顺延；超 `max_targets` / `max_body_bytes` 时管理命令 400、自动源记 WARN，
  均不落广播行、不扇出、不静默截断；部分失败如实入账、无自动重试；v1 无保留期清理，表增长风险见契约 §9。
- **内容与日志**：健康自动源正文为固定结构化 JSON（channel、account_id、old/new health、transitions、
  time 及 old_health/new_health 别名），只含状态与标识，不含 token/凭据/完整配置/消息正文；
  管理员广播正文由 operator 提供并按上限落库，仅详情接口向已鉴权管理员返回；命令日志只记
  broadcast_id / kind / 状态计数，不记正文或标题；自动源日志只记 broadcast_id / code / 计数，
  不记正文、旧/新 health 或凭据；错误日志不记正文/标题/凭据，仅到异常类或脱敏错误。
- **隔离与单向**：每 agent 独立 `agent:<to>:internal:notice:system`（channel_type=notice、kind=notice），
  不混入主会话或 collaboration；`admit_notice` 从 `agent_id` 重算会话键、不信任载荷 `session_key`；
  目标存在性只认当前 `Config.agents`，归档/未知目标 skipped；经统一 `scheduling.admit` 入批、
  不走 binding 路由；无 `from_agent`、`expect_reply=false`、`collab_hops=0`，无回投/回声链，
  不绕过或改变 `max_hops` 语义。
- **净化与边界**：投递字段经 UTF-8 scrub 与 CR/LF/控制字符清理，固定首行与尾标记
  `[notice: <delivery_id>] [broadcast: <broadcast_id>]` 追加；账号健康转换的 `account.*` admin tap 与
  account-trigger workflow 行为不变，notice observe/flush 异常只 WARN 隔离；`previous_kind` 尾置可选
  兼容旧构造与旧 JSON。

### 10.12 Agent 自身生效配置只读视图工具边界（M12.9-WP2 #1165）

- **只读与身份**：`config.view_self` 为 `ReadOnly`/`Safe`/`Low` 工具；输入闭集仅可选 `section`
  （`model`/`limits`/`tools`/`skills`），无 `agent_id`/路径/raw 入参；目标 agent 由当前 turn 已认证身份派生，
  `ToolContext#session_key` agent 段不一致即 `scope_denied`，未绑定 turn 上下文 `context_unavailable`；
  默认摘要返回 `SelfConfigView` 投影，指定分区只返回该分区。
- **脱敏与输出边界**：复用 WP1 `SelfConfigView` 脱敏字段闭集（不返回 raw YAML/整份配置、环境值、
  API key/token/密码/私钥/vault 明文、`base_url`/连接串、其他 agent 或运维面字段；密钥只报
  `configured|missing`）；不新增 system prompt 注入或管理面命令。
- **工具面与前台**：默认随工具面开启、受 `tools.allow` 裁剪（排除原因 `tools.allow`，来源 `config`）；
  前台 `READ_ONLY_TOOLS` 保留 `session.read` 与 `config.view_self`，不授予写能力；管理面契约来源仍归 `builtin`。
- **审计**：读调用写 `tools.config_view_self` 审计日志，仅记 `agent/session/turn/tool/section/status`，
  不含视图内容、秘密值或异常文案。

### 10.13 配置自省验收与脱敏负例矩阵（M12.9-WP3 #1166）

- **负例矩阵**：`spec/agents/m12_9_self_config_view_acceptance_spec.cr` 与
  `spec/tools/m12_9_config_view_self_acceptance_spec.cr` 断言原始 YAML/整份配置、API key/环境值/vault 明文/
  私钥/HTTP token/渠道密码、`base_url`/连接串、其他 agent 与运维字段不出现在投影、工具输出或审计日志；
  密钥仅报 `configured|missing`。
- **快照与审计**：`spec/platform/cli/m12_9_config_view_self_snapshot_acceptance_spec.cr` 在隔离 Gateway 用
  阻塞 Provider 验证热更新前 turn 保持旧快照、下一 turn 取新配置、并发 turn 不混用；审计仅记
  `agent/session/turn/tool/section/status`，不含视图内容、秘密或异常文案。
- **No-Go/未实测**：五条红线负例均未复现；真实模型遵循度、常驻生产 gateway/真实渠道、macOS 腿与独立 Verifier
  未验证；证据与未实测项归 `docs/design/review/m12-gate.md` M12.9 段。

### 10.14 自更新清单签名与信任公钥（M13-WP1 #1141）

契约：[self-update.md](../proposals/self-update.md) §5.4–§5.5、§10。WP1 交付消费侧原语（验签、闭集解析、更新判定），获取/暂存归 WP2、发布侧归 WP5。

- **验签先于解析与使用**（E2）：`Manifest.verify_and_parse` 对清单**原始字节**验签后才进入闭集结构解析；无签名/错签/未知 key_id/篡改清单/未知字段/缺字段一律拒绝，拒绝码 `unsigned` / `bad_signature` / `unknown_key_id` / `tampered` / `unknown_field` / `missing_field` / `unknown_protocol`。key_id/alg 的提取用**不可信预解析**，仅供选钥，不构成信任。
- **算法与可行性**：首选 Ed25519/OpenSSL EVP 已验证可行并落 spec（`Ed25519` 原语，one-shot DigestSign/DigestVerify，md=NULL 为协议规定用法；API 自 OpenSSL 1.1.1 稳定，本机 openssl@4 与 CI OpenSSL 3.x 实测）；未退化为无签名或自实现密码学。`alg` 随清单声明，非 `ed25519` 拒绝。
- **信任公钥环**：内嵌于客户端构建（`src/platform/update/` 常量表，key_id 精确命中才验签）；生产公钥由 WP5 注入，空环 = 一切验签拒绝（fail-closed）。私钥只在 CI secret，仓库与 spec 均无私钥（spec 用运行时生成的夹具密钥）。轮换流程（先加新钥发布→切签名密钥→旧钥保留）见契约 §10。
- **降级与闸**（E3）：渠道闭集（首期仅 `stable`）；平台矩阵仅 `linux_x86_64` / `windows_x86_64`，macOS 与未知架构 `unsupported_platform` 零下载；目标低于当前为隐式降级拒绝（`downgrade_not_allowed`），同版本 no-op；prerelease 与 major 升级默认拒绝（`auto_apply` opt-in 后仍受 `allow_prerelease` / `allow_major` 显式开关约束）。
- **日志脱敏**：更新域错误码与文案不含环境变量值、token 或凭据；`updates/` 状态文件只存版本、摘要与错误摘要（self-update.md §5.2 闭集），无秘密字段。

#### 10.14.1 更新获取与暂存边界（M13-WP2 #1142）

契约 §6；实现 `src/platform/update/{fetcher,release_source,archive,stager}.cr`。

- **发布源与传输**（E4）：仅 HTTPS；重定向 ≤ 5 次且逐跳重校验，降级到 HTTP 一律 `redirect_downgrade`；清单 ≤ 64 KiB、资产 ≤ 256 MiB，超限是硬失败（`response_too_large`）不是截断；`Content-Length` 与实际读到的不符即 `truncated_download`，截断下载不落半成品。连接 10s / 读 30s / 总时长 10 分钟三层有界——总时长由逐次 read/write 前的单调时钟核对兜底（覆盖慢滴响应头、重定向各跳与非套接字 IO），套接字单次读超时不超过剩余总时长；未识别的传输/解析异常一律包成带拒绝码的 `UpdateError`，不裸抛。默认源为 GitHub Release `releases/latest`（API 自身排除 prerelease 与 draft）；测试经注入 opener 连环回桩。不做 SSRF 判定——发布源是固定 GitHub 或显式注入 URL，不是用户输入面。
- **顺序固定不可重排**：验签清单原始字节（先于解析，复用 WP1 `Manifest.verify_and_parse`）→ 判定 → 下载 → 核 `size` 与 `sha256` → 流式解包 → 包根检查 → `version` 冒烟 → 幂等落 `versions/<semver>` → 原子写 `pending.json`（`phase=staged`）。任一失败清理本次 staging、不触碰 `current.json`、不写 pending；锁在 ensure 释放。
- **流式解包**（E4）：条目 ≤ 512、展开字节 ≤ 384 MiB 且边解压边累计超限即中止（gzip bomb 形态实测）；拒绝绝对路径、冒号（盘符 / Windows 备用数据流）、反斜杠、`..`/`.`/空段、控制字符、Windows 归一化面（尾随点/空格会被 Win32 剥掉而绕过重名检测、保留设备名）、大小写重名；包根＝全部条目共享的首段目录，不要求显式目录项，单根之外散落顶层文件或多根一律不当单根（在包根检查处拒绝）；只创建普通文件与目录，永不创建链接。**tar** 按 typeflag 显式拒绝 symlink / hardlink / 设备 / 扩展头。**zip 的边界如实交代**：Crystal `Compress::Zip::Reader` 的流式 local header 不暴露 unix 属性位，symlink 条目无法在解包期判定——此类条目被落成「内容为目标路径文本」的普通文件，不产生链接、无逃逸面，但也不是「拒绝」；Windows 资产（zip）由发布流水线（WP5）保证不含链接条目，Release 侧核验归 WP5 验收。
- **冒烟**（E5）：在 staging 以最小 env（不带 `SEBAS_*`/`HOME`，`version` 不读配置）运行目标二进制，15s 超时后 terminate→kill；输出须匹配 `sebas <target_version> (`，不符 `smoke_mismatch`、失败/超时 `smoke_failed`，均清理 staging 且不写 pending。
- **幂等与冲突**：`versions/<semver>` 已存在且 sidecar（`.sebas-update-asset.json`）摘要相同则复用，不同 `version_conflict` 绝不覆盖；`pending.json` 处于非终态（非 failed / rolled_back / blocked_schema_incompatible）时拒绝新 apply（`update_in_progress`）。
- **日志脱敏**：错误里只保留 `scheme://host`，不带路径与查询；状态文件只存版本、摘要与错误摘要。

#### 10.14.2 监督器与受控重启边界（M13-WP3 #1143）

契约 §7–§8；实现 `src/platform/update/{supervisor_contract,supervisor_state,supervisor_runtime}.cr`、`src/platform/cli/gateway_update_gate.cr`、`src/admin/ipc/server.cr`（认证专有帧 `update.drain_for_update`，不进 Service registry/HTTP 清单）。

- **受控启动参数**（E7）：`sebas supervisor` 仅接受白名单参数与绝对 cwd 写 `launch.json`，不记录环境变量值、token 或凭据；未知/缺值/冲突参数退出 2 且不启动子进程；子进程仅追加 `SEBAS_SUPERVISED=1`。
- **退出码 75 与排空**（E8/E9）：仅受监督（`SEBAS_SUPERVISED=1`）且存在合法 staged pending 的 gateway 受理认证 IPC 排空命令；其他一律拒（`not_supervised` / `no_staged_update`，未认证连接在 IPC 层拒）；排空置 `draining`、关闭准入闸（HTTP hook 503、TUI `gateway_not_ready`、`process_message` 直接返回）、停触发扫描与调度派发，有界等待在途 turn/run（`update.drain_timeout_seconds`）后走既有 shutdown 并退出 75；普通 INT/TERM 仍退出 0。
- **监督器状态机**（E6/E11–E14）：阶段转换全部在 `updates/lock` 下原子读-改-写；仅退出 75 且 pending 为 staged/draining 才切版本；重启恢复 `restarting`/`verifying` 未超限重试（`attempts` 跨重启生效）；未触碰数据耗尽置 `failed` 回旧版；已进入 `verifying` 仅当 `db_rollback_ok_to` 含旧 `db_target_schema` 才 `rolled_back` 自动回退，否则 `blocked_schema_incompatible` 停机告警直到人工处理；`current.version == target_version` 的提交后崩溃窗口幂等补完清理。
- **ready 闸**（E10）：目标版本 gateway 启动先关准入闸并置 `verifying`（DB 打开与迁移在构造期完成），监听 IPC/HTTP 后校验 `PRAGMA user_version` 与 `db_target_schema` 一致、IPC `system.health` 报告版本等于目标版本、HTTP 监听可达；全过才原子写 `current.json` 并清 `pending.json`、开准入闸；任一失败非零退出、不写 current、不接收入站。

#### 10.14.3 管理入口与自动更新策略边界（M13-WP4 #1144）

契约 §9；实现 `src/platform/update/{status_projection,checker,auto_policy,auto_updater,applier}.cr`、`src/platform/cli/update_command.cr`、`src/admin/service/update_view.cr`、`src/admin/ipc/server.cr` / `src/admin/http/server.cr`（`update.status` 只读适配）。

- **只读投影**（E15）：`sebas update status` 与 `update.status` 只读 `updates/` 状态（current/pending/last_check），不联网不写盘；损坏状态 `state_corrupt` fail-closed；投影与日志不含环境变量值、token 或凭据（仅版本/阶段/时间/摘要）。
- **检查与应用**：`update check` 验签先于解析（复用 WP1 `Manifest.verify_and_parse`），不下载资产不写 current/pending；`update apply` 复用 WP2 Stager 暂存，排空仅经受监督 gateway 的认证 IPC `update.drain_for_update`，不可达报告 `staged`；`blocked_schema_incompatible` 退出 3 需人工处理。
- **自动策略**：`auto_apply` 默认关；仅显式开启且 stable 渠道、非 major/prerelease（除非显式开关）、空闲（无在途 turn/run 与 collecting 批）、维护窗口（若配置）全部满足才触发；拒绝原因可读入日志；自动应用复用同一暂存与排空路径。
- **管理面权限**：`update.status` 在 IPC 走认证专有帧、在 HTTP 走 `authorized?` 闸后的 `GET /api/v1/update.status`（未认证 401/unauthorized），双传输同一服务同一载荷；不进 Service 命令 manifest、不注册为 Agent 工具、不注册聊天斜杠命令、无 Web 写入口；排空控制仅认证 IPC（不挂 HTTP）。

#### 10.14.4 Release 签名清单、信任公钥与轮换（M13-WP5 #1145）

契约 §10；实现 `.github/workflows/release.yml`（publish job 清单生成与签名）、`scripts/release_manifest.rb`、`spec/platform/update/release_manifest_spec.cr`。

- **清单生成**：tag 与 `src/version.cr` 交叉核对（不一致 fail-closed）；`channel` 由 tag 是否 prerelease 决定（首期客户端拒绝非 stable）；`db.target_schema` 从构建产物读取（解出 Linux 发布包运行 `crashwrite` 建库读 `PRAGMA user_version`，单一事实源）；`db.rollback_ok_to` 为显式发布输入、默认空；资产 `url/size/sha256` 由流水线实测；字段闭集与 WP1 `Manifest` 对齐。
- **签名与私钥边界**：签名私钥仅经 CI secret `UPDATE_SIGNING_KEY`（PEM Ed25519）注入，临时文件 `umask 077` 且用后即删；仓库不含任何私钥；`release.yml` 用 `openssl pkeyutl -sign -rawin` 产出 detached `.sig`（base64 单行）并先 `-verify` 自验再上传；spec 只用夹具密钥。
- **内嵌公钥与轮换**：客户端信任环为 `src/platform/update/manifest.cr` 的 `UpdateKeyring::PRODUCTION`（`key_id → base64 公钥`）。轮换流程：①先在内嵌环加入新公钥（新 `key_id`）并随版本发布，使客户端同时信任新旧钥；②**切换门禁**：必须等含新公钥的版本成为最低受支持版本（或确认所有受支持/已部署版本都已具备新公钥）之后，才允许把 CI 签名密钥切到新 `key_id`——否则旧客户端会以 `unknown_key_id` 拒绝新清单；门禁未满足前继续用旧 `key_id` 签名；③切换发布签名密钥与 CI secret；④旧公钥保留到无受支持版本使用后再移除。清单 `key_id` 必须命中内嵌环，否则客户端 `unknown_key_id` 拒绝；`release.yml` 生成清单时以 `--trust-ring-file` 预检 `key_id` 已内嵌（未内嵌即 fail-closed，不产出无人可信的签名清单）。
- **篡改检测**：验签先于解析（WP1 两阶段）；发布前 `-verify` 自验 + 消费侧夹具密钥回归（`release_manifest_spec.cr`）保证清单字节与 `.sig` 一致；篡改清单/换钥即拒。
