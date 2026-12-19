# M8 门禁记录（design.md §14 M8 展开勾稽）

> 环境：Windows 11 x64、Crystal 1.22.x `x86_64-pc-windows-msvc`、MSVC 14.44、sqlite3 3.45.1。
> 本机无 `make`，下表四条以等价命令执行（命令列同时给出 `make` 目标名）。
>
> 本文件由 **M8.3-WP2（#463）建立**，逐子期追加验收证据；**期级条件与 v0.6.0 判定于 2026-12-12
> 在 `c03cbbe` 收口时补**。口径沿用 `m7-gate.md`：允许「未实测」，不许编证据；引用一律用路径或 §锚，不用行号。

## 门禁调度四条（2026-12-12 在 `c03cbbe` 上执行）

| 命令 | 本机等价命令 | 结果 |
| --- | --- | --- |
| `make format-check` | `crystal tool format --check` | 通过（exit 0） |
| `make spec` | `crystal spec` | `1977 examples, 0 failures, 0 errors, 10 pending`（3:54） |
| `make lint` | `./bin/ameba --no-color` | `626 inspected, 0 failures`（6.9s） |
| `make release` | `crystal build --release --no-debug -o <tmp>/sebas src/main.cr` | 通过（164s，9,061,454 B） |

- 同 HEAD CI：run 48945823118 共 11 job 全 success（三平台 spec、三平台 release build、ameba、docs、
  verify、e2e static）。
- 10 条 pending = 日历真机 9 例（E.1#9 凭据未就绪）+ Windows symlink 特权 1 例，无新增。
- `./bin/ameba` 前须 `mkdir -p bin`：worktree 首次构建不带 `bin/`，直接 `crystal build -o bin/ameba`
  会以 `ld.exe: cannot open output file ...bin\ameba.exe: No such file or directory` 失败。
- 旧口径（`10b51ad`：1735 例 / 540 文件）已被本表取代；历史数字留在 `m7-gate.md` 与 PR 记录，不回填。

## M8.0–M8.2 包一览（证据段随包并入，本表收口核对）

| 包 | issue | 交付要点 | 证据位置 |
| --- | --- | --- | --- |
| M8.0-WP1 | — | 期级设计回写：Slack/Telegram 进渠道面，长连接优先 | `proposals/m8-channel-expansion-slack-telegram.md`（Accepted） |
| M8.1-WP1 | #235 | ChannelAdapter 扩展点：`InboundMessage` 增 `team_id`/`channel`/`ts`，凭据集命名 | `spec/channels/lark_spec.cr`、`slack_socket_mode_spec.cr` |
| M8.1-WP2 | #232 | 企微自建应用回调生产接线：验签→解密→receiveid→msgid 排重→总线；令牌缓存与热更新 | `src/channels/wecom/`、`spec/channels/wecom_*` |
| M8.1-WP3 | #233 | 企微 AIBot 长连接：`aibot_subscribe` 认证、ping/pong、事件回执；mock WSS 5 例 | `src/channels/wecom/aibot_longconn.cr`、`spec/channels/wecom_aibot_spec.cr` |
| M8.1-WP4 | #234 | 飞书 WS 长连接 + 回调装配 + 出站；两账号隔离 | `src/channels/lark/`、`spec/channels/lark_spec.cr` |
| M8.1-WP5 | #141 | Slack Socket Mode 收信（先落库→ACK→总线，重投补发）+ Web API 发送（1 msg/s、429 冷却） | `src/channels/slack/`、`spec/channels/slack_*` |
| M8.1-WP6 | — | email IDLE 健壮性：29 分钟重连、DONE 收尾、5 分钟兜底、5s→60s 退避 | `src/channels/email/`、`spec/channels/email_idle_spec.cr` |
| M8.1-WP7 | — | email 配置域与多账号装配 | `src/platform/config/schema.cr`、`spec/platform/config/` |
| M8.2-WP1 | #143 | 管理面与运维闭环：`accounts` 子命令 + `AccountsAdmin` + IPC/HTTP 五命令 | `spec/admin/accounts_admin_spec.cr`、PR #769 |
| M8.2-WP2 | #144 | 渠道矩阵文档、三份示例配置、spec 05 回写、版本 0.6.0 | PR #770、`examples/*.yaml` |
| M8.3-WP1 | — | 协议 spike 与 18 份 fixture | `spec/mcp/protocol/fixtures_spec.cr` |
| M8.6-WP1 | #653 | 命令注册表、统一入口与判定（elevated / 吃参 / 只读、引用剥离） | `src/platform/cli/command_registry.cr`、`spec/platform/cli/command_dispatch_spec.cr` |
| M8.6-WP2 | #654 | `/status` 只读聚合与归档会话放行 | `spec/platform/cli/command_dispatch_spec.cr`、`command_registry_spec.cr` |
| M8.6-WP3 | #655 | `commands:` 配置、白名单与聊天内 `/approve` `/deny` | `spec/platform/config/command_config_spec.cr` |
| M8.6-WP4 | #656 | `/new` 封段与 email 引用剥离 | `spec/platform/cli/command_e2e_spec.cr`、`06-session-memory.md` §6.3.2 |

## 期级条件与 v0.6.0 判定（2026-12-12）

期级验收条目取自 `spec/14-roadmap.md` §M8 与 `plan/wbs/m8-channels.md` 期门禁，逐条对账如下。

| # | 期级条目 | 判定 | 证据 / 缺口 |
| --- | --- | --- | --- |
| 1 | 同渠道 N 账号互不串扰（WeCom/Lark/Slack 各两账号） | 部分通过 | 有：`spec/channels/wecom_spec.cr`（两账号同渠道、A 的密文投 B 被 403）、`lark_spec.cr`、`slack_socket_mode_spec.cr` 各含两账号隔离例；缺：三渠道真机互不串扰 |
| 2 | 长连接三形态跑通、不新增公网 IP 依赖 | **通过（降级例外，2026-12-19 裁决）** | 三形态代码与 mock WSS spec 交付（M8.1-WP3/4/5），均免公网出站；真机未验按降级例外收口（见下节裁决），显式未验证项已列，release notes 随发版注明 |
| 3 | TokenProvider 抽象未破坏 | 通过 | `src/channels/common/token_provider.cr` + spec，全量绿 |
| 4 | 配置热更新覆盖新渠道 | 通过（spec 级） | `spec/platform/cli/messenger_wiring_spec.cr` 改形态 / 改凭据 / 删账号三例 |
| 5 | email IDLE 五要素 | 部分通过 | 有：代码与 `email_idle_spec` / `email_backoff_spec`；缺：真机长稳 |
| 6 | MCP 双向（tools/resources/prompts、OAuth2.1、进程树、热更新、三平台） | 部分通过 | 有：M8.3-WP2…WP9 九段、官方 TS SDK 1.32.2 实连（initialize/resources/prompts）、HTTP `/mcp` 挂 gateway 监听器（`mcp.server` 配置，工具面）、`tools/call` 经 gateway IPC 端到端（`spec/mcp/ipc_gateway_spec.cr`，真 IPC + 真 Executor）；缺：Python SDK（E.1#15） |
| 7 | 命令执行（默认关闭、双闸、超时杀树、64 KiB 截断） | 通过 | M8.4-WP1…WP4；`DEFAULT_OUTPUT_BYTES = 65_536`、hardline 先于 Approvals |
| 8 | 进程面板（三类来源一致、无 token 拒绝、terminate L3、TUI 分区） | 通过（假 provider） | M8.5-WP1…WP6；真实 OS 生产者与 Windows Job 句柄见「未实测」 |
| 9 | 斜杠命令四类 e2e | 部分通过 | M8.6-WP5 四条 e2e + 负例；真实 TUI 适配器 / IMAP / 30s deny 未观测 |
| 10 | 三平台 | 通过 | CI run 48945823118：spec×3 与 release build×3 全 success |
| 11 | 文档 / CHANGELOG / 版本号 | 部分通过 | docs FAIL=0；`shard.yml` 与 `src/version.cr` 均 0.6.0；**CHANGELOG 仍 `[Unreleased]`，发版 PR 转正** |

### 长连接降级裁决（Maintainer，2026-12-19）

**结论：三形态（企微 AIBot / 飞书 WS / Slack Socket Mode）本期以 mock/spec 证据按降级例外收口，期级条目 2 判「通过（降级例外）」。**

- **条款口径**：`m8-channels.md` 降级例外原文触发条件为「形态不可用」（官方 API 与调研不符无法按备选实现 /
  Crystal 侧无可用客户端）；本期实际情形是三形态代码与 mock WSS spec 均已交付（M8.1-WP3/4/5），卡点为
  #21、#22、E.1#13 外部凭据未就绪导致真机未验——系**扩展适用**该条款于「已实现未实测」情形，非条款原文情形。
- **裁决理由**：#21/#22 已于 2026-12-19 关闭（企微/飞书凭据就绪），但三形态齐备的真机收发验证仍缺 Slack 侧
  前置（E.1#13）；真机收发、隔离与长稳验证工作量大，归后续期按需补测转通过，不阻塞 v0.6.0。
- **附带条件兑现**：① 裁决记录写入本文件——本节即兑现；② 「长连接未验证」显式未验证项——本节与
  「未实测」清单已列；③ v0.6.0 release notes 注明三渠道长连接形态未验证——随发版 PR 兑现。
- **后续路径**：补真机证据转通过的可选路径保留（企微/飞书凭据已就绪，Slack 待 E.1#13）；后续期如补齐，
  在该期 gate 中升级判定。

### 判定

- **质量面**：format / spec / ameba / docs / release 四条 + 三平台 CI 全绿，无代码阻断。
- **门禁面**：期级 11 条中 6 条通过（含长连接降级例外，2026-12-19 裁决）、4 条部分、1 条随发版 PR 完成
  （CHANGELOG）。
- **结论**：**暂不进入 v0.6.0 发版流程**。解除顺序：CHANGELOG 转 `[0.6.0] - 日期` 并开新 Unreleased →
  本段终判回填（含 #850 证据）→ 终验复跑。

## M8.3-WP2 协议核心验收（#463）

契约：`docs/design/proposals/mcp-protocol-support.md` §4/§5；实现注见同文 §4.3。

| 验收项 | 证据（`spec/mcp/protocol/`） | 结果 |
| --- | --- | --- |
| 严格 JSON-RPC 2.0 帧：字段闭集、`jsonrpc` 版本、id 类型、请求/通知/响应互斥 | `jsonrpc_spec.cr`（6 例） | 通过 |
| 单帧 1 MiB / 单连接 16 MiB 上限，超限即 `limit_exceeded` | `jsonrpc_spec.cr` | 通过 |
| 受限 schema 子集：必需字段、闭合对象、enum、数值/长度/pattern 边界；未知关键字 fail-closed | `schema_spec.cr`（5 例） | 通过 |
| 工具/资源/模板/提示词类型与名称校验；内容块非文本只给 MIME 与字节摘要 | `types_spec.cr`（6 例） | 通过 |
| 列表信封 `ttlMs/cacheScope` 仅新版本接受 | `types_spec.cr`、`fixtures_spec.cr` | 通过 |
| 三版本协商；WP1 的 18 份 fixture 逐份过帧与 initialize 校验 | `negotiation_spec.cr`（5 例）、`fixtures_spec.cr`（5 例） | 通过 |

- 判别力：临时删「旧版本出现 ttlMs/cacheScope 即拒绝」守卫，`types_spec` 与 `fixtures_spec` 各 1 例立刻失败；
  恢复后 35 例全绿。

## M8.3-WP3 stdio Client 与进程生命周期验收（#464）

契约：`docs/design/proposals/mcp-protocol-support.md` §7.1/§7.2。证据：`spec/mcp/stdio_client_spec.cr` 5 例。

| 验收项 | 结果 |
| --- | --- |
| spawn → 握手 → 发现 → `tools/call` → stop 后进程退出 | 通过 |
| stdout 非协议行即销毁连接并降级 | 通过 |
| 停止时回收 server 派生的孙进程（5s 内消失） | 通过 |
| 进程退出后重连并重新发现能力（不复用旧快照）、空闲超时回收 | 通过 |

- 假 server 由 `spec/support/mcp_fake_server.cr` 用例内编译，三平台同一份源码；全量 `crystal spec` 绿。

## M8.3-WP4/WP5 传输与鉴权验收（#465/#466）

契约：`docs/design/proposals/mcp-protocol-support.md` §7.3（HTTP）、§10.1（OAuth 2.1）。

| 验收项 | 证据 | 结果 |
| --- | --- | --- |
| 现代无状态请求带 `MCP-Protocol-Version` / `Mcp-Method` 头；SSE 按事件解析 | `spec/mcp/streamable_http_spec.cr` | 通过 |
| 401 直接上抛；429 仅只读有界重试（2 次），写调用失败；私网/回环/重定向/超大响应拒绝 | 同上（9 例） | 通过 |
| Client 骨架：发现目录 + `tools/call`（无状态 POST） | 同上 | 通过 |
| resource 与端点不符拒绝；非 S256、非 https 授权端点拒绝（环回除外）；PKCE = S256 | `spec/mcp/auth_spec.cr` | 通过 |
| state 一次性且绑定 client/resource；回调只允许环回 http；`iss` 一致 | 同上 | 通过 |
| token 不跨 AS / 资源复用；秘密不进 inspect/错误；刷新失败 fail-closed；vault 按 ref 往返 | 同上（18 例） | 通过 |

- HTTP mock 为进程内 `HTTP::Server`（`bind_tcp 127.0.0.1:0`）；auth 用 `EncryptedFileVault` + 临时目录，fake 端点不触网。

## M8.3-WP6 工具桥接与治理验收（#467）

契约：`docs/design/proposals/mcp-protocol-support.md` §8。证据：`spec/mcp/bridge_spec.cr` 9 例。

| 验收项 | 结果 |
| --- | --- |
| 默认 Effectful/High/NetWrite，描述标记不可信 | 通过 |
| L3 不可逆未批拒绝（Executor 接线）；schema 预校验先于远端调用 | 通过 |
| 输出截断并标记；非文本给摘要 | 通过 |
| 命名冲突直接拒绝（不覆盖、不加后缀） | 通过 |
| 远端提示不降级，宿主显式覆盖才可降为 Safe/ReadOnly；destructive 提示把降级顶回 NetWrite | 通过 |
| 白名单裁剪只保留放行项（fork 衰减同一口径） | 通过 |

## M8.3-WP7 Resources 与 Prompts 验收（#468）

契约：§8.4。证据：`spec/mcp/resource_prompt_spec.cr` 9 例。

| 验收项 | 结果 |
| --- | --- |
| 具体 URI 与模板展开 URI 均可读；未知 URI/不匹配模板拒绝；scope 越权拒绝 | 通过 |
| 读取受字节上限约束（超限拒绝、未超限放行） | 通过 |
| `resource.list/read`、`prompt.list/get` 四工具：不可信标记、模板不执行、未知报错 | 通过 |

- 命名 `mcp.<server>.resource.list|read`、`mcp.<server>.prompt.list|get`，由 `Naming.generic` 分层校验。

## M8.3-WP8 MCP Server Facade 验收（#469）

契约：§9。证据：`spec/mcp/server_spec.cr` 9 例、`spec/mcp/ipc_gateway_spec.cr` 4 例。

| 验收项 | 结果 |
| --- | --- |
| 未授权 principal 拒绝（Bearer 未知/缺失 → 401） | 通过 |
| `tools/list` 按 principal 白名单过滤；`tools/call` 经 Executor（生产路径 IPC `mcp.tools.call` → gateway Executor） | 通过 |
| `tools/call` 经 gateway IPC 端到端（Facade → IpcExecutor → 真 IPC server → 真 Executor，不 mock 任一跳） | 通过（`ipc_gateway_spec.cr`；`event_id` 跨边界为 `ext:"1"`） |
| 不直接打开 SQLite（Facade 无 Store 参数，`sebas mcp serve` 只持 IPC client） | 通过（结构约束） |
| resources/prompts provider 与 IPC 薄桥（真 TCP 假 gateway） | 通过 |

- 2026-12-12 补：端到端已由进程内真装配补齐——IPC token 不符时桥接返回错误结果而非静默降级，
  principal 白名单外工具在 Facade 层 403、不落到 Executor。TS SDK 实连仍只覆盖
  initialize/resources/prompts。
- 2026-12-12 补：HTTP `/mcp` 已挂 gateway 监听器（契约 §9.1）——`mcp.server` 配置 + vault `token_ref`，
  独立 Bearer 鉴权先于 Admin token 闸；首版只暴露工具面（resources/prompts 需 catalog，契约 §6 未定义
  gateway 侧来源，按空集返回）。`sebas mcp serve` 仍保留为独立进程形态。

## M8.3-WP9 硬化与三平台验收（#470）

契约：§11–§15。证据：`spec/mcp/interop_spec.cr` 7 例、CI。

| 验收项 | 结果 |
| --- | --- |
| Server 侧互操作（2025-06-18 / 2025-11-25 帧形状） | 通过 |
| 秘密不泄露（TokenAuth 只存 SHA-256；日志与 inspect 不打 token） | 通过 |
| 示例配置与用户文档（`examples/mcp/`） | 通过 |
| 三平台 spec（PR #703/#704 CI） | 通过 |
| 热更新 generation / drain / 指标 / 管理命令 | 未实测（本包未落地运行时） |
| 官方 Python/TypeScript client 实连 | 部分通过（TS SDK 1.32.2 已连：initialize/resources/prompts；Python SDK 未测） |

## M8.4-WP1 配置面与 hardline 双闸验收（#496）

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| `command:` 块缺省关闭（含 `shell.enabled`）、`approval.mode` 缺省 `manual` | `spec/platform/config/command_config_spec.cr` | 通过 |
| 非法 `approval.mode`/`shell.kind`/超时上限/并发/输出字节加载期拒绝 | 同上 | 通过 |
| `rm -rf ./build` 放行、`rm -rf .` 与 `rm -rf /` 拒绝；`-fr`、`--recursive --force` 等价命中 | `spec/orchestration/command_rules_spec.cr` | 通过 |
| 引号不闭合、尾随转义、空 token、未知选项 fail-closed | 同上 | 通过 |

## M8.4-WP2 命令执行器与进程治理验收（#497）

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| argv 形态不经 shell、退出码非零当正常结果；可执行缺失转 `spawn_error` | `spec/tools/command_runner_spec.cr` | 通过 |
| 输出超限截断并置 `truncated`（stdout/stderr 各 64 KiB） | 同上 | 通过 |
| 到点先杀树再 terminate，标记 `timed_out`（POSIX 用唯一标记断言孙进程回收） | 同上 | 通过 |
| cwd 三层校验：上跳/绝对/盘符拒绝、root 内子目录放行、symlink 逃逸拒绝 | 同上 | 通过 |
| stdin 默认关闭；`command.enabled=false` 不注册、shell 未开拒绝、白名单外拒绝 | 同上、`spec/tools/command_tool_spec.cr` | 通过 |
| 主对话 turn 结束把 ledger 写回 task.effects | `src/agents/runtime.cr`（`persist_turn_effects`） | 通过（全量 spec） |

- 未实现：Windows 内存上限与 CPU 秒数（Job Object 只承载回收）；stdin 有界；`setpriv` 降权。

## M8.4-WP3 审批接线与工具面装配验收（#498）

| 条目 | 证据 | 结果 |
| --- | --- | --- |
| L3 声明：`Irreversible` + `High` + `Effectful`，`reuses_approval_memo?` 为 false | `spec/tools/command_approval_spec.cr` | 通过 |
| 规则闸先于审批：hardline 命中直接拒，`approvals.pending` 为空（`mode: "off"` 下仍拒） | 同上 | 通过 |
| 无人值守直接 deny 不进 pending；同一命令两次调用各需一次批准（无 memo） | 同上 | 通过 |
| 摘要含 `mode/cwd/command`，超 512 字符带「仅可拒绝」标记；deny-only 时 approve 无效 | 同上、`spec/orchestration/approvals_spec.cr` | 通过 |
| 管理面序列化带 `deny_only`，TUI 收起批准入口；默认关闭不可见、agent 未放行被移除 | `spec/admin/tui/widget_spec.cr`、`spec/tools/command_registry_spec.cr` | 通过 |
| reception `READ_ONLY_TOOLS` 与 fork `DEFAULT_READ_ONLY` 不含 `command.exec`；热更新下一 turn 生效 | `spec/tools/command_registry_spec.cr` | 通过 |

- 装配口径：`Tools::Command.apply_face` 在 `command.enabled` 为真时注册，且**先注册再 `restrict_to`**——
  顺序颠倒会让命令工具绕过 `tools.allow`；`command.exec` 不进 `Tools.default_registry`。

## M8.4-WP4 三平台验收与文档回写（#499）

- 平台矩阵：ubuntu 24.04（docker `crystallang/crystal:1.22.1`）30 examples / 0 failures，argv 与 shell
  往返通过；macOS 随 CI 全量绿；Windows 11 本机 41 examples / 0 failures（runner/tool/e2e/approval/config/rules），
  `chcp 65001` 下中文往返正确。
- 命令路径：argv / shell 成功、`rm -rf .` hardline 拒绝与 `rm -rf ./build` 放行对照、白名单拒绝、
  超时杀树（POSIX 3s 内无幸存者、Windows Job 级联）、并发闸、UTF-8 替换解码、热更——全部通过。
- §12 三项裁决已回写契约：Windows 默认 `cmd.exe`（`auto` 缺省，POSIX → `/bin/sh -c`）；`max_concurrent`
  超限立即拒绝（`command_busy: n/m`）；主对话 ledger 每 turn 新建、轮内累积、每次执行后写回 `effects`。
- 用户文档：`examples/config.example.yaml` 增 `command:` / `approval:`；README 增「Local command execution」。

## M8.5-WP1 进程登记表与受控终止验收（#587）

- 契约：`09-admin-protocol.md` §9.2 进程域——`processes.list` / `processes.terminate` 均要 token（读也认证的
  唯一显式例外），`process_id` 命名理由，`args_summary` 服务端构造。
- 实现：`src/platform/process_registry.cr`（id 单调不复用、运行表 + 最近 50 条环、`finish` 幂等、`terminate`
  五态、事件不携输出）、`src/admin/ipc/process_commands.cr`、`src/admin/ipc/server.cr` 接线。
- 证据：`spec/platform/process_registry_spec.cr` 9/9、`spec/admin/process_admin_spec.cr` 6/6（无 token 拒绝、
  512 截断、unattended deny 不产生 pending、deny/approve、未装配报错）。
- 审批：`processes.terminate` 走 L3、`reuse_memo: false`；`args_summary` 只由服务端从登记表构造。

## M8.5-WP2/WP3/WP4 三来源接入登记表验收（#588/#589/#590）

| 来源 | 实现 | 证据 |
| --- | --- | --- |
| `command.exec` | `src/tools/command/runner.cr` spawn 登记、`ensure` 注销、`bytes_out` 累加、终态原因 | `spec/tools/command_runner_registry_spec.cr` 6/6（运行中可见、注销配对、timeout/terminate、4 KiB 截断后仍计数、spawn 失败不登记） |
| 插件 runner | `src/plugins/runner.cr` 在 `track_call_root`/Job 指派后登记，`source=plugin:<id>`；`ensure` 按五态写终态 | `spec/plugins/runner_registry_spec.cr` 5/5（正常/超时/崩溃/协议违规/并发独立） |
| MCP stdio | `src/mcp/client/stdio_client.cr` 连接就绪登记、`stop`/`degrade!`/`reconnect!` 注销，重连新 id | `spec/mcp/stdio_client_spec.cr` 8/8（`activity` idle↔busy、崩溃即注销、重连不复用） |

- 两维状态：`Entry.activity`（`idle|busy`，登记即 `idle`）与进程级 `state` 正交；`processes.list` 载荷增 `activity`。
- 回归：`command_runner_spec`、`command_tool_spec`、`process_registry_spec`、`plugins/`、`mcp/` 同批全绿。
- 未实测：Windows Job 句柄只以 `job:0x<addr>` 不透明串登记，未在真机跑配对断言（以 CI windows spec 为准）；
  插件 `owner_ref` 恒 null 是首版口径。

## M8.5-WP5 TUI 进程面板验收（#591）

- 契约：`09-admin-protocol.md` 进程域 + TUI 分区、`tui-acceptance.md` 第 22–28 条。
- 实现：`src/admin/tui/process_data.cr`、`console_state.cr`（集合/展开焦点/终止确认）、`widget/process_panel.cr`
  （折叠计数行 / 展开行 / 七项详情 / 窄终端配额）、`widget/composer.cr`（左栏贴底、`< 80` 列不出详情）、
  `app.cr`（`Ctrl-P`、`↑↓`/`Esc`/`t`+`y`、事件增量、tick 对账、`processes.terminate` 发包）、`app_input.cr`。
- 键位迁移：`Ctrl-P` 由「分身回上游」改为进程分区开关，分身移至 `Ctrl-U`（两份规格同步）。
- 证据：`spec/admin/tui/process_panel_spec.cr` 7/7；`spec/admin/tui` 195/195。
- 范围外：HTTP `/api/v1/processes/*` 镜像未做；不推送输出流、不落库历史。

## M8.5-WP6 端到端验收与文档回写（#592）

- 契约：`09-admin-protocol.md` §9.2、`tui-acceptance.md` 第 19–28 条、`command-execution.md` §7、
  `tui-agent-view.md` §3.2.1；只做验收与文档回写，不改 `src/`。
- 端到端 12 项全通过（四来源同活跃、`source` 三形态、`owner_ref` 语义、无 token 拒绝、载荷不含输出、
  `terminate` L3、`args_summary` 回传被拒、memo 重放不可绕过、无人值守 deny、TUI 交互、`src/platform/`
  零 sessions 引用、CHANGELOG 条目）；本机 6 份 spec 同批 `41 examples, 0 failures`。
- 文档回写：`09-admin-protocol.md` §9.2、`tui-agent-view.md` §3.2.1、`13-module-layout.md`、
  `plan/wbs/m8-processes.md`、`plan/wbs/README.md`、`development-plan.md`、本文件、`CHANGELOG.md`。
- 范围外：HTTP `/api/v1/processes/*`；Windows 上 `command.exec` 无 Job 句柄（按 pid `TerminateProcess`）；
  三平台门禁以 CI 为准。

## M8.6-WP5 端到端验收与文档回写（#657）

- 契约：`chat-slash-commands.md` §8/§11、`m8-commandset.md` M8.6-WP5；四条 e2e + 失败路径 + 文档回写，不改 `src/`。
- 端到端 5 项全通过：TUI 活跃 turn 中间 `/stop` 轮边界生效；email 引用块中 `/stop` 不触发；未授权 `/approve`
  拒绝且无 memo；未知命令回执不写 transcript 不入 LLM；提交记录缺失/损坏不误触发。
- 证据：`command_e2e_spec` 5/5；当时全量 `crystal spec` 1925 examples 0 failures；format/ameba/docs 全过。
- 文档回写：`06-session-memory.md` §6.3.2、`09-admin-protocol.md` §9.2（`commands.list` 匿名读）、本文件、
  `CHANGELOG.md`；Proposal §5.4/§4.5 由 Scribe 同步。
- 范围外：不新增命令或行为；P1（`/queue`、`/btw`、`/archive confirm`、控制行过滤、TUI 补全）不做。

## M8.7 扫码 onboarding 验收（#820–#825，2026-12-19）

契约：[channel-qr-onboarding.md](../proposals/channel-qr-onboarding.md) §5/§6；各包交付记录见
[plan/wbs/m8-onboarding.md](../plan/wbs/m8-onboarding.md)。WP5 只做验收、安全核验与文档回写，不改 `src/`。

### 各包交付一览（证据随包并入 WBS 交付记录）

| 包 | issue | PR | 交付要点 | spec 证据 |
| --- | --- | --- | --- | --- |
| M8.7-WP1 | #820 | #838 | 状态机十一态、attempt 单活、取消幂等、自带 QR 编码器（与 node `qrcode` 参考向量差分） | `spec/platform/onboarding/state_spec.cr`、`qr_spec.cr`（29 例） |
| M8.7-WP2 | #821 | #839 | 飞书设备授权适配器（白名单、RFC 8628 六态、域切换一次、addons gzip+base64url） | `feishu_spec.cr`（20 例） |
| M8.7-WP3 | #822 | #840 | 企微智能机器人适配器 + `bot_id` 新字段与 `corpid` 读回退 | `wecom_spec.cr` 21 例、`wecom_aibot_credentials_spec.cr` 6 例、`wecom_aibot_spec.cr` +1 例 |
| M8.7-WP4 | #823 | #841 | Landing 落地服务（先 vault 后配置、回滚、五态回执、探测）+ setup 扫码分支 + Flow | `flow_spec.cr` 6 例、`landing_spec.cr` 11 例、`wizard_spec.cr` +1 例；CLI `accounts create --qr` 由 #849（PR #862）、admin `onboarding.begin/poll/cancel` 由 #867（PR #868）补齐 |

### WP5 机器侧核验（2026-12-19，Windows 11 本机；feishu/wecom 均走真实网络）

驱动与原始日志在本机 gitignored `.sebas-agent/evidence-825/`（不入库）；本表为结论，复现口径见 PR #825 描述。
替代段均如实标注：探测失败用例的「扫码授权段」用脚本化 Provider 回放 Authorized（真实授权须真机扫码），
凭据为驱动生成的假值，探测走真实平台端点；网络中断用例在 2 次真实 poll 后注入传输层故障
（本机无管理员权限/容器环境，无法安全制造真实断链），故障路径与真实断链共用同一 `poll_once` rescue 语义。

| 验收项 | 判定 | 证据 |
| --- | --- | --- |
| 端点白名单 | 通过 | 8/8 拒绝：lark/wecom 对 `evil.example.com`、伪装域、跨平台域均构造期抛 `EndpointNotAllowedError`；poll 域越界在请求前拒绝（feishu.cr/wecom.cr 双处校验） |
| answers.json 禁止秘密 | 通过 | 真实解析：含 `secret` 键的 answers 被拒（`secrets must not appear in answers`）；`credential_refs` 豁免且仅收 `keyring:` 值 |
| 探测失败 | 通过 | 真实探测：飞书 `tenant_access_token` 假凭据 → `code=10003`；企微 WSS `aibot_subscribe` 假凭据 → `errcode=853000`。回执 `Unverified`「已保存、连接未验证」、exit 0；配置仅 `keyring:` 引用（0 明文）、vault 密文扫描无敏感明文 |
| 默认访问策略 | 通过 | `creator=nil` → 不写绑定 + 提示「不会放行任何发送者」；`creator=open_id` → binding `peer=创建者`。企微现版不解析创建者标识 → 恒 deny-all（见未实测第 3 条）；群聊 `chatid` ≠ 创建者 `open_id`，路由无匹配即丢弃 + 审计（§10.1 首行） |
| 失败路径·取消 | 通过 | 两平台真实 begin + 3/4 轮真实 poll 后 cancel → `Cancelled`、凭据空、运行目录逐文件哈希零变化 |
| 失败路径·过期 | 通过（两平台真实） | wecom 400 次真实 poll（约 20 分钟）→ `Expired`「二维码已过期且刷新达上限」（刷新 3 次耗尽）；lark 2880 次真实 poll（约 2.4 小时，平台单轮 `expires_in` 明显长于企微，同样走完 4 轮刷新周期）→ 同一终态。两平台均零残留、设备码不落盘 |
| 失败路径·网络中断 | 通过（注入标注） | 两平台真实 begin + 2 次真实 poll 后注入 IO 错误 → `Failed`、零残留、设备码不落盘 |
| 失败路径·拒绝 | spec 级通过，真机未复现 | `flow_spec` denied 终态、`feishu_spec` `access_denied`、`wecom_spec` `fail→Denied`、admin `onboarding_service_spec` denied 即收会话；真机点「拒绝」未留证，Maintainer 2026-12-19 按现有证据收口（未实测第 2 条） |
| 安全核验 | 通过（含一项口径澄清） | 飞书 `device_code` 全程内存——真实流程全部终端输出中出现 0 次（`verification_url` 仅含 `user_code`）；企微 `scode` 为**二维码载荷内嵌参数**（`…/ai/qc/c?s=<scode>`），终端/管理台展示该 URL 属协议必需——日志、回执、异常消息、answers 均不含（实测 URL 外全部 CLEAN）；重放面口径回写 `10-security.md` §10.5 |
| 全量门禁 | 通过 | `crystal spec` 2375 examples 0 failures 0 errors 11 pending（random seed 22848）；`crystal tool format --check` 通过；ameba 708 inspected 0 failures；`ruby tools/check_docs.rb` FAIL 0（WARN 58，均为既有）；release 本机 Windows 构建通过，三平台以 PR CI 为准 |

### 真机补测（2026-12-19，Maintainer，macOS 本机）

`accounts create --qr` 真机扫码，`tee` 逐步留痕，日志附件见 issue #825 评论（lark-scan.log / wecom-scan.log）：

- 飞书（01:15 UTC）：终端渲染二维码 → 手机扫码「授权成功。feishu.cn」→「扫码落地 lark/qr-scan-e2e：
  accepted：账号已写入并探测通过」。
- 企微（01:17 UTC）：终端渲染二维码（载荷含内嵌 `scode`，§10.5 协议必需展示件）→「授权成功。wecom」→
  「扫码落地 wecom/qr-scan-e2e：accepted：账号已写入并探测通过」→ 回执再现「平台未返回创建者标识…
  不会放行任何发送者」（deny-all 口径真机再证，登记位②）。
- 日志秘密核验：飞书 `device_code` 不出现在日志（仅 `user_code`）；企微 `scode` 仅出现在二维码载荷 URL；
  `aibot_secret` 等秘密全程未出现——与 §10.5 口径一致。

验收行「两平台真实扫码各成功一次，全程录屏或逐步记录」以满足（逐步记录）；「五条失败路径」中
取消/过期/网络中断/探测失败四条见上表，拒绝路径真机未复现（见本节未实测第 2 条）。

### 文档回写（本卡 diff）

- `05-multi-account.md` §5.5：aibot 凭据表改为 `bot_id`/`corpid` 二选一 + `aibot_secret`，扫码路径落 `bot_id`、
  手工路径问 `corpid`、Loader 组校验与适配器回落口径。
- `09-admin-protocol.md`：`accounts create --qr` 与 `onboarding.*` 的「终端输出不含设备码」精化为
  「日志/回执/异常不含；`verification_url` 本身按协议展示，企微内嵌 `scode`」，链 §10.5。
- `10-security.md` 新增 §10.5：设备码生命周期（两平台差异）、凭据落地顺序与形状、answers 禁秘密、
  失败零残留、默认访问 fail-closed。
- `14-roadmap.md` M8 行：M8.7 子句加交付与证据锚（本节）。
- `docs/design/README.md` 提案索引：`channel-qr-onboarding.md` 行已于提案合入时登记，本卡核对无变更。

### 登记位（超出本卡范围，不动 `src/`）

- **企微瞬态错误终态化**：expire 首次复现在第 92 次 poll 以 `Failed` 终止（当时未捕获 detail），同日重跑
  400 次 poll 正常到达 `Expired`。疑似平台侧单次非 2xx/errcode 被 `wecom.cr` 的
  「errcode 非 0 即 `RegistrationError`」映射为终态，缺瞬态重试容差。位置：`src/platform/onboarding/wecom.cr`
  poll 映射；代价：偶发网络抖动会把整个扫码会话打死；建议：区分可重试 errcode（如系统繁忙）映射 `Waiting`
  并设重试上限。归 Maintainer 裁决是否开卡。
- **企微创建者标识未接入**：`Wecom::Provider` 恒不设 `creator`（默认 nil），扫码建群/单聊默认全拒。
  **真机已观察**（2026-12-18/19 两平台扫码）：企微落地回执即出现「平台未返回创建者标识…不会放行任何
  发送者」，与 `wecom.cr` 协议注释一致（`query_result` 仅回 `bot_info.botid/secret`，协议无创建者字段）；
  现行兜底=手工配 `bindings`（peer=企微成员 userid，可从网关 audit 日志抄取，热生效）。
  `query_result` 原文是否存在未文档化的创建者字段仍未证伪——补测时一并核对；若证实有，另开卡补映射。

### 未实测（诚实记录）

1. ~~两平台真实扫码补测~~ **已补**（2026-12-19，Maintainer 真机 `accounts create --qr`，`tee` 逐步留痕，
   日志附件见 issue #825 评论）：两平台各一次「终端二维码 → 手机扫码 → 自动写配置 → 探测成功」，
   企微回执再现 deny-all 口径——证据并入上文「真机补测」小节。
2. **拒绝路径真机**：未复现。补测仅覆盖两平台成功链路，扫码点「拒绝」的端到端留证未取得；
   spec 四处已覆盖（见上表「失败路径·拒绝」行），Maintainer 2026-12-19 按现有证据收口。
3. **企微 `bot_info` 创建者字段**：真机扫码（12-18/19）已证实落地回执为「平台未返回创建者标识」、
   协议注释无该字段（登记位②）；`query_result` 原文抓包核对仍未做，未文档化字段未证伪。
4. **企微 `query_result` 第三方持有 scode 行为**：仅持 `s` 的第三方在他人授权后能否取到凭据，平台侧行为未实测；
   文档已按 §10.5 如实标注重放面。
5. ~~飞书真实等待过期~~ **已补**（2026-12-19）：lark 2880 次真实 poll（约 2.4 小时）真实到达 `Expired`
   （刷新 3 次耗尽），零残留、device_code 全程内存（真实输出出现 0 次）——证据并入上表「失败路径·过期」行。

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
| 七命令双传输同形 | 通过（create/rotate 经 IPC 受缺陷阻塞，见登记位①） | list/status/enable/disable/delete/update/rotate：HTTP JSON 回执与 CLI 表格/`ok` 回执语义一致；create/status/update/rotate 另有 HTTP 全 JSON 断言 |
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

- **IPC 帧控制字段泄漏进写命令 params（缺陷，须另开卡修）**：IPC 客户端把载荷平铺进帧顶层（`{type, id, channel, ...}`，
  `src/admin/tui/client.cr` `request`），服务端 `service_response(frame)` 把整帧 `frame.data` 作为 params 传服务层——
  带闭集校验的写命令经 **IPC/CLI** 全部 400 `unknown fields: type, id`（HTTP 路径无帧字段不受影响；enable/disable/delete/
  status/list 无闭集校验故 IPC 可用）。位置：`src/admin/ipc/server.cr` `service_response`（params 应剥 `type/id`）与
  `src/admin/tui/client.cr`（载荷入 `data` 键）。代价：七命令的 CLI/IPC 写面当前不可用（HTTP 面完好），双传输同形在写命令上不成立。
  建议：服务端剥帧控制字段后透传，补 IPC 层写命令回归 spec。**本卡 E2E 的 create/rotate 双传输对照以 HTTP 为准，CLI/IPC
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

`#144`（M8.2-WP2 发版准备）依赖链中的期级前置在本节落定后全部有 gate 证据：M8.3-WP9（§M8.3-WP9）、M8.4-WP4
（§M8.4-WP4）、M8.6-WP5（§M8.6-WP5）、M8.7-WP5（§M8.7）、M8.8-WP5（本节）——**M8 全部工作包收口，v0.6.0
发版前置可对账**；CHANGELOG 转正与 release notes 注明事项归发版 PR（期级条目 11，见「期级条件与 v0.6.0 判定」表）。

### 未实测（诚实记录）

1. `accounts create --qr` 的真机扫码链路已在 M8.7-WP5 真机补测覆盖（同一 Landing 写路径）；本卡 E2E 以
   脚本化 Provider 注入（`AccountsQr.run` 注入缝）验证 CLI 编排 Accepted/Unverified/Duplicate/Rejected/Failed
   五态与零落盘失败路径——与 `accounts_qr_spec` 同缝，不再重复真机扫码。
2. IPC 写命令面（create/rotate）受登记位①缺陷阻塞，修复卡落地后需补 IPC 侧双传输对照（HTTP 侧证据已齐）。
3. 三平台（ubuntu/macos）以 PR CI 为准；本节 E2E 证据产自 Windows 11 本机。

## 未实测（诚实记录）

- **长连接真机**：企微 AIBot、飞书 WS、Slack Socket Mode 只有 mock/spec 证据；真机依赖 #21、#22、E.1#13。
  2026-12-19 Maintainer 已按降级例外裁决收口（见「长连接降级裁决」节），真机补测转通过路径保留。
- **WeCom 两账号隔离**：spec 尚无对应例，三渠道真机互不串扰未测。
- **email IDLE 真机长稳**：代码与 spec 覆盖五要素，30 分钟级真机稳定性未测（`15-risks.md` §15.1 已列）。
- **MCP gateway 挂载的 resources/prompts**：`/mcp` 已挂 gateway（工具面），resources/prompts 因契约未定义
  gateway 侧 catalog 来源按空集返回；`sebas mcp serve` 仍保留独立形态。
- **MCP 真实互操作**：官方 TypeScript SDK client（`@modelcontextprotocol/sdk` 1.32.2）已实连 `sebas mcp serve`：
  `initialize` → `resources/list` → `resources/read` → `prompts/list` 全通过（资源正文与提示词名一致）。
  实连发现并修复一处协议缺陷：无 `id` 的通知帧（`notifications/initialized`）原先返回 400 Invalid Request，
  现按 Streamable HTTP 口径返回 202 且无响应体（`src/mcp/server/facade.cr` + `spec/mcp/server_spec.cr` 两例）。
  仍缺：Python SDK 与第三方 server 握手（E.1#15）。
- **进程域真实生产者**：`command.exec`、插件 runner、MCP stdio 三来源已接，TUI 已接；HTTP
  `/api/v1/processes/*` 镜像归后续包；Windows `command.exec` 无 Job 句柄（按 pid 终止）。
- **未接网关与生产装配（MCP 桥）**：`src/mcp/bridge/` 只提供注册入口与 `Proc` 端口，网关侧 `mcp.<server>.*`
  装配、审批往返、`tools/list` 作用域过滤与 401→刷新→重试链路归后续包；本轮只验证协议层。
- **release 产物运行**：本机已跑通——`sebas version` → `sebas 0.6.0 (2e2e006a5bfc)` 退出 0，`--help` 列出
  `gateway/tui/setup/accounts/plugin/crashwrite`，无配置时 `accounts list` 报
  `config not found: C:\Users\ShiningRay\.sebas\config.yaml` 且退出 1（fail-closed）。Linux 按
  `release.yml` 口径静态链接（`-Wl,-Bstatic -lsqlite3 -lyaml -lpcre2-8 -lxml2 -Wl,-Bdynamic -lz -llzma -lm`，
  13,405,856 B）后在裸 `ubuntu:24.04` 容器跑 `./sebas-linux-static version` → `sebas 0.6.0 (91a0c3485138)`
  exit 0、`--help` 正常。macOS 产物与三平台 tag CI 仍以 `release.yml` 为准（本机无 macOS runner）。
- **M8.6-WP5 覆盖边界**：e2e 走真实 Gateway + IPC/bus + SQLite，但未装配 TUI 适配器、未连真实 IMAP、
  未观测 `/approve` 超时 deny 的完整 30s 路径（以 `command_approval_spec` 覆盖）。
