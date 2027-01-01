# M12 门禁记录（mcp-client-wiring.md §6/§11；design.md §14 M12）

> 记录日期：2026-12-25。范围：M12 主期 WP1–WP3（#1016–#1018）与 M12.2 WP1–WP5（#1026–#1030）；M12.2 独立验收证据见 §7。
> 本文件是 Implementer 侧的自动化证据汇编草稿，**不是独立 Verifier 终验结论**；独立 Verifier 与 Maintainer Go/No-Go 待做。
> 行版：M12 主期 `feat/1018`（base `8a4e90fda003c4211d39a216f5a6d56e17cccd45`）；M12.2 `feat/1030`（base `0135e2bd8e9ae110603c0383b991b573c6b4d348`，2026-12-25 Windows lane 实测）。
> M12 主期 WP3 通过只代表主期收口；v0.10.0 还须 M12.2 独立验收通过、M12 其余子期清零与独立 Verifier 终验。**本卡不宣称 M12 已完成，不打 v0.10.0 tag。**
> 声明：本地 fake stdio/环回 HTTP server、mock admin HTTP、临时目录、脚本化 HTTP 与固定测试 secret 只证明协议/治理/展示/安全链，不代表真实外部 MCP 服务、真实 OAuth 授权、真实 TLS 反代/公网部署、真实高流量或真实时钟漂移已验证。

## 1. 交付一览（M12 主期）

| 工作包 | issue | PR | 状态 / 内容 |
|---|---|---|---|
| WP1 Client 配置模型 | #1016 | #1227（前序） | `mcp.servers`、双 transport 静态校验、`mcp/<server>/<alias>` token_ref、失败原子性；前序已合入，本卡回归复核 |
| WP2 Client 监督与生产装配 | #1017 | #1230（前序） | Manager/RuntimeSnapshot/双 transport/目录桥接/default-deny/generation/有界调用记录；前序交付待独立验收，本卡回归复核 |
| WP3 只读管理面与验收 | #1018 | [主仓 PR #1234](https://github.com/ShiningRay/sebas/pull/1234) + [sebas-web PR #25](https://github.com/ShiningRay/sebas-web/pull/25) | 四只读命令 IPC/HTTP/CLI、Gateway 注入、sebas-web `/mcp` 只读视图与 Coverage wired、§10 文档/示例/CHANGELOG、E1–E16 本地证据 |

主仓 WP3 新增/改动摘要：`src/admin/service/mcp_view.cr`（四命令单点实现）、`src/admin/service/command_handlers/mcp_read.cr`（四条 GET，默认 token）、`src/platform/cli/gateway_mcp_admin.cr`（注入当前 `@mcp_runtime`）、`src/platform/cli/mcp_servers_command.cr`（`sebas mcp servers list|get`）、`examples/mcp/client.example.yaml` 与 README、spec 09/10/11/13/14、WBS、两份提案回写与 CHANGELOG。未改 `src/mcp/`、Server Facade、既有关闭写侧或配置字段。

## 2. 门禁执行记录（本机 Windows lane，2026-12-25）

| 门禁 | 命令 | 结果 |
|---|---|---|
| 格式 | `crystal tool format --check` | exit 0 |
| 定向测试 | 新 4 个 spec 文件 + manifest + 既有 MCP/Gateway/CLI 回归（13 文件） | 64 examples, 0 failures, 0 errors, 0 pending（16.19s） |
| 全量测试 | `crystal spec`（Windows 本机 lane） | 3432 examples, 0 failures, 0 errors, 10 pending（5:04；本机 Windows lane 全部通过） |
| Lint | `./bin/ameba.exe`（首次自建 `bin/ameba.exe`） | 971 inspected, 0 failures |
| 释放构建 | `crystal build --release -o bin/sebas.exe src/main.cr` | exit 0；202.5s；产物 25,892,608 字节；`bin/sebas.exe version` → `sebas 0.8.0 (8a4e90fda003)`（base commit + 本卡未提交改动） |
| 文档检查 | `ruby tools/check_docs.rb` | 检查 219 个 Markdown 文件：FAIL 0，WARN 64（与既有基线一致，无新增；本卡文档均在限额内） |
| 文档/锚核验 | `verify docs` / `anchors_extract` + `verify anchors` | `verify docs` conclusion=通过（0 blocker / 0 must_fix / 0 unverified）；anchors 157 条锚点、跳过 70 条外部引用，conclusion=通过 |
| sebas-web | `pnpm install --frozen-lockfile` / `pnpm lint` / `pnpm build` | 全部 exit 0（lint 0 errors，仅仓库既有 warnings）；PR #25 |
| Web 浏览器 smoke | Headless Edge 159 + CDP 加载生产 dist + mock admin HTTP | 四态 DOM 断言通过；`forms=0`；唯一 button 为语言切换 `EN`；MCP 仅 `GET /api/v1/mcp.servers.list`、`GET /api/v1/mcp.bridge.tools.list`，无 `mcp.tools.*` 或跨域请求 |
| 主仓 PR CI | run `51698045849`（`changes/docs/verify/ameba/spec/e2e`）与 `51698043139`（verify PR） | 全绿：`changes`、`docs`、`verify`、`ameba`（1m11s）、`e2e static`、`spec / ubuntu-latest`（8m28s）、`spec / windows-latest`（10m50s）均 pass；`verifier`/`final-verdict` pass；`publish verdict`/`release build` 按既有口径 skipped（本机 release 已实测） |

全量 spec 的既有基线结果以本机输出为准；未运行 macOS lane（CI 自 2026-12-22 起暂停 macOS 腿）。

## 3. 契约 §11 E1–E16 逐项对照

| 条目 | 证据（可复跑） | 结论 / 边界 |
|---|---|---|
| E1 配置 | `spec/platform/config/mcp_client_config_spec.cr`（未知键/类型/预算/transport/stdio env 白名单/HTTP URL/auth/token_ref 正负例）；`spec/mcp/client_token_ref_spec.cr`；`spec/admin/mcp_view_spec.cr` 末例通过 `Loader.from_content` 装载 `examples/mcp/client.example.yaml`（stdio + streamable-http、`default-deny`、显式 allow、无秘密） | 本地通过；真实外部配置值未验 |
| E2 原子性 | WP1 配置失败保旧；`spec/platform/cli/gateway_mcp_client_spec.cr` 热更新拒绝/回滚；`spec/platform/cli/gateway_mcp_admin_spec.cr` reload 删除 server 后当前 generation 2 视图中消失 | 本地通过 |
| E3 stdio 全链 | `spec/mcp/manager_spec.cr`（fake stdio 启动→discover→tools/resources/prompts→call→stop）；`spec/platform/cli/gateway_mcp_client_spec.cr`（Gateway+Face/Executor 调用）；`spec/platform/cli/gateway_mcp_admin_spec.cr`（真实 Gateway 启动 fake stdio 后 HTTP/CLI 读取） | 本地 fake server 通过；不代表真实外部服务 |
| E4 HTTP 全链 | `spec/mcp/client_auth_http_spec.cr`（环回测试 factory、OAuth bound ref/401 刷新一次/失败 degraded/不无鉴权重试）；`spec/mcp/destination_guard_spec.cr`；`spec/mcp/manager_spec.cr` HTTP 分支 | 本地环回通过；真实 HTTPS/OAuth 服务未验 |
| E5 default-deny | `spec/tools/face_mcp_spec.cr`（`*` 不放行 MCP、精确 allow 才投影）；`spec/orchestration/mcp_workflow_spec.cr` 与 `spec/platform/cli/gateway_mcp_client_spec.cr`（按 `workflow.agent` 重查，未授权零远端请求）；`spec/admin/mcp_admin_transport_spec.cr` 保护 `mcp.tools.*` 边界 | 本地通过 |
| E6 冲突隔离 | `spec/mcp/bridge_spec.cr`（逐条 outcome/naming/conflict）；`spec/mcp/manager_spec.cr` dirty（后续合法 `good`/`after` 仍注册，错误有界）；`spec/admin/mcp_view_spec.cr` dirty 与 reserved 冲突（`mcp.servers.get.discovery_errors` 含 `tool name conflict`，bridge 表隐藏项 `visible=false`/`excluded_reason=conflict`，大描述不入管理面） | 本地通过 |
| E7 监督与目录 | `spec/mcp/manager_spec.cr`（catalog 分页 cursor/ttlMs/cacheScope、ttl 到期重发现不复活旧目录、`list_changed` 后新 Catalog、degraded 隔离）；`spec/mcp/resource_prompt_spec.cr`（scope fail-closed 与通用工具）；`spec/mcp/client_auth_http_spec.cr`（HTTP 握手/停止） | 本地通过；真实远端目录行为未验 |
| E8 热更新 | `spec/mcp/runtime_snapshot_spec.cr`（prepare/commit/seal/drain）；`spec/platform/cli/gateway_mcp_client_spec.cr`（删除/新增 generation、旧在途身份）；`spec/platform/cli/gateway_mcp_admin_spec.cr`（reload 后 HTTP/CLI 读新 generation，旧删除 server 404） | 本地通过 |
| E9 drain/回收 | `spec/mcp/runtime_snapshot_spec.cr`、`spec/mcp/manager_spec.cr` 与 `spec/platform/cli/gateway_mcp_client_spec.cr`（shutdown/删除有界 drain 与 stop；Windows Job/ProcessRegistry 注入）；`spec/platform/cli/gateway_mcp_admin_spec.cr` shutdown | Windows 本地通过；POSIX 进程树/父死联动未本机实测（CI ubuntu 待 PR） |
| E10 SSRF | `spec/platform/config/mcp_client_config_spec.cr` 与 `spec/mcp/destination_guard_spec.cr`（userinfo/fragment/非 HTTPS/回环私网链路本地保留/CGNAT/IPv6 范围/DNS 变化/重定向，实际 dial 用通过校验地址）；`spec/mcp/client_auth_http_spec.cr` | 本地静态+环回通过；公网 DNS/真实网络未验 |
| E11 治理 | `spec/orchestration/mcp_workflow_spec.cr`（未授权零调用、有效 ledger/approvals/独立 request_id）；`spec/mcp/manager_spec.cr`（busy/并发预算、L3/风险默认、调用摘要）；`spec/tools/face_mcp_spec.cr`；既有 `spec/tools/executor_spec.cr` 审批/台账/预算回归 | 本地通过；真实外部副作用不重放声明仍按未验外部服务 |
| E12 IPC/CLI | `spec/admin/mcp_view_spec.cr`（6 例：未装配 501、空配置、安全配置摘要/错误、桥接冲突、calls 摘要、示例装载、dirty）；`spec/admin/mcp_admin_transport_spec.cr`（2 例：IPC/HTTP 四命令同 JSON、401/404/400 一致、`mcp.tools.list` Facade 对照不变、degraded 字段 null）；`spec/platform/cli/mcp_servers_command_spec.cr`（2 例：人读渲染/未知→not_found/未连接→unavailable/缺字段 unknown）；`spec/platform/cli/gateway_mcp_admin_spec.cr`（Gateway 真实注入 + CLI 同源）；既有 `spec/mcp/manager_spec.cr` 调用记录有界/request_id 唯一；CLI 既有 `spec/platform/cli/mcp_token_command_spec.cr` 回归 | 本地通过（定向 64 例 0 失败）；真实外部调用记录未验 |
| E13 Web | sebas-web PR #25：`/mcp` 由 NotWiredPage 改为 `McpPage` 只读视图；Coverage MCP 行转 `token`（wired）；Headless Edge 四态（normal/degraded/empty/unavailable）DOM 断言通过 + Coverage 行核对（显示只读命令与「只读视图；写侧另案」，无「提案态」），无写表单/启停按钮（唯一 button 为既有语言切换）；浏览器仅同源 GET `/api/v1/*` 管理 HTTP；源码无 IPC/SQLite/外部 MCP server 访问 | 四态本地浏览器（mock admin HTTP）验证通过；真实 gateway 浏览器联调、Firefox/Safari/mobile 与生产嵌入未实测 |
| E14 安全 | `spec/admin/mcp_view_spec.cr` 断言 `config` 不含 env/命令/URL/token_ref/client_id、错误/大描述有界、calls 摘要不含 `pong:echo`；`spec/admin/mcp_admin_transport_spec.cr` HTTP/CLI 响应不含 token/命令；`spec/platform/cli/gateway_mcp_admin_spec.cr` 响应不含 `SEBAS_HTTP_TOKEN`/fake 命令；既有 WP2 脱敏测试；Web 页面不回显凭据/不展示 config 原文；四命令无 transcript/台账/日志写入 | 本地 fake 数据通过；真实外部敏感响应/真实 OAuth 秘密未实测 |
| E15 三平台 | 本地 Windows lane：format、全量 spec、ameba、release build（见 §2）；PR CI：ubuntu-latest 8m28s pass、windows-latest 10m50s pass（macOS 腿暂停）；Windows Job 由既有 process tree specs + E9 用例覆盖 | Windows/Ubuntu CI 通过；macOS 与 POSIX 进程树未验 |
| E16 文档 | 已同步 `spec/09`（四条 GET/77 基线/边界/错误/CLI/Web）、`spec/10` §10.7（default-deny/SSRF/凭据/进程/只读管理面）、`spec/11`（只读快照随 generation）、`spec/13`（mcp_view/command handler/gateway_mcp_admin）、`spec/14`（WP3 进度与未完成声明）、`examples/mcp/README.md` + `client.example.yaml`、`mcp-protocol-support.md` §12、`mcp-client-wiring.md` §14、WBS/示例 README/CHANGELOG；`check_docs` 与 `verify docs/anchors` 结果见 §2 | 本地通过（见 §2 数字）；真实外部服务未验 |

## 4. WP3 验收细项（E12–E14 重点）

- **只读与边界**：四条命令均为 `GET /api/v1/<name>`，默认 token 认证；无 token HTTP 401、IPC hello 无 token 认证拒绝；未注入 `McpView` 或 runtime 缺失回 `501 unavailable`；空配置为 `200 {servers: [], generation}`；未知 `server_id`/`request_id` 为 `404 not_found`，缺/空/非字符串为 `400`。既有 `mcp.tools.list` / `mcp.tools.call` 仍是 IPC Server Facade 专有帧，不在 `Commands::REGISTRY`，HTTP 不暴露。
- **安全配置白名单**：`config` 仅输出 `transport/enabled/tool_policy/timeout_ms/max_concurrent_calls/max_response_bytes/idle_timeout_ms/auth{mode,scopes}`；不含 `env`、命令/args、URL、`token_ref`、`client_id`。schema 摘要仅 type/properties 名单/required/字节数/sha256，不返回完整描述或正文。
- **可见性/排除原因**：`mcp.bridge.tools.list` 当前列 bridge 投影可见工具（`kind=remote|generic`），并以 `visible=false` + `excluded_reason`（`conflict`/`naming`/`invalid_schema`/`duplicate`）表达隐藏项；MCP 仍需 Agent `tools.allow` 精确全名（default-deny），视图不替代授权。
- **调用记录**：`mcp.calls.get` 只读 Manager 当前有界内存记录（默认最近 1000 条）；请求 id 由 Manager 生成，与 JSON-RPC 局部 id 隔离；摘要仅 category/bytes/digest/truncated，不含完整正文/token/env。重启/换 generation 后旧记录不可见（当前快照语义）。
- **空/degraded/unavailable 区分**：空配置、501 unavailable、degraded（state + last_error + 可选发现错误）、字段 null 与非法参数分别表达；CLI 对缺失显示 `unknown` 而非 0；Web 不把缺失值渲染成 0/healthy。
- **CLI**：`sebas mcp servers list|get <server_id>` 经发现文件使用既有 `Admin::TUI::Client` 调共享服务；缺失 discovery 报 `unavailable: gateway not running...` 并 exit 1；服务错误（如 `not_found`）经 stderr `error: ...` exit 1；成功 human-readable 输出 stdout；不读 SQLite、不打印配置凭据/env。`serve`/`token` 命令路径未改。

## 5. 未验证项（不得用本地证据冒充已验）

1. 真实外部 MCP server 兼容性（stdio 之外的第三方 SDK/服务语义、真实 `2026-07-28` 与旧版服务、真实分页/cursor/ttl/cacheScope/list_changed 行为）。
2. 真实 OAuth 2.1 授权码/设备码/PKCE、issuer/resource 校验、真实 token 刷新、401 刷新失败等外部授权链。
3. 公网部署、真实 DNS/网络 SSRF/重定向/rebinding、编译/生产网络策略（本地只用静态与环回测试）。
4. sebas-web 与真实运行 gateway 的浏览器联调、生产静态嵌入/同源部署、Firefox/Safari/移动端；当前 E13 只用 mock admin HTTP 驱动生产构建。
5. macOS 腿（CI 暂停）、POSIX 进程组/POSIX 父死联动、真实高并发/资源耗尽。
6. 真实模型/渠道/外部日历等既有 M12 邻接项不在本卡范围；M12.2-WP5 #1030 与其余 M12.2 包尚未完成。

## 6. No-Go 红线复核

- 「MCP 因 allow 通配符默认可见」：未复现；`face_mcp_spec` / `mcp_workflow_spec` / `gateway_mcp_client_spec` 均验证 `"*"` 不放行 MCP，未授权 workflow 零远端请求。
- 「token/env 秘密进入日志/回执/快照/调用记录」：本地用例断言 config 白名单、错误/描述有界脱敏、calls 摘要无正文，Web/CLI 输出无凭据；真实外部秘密未验（见 §5）。
- 「首条撞名中断后续合法条目」：未复现；dirty 用例中 `good`/`after` 继续可见，错误逐条记录且有界。
- 「删除后新调用仍进入旧 generation」：未复现；reload 用例验证 generation+1、旧代 seal、新视图删除即消失。
- 「Web 绕过共享服务直读存储」：未复现；页面仅 `apiAuth` GET admin HTTP；无 SQLite/IPC/外部 MCP 直连代码，无写入口。

## 7. M12.2-WP5 webhook 公网暴露安全加固验收段（#1030，2026-12-25，Implementer 自动化证据汇编）

> 期：M12 · v0.10.0；子期 M12.2；契约：[webhook-ingress-security.md](../proposals/webhook-ingress-security.md) §4–§6。
> **执行与验收分离**：本段是 Implementer 侧隔离实例验收证据汇编（新增验收 spec + 既有 spec + 门禁），不是独立 Verifier 终验结论；独立 Verifier 与 Maintainer Go/No-Go 待做，v0.10.0 发版裁决归 Maintainer。
> 行版：`feat/1030`，base `0135e2bd8e9ae110603c0383b991b573c6b4d348`；范围 WP1–WP5（#1026–#1030；PR #1236/#1237/#1238/#1241/本 PR），验收只新增 `spec/` 与文档，未改产品源码与契约裁决。
> 包：WP1 #1026 PR #1236；WP2 #1027 PR #1237；WP3 #1028 PR #1238；WP4 #1029 PR #1241；WP5 #1030 本 PR。

### 7.1 环境与验收结果

- 夹具：`spec/support/m12_2_acceptance_support.cr`（隔离临时目录、临时 SQLite、回环 HTTP、真实 Gateway/vault/CLI、真实 IPC `Admin::TUI::Client`、`Log` 捕获、schema/ledger 查询；沿用 `-Wl,--no-export-dynamic` Linux 链接注解）；验收 spec：`spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr`（10 例，E1–E16）与 `spec/acceptance/m12_2_webhook_fault_acceptance_spec.cr`（6 例，故障注入/快照 seam）。
- 验收命令（本机 Windows lane）：
  - `crystal spec spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr spec/acceptance/m12_2_webhook_fault_acceptance_spec.cr` → **16 examples, 0 failures, 0 errors, 0 pending**（10.47s；e2e 10 例 + fault 6 例；已含 debounce 批次 drain 与夹具隔离）。
  - 定向 12 文件（上述 2 个新验收 + `trigger_security_spec.cr`/`workflow_write_spec.cr`/`hooks_secret_command_spec.cr`/`hook_hmac_spec.cr`/`hook_hmac_http_spec.cr`/`hook_observability_spec.cr`/`hooks_hmac_e2e_spec.cr`/`hooks_e2e_spec.cr`/`commands_manifest_spec.cr`/`scheduling_admin_spec.cr`）→ **110 examples, 0 failures, 0 errors, 0 pending**（17.0s）。
  - 全量 `crystal spec` → **3525 examples, 0 failures, 0 errors, 11 pending**（6:17 minutes；本机 Windows lane 最终 head；11 pending 为既有真机/Windows 条件跳过；两平台 CI 见 §7.3）。

### 7.2 契约 §6 E1–E16 验收口径对照

| 条目 | 证据（可复跑） | 结论 / 边界 |
|---|---|---|
| E1 无 security 行为不变 | 验收 E1：正确 Bearer 202、缺/错 Bearer 401、未知 hook 无 Bearer 401/有 Bearer 404、>1 MiB 413、缺 Idempotency-Key 随机 `webhook:legacy:recv-*`、容量 429、duplicate；20 次高频 legacy 全 202 无新增 429；定向 `hooks_e2e_spec.cr`/`workflow_write_spec.cr` 对照 | 实测通过 |
| E2 解析与校验 | 验收 E2：合法 none/hmac/容差边界 1/3600/rate_limit 覆盖通过；无效 mode、非整数/越界容差、非正/0 rps/burst、未知键、非 mapping、非 webhook、`mode:none` 显式容差 13 类经 Parser 拒并定位 `workflow.<id>.trigger.security.<field>`；纯 Validator 同错误路径；`classify` 为 ParseError；`workflows.update` 400 且旧注册保留；`trigger_security_spec.cr` 同源 | 实测通过 |
| E3 CLI | 验收 E3：经 `HooksCommand.run` 实测 set 新建、重复 set 拒、空 stdin 拒、rotate 缺/空值拒、rotate 覆盖、斜杠名 key `hooks/team/ops/secret`、delete 幂等；stdout/stderr/日志捕获/vault 文件均无明文 secret；release 二进制 CLI smoke 见 §7.3 | 实测通过（本机） |
| E4 hmac 正向/拒签 | 验收 E4/E8：正确头+key、无 Bearer、全局 token 未配→202；陈旧 Authorization 被忽略仍 202；改 body/改 timestamp/错 secret/缺 secret/畸形头→401 统一 `unauthorized`，拒绝后 `intent_status` 为 nil 不进 admission；`hook_hmac_spec.cr` 独立向量 | 实测通过 |
| E5 时间窗 | 验收 E4/E5：缺/畸形头（空格、符号、非数字、小数、签名形态/大写）→401；±30s 内 202、±90s 外 401；容差 60→120 下一次请求生效（旧 90s 由 401→202、130s 仍 401）；固定时钟原语 ±300s 相等通过、±301s 拒绝；故障 spec 同边界与错误 reason | 实测通过 |
| E6 Idempotency-Key | 验收 E6：hmac 缺/仅空白 key→400 `idempotency key required` 且 intents 为空；带 key→202 accepted；同 key 重放/换 body 重签均 202 duplicate 且同 event_id，仅 1 条 intent | 实测通过 |
| E7 Q7 | 验收 E4/E7：全局管理 token 未配置、无 Authorization 的 hmac 签名请求→202；mode none/无 security 在 token 未配时无论是否带 Bearer 一律 401；token 配好后 mode none/legacy 正确 Bearer→202 | 实测通过 |
| E8 secret 缺失/读取失败 | 验收 E6/E8：无 secret hmac→401，审计 `secret_unavailable`，无 admission；CLI set 后无重启下一签名请求→202；故障 E1：vault 内容损坏/文件缺失→401 fail-closed，恢复后无重启→202 | 实测通过（文件损坏/缺失模拟；OS 权限/密钥环故障未验） |
| E9 rotate | 验收 E9：CLI rotate 后旧 secret 下一请求 401（审计 invalid_signature）、新 secret→202，无重启；3 并发新 secret 全 202；故障 E2：4 并发请求与 old→mid→final 轮换竞态仅出现 202/401、无崩溃/半更新，终态 old/mid 401、final 202 | 实测通过 |
| E10 限流 | 验收 E10：默认值 metrics 为 5.0/10 且 10 连发均 202；自定义 batch 2 两发后第 3 发 429 精确体；隔离 hook 不受串扰；2 次错签 401 后仍可用满 2 令牌；rps 0.5/burst 1 回填 2.1s 后恢复；重载重建桶；无 security 12 连发全 202；故障 E5 回填/容量对照 | 实测通过 |
| E11 暴露告警 | 验收 E11：bind `0.0.0.0` + mode none/legacy 启动告警 hook_count=2 hooks=legacy,none-sec；mode none→hmac 后重载仍告警 legacy；legacy→hmac 后无告警；none 回退重载告警；回环 127.0.0.1 与全 hmac 非回环均不告警 | 实测通过（本机 0.0.0.0 监听） |
| E12 metrics.hooks | 验收 E12：HTTP 无/错 token 401、正确 token 200；按 hook 排序返回 mode/rate_limit/八计数且逐项断言（hmac requests9/accepted4/duplicate1/auth1/missing1/rate1/payload1、cap、legacy rate_limit null）；HTTP 重复 GET 同形；IPC `Admin::TUI::Client` 实连返回与 HTTP 完全相等；重复读不改计数/不耗令牌；重启后全部计数清零；`metrics.scheduling` 200 对照 | 实测通过（本机回环 HTTP/IPC） |
| E13 审计 | 验收 E12/E13：`invalid_signature`/`missing_idempotency_key`/`payload_too_large`/`rate_limited`/`capacity_exceeded`/`secret_unavailable` 各精确一条 `audit:` warn；日志无 body marker/secret/Authorization；legacy 413 无 audit；拒绝路径 `intent_status` nil、schema 表集合与 ledger 行数不变 | 实测通过 |
| E14 热重载 | 验收 E4/E5 容差 60→120 下一请求生效、非法更新 400 保旧；故障 E4：4 并发请求（2 worker×2）与 4 次 mode/容差/限流更新并发全部 202、更新 200，非法容差更新 400 后旧注册仍可服务；故障 E6 seam 实测每请求 policy resolver 仅调用 1 次且原样传给 verifier | 实测通过（快照以 seam + 并发证据） |
| E15 路由 | 验收 E2 非 webhook 声明 security 拒；E1 未知 hook 无 Bearer 401、有 Bearer 404；E1 legacy/mode none 无 Bearer + >1 MiB 返回 401（先 Bearer 后 413）与带 Bearer >1 MiB 413；E4 hmac 坏头 + >1 MiB 返回 401（先头形态后限读）；mode none 既有 401/413 顺序不变 | 实测通过 |
| E16 文档 | 验收 E16 断言 spec 07/09/10/11 关键契约句、可装载示例 `webhook-hmac.yaml`（Parser/Validator/classify=Loaded，hmac/300/5.0/10）、`m12-gate.md` 与 CHANGELOG 同步；实际 docs 门禁见 §7.3 | 实测通过；见 §7.3 |

### 7.3 故障注入、对照组与门禁

- 故障注入（`m12_2_webhook_fault_acceptance_spec.cr` 6 例）：vault 损坏/缺失 fail-closed 401 `secret_unavailable` 且恢复即 202；缺失 secret 与 CLI set 无重启生效（验收 E6/E8）；4 并发请求对 old→mid→final 轮换竞态仅 202/401、无崩溃/半更新；固定时钟 ±tolerance 边界与错误 reason；请求与 mode/容差/限流重载并发全 202、非法重载 400 保留旧注册；桶满/回填/重载重建；>1 MiB 413、容量 batch 429、legacy 无审计；每请求 policy 解析一次 seam。
- 对照组：无 security legacy 20 连发全 202、随机 event id/capacity/duplicate 保持（验收 E1）；mode none Bearer 与未知 hook 401/404（E1/E7/E15）；`metrics.scheduling` 200 形状不变（E12）；workflow 写命令/DSL 解析（验收 E2 + 定向 `workflow_write_spec`/`trigger_security_spec`）；既有 WP1–WP3 实现 spec 全部纳入定向并通过，未替代实现自测。
- 验收夹具收尾（Windows CI 稳定性修复）：验收 Gateway 配置去除无关 email 通道，日志捕获收窄到 `sebas.gateway`；cap/legacy-cap 的 debounce 批次改为 1s 短窗并在 `gateway.shutdown` 前等待批处理完成（drain），避免遗留后台 worker/定时器在后续 spec 中触发异常终止；`M122Acc.cleanup` 做临时目录删除 + `Fiber.yield` + `GC.collect`。本机纤维探针确认收尾后无遗留命名 `sebas-*` worker/supervisor fiber，全量 `crystal spec` 最终 3525 examples 0 failures 0 errors。
- 可留观察（既有行为，不阻断、未改源码）：1 MiB 是 HTTP 限读上限；默认调度 `max_pending_bytes=262144`，因此合法 ≤1 MiB 但 >256 KiB 的 body 在 admission 处回 429 `capacity exceeded` 而非 413/202（>1 MiB 仍 413）；本卡如实记录，未改实现；如产品要求 ≤1 MiB 全受理需另开卡调整 workflow batch/调度策略或澄清契约。
- 文档与门禁：`ruby tools/check_docs.rb` → **检查 219 个 Markdown 文件：FAIL 0，WARN 64**（与基线一致，无新增；m12-gate/WBS 均在限额内）；改动文档 `verify docs`（`m12-gate.md`、WBS、`gates.md`）→ **ok=true**（0 blocker / 0 must_fix / 0 acceptable / 0 unverified；CHANGELOG 为固定件，按 PR marker/verify merge 口径）；`anchors_extract` + `verify anchors` → **156 条锚点、跳过 71 条外部引用，ok=true**；`crystal tool format --check` → exit 0；ameba → **1006 inspected, 0 failures**；release build `crystal build --release -o bin/sebas_m122.exe src/main.cr` → exit 0（234.3s、26,217,669 bytes、3 条既有弃用告警），`bin/sebas_m122.exe version` → `sebas 0.8.0 (b8551d73e541)`；release 二进制 CLI smoke（独立 `SEBAS_HOME` 临时目录）：`hooks secret set|rotate|delete github` 均 exit 0，stdout 分别为 `ok: hooks secret set/rotate/delete github`、无明文 secret 回显、临时 `data/secrets.vault` 已创建。
- PR CI：**全绿**（run `51774626462` / verdict `51774626337`，head `f18f74e2`：`changes/docs/verify/e2e static/ameba/spec ubuntu/spec windows/verifier/final-verdict` 全 pass；Ubuntu spec 8m58s、Windows spec 10m53s；`publish verdict` 与 `release build` 按既有策略 skipping；最终文档头 CI 见 PR checks）； 按仓库政策 macOS 腿暂停（2026-12-22 起），release build 在 PR CI skipped 由本机实测补证。

### 7.4 No-Go 红线复核（六条）

| # | 红线 | 结论 | 证据 |
|---|---|---|---|
| 1 | hmac 不带 Bearer 仍被 401 | 未复现 | 验收 E4/E7：全局 token 未配、无 Authorization 的合法签名请求 202；mode none/legacy 仍 401 |
| 2 | 验签失败进入 admission | 未复现 | 验收 E4/E5/E8/E9：篡改 body、错 secret、越窗、畸形头后 `intent_status` 为 nil、无 event；故障 vault 损坏/缺失同样不 admission |
| 3 | 缺 Idempotency-Key 仍受理 | 未复现 | 验收 E6：缺/空白 key 400 且 intents 为空；带 key 才 202 |
| 4 | rotate 后旧 secret 仍可验签 | 未复现 | 验收 E9 与故障 E2：rotate 后下一请求旧 secret 401、新 secret 202；竞态终态仅新 secret 202 |
| 5 | per-hook 限流串扰 | 未复现 | 验收 E10：limited 429 时 isolated 仍 202；错签不扣令牌；重载重建桶；故障回填恢复 |
| 6 | 无 security 的 hook 行为变化 | 未复现 | 验收 E1/E10/E12/E13：Bearer/401/404/413/随机 event_id/容量/duplicate/高频全 202；metrics rate_limit null；legacy 无新增审计；指标计数只读新增 |

### 7.5 未验证/限制（诚实记录）

- 真实 TLS 反代/公网暴露、真实外部调用方 HMAC 签名联调未实测；本地只用环回 HTTP 与脚本化请求。
- 多实例共享 vault、真实高流量分布/压测、真实时钟漂移/NTP、OS 级多进程强杀与崩溃窗口未实测；验收只用单进程、临时 vault 文件、固定 secret、脚本化并发与固定时钟原语。
- 真实渠道/外部模型、macOS 腿（CI 暂停）、POSIX 极端进程语义未在本机实测；Linux 由两平台 CI 覆盖（PR CI 见 §7.3）。
- vault 不可读用文件损坏/删除模拟，未覆盖 OS 权限拒绝、平台密钥环不可用；1 MiB 边界见 §7.3 可留观察；HTTP 精确边界用原语固定时钟 + HTTP 近/远边界证据组合，非真实时钟边界全量注入。

### 7.6 发版口径与检查清单（M12.2 / v0.10.0）

- [x] M12.2 WP1–WP4 已合入（PR #1236/#1237/#1238/#1241）；WP5 #1030 本 PR 提交验收夹具/spec、m12-gate §7、WBS/gates 回写与 CHANGELOG；未改 `src/` 与提案裁决。
- [x] 契约 §6 E1–E16 逐项有证据或明确标注未验证/限制；六条 No-Go 红线均未复现；故障注入与对照组已跑（§7.2–§7.4）。
- [x] 本地验收 spec 16 例（10.47s）、定向 110 例（17.0s）通过；全量 spec 3525 examples 0 failures 0 errors 11 pending（6:17）、format/ameba/release 与 docs 门禁见 §7.1/§7.3。
- [x] PR CI 必检全绿（run `51774626462` / `51774626337`，head `f18f74e2`；见 §7.3 与 PR checks）。
- [ ] 独立 Verifier 终验与 Maintainer Go/No-Go；M12 其余子期（M12.3–M12.10）清零；v0.10.0 tag 按 release 流程。
- [ ] 发版说明披露未验证项（真实 TLS/外部调用方/多实例 vault/高流量/时钟漂移/1 MiB 调度边界等）；三平台资产（macOS 暂停期间两平台）、sha256 与裸 ubuntu:24.04 容器冒烟随发版执行。

### 7.7 判定

M12.2 WP1–WP4 已合入，WP5 隔离实例独立验收 16 例、定向 110 例通过，E1–E16 逐项有证据/边界，六条 No-Go 红线未复现，故障注入与对照组通过，未验证项与 1 MiB 调度边界如实登记；**本段是 Implementer 侧证据汇编，不替代独立 Verifier 终验，也不构成 Maintainer Go 裁决；v0.10.0 仍须 M12 清零与独立验收到位。**

## 8. 发布检查清单（v0.10.0 前）

- [x] M12 主期 WP1/WP2/WP3 代码与 §10 文档/示例/CHANGELOG 已交付；sebas-web PR #25 已开。
- [x] 本地 Windows：`format --check`、全量 `crystal spec`、`ameba`、`check_docs`、`verify docs/anchors`、release build 已执行（结果见 §2）。
- [x] 主仓 PR CI（ubuntu/windows spec、ameba、verify/docs/anchors、e2e static）全绿（run `51698045849` / `51698043139`；见 §2）。
- [ ] 独立 Verifier 终验（M12 主期与 M12.2 §7 E1–E16 逐项核验）；Maintainer Go/No-Go。
- [x] 未验证项如实登记（§5），不把 fake/环回/浏览器 mock 当作真实外部服务、公网或真机兼容性证据。
- [x] M12.2 WP1–WP4 已合入；WP5 #1030 验收夹具/spec、E1–E16、故障注入、六条 No-Go 与未验证项已并入 §7（未改产品源码）。
- [ ] M12.2 §7 通过独立 Verifier 终验、M12 其余子期清零；v0.10.0 发版前补两平台 CI 与 release 产物验证。
- [ ] 发版说明披露未验证项；v0.10.0 资产、sha256 与裸 ubuntu:24.04 容器冒烟按 release 流程执行。

## 8. M12.3-WP5 email 入站正文规范化验收段（#1042 / #1011，2026-12-25）

> Implementer 隔离实例证据（非独立 Verifier 终验/Go-No-Go）；逐项矩阵、故障注入、
> 未验证清单与发版检查清单见 [m12.3-acceptance.md](m12.3-acceptance.md)。
> 范围：已合入 WP1–WP4 #1038–#1041；WP5 #1042 本 PR 仅新增验收 spec/夹具与文档，未改 `src/`。

| 项 | 结论 | 证据摘要 |
|---|---|---|
| E1–E4 | 通过 | MIME 结构/CTE/charset/RFC2047；十类样本+负样本；m12.3-acceptance §2 |
| E5–E6 | 通过 | 16KiB/24KiB/64 附件；Gateway→Provider 十类样本不丢失；§2 |
| E7–E8 | 通过 | 默认关闭/热更新快照；落盘/索引/失败隔离/路径穿越；§2 §4 |
| E9–E10 | 通过 | message.raw 动作/隔离/前台排除/allow/台账；真实 store；§2 |
| E11 | 通过 | RFC822.SIZE 超限/缺失/恰好上限；不落原件/不建索引；§2 §4 |
| E12–E13 | 通过 | scrub 纵深；drops 普通/前台容量；提示一次/隔离；IPC/HTTP 鉴权；§2 |
| E14 | 通过 | 默认不落；受控路径/权限；跨会话/穿越/清理后拒绝；vault 隔离；§2 §4 |
| E15–E16 | 通过 | 标准四条/docs/anchors/CI 两平台见 §3；终验/Go-No-Go 待做 |

- 本地：验收+相关定向 63 examples 0 failures；全量 3628 examples 2 failures/2 errors（仅既有 Windows 基线 4 项）。
- 门禁：format/ameba 1041/check_docs/verify docs/anchors/release 见 acceptance §3；PR CI run 51839447594/ 51839447591 全绿（ubuntu 3633/windows 3628 全过）；独立 Verifier 终验与 v0.10.0 未做（acceptance §6–§8）。
- No-Go 七条本地均未复现；逐条证据见 m12.3-acceptance §7；未验证：真实 IMAP/真实语料/ Windows 发行包 charset 链/OS ACL/磁盘满/高并发/macOS 暂停；细节见 acceptance §6。

## 9. M12.4-WP5 独立验收段（#1052 / #1034，2026-12-25）
- E1 通过：新 Gateway.new(config) 直投 queued/admission；无手动 get_or_create/目录/SOUL。
- E2 通过：热增可投/热删拒投；registry-only/config-only unknown；admit 权威；无 sync 调用。
- E3 通过：max_hops/expect_reply/幂等/delivery_id/hop memo 不变；未知目标提示 agents.list。
- E4 通过：agents.list 顶层仅 agents，每项四字段/升序/空数组；无 model/persona/凭据/skills。
- E5 通过：Safe/Low/ReadOnly、tools.list、allow 裁剪/front desk 仅 session.read、admin 兼容。
- E6 通过：默认 allow prompt 含升序名册；allow 排除/front desk/空名册不注入；顺序不变。
- E7 通过：32 条/4 KiB/64 标量/tags 8 截断与净化；控制字符不伪造行；超限提示 agents.list。
- E8 通过：跨 turn 字节稳定；热更新下一 turn 生效、失败保旧；in-flight prompt 不变。
- E9 通过：spec 08/09/10/13 与 CHANGELOG 回写一致；check_docs/verify docs/anchors 通过。
- E10 通过：名册不含凭据/会话/模型密钥；配置外/已删 fail-closed；allow/前台不可见；有界。
- E11 通过（本地/CI）：验收 10 例 + 定向 81 例；全量仅既有 Windows 基线 4 项；两平台 CI 全绿。
- E12 证据已汇编：E1–E11 逐项见本节与 m12.4-acceptance.md §2–§7；独立 Verifier 终验/Go-No-Go 待做。

## 10. M12.6-WP6 独立验收段（#1070 / #1035，2026-12-26）
- 性质：Implementer 自动化证据汇编（非独立 Verifier 终验/Go-No-Go）；详表见 [m12.6-acceptance.md](m12.6-acceptance.md) §1–§7。
- E1–E16：通过（14 个新增验收例 + 既有通知/对照回归合并 72 examples 0 failures；逐项证据见 acceptance §3）。
- 故障/负例：管理面参数闭集/409/404/501、unknown/archived skipped、容量 rejected、单目标失败隔离、 崩溃重放两窗口、畸形 payload 容错、配置严格/热更新保旧、自动源超限 WARN/日志脱敏均通过 （acceptance §4）。
- 对照组：message_agent/collaboration expect_reply/幂等、admin account event、account-trigger workflow、sessions.list 过滤、tools.allow/前台不回归（acceptance §3 E15）。
- No-Go 八条本地均未复现（acceptance §5）；未验证项：真实 provider/health 抖动、大团队 token 成本、真实强杀崩溃时序、intent 落库后 payload 损坏 replay、macOS 暂停等（acceptance §6）。
- 门禁与 CI：format/ameba（1109 inspected 0 failures）/check_docs/verify docs/anchors 结果及 PR CI run 见 acceptance §2。
- 判定：Implementer 自动化验收通过；独立 Verifier 终验与 Maintainer Go/No-Go 待做，WP6 未过不得 打 v0.10.0 tag。

## 11. M12.7 独立验收段（#1158 / #1153，2026-12-27）
- 性质：Implementer 自动化证据汇编（非独立 Verifier 终验/Go-No-Go）；详表与故障注入矩阵见 [m12.7-wp5-acceptance.md](m12.7-wp5-acceptance.md)；前置 WP1–WP4 证据见 m12.7-wp1..wp4-acceptance.md。
- 交付：`src/plugins/context_{protocol,plugin_adapters,bridge,gateway_wiring}.cr`（显式 action `context.build`/`context.compact`、严格输出校验、active 版本/批准 capability 快照、§12 runner 超时/watchdog/ ≤64 capability、有界 FTS5 `context.retrieval`、Q3 失败映射）、示例 `examples/plugins/context-strategy`、 spec 06/12/13 与 WBS/CHANGELOG 回写；未改 `src/platform/cli/`、`src/platform/store/`、`src/sessions/` 与提案。
- E1–E3 通过：契约/权威字段、配置继承与非法/未知/未启用/未声明 provides/未批准/冲突拒绝、manifest 互斥与不静默替换 仍由 WP1 测试覆盖；本卡选择快照附 `source_dir` 不改变选择错误码。
- E4–E6 通过：内置 builder/预算/有界检索对照不回归；插件检索经 `context.retrieval` 使用每次调用独立 `BoundedRetrieval`/`MemoryRetrieval`（调用次数/超时/缓存/结果/query 上界、owner scope、脱敏日志与 Q3）。
- E7–E9 通过：turn 首轮/ReAct 每轮、不可删段/ReAct/当前输入、fail-closed + 显式 builtin 回退、`llm.request.before` 双路径冲突与同 turn 快照；定向回归 52 examples 0 failures，自动装配与显式 resolver 两条路径均通过。
- E10–E12 通过：compactor 输出校验/来源 hash/版本/保留边界/提交归宿主/审计与重放零调用不回归；示例 compactor 经 `CompactionRuntime.resolve(..., resolver: bridge.compactor_resolver)` 端到端成功且 builtin 对照组输出不变。
- E13 通过：§12 runner 派发（未声明 action 不 spawn、manifest/global 超时与 watchdog、capability ≤64、批准快照双重 授权、active 版本目录快照）；异常/超时/非法输出/删不可删段/伪造记忆引用/未授权能力/调用超限/检索限额均按稳定码 拒绝并 fail-closed（矩阵见 acceptance §2）。
- E14 通过：示例「摘要+最近消息+FTS5 检索」在 Gateway 自动装配下端到端命中（Provider 收到宿主段、较早历史摘要、 检索 marker、当前输入仅一次）；默认配置仍 `builtin`，不静默替换；示例不含生产凭据且无文件/网络访问。
- E15 通过（本地证据）：E1–E15 与未实测项已入本节与 acceptance §4/§6；spec 06/12/13、WBS、CHANGELOG 回写； docs-check/verify docs/verify anchors、format、ameba 1136/0、release build 12,518,400 bytes、全量 spec 3813 例 （仅基线 5 项）；两平台 PR #1304 CI run 52008773231 全绿（ubuntu 11m46/windows 13m24）见 acceptance §7。
- No-Go 六条本地均未复现（静默替换 builtin、`llm.request.before` 双路径、失败静默跳过、重放重调插件/检索、删不可删段、 越权凭据/任意文件网络）；证据见 acceptance §6。
- 未实测：真实 mruby 解释器下的示例插件直跑（PR CI 缺省 CRuby shim；mruby workflow 仅路径触发）、真实 provider tokenizer 差异、真实长会话检索延迟/召回、macOS 暂停腿、生产 CLI 归档/闲置压缩改接插件压缩器（`src/sessions`/CLI 非本卡 scope，compactor 经 resolver seam 装配，未伪装 builtin）、真实外部敏感凭据场景。
- 判定：Implementer 自动化验收通过；独立 Verifier 终验与 Maintainer Go/No-Go 待做，WP5 未过不得打 v0.10.0 tag。

## 12. M12.8 compaction 可观测性验收段（#1162 / #1081，2026-12-26）
- 性质：Implementer 自动化验收证据（WP3 #1162），不是独立 Verifier 终验或 Maintainer Go/No-Go； 未改 `src/`、提案、`examples/`。前置：#1081 accepted-design（Q1–Q3=A）；WP1 #1160（PR #1261）、 WP2 #1161（PR #1298）。
- 新增验收 spec（4 文件 10 examples，全过；与既有 WP1/WP2 8 文件合并回归 `86 examples, 0 failures`）：
  - `spec/sessions/compaction/m12_8_compaction_observability_acceptance_spec.cr`（6 例）：E1–E4/E7 三路径日志、 失败/解析/压缩失败/启动崩溃、compactor 成功/截断、Store 字段闭集与脱敏；全部使用临时目录/临时 SQLite 与 `Time.utc` 相对时间。
  - `spec/platform/cli/m12_8_new_command_log_acceptance_spec.cr`（1 例）：真实本地 Gateway + FakeProvider + FakeSmtpServer 走 `/new`，验证单条统一 info、旧独立行不存在、回执不变、摘要/正文不落日志。
  - `spec/platform/store/m12_8_session_query_acceptance_spec.cr`（2 例）：E5/E6 聚合值、open 不计、隐式 active 行与旧构造路径默认值；E8 索引集合与 `EXPLAIN QUERY PLAN`。
  - `spec/admin/m12_8_sessions_fields_acceptance_spec.cr`（1 例）：真实 IPC/HTTP 双传输 `sessions.list` 同形、字段正反例、`fork_id`/既有字段不回归、`status=dormant` 过滤同形。
- E1 通过：`Store#seal_topic_segment` 成功提交后一条 info，字段闭集 `session_key/segment_id/seq/anchor/ summary_tokens（有值）/sealed_at/source/event_id（有值）`；缺省省略可选字段且 `source=unknown`；无 open 段、 锚点越界回滚均无成功日志；字段名用 `event_id`（与 spec 06 口径一致）。
- E2 通过：idle / `/new` / archive 三路径各恰好一条统一 info（`source=idle/new/archive`）；`/new` 实测旧 `new command sealed segment ...` 独立行不存在、回执仍含 `sealed segment <segment_id>`；`Lifecycle#seal_segment` 透传 `source`/`event_id`，归档不带 `summary_tokens`/`event_id`。
- E3 通过：`LLMCompactor` 摘要成功 info 含 `model/input_entries/input_chars/summary_tokens`；截断 info 保留， 成功日志 `input_chars` 记原输入总字符数；provider 失败、空摘要、空输入无成功日志，日志不含最终摘要正文。
- E4 通过：`IdleSealer#scan_once` 每轮结束打 debug `scanned=N sealed=M`（连续两轮实测 `scanned=2 sealed=1` 后 `scanned=2 sealed=0`）；解析失败与单会话压缩失败保留既有 warn + debug、段保持 open、无成功封口日志； `start` 启动 info 与扫描异常 error 保留（捕获显示 `idle sealing supervisor started` / `idle sealing scan crashed; next tick retries`）。
- E5 通过：有 sealed 段的会话计数与 `MAX(sealed_at)` 正确；open 段即使带更晚的 `sealed_at` 也不计入； 无 sealed 段为 `0`/`null` 且显式保留键；dormant/archived/fork 与隐式 active 行同口径。
- E6 通过：`SessionQueryRow` 主列表、单行、隐式 active 与旧 8 参默认构造均补齐 `0`/`null`；`sessions.list` IPC 与 HTTP 载荷精确相等（含 `status=dormant` 过滤）；`fork_id` 仅在 fork 行保留、其余 null；既有 `agent_id/kind/status/last_active_at/archived_path/source/last_message` 等字段不回归。
- E7 通过：成功/汇总/告警日志消息不含正文、摘要全文、凭据/环境 marker；成功日志只含标识、计数、token 数、 时间、model 名；`M128_*_SECRET_MARKER` 与正文未出现在三路径成功日志、compactor 日志、scan warn/debug 中 （验收断言覆盖捕获的 `message`；异常对象附属信息仍沿用日志框架既有行为，见未验证项）。
- E8 通过：`session_topic_segments` 仅保留既有 3 个显式索引（`session_seq`/`session_last`/`open`；另有无覆盖 语义的 PK 自动索引），无 `sealed_at` 覆盖索引；`EXPLAIN QUERY PLAN` 两个聚合子查询均 `SEARCH seg USING INDEX idx_session_topic_segments_session_seq (session_key=?)`。本地大库观察（Windows 本机、 临时 SQLite、单进程、非生产基准）：1000 会话 × 5 段（4000 sealed + 1000 open）：`session_query_rows` + `latest_transcripts` 5 次 7.1–12.2ms（中位 8.9ms），`sessions.list` 命令 18.2–30.2ms（中位 24.8ms）； 5000 会话 × 5 段（20000 sealed + 5000 open）：聚合 44.1–79.8ms（中位 63.9ms），命令 86.9–110.2ms （中位 101.4ms）；结论：首版无需新增 `MAX(sealed_at)` 覆盖索引，后续按真实大库/并发再评估。
- E9 通过：`docs/design/spec/06-session-memory.md`、`09-admin-protocol.md`、`13-module-layout.md` 已回写， 本 WBS 与本节记录验收；`CHANGELOG.md` `[Unreleased]` 条目随 PR 携带；文档门禁与 CI 结果见本段末与 PR。
- No-Go 红线（WBS §5）均未复现：成功封口无日志、三路径字段不一致、`/new` 两条成功日志、无 sealed 段未 返回 `0/null`、日志含正文/摘要全文/凭据——逐项有上述新增验收例证据。
- 未验证项：未在常驻生产 gateway 进程/真实 provider/真实邮箱与 IMAP 链路验证日志输出；`/new` 用隔离本机 Gateway + FakeProvider + FakeSmtpServer，idle/archive 用 Store/Lifecycle/IdleSealer 直接接线；大库为本地 临时库/单机观察而非生产长期库并发压测；真实 provider 返回的异常文案是否含敏感内容未单独脱敏验证； 独立 Verifier 终验、Maintainer Go/No-Go、M12 其他子期与 v0.10.0 发版未做；macOS CI 腿仍暂停。
- 本地门禁（2026-12-26）：定向新增 10 examples / 0 failures；与既有 WP1/WP2 8 文件合并 86 examples / 0 failures；全量 `crystal spec` 3810 examples / 0 failures / 0 errors / 11 pending（7:43）；format-check 通过；ameba 1134 inspected / 0 failures；`check_docs` 236 文件 FAIL 0 WARN 66（与基线同）；`verify docs` 与 `verify anchors`（158 条锚点/跳过 70 条外部引用）ok=true；`git diff --check` 与新增行凭据启发式 0 命中； release build exit 0（342.8s，27,861,620 字节，`sebas 0.8.0 (6b5ef772b731)`）；PR CI run `52007065025` （head `f20286b2`）attempt 2 全绿：`changes`/`docs`/`verify`/`ameba`/`e2e static`/`verify`/`verifier`/ `final-verdict` pass，`spec / ubuntu-latest` 12m1s、`spec / windows-latest` 12m16s pass；attempt 1 的 ubuntu 唯一失败为既有 M11.6 token 触发测量性能 spec `m11_6_compaction_token_measure_acceptance_spec.cr:66` 时序抖动（`delta_total=-14.68` vs `>=5`），`gh run rerun --failed` 后通过，与本卡改动无关。
- 判定：Implementer 自动化验收通过；独立 Verifier 终验与 Go/No-Go 待做，WP3 未过不得打 v0.10.0 tag。

## 13. M12.9 Agent 配置自省验收段（#1163 / WP3 #1166，2026-12-27）

> 契约：[agent-config-self-view.md](../proposals/agent-config-self-view.md) §7–§8；前序 WP1 #1164（投影器）、
> WP2 #1165/PR #1305（`config.view_self` 工具/工具面/审计）。本段为 WP3 独立验收证据汇编；不把阶段 B
> 写入或旁路收紧写成已交付；WP3 未过不得打 v0.10.0 tag。

### 13.1 实现落点（复核当前 main）

- WP1：`src/agents/self_config_view.cr` `SelfConfigView` 纯投影器（四分区闭集、`schema_version=1`、来源层、 未知/未装配 `null`/`unavailable`、脱敏字段）；`src/agents/provider_secret_status.cr` 与 `src/tools/view_projection.cr` 分别为密钥状态、工具面差集共享原语。
- WP2：`src/tools/config_view_self_tool.cr` 只读工具；`src/tools/executor.cr` 默认注册； `src/tools/face.cr` `SOURCE_CONFIG`；`src/agents/reception/reception.cr` `READ_ONLY_TOOLS=["session.read","config.view_self"]`；`src/platform/cli/gateway_turn.cr` per-turn 身份/快照绑定； 未改 `gateway_dispatch.cr`（≤400 行）。

### 13.2 E1–E9 逐项证据

- E1 通过：`spec/agents/m12_9_self_config_view_acceptance_spec.cr` 断言 `schema_version=1`、顶层/四分区键闭集、 固定顺序、数组稳定排序、同输入同输出；`spec/agents/self_config_view_spec.cr` 补版本化结构样例。
- E2 通过：来源层 `default/global/agent/unavailable` 与逐字段 `sources`；未知 agent 四分区全 `null/unavailable`；`resolution=nil`/`face=nil`/`skills_visible=nil` 时对应字段显式 `null`，不静默省略 （`m12_9_self_config_view_acceptance_spec.cr` E2 与 `self_config_view_spec.cr`）。
- E3 通过：脱敏负例矩阵断言投影/工具输出/审计不含环境替换值、字面 API key、vault 明文、私钥标记、HTTP token、 渠道密码、`base_url`/`https://`/连接串、原始 YAML（`providers:`/`gateway:`/`credentials:`）、其他 agent display/category/skill、自身非视图字段与运维字段；密钥只报 `configured|missing` （`m12_9_self_config_view_acceptance_spec.cr` E3、`m12_9_config_view_self_acceptance_spec.cr` E5/E3）。
- E4 通过：复用 `ProvidersView`/`ToolsView`/`Face` 口径——`tools.effective` 与 `Face#names` 排序一致， `tools.excluded` 与 `Tools::ViewProjection.excluded_payload` 逐项一致，`api_key.status` 与 `ProviderSecretStatus.status` 同源；既有 `view_projection_spec`/`tools_view_spec` 与全量回归不回归。
- E5 通过：`config.view_self` 为 `ReadOnly`/`Safe`/`Low`；输入闭集仅可选 `section`（四分区），默认摘要与 指定分区返回形状稳定；`agent_id`/路径/raw/未知分区/非字符串/非对象均 `invalid_args`（Permanent）且不调用 投影器；未绑定 turn `context_unavailable`；`session_key` agent 段不一致 `scope_denied`； 目标由 Gateway turn 已认证身份派生（`m12_9_config_view_self_acceptance_spec.cr`、 `m12_9_config_view_self_snapshot_acceptance_spec.cr` 与既有 `config_view_self_*_spec.cr`）。
- E6 通过：默认注册且默认可发现；`tools.allow` 排除 `config.view_self` 时 `source=config`、`reason=tools.allow`； allow 仅 `config.view_self` 时仍只读；前台 `READ_ONLY_TOOLS` 保留 `session.read`+`config.view_self`、 其余工具 `front_desk_narrowed`，有效面无 `file.write`/`message.send`/`command.exec`；真实前台 turn agent=reception 成功调用且无写能力；`Fork::DEFAULT_READ_ONLY` 不变；`dispatch_size_spec` 通过。
- E7 通过：成功/分区/非法/跨身份调用均写 `tools.config_view_self` 审计，字段为 `agent/session/turn/tool/section/status`（样例： `config.view_self audit agent=main session=agent:main:test-acc:email:known@example.com turn=turn:evt-m129-e5 tool=config.view_self section=model status=ok`）； 审计与错误不含视图内容、秘密、`base_url` 或异常文案（工具与 Gateway turn 验收均断言）。
- E8 通过：投影器对同一快照同输入同输出且不读 `Config::CURRENT`（纯函数验收）；真实隔离 Gateway 用阻塞 Provider 验证：turn A 在 provider 调用阻塞期间热更新到 v2，A 保持 turn 起始 v1 快照、并发 turn B 取 v2； A 仍含 `"model":"v1"`、B 含 `"model":"v2"`，同 turn 不混用，审计两 turn 各自记录 （`m12_9_config_view_self_snapshot_acceptance_spec.cr` E8）。
- E9 通过：文档回写 `08-multi-agent.md` §8.8、`09-admin-protocol.md` 工具面/旧只读声明修正、 `10-security.md` §10.13、`13-module-layout.md`、WBS §8 与本段；`CHANGELOG.md` `[Unreleased]` 含本卡条目； docs-check/verify docs/anchors 见 §13.5。

### 13.3 No-Go 红线负例矩阵（逐项未复现）

| 红线 | 负例证据 | 结论 |
|---|---|---|
| 返回原始 YAML/整份配置 | E3/E5 断言 `providers:`/`gateway:`/`credentials:`/`base_url` 与原始配置标记不出现；仅四分区投影 | 未复现 |
| 响应含 API key/token/密码/私钥/环境值/连接串 | E3/E5 断言环境值、字面 key、私钥、HTTP token、渠道密码、vault 明文、host/`https://` 全缺席；密钥仅 configured/missing | 未复现 |
| 返回其他 agent 或运维字段 | 仅自身 `agent_id`；other display/category/skill、main 非视图字段、运维/通道凭据标记均缺席；跨身份 `scope_denied` | 未复现 |
| 未开写开关却可写 | registry 无 `config.update_self`；工具 `ReadOnly`/`Safe`、Executor 台账空；无写工具或写入分支 | 未复现 |
| 工具绕过 `tools.allow`/前台只读 | allow 裁剪实际 turn 报 unknown tool 且无审计；前台只保留只读集合并排除写工具；allow 正交测 | 未复现 |

### 13.4 未验证/未实测清单

- 未在真实 LLM provider/真实模型上验证按视图回答自身配置的遵循度；未在常驻生产 gateway/真实邮箱与 IMAP、 真实渠道链路验证；验收使用隔离临时目录、本地 Gateway + FakeProvider/Fake SMTP、假 vault/注入配置。
- 未验证真实 keyring/vault 加密实现与生产密钥轮换下的视图输出（仅共享 `ProviderSecretStatus` 判定与假 vault 脱敏负例）；未验证其他生产运维面字段全量枚举，仅以本卡字段闭集与负例 marker 覆盖。
- 阶段 B `config.update_self` 写入/审批/并发 CAS、`file.write`/`command.exec` 收紧、其他 agent/全局配置查询、 system prompt 注入、管理面命令均未实现（非目标）；不宣称已交付。
- macOS CI 腿按仓库政策暂停；独立 Verifier 终验、Maintainer Go/No-Go、M12 其他子期清零与 v0.10.0 发版未做。

### 13.5 本地门禁与 CI 记录

- 定向新增验收：`spec/agents/m12_9_self_config_view_acceptance_spec.cr`（5 例）、 `spec/tools/m12_9_config_view_self_acceptance_spec.cr`（6 例）、 `spec/platform/cli/m12_9_config_view_self_snapshot_acceptance_spec.cr`（4 例）→ `15 examples / 0 failures`。
- 全量 `crystal spec`：`3855 examples / 0 failures / 0 errors / 11 pending`（7:44）；format-check 通过；ameba `1147 inspected / 0 failures`；`check_docs` 237 文件 `FAIL 0 WARN 66`（基线同）；`verify docs`（08/09/10/13/WBS/m12-gate） 与 `verify anchors`（157 条锚点/跳过 70 条）ok=true；`git diff --check` 与新增行凭据启发式 0 命中。
- release build exit 0（330.1s，28,138,570 字节，`sebas 0.8.0 (a6e6da2ced0b)`；source 与最终 head 同树）； PR #1306 CI run `52050817442`（head `051b3326`，attempt 1）全绿：`changes`/`docs`/`verify`/`ameba`/`e2e static`/ `verifier`/`final-verdict` pass，`spec / ubuntu-latest` 12m16s、`spec / windows-latest` 14m0s pass。

- 判定：Implementer 自动化验收通过（E1–E9 复核、No-Go 五条未复现）；独立 Verifier 终验与 Maintainer Go/No-Go 待做；WP3 未过不得打 v0.10.0 tag。

## 14. M12.10 会话历史段视图验收段（#1080 / WP3 #1170，2026-12-27）

> 契约：[session-segment-view.md](../proposals/session-segment-view.md) §7–§8（E1–E9）；前序
> WP1 #1168/PR #1307（`sessions.segments`、`sessions.read` `segment_seq`、`TopicSegmentView` 共用原语）与
> WP2 #1169/PR #1308（`SessionArchive` v2 信封、GC 归档导出 v2、`ArchiveCodec`/`ArchiveSegmentView`/`replay_segments`、
> v1 裸数组兼容、sealed-only 退化）。本段为 WP3 独立验收证据汇编；不改产品实现、前端在独立仓
> `ShiningRay/sebas-web`；WP3 未过不得打 v0.10.0 tag。

### 14.1 实现落点（复核当前 main 35fe1229）

- WP1：`src/admin/service/sessions.cr` 的 `sessions.segments`（GET，须 token）与 `sessions.read` 可选
  `segment_seq` 段范围夹取/段内游标；`src/platform/store/topic_segment_view.cr` 共用取数原语；
  `src/admin/service/commands.cr` 注册 84 条基线（issue 文本「68 条基线」为旧口径；当前
  `spec/admin/commands_manifest_spec.cr` 与 `spec/acceptance/m12_3_email_fault_acceptance_spec.cr` 实际基线均 84 条）。
- WP2：`src/sessions/lifecycle/lifecycle.cr` GC 导出 v2 信封（`schema_version=2`/`session_key`/
  `transcripts` 旧字段 + 归档内 `id` 映射/`segments` 12 字段闭集，open 已封口）；
  `src/admin/ipc/session_archive.cr` 解析与段视图、`session_query.cr` 的 `SessionArchive.replay` v1/v2 兼容。
- WP3（本卡）：仅 `spec/admin/`、`spec/sessions/`、`docs/` 与 `CHANGELOG.md`；新增
  `spec/admin/m12_10_wp3_acceptance_spec.cr` 与 `spec/sessions/lifecycle/m12_10_archive_acceptance_spec.cr`，
  未改 `src/`、`spec/tools/`、`spec/platform/`、`spec/acceptance/` 或 proposals。

### 14.2 E1–E9 逐项证据

- E1 通过：`spec/admin/m12_10_wp3_acceptance_spec.cr` 断言 registry/route_table 84 条基线（含
  `sessions.segments GET /api/v1/sessions.segments`、`sessions.list` 匿名不变）、`auth_required?` 为真；
  双传输（IPC+HTTP）匿名请求被拒（HTTP 401、IPC 错误），带 token 同形同载荷；`commands_manifest_spec`
  与路由快照回归通过。
- E2 通过：段视图字段闭集（11 字段含 `transcript_count`）、sealed 按 seq 倒序、open 标记
  `{seq, first_transcript_id}` 或 null、limit(2) 截断但 open 仍返回；不合法 limit/缺失/空白/非字符串
  session_key 结构化 400 `invalid_request`；`fork_child` 空 sealed/null open；已归档只剩 sealed 段无 open；
  无段/不存在会话 `sealed=[]`/`open=null`；空段（first=1,last=0）`transcript_count=0`。
- E3 通过：`sessions.read` `segment_seq` 按 `[first,last]` 夹取、open 段取 `>=first`；段内 `limit` 续页
  `next_cursor` 落段内、`after_cursor` 优先夹取且低于段首夹到段首、超出段尾返回空且 `has_more=false`；
  非法值（0/-1/"abc"/true）400 `invalid_request`，不存在 seq 400 结构化错误；raw 路径调用前后载荷逐字段一致、
  cursor/无 segment 参数形状不回归；双传输 HTTP 查询串与 IPC 载荷一致。
- E4 通过：`spec/admin/m12_10_wp3_acceptance_spec.cr` 模型工具分支断言 `SessionTopicsTool`/
  `SessionTopicReadTool` 当前会话正常、跨会话 `scope_denied`、未知 seq `topic_not_found`；既有
  `spec/tools/m12_10_topic_segment_view_spec.cr` 与 `topic_tools_spec.cr` 不回归（共用
  `TopicSegmentView` 取数原语，未改工具实现）。
- E5 通过：`spec/sessions/lifecycle/m12_10_archive_acceptance_spec.cr` 用真实 `lifecycle.archive` +
  `gc_archived` 验证 v2 信封顶层闭集、`transcripts` 旧字段 + id 映射、`segments` 12 字段闭集来自
  `session_topic_segments`、GC 后 open 段已封口无 open；既有 `archive_v2_spec.cr` 对照不回归。
- E6 通过：v2 段视图回放 `read_archive`/`replay_segments`/`replay_segment` 提供段摘要 + 按 id 精确定位
  段范围原文（含全局 id 间隔夹具）；只剩 sealed 段 `open_segment=nil`/`has_open_segment=false` 不报错；
  v1 旧裸数组整份回放且 `no_segment_info=true`；v2 空 segments 显式无段信息标记；非法/缺必填/未知版本/
  闭集或类型/段范围/重复 seq 或 id 全部 `ArchiveUnavailable`（含缺失文件与坏 v1 数组）。
- E7 通过：GC 后 SQLite `session_topic_segments` 段行保留（sealed 两段仍可读）、transcripts 删除、搜索索引
  清理、`archived_path` 写回、二次 GC 0、agent 归档会话 raw 回放内容与旧 schema 不回归；v1 旧归档回放
  正常；`sessions.read` 在归档路径拒绝 `segment_seq`/`after_cursor` 并可读 v2 段视图。
- E8 通过（主仓数据面；跨仓见 §14.4）：`sessions.list` entries 带 `sealed_segment_count` 与
  `last_sealed_at`（#1081 前端两字段），`sessions.segments`/`sessions.read`/`segment_seq` 双传输同形可供
  `SessionsPage` 段卡片/展开按段拉取/收到新 transcript 推送刷新消费；主仓无 `web/` 目录（验收断言）。
- E9 文档门禁：`docs-check`、`verify docs`、`verify anchors` 见 §14.6；本段已写入 m12-gate M12.10 证据与
  未实测清单；`09`/`06`/`13`/WBS/CHANGELOG 已回写（含 84 条实际基线说明与归档 v2 格式）。

### 14.3 No-Go 红线负例矩阵（逐项未复现）

| 红线 | 负例证据 | 结论 |
|---|---|---|
| `sessions.segments` 匿名可读 | E1：HTTP 无 token 401、IPC 未认证握手错误；`anonymous=false`/`auth_required?=true`；仅 `sessions.list` 匿名 | 未复现 |
| `segment_seq` 破坏 raw `sessions.read` | E3：raw 调用前后载荷逐字段相等、无 cursor/段夹取污染；非法/不存在 seq 仅错误不退化；归档 raw 回放不回归 | 未复现 |
| v1 旧归档不可回放 | E6/E7：v1 裸数组夹具整份回放、sender 投影与无段信息标记正常；坏 v1 数组仍 `ArchiveUnavailable`；既有 v1 对照 spec 全过 | 未复现 |
| v2 段视图丢段 | E5/E6：GC 导出 2 段完整闭集；sealed-only/间隔 id 夹具段数、段摘要、段范围原文与条目总数守恒（4=4），空段显式标记 | 未复现 |

### 14.4 跨仓 sebas-web 回链状态（未实测/未留证）

- 核查（2026-12-27，`gh pr list --repo ShiningRay/sebas-web --state all --limit 100 --search "segment OR sessions OR M12.10 OR 段视图 OR 段卡片"`、
  `gh api repos/ShiningRay/sebas-web/branches` 与 issue 搜索）：`ShiningRay/sebas-web` 当前无 M12.10/SessionsPage
  段卡片相关 PR、issue 或分支（现有分支仅 dependabot/main/既有 feature）；最新相关 PR 为已合并的 PR #27
  （记忆 tab 接真实 memory.* 数据）及既有 sessions PR #17（Markdown 渲染），均非段视图；未发现段视图前端改动。
- 结论：跨仓前端（`SessionsPage` 段卡片、展开按段拉取、收到新 transcript 推送刷新段列表）**未实测/未留证**；
  本卡未向 `sebas-web` 写入、未编造链接。
- 需要的 Maintainer/后续动作：在独立仓开前端卡/PR 实现并留证，回链 `#1080`/`#1170`；主仓只提供 E8 数据面
  契约；浏览器/E2E/真实推送刷新与前后端联调未测。主仓 scope 未写该仓路径。

### 14.5 未验证/未实测清单

- 跨仓 `sebas-web` 前端 PR、浏览器渲染、段卡片展开/按段请求、新 transcript 推送刷新与前后端联调未实测/未留证。
- 真实生产库/大数据量段性能与超大历史会话翻页未压测；仅隔离临时 SQLite 与本地 Gateway/HTTP 验收。
- 独立 Verifier 终验、Maintainer Go/No-Go、M12 其他子期清零、v0.10.0 发版与 tag 未做；WP3 未过不得打 tag。
- macOS CI 腿按仓库政策暂停；Windows 既有基线失败（`gateway_spec` M0 共享 bin junction、`tui_cli`/`runner_wp5`/
  `plugin_lifecycle` 符号链权限）与偶发性能抖动按本轮本地/CI 结果如实记录（见 §14.6）；非本卡改动不宣称已修。

### 14.6 本地门禁与 CI 记录

- 新增验收：`spec/admin/m12_10_wp3_acceptance_spec.cr`（6 例）+
  `spec/sessions/lifecycle/m12_10_archive_acceptance_spec.cr`（3 例）→ `9 examples / 0 failures`；
  M12.10 相关定向（含 WP1/WP2 既有验收、模型工具与 manifest）→ `32 examples / 0 failures`。
- 全量 `crystal spec`：`3875 examples / 0 failures / 0 errors / 11 pending`（7:52，exit 0；pending 为既有真机/凭据/环境跳项；stderr 含既有 consolidator DB pool 期望故障日志，测试无失败）；format-check：`通过`；ameba：`1155 inspected / 0 failures`；
  `check_docs`：`237 文件 FAIL 0 WARN 66`（基线同）；`verify docs`（06/09/13/WBS/m12-gate）与
  `verify anchors`（158 条锚点/跳过 70 条）：`ok=true`；`git diff --check`：通过；
  release build：`exit 0`（336.9s，28,237,777 字节，`sebas 0.8.0 (ea109f6b9784)`；source 与最终 head 同树，后续提交仅 docs/CHANGELOG）。
- PR #1309 CI：最终 head 双平台与必检全绿（run/耗时见 PR checks 与正文）；`SEBAS_COORDINATOR_ID=192.168.2.181 ruby tools/sebas-process verify merge 1309 1170 --pre` → `ok=true`（0 blocker / 0 must_fix / 0 acceptable / 0 unverified）。

### 14.7 判定

- Implementer 自动化验收通过（E1–E9 复核、No-Go 四条未复现；E8 跨仓前端未实测/未留证已单列）；
  独立 Verifier 终验与 Maintainer Go/No-Go 待做；WP3 未过不得打 v0.10.0 tag。

## 15. M12.5 CLI 双模验收段（#419 / WP6 #1060，2027-01-01）

- E1–E12 证据矩阵、No-Go 七条负例核对、`config.reload` 缺口单记、未验证清单与判定：详见 [m12.5-acceptance.md](m12.5-acceptance.md)；验收 spec `spec/acceptance/m12_5_cli_acceptance_spec.cr`（隔离真实 gateway + CLI 复跑，8 例）。
- No-Go 七条（验收命令失败/退出码错误/写命令假成功/token 泄露/未知命令不报错/events 无界/messages.send 重复投递或绕过 source 校验）逐项未复现；E12 随本段 PR 闭合。判定：WP6 通过，M12.5 实现链 WP0–WP6 闭合，v0.10.0 的 M12.5 前置满足；独立 Verifier 终验与 Maintainer Go/No-Go 待做；agents_d ubuntu 抖动已登记 #1321（不在本段范围）。**期级收口**：M-gate 总结与判定见 [m12-gate-summary.md](m12-gate-summary.md)（2027-01-01 增补；本文件 400 行顶格，总结节照 gates-m13 分册先例另立）。
