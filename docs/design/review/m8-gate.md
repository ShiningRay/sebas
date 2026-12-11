# M8 门禁记录（design.md §14 M8 展开勾稽）

> 环境：Windows 11 x64、Crystal 1.22.3 `x86_64-pc-windows-msvc`（CI 钉版）、
> MSVC 14.44、sqlite3 3.45.1。本机无 `make`，下表四条以等价命令执行（命令列同时给出 `make` 目标名）。
>
> 本文件由 **M8.3-WP2（#463）建立**，逐子期追加验收证据；期级条件与 vX.Y.Z 判定在 M8 收口时补。
> 口径沿用 `m7-gate.md`：允许「未实测」，不许编证据。

## 门禁调度四条

| 命令 | 本机等价命令 | 结果（2026-12-11 在 `10b51ad` 上执行） |
| --- | --- | --- |
| `make format-check` | `crystal tool format --check` | 通过（exit 0） |
| `make spec` | `crystal spec` | `1735 examples, 0 failures, 0 errors, 11 pending`（2:32，#464 分支） |
| `make lint` | `./bin/ameba` | `540 inspected, 0 failures`（#464 分支全仓） |
| `make release` | `crystal build --release -o bin/sebas src/main.cr` | 本轮未跑，交由 CI `verify` 与 release build 覆盖 |

- 11 条 pending 是既有口径（L4 真机用例在无凭据/无日历环境时跳过），非本次新增。
- `./bin/ameba` 前须 `mkdir -p bin`：worktree 首次构建不带 `bin/`，直接 `crystal build -o bin/ameba`
  会以 `ld.exe: cannot open output file ...bin\ameba.exe: No such file or directory` 失败。

## M8.3-WP2 协议核心验收（#463）

契约：`docs/design/proposals/mcp-protocol-support.md` §4/§5；实现注见同文 §4.3。

| 验收项 | 证据（spec/mcp/protocol/） | 结果 |
| --- | --- | --- |
| 严格 JSON-RPC 2.0 帧：字段闭集、`jsonrpc` 版本、id 类型、请求/通知/响应互斥 | `jsonrpc_spec.cr` | 6 例通过 |
| 单帧 1 MiB / 单连接 16 MiB 上限，超限即 `limit_exceeded` | `jsonrpc_spec.cr` | 通过 |
| 受限 schema 子集：必需字段、闭合对象、enum、数值/长度/pattern 边界 | `schema_spec.cr` | 5 例通过 |
| 未知关键字、未知类型 fail-closed 拒绝（不静默忽略） | `schema_spec.cr` | 通过 |
| 工具/资源/模板/提示词列表类型与名称校验 | `types_spec.cr` | 6 例通过 |
| 内容块：非文本只给 MIME 与字节摘要，不泄漏 base64 | `types_spec.cr` | 通过 |
| 列表信封 `ttlMs/cacheScope` 仅新版本接受 | `types_spec.cr`、`fixtures_spec.cr` | 通过 |
| 三版本协商：服务端选版、客户端交集取最新、未知版本结构化错误 | `negotiation_spec.cr` | 5 例通过 |
| WP1 的 18 份 fixture 逐份过帧解析与 initialize 版本校验 | `fixtures_spec.cr` | 5 例通过 |

- **判别力验证**：临时删除「旧版本出现 ttlMs/cacheScope 即拒绝」的守卫，
  `types_spec.cr` 与 `fixtures_spec.cr` 各有 1 例立刻失败；恢复后 35 例全绿——用例确实咬住该行为。
- 全量 `crystal spec`：1730 examples / 0 failures / 0 errors / 11 pending（2:36）。

## M8.3-WP3 stdio Client 与进程生命周期验收（#464）

契约：`docs/design/proposals/mcp-protocol-support.md` §7.1/§7.2；实现注见 §7.2。

| 验收项 | 证据（spec/mcp/stdio_client_spec.cr） | 结果 |
| --- | --- | --- |
| 常驻子进程 spawn → 握手 → 发现 → `tools/call` → stop 后进程退出 | 「完成握手、发现并调用工具」 | 通过 |
| stdout 非协议行即销毁连接并降级 | 「stdout 出现非协议行即销毁连接并降级」 | 通过 |
| 停止时回收 server 派生的孙进程（5s 内消失） | 「停止时回收 server 派生的孙进程」 | 通过 |
| 进程退出后重连并重新发现能力（不复用旧快照） | 「进程退出后重连并重新发现能力」 | 通过 |
| 空闲超时回收连接 | 「空闲超时回收连接」 | 通过 |

- 假 server 由 `spec/support/mcp_fake_server.cr` 在用例内编译（`crystal build`），三平台同一份源码。
- 5 例在 `crystal spec spec/mcp/stdio_client_spec.cr` 下全绿；全量 `crystal spec` 1735 例 0 failures。

## M8.3-WP4 Streamable HTTP 验收（#465）

契约：`docs/design/proposals/mcp-protocol-support.md` §7.3；实现注见 §7.3。

| 验收项 | 证据（spec/mcp/streamable_http_spec.cr） | 结果 |
| --- | --- | --- |
| 现代无状态请求带 `MCP-Protocol-Version` / `Mcp-Method` 头 | 「现代无状态请求带 MCP 版本与 Mcp-Method 头」 | 通过 |
| SSE 响应按事件解析（2 事件） | 「SSE 响应按事件解析」 | 通过 |
| 401 直接上抛、不回退无鉴权重试 | 「401 直接上抛，不回退无鉴权重试」 | 通过 |
| 429 仅只读调用有界重试（2 次），写调用直接失败 | 「429 仅只读调用有界重试，写调用直接失败」 | 通过 |
| 私网/回环目标被拒 | 「私网/回环目标被拒」 | 通过 |
| 重定向被拒 | 「重定向被拒」 | 通过 |
| 超大响应被拒（> 4 MiB） | 「超大响应被拒」 | 通过 |
| Client 骨架：发现目录 + `tools/call` | 「发现目录并调用工具（无状态 POST）」 | 通过 |

- mock server 为进程内 `HTTP::Server`（`bind_tcp 127.0.0.1:0`），同一份 spec 三平台可跑。
- 9 例在 `crystal spec spec/mcp/streamable_http_spec.cr` 下全绿；`allow_private` 仅测试显式打开。

## M8.3-WP5 OAuth 2.1 与 token_ref 验收（#466）

契约：`docs/design/proposals/mcp-protocol-support.md` §10.1；实现注见 §10.1 末条。

| 验收项 | 证据（spec/mcp/auth_spec.cr） | 结果 |
| --- | --- | --- |
| protected resource metadata 的 resource 与端点不符即拒绝 | 「resource 与端点不符时拒绝」 | 通过 |
| 授权服务器未声明 S256、非 https 端点拒绝 | 「授权服务器未声明 S256 时拒绝」「非 https 授权端点拒绝（环回除外）」 | 通过 |
| PKCE challenge = S256(verifier) | 「challenge 是 verifier 的 S256 base64url」 | 通过 |
| state 一次性且绑定 client/resource | 「state 一次性消费」「state 与 client/resource 不匹配时拒绝」 | 通过 |
| 回调只允许环回 http，`iss` 必须与授权服务器一致 | 「只接受环回 http 地址」「iss 必须与授权服务器一致」 | 通过 |
| token 不跨 AS / 资源复用 | 「ref 不透明且绑定 issuer/resource」「跨 AS / 资源保存或读回都拒绝」 | 通过 |
| 秘密不出现在 inspect/错误消息 | 「inspect 不包含令牌」「刷新失败 fail-closed 且错误不泄漏令牌」 | 通过 |
| 刷新失败 fail-closed（删除坏令牌，不拿旧令牌重试） | 「刷新失败时删除坏令牌（不拿旧令牌重试）」 | 通过 |
| vault 适配器按 ref 往返读写 | 「vault 适配器按 ref 往返读写」 | 通过 |

- 18 例在 `crystal spec spec/mcp/auth_spec.cr` 下全绿；vault 适配用 `EncryptedFileVault` + 临时目录，fake 令牌端点不触网。

## M8.3-WP6 工具桥接与治理验收（#467）

契约：`docs/design/proposals/mcp-protocol-support.md` §8；实现注见 §8.1 首条。

| 验收项 | 证据（spec/mcp/bridge_spec.cr） | 结果 |
| --- | --- | --- |
| 默认 Effectful/High/NetWrite | 「默认元数据 Effectful/High/NetWrite，描述标记不可信」 | 通过 |
| L3 不可逆未批拒绝（Executor 接线） | 「L3 不可逆工具未批拒绝（Executor 接线）」 | 通过 |
| 输出截断并标记 | 「结果映射：文本 + 结构化 JSON + 非文本摘要 + 截断 + isError」 | 通过 |
| 工具描述标记不可信 | 同「默认元数据」用例 `description.should contain("不可信数据")` | 通过 |
| 命名冲突直接拒绝 | 「重名注册直接拒绝，不覆盖、不加后缀」 | 通过 |
| 远端提示不降级、宿主覆盖才可降级 | 「远端提示不能降级；只有宿主显式覆盖才可降为 Safe/ReadOnly」「destructive 提示把宿主降级顶回 NetWrite」 | 通过 |
| schema 预校验先于远端调用 | 「schema 预校验失败不调用远端」 | 通过 |
| 白名单与 fork 衰减生效 | 「白名单裁剪只保留放行项（fork 衰减同一口径）」 | 通过 |

- 9 例在 `crystal spec spec/mcp/bridge_spec.cr` 下全绿；调用端口是 `Proc`，spec 用 lambda，不触网。

## M8.3-WP7 Resources 与 Prompts 验收（#468）

契约：`docs/design/proposals/mcp-protocol-support.md` §8.4；实现注见 §8.4 末句。

| 验收项 | 证据（spec/mcp/resource_prompt_spec.cr） | 结果 |
| --- | --- | --- |
| 具体 URI 与模板展开 URI 均可读 | 「具体 URI 与模板展开 URI 都可解析」 | 通过 |
| 未知 URI 拒绝 | 「未知 URI 拒绝，模板不匹配也拒绝」 | 通过 |
| session/account scope 检查 | 「scope 拒绝：越权 URI 即使存在也不可读」 | 通过 |
| 字节上限约束 | 「读取受字节上限约束：超限拒绝、未超限放行」 | 通过 |
| resource.list / resource.read 工具 | 「resource.list 输出清单并标记不可信」「resource.read 成功带不可信标记，未知 URI 报错」 | 通过 |
| prompt.list / prompt.get，内容不扩大权限 | 「prompt.list 列出名称与参数」「prompt.get 只返回模板内容、明确不执行；未知 prompt 报错」 | 通过 |

- 9 例在 `crystal spec spec/mcp/resource_prompt_spec.cr` 下全绿；读取端口是 `Proc`，spec 不触网。
- 四工具命名 `mcp.<server>.resource.list|read`、`mcp.<server>.prompt.list|get`，由 `Naming.generic` 校验点分层。

## M8.3-WP8 MCP Server Facade 验收（#469）

契约：`docs/design/proposals/mcp-protocol-support.md` §9；实现注见 §9.1 末句。

| 验收项 | 证据（spec/mcp/server_spec.cr） | 结果 |
| --- | --- | --- |
| 未授权 principal 拒绝 | 「TokenAuth 接受 Bearer、拒绝未知与缺失」「无凭据 401…」 | 通过 |
| tools/list 按白名单过滤 | 「tools/list 只暴露 principal 白名单内工具」 | 通过 |
| 外部调用经 Executor | 「tools/call 经 executor 执行并返回 content」；生产路径 = IPC `mcp.tools.call` → gateway `Tools::Executor` | 通过（spec 用注入端口；gateway 侧为真实 Executor） |
| 不直接打开 SQLite | `Facade` 构造器无 Store 参数；`sebas mcp serve` 只持 IPC client | 通过（结构约束） |
| resources/prompts provider | 「resources/read 未知资源 -32002，已知资源返回正文」「prompts/get 只返回模板内容并标注不执行」 | 通过 |
| IPC 薄桥 | 「握手后把 tools/call 转给 gateway 并取回结果」（真 TCP 假 gateway） | 通过 |

- 9 例在 `crystal spec spec/mcp/server_spec.cr` 下全绿。
- 未实测：官方 Python/TypeScript client 互操作（本机无外部 client 运行时）；HTTP 路由未挂到 gateway 监听器（当前由 `sebas mcp serve` 独立监听，契约 §9.1 的「复用 gateway 监听器」待接线）。

## M8.3-WP9 硬化与三平台验收（#470）

契约：`docs/design/proposals/mcp-protocol-support.md` §11–§15；实现注见 §15.3 末条。

| 验收项 | 证据 | 结果 |
| --- | --- | --- |
| Server 侧互操作（2025-06-18/2025-11-25 帧形状） | `spec/mcp/interop_spec.cr` 7 例：initialize 版本/能力/serverInfo、tools/list schema、tools/call content+isError+`_meta.eventId`、resources read model、prompts/get 不执行、错误码、HTTP 401/200 | 通过 |
| 三平台 spec | PR #703（M8.3-WP8）与 #704 的 CI：ubuntu/windows/macOS 全绿 | 通过 |
| 秘密不泄露 | `TokenAuth` 只保存 SHA-256 摘要；principal JSON 只含 token→principal 映射；日志不打 token；`inspect` 不输出令牌 | 通过 |
| 示例配置与用户文档 | `examples/mcp/`（principals、catalog、README） | 通过 |
| 热更新 generation、drain、指标、管理命令 | 未实现（本包未落地运行时；`#470` 范围注记） | 未实测 |
| Windows Job Object 孙进程回收 | 由 M8.3-WP3 `spec/mcp/transport_spec.cr` 覆盖（#464 起） | 通过 |
| 官方 Python/TypeScript client 实连 | 本地无 SDK 与测试 server，未执行 | 未实测 |

失败矩阵：契约 §13 已列传输/协议/鉴权/资源四类失败；本包只补互操作帧形状与 401/405/404 路径，未新增矩阵行。

## M8.4-WP1 配置面与 hardline 双闸验收（#496）

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| `command:` 块缺省关闭（含 `shell.enabled`）、`approval.mode` 缺省 `manual` | `spec/platform/config/command_config_spec.cr` | 通过 |
| 非法 `approval.mode`（含 `deny`）、`shell.kind`、超时上限、并发、输出字节加载期拒绝 | 同上 | 通过 |
| `rm -rf ./build` 放行、`rm -rf .` 与 `rm -rf /` 拒绝 | `spec/orchestration/command_rules_spec.cr` | 通过 |
| flag 乱序与等价写法（`-fr`、`--recursive --force`）同样命中 | 同上 | 通过 |
| 引号不闭合、尾随转义、空 token 序列 fail-closed | 同上 | 通过 |
| 未知选项 fail-closed | 同上 | 通过 |

本包不启动进程、不改 `Approvals::Center` 既有规则链；`CommandRules` 为后续 WP2 执行器的前置判定。全量 `crystal spec`、`crystal tool format --check`、`ameba` 结果见 PR 门禁记录。

## M8.4-WP2 命令执行器与进程治理验收（#497）

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| argv 形态不经 shell、退出码非零当正常结果 | `spec/tools/command_runner_spec.cr`（argv/stdout/stderr/退出码） | 通过 |
| 可执行文件缺失转 `spawn_error` 而非异常 | 同上 | 通过 |
| 输出超限截断并置 `truncated`（stdout/stderr 各 64 KiB） | 同上 | 通过 |
| 到点先杀树再 terminate，标记 `timed_out` | 同上（POSIX 用唯一标记断言孙进程回收） | 通过 |
| cwd 三层校验：上跳/绝对/盘符拒绝、root 内子目录放行、symlink 逃逸拒绝 | 同上 | 通过 |
| stdin 默认关闭，读输入的脚本不挂死 | 同上（POSIX-only，Windows 同一 `Close` 路径） | 通过 |
| `command.enabled=false` 不注册、shell 未开拒绝 shell 形态、白名单外可执行拒绝 | `spec/tools/command_tool_spec.cr` | 通过 |
| 主对话 turn 结束把 ledger 写回 task.effects | `src/agents/runtime.cr`（`persist_turn_effects`） | 通过（全量 spec） |

本包**未实现**：Windows 内存上限与 CPU 秒数（Job Object 只承载回收，契约 §7 允许首版不做）；
stdin 有界支持；`setpriv` 降权（本机无该二进制，未启用即 fail-closed 路径不存在）。

## M8.4-WP3 审批接线与工具面装配验收（#498）

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| L3 声明：`Irreversible` + `High` + `Effectful`，`reuses_approval_memo?` 为 false | `spec/tools/command_approval_spec.cr` | 通过 |
| 规则闸先于审批：hardline 命中直接拒，`approvals.pending` 为空 | 同上（`mode: "off"` 下仍拒） | 通过 |
| 无人值守直接 deny，不进 pending | 同上 | 通过 |
| 同一命令两次调用各需一次人工批准（无 memo 免询问） | 同上 | 通过 |
| 摘要含 `mode/cwd/command`，超 512 字符带「仅可拒绝」标记 | 同上 | 通过 |
| 展示不全可拒绝但不可批准：中心侧 approve 返回 false、pending 保留，deny 生效 | `spec/orchestration/approvals_spec.cr`（deny-only 两例） | 通过 |
| 管理面序列化带 `deny_only`，TUI 收起批准入口（`y` 与点击批准位均无效） | `spec/admin/tui/widget_spec.cr` | 通过 |
| 默认关闭时工具不可见；全局开但 agent 未放行被移除；`*` 才可见 | `spec/tools/command_registry_spec.cr` | 通过 |
| reception `READ_ONLY_TOOLS` 与 fork `DEFAULT_READ_ONLY` 不含 `command.exec` | 同上（负例） | 通过 |
| 热更新：配置快照变化后下一 turn 生效（在途工具面不重排） | 同上 | 通过 |

装配口径：`Tools::Command.apply_face` 在 `command.enabled` 为真时才注册，且**先注册再
`restrict_to`**——顺序颠倒会让命令工具绕过 `tools.allow`。`command.exec` 不进
`Tools.default_registry`，缺省 `tools.allow = ["*"]` 不会把它放开。

## M8.4-WP4 三平台验收与文档回写（#499）

目标：闭合 M8.4，给出可复核的三平台证据，并裁决 `command-execution.md` §12 三项。

### 平台矩阵

| 平台 | 编译 | `spec/tools/command_*` | argv 往返 | shell 往返 | 证据 |
| --- | --- | --- | --- | --- | --- |
| ubuntu 24.04（docker `crystallang/crystal:1.22.1`，装 `libsqlite3-dev`） | 通过 | 30 examples / 0 failures（含 POSIX 孙进程回收） | `/bin/echo hi` → ok, exit 0 | `echo 中文-utf8` → 输出正确 | 本机 docker 运行记录（PR #751 评论附命令） |
| macOS（CI `spec / macos-latest`） | 通过 | 随 CI 全量 spec 通过 | — | — | PR #751 的 `spec / macos-latest` 绿 |
| Windows 11（中文区域，本机） | 通过 | 41 examples / 0 failures（runner/tool/e2e/approval/config/rules） | `cmd.exe /c echo hi` → ok, exit 0 | `echo 中文-utf8` → 输出正确（`chcp 65001` 生效） | 本机运行记录 |

### 命令路径证据

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| argv 成功路径 | 三平台探针 + `command_e2e_spec.cr`「argv 形态执行」 | 通过 |
| shell 成功路径（`kind: auto`） | 三平台探针 + spec「shell 形态执行」 | 通过 |
| hardline 拒绝：`rm -rf .` | 探针输出 `command denied: hardline：rm -r -f 作用于危险目标 .`；spec 同上 | 通过 |
| 对照放行：`rm -rf ./build` | `command_e2e_spec.cr`「shell 形态放行相对目标」，规则闸不判 dangerous | 通过 |
| 白名单拒绝 | spec「白名单未命中的命令被拒」，错误含 `not allowed` | 通过 |
| 超时杀树（POSIX） | `command_runner_spec.cr` 孙进程回收 fixture，3s 内无幸存者；探针 `exit_code: 137` + `timed_out` | 通过 |
| 超时杀树（Windows） | 探针 `ping -n 10 127.0.0.1`，400ms → `exit_code: 1` + `flags: timed_out`；Job Object 级联回收 | 通过 |
| 并发闸 | spec 单元（1→true/false/release 复用）+ e2e 串联 | 通过 |
| UTF-8 替换解码 | spec 单元：非法字节 → U+FFFD 且 `valid_encoding?` | 通过 |
| 状态重载与热更 | `command_config_spec` / `command_registry_spec` | 通过 |

### §12 三项裁决（已回写契约）

1. Windows 默认 shell kind = `cmd.exe`，`kind: auto` 为缺省（POSIX → `/bin/sh -c`）；PowerShell 走显式 `pwsh`/`powershell`。UTF-8 会话前缀 + `CommandRunner.decode` 替换解码。
2. `max_concurrent` 超限**立即拒绝**（`command_busy: n/m`），不排队、不进入审批；与 `gateway_fork` 的并发闸同口径。
3. 主对话 ledger **每 turn 新建**、轮内累积、每次工具执行后写回任务 `effects`；下一 turn 换新。

### 用户文档

- `examples/config.example.yaml` 增 `command:`（总开关/双模/白名单/并发/超时）与 `approval:`（manual|smart|off）示例。
- `README.md`「Configuration」后增「Local command execution」小节：默认关闭、L3 审批、网络不设限（非沙箱）、不支持交互式程序、三平台 shell 差异。

## M8.5-WP1 进程登记表与受控终止验收（#587）

- 契约：`09-admin-protocol.md` §9.2「进程域」——`processes.list` / `processes.terminate` 均要求 token（读也认证的唯一显式例外），`process_id` 字段命名理由，`args_summary` 服务端构造。
- 实现：`src/platform/process_registry.cr`（id 单调不复用、运行表 + 最近 50 条环、`finish` 幂等、`terminate` 五态、事件不携输出）、`src/admin/ipc/process_commands.cr`、`src/admin/ipc/server.cr` 接线。
- 证据：`crystal spec spec/platform/process_registry_spec.cr` **9/9**（id 唯一、事件幂等与载荷、真实子进程终止需等登记确认、已死未清 `already_exited`、`wait_seconds: 0` 不谎报、并发一致）；`crystal spec spec/admin/process_admin_spec.cr` **6/6**（无 token 拒绝、形状与 512 截断、unattended deny 不产生 pending、deny/approve 路径、未装配报错）。
- 审批：`processes.terminate` 走 `Approvals::Center` L3、`reuse_memo: false`；审批卡 `args_summary` 只由服务端从登记表构造，客户端不传命令行。

## M8.5-WP2 command.exec 来源接入登记表验收（#588）

- 契约：Proposal #511 §Suggested approach 3（三个来源接入 · `command.exec` 行）。
- 实现：`src/tools/command/runner.cr`（spawn 后登记、`ensure` 注销、`bytes_out` 累加、终态原因）、
  `src/tools/command/command_tool.cr`（传 `ProcessRegistry.shared` 与 `session:<key>/account:<id>` 的 `owner_ref`）。
- 证据：`crystal spec spec/tools/command_runner_registry_spec.cr` **6/6**——字段与 `Render` 渲染同源、
  运行中 `processes.list` 可见（source/owner_ref/cwd/钳制后 timeout）、正常退出 `exited` 且登记与注销
  严格配对、watchdog `timeout`、`processes.terminate` 等到退出确认且终态 `terminated`、`bytes_out`
  在 4 KiB 上限截断后仍继续计数（8 字节输出 ≥ 8）且登记表不含输出、spawn 失败不登记。
- 回归：`spec/tools/command_runner_spec.cr`、`spec/tools/command_tool_spec.cr`、
  `spec/platform/process_registry_spec.cr` 与新增 spec 同批 **31/31** 通过。

## M8.5-WP3 插件 runner 来源接入登记表验收（#589）

- 契约：Proposal #511 §Suggested approach 3（三个来源接入 · 插件行）；硬约束 2/3 见 #586。
- 实现：`src/plugins/runner.cr`（`run_plugin` 在 `track_call_root`/Job 指派后登记，`source` 形如
  `plugin:<id>`，`command` 为 `spawn_command` 合成后的命令行，`cwd` 取 runner 当前目录，`timeout_ms`
  取本次调用预算，`owner_ref` 恒 null；`exchange_frames` 读帧循环累加 `bytes_out`，`ensure` 按
  `terminating/timeout/terminated/exited/crashed` 写终态并注销）、`src/platform/process_registry.cr`
  （`Finished` 增 `bytes_out`，`process.exited` 事件带 `bytes_out`）。
- 证据：`crystal spec spec/plugins/runner_registry_spec.cr` **5/5**——正常返回字段可见（source/owner=null/
  command 含合成程序名）且 `bytes_out > 0`、超时 `timeout`、崩溃 `crashed`、协议违规 `terminated`、
  并发两调用各自 id 独立且全部终态后表清空。
- 回归：`spec/plugins/`（139 examples，含 runner 全套）与 `spec/platform/process_registry_spec.cr` 全绿；
  既有 NDJSON 帧格式零改动。
- 未实测：Windows Job 句柄只以 `job:0x<addr>` 不透明串登记（未在 Windows 真机跑配对断言，
  以 CI windows spec 为准）；`owner_ref` 恒 null 是首版口径（`Dispatch` 签名未透传 session）。

## M8.5-WP4 MCP stdio 来源接入登记表验收（#590）

- 契约：Proposal #511 §Suggested approach 3（MCP 行）、§Risks 5（常驻进程展示语义）。
- 实现：`src/mcp/client/stdio_client.cr` 连接就绪后 `register`（`source=mcp:<command>`、`owner_ref` 恒 null、
  `cwd` 取 `ServerSpec#chdir`、`timeout_ms` 取调用预算、`pgid_or_job` 取 pid / Windows `job:0x<addr>`）；
  `stop`、`degrade!`、`reconnect!` 三处注销，重连后新 `id`；`request` 前后维护活动级
  `idle`/`busy`（并发计数，只有首个在途调用转 `busy`、最后一个结束转 `idle`）。
- 两维状态：`src/platform/process_registry.cr` 的 `Entry` 增 `activity`（`idle|busy`，登记即 `idle`）
  与 `set_activity`；进程级 `state` 语义不变。`src/admin/ipc/process_commands.cr` 的
  `processes.list` 载荷增 `activity`。
- 证据：`crystal spec spec/mcp/stdio_client_spec.cr` **8/8**——启动后单条登记可见（source/owner=null/
  command 含 argv/`activity=idle`/`pgid_or_job` 非空）、调用结束回 `idle`、`hang` 在途转 `busy` 且
  超时后回 `idle`、崩溃后 `degrade!` 即注销（`finished` 含 `terminated`）、重连后新 `id` 且不复用。
- 回归：`spec/mcp/`、`spec/platform/process_registry_spec.cr`、`spec/admin/process_admin_spec.cr`
  同批 **119/119** 通过；`idle` 不触发回收（回收仍由 `idle_timeout_ms` 决定）。
- 未实测：未在 Windows 真机跑 `job:0x<addr>` 配对断言，以 CI windows spec 为准。

## M8.5-WP5 TUI 进程面板验收（#591）

- 契约：`09-admin-protocol.md`（进程域 + TUI 进程分区）、`tui-acceptance.md` 第 22–28 条。
- 实现：`src/admin/tui/process_data.cr`（快照/已完成载荷解析与时长格式化）、
  `console_state.cr`（进程集合、展开焦点、选中/终止确认状态机）、
  `widget/process_panel.cr`（折叠计数行 / 展开行 / 主区七项详情 / 窄终端行数配额）、
  `widget/composer.cr`（左栏底部贴底、主区详情优先、`< 80` 列不出详情）、
  `app.cr`（`Ctrl-P` 折叠展开、`↑↓`/`Esc`/`t`+`y` 键位、`process.started/exited` 事件、启动与 tick 对账、
  `processes.terminate` 发包）与 `app_input.cr`（`:process_terminate` 动作）。
- 键位迁移：`Ctrl-P` 由「分身回上游」改为进程分区开关，分身回上游移至 `Ctrl-U`（`09-admin-protocol.md`、
  `tui-acceptance.md` 第 19 条同步）。
- 证据：`crystal spec spec/admin/tui/process_panel_spec.cr` **7/7**（折叠计数与 0 计数、展开六字段与
  owner=null 占位、详情七项与 ↑↓、窄终端 0/3/6 行配额、事件增量与快照失败保留、终止确认取走 id、
  三 Tab 不变）；`crystal spec spec/admin/tui` **195/195**。
- 范围外（如实）：HTTP `/api/v1/processes/*` 镜像未做；不推送输出流、不落库历史（M8.4 §Risks 口径）。

## M8.5-WP6 端到端验收与文档回写（#592）

- 契约：`09-admin-protocol.md` §9.2（进程域字段表与认证口径）、`tui-acceptance.md` 第 19–28 条、
  `command-execution.md` §7（进程与资源边界）、`tui-agent-view.md` §3.2.1（分区层级）。
- 范围：只做验收与文档回写，不改 `src/`；三平台门禁与 `verify` 以 CI 为准。

### 端到端逐项

| 验收项 | 实测方式 | 结果 |
| --- | --- | --- |
| 四类来源同时活跃时 `processes.list` 返回全部、字段一致 | WP1–WP4 各自 spec + 登记表统一载荷单测 | 通过（见下证据行） |
| `source` 形态：`command.exec` / `plugin:<id>` / `mcp:<argv[0]>` | `spec/tools/command_runner_registry_spec.cr`、`spec/plugins/runner_registry_spec.cr`、`spec/mcp/stdio_client_spec.cr` | 通过 |
| `owner_ref` 语义：命令有 owner，插件/MCP 恒 null | 同上三份 spec 断言 | 通过 |
| 无 token 拒绝（`processes.list` 与 `processes.terminate` 均认证） | `spec/admin/process_admin_spec.cr`「hello token」两例 | 通过 |
| 返回体不含 stdout/stderr 与会话正文 | `spec/admin/process_admin_spec.cr` 载荷键集合断言 | 通过 |
| `terminate` 走 L3、等退出确认、`already_exited` 可复现 | `spec/admin/process_admin_spec.cr` 三例 + `spec/tools/command_runner_registry_spec.cr` 终态例 | 通过 |
| `args_summary` 客户端回传被拒（只接受服务端构造） | `spec/admin/process_admin_spec.cr` 回传被拒例 | 通过 |
| 审批 memo 重放不可绕过（`reuse_memo: false`） | `process_admin_spec` memo 例 | 通过 |
| 无人值守 deny | `process_admin_spec` unattended 例 | 通过 |
| TUI 折叠/详情/终止确认/断线对账/窄终端 | `spec/admin/tui/process_panel_spec.cr` 7 例 | 通过 |
| `src/platform/` 零处引用 sessions 层类型 | `grep -rn "Sessions::\|SessionStore" src/platform/process_registry.cr` | 仅注释命中，0 处引用 |
| CHANGELOG `[Unreleased]` 含 M8.5 条目且以 `(#<PR号>)` 结尾 | 人工核验（#747/#748/#750/#751/#756） | 通过 |

证据行（本机，Windows 11 / Crystal 1.22.3）：

```
crystal spec spec/platform/process_registry_spec.cr spec/admin/process_admin_spec.cr \
  spec/tools/command_runner_registry_spec.cr spec/plugins/runner_registry_spec.cr \
  spec/mcp/stdio_client_spec.cr spec/admin/tui/process_panel_spec.cr
→ 41 examples, 0 failures
```

### 文档回写

- `docs/design/spec/09-admin-protocol.md`：进程域 §9.2（四来源、`activity` 正交、终止五态、认证例外、TUI 分区键位）WP1–WP5 已回写。
- `docs/design/proposals/tui-agent-view.md` §3.2.1：新增 Processes 分区层级——与 **Agents 同级**，不与 Archived 同级；键位 `Ctrl-P` / `Ctrl-U` 迁移说明。
- `docs/design/spec/13-module-layout.md`：`src/platform/process_registry.cr` 平台层条目。
- `docs/design/plan/wbs/m8-processes.md`：M8.5 分册（六包、依赖图、期级验收、风险）；`plan/wbs/README.md` 与 `development-plan.md` M8 链补链接。
- `docs/design/review/m8-gate.md`：本段。
- `CHANGELOG.md`：M8.5-WP1–WP5 条目尾注改为对应 PR 号（issue 号保留在条目标题内），不新增条目。

### 范围外（如实）

- 未做 HTTP `/api/v1/processes/*` 镜像；未推送输出流；未落库进程历史（归后续包）。
- Windows 上 `command.exec` 仍无 Job 句柄（按 pid `TerminateProcess`）；Job Object 树终止只在插件宿主路径。
- 三平台门禁以本 PR CI 运行结果为准，本机只跑 Windows 片段与文档门禁。

## M8.6-WP5 端到端验收与文档回写（#657）

- 契约：`docs/design/proposals/chat-slash-commands.md` §8 验收与 §11 排期、
  `docs/design/plan/wbs/m8-commandset.md` M8.6-WP5。
- 范围：四条 e2e + 失败路径负例 + 文档回写；不改 `src/`。

### 端到端逐项

| 验收项 | 实测方式 | 结果 |
| --- | --- | --- |
| TUI 活跃 turn 中间 `/stop` 在轮边界生效，turn 落 `stopped` 而非排到 turn 结束后 | `command_e2e_spec` 例 1：模型 delay 800ms、首轮工具调用，断言 `turn:tui:a:busy` 落 `stopped`、`provider.calls == 1`、提交落 `handled`、命令不进调度面 | 通过 |
| email 真实引用块（`>` 行 + `On ... wrote:` + `-- ` 签名）中的 `/stop` 不触发命令 | `command_e2e_spec` 例 2：引用正文含 `> /stop`，断言走聊天（turn `done`）、原文入 transcript、无 `stop requested`/`no active turn` 回执 | 通过 |
| 未授权 `/approve` 拒绝 | `command_e2e_spec` 例 3：空白名单下回 `not authorized`，审批保持 pending 且无 decision memo；白名单命中后同一命令生效（`approved by email:test-acc:zoe@example.com`） | 通过 |
| 未知命令回执且不写 transcript、不送 LLM | `command_e2e_spec` 例 4：`/bogus` 回执精确匹配，无 turn、不进调度面；`/etc/hosts` 照常聊天（对照负例） | 通过 |
| 负例：TUI 提交记录缺失或 `session_key` 损坏时不误触发命令 | `command_e2e_spec` 例 5：无记录直接丢弃；损坏记录原子转 `recovery_required`；均无 stop 标记/回执、`provider.calls == 0` | 通过 |

证据行（本机，Windows 11 / Crystal 1.22.x）：

```
crystal spec spec/platform/cli/command_e2e_spec.cr
→ 5 examples, 0 failures, 0 errors, 0 pending
```

完整门禁（本 PR）：`crystal spec` 全量 0 failures、`crystal tool format --check`、
`bin/ameba` 0 issues、`ruby tools/check_docs.rb` FAIL=0、`verify merge --pre` ok。

### 文档回写

- `docs/design/spec/06-session-memory.md` §6.3.2：补 `/new` 封段语义与 email 引用剥离口径，
  补本包 e2e 证据指向。
- `docs/design/spec/09-admin-protocol.md` §9.2：命令面一行（`commands.list` 匿名读，
  与 `/help` 同源，只读元数据）。
- `docs/design/review/m8-gate.md`：本段。
- `CHANGELOG.md`：M8.6-WP5 条目。
- 需 Scribe 另行同步的 Proposal 节号（按 proposal-lifecycle §7，本卡不改）：
  `docs/design/proposals/tui-conversational-console.md` §5.4、
  `docs/design/proposals/session-input-scheduling.md` §4.5。

### 范围外（如实）

- 不新增命令或行为；P1（`/queue`、`/btw`、`/archive confirm`、控制行过滤、TUI 补全）不做。
- 不修改既有 spec 断言以下调门槛。

## 未实测（诚实记录）

- **进程域真实生产者已接三个**：`command.exec`（#588）、插件 runner（#589）与 MCP stdio server（#590）；
  TUI 面板已接（#591）。
- **Windows 无 Job 句柄**：`command.exec` 的 `pgid_or_job` 在 Windows 留空，终止按 pid 走
  `TerminateProcess`；Job Object 承载的树终止仍只在插件宿主路径。

- **未接 HTTP API**：HTTP `/api/v1/processes/*` 镜像归后续包（TUI 面板 #591 已接）。

- **未与真实 HTTP MCP server 互操作**：mock server 覆盖协议与护栏（私网/重定向/超大/429），未对第三方 server 做真机握手与 SSE 长连接。
- **未接网关与审批**：工具调用经审批中心的往返、`tools/list` 的账号作用域过滤归后续包；本轮只验证协议层纯函数。
- **未与真实 MCP server 互操作**：fixture 来自 §16-8 的样本，未对真实第三方 server 做握手与调用。
- **未跑 release build 与真机 transport 冒烟**：以 CI 的 verify/release 为准，本轮本机未执行。
- **未与真实授权服务器互操作**：PKCE/state/刷新用 fake 端点验证，未对真实 AS 跑授权码往返。
- **未接网关**：`token_ref` 配置字段与 HTTP client 的 401→刷新→重试链路归 M8.3-WP7 及后续包。
- **未接生产装配**：`src/mcp/bridge/` 目前只提供注册入口与 `Proc` 端口，网关侧 `mcp.<server>.*` 的真实装配与 401→刷新→重试链路归 M8.3-WP8 及后续包；resources/prompts 四工具（§8.4）已在本包落地。
- **M8.6-WP5 覆盖边界**：e2e 走真实 Gateway + IPC/bus + SQLite，但未装配 TUI 适配器（TUI 用例经
  `tui.input` IPC 提交）、未连真实 IMAP（email 用例把已解析正文直接投 bus，MIME 解析不在本包）；
  未观测 `/approve` 超时 deny 的完整 30s 路径（以既有 `command_approval_spec` 覆盖）。
