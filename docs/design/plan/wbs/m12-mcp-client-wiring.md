# development-plan M12 · MCP 能力面接入收尾（8–14 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M8.3 协议基座](m8-mcp.md) ｜ [M9.3 管理面先例](m9-capability-view.md)
> 契约：[mcp-client-wiring.md](../../proposals/mcp-client-wiring.md)；
> Proposal [#1000](https://github.com/ShiningRay/sebas/issues/1000) 已 accepted-design 并排入 M12。
> 期子卡：[#1015](https://github.com/ShiningRay/sebas/issues/1015)；工作包 #1016–#1018。
> 实现进度（2026-12-25）：WP1 #1016（PR #1227）完成 `mcp.servers` 配置模型、双 transport 静态校验、
> token_ref 稳定别名与失败原子性；WP2 #1017 完成 Manager/双 transport/目录桥接/default-deny/generation
> 生产装配（待独立验收）；WP3 #1018（PR #1234 + sebas-web PR #25）完成四只读命令/IPC/HTTP/CLI/sebas-web 只读视图与文档回写
> （待独立 Verifier 验收；不宣称 M12 完成，v0.10.0 还须 M12.2-WP5 #1030 与其余 M12.2 清零）。

## 1. 范围与裁决

M12 新建为 `M12 · v0.10.0 MCP 能力面接入收尾`，`order: 12`、`track: main`，排在 M11 之后，
不改变当前 active 主线，不压缩既有范围。三个实现包串行，合计 8–14 pd；期子卡不计实现包数或 pd。

- Q1=A：独立承接 #456 剩余范围，#456 保持 closed + `proposal:done`；不重定义既有协议形状。
- Q2=A：v1 管理面只读，配置文件为权威；Web 写侧沿 #899 另案。
- Q3=A：Manager 位于 gateway 内嵌 fiber，复用 ProcessTree / ProcessRegistry。
- Q4=A：跨 server 以命名空间隔离；撞名逐条隐藏并记发现错误，不覆盖、不改名、不中断其他条目。
- Q5=C：stdio 与 Streamable HTTP 同批交付。
- Q6=A：运维目录新增 `mcp.bridge.tools.list`，现有 `mcp.tools.list` 保持 Server Facade 语义。

三个必要落实点写进契约而非留作隐含假设：MCP default-deny 下既有 `allow=["*"]` 不隐式放开 MCP；
Bridge 逐条形成发现结果并隔离冲突；HTTP 静态 URL 校验与连接时 DNS/IP 护栏分层，当前缺口不得写成已满足。

非目标：Web/IPC 写侧；独立 manager 进程；修改 Server Facade；新增协议版本、transport、Apps/Tasks；
自动安装或下载 server；把 stdio 进程当作安全沙箱。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| #456 / M8.3 九包 | 已交付 | 协议、双 transport、Client 基础件、OAuth、目录、Bridge 与 Server Facade 的复用基座；不建边 |
| #697 / M9.3 | 已交付 | 共享服务、只读命令与管理视图先例；不建边 |
| #899 写命令闭环 | 非阻塞 | 本期只读，不包含 Web 写侧；不建边 |
| 本地 fake stdio / HTTP server | WP2 / WP3 验收前 | 使用隔离实例、临时目录、环回监听与脚本化 fixture，不要求公网服务 |
| sebas-web 独立仓 | WP3 | `ShiningRay/sebas-web` 配套 PR 与浏览器验收；主仓 scope 不含该仓路径 |
| 真实外部 MCP / OAuth | 未就绪也可开发 | 真机未测只登记未验证，不用 fake server 冒充真实兼容性 |

M12 成为 active 主线的前置是 M11 清零；这只是排期顺序，不为 M12-WP1 新增跨期代码依赖边。

## 3. 工作包

### M12-WP1 Client 配置模型：`mcp.servers`、双 transport 校验与失败原子性（2–3 pd，#1016）

- 目标：合法 stdio / Streamable HTTP server 能经同一 Loader 进入不可变配置快照；非法候选不替换旧配置。
- 范围：`McpConfig` 增 `servers` mapping 与配置值对象；`Loader.validate` 增共同字段、未知键、标识、
  stdio argv/cwd/env、HTTP URL/userinfo/HTTPS 与显式测试例外、预算正数上限、`tool_policy=default-deny`、
  auth/token_ref 静态校验：保留 #456 的 `mcp/<server>/<alias>` 稳定别名，alias 不是 digest；核对
  server 段与标识符，不用会丢 issuer/resource 的 `TokenRef.parse`，本包不发起网络连接。
- 交付物：schema/loader、配置快照、双 transport 合法与非法样例、失败原子性 spec、文档样例。
- 依赖：无本期前置。
- 验收：契约 §11 的 E1、E2；E10 的静态 URL 负例；旧 `mcp.server` 与既有配置对照组不回归。
- Automation scope：`src/platform/config/`、`src/mcp/auth/`、`spec/platform/`、`spec/mcp/`、`docs/`。
- 实现记录（2026-12-24，#1016 / PR #1227）：`McpConfig#servers` 与 `McpClientServerConfig` /
  `McpClientAuthConfig`；`Loader` 原始 YAML + typed 两层校验（未知键/类型/必填/预算正数/
  `tool_policy=default-deny`/stdio argv/cwd/env 白名单/HTTP 静态 URL 与 IP 保留范围/auth/token_ref）；
  `src/mcp/auth/client_token_ref.cr` 校验 `mcp/<server>/<alias>` 稳定别名（不调用 `TokenRef.parse`）；
  `src/platform/config/mcp_client_validation.cr` 纯静态 URL/IP 校验（不访问网络、无 YAML
  `allow_private` 旁路）；新增 `spec/platform/config/mcp_client_config_spec.cr`、
  `spec/mcp/client_token_ref_spec.cr`；spec 03/13 配置文档同步。

### M12-WP2 Client 监督与生产装配：双 transport、目录桥接、default-deny 与 generation（4–7 pd，#1017）

- 目标：gateway 启动后两个 transport 都能发现并经显式 allow 调用；单点故障、热更新与停止均有界。
- 范围：新增 `Mcp::Client::Manager` 与每 server 监督 fiber；启动、状态快照、重连、目录、并发预算、
  token_ref/OAuth 生产解析：以 server/alias 构造带 issuer/resource 的 bound ref，TokenStore 校验
  绑定并写同一 slash vault 路径；stdio
  ProcessTree/ProcessRegistry 与 HTTP 独立请求客户端；HTTP 连接时
  userinfo/HTTPS/环回/私网/DNS 护栏补齐；Bridge 逐条 outcome 与冲突隔离；Face/Registry 的 MCP 来源投影；
  目录分页/ttl/cacheScope、list_changed 后 Catalog 替换与 scope fail-closed；有界 request_id 调用记录与
  安全结果摘要；RuntimeSnapshot prepare/commit/rollback，失败回收候选 Manager；
  default-deny 下 `"*"` 不启用 MCP、精确全名 allow 才投影；DSL 接受合法 `mcp.*`，Engine 按
  `workflow.agent`（缺省 main）取得有效 Registry/Executor 并重查精确 allow；为 workflow 传入有效
  ledger/approvals，并新增或派生 agent 与独立 request_id，禁止全局 Registry 绕过；generation 原子切换、
  旧调用 drain、删除与 shutdown 回收。
- 交付物：Manager、生产装配、双 transport 全链、桥接与治理、热更新/故障注入 spec、状态查询端口。
- 依赖：M12-WP1（#1016）。
- 验收：契约 §11 的 E3–E11，重点覆盖 default-deny 通配符、首条撞名后继续、单 server degraded、
  新调用不进旧 generation、未授权 workflow 零远端请求、stdio 孙进程与 HTTP 在途请求回收；
  list_changed 无旧 Catalog、调用记录有界且无正文/秘密；非 MCP 工具与 Server Facade 对照组不回归。
- Automation scope：`src/mcp/`、`src/platform/cli/`、`src/tools/`、`src/orchestration/`、`spec/mcp/`、
  `spec/platform/cli/`、`spec/tools/`、`spec/orchestration/`、`docs/`。
- 实现记录（2026-12-24，#1017）：新增 `Mcp::Client::Manager`/`ServerRuntime`/`RuntimeSnapshot`/
  `CallRecord`（每 server 监督、目录/ttl/cacheScope/list_changed、并发预算、1000 条有界记录与安全摘要、
  prepare/commit/rollback/seal/drain）；`StdioClient` 补分页/发现容错/空闲降级重连/失败候选回收；
  `HttpClient` 补握手回退/目录/停止并跟踪请求 transport；`DestinationGuard` 连接时 DNS/全 IP/重定向护栏，
  匿名/环回测试例外仅由 Manager/factory 注入；`Auth::ClientAuth` bound ref（alias slash vault）、
  metadata/token HTTP、401 强制刷新一次且失败 degraded；`Bridge` 批量逐条隔离与 annotations/稳定
  ResultMapper code/category；`Catalog` scope fail-closed/context_scope 与四个通用工具 provider；
  `Tools::Face` MCP 来源、default-deny 精确 allow、插件/内置保留名冲突过滤与 ViewProjection 映射；
  `DSL::Validator` 语法放行合法 `mcp.*`，`Engine` 按 `workflow.agent` 重查 allow 并注入有效
  ledger/approvals/独立 request_id；Gateway `gateway_mcp_client.cr` 装配 RuntimeSnapshot、在
  `apply_config` 原子切换 generation 并 drain/stop 旧代、shutdown 先 seal 再 drain；`gateway_turn.cr`
  承接 agent_turn 循环装配以保持 gateway.cr ≤400 行。新增
  `spec/mcp/{manager,client_auth_http,destination_guard,runtime_snapshot}_spec.cr`、
  `spec/tools/face_mcp_spec.cr`、`spec/orchestration/mcp_workflow_spec.cr`、
  `spec/platform/cli/gateway_mcp_client_spec.cr` 与假 server fixtures；文档同步 spec 03/10/11/13/14。

### M12-WP3 只读管理面与期级验收：IPC/CLI/sebas-web、文档与 m12-gate（2–4 pd，#1018）

- 目标：运维可读当前 generation 的真实状态；主仓与 Web 均只读；独立 Verifier 完成全链终验。
- 范围：共享服务新增 `mcp.servers.list/get`、`mcp.bridge.tools.list`、`mcp.calls.get`；IPC 与 admin HTTP
  适配；CLI `sebas mcp servers list/get`；sebas-web `/mcp` 只读视图与 Coverage 状态；不返回秘密或完整正文，
  不直读 SQLite，不为列表请求主动连接远端；§10 文档、示例与 CHANGELOG；E1–E16 独立复验与 m12-gate。
- 交付物：四命令与 HTTP 映射、两个 CLI 子命令、sebas-web 独立 PR、文档、验收记录、未验证项清单。
- 依赖：M12-WP2（#1017）。
- 验收：契约 §11 的 E12–E16，并复核 E1–E11；空/degraded/unavailable/not_found 不伪装成 healthy/0；
  既有 `mcp.tools.*`、CLI serve/token、Server Facade 与非 MCP 管理命令不回归。
- Automation scope（仅主仓）：`src/admin/`、`src/platform/cli/`、`spec/admin/`、`spec/platform/cli/`、
  `docs/`、`examples/`。
  sebas-web 的改动在该仓独立 PR 留证，不写主仓 scope。
- 实现记录（2026-12-25，#1018）：新增 `src/admin/service/mcp_view.cr`（`mcp.servers.list/get`、
  `mcp.bridge.tools.list`、`mcp.calls.get` 单点；安全配置白名单、有界脱敏错误、schema 摘要、可见性/
  排除原因、受限调用摘要）、`command_handlers/mcp_read.cr`（四条 GET，默认 token）、
  `gateway_mcp_admin.cr`（注入当前 `RuntimeSnapshot`，IPC/HTTP 同实例）、CLI `sebas mcp servers list/get`
  （`mcp_servers_command.cr`，经既有 IPC client、人读渲染）；新增 `spec/admin/mcp_view_spec.cr`、
  `mcp_admin_transport_spec.cr` 与 `spec/platform/cli/mcp_servers_command_spec.cr`；sebas-web 独立 PR
  `/mcp` 只读视图 + Coverage 转 wired；§10 文档/示例/CHANGELOG 回写，证据并入 `m12-gate.md`。
  未验证：真实外部 MCP/OAuth、公网部署与浏览器真机展示。

## 4. DAG 与开工三闸

```text
#1016（WP1）→ #1017（WP2）→ #1018（WP3，M12 主期收口）
```

- 两条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写 depends_on/kind。
- 三包挂同一 M12 期子卡 #1015，期子卡挂 Proposal #1000；父卡只聚合，不能替代依赖边。
- WP1 与 WP2 同改 `src/mcp/` / `docs/`，WP2 与 WP3 同改 `src/platform/cli/` / `docs/`，按链串行。
- 在途卡的 scope 重叠可能形成额外并行限制；这与元数据合法性分开报告，不改边绕过。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；三平台 CI 全过。
- WP3 把 E1–E16 逐项映射到证据并进入 `docs/design/review/m12-gate.md`；允许明确「未实测」，不许编证据。
- WP3 通过只代表 M12 主期收口；v0.10.0 还须 M12.2 五包清零且 M12.2-WP5（#1030）通过。
- 任一「MCP 因 allow 通配符默认可见」「token/env 秘密进入日志或回执」「首条撞名中断后续合法条目」
  「删除后新调用仍进入旧 generation」「Web 绕过共享服务直读存储」复现即 No-Go。
- v0.10.0 使用 manual minor；M12 主期三包与 M12.2 五包全部清零、m12-gate 两段均通过后发布，
  并完成三平台资产、sha256 与裸 ubuntu:24.04 容器冒烟。真实外部服务或浏览器未验收的限制须进入发版说明。

## 6. 风险

- **权限回归**：MCP 来源闸不得改变既有非 MCP 工具的 `"*"` 语义；E5 与非 MCP 对照组共同锁定。
- **状态分裂**：Face、Manager、IPC 与 Web 必须读同一 generation，不维护各自的永久目录副本。
- **传输安全**：当前 transport 的 URL 与凭据引用形状仍有缺口；WP1/WP2 以负例和全链实测收口。
- **跨平台回收**：POSIX 不承诺父死联动，Windows Job 与 stdio 孙进程须分别留证。
- **跨仓交付**：主仓 CI 不覆盖 sebas-web；WP3 必须回链两仓 PR，浏览器未测不得宣称 wired。
- **真实兼容性**：本地 fake server 不证明外部 MCP/OAuth 兼容；未实测项进入 m12-gate 与 release notes。
