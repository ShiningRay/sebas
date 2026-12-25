# M12 门禁记录（mcp-client-wiring.md §6/§11；design.md §14 M12）

> 记录日期：2026-12-25。范围：M12 主期 WP1–WP3（#1016–#1018）；M12.2 段见文末，仍待 #1030 与其余 M12.2 包并入。
> 本文件是 Implementer 侧的自动化证据汇编草稿，**不是独立 Verifier 终验结论**；独立 Verifier 与 Maintainer Go/No-Go 待做。
> 行版：`feat/1018`，base `8a4e90fda003c4211d39a216f5a6d56e17cccd45`（2026-12-25 Windows lane 实测）。
> WP3 通过只代表 M12 主期收口；v0.10.0 还须 M12.2-WP5（#1030）通过且其余 M12.2 包清零。**本卡不宣称 M12 已完成，不打 v0.10.0 tag。**
> 声明：本地 fake stdio/环回 HTTP server、mock admin HTTP 与临时目录只证明协议/治理/展示链，不代表真实外部 MCP 服务、真实 OAuth 授权或公网部署已验证。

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

## 7. M12.2 段（待 #1030 与其余 M12.2 包并入）

本段当前**无验收证据**。M12.2-WP5（#1030）与其余 M12.2 包（#1026–#1029）未完成前，M12.2 不得视为通过，v0.10.0 不得打 tag；后续按 `gates.md` 追加 M12.2 E1–E16 证据与此前未验证项。

## 8. 发布检查清单（v0.10.0 前）

- [x] M12 主期 WP1/WP2/WP3 代码与 §10 文档/示例/CHANGELOG 已交付；sebas-web PR #25 已开。
- [x] 本地 Windows：`format --check`、全量 `crystal spec`、`ameba`、`check_docs`、`verify docs/anchors`、release build 已执行（结果见 §2）。
- [x] 主仓 PR CI（ubuntu/windows spec、ameba、verify/docs/anchors、e2e static）全绿（run `51698045849` / `51698043139`；见 §2）。
- [ ] 独立 Verifier 终验（E1–E16 逐项核验与 WP3 结论）；Maintainer Go/No-Go。
- [x] 未验证项如实登记（§5），不把 fake/环回/浏览器 mock 当作真实外部服务、公网或真机兼容性证据。
- [ ] M12.2-WP5 #1030 与其余 M12.2 包清零，`m12-gate.md` 的 M12.2 段补齐并通过独立验收。
- [ ] 发版说明披露未验证项；v0.10.0 资产、sha256 与裸 ubuntu:24.04 容器冒烟按 release 流程执行。
