# webhook 公网暴露安全加固：per-hook 凭据、HMAC 验签与限流（Proposal）

> 状态：**accepted**（2026-12-21 定稿）；实现进度：WP1–WP3 已合入（#1026–#1028），WP4 文档/示例回写见 #1029，WP5 独立验收待做（#1030）。
> Tracking：[Proposal #1003](https://github.com/ShiningRay/sebas/issues/1003)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1003#issuecomment-7897731537)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1003#issuecomment-7888990565)。
> 关联：[spec/07](../spec/07-orchestration.md) §7.6、
> [spec/09](../spec/09-admin-protocol.md) §9、
> [spec/10](../spec/10-security.md) §10、
> [M12.2 WBS](../plan/wbs/m12-webhook-ingress-security.md)。
> 本文职责：规定 `/hooks/<name>` 的 per-hook 凭据、`trigger.security` 配置形状、HMAC 验签与防重放、
> per-hook 限流、启动告警、审计/metrics 与管理面，以及缺省 none 的兼容边界。
> 修订记录：2026-12-21 初稿并定稿入排 M12.2（研判 Q1–Q7 取 Maintainer 勾选项）；2026-12-25 WP4 文档/示例回写与 §5 清单销账（#1029，偏差记录见 §5.1，不改裁决）。

## 1. 背景

`POST /hooks/<name>` 是外部系统触发 workflow 的入口（M4.5-WP5）。当前它只认全局管理 token：
token 泄露即整个管理面沦陷，token 也无法按 hook 单独撤销或轮换；没有 payload 签名完整性校验，
没有按 hook 的限流，不带 `Idempotency-Key` 的重放会各自产生新 event_id 并重复执行。
现状对本地/内网够用，直接经 TLS 反代暴露公网不够。

2026-12-21 Maintainer 指令「通过 #1003 排 M12」；研判评论 Q1–Q7 已由 Maintainer 勾选，
全部取选项 A。本契约把四项缺口落成 per-hook 的凭据、HMAC 验签、防重放、限流与可观测能力。

## 2. 现状与缺口（2026-12-21 `origin/main` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| `/hooks/<name>` 强制全局管理 token：`@token` 为空或 `Authorization != Bearer <token>` 即 401 | `src/admin/http/server.cr`（`route` 的 `/hooks/` 分支） | 没有 per-hook 鉴权；hmac 模式还需要先绕开这道闸 |
| 未知 hook 404、1 MiB 限读 413、缺 Idempotency-Key 生成 `recv-<hex>`、容量满 429 | `src/platform/cli/gateway_hooks.cr`（`handle_hook_submission`）、`src/admin/http/server.cr`（`read_limited_body`） | 无签名、无时间戳窗、无 per-hook 限流 |
| `DSL::Trigger` 只有 `type/schedule/source`，`parse_trigger` 只读三键 | `src/orchestration/dsl/dsl.cr` | 没有 `security` 段可挂；`Validator.validate` 无 security 校验 |
| 装载链路：`WorkflowDirectory.scan` → `Validator.validate(wf, agent_ids)`；写命令 `WorkflowWriter#parse_source`；热重载 `WorkflowReloader#reload` | `src/orchestration/workflow_directory.cr`、`src/admin/service/workflow_writer.cr`、`src/orchestration/reload/workflow_reloader.cr` | 新字段必须同时在这几条装载路径上生效 |
| vault 为 `Vault#set(channel_type, account_id, name, secret)`，`EncryptedFileVault` 内存快照可 `reload!` | `src/platform/keys/vault.cr` | 尚无 hooks 命名空间与轮换口径 |
| `sebas mcp token set|delete|status <channel>/<account>/<name>` 从 stdin 读、不回显；没有 rotate | `src/platform/cli/mcp_token_command.cr` | hooks 要新增 `sebas hooks secret set|delete|rotate <name>` |
| 渠道限流用 token bucket（容量 burst、速率 rate），快照只读 | `src/channels/common/rate_limiter.cr` | hooks 没有 per-hook 限流；需要非阻塞判定与按 hook 建桶 |
| 只读指标先例：`metrics.scheduling` 经管理面命令暴露，IPC/HTTP 同源；命令表在 `src/admin/service/commands.cr` | `src/admin/http/scheduling_http.cr`、`src/admin/service/commands.cr`、`src/admin/ipc/protocol.cr` | 没有 `metrics.hooks` |
| 审计先例是 `Log.warn` 的 `audit:` 行与 run ledger；ledger 必带 `run_id`（`ledger(run_id, kind, payload)`） | `src/platform/cli/gateway_steer.cr`、`src/orchestration/ledger.cr`、`src/admin/service/recovery_writer.cr` | 验签失败没有 run 载体，无法写 run ledger；`metrics.hooks` 只有计数器 |
| `HttpConfig.bind` 缺省 `127.0.0.1`；`gateway.http` 可缺省 | `src/platform/config/schema.cr`、`src/platform/cli/gateway.cr` | 没有「非回环 + mode=none」告警 |

## 3. 目标与非目标

目标：

- 每个 webhook hook 有独立的 HMAC 凭据，secret 只存 vault，可在本机 CLI 设置、删除、轮换，永不回显。
- `trigger.security` 声明 `none | hmac`；hmac 模式 fail-closed 验签、时间戳窗、常量时间比较；缺凭据不启动则不缺，
  但每条请求 fail-closed 拒绝。
- hmac 模式下不需要全局管理 token Bearer；签名验过即可通过；`mode: none` 的全局 token 闸不变。
- 带 `Idempotency-Key` 才能进 hmac 模式；时间戳窗与既有去重共同遮住重放。
- per-hook token bucket 限流（默认有界、可配置），超限 429；验签失败/限流有 logger 与计数器。
- 无 `security` 配置的 hook **行为零变化**；所有新能力 opt-in 或只在 security 段存在时生效。
- 非回环 bind 且存在 effective mode=none 的 hook 时启动/重载告警，不阻断。

非目标：

- per-source-IP 限流与 `X-Forwarded-For` 信任链（Q4=A 仅 per-hook）；per-hook bearer token（Q6=A 另案）；OAuth；
  mTLS / IP allowlist 等反代层控制；签名之外的出站请求签名。
- 双 secret 宽限窗（Q2=A 即时失效 + rotate）；对 `mode: none` hook 的鉴权方式变更。
- 新的持久化表、run ledger 事件、Prometheus 导出或 Web 面板新增；`metrics.hooks` 只做管理面只读命令。
- 修改既有 event_id 派生、既有去重、`message.send`、审批或 `gateway.http.auth` 语义。

## 4. 设计

### 4.1 配置形状与装载校验

`security` 是 webhook trigger 下可选子段，与 `type`、`source` 同层：

```yaml
trigger:
  type: webhook
  source: github
  security:                      # 全段可省；省略 = 现行行为（Bearer 必填、不验签、不限流）
    mode: hmac                   # none | hmac；缺省 none
    timestamp_tolerance_seconds: 300   # 仅 hmac；1..3600，缺省 300
    rate_limit:                  # 可省；声明即启用，缺省 5 rps / 10 burst
      rps: 5                     # > 0，每秒回填令牌数
      burst: 10                  # >= 1，桶容量
```

- `security` 是 trigger 层字段；不是 workflow 顶层字段，也不是 gateway 配置。`type != webhook` 的 trigger 声明
  `security` → 装载期拒绝。
- 闭集键：`security` 只允许 `mode` / `timestamp_tolerance_seconds` / `rate_limit`；`rate_limit` 只允许 `rps` / `burst`。
  未知键、错误类型、非整数（`timestamp_tolerance_seconds` / `burst`）、非正数（`rps` ≤ 0；`burst` < 1）、
  `timestamp_tolerance_seconds` 不在 1..3600 → 装载失败；错误定位 `workflow.<id>.trigger.security.<field>`。
- `mode` 缺省 `none`。`timestamp_tolerance_seconds` 只在 `mode: hmac` 时合法；`mode: none` 声明它 → 装载失败。
- **生效面**：`security` 全段缺省 → 完全沿用现状的鉴权/验签/限流行为（全局 Bearer、不验签、不限流）；
  但 effective mode 仍是 none，计入 §4.6 的暴露告警。`security` 存在（即使 `mode: none`）→ per-hook 限流启用
  （缺省 5 rps / 10 burst）；`mode: none` 仍走全局 Bearer。
- 解析在 `DSL::Parser.parse_trigger`；`Validator.validate` 接收纯函数校验；`WorkflowDirectory.scan`、写命令
  `WorkflowWriter`、`WorkflowReloader` 同路径生效。旧的三参 `Trigger.new` 构造保持兼容（`security` 默认 nil）。
- `enabled: false` 的 workflow 装载语义不变（不注册触发器，也不计入告警与 metrics 的已装载 hook）。

### 4.2 凭据：vault 与 CLI

- per-hook secret 只存 vault：`Vault#set("hooks", <name>, "secret", <secret>)`，命名空间 `hooks/<name>/secret`；
  workflow 配置不出现 secret、token 或 hash，只声明 `security`。`<name>` 取 `trigger.source` 原文（允许 `/`；
  vault 是扁平字符串键，不做路径解析）。
- CLI：`sebas hooks secret set|delete|rotate <name>`（`sebas hooks` 新命令组；与 `sebas mcp token` 同款 stdin 口径）：
  - `set`：从 stdin 读一行（去掉行尾换行；空或纯空白拒绝），**新建**条目；条目已存在 → 非零退出并提示改用 rotate；
  - `delete`：幂等删除；条目不存在也算成功；
  - `rotate`：要求条目已存在，从 stdin 读新值覆盖；**返回成功后旧 secret 即失效**（无宽限窗、无并行旧钥匙）；
  - 任何子命令都不把 secret 放 argv、不打印、不写日志；成功回执只含 hook 名与动作；
  - 只读/写本机 `data_dir/secrets.vault`，不要求 gateway 运行，不触发 workflow 重载；
  - 不校验 `<name>` 是否已有 webhook workflow（允许先配 secret 后写 workflow）。
- vault 缺少该 hook 的 secret **不阻止** workflow 装载；`mode: hmac` 的每条请求都 fail-closed（§4.4），写一条
  `secret_unavailable` 审计。
- 每次验签必须读取 vault 当前值（`reload!` 后 `get`；两会话并发用同一把锁串行化），不能用启动时内存快照；
  这样 CLI rotate 后下一次请求即生效、无需重启 gateway（§4.7）。

### 4.3 请求分类与鉴权顺序

`/hooks/<name>` 只处理 POST；`/api/v1/*`、`/mcp`、`/cb/*` 路由不动。按当前已注册 workflow 的 `trigger.source`
取得该 hook 的 effective 策略（`security` 缺省 = none、未声明 security 的 legacy 标记）。

**顺序**（对一个已识别 hook）：

1. `mode: hmac`：先看 `X-Sebas-Signature` 与 `X-Sebas-Timestamp` 两个头是否存在且形态合法（缺/格式错 → 401）；
   否则 `mode: none` 看 `Authorization: Bearer <全局管理 token>`（不配或不等 → 401）。
2. 读请求体，沿用 1 MiB 限读（超限 → 413，不进入 admission）。
3. `mode: hmac`：校验时间戳窗与 HMAC 签名（失败 → 401）；`mode: none`：到此鉴权通过。
4. `mode: hmac`：要求 `Idempotency-Key` 非空（缺失或仅空白 → 400 `{"error":"idempotency key required"}`）。
5. `security` 存在 → per-hook 限流（§4.5；无令牌 → 429）。
6. 交既有 `handle_hook_submission`：容量/原子 admission/去重/`202` 与既有 `429 capacity exceeded` 全部不变。

状态与响应闭集：

| 情形 | 响应 | 进入 admission |
|---|---|---|
| 缺/错 Bearer（`mode: none` 或未知 hook） | 401 `{"error":"unauthorized"}` | 否 |
| hmac 缺头或格式非法 / 签名不符 / 时间戳越窗 / 验签用 secret 不可用 | 401 `{"error":"unauthorized"}` | 否 |
| hmac 缺 `Idempotency-Key` | 400 `{"error":"idempotency key required"}` | 否 |
| 请求体 > 1 MiB | 413 `{"error":"payload too large"}` | 否 |
| 限流桶无令牌 | 429 `{"error":"rate limited","retryable":true}` | 否 |
| 既有容量满 | 429 `{"error":"capacity exceeded","retryable":true}` | 否 |
| 既有成功 | 202 accepted / duplicate | 是 |

- **未知 hook 保持现状**：先过全局 Bearer（缺失 → 401），通过后仍由既有 `handle_hook_submission` 回 404；
  hmac 不改变未知 hook 的这条路径。
- **`mode: hmac` 不要求 Bearer**：`Authorization` 头被忽略（可缺、可旧值）；即使 gateway 未配置全局管理 token，
  hmac hook 仍可用（Q7=A）。`mode: none` 与无 `security` 的 hook 仍强制 Bearer（全局 token 为空则 401）。
- 两个模式共用同一 1 MiB 限读与既有 admission；鉴权失败的响应正文不暴露失败原因（原因只进审计）。
- 至少两种 mode 的 `Idempotency-Key` 处理不同：hmac 强制非空；none/legacy 维持「缺省服务端随机 ID，不承诺跨重试去重」。

### 4.4 HMAC 签名、时间窗与防重放（Q3=A、Q5=A）

- 头：`X-Sebas-Signature: sha256=<64 位小写 hex>`，`X-Sebas-Timestamp: <Unix 秒的 ASCII 十进制整数>`。
- 签名串：`<X-Sebas-Timestamp 文本> + "." + <原始请求体字节>`；HMAC-SHA256，密钥为该 hook 的 vault secret。
  请求体必须用收到时的原始字节，不得先解析 JSON 再重新序列化；头里的时间戳文本原样入签名串。
- 时间戳：必须是十进制整数（不含前导 `+` 与空白；解析失败 → 401），与服务端当前 Unix 秒之差的绝对值
  `<= timestamp_tolerance_seconds`（缺省 300，可配 1..3600）；过去/未来两个方向同窗；边界相等算通过。
- 比较：对 `sha256=<hex>` 的期望串用 `Crypto::Subtle.constant_time_compare`；长度不等也不提前短路；
  401 统一 body。签名/时间戳按收文校验，不依赖 `X-Forwarded-*`。
- `mode: hmac` 强制 `Idempotency-Key` 非空（Q5=A）：缺/空白 → 400，不产生 event_id，不入 admission。
  带 key 的正常请求沿用既有 event_id `webhook:<name>:<key>` 与 admission 去重：同 key 重放 → 202 duplicate，
  不产生新 run；不同 key 的新签名请求是新的调用。不新增 nonce 表，不跨 key 防重放。
- 验签失败不写 run ledger（没有 run 载体）；不进入 `handle_hook_submission`、`event_id` 生成或调度。
- 一次请求只用一份策略快照：路径解析后取 policy；本次鉴权/限流都按这一份策略做完，热重载在下一个请求生效。

### 4.5 限流（Q4=A）

- per-hook token bucket，键为 hook 名：容量 `burst`、每秒回填 `rps`；非阻塞判定（不排队、不等待），
  无令牌即 429，不进入 admission。数值语义沿用 `Channels::Common::RateLimiter`（`rate` 即这里的 `rps`）。
- 生效条件：`security` 段存在（`mode: none` 或 `hmac`）时为该 hook 建桶；**无 `security` 的 hook 不建桶、零变化**。
  缺省 `rps=5.0`、`burst=10`；显式声明则覆盖对应值。
- 检查点：鉴权（及 hmac 的 `Idempotency-Key` 检查）通过后、admission 前。鉴权失败的请求不消耗令牌；
  一个 hook 的桶不影响其他 hook；成功/去重请求都消耗令牌。
- 超限响应：429 `{"error":"rate limited","retryable":true}`，与容量满的 429 用 `error` 区分。
- 重载：上限流器与策略一起按已注册 workflow 重建（桶清空）；回滚到旧配置时同理。桶只存在内存中，重启清零。

### 4.6 告警与可观测（含 `metrics.hooks`、审计）

- **启动/重载告警（Q1=A）**：当 HTTP 实际 bind 为非回环（`127.0.0.0/8`、`::1`、`localhost` 之外，含 `0.0.0.0`、
  `::`、具体网卡地址）且已装载的启用 webhook 中存在 effective `mode: none`（无 security 或显式 none）时，
  gateway 启动后及 workflow 重载后各 `Log.warn` 一条（含 bind、hook 数、hook 名），不阻断启动/重载。
  回环 bind 或所有 hook 都是 hmac 时无此告警。告警只提示，不会自动改配置，也不改鉴权行为。
- **`metrics.hooks`**：新增只读管理命令（IPC 与 HTTP `/api/v1/metrics.hooks` 同形；HTTP 走既有管理面 token 闸，
  `Commands::COMMANDS` / IPC 协议白名单 / HTTP 路由表同登记；无入参）。载荷：

  ```json
  {"hooks":[{"hook":"github","mode":"hmac","rate_limit":{"rps":5.0,"burst":10},
             "counters":{"requests":12,"accepted":8,"duplicate":1,"auth_rejected":1,
                         "missing_idempotency_key":0,"rate_limited":1,
                         "payload_too_large":0,"capacity_exceeded":1}}]}
  ```

  列出当前已装载 hook（按名字排序）；未启用限流时 `rate_limit` 为 null。计数为进程内内存值（重启清零、查询无副作用、
  不落库），至少覆盖：请求数、accepted / duplicate、auth_rejected、missing_idempotency_key、rate_limited、
  payload_too_large、capacity_exceeded。未知 hook 不建行。
- **审计**：验签失败、时间戳越窗、缺 Idempotency-Key、限流、超限体、容量满、secret 缺失各记一条 `Log.warn`
  的 `audit:` 行，形如 `audit: hook ingress rejected hook=github reason=invalid_signature status=401`；
  只含 hook 名、reason 码、状态码，**不落**请求体、签名、时间戳原值、secret、Authorization。
  这是落定的审计载体：沿用仓库既有 `audit:` 日志先例，不新建表、不另写 run ledger（验签失败没有 run 载体）。
- 管理面/`metrics.hooks` 的 HTTP 认证与现有命令同一口径（仅 `sessions.list` 匿名）；新命令不默认匿名。

### 4.7 热更新与并发

- `security` 属 workflow DSL：写命令（workflows.create/update 等）与文件重载都走 `WorkflowReloader`；成功重载后
  下一请求用新策略。非法 security 的文件被拒，旧注册保留（既有单文件失败语义）；不会出现半应用。
- 每请求从当前已注册 workflow 取一次 policy 快照（mode、容差、限流参数），请求内不重读配置；改 mode 或容差
  不需要重启 gateway，也不需要重开 HTTP 监听（`gateway.http.bind/port` 仍为启动资源，语义不变）。
- 验签读 vault 当前值：需要 `reload!` + `get` 串行化；对同一次请求只在鉴权用一次。rotate 返回成功后旧 secret
  对下一次请求失效；已在处理中、已读取 secret 的请求按读到的版本完成，不保证回滚已完成请求。
- 重载后重建 per-hook 限流器（清桶）并重算告警；计数器保留（进程内累计，不清零），例外是工作流消失的 hook 行不再列出。
- 计数器/限流器的并发访问加锁；不新增数据库 schema，不写 `data_dir` 以外的状态。

### 4.8 兼容与迁移

- **无 `security` → 与 2026-12-21 前逐项一致**：全局 Bearer（不配则 401）、未知 hook 404、1 MiB 413、缺
  Idempotency-Key 用一个服务端随机 event_id、容量 429、event_id/去重与 202 形状都不变；不会因本契约新增 429。
- `security: {mode: none}` 是有意开启 per-hook 限流的写法（缺省 5/10）：只用 Bearer，但**多了限流**；
  配合非回环 bind 会触发 §4.6 告警。不需要限流的现有配置不要加 security 段。
- 启用 hmac 的调用方须改三段：把 secret 写入 vault；在 workflow trigger 加 `security.mode: hmac`（可配容差与
  rate_limit）；请求改带签名头 + 时间戳 + 非空 Idempotency-Key，不再依赖全局管理 token。
- `sebas mcp token` 与既有 `/api/v1` 管理面 token 的用法不变；hmac hook 的存在不让管理面脱离 token。
- 切换 hmac→none 后下一请求回到 Bearer，原签名头被忽略；不存在同时接受两种凭据的宽限窗。

## 5. 契约变更清单

实现后已由 WP4（#1029，2026-12-25）回写核对；清单逐项销账如下：

| 位置 | 变更 |
|---|---|
| `spec/07-orchestration.md` §7.6 | 已回写：trigger/security 字段表、缺省与装载校验、webhook 鉴权/响应闭集表、hmac 示例与链接 |
| `spec/09-admin-protocol.md` §9 | 已回写：§9.2 索引行、§9.3 `metrics.hooks` 命令/HTTP 路由、认证、响应形状与字段索引 |
| `spec/10-security.md` §10 | 已回写：§10.8 vault 凭据、HMAC/时间窗、per-hook 限流、审计载体与 reason 闭集、none 兼容边界、非回环告警 |
| `spec/11-hot-reload.md` | 已回写：§11.3 `security`（mode/容差/rate_limit）随 workflow 重载生效与限流桶重建/告警 |
| `examples/` | 已新增 `examples/workflows/webhook-hmac.yaml`（hmac 示例 workflow，占位、不含 secret） |
| `CHANGELOG.md` | 已添加 `[Unreleased]` 条目（PR #1241） |
| `docs/design/README.md` | 已同步提案进度索引（WP1–WP3 已合入、WP4 见 #1029、WP5 待做） |

### 5.1 实现偏差与落地事实（2026-12-25，#1029 核对）

对外契约与 §4/§6 一致；以下为回写时按代码对齐的细节，不改变已裁决行为：

- 请求顺序：hmac 头形态检查先于 1 MiB 读体，随后时间窗/secret/签名、Idempotency-Key、限流、admission；
  未装配 verifier/handler 的测试宿主回 503（不属于对外契约路径）。审计 reason 闭集为
  `invalid_timestamp` / `invalid_signature` / `timestamp_out_of_window` / `secret_unavailable` /
  `missing_idempotency_key` / `rate_limited` / `payload_too_large` / `capacity_exceeded`；
  无 `security` 的 legacy hook 拒绝不新增审计（与 §4.8 兼容边界一致）。
- 限流启用与 `metrics.hooks.rate_limit`：`security` 段存在（含 `mode: none`）即建桶并返回
  `{rps, burst}`；无 `security` 的 legacy hook 不建桶、`rate_limit` 为 `null`（§4.1/§4.5/§4.6）。
- `metrics.hooks` 未装配时 HTTP/IPC 回 503（与 `metrics.scheduling` 同口径、不伪报空态）；
  成功响应形状、认证与只读语义见 [spec/09](../spec/09-admin-protocol.md) §9.3。
- 非回环 mode=none 告警为 `sebas.gateway` 一条 `Log.warn`：
  `webhook exposure warning: non-loopback bind=<bind> hook_count=<n> hooks=<names> effective_mode=none`
  （启动与每次 workflow 重载，不阻断）。
- 已回写文档/示例与证据：spec 07/09/10/11、[examples/workflows/webhook-hmac.yaml](../../../examples/workflows/webhook-hmac.yaml)、
  [docs/design/README.md](../README.md)、CHANGELOG（PR #1241）；E1–E16 独立实机复跑与故障注入仍归 WP5（#1030）。

## 6. 验收口径（M12.2）

每条可在隔离实例复现（临时目录、可控时钟、固定 secret、脚本化 HTTP 请求；不连真实外部服务）：

- E1 无 `security` 的 workflow 行为逐项不变：正确 Bearer 202 / 缺 Bearer 401 / 未知 hook（有效 Bearer 后）404 /
  >1 MiB 413 / 缺 Idempotency-Key 的既有随机 event_id / 容量 429 / duplicate 去重；高频既有 hook 不会新增 429。
- E2 `security` 解析与校验：合法 none/hmac/容差/rate_limit 通过；非法 mode、非整数/越界容差、非正数 rps/burst、
  未知键、非 mapping、非 webhook 声明、mode:none 声明容差 → 装载期/写命令/热更新同拒并定位到字段。
- E3 CLI：set 新建、重复 set 拒绝、空 stdin 拒绝；rotate 要求已存在、新值覆盖；delete 幂等；secret 不出现在
  stdout/stderr/argv/日志/vault 以外任何位置。
- E4 hmac 正向：正确 `X-Sebas-Signature`+`X-Sebas-Timestamp`+Idempotency-Key、**无 Bearer** → 202；
  改 body 任一字节、改时间戳、错 secret → 401；两者都未进入 admission（无 event_id）。
- E5 时间窗：头缺失/格式错/非数字 → 401；偏差在容差内（含边界）通过、超出立即 401；改
  `timestamp_tolerance_seconds` 后边界随之改变。
- E6 hmac 缺 `Idempotency-Key` 或仅空白 → 400 且无 admission；带 key → 202；同 key 重放 → 202 duplicate，无新
  event_id；同 key 不因签名不改而重复执行。
- E7 Q7：hmac hook 在全局管理 token 未配置、无 Authorization 时仍可验签通过；mode none/无 security 的 hook
  仍然必须带正确 Bearer（空 token 一律 401）。
- E8 secret 缺失/读取失败 → 401 fail-closed，不进入 admission、有 `secret_unavailable` 审计；`sebas hooks secret
  set` 成功后不重启 gateway，下一正确签名请求即 202。
- E9 rotate：成功后旧 secret 下一次请求 401、新 secret 202；无宽限窗；无需重启；并发请求一份 policy/一次 secret
  读取不崩不半更新。
- E10 限流：security 存在时缺省 5 rps / 10 burst，连续请求超过 burst → 429 rate limited，另一个 hook 不受影响，
  等回填后恢复；鉴权失败不扣令牌；显式 rps/burst 覆盖缺省；无 security 不建桶；重载重建桶。
- E11 告警：非回环 bind 且有 effective mode=none hook → 启动与重载各一条 warn，不阻断；回环或全 hmac 无告警；
  告警文本含 bind 与 hook 数。
- E12 `metrics.hooks`：IPC/HTTP 同形，HTTP 需要管理面 token；字段/计数（accepted、duplicate、auth_rejected、
  missing_idempotency_key、rate_limited、payload_too_large、capacity_exceeded）正确；读无副作用、重启清零。
- E13 审计：上述拒绝各有一条 `audit:` warn，含 hook/reason/status；无 body/签名/时间戳原值/secret/Authorization；
  不新增 ledger 行与表。
- E14 热重载：security 的 mode/容差/rate_limit 修改下一次请求生效；模式双向切换无重启；非法 security 的写/装载
  被拒且旧注册仍在；快照请求内不变。
- E15 路由：`security` 只对 webhook 合法；未知 hook 在没有 Bearer 时仍 401（不改），有 Bearer 仍 404；
  `mode:none` 的既有 401/413 顺序与未知路径行为不变。
- E16 文档：spec 07 §7.6、spec 09 §9、spec 10 §10（及必要的 spec 11）回写；示例可装载；CHANGELOG 条目；
  `check_docs` FAIL=0、verify docs/anchors 通过。

对照不回归：既有 `crystal spec`、workflow DSL 校验、workflow 写命令、`metrics.scheduling`、webhook 既有
duplicate/容量/超限体用例；三平台 CI。

## 7. 工作包切片（M12.2）

2026-12-21 排入 M12 · v0.10.0 子期 M12.2（M12 主期 #1000 三包在前，M12.2 在其后）；期子卡 #1025；
WBS 见 [m12-webhook-ingress-security.md](../plan/wbs/m12-webhook-ingress-security.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | per-hook secret 与 `trigger.security` 配置：vault 命名空间、CLI set/delete/rotate、解析与装载校验 | 2–3 pd | #1026 |
| WP2 | HMAC 验签与防重放：签名/时间戳校验、hmac 去 Bearer、强制 Idempotency-Key、每次读 vault 当前 secret | 2.5–4 pd | #1027 |
| WP3 | 限流、暴露告警与观测：per-hook token bucket、`metrics.hooks`、`audit:` 日志 | 1.5–2.5 pd | #1028 |
| WP4 | 契约与文档回写：spec 07/09/10、示例与 CHANGELOG | 0.5–1 pd | #1029 |
| WP5 | 独立验收：E1–E16、故障注入、对照组与 M12 门禁增补 | 1.5–2 pd | #1030 |

合计 8–12.5 pd。WP1 → WP2 → WP3 → WP4 → WP5，GitHub 原生 `blocked_by`；无跨期前置；挂 milestone 不代表
可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-21 Maintainer 指令「通过 #1003 排 M12」，判 accepted-design。研判评论所列 Q1–Q7 均由 Maintainer
勾选 A，逐项取用：

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 兼容策略与公网暴露告警 | A：缺省 none；bind 非回环且存在 mode=none 的 hook 时启动告警 |
| Q2 | secret 轮换语义 | A：即时失效 + rotate 命令；不做双 secret 宽限窗 |
| Q3 | 签名头命名与容差默认值 | A：`X-Sebas-Signature` + `X-Sebas-Timestamp`，容差 300s 且可配置 |
| Q4 | 限流默认值与维度 | A：仅 per-hook（复用 token bucket 口径），默认 rps/burst 有界 |
| Q5 | hmac 模式下缺 Idempotency-Key | A：必须带，缺则 400 |
| Q6 | v1 是否做 per-hook bearer | A：v1 只做 hmac，bearer 另案 |
| Q7 | hmac 模式是否仍要全局 Bearer | A：不要求，签名验过即可 |

Scribe 按研判落定的落地细化（不是新增裁决，如需改动在裁决评论下追加说明再修）：`security` 段键名与缺省值
（`mode: none`；容差 300s、1..3600；`rate_limit.rps/burst` 缺省 5/10）；`security` 存在即启用限流、缺省无
`security` 时不启用；签名串为 `timestamp + "." + raw body`、头值为 `sha256=<小写 hex>`；hmac 强制
Idempotency-Key；审计沿用 `audit:` 日志 + 内存计数器（不建表、不写 run ledger）；`metrics.hooks` 命令形状；
请求中顺序与 401/400/413/429 闭集；每请求读 vault 当前 secret 并热重载。以上均围绕已勾选项展开。

## 9. 风险与兼容性

- **HMAC 不是传输加密**：公网暴露必须经 TLS；本契约不提供 TLS 终止、反代鉴权与 IP allowlist。
- **只有 per-hook 维度**（Q4=A）：一个被攻破的 hook 凭据无法影响其他 hook 的桶，但共享同一公网入口的连接/CPU
  不设 per-IP 保护；验签失败不消耗令牌，未鉴权洪泛不在本契约限流范围。
- **默认值 5 rps / 10 burst 是按研判「有界」取的落地值**，真实流量较低/较高时需配置；默认值只在 security
  段存在时生效，不会给无 security 的存量 hook 增加限流。
- **每请求读 vault**：`reload!` + get 的代价、并发锁粒度、磁盘不可读路径需要 WP3/WP5 实测；`rotate` 时已在处理
  的请求可能读完旧值后通过一次（线性化点在 secret 读取，不保证已开始请求被撤回）。
- **时钟**：时间窗依赖 gateway 与本机时钟；漂移超过容差合法请求会被 401，调用方须使用 NTP。时钟窗不替代
  Idempotency-Key 去重（同窗重放只靠 key 拦）。
- **保存原始 body**：Crystal HTTP 层不得对 body 做转码或重排；实现必须用原始字节计算 HMAC，否则与调用方不一致。
- **告警不阻断**：非回环 + mode=none 仍可启动；错误地依赖告警会留下公网裸露面，运维须改配置。
- **热重载**：`security` 改变后重建桶会清掉已有令牌，短暂更严；策略在单请求内取快照，避免半切换。
- 与 M12 主期（#1000）的关系：主期先交付 MCP 能力面；本子期只消费 `Admin::HTTP::Server` 的 `/hooks/` 分支、
  `DSL` 与 workflow 装载/热重载/管理命令基础设施，不改 MCP 契约；不建跨期 blocked_by（M12 清零统一发版）。

## 10. 未验证与来源

- 2026-12-21 在 `origin/main @ e377cddc` 上读码核实 §2 的事实；未实现、未发真实请求、未做公网/TLS 实测。
- 本文为 accepted 设计契约而非实现验证；实现后由 M12.2-WP5 按 §6 复跑。未实测：真实 TLS 反代下的公网暴露、
  多实例共享 vault、真实高流量分布与时钟漂移。
- 源码依据：`src/admin/http/server.cr`、`src/platform/cli/gateway_hooks.cr`、`src/orchestration/dsl/dsl.cr`、
  `src/orchestration/workflow_directory.cr`、`src/admin/service/workflow_writer.cr`、
  `src/orchestration/reload/workflow_reloader.cr`、`src/platform/config/schema.cr`、`src/platform/keys/vault.cr`、
  `src/platform/cli/mcp_token_command.cr`、`src/channels/common/rate_limiter.cr`、
  `src/admin/http/scheduling_http.cr`、`src/admin/service/commands.cr`、`src/admin/ipc/protocol.cr`、
  `src/admin/service/recovery_writer.cr`、`src/orchestration/ledger.cr`、`src/platform/store/store.cr`。
