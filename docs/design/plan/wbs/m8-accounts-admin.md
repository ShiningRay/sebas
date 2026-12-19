# development-plan M8.8 · 账号写命令族（8–14 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M8.7 渠道扫码建 Bot](m8-onboarding.md) ｜ [M8.6 对话层命令](m8-commandset.md)
> 契约：[accounts-admin-write.md](../../proposals/accounts-admin-write.md)；
> Proposal [#692](https://github.com/ShiningRay/sebas/issues/692) 已 accepted-design 并排入 M8。
> 期子卡：[#845](https://github.com/ShiningRay/sebas/issues/845)；独立前置缺陷：[#844](https://github.com/ShiningRay/sebas/issues/844)。

## 1. 范围与裁决

M8.8 把 accounts 域管理面从现状的只读/局部运行期命令补齐为可交付的账号写命令族：
四渠道（email / wecom / lark / slack）的 `accounts.status / create / update / delete / enable /
disable / rotate-credential`，以及 `sebas accounts create --qr` 的入口收口。

- 身份与运行态统一双键 `(channel_type, account_id)`；Q1=A 的监督体双键缺陷由独立 Bug 卡 #844
  先修，不计入本期五包。
- 配置是账号唯一事实源：账号级 `enabled: Bool = true` 与 `allow_missing_credentials: Bool = false`；
  create 无凭据两步走，先以显式待补凭据状态存在（`health=missing`），rotate 补齐后按 `enabled` 装配。
- 凭据只写 `credential_refs` 与 vault；rotate 只接受来源（file / env / stdin），存量明文账号首次
  rotate 同事务显式迁移并改写 refs，失败回滚；旧明文 `secret` 载荷不保留。
- `accounts.status` 只读运行期事实（token 状态与到期、限流水位、最近错误/成功、最近事件）；
  全部进程内，不落 SQLite，不触发刷新、发送或探测，不输出秘密。
- 服务层 `src/admin/service/accounts.cr` 是唯一语义落点；IPC / HTTP / CLI 只做编解码，
  认证、错误码、结果形状同源。
- #817 顺延的 `accounts create --qr` 由 M8.8-WP4 收口到同一写入原语，不出现第二条配置/vault 写路径。
- 非目标：Telegram / TUI 本地渠道管理面、Web 前端、onboarding 内核与二维码协议、账号级限流参数配置、
  新建 status 持久表、改变同名跨渠道可并存与重复凭据 park 规则。

## 2. 前置与外部依赖

| 编号 | 依赖项 | 就绪时点 | 说明 |
|---|---|---|---|
| #844 | 监督体账号健康/parked/移除双键化（Q1=A） | M8.8-WP1 开工前 | 独立 Bug 卡；`remove_account`、健康映射、`@parked` 与 `@fingerprint_owner` 均按 `(channel, account_id)` |
| #677 | 共享命令服务层与 IPC/HTTP 接线（M9.1-WP1） | 已合入 main（已关闭） | 本期待接入 accounts 域，不重写框架 |
| #817 / #823 | 扫码 onboarding 内核与 Landing 服务（M8.7） | 已交付 | 本期待收口 `accounts create --qr`，不改其内核与硬件验收口径 |
| #143 | M8.2 已交付的 accounts.list/disable/enable/rotate-credential/channels.probe | 已关闭 | 现状基线，作为待迁移命令行为对账 |

外部依赖：无新增用户侧凭据依赖；#817 的真机扫码验收归 #825，不由本期替代。

## 3. 工作包

### M8.8-WP1 账号命令服务层、配置生命周期与热更新（3–5 pd；[#846](https://github.com/ShiningRay/sebas/issues/846)）

- 目标：建立 accounts 域唯一服务层与配置写管线，实现 `accounts.create / update / delete / enable /
  disable`，并迁移既有 list / probe / disable / enable / rotate 语义；账号生命周期与热更新在失败时回滚。
- 范围：`src/admin/service/accounts.cr` 与 `src/admin/service/commands.cr`；`src/admin/accounts_admin.cr`
  语义迁入服务层；IPC/HTTP/CLI 改薄适配；`src/platform/config/schema.cr` 与 `loader.cr` 增 `enabled`
  与 `allow_missing_credentials` 并实施 fail-closed 边界；gateway/cli 装配、双键摘除与 unpark；
  配置文件候选校验、原子写回、热重载与失败逆序回滚。
- 交付物：服务层、命令注册与认证表、配置字段/Loader/Gateway 行为、IPC/HTTP/CLI 接线、完整 spec。
- 依赖：#844（独立 Bug 卡），以其双键 API 为前置。
- 验收：七命令在服务层统一注册/认证/成形且双传输同形；create 缺凭据账号可见但不装配 adapter；
  rotate 补齐后按 `enabled` 启动；update 拒绝身份与凭据字段；delete 遇显式 binding 引用报 conflict；
  enable 校验凭据并解 park；失败路径回滚到调用前；既有 accounts 行为回归通过；标准四条 + docs-check 绿。
- 估时：3–5 pd。

### M8.8-WP2 运行期状态与内省（`accounts.status`）（1.5–2.5 pd；[#847](https://github.com/ShiningRay/sebas/issues/847)）

- 目标：为 `accounts.status {channel, account_id}` 提供只读运行期快照与稳定字段。
- 范围：`TokenProvider` 只读状态/到期接口（state ∈ valid/expiring/expired/unknown/not_applicable，
  不暴露值）；`Common::RateLimiter` 与 Lark 限流器的桶快照（rate/burst/每 target 的 tokens 与
  cooling_until，查询不扣令牌）；内存环形缓冲（20 条/账号，不落 SQLite）记录连接、token 刷新、
  出站发送与探测的最近成功/失败；监督体双键 health/bound；IPC/HTTP/CLI 接线。
- 交付物：`accounts.status` 命令实现、适配器/限流/事件环只读接口、字段与副作用 spec。
- 依赖：#846（WP1 服务入口）。
- 验收：字段与状态枚举符合 `accounts-admin-write.md` §4.1；不返回 token/凭据值或原始异常体；
  查询不触发刷新/发送/探测/落库；跨渠道同名账号独立；未启动 gateway 不伪造空状态。
- 估时：1.5–2.5 pd。

### M8.8-WP3 凭据 vault、source-only 轮换与存量迁移（1.5–2.5 pd；[#848](https://github.com/ShiningRay/sebas/issues/848)）

- 目标：实现 `accounts.rotate-credential` 的来源输入与 vault 写边界，完成存量明文账号的显式迁移。
- 范围：`{channel, account_id, name, source}` 校验与来源解析（file/env 由 gateway 读取，stdin 仅本地 CLI、
  不经 HTTP body）；移除明文 `secret` 载荷与 CLI 位置参数；vault 命名空间写入与重建/刷新；
  明文账号首次 rotate 的整组迁移与同事务回滚；不写已迁移账号的 `config.yaml`。
- 交付物：source-only rotate、配置迁移、安全与失败回滚 spec。
- 依赖：#846（WP1 服务入口与配置写管线）。
- 验收：secret 不出现在 HTTP body、CLI 参数列表、回执或日志；vault 写失败不改配置/运行态；
  明文迁移成功前不报告生效，任一失败完整回滚；已迁移账号 rotate 不改配置、新值下次请求生效；
  未知 name 与未授权拒绝；标准四条 + docs-check 绿。
- 估时：1.5–2.5 pd。

### M8.8-WP4 `accounts create --qr` 入口与共享写入收敛（1–2 pd；[#849](https://github.com/ShiningRay/sebas/issues/849)）

- 目标：交付 #817 顺延的 `sebas accounts create --qr`，与 setup 分支共用 onboarding 能力与账号写入原语。
- 范围：`src/platform/cli/accounts_command.cr` 的 `create --qr` 子命令；复用
  `src/platform/onboarding/flow.cr` 与 `provider.cr`；`landing.cr`、`src/platform/setup/` 与
  `src/admin/service/accounts.cr` 的配置/vault 写入原语收敛；回执与失败语义对齐 Landing 五态。
- 交付物：CLI 入口、共享写入原语收敛、CLI/onboarding 回滚与重复冲突 spec。
- 依赖：#846、#848（WP1 与 WP3）。
- 验收：`accounts create --qr` 模拟 Flow 可写出 vault、`credential_refs` 与账号配置；取消/拒绝/过期/
  重复/冲突/配置失败/vault 失败/探测失败不留半态且无 secret 外泄；非 TTY 回退 URL；
  setup 与 admin 入口不形成两条写路径；`crystal spec` / format / ameba / docs-check 全绿。
- 估时：1–2 pd。

### M8.8-WP5 文档回写与端到端验收（1–2 pd；[#850](https://github.com/ShiningRay/sebas/issues/850)）

- 目标：完成实现与 spec 的一致性回写，并给出七命令在双传输、CLI、安全与回滚上的端到端证据。
- 范围：`docs/design/spec/09-admin-protocol.md` §9.2 补 `accounts.rotate-credential` 与
  status 运行期口径；`spec/05-multi-account.md` §5.1/§5.3 补账号生命周期与运行期状态；
  `spec/10-security.md` 补 source-only、迁移与不回显；`spec/14-roadmap.md` M8 行同步；
  端到端/安全验收与 `m8-gate.md` 证据段；核对 `#144` 发版前置。
- 交付物：spec 回写 diff、端到端与安全验收记录、命令输出证据。
- 依赖：#847、#848、#849（WP2、WP3、WP4）。
- 验收：spec 与实现一致；七命令 IPC/HTTP 同形、CLI 与跨渠道同名场景可复现；凭据不外泄；
  失败路径可回滚；docs-check FAIL 0、verify docs/anchors 0 blocker；标准四条全绿。
- 估时：1–2 pd。

- **交付记录（2026-12-19，#850）**：
  - 端到端（Windows 11 本机，真实 gateway HTTP+IPC+CLI 三面，temp home，证据在 gitignored
    `.sebas-agent/evidence-850/`）：create（HTTP 平铺字段 + Q4 `health=missing`）、status（`missing`/
    `disabled`/`parked` 独立态、重复查询逐字节一致）、rotate（file/env/stdin 三源 + 存量明文迁移
    `migrated:true` + 配置整组换 `keyring:` 引用）、enable 412 前置/补齐成功/disable→enable 幂等回开、
    update 白名单 applied/身份键与 `credentials` 400、delete 绑定引用 409（附 `referenced_by`）+ 无引用
    删除成功（vault 命名空间警告 + `health=deleted` + 再查 404）、非法渠道/未知名（附 accepted 清单）/
    超长 id 400、无 token 401、CLI 无 gateway exit 1。安全清扫：3 个轮换秘密在全部输出/日志/配置零出现。
    同名跨渠道 email/qa 与 lark/qa 双键隔离实证。
  - **登记位（缺陷/观察，不改 `src/`）**：① IPC 帧控制字段 `type`/`id` 泄漏进写命令 params——经 IPC/CLI 的
    create/rotate 全 400 `unknown fields: type, id`（HTTP 面完好；enable/disable/delete/list/status 不受
    影响）；位置 `src/admin/ipc/server.cr` `service_response` + `src/admin/tui/client.cr` `request`，建议
    服务端剥帧字段并补 IPC 写命令回归 spec；② HTTP 非法 JSON body → 裸 500 无日志（`command_params` 的
    `JSON.parse` 未转 400）；③ 同账号两凭据轮换同值时 supervisor 自引用 duplicate park
    （`duplicates=email/qa2`），语义归裁决。
  - 门禁：`crystal spec` 2375/0（seed 77093）、format、ameba、check_docs FAIL 0、Windows release 通过；
    三平台以 CI 为准。证据段与 #144 对账见 [m8-gate-m88.md](../../review/m8-gate-m88.md)。

## 4. 依赖 DAG、开工闸与发版前置

- 原生边：#844 → #846；#846 → {#847, #848}；{#846, #848} → #849；{#847, #848, #849} → #850。
- M8.8-WP1 无本期上游包；WP1 等 #844；WP2/WP3 等 WP1；WP4 等 WP1 与 WP3；WP5 等 WP2/WP3/WP4。
- v0.6.0 发版前置登记 M8.8-WP5（#850）；#144 清单与 milestone 描述按 2026-12-16 范围调整回写。
  未完成 M8.8-WP5 验收，不得宣称账号写命令族交付。
- 硬约束：同名跨渠道必须双键隔离；凭据真值不进入配置、回执、日志、SSE 或测试输出；
  source-only 不保留明文上传兼容分支；未迁移的明文账号不得假成功；写失败不得留下半态；
  status 查询无副作用；`accounts create --qr` 不得形成第二条写配置/vault 路径。
- 期子卡 #845 负责汇总本子期进度；五包各自为工作包卡，父卡分组不替代原生依赖边。

## 5. 风险

- **#844 交付顺序**：双键修复未完成前，新命令可能误删同名跨渠道账号或串写健康状态；
  WP1 不得绕过 #844 先合入写命令路径。
- **迁移与回滚**：存量明文首次 rotate 跨 vault 与 `config.yaml` 两处写入，必须以单一事务顺序
  执行并在任一失败时回滚，否则会出现“vault 有新值但配置未引用”的假生效。
- **运行态事实口径**：token/限流/最近事件来自不同模块，若查询时顺带触发刷新会污染状态并引入副作用；
  WP2 必须使用只读快照，字段口径在实现中与 spec/status 测试逐一对齐。
- **#817 收敛**：`accounts create --qr` 若沿用独立于账号服务的写入逻辑，会形成第二条写路径；
  WP4 必须先统一配置/vault 写入原语再开放入口，且不得改写 #823 已验收的 setup 分支行为。
- **发版口径**：M8.8 追加发生在 M8 收口阶段，milestone 与 `#144` 发版前置必须同步回写；
  M8.8-WP5 未验收前不得发 v0.6.0。
