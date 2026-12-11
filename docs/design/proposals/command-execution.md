# 本地命令执行工具：argv 边界、审批与进程治理

> 状态：**accepted**（2026-12-03 定稿）；实现排期 M8.4，工作包见 `docs/design/plan/wbs/m8-command.md`。
> Tracking：[#493](https://github.com/ShiningRay/sebas/issues/493)；[裁决评论](https://github.com/ShiningRay/sebas/issues/493#issuecomment-7370954815)。
> 修订记录：2026-12-03 初稿（Proposal issue #493）；同日 Maintainer 裁决 Q1 取 B、Q2–Q6 取 A 并排期 M8，本文按裁决落定正文。
> 本文职责：定义 `command.exec` 的首版形态、配置形状、审批与 hardline 口径、进程与资源边界、非目标与验收口径；不写工作包拆分（见 WBS）。

## 1. 背景与现状

Sebas 当前没有任何执行外部命令的能力，agent 无法完成跑测试、构建、git 操作、查看系统状态这类需要调用本机可执行文件的任务。

现状核实（origin/main，2026-12-03）：

- 工具面只有 `message.send`、`memory.search`、`memory.save`、`session.read`、`file.write` 五个（`src/tools/executor.cr` 的 `default_registry`）。`src/tools/` 下只有 executor、file_write、fork_tool、registry。
- §10.3 已预留「危险命令审批」：`approval.mode`、`deny` 黑名单、`command_allowlist`、hardline blocklist；`src/orchestration/approvals/approvals.cr` 的 `HARDLINE_PATTERNS` 已含 `rm -rf /`、fork bomb、`Format-Volume` 等模式。唯一消费者是 L3 不可逆工具门（`src/tools/executor.cr` 的 `irreversible_gate?`），不存在命令执行器。
- 路线图 M0–M8 无命令执行条目；最近的相关件是 M7.6 网页搜索/抓取（只读 HTTP）与 M8.3 MCP（stdio Client 管理 MCP server 子进程，`command`/`args` 是受信任运维配置的 argv，不是模型可任意调用的工具）。
- 可复用件：`src/platform/process_tree.cr`（POSIX `setpgid` 立组、`pgrep -P` 递归枚举、进程组清扫；Windows 每调用 Job Object，`KILL_ON_JOB_CLOSE` + 内存上限）、`src/plugins/runner.cr`（watchdog 超时、stderr 独立 fiber 排水、POSIX `ulimit -v/-t`、Windows Job 指派）。二者都是插件解释器专用，不是通用执行器。

## 2. 目标

1. 提供 `command.exec` 工具，把一次调用映射为一个本机进程。
2. 默认关闭：只有顶层 `command.enabled` 为真且 agent 的 `tools.allow` 放行时才可见。
3. 每次调用走 §10.3 审批链，审批卡展示完整命令；展示不全只给 Deny。
4. 执行有界：cwd 受限、超时必杀、输出截断、并发上限、进程树回收、POSIX 资源上限。
5. 三平台行为一致或差异显式：POSIX 与 Windows 各自的 shell 形态写进文档，不靠隐式假设。
6. 结果可审计：退出码、耗时、截断状态与审批凭证可追溯；日志不记录输出全文。

## 3. 非目标

- 不做 PTY、交互式程序、全屏 UI（`ssh` 登录、`vim`、`top` 之类）。
- 不做容器、VM、namespace 或网络隔离；本工具无法阻止命令访问网络，文档显式警示。
- 不做跨主机的远程执行；只在本机进程内发起。
- 不改 `Plugins::Runner` 的 NDJSON 协议，不把插件解释器复用为命令通道。
- 不把命令执行包装成「只读工具」绕过审批：首版一律 L3。
- 不做命令结果的全量落盘与回放（截断即止）。

## 4. 形态：argv 与 shell 双模（Q1=B）

首版同时交付两种形态，由调用参数选择：

| 形态 | 调用形状 | 默认 | 实现 |
|---|---|---|---|
| argv | `{"command": "crystal", "args": ["spec"], "cwd": "."}` | 可用 | `Process.new(command, args)` 直接 spawn |
| shell | `{"command": "crystal spec \| tail -5", "shell": true, "cwd": "."}` | **关闭** | POSIX `/bin/sh -c`；Windows `cmd.exe /c`（`shell_kind: powershell` 时改用 `powershell -NoProfile -NonInteractive -Command`） |

约束：

- `shell: true` 需要 `command.shell.enabled: true` 二次开关才生效；只开 `command.enabled` 不放开 shell。未开时该参数返回 `shell_disabled` 错误，不降级为 argv 解释。
- argv 形态下 `command` 必须是单个可执行文件名或路径，不含空格；`args` 为数组。宿主不把任何用户输入拼进 shell 字符串。
- shell 形态是显式二阶能力：平台差异（引号、编码、内置命令、退出码语义）在文档与审批卡中标明。
- Windows 的默认 shell kind 已定为 `cmd.exe`（缺省 `kind: auto`，见 §12-1）；PowerShell 经显式 `pwsh` / `powershell` 可选，二者都必须有可运行的 spec。两平台都在脚本前注入 UTF-8 会话前缀，输出按 UTF-8 解码、非法序列替换，退出码取 shell 返回码。

## 5. 配置形状

新增两个顶层配置块：`command:` 承载执行策略，`approval:` 承载审批默认（Q4=A）。agent 侧仍只用既有 `tools.allow` 表达暴露。

```yaml
command:
  enabled: false                 # 默认关闭
  workspace_root: "."            # 首版单 root（Q5=A）
  allowed_commands: ["crystal", "shards", "git"]
  allowed_roots: ["."]           # cwd 允许范围，相对 workspace_root 解析
  env_allowlist: ["PATH", "HOME", "LANG", "TZ"]
  timeout_ms: 60000
  max_timeout_ms: 300000
  max_output_bytes: 65536        # 64 KiB（Q6=A）
  max_concurrent: 2            # 同进程在途命令上限；超限立即拒绝（§12-2）
  shell:
    enabled: false               # 默认关闭
    kind: auto                   # auto | bash | sh | cmd | pwsh | powershell

approval:
  mode: manual                   # manual | smart | off
  timeout_seconds: 300
```

规则：

- `command.enabled` 为假时工具不注册，`tools.allow` 写它也无效果。
- `allowed_commands` 是精确白名单：按可执行文件 basename 精确匹配，路径形态取 basename 后比较；不在白名单即拒绝，不依赖黑名单兜底。
- `allowed_roots` 只接受 `workspace_root` 下的相对路径；cwd 解析后必须落在允许 root 内。
- `env_allowlist` 只从宿主环境继承列出的键；不得继承 keyring、token、DSL 注入的任何凭据变量。
- 非法配置在加载期拒绝并保留旧配置（与既有热更新先验后换同口径）。
- `approval.mode` 是**新增配置面**，当前代码没有该配置项（`src/tools/registry.cr` 的 `ToolContext.approval_mode` 默认 `"deny"`，`src/agents/runtime.cr` 硬编码 `unattended=false, mode="deny"`）。本 Proposal 把词表收敛为 `manual | smart | off`，`"deny"` 不再作为合法配置值；解析失败 fail-closed 保旧值。

> **实现注（M8.4-WP1 #496）**：`command:` / `approval:` 块已落 `src/platform/config/schema.cr`（`command.enabled` 与 `command.shell.enabled` 缺省均 false，`approval.mode` 缺省 `manual`）；加载期校验在 `src/platform/config/loader.cr`，非法 `approval.mode`（含旧值 `deny`）、`shell.kind`、超时上限、并发与输出字节计入配置错误，整份拒绝并保留旧配置。

## 6. 审批与 hardline

### 6.1 审批顺序

沿用 `Approvals::Center` 既有规则链：hardline deny > `off` 放行 > 无人值守 deny > 决策 memo > 超时 deny > 等待人工。本工具在 `irreversible_gate?` 之下声明 `SideEffect::Irreversible` + `Risk::High` + `ReplaySemantics::Effectful`，首版一律 L3（Q4=A）。

- `args_summary` 必须包含完整命令行与 cwd：argv 形态渲染为 shell-quoted 的单行展示串；shell 形态展示原样字符串。审批卡展示不全时只提供 Deny。
- 无人值守（cron / webhook / 事件触发）默认 deny，不因 `command.enabled` 放开。
- 决策 memo 使用现有 first-write-wins 机制；首版不为命令开「持久免询问」前缀授权。

### 6.2 hardline 双闸（Q2=A）

现有 `hardline?` 把工具名与参数 JSON 拼接后做子串匹配。argv 形态下参数是 JSON 数组，`rm` 与 `-rf` `/` 之间没有连续文本，多词模式会漏匹配——这是必须修的缺陷，不能留给实现自由发挥。

首版采用双闸：

1. **白名单闸**：`allowed_commands` 精确匹配可执行文件 basename；shell 形态下从命令串首 token 取可执行名（引号与转义后）。
2. **token 级 hardline 闸**：把 argv（或 shell 串解析后的 token 序列）归一化为「可执行名 + 关键 flag + 目标」的 token 列表，按规则匹配，不做朴素子串匹配。至少覆盖：
   - 递归删除根或家目录：`rm -rf /`、`rm -rf ~`、`rm -rf .` 及其等价 flag 顺序
   - 磁盘与分区破坏：`mkfs*`、`dd` 直写块设备、`format-volume`、`rd /s /q c:\`
   - 关机与重启：`shutdown`、`restart-computer`、`stop-computer`
   - fork bomb 与自复制
   - 解析不了引号或转义的命令串，fail-closed 直接拒绝

token 级规则放在 `Approvals::Center` 之外的新模块（如 `src/orchestration/approvals/command_rules.cr`），由审批前调用；硬规则不可被 `approval.mode=off` 或 memo 覆盖。单测必须含 `rm -rf ./build`（放行）与 `rm -rf .`（拒绝）的对照。

> **实施注（M8.4-WP3 #498）**：审批接线与工具面装配落点如下。
> ① 声明：`command.exec` 为 `SideEffect::Irreversible` + `Risk::High` +
> `ReplaySemantics::Effectful`，`reuses_approval_memo?` 为 false（§6.1「不为命令开持久免询问」）。
> ② 规则闸前移：`Tool#preflight` 在 `Executor#irreversible_gate?` 之前调用，`CommandTool`
> 覆写它以跑 `CommandRules` 白名单 + token 级 hardline；命中即拒，**不产生审批请求**。
> ③ 摘要：`Tool#approval_summary` 覆写为 `mode/cwd/command` 三行，超 512 字符打
> `（展示不全，仅可拒绝）` 标记；`Approvals.preview` 是唯一截断口径，`Approvals.deny_only?`
> 据此派生 `Request#deny_only`。
> ④ 只可拒绝：中心侧 `decide` 对 `deny_only` 的批准一律驳回（pending 保留待拒绝）；
> IPC `approvals.pending` 与 `approval.requested` 均带 `deny_only`；TUI 卡片据此收起 `y`
> 与点击批准位，提示行改为「参数展示不全，仅可拒绝」。
> ⑤ 装配：`Tools::Command.apply_face` 先注册再 `restrict_to`，`command.enabled` 为假时
> **不注册**；`command.exec` 不进 `Tools.default_registry`，故缺省 `tools.allow = ["*"]`
> 也不会把它放开。reception `READ_ONLY_TOOLS` 与 fork `DEFAULT_READ_ONLY` 均不含该工具。
> ⑥ 语料库：`spec/tools/command_approval_spec.cr`（6 例）+ `spec/tools/command_registry_spec.cr`
> （7 例）+ `spec/orchestration/approvals_spec.cr` 的 deny-only 两例，覆盖 L3 声明、
> hardline 不进审批、无人值守 deny、memo 不复用、摘要形状、装配裁剪与只读档负例。

## 7. 进程与资源边界

- **cwd（Q5=A）**：首版单 `workspace_root`，复用 `file.write` 的三层校验（语法层拒上跳与 UNC/盘符、解析层 `File.expand_path` 后仍在 root 内、链接层父目录 realpath 仍在 root realpath 内）。多 root 留待后续 Proposal。
- **进程树**：调用即复用 `Platform::ProcessTree.track_call_root` 立组（POSIX），终止走 `kill_tree`；Windows 每次调用建 Job Object 并指派，终止 `TerminateJobObject`。子进程自行 `setsid` 脱离导致的逃逸不在保证范围，文档写明。
- **超时**：取调用参数与 `max_timeout_ms` 的较小者；到点杀树，结果标 `timed_out`。
- **资源上限**：POSIX 用 `sh -c 'ulimit -v/-t …; exec "$0" "$@"'` 固定字面 wrapper 包装（与 `Plugins::Runner` 同源）。**这不违反「不拼 shell」**：wrapper 是宿主常量，用户 argv 经位置参数透传，不进入脚本正文。Windows 资源上限由 Job Object 的内存限制承载，CPU 秒数首版不实现并写入文档。
- **输出（Q6=A）**：stdout 与 stderr 分别收集，各自 64 KiB 上限，超出截断并置 `truncated` 标记；不落盘、不回放。退出码非零作为**正常结果**返回（`ok: true` + `exit_code`），不当作工具故障，避免模型把测试失败误判为工具崩溃。
- **stdin**：首版默认关闭（等价 `/dev/null`），不支持有界 stdin。
- **并发**：同会话天然串行（每轮只解析一个工具调用并同步执行）；新增跨会话 `max_concurrent` 信号量，默认 1，超限排队或拒绝由 WP 决定并写入文档。

> **实施注（M8.4-WP2 #497）**：落点为 `src/tools/command/runner.cr`（`CommandRunner`）与
> `src/tools/command/command_tool.cr`（`command.exec`）。
> ① POSIX wrapper 只前置 `ulimit -v/-t`，用户脚本随后在同一 shell 执行，不经位置参数层——
> `run(可执行文件, 参数)` 的 argv 形态根本不进 shell，双形态的边界比本节原稿更窄。
> ② 进程树：POSIX 调 `Platform::ProcessTree.track_call_root` + `kill_tree`，Windows 同 API 走
> Job Object；两者都只在**到点终止**时触发，正常退出不杀树。
> ③ **Windows 内存上限与 CPU 秒数首版未实现**（契约允许）：Job Object 只承载回收，
> `ulimit` 在 Windows 无对应物；该缺口按 §12 留待后续卡，不阻塞本卡。
> ④ 输出截断实现为「超限后继续读空、只丢弃多余字节」，避免子进程写满管道阻塞；
> 两路截断位经 `Channel(Bool)` 回传（`Atomic` 是值类型结构体，跨 fiber 传引用无效）。
> ⑤ 语料库：`spec/tools/command_runner_spec.cr` 12 例 + `spec/tools/command_tool_spec.cr`
> 6 例；POSIX-only 的孙进程回收、symlink 逃逸、stdin 关闭用 `{% unless flag?(:windows) %}`
> 包整个 `it`（在 `it` 内写 `pending` 会触发 spec 宏的「嵌套 it」错误）。

> **实施注（M8.5-WP2 #588）**：`command.exec` 接入统一进程登记表（#587 落地）。
> ① 接线点：`CommandRunner` 新增可选 `registry`（`nil` = 不登记，既有 spec 与独立使用零副作用；
> `CommandTool` 传 `Platform::ProcessRegistry.shared`），spawn 成功并 `track_call_root` 之后登记，
> `ensure` 里 `Handle#finish` 注销——先等两路输出收口再注销，否则最后一截 `bytes_out` 丢失。
> ② 字段：`source="command.exec"`；`command` 与审批卡同源（argv 用 `Render.argv_line`，shell 用
> `Render.shell_line`）；`cwd` 为三层校验后的实际目录；`owner_ref` 由调用方渲染为
> `session:<key>/account:<id>`（platform 层只存不解释）；`timeout_ms` 取请求值与 `max_timeout_ms` 较小者；
> `pgid_or_job` 在 POSIX 记进程组号（= pid），**Windows 首版无 Job 句柄留空**（终止仍按 pid）。
> ③ `bytes_out`：按实际读取字节累加，**截断后继续计数**（登记表回答「产出了多少」，不是「保留了多少」），
> 只计数不存内容；`add_bytes` 在条目注销后是 no-op，故注销顺序在输出收口之后。
> ④ 终态原因：正常 `exited`、watchdog `timeout`、经 `processes.terminate` 的 `terminated`
> （`terminate` 先把状态置 `terminating`，登记者据此区分）、登记后异常 `crashed`。
> ⑤ 与既有治理共存：不替换 `track_call_root` / `kill_tree`，登记表只回答「谁在跑」。
> ⑥ 语料库：`spec/tools/command_runner_registry_spec.cr` 6 例（字段与渲染同源、运行中可见、
> 超时终态、terminate 等到退出确认、截断后 `bytes_out` 继续计数、spawn 失败不登记）。

> **实施注（M8.5-WP3 #589）**：插件 runner 接入统一进程登记表（#587 落地）。`src/plugins/runner.cr`
> 在 `run_plugin` 的 `track_call_root`（POSIX）或调用级 Job 指派（Windows）之后登记，`source` 为
> `plugin:<manifest.id>`，`command` 取 `spawn_command` 合成后的实际命令行，`cwd` 取 runner 当前目录，
> `timeout_ms` 取本次调用预算，`owner_ref` **恒 null**（`Runner#call` 无 session 身份，`Dispatch` 是
> 工具面与生命周期动作共用入口，首版不改签名）；`exchange_frames` 的读帧循环累加 `bytes_out`
> （只计数、不留内容），`ensure` 经 `Handle#finish` 按 `terminating → terminated` / `timeout` /
> `terminated`（协议违规）/ `exited` / `crashed` 写终态并注销。`Finished` 增 `bytes_out` 字段，
> `process.exited` 事件同步携带。spec `spec/plugins/runner_registry_spec.cr` 5 例覆盖四条退出路径
> > **实施注（M8.5-WP5 #591）**：TUI 进程分区（左栏顶层，跨 agent 全局）。
> ① 形态：左栏底部固定 `Processes` 分区，折叠态一行 `▸ Processes (N)`；`Ctrl-P` 展开为 `▾ Processes (N)`
> 并进入进程焦点，主区改显选中进程七项详情（命令行、pid、pgid_or_job、启动时间、stdout/stderr 字节、
> 超时预算、状态）；`↑↓` 换选中、`Esc` 退出焦点、`t` 进入终止确认（`y`/Enter 发
> `processes.terminate`，`n`/Esc 取消）。这是主区内容替换，不新增第四 Tab、不改 M7.3 三 Tab 主轴。
> ② 数据源：`processes.list` 快照 + `process.started`/`process.exited` 增量 + 启动/5 秒 tick/断线重连对账；
> 快照解析失败保留旧数据，不清空面板。TUI 不直连 OS，终止只经 IPC。
> ③ 键位迁移：`Ctrl-P` 原为「分身回上游」（#413），本 WP 起让位给进程分区，分身回上游移到 `Ctrl-U`；
> 已同步 `09-admin-protocol.md` 与 `tui-acceptance.md`。
> ④ 窄终端折叠优先级：`< 80` 列展开态也只保留计数行（`row_limit = 0`，主区详情同时隐藏）；
> `80–99` 列最多 3 行；`≥ 100` 列 6 行，其余进程以计数提示不再列出。
> ⑤ 空登记表不出空面板（`▸ Processes (0)` 一行即全部）；已完成记录保留最近 5 条仅在详情区可见。
> ⑥ 语料库：`spec/admin/tui/process_panel_spec.cr` 7 例（折叠计数、展开六字段与 null owner 占位、
> 详情七项与切换、窄终端行数、事件增量与快照失败保留、终止确认、三 Tab 不变）。

## 8. 取消语义（Q3=A）

保持协作式：`AgentRuntime` 的 steer 只在轮边界注入，不取消运行中的工具；`/stop` 的最小实现也不硬杀在途命令。

- 命令的硬边界是自己 `timeout_ms`，必然生效。
- 跨轮 steer 不打断正在执行的命令；命令结束后在轮边界注入。
- 若后续 `busy-interrupt-redirect` 提案引入工具级取消，本工具再接入同一路径，不预先造第二套取消通道。

## 9. 观测与审计

- 日志：可执行名、白名单命中、cwd、退出码、耗时、输出字节数、截断与超时标记；不记录输出全文，不记录环境变量值。
- transcript：记录截断后的命令与输出。
- 副作用台账：主对话路径当前 `ledger: nil`（`src/agents/runtime.cr`），本 Proposal 的 M8.4-WP2 须同时补上主路径 ledger 装配，否则 L3 凭证与命令记录不可达；命令类工具采用 `self_records_effects?` 自记账（照 `file_write.cr` 的形状），target 记可执行名与渲染后的命令行摘要。
- 网络：不做技术阻断，只在文档与审批卡提示「该命令可能访问网络」；`command.denied_commands` 预留空数组，首版不内置 `curl`/`ssh` 黑名单（Q6=A 的留空口径）。

## 10. 与 M8.3 MCP 的边界

M8.3 的 stdio Client 会 spawn MCP server 进程，但那是运维配置的 argv，不是模型可调用的通用执行器。二者互不替代：

- 需要模型自由执行本机命令时用本工具，审批链与进程树由 Sebas 自己掌握。
- 需要接入外部工具生态时用 MCP，权限边界取决于 server 自身实现，经 `Tools::Registry` 桥接。
- 若 MCP server 暴露 shell 能力，仍走 M8.3-WP6 的桥接治理，不并入本工具的 `allowed_commands`。

## 11. 失败语义

| 条件 | 结果 |
|---|---|
| `command.enabled` 为假 | 工具未注册，调用即 `unknown tool` |
| agent `tools.allow` 未放行 | 工具被 `restrict_to` 移除 |
| `allowed_commands` 未命中 | `command_not_allowed`，不进入审批 |
| shell 参数出现但未开 `shell.enabled` | `shell_disabled` |
| cwd 越出 root | `cwd_outside_workspace`，不做路径纠正 |
| hardline 命中 | `hardline_denied`，不可 override |
| 审批超时 / 无人值守 | `approval_denied` |
| spawn 失败（ENOENT 等） | `spawn_failed`，附 errno，不自动重试 |
| 超时 | `timed_out`，进程树已回收 |
| 退出码非零 | `ok: true` + `exit_code`，不是工具错误 |
| 输出超限 | 截断 + `truncated: true` |

## 12. 实现裁决（M8.4-WP4 #499 定稿，2026-12-11）

以下三项随 M8.4 落地实测确定，结论回写如下。

1. **Windows 默认 shell kind 取 `cmd.exe`，`auto` 是缺省值。** `command.shell.kind` 缺省
   `auto`：POSIX 落 `/bin/sh -c`，Windows 落 `cmd.exe /c`（系统自带、无 profile、启动开销
   小于 PowerShell）。显式 `pwsh` / `powershell` 走
   `powershell.exe -NoProfile -NonInteractive -Command`；`bash` / `sh` 在 POSIX 与 `auto`
   同口径。编码策略：shell 脚本前注入 UTF-8 会话前缀（cmd 为 `chcp 65001 >NUL &`，
   PowerShell 为 `[Console]::OutputEncoding=[Text.Encoding]::UTF8;`），输出统一按 UTF-8
   解码、非法序列替换为 U+FFFD（`CommandRunner.decode`）——截断或非 UTF-8 字节不会让工具
   抛异常。实测：Windows 11 中文（默认代码页 936）下 `echo 中文-utf8` 往返不乱码；
   PowerShell 5.1 通过；PowerShell 7（`pwsh`）本机未安装，登记为未实测，配置词表保留别名。
2. **`max_concurrent` 超限立即拒绝，不排队。** 命令总在 L3 人工审批之后同步执行，排队会把
   等槽时间混进 `timeout_ms` 语义，也掩盖「忙」这一可重试信号；`gateway_fork` 的并发闸同为
   「超限整体拒绝」，两者一致。实现为进程级 `ConcurrencyGate`（`Atomic(Int32)` CAS 计数），
   超限返回 `command_busy: n/m`，不产生审批、不 spawn 进程；`max_concurrent` 热更时换新闸。
   与 Reception 无需对齐：reception 管会话 turn 的并发，命令闸管同进程在途子进程数，更窄。
3. **主对话路径 ledger 每 turn 新建、轮内跨工具往返累积。** `AgentRuntime#run_rounds` 进
   工具循环前 `ledger = Tools::EffectsLedger.new`，同一 turn 的多轮调用共享一份，每次工具
   执行后 `persist_turn_effects` 写回任务 `effects` 列（与 fork 成员同口径）；下一 turn 换
   新台账。理由：凭证与命令记录要能按 turn 审计，跨会话复用会混入无关条目。

## 13. 验收口径

- 默认关闭：未启用时工具不可见；启用但白名单未放行时被移除。
- argv 与 shell 各有一条端到端成功路径与一条 hardline 拒绝路径。
- `rm -rf ./build` 放行、`rm -rf .` 拒绝、`rm -rf /` 拒绝三条对照有 spec。
- 超时到点杀树：以子进程再 spawn 孙进程的 fixture 验证孙进程被回收。
- cwd 三类越界（`..`、绝对路径、symlink）全部拒绝。
- 三平台编译；mruby 插件与既有工具面零回归。
- `check_docs.rb` FAIL=0，`verify docs` 0 blocker。

实现注（M8.4-WP4 #499，三平台证据见 `docs/design/review/m8-gate.md` 的 M8.4-WP4 表）：

- 三平台：ubuntu 24.04（容器 `crystallang/crystal:1.22.1`）、macOS（CI `spec / macos-latest`）、
  Windows 11（本机，中文区域）编译与 spec 均通过；argv / shell 各有一条成功路径，`rm -rf .`
  与 `rm -rf /` 在两边都被 hardline 拒绝，`rm -rf ./build` 放行。
- 超时杀树：POSIX 用「子进程再 spawn 孙进程 + 唯一标记」fixture，`pgrep` 轮询 3s 内无幸存者
  （`spec/tools/command_runner_spec.cr`）；Windows 走调用级 Job Object，`ping -n 10` 在
  400ms 超时下返回 `exit_code: 1` + `flags: timed_out`。
- 并发：`spec/tools/command_e2e_spec.cr` 锁「到上限即拒、释放后复用」；`command_busy`
  在真机探针里未触发（单会话串行），登记为未实测的负载场景。
- 编码：`CommandRunner.decode` 的替换语义有单测；`chcp 65001` 前缀在中文 Windows 上
  往返实测通过。

实现注（M8.4-WP1 #496）：hardline 现由 `src/orchestration/approvals/command_rules.cr` 前置于 `Approvals::Center`，`CommandRules.evaluate(argv)` 与 `evaluate_shell(text)` 是纯函数（不启动进程）。argv 与 shell 两种形态同口径；短选项合并（`-fr`）与长选项（`--recursive --force`）等价命中；`rm -rf ./build` 放行、`rm -rf .` 与 `rm -rf /` 拒绝；未知选项、引号不闭合、尾随转义、空 token 一律 fail-closed。spec：`spec/orchestration/command_rules_spec.cr` 与 `spec/platform/config/command_config_spec.cr`。
