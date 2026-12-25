# development-plan M12.2 · webhook 公网暴露安全加固：per-hook 凭据、HMAC 验签与限流（8–12.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M12 MCP 能力面接入收尾](m12-mcp-client-wiring.md)
> 契约：[webhook-ingress-security.md](../../proposals/webhook-ingress-security.md)；
> Proposal [#1003](https://github.com/ShiningRay/sebas/issues/1003) 已 accepted-design 并排入 M12。
> 期子卡 #1025。
> 状态：WP1–WP4 已合入（PR #1236/#1237/#1238/#1241）；WP5 独立验收证据（#1030）已并入
> [m12-gate.md](../../review/m12-gate.md) §7，独立 Verifier / Maintainer 终验待做。估时合计 8–12.5 pd 不变。

## 1. 范围与裁决

M12.2 把 `/hooks/<name>` 的 webhook 入站从「只认全局管理 token」补成可经 TLS 反代暴露公网的安全入口：
per-hook 凭据存 vault、HMAC 验签与时间窗、hmac 模式去全局 Bearer 并强制 Idempotency-Key、per-hook 限流、
启动告警与 `metrics.hooks` 可观测。Maintainer 2026-12-21 指令「通过 #1003 排 M12」；研判 Q1–Q7 取其勾选项 A。

- Q1=A：缺省 none；bind 非回环且存在 mode=none 的 hook 时启动告警（契约 §4.6）。
- Q2=A：即时失效 + `rotate` 命令，不做双 secret 宽限窗（契约 §4.2、§4.7）。
- Q3=A：`X-Sebas-Signature` + `X-Sebas-Timestamp`，容差 300s 可配置（契约 §4.4）。
- Q4=A：仅 per-hook token bucket 限流，默认有界（契约 §4.5）。
- Q5=A：hmac 模式必须带 Idempotency-Key，缺则 400（契约 §4.4）。
- Q6=A：v1 只做 hmac，per-hook bearer 另案（契约 §3）。
- Q7=A：hmac 模式不要求全局管理 token，签名验过即可（契约 §4.3）。

Scribe 按研判落定的落地细化（非新增裁决）：`trigger.security` 键名与缺省值；`security` 存在才启用限流；
签名串 `timestamp + "." + raw body` 与 `sha256=<hex>` 头值；审计沿用 `audit:` 日志 + 进程内计数；
`metrics.hooks` 命令形状；每请求读 vault 当前 secret；请求内顺序与 401/400/413/429 闭集（契约 §4、§8）。

非目标：per-source-IP 限流与 `X-Forwarded-For` 信任链；per-hook bearer；OAuth / mTLS / IP allowlist；
双 secret 宽限窗；新的持久化表、run ledger 事件、Web 面板；改既有 event_id 派生或去重语义（契约 §3）。

边界：

- 无 `security` 的 hook 行为零变化：Bearer、1 MiB、随机 event_id 缺省、容量 429、duplicate 去重全部照旧；
  不给存量 hook 新增限流（契约 §4.8）。
- `security: { mode: none }` 只启用 per-hook 限流并保留 Bearer，不是 hmac；不是所有 none 都限流，只有
  `security` 段存在才建桶。
- 现有 M12 主期三包（#1016–#1018，MCP 能力面）名称、契约与卡不动；M12 标题不改。
- M12.2 五包 Automation order 取 `[12, 2, n]`，排在主期 `[12, 0, n]` 之后；不改变当前 active 主线。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| M12 主期（#1000，三包 8–14 pd） | M12.2 开工前 | 排期顺序，不建跨期 blocked_by；M12 清零后 v0.10.0 统一发版 |
| 无代码级前置 | — | 不依赖 #466 OAuth、#697 管理面等既有提案；所需 HTTP/DSL/vault/命令面基座均已在 main |
| 外部依赖 | 无 | 验收用本地隔离实例、脚本化 HTTP、可控时钟与固定 secret；不连真实外部服务 |

## 3. 工作包

### M12.2-WP1 per-hook secret 与 `trigger.security` 配置：vault 凭据、CLI 与装载校验（2–3 pd，1026）

- 目标：`security` 有唯一解析与校验入口；per-hook secret 只存 vault，可由 CLI 管理且不回显。
- 范围：`DSL::Trigger` 可选 `security`（`mode` / `timestamp_tolerance_seconds` / `rate_limit.rps|burst`）与
  `parse_trigger` 解析、`Validator.validate` 纯函数校验；非法值/未知键/非 webhook 拒绝并定位
  `workflow.<id>.trigger.security.<field>`；写命令与热重载同路径。vault 约定 `hooks/<name>/secret`；
  CLI `sebas hooks secret set|delete|rotate <name>` 走 stdin：set 新建（已存在拒绝）、delete 幂等、rotate
  要求已存在并即时覆盖、空值拒绝、不回显。缺 secret 不阻止装载（运行期 fail-closed 归 WP2）。
- 交付物：DSL 解析与校验、vault 存取助手、CLI 三子命令、spec。
- 依赖：无本期前置。
- 验收：契约 §6 E2、E3、E14（配置/装载段）；对照组无 `security` 的 workflow 解析结果不变。
- 实现记录（2026-12-25，#1026）：新增 `src/orchestration/dsl/trigger_security.cr`（`TriggerSecurity` /
  `TriggerRateLimit`、`TriggerSecurityConfig.parse/validate`），`DSL::Trigger` 第四字段
  `security : TriggerSecurity? = nil` 保持旧三参构造；`Parser.parse_trigger` 解析、`Validator.validate`
  纯校验并定位 `workflow.<id>.trigger.security.<field>`，装载扫描/写命令/热重载共用路径（非 webhook
  声明、未知键、mapping/类型/范围/非正或非有限数值均拒；`mode:none` 显式容差拒绝）。新增
  `src/platform/keys/hook_secret_store.cr`（`HookSecretStore`，命名空间 `hooks/<name>/secret`，get/set/
  delete/rotate、空名/空值拒绝）与 `src/platform/cli/{hooks_command,hooks_secret_command,hooks_cli_wiring}.cr`
  （`sebas hooks secret set|delete|rotate <name>`：stdin 一行、set 已存在提示 rotate、delete 幂等、
  rotate 要求存在并即时覆盖、不接受 argv secret、不回显、不依赖 gateway；`CLI.run` 透传 stdin/stdout/stderr）。
  新增 `spec/orchestration/trigger_security_spec.cr`（7 例：合法 defaults/边界、非法矩阵字段定位、非 webhook、
  Validator 纯函数、scan/写命令/热重载同拒保旧注册、disabled 语义、旧三参/无 security 对照）与
  `spec/platform/cli/hooks_secret_command_spec.cr`（7 例：vault 命名空间/斜杠名/加密回读、set/duplicate/
  空输入/argv 拒绝、rotate/缺失/空输入/无宽限、delete 幂等、HooksCommand 路由、CLI.run 无 secret 回显且
  不建 vault）。文档回写 `spec/07`、`spec/13`、`spec/14` 与本 WBS；未验证：真实 gateway HTTP 验签与限流、
  热重载后请求级生效（WP2/WP3 接线）、三平台真实 keyring/CLI 文件权限。

### M12.2-WP2 HMAC 验签与防重放：签名/时间戳校验、hmac 去 Bearer 与 Idempotency-Key 强制（2.5–4 pd，1027）

- 目标：`mode: hmac` fail-closed 验签；不要求全局 Bearer；强制 Idempotency-Key；时间窗 300s 可配。
- 范围：`/hooks/<name>` 按当前策略分流（mode none/未知 hook 保留 Bearer 闸，hmac 不查 Bearer）；验签
  `X-Sebas-Signature: sha256=<hex>`、`X-Sebas-Timestamp` 十进制 Unix 秒，签名串 `timestamp + "." + raw body`，
  `Crypto::Subtle.constant_time_compare`；头缺失/格式错/签名不符/越窗/secret 不可用 → 401（统一 error）；
  1 MiB 限读后、admission 前验签；hmac 缺/空 Idempotency-Key → 400；同 key 重放沿用 duplicate；
  每次验签 `reload!`+`get` 读 vault 当前 secret（串行化）；rotate 后下一请求旧 401/新 202；每请求一份策略快照。
- 交付物：hook 鉴权策略查询、HMAC 验签与时间窗、Idempotency-Key 强制、vault 当前值读取、spec。
- 依赖：M12.2-WP1。
- 验收：契约 §6 E4–E9、E14（模式/轮换热生效段）、E15；对照组 Bearer/未知 hook/413/429/duplicate 不变。
- 实现记录（2026-12-25，#1027）：新增 `src/platform/keys/hook_hmac.cr`（HMAC-SHA256 `timestamp.raw body`、
  头形态/时间戳解析、双向时间窗边界、等长补零 `Crypto::Subtle.constant_time_compare`）与
  `src/admin/http/hook_auth.cr`（`HookPolicy`/`HookAuthOutcome`）；`Vault#current` 与
  `EncryptedFileVault#current` 以锁内 `reload!`+`get` 原子读取盘上当前值，`HookSecretStore#current`
  每次验签调用。`Admin::HTTP::Server` 增 `hook_policy_resolver`/`hook_verifier`/`hook_audit` seam：
  每请求取一次当前策略快照；hmac 路径按「头形态 401 → 1 MiB 413 → 验签/时间窗/secret 401 →
  Idempotency-Key 400 → 既有 hook_handler」执行且不查全局 Bearer；none/无 security/未知 hook 保留原
  Bearer 闸与 401/413/404/202/429 顺序。`GatewayHooks#wire_hook_handler` 注入当前注册表策略、当前
  secret 验签（缺失/读取失败归 `secret_unavailable` 401）与 `sebas.gateway` `audit:` 拒绝行
  （仅 hook/reason/status，无请求体/签名/时间戳原值/secret/Authorization）。新增
  `spec/platform/cli/hook_hmac_spec.cr`（6 例：独立 HMAC 向量、验签/时间窗/格式/长度比较、vault 轮换与
  并发串行、reload+get）、`spec/admin/hook_hmac_http_spec.cr`（3 例：hmac 无 Bearer/失败矩阵统一 401/
  顺序/幂等/413、legacy/none/unknown 对照、全局 token 缺省）与
  `spec/platform/cli/hooks_hmac_e2e_spec.cr`（4 例：真实 Gateway 无 token hmac 正向/原始 body/回放/
  审计/secret_unavailable、rotate 旧 401 新 202 与并发、E14 模式/容差热重载与非法 security 保旧、
  无 security/mode none/未知/413/duplicate/容量 429 对照组）。文档回写 `spec/07`、`spec/10` §10.8、`spec/11`、
  `spec/13`、`spec/14` 与本 WBS。未验证：WP3 限流/暴露告警/`metrics.hooks`（#1028）、真实公网 TLS/
  外部调用方联调、macOS 腿；WP5 独立验收待做。

### M12.2-WP3 限流、暴露告警与观测：per-hook token bucket、`metrics.hooks` 与审计（1.5–2.5 pd，1028）

- 目标：per-hook 限流有界（429）；非回环 + effective mode=none 告警；`metrics.hooks` 与审计可观测。
- 范围：per-hook token bucket（`burst` 容量、`rps` 回填，非阻塞），鉴权（和 hmac 幂等检查）通过后、
  admission 前判定；security 存在才启用，默认 5 rps/10 burst；鉴权失败不扣令牌；超限 429
  `{"error":"rate limited","retryable":true}`；按 hook 隔离；重载重建桶。非回环 bind（127.0.0.0/8、::1、
  localhost 之外）且存在 effective mode=none 的已装载 webhook → 启动与重载各 `Log.warn` 一条，不阻断。
  新增 `metrics.hooks` 只读命令（IPC + HTTP `/api/v1/metrics.hooks`，管理面 token 闸，`Commands` /
  IPC 协议 / HTTP 路由同登记），按 hook 返回 mode、rate_limit、八个计数器；进程内、重启清零、查询无副作用。
  拒绝路径写 `audit:` warn（hook/reason/status，不写 body、签名、时间戳原值、secret、Authorization），
  不新建表、不写 run ledger。
- 交付物：限流器、告警判定、`metrics.hooks` 命令、审计日志、spec。
- 依赖：M12.2-WP2。
- 验收：契约 §6 E10–E13；对照组 `metrics.scheduling`、无 security 的 hook 与既有日志路径不变。
- 实现记录（2026-12-25，#1028）：新增 `src/admin/http/hook_observability.cr`：`HookMetrics` 按 hook
  维护 mode/rate_limit/计数器，`configure` 在启动与每次 workflow 重载时按当前引擎注册表重建
  `Channels::Common::RateLimiter` 桶（旧桶清零、保留 retained 计数、移除消失/新 hook 从零）并实现
  `loopback_bind?`（127.0.0.0/8、::1、localhost 之外视为非回环）；`Allow?` 非阻塞取令牌。
  `Admin::HTTP::Server` `/hooks/` 路径每请求记录 `requests`；鉴权/幂等/413 后、admission 前限流：
  security 存在（hmac 或 mode none，`HookPolicy#security_declared`/hmac）才启用，超限 429
  `{"error":"rate limited","retryable":true}` 不进入 admission；无 security 不建桶。拒绝路径按原因计
  `auth_rejected`/`missing_idempotency_key`/`rate_limited`/`payload_too_large` 并以 `hook_audit` 写
  `sebas.gateway` `audit:` warn（只含 hook/reason/status）；`GatewayHooks#handle_hook_submission`
  计 `accepted`/`duplicate`/`capacity_exceeded` 并为有 security 的容量拒绝写 audit。`wire_hook_handler`
  装配 `HookMetrics` 到 Server/Commands 并初始 configure；`wire_workflow_writer` 重载后
  `sync_hook_observability` + `warn_hook_exposure`，`Gateway#run` 启动后调 `warn_hook_exposure`：
  非回环 bind 且已装载 effective mode=none webhook 时 `Log.warn` 一条含 bind/hook_count/hooks 名单，
  回环或全 hmac 不告警、不阻断。新增 `src/admin/service/command_handlers/metrics.cr` +
  `Commands#metrics_hooks` + `Commands::REGISTRY` 78 条基线（IPC `CAPABILITIES` metrics.hooks 与
  HTTP `/api/v1/metrics.hooks` 同源、token 闸、无入参、未装配 503、仅内存）；新增
  `spec/admin/hook_observability_spec.cr`（6 例：快照/计数/桶/默认值/reload 重建/loopback/registry
  未装配与 wired），并在 `spec/platform/cli/hooks_hmac_e2e_spec.cr` 增 3 例（E10 默认/自定义/隔离/
  未鉴权与缺 key 不扣令牌/回填/reload 清桶 + E15 metrics.scheduling 对照；E12 HTTP/IPC 同形与
  cap/legacy 计数/查询无副作用/重启清零 + E13 验签/缺 key/超限体/限流/容量满 audit 精确行与
  无敏感输入；E11 非回环 mode none `warn_hook_exposure` 与重载 warn、全 hmac 不 warn，loopback 矩阵见单测）。
  文档回写 spec 07/09/10/13/14 与本 WBS。未验证：WP4 #1029 文档/示例、WP5 #1030 独立验收/故障注入、
  真实公网 TLS 与外部调用方联调、三平台外真机。

### M12.2-WP4 契约与文档回写：spec 07/09/10、示例与 CHANGELOG（0.5–1 pd，1029）

- 目标：webhook 入站安全落进 spec，示例可装载，实现偏差回写契约。
- 范围：`spec/07-orchestration.md` §7.6 字段表与 hmac 示例；`spec/09-admin-protocol.md` §9 `metrics.hooks`
  命令/路由/认证；`spec/10-security.md` §10（vault、HMAC、时间窗、限流、审计、none 兼容、告警）；
  `spec/11-hot-reload.md` 若涉及；`examples/`；CHANGELOG；`docs/design/README.md`；契约 §5 清单逐项销账。
- 交付物：spec 回写、示例、CHANGELOG。
- 依赖：M12.2-WP3。
- 验收：契约 §6 E16；`check_docs` FAIL=0；verify docs 与 anchors 通过。
- 实现记录（2026-12-25，#1029）：`spec/07` §7.6 补 `trigger.security` 字段/校验与鉴权响应闭集表及 hmac 示例，
  `spec/09` §9.2/§9.3 补 `metrics.hooks` 索引与响应形状，`spec/10` §10.8 补审计 reason 闭集/告警文本/兼容边界，
  `spec/11` §11.3 补 mode/容差/rate_limit 热重载句；新增 `examples/workflows/webhook-hmac.yaml`（占位无 secret）；
  提案 §5 销账并新增 §5.1 实现偏差记录，README 索引与 CHANGELOG（PR #1241）同步，并清理 #1028 合并遗留的
  CHANGELOG diff3 标记行。验证：示例 Parser/Validator/classify 得 `errors=[]`/`Loaded`；`check_docs` FAIL 0
  WARN 64；`verify docs`/anchors 通过；credential 近似扫描 hits=0。未改 `src/` 与契约裁决。

### M12.2-WP5 独立验收：E1–E16 验收、故障注入与 M12 门禁增补（1.5–2 pd，1030）

- 目标：对 M12.2 全链做独立验收，证据并入 `m12-gate.md`，未实测项如实标注。
- 范围：隔离实例按契约 §6 复跑 E1–E16；故障注入（vault 不可读、secret 缺失/轮换竞态、时间戳边界、
  重载与请求并发、桶满恢复、超限体/容量满）；对照组（无 security 的 hook、mode none Bearer、未知 hook、
  1 MiB 413、容量 429、duplicate、`metrics.scheduling`、workflow 写命令与 DSL 解析）；标准四条 +
  `check_docs` FAIL=0 + verify docs/anchors + 三平台 CI；`m12-gate.md` M12.2 段与未验证项清单。
- 交付物：验收记录、`m12-gate.md` M12.2 段、未验证项清单、发布检查清单。
- 依赖：M12.2-WP4。
- 验收：契约 §6 每条有证据或标注未验证；任一「hmac 不带 Bearer 仍被 401」「验签失败进入 admission」
  「缺 Idempotency-Key 仍受理」「rotate 后旧 secret 仍可验签」「per-hook 限流串扰」「无 security 的 hook 行为变化」
  复现判 No-Go。
- 验收记录（2026-12-25，#1030）：新增 `spec/support/m12_2_acceptance_support.cr` 与
  `spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr`（10 例）、
  `spec/acceptance/m12_2_webhook_fault_acceptance_spec.cr`（6 例），以临时目录/SQLite、回环 HTTP、真实 Gateway/
  vault/CLI/IPC client 独立复跑 E1–E16、故障注入与对照组；六条 No-Go 均未复现。证据并入
  [m12-gate.md](../../review/m12-gate.md) §7；未验证：真实 TLS 反代/公网暴露、多实例共享 vault、真实高流量分布
  与时钟漂移、多进程强杀、macOS 腿；默认 scheduling `max_pending_bytes=262144` 使合法 1 MiB 请求在 admission
  处回 429 capacity_exceeded（>1 MiB 仍 413）的既有边界已如实记录。未修产品源码；独立 Verifier/Maintainer 待做。

## 4. DAG 与开工三闸

```text
#1026（WP1）→ #1027（WP2）→ #1028（WP3）→ #1029（WP4）→ #1030（WP5，v0.10.0 发版）
无跨期边
```

- 所有边使用 GitHub 原生 `blocked_by`；正文依赖节只作人读核对，Automation 不写 depends_on。
- 五包均挂期子卡 #1025，期子卡挂 Proposal #1003；父卡只聚合，不能替代依赖边。
- 无跨期前置；`security` 与 `Admin::HTTP::Server` 的改动不影响 M12 主期 MCP 的契约（§9）。主线
  M12 主期三包先行，M12.2 随后；挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。
- 各包同改 `src/orchestration/dsl/`、`src/platform/cli/` 或 `src/admin/http/`：按 order 串行，不并行改同一批文件。
- 对 M12 主期 WBS 的接口：本子期只最终消费 `/hooks/` 分支和 DSL 装载；若主期调整 `Admin::HTTP::Server` 的
  装配方式，WP2 以主期落地后的签名/钩子为准，不要求主期改契约。

## 5. 期级门禁与发版

- 五包验收逐项进入 `m12-gate.md` 的 M12.2 段，契约 §6 每项须映射到具体证据。
- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；
  另跑 `ruby tools/check_docs.rb` FAIL=0 与 verify docs/anchors；三平台 CI。
- 任一「hmac 不带 Bearer 仍被 401」「验签失败进入 admission」「缺 Idempotency-Key 仍受理」
  「rotate 后旧 secret 仍可验签」「per-hook 限流串扰」「无 security 的 hook 行为变化」复现判 No-Go。
- v0.10.0 使用 manual minor；M12 清零（含 M12.2 五包）后发布并完成三平台资产、sha256 与裸 ubuntu:24.04 容器冒烟。
- 发布说明注明行为面：无 security 的 hook 零变化；hmac 模式不再需要全局管理 token；security 段启用限流；
  secret 管理方式（CLI）与未实测项。

## 6. 风险

- **限流默认值**：5 rps / 10 burst 是落地值，不是流量测量；按 hook 配置。没 security 段就没有限流，不要误以为
  所有 webhook 都有桶（契约 §4.5）。
- **每请求读 vault**：`reload!`+get 代价与并发锁粒度需实测；rotate 与在途请求的线性化点是 secret 读取，
  不撤回已开始的请求。
- **HMAC 的原始字节口径**：HTTP 层不得重排/转码 body；实现与调用方要按同一 `timestamp + "." + raw body` 计算。
- **时钟漂移与公网反代**：时间窗合法请求可能因漂移被拒；代理不可信头不用于任何判断。
- **告警不是阻断**：非回环 + mode=none 仍可启动，只 warn；运维需要真改配置。
- **无 per-IP 防线**：Q4=A 只做 per-hook，公网入口需其他防护；本子期不加。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。
