# M8.8 门禁证据 · 账号写命令族（#845–#850）

> 拆分自 [m8-gate.md](m8-gate.md)（体量口径，scribe.md §文档拆分原则）；M8.8 期级门禁口径（七命令双传输同形等）仍在 m8-gate.md 主文件期级条件行。

## M8.8 账号写命令族验收（#845–#850，2026-12-19）

契约：[accounts-admin-write.md](../proposals/accounts-admin-write.md) §4–§9；实现已随 #846（WP1 服务层与
写管线回滚，PR #857）、#847（WP2 status，#858）、#848（WP3 rotate source-only，#859）、#849（WP4
`accounts create --qr`，#862）交付。WP5（#850）只做端到端验收、安全核验与文档回写，不改 `src/`。

### 各包交付一览

| 包 | issue | 交付要点 | spec 证据 |
| --- | --- | --- | --- |
| M8.8-WP1 | #846 | 账号服务层：`create/update/delete/enable/disable`、Q4 `allow_missing_credentials`、双键身份、写管线原子提交与逆序回滚 | `spec/admin/accounts_service_spec.cr`（19 例） |
| M8.8-WP2 | #847 | `accounts.status` 运行期快照：health/bound/token/rate_limit/last_error，零副作用 | `spec/admin/accounts_status_spec.cr`（9 例） |
| M8.8-WP3 | #848 | `rotate-credential` source-only（file/env/stdin）、存量明文迁移与 vault 回滚 | 同上 + `accounts_service_spec` 迁移/回滚例 |
| M8.8-WP4 | #849 | `accounts create --qr` 复用 onboarding Flow + Landing（与 setup 同一写路径） | `spec/platform/onboarding/accounts_qr_spec.cr`（8 例） |

### WP5 端到端验收（2026-12-19，Windows 11 本机；真实 gateway，HTTP 18790 + IPC 18791 + CLI 三面）

驱动与原始日志在本机 gitignored `.sebas-agent/evidence-850/`（不入库）；复现口径见 PR #850 描述。
配置基座：temp home + `email/qa`（存量明文，含 binding）+ `providers/agents` 最小块；`SEBAS_HTTP_TOKEN`
启用 token 闸。除注明外每条写命令以 HTTP 与 CLI/IPC 双传输各执行一次（同形对照）。

| 验收项 | 判定 | 证据 |
| --- | --- | --- |
| 认证 fail-closed | 通过 | 无 token 的 `accounts.list` → 401（读命令也要求 token，2026-12-16 收紧口径） |
| 七命令双传输同形 | 通过（登记位①已修，#896） | list/status/enable/disable/delete/update/rotate：HTTP JSON 回执与 CLI 表格/`ok` 回执语义一致，HTTP 全 JSON 断言过；create/update/rotate 经 IPC/CLI 在帧字段泄漏修复后重跑通过（2026-12-19，macOS 本机真实 gateway，HTTP 28790 + IPC 28791 + CLI 三面：`create email/qa-ipc platform=imap`、`update email/qa-ipc receive=imap-idle`、`rotate email/qa password --source file:` 均 ok exit 0；修复前同环境复现 400 `unknown fields: type, id`）。信封键口径回写 `09-admin-protocol.md` §9.2（#896） |
| create + Q4 | 通过 | `create email/qa2`、`create lark/qa`、`create lark/qa2`（HTTP，平铺字段）→ `applied:true` + `health=missing`、不启动适配器、`allow_missing_credentials:true` 落盘；凭据/引用载荷 400 拒收 |
| status 零副作用 | 通过 | 同账号连续两次快照逐字节一致；`missing`/`disabled`/`parked`（重复凭据 park）为独立状态不伪装 |
| rotate source-only 三源 | 通过 | file（email/qa2 user+password、lark/qa app_id）、env（lark/qa app_secret）、stdin（email/qa2 user，IPC `stdin_value` 可信通道）全 `rotated`；存量明文 `email/qa` rotate → `migrated:true`、配置整组换 `keyring:` 引用（明文消失） |
| 同名跨渠道双键隔离 | 通过 | `email/qa`（存量绑定）与 `lark/qa`（HTTP 建）并存：status 独立、`keyring:email/qa/*` 与 `keyring:lark/qa/*` 命名空间互不串扰、rotate/delete 各自独立 |
| enable 前置与幂等 | 通过 | 缺凭据 enable → 412 `precondition_failed`（email/qa2 首发与 lark/qa2 均复现）；补齐后 enable 成功；disable → `health=disabled` + `bound=false` → enable 幂等回开 |
| update 白名单与身份/禁改键 | 通过 | `platform` 补丁 `applied:true`；载荷含身份键/`credentials` → 400 |
| 非法输入拒绝 | 通过 | 未知渠道 400、rotate 未知名 400（附 `accepted: app_id, app_secret`）、超长 account_id 400 |
| delete 冲突与成功 | 通过 | 有 binding 的 `email/qa` → 409 `conflict_account`（附 `referenced_by`）；无引用 `lark/qa` 删除成功：配置行移除、运行态摘除、事件环清空、回执 `health=deleted` + vault 命名空间不自动清理警告，再 status → 404 |
| 安全核验 | 通过 | 轮换秘密（3 个独立生成值）在全部响应/网关日志/CLI 输出/配置 YAML 中零出现（grep 断言）；配置只见 `keyring:` 引用；回执/错误文案不含凭据值 |
| CLI 无 gateway | 通过 | 空 home 下 `accounts list` → `config not found` 明确报错 exit 1（不伪造空结果） |
| 门禁 | 通过 | `crystal spec` 2375 examples 0 failures 0 errors 10 pending（random seed 77093）；`crystal tool format --check` 通过；ameba 0 failures；`ruby tools/check_docs.rb` FAIL 0；Windows release 构建通过；三平台以 PR CI 为准 |

### 登记位（超出本卡范围，按非目标不改 `src/`）

- **IPC 帧控制字段泄漏进写命令 params（缺陷，已修，#896）**：IPC 客户端把载荷平铺进帧顶层（`{type, id, channel, ...}`，
  `src/admin/tui/client.cr` `request`），服务端 `service_response(frame)` 把整帧 `frame.data` 作为 params 传服务层——
  带闭集校验的写命令经 **IPC/CLI** 全部 400 `unknown fields: type, id`（HTTP 路径无帧字段不受影响；enable/disable/delete/
  status/list 无闭集校验故 IPC 可用）。修复：`accounts_pipeline.cr` 闭集 unknown 校验豁免帧信封键 `type`/`id`
  （信封键不属于业务参数；`approvals.approve|deny` 的审批 id 与帧 id 同字段是 §9.2 既有约定，不能剥 `id`），
  信封键口径回写 `09-admin-protocol.md` §9.2；回归 spec `accounts_service_spec` IPC 平铺帧三命令例；
  真实 gateway IPC 对照补跑通过（见「七命令双传输同形」行）。**本卡 E2E 的 create/rotate 双传输对照以 HTTP 为准，CLI/IPC
  侧证据为该 400 复现记录**（evidence-850/e2e-run.log STEP S03/S05）。
- **HTTP 非法 JSON body → 裸 500**：`src/admin/http/server.cr` `command_params` 的 `JSON.parse` 未转 typed 错误——
  body 非法 JSON 时客户端收 Crystal 默认 500 页且无访问日志（本卡复现：闭集缺陷排除后以格式错误 body 复现，DEBUG 断言
  `JSON::ParseException`）。建议 rescue → 400 `invalid_argument`（对齐 487 行注释口径）。
- **重复凭据自引用 park 观察**：同账号两个凭据轮换为同值时 supervisor 报
  `parked (account=email/qa2 duplicates=email/qa2)`（自引用）；不影响 fail-closed 方向（park 而非崩溃），语义是否应
  区分「同值自重复」与「跨账号重复」归 Maintainer 裁决。

### 文档回写（本卡 diff）

- `05-multi-account.md` §5.1：补 `enabled`/`allow_missing_credentials`（Q4）字段语义、`health=missing` 生命周期总图、
  写命令双键口径。
- `09-admin-protocol.md` 账号域：#846–#849 落地时已同步 rotate/status/`create --qr`/onboarding.*，本卡逐句核对与实现一致，
  无需变更（如实 no-op）；E2E 实证的错误口径与既载一致。
- `10-security.md` §10.2：补轮换 source-only、存量明文迁移事务、不回显与 vault 命名空间隔离口径。
- `14-roadmap.md` M8 行：M8.8 子句加交付与证据锚（本节）。
- 本文件：新增 M8.8 节 + §144 发版前置对账。

### #144 发版前置对账（M8.8-WP5 交付物）

`#144`（M8.2-WP2 发版准备）依赖链中的期级前置证据位置：M8.3-WP9（§M8.3-WP9）、M8.4-WP4（§M8.4-WP4）、
M8.6-WP5（§M8.6-WP5）、M8.7-WP5（[m8-gate-m87.md](m8-gate-m87.md)）、M8.8-WP5（本节）。~~**未决项**~~
**已闭合**（2026-12-19，#896）：期级门禁「M8.8 七命令双传输同形」原为部分通过——IPC 写面受登记位①缺陷阻塞；
修复卡（信封键豁免 + IPC 写命令回归 spec）落地并重跑 create/update/rotate IPC 对照通过后判**通过**，
v0.6.0 发版前置的 M8.8 项按**已闭合**对账。
其余（CHANGELOG 转正、release notes 注明）归发版 PR（期级条目 11，见 m8-gate.md「期级条件与 v0.6.0 判定」表）。

### 未实测（诚实记录）

1. `accounts create --qr` 的真机扫码链路已在 M8.7-WP5 真机补测覆盖（同一 Landing 写路径）；本卡 E2E 以
   脚本化 Provider 注入（`AccountsQr.run` 注入缝）验证 CLI 编排 Accepted/Unverified/Duplicate/Rejected/Failed
   五态与零落盘失败路径——与 `accounts_qr_spec` 同缝，不再重复真机扫码。
2. ~~IPC 写命令面（create/rotate）受登记位①缺陷阻塞~~ **已补**（2026-12-19，#896）：修复落地后在 macOS 本机
   真实 gateway 重跑 create/update/rotate IPC 对照（见「七命令双传输同形」行），修复前同环境 400 复现记录
   仍见 evidence-850/e2e-run.log STEP S03/S05。
3. 三平台（ubuntu/macos）以 PR CI 为准；本节 E2E 证据产自 Windows 11 本机。

