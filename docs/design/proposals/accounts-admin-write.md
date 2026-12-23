# 账号写命令族：accounts.* 命令契约（Proposal）

> 状态：**accepted**（2026-12-16 定稿，[裁决](https://github.com/ShiningRay/sebas/issues/692#issuecomment-7764560018)）；
> 排期 M8.8，工作包见 [m8-accounts-admin.md](../plan/wbs/m8-accounts-admin.md)。
> 提案：[#692](https://github.com/ShiningRay/sebas/issues/692)；
> 关联：[#143](https://github.com/ShiningRay/sebas/issues/143)（已关闭）、
> [#677](https://github.com/ShiningRay/sebas/issues/677)（已关闭）、
> [#817](https://github.com/ShiningRay/sebas/issues/817)（accepted-design，M8.7）；
> 扫码契约见 [channel-qr-onboarding.md](channel-qr-onboarding.md)。
> 本文职责：定义 accounts 域七条新增或修订命令的契约、配置写管线、凭据落点与运行期状态口径；
> 不修改 #817 的 onboarding 内核。
> 修订记录：2026-12-16 初稿（PR #843）；同日按 Maintainer 裁决定稿（Q1–Q6=A，O2–O5 按初稿 §10 建议收敛，排入 M8.8）；
> 2026-12-23 管理面纳入 `telegram`（非秘密字段 `bot_username` / `api_base_url`；`accounts.create` 可带一次性 `bot_token` 写 vault，其余凭据写入仍 source-only；原「不管理 telegram」非目标撤销）。

## 1. 事实基线（2026-12-16）

原提案写作时（2026-12-10）的「src 零实现」已不成立。main 现场：

| 项 | 现状 | 位置 |
|---|---|---|
| accounts.list / disable / enable / rotate-credential / channels.probe | 已实现；由 `AccountsAdmin` 承载，IPC 与 HTTP 共用同一个 handler | `src/admin/accounts_admin.cr`、`src/platform/cli/gateway_accounts_admin.cr` |
| 命令注册与共享服务层 | 已建立；`Commands::COMMANDS` 与 `AUTH_REQUIRED` 尚无 accounts 命令 | `src/admin/service/commands.cr` |
| 账号 CLI | `sebas accounts {list,probe,disable,enable,rotate-credential}`；目标为 `<channel>/<account_id>` | `src/platform/cli/accounts_command.cr` |
| 凭据引用 | `AccountBase#credential_refs` 已实现，格式 `keyring:<channel>/<account>/<name>`；Loader 校验格式、gateway 装配前解析；明文 `credentials` 仍合法 | `src/platform/config/schema.cr`、`src/platform/keys/credential_ref.cr`、`src/platform/cli/gateway_channel_credentials.cr` |
| 扫码落地 | `Landing` 已实现「先写 vault → 再原子写配置 → 探测」；`sebas accounts create --qr` 因 #692 needs-design 顺延 | `src/platform/onboarding/landing.cr`、[m8-onboarding.md](../plan/wbs/m8-onboarding.md) |
| 关闭事实 | #143（M8.2-WP1）与 #677（M9.1-WP1）均于 2026-12-12 关闭；#143 交付 list/disable/enable/rotate 与 probe，未交付 create | GitHub #143 / #677 / PR #769 |

与提案原文或 2026-12-10 研判相比，须改写四处：

1. **不是零实现**：list/probe/disable/enable/rotate 已有实现与测试；本提案是增量契约加修正。
2. **不是 token_ref**：渠道账号的现行引用字段是 `credential_refs`；`token_ref` 只留在 `TelegramAccount`，
   渠道侧没有消费路径。
3. **明文仍在**：`credential_refs` 是可选路径，手工配置的 `credentials` 明文仍被 Loader 接受；
   没有渠道明文的启动迁移（现有 `GatewaySecrets#migrate_secrets` 只迁 provider/agent 的 `api_key`）。
4. **Q6 的承接对象已关闭**：#143 已完成关闭，且其交付没有 `accounts.create`；
   实现归宿不能沿用「并入 #143」。

现有实现与新目标不一致的点已按命令列入 §4、§6、§7；不把现状行为当本契约的既定语义。

## 2. 已勾选决定（2026-12-16，Q1–Q6 全取 A）

| 编号 | 决定 | 本稿执行方式 |
|---|---|---|
| Q1 | 独立 Bug 卡修同名跨渠道四键，本提案只依赖修复后的 API | 复合键 `(channel_type, account_id)` 是全部新命令的前置；独立 Bug 卡 #844。 |
| Q2 | 渠道凭据迁 vault，配置只留引用 | 沿用现行 `credential_refs`（不新增 `token_ref`）；存量明文迁移口径见 §4.3、§6、§10 O2。 |
| Q3 | rotate 只接受来源，不接受明文上传 | `accounts.rotate-credential` 载荷改为 `source`；`stdin` 边界与既有 API 替换见 §4.3、§10 O3。 |
| Q4 | create 与首轮凭据分两步 | `accounts.create` 不接凭据；显式待补凭据状态与 Loader 策略见 §4.2、§10 O4。 |
| Q5 | enable 支持解 park | enable 同时清 `@parked` 与 `@fingerprint_owner`（Q1 复合键化后按 `(channel, account)` 清理）。 |
| Q6 | 作为 #143 的增量契约，只补 update/delete/status + service 层，实现并入 #143 | #143 已 closed 且其交付未含 `accounts.create`；排期按 2026-12-16 裁决改为 M8.8（#845、#846–#850）。 |

## 3. 目标与非目标

目标：

- 五渠道（`email / wecom / lark / slack / telegram`）账号在管理面支持
  `status / create / update / delete / enable / disable / rotate-credential`；
  `accounts.list` 与 `channels.probe` 保持既有入口和形状。
  Telegram（2026-12-23 并入）：`get` 暴露 `bot_username` / `api_base_url` 非秘密字段，
  旧直写 `bot_token` 首次 rotate 与 `credentials` 明文同口径迁入 `credential_refs` 并从 YAML 移除；
  update 可写字段限 `bot_username` / `api_base_url`；`create` 除这些字段外还接受一次性 `bot_token`
  （与 `providers.create.api_key` 同口径：仅经认证 HTTP 请求体，先写 vault 再落 `credential_refs.bot_token`，
  Loader 拒绝或写盘失败恢复 vault 快照；成功后触发热更新/重建，回执与日志不回显）；凭据轮换仍只走 source-only rotate-credential。
- 所有写命令改配置并走既有热更新管线；失败有 typed 回执，不出现配置改了但运行态没换的半态。
- 凭据真值只落 vault；除 Telegram `accounts.create` 的一次性 `bot_token` 初始写入外，写命令不接受明文凭据；任何回执、日志与配置文件都不落明文。
- 七个命令与现有账号命令统一由 `src/admin/service/` 承载；IPC/HTTP 共用校验、认证与结果形状。
- 同名跨渠道账号不再互相误删、误停、覆盖 health。

非目标：

- 不管理本地 `tui` 渠道；不做 Web 前端、不实现扫码内核（归 #817 与 M10.2 onboarding）。
- 不把 status 落 SQLite；不改路由 `/cb/<channel>/<account>/<path>`、重复凭据 park 与配置为账号唯一事实源的口径。
- 不新增 `accounts.get`，也不把 `enabled` 表达成运行时临时状态。
- 不在本期把限流参数作为配置项；status 只读现有 limiter 的实际水位（当前参数来自代码常量）。

## 4. 命令面

通则：

- 账号目标一律 `(channel, account_id)` 双字段；未知 channel、未知账号分别 `invalid_argument` / `not_found`。
- 读命令匿名；写命令要求 token（沿用 #677 的 `AUTH_REQUIRED` 单点）。既有 `accounts.list` / `channels.probe`
  的匿名口径不变。
- 入参为 JSON 对象，未知字段拒绝；成功 `ok_response`，失败 `error_response`，错误码限定
  `invalid_argument / not_found / conflict / precondition_failed / internal`，未装配 `501`。
- 除 Telegram `accounts.create` 的 `bot_token` 外，写命令的接收者不包含凭据真值；`credential_refs` 由服务内部生成，不接受客户端提交裸 secret 或任意 vault 路径。
- `status` 返回运行期真值；凭据值、token 值、原始异常体永不出现。

### 4.1 `accounts.status`

载荷 `{channel, account_id}`；只读匿名。建议形状：

```json
{
  "channel": "lark", "account_id": "feishu-main",
  "health": "online", "bound": true,
  "token": {"state": "valid", "expires_at": "2026-12-16T10:00:00Z"},
  "rate_limit": {"rate": 5.0, "burst": 5,
                 "buckets": [{"target": "oc_xxx", "tokens": 4.0, "cooling_until": null}]},
  "last_error": {"at": "2026-12-16T09:50:00Z", "operation": "send", "message": "..."},
  "last_success_at": "2026-12-16T09:55:00Z",
  "last_event_at": "2026-12-16T09:56:00Z"
}
```

- `health` / `bound` 取自监督体与适配器；`disabled` / `parked` 是独立状态，不伪装为 `offline`。
- `token.state ∈ valid / expiring / expired / unknown / not_applicable`；实现从各渠道 `TokenProvider`
  的缓存读，`not_applicable` 用于无 token 刷新流的渠道（如 email 静态口令、Slack 直接持 token）。
  `expiring` 沿用既有 30 分钟提前刷新缓冲。
- `rate_limit` 是新增只读内省；从现有 limiter 的桶快照生成，尚未建桶返回 `buckets: []`。
  当前 `RateLimiter` 与 Lark 专用 limiter 没有公开快照 API，须加只读方法，不能暴露可写热路径。
- `last_error` / `last_success_at` 来自新增的进程内环形缓冲（合计容量 20 条/账号，不落 SQLite），
  记「连接/令牌/出站发送/探测」的最近成功与失败。`last_event_at` 沿用入站事件时间。
  具体操作口径与喂入点在定稿时固定，禁止输出上级异常堆栈和 secret。
- 该命令本身不触发刷新或探测，只读快照；没有运行时（gateway 未启动）由入口返回明确的不可用错误，
  不用空对象冒充。

### 4.2 写命令（create / update / delete / enable / disable）

| 命令 | 载荷 | 回执要点 |
|---|---|---|
| `accounts.create` | `{channel, account_id, ...该渠道初始配置}`；默认**不接凭据**，Telegram 可选带一次性 `bot_token` | 默认账号已写配置并可见，`health: "missing"`（凭据待 rotate）；Telegram 带 `bot_token` 时先写 vault、配置只写 `credential_refs.bot_token` 并启动适配器；不接受 `credentials` / `credential_refs` |
| `accounts.update` | `{channel, account_id, ...变更字段}` | `channel`/`account_id` 不可改，改即 `invalid_argument`；`credentials` 类字段不可写，走 rotate；仅允许该渠道既有的非标识字段 |
| `accounts.delete` | `{channel, account_id}` | 先确认无显式绑定引用（`bindings[].channel` + `account` 指向它），有则 `conflict` 并列出引用；随后停适配器、删配置 |
| `accounts.enable` | `{channel, account_id}` | 将配置账号开关置为启用并重建适配器；若曾 park，同时解 park（Q5） |
| `accounts.disable` | `{channel, account_id}` | 将配置账号开关置为停用并摘除适配器；停止是协作式 drain，不删除账号与凭据 |

配置层开关：本稿在 `AccountBase` 增 `enabled: Bool = true`（缺省保持既有配置全启用）。
enable/disable 写这个字段并经热更新管线生效，不再只维护进程内 `@disabled` 集合。
现有 `AccountsAdmin` 的进程内实现是待替换的现状，不构成本契约的兼容面。

`accounts.create` 的 Q4 语义（定稿）：`AccountBase` 同时增 `allow_missing_credentials: Bool = false`。
create 写账号时置其为 true、不写凭据，账号在配置中可见并报 `health: "missing"`；Loader 只对此显式账号
跳过缺必填凭据的拒绝，gateway 对必需凭据不齐的账号不装配 adapter；普通配置账号继续 fail-closed。
`rotate-credential` 写入后重建，凭据齐全且 `enabled=true` 即启动，不要求额外 enable；
该字段是显式许可，rotate 不在配置里清它，也不得因它放宽普通账号的校验。

### 4.3 `accounts.rotate-credential`

载荷 `{channel, account_id, name, source}`：

- `name` 必须是该渠道/形态当前需要的凭据名（如 email `password`、lark `app_secret`、
  slack `bot_token`、wecom `aibot_secret`）；未知名字 `invalid_argument`。
- `source` 是新值来源，不是值：`{kind:"file", path}`（gateway 本机可读文件）、
  `{kind:"env", name}`（gateway 进程环境变量）、`{kind:"stdin"}`。HTTP/IPC 只接受 file/env；
  `stdin` 只用于本地 CLI，由 CLI 在本机读取后经本地可信通道交给 gateway，不进入 HTTP body、参数列表或回执。
- 服务定位账号与 vault 命名空间 `(channel, account_id, name)`；`credential_refs` 配置的账号只写 vault、
  不改配置，再重建适配器（disabled 账号不启动）；失败只给错误码与脱敏原因，绝不回显值。
- 存量明文账号的首次 rotate 是显式迁移：在同一配置写事务内把该账号整组明文凭据写入 vault 并改写为
  `credential_refs`，成功后应用轮换值；任一步失败配置与 vault 都回滚。读取/启动路径不隐式改盘，
  未迁移账号不得报 rotate 生效。
- 既有 `secret` 载荷与 CLI 位置参数是 v0.6.0 未发布代码的行为（main 版本 0.6.0、最近发布 v0.5.0），
  按 Q3 在实现时移除；不保留明文上传的兼容分支。

## 5. 身份、服务层与传输

- 复合键 `(channel_type, account_id)`：新代码的 registry、supervisor、配置定位、CLI 目标、错误回执
  全部使用双键；Q1 的独立 Bug 卡 #844 负责把现有 `@health` / `@last_health` / `@parked` /
  `remove_account` 等单键面迁移到双键。未合入该修复前，本提案的 delete/disable/enable 不得上线。
- 同处发现：`remove_account` 也未释放 `@fingerprint_owner`，删号后重注册会被重复凭据检测误 park；
  Q5 只覆盖 enable，delete/disable 的 owner 清理一并纳入 #844 的范围。
- 服务层：在 `src/admin/service/` 新增账号服务（七命令的校验、认证要求、结果形状、错误码、
  配置/凭据读写编排），注册进 `Commands::COMMANDS` 与 `AUTH_REQUIRED`；IPC/HTTP 只做编解码，
  旧 `AccountsAdmin` 的语义迁入该服务，不并行留两份。
- 服务对象所需的装配依赖（配置、registry、supervisor、vault、写入/重载回调、重建器）由 gateway 注入；
  未装配统一 501，不返回空对象。
- `list` / `probe` 既有匿名入口与形状不动；本提案的 `status` 匿名只读，不输出秘密。

## 6. 配置写管线与回滚

写命令复用现有管理命令的配置写模式（如 `src/admin/service/providers_writer.cr`）：

1. 读 `config.yaml` 原文，以 YAML::Any 只改目标账号段，保留其余键；注释丢失与 setup 同口径明示。
2. 在候选内容上跑 Loader 校验 + 热重载预检；拒绝则返回错误、运行态与文件都不动。
3. 通过后原子写回（同目录 tmp + rename），再应用运行态变更（重建/摘除适配器）。
4. 写回或应用失败：逆序恢复旧配置并重载；若旧运行态恢复也失败，回执必须是失败并带可诊断信息，不谎报成功。

各命令的顺序语义：

- `create`：写候选配置 → 校验通过 → 原子写回 → 不启动适配器（缺凭据）；Q4 的「凭据缺失」显式可见。
- `update`：写候选配置 → 校验 → 原子写回 → 仅当账号启用且装配输入变化时重建适配器；身份字段拒绝。
- `delete`：先查引用 → 写候选配置删账号 → 应用热更新摘除适配器；摘除须用双键（Q1），
  `drain` 尊重既有协作式停止。不自动清理 vault 条目，回执警告账号命名空间残留（§10 O5）。
- `enable`：写 `enabled: true` → 校验（必需凭据是否齐全）→ 原子写回 → 重建适配器并解 park；
  凭据缺失时 `precondition_failed`，不改配置。
- `disable`：写 `enabled: false` → 热更新停止并摘除适配器；不删除 vault 条目。
- `rotate-credential`：已迁移账号只写 vault 并重建、不写 `config.yaml`；存量明文账号的首次迁移
  按 §4.3 在同一配置写事务内完成，失败回滚；未迁移账号不得报告已生效。

## 7. 与 #817 / M8.7 的衔接

- #817 §8 把账号命令族整体形状、落点与凭据存放裁决归 #692；`sebas accounts create --qr`
  的扫码分支与 `setup` 共用 `src/platform/onboarding/landing.cr` 的落地服务与校验，不另造写配置路径。
- 本提案不改变 #817 的 onboarding 内核、默认访问策略与先写 vault 后写配置的顺序。
  `sebas accounts create --qr` 由本地 CLI 驱动现有 Flow，取得的凭据经与 `accounts.create` /
  `accounts.rotate-credential` 相同的账号写入服务与事务落 vault/配置；不保留第二条配置写入路径。
  命令的鉴权、回执、失败与回滚形状同 accounts.*；M8.8-WP4 收口该入口。
- M8.7-WP4 #823 已交付 setup 分支，`accounts create --qr` 由 M8.8-WP4 承接；本提案不改 #823 的验收状态。

## 8. spec 回写（M8.8-WP5 执行）

- `docs/design/spec/09-admin-protocol.md` §9.2 账号行补 `accounts.rotate-credential`
  （当前只在 §10 的轮换句出现），并补 status 的只读与运行期事实口径引本提案。
- `docs/design/spec/05-multi-account.md` §5.1 补账号级 `enabled` 开关与 `health=missing` 的账号生命周期；
  §5.3/§5.4 的凭据落点引 vault/`credential_refs`。
- `docs/design/spec/10-security.md` 的成功标准补「rotate 来源输入、不回显、明文迁移完成前不生效」的口径。
- 以上随 M8.8-WP5 验收回写；本设计入库 PR 不预改 spec。

## 9. 验收要点（设计契约，不是排期）

- 同名跨渠道（如 email 与 lark 都用 `main`）时 enable/disable/delete/status 互不干扰；
  重复凭据 park 与解 park 以双键验证。
- 七条命令的 HTTP 与 IPC 载荷、认证、成功形状、错误码同源；无 token 的写调用全部被拒；
  读命令不放宽也不收紧。
- 每个写命令至少覆盖成功、校验失败、配置写回失败、热重载失败、运行态重建失败五条路径；
  失败后配置、进程内配置树与适配器状态回到调用前。
- 凭据真值在所有命令的成功/失败回执、日志、SSE/测试输出中都不出现；
  vault 条目所引用的渠道/账号与目标一致。
- `accounts.status` 覆盖 token 到期、限流水位、最近成功/错误与 `last_event_at`，
  不因查询而触发刷新/发送/落库；gateway 未启动时不伪造空状态。
- `accounts.create --qr` 不与 setup 形成两条写配置路径；#817 的取消/失败不留半态与本提案的写管线可共存。

## 10. 定稿结论与落点（2026-12-16）

Q1–Q6 取 A；O1–O5 按初稿建议在定稿中收敛。排期：M8.8，期子卡 #845，工作包 #846–#850；
实现承载见 [m8-accounts-admin.md](../plan/wbs/m8-accounts-admin.md)。

| 编号 | 定稿结论 | 落点 |
|---|---|---|
| O1 | 本设计定稿并排入 M8.8（期子卡 #845、五包 #846–#850）；Q1 双键缺陷独立开 #844 先修，不计入五包 | #844 → #846；#850 为 v0.6.0 发版前置 |
| O2 | 渠道引用字段为 `credential_refs`，不引入 `token_ref`；存量明文首次 rotate 同事务显式迁移整组凭据并改写 refs，失败回滚；读取/启动路径不隐式改盘，未迁移不报生效 | M8.8-WP3（#848） |
| O3 | rotate 载荷为 `{channel, account_id, name, source}`，只收来源：file/env 由 gateway 就地读取，stdin 仅本地 CLI 不经 HTTP body；旧 secret 载荷与 CLI 位置参数移除（v0.6.0 未发布，无兼容分支） | M8.8-WP3（#848） |
| O4 | `AccountBase` 增 `enabled: Bool = true` 与 `allow_missing_credentials: Bool = false`；create 写后者为 true 且不写凭据，Loader 仅对此显式账号允许缺失，gateway 对缺凭据账号不装配 adapter 并报 `health: missing`；凭据补齐并重建后按 `enabled` 启动；普通配置账号继续 fail-closed | M8.8-WP1（#846） |
| O5 | delete 只删配置并摘除运行态，不自动清 vault 条目；回执警告账号命名空间残留，后续清理另办 | M8.8-WP1（#846） |

## 11. 风险

- **安全**：rotate 来源、vault 路径校验和日志脱敏是高风险面；输入不放宽现有传输守卫；
  不把文件路径当任意读接口（仅 gateway 本机可读，错误不回显路径外内容）。
- **热更新竞态**：配置写回与运行态重建之间 gateway 可能正在处理在途消息；
  delete/disable 必须停/摘顺序明确，失败不能留下「配置已删、适配器还在收消息」。
- **Q1 前置未完成时**：双键 API 缺失会直接导致同名跨渠道误删；
  在独立 Bug 卡 #844 合入前不得把本提案的 delete/enable/disable 打开。
- **#817 的依赖**：`accounts create --qr` 由 M8.8-WP4（#849）收口；
  M8.7 的真实扫码验收不得用 setup 分支的成功冒充 `accounts create --qr` 完成。
- **文档一致性**：实现落地后须同步 spec §9.2 / §5.1 / §10 与本提案、#817 的关系；
  本稿的事实基线过期时先回写。
