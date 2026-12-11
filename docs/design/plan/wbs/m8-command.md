# development-plan M8.4 · 本地命令执行工具（9–14 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M8 渠道补齐](m8-channels.md) ｜ [M8.3 MCP](m8-mcp.md)
> 契约：[command-execution.md](../../proposals/command-execution.md)；Proposal [#493](https://github.com/ShiningRay/sebas/issues/493) 已 accepted-design 并排入 M8。

## 1. 范围与裁决

M8.4 交付 `command.exec`：把一次工具调用映射为一个受控的本机进程。

- 形态：argv 与 shell 双模同期（Q1=B）；shell 模式由 `command.shell.enabled` 二次开关控制，默认关闭。
- 安全：`allowed_commands` 精确白名单 + token 级 hardline 双闸（Q2=A）；解析不了的命令串 fail-closed。
- 审批：新增顶层 `approval:` 配置块，首版一律 L3（Q4=A）；审批卡展示完整命令，展示不全只给 Deny。
- 边界：单 `workspace_root` 复用 `file.write` 三层校验（Q5=A）；输出 64 KiB 截断不落盘，网络只文档警示并预留空 denylist（Q6=A）。
- 取消：保持协作式，超时兜底（Q3=A）。
- 进程治理：复用 `Platform::ProcessTree` 与 `Plugins::Runner` 的 watchdog/ulimit 语义，不复用其 NDJSON 协议。

非目标：PTY 与交互式程序、容器/VM/内核沙箱、跨机远程执行、命令结果全量落盘、只读命令免审批降级。

## 2. 外部依赖

无外部账号或服务依赖。M8.3 MCP 与本子期并行，互不阻塞；若 MCP server 暴露 shell 能力，走 M8.3-WP6 桥接治理，不并入本子期的 `allowed_commands`。

## 3. 工作包

### M8.4-WP1 配置面与 hardline 双闸（2–3 pd）

- 目标：让默认关闭、白名单与 hardline 先于任何进程启动代码生效。
- 范围：新增顶层 `command:` 与 `approval:` 配置块（schema 与 Loader 校验，非法值加载期拒绝并保留旧配置）；`allowed_commands` basename 精确匹配、`allowed_roots` 相对解析、`env_allowlist` 继承裁剪；新增 `src/orchestration/approvals/command_rules.cr`：argv/shell token 归一化、token 级 hardline 规则、引号解析失败 fail-closed；修正现有 `hardline?` 在 argv JSON 形态下的多词模式漏匹配。
- 交付物：配置 schema 与校验、`CommandRules` 模块、配置与规则单测。
- 依赖：无本期前置。
- 验收：`rm -rf ./build` 放行、`rm -rf .` 拒绝、`rm -rf /` 拒绝三条对照有 spec；flag 乱序与等价写法同样命中；非法 `approval.mode` 保旧配置；`command.enabled` 缺省为 false；热更新后新 turn 生效。
- 风险：token 级规则容易写成脆弱的正则；必须以「解析后 token 序列 + 结构化规则」实现，不接受长正则。

### M8.4-WP2 命令执行器与进程治理（3–5 pd）

- 目标：在守卫之后完成 argv 与 shell 两种形态的受控执行。
- 范围：新增 `src/tools/command/`（`runner.cr` 进程生命周期、`render.cr` 命令行渲染、`command_tool.cr` 工具适配）；argv 直接 spawn，shell 走平台固定 wrapper（POSIX `/bin/sh -c`、Windows `cmd.exe /c` 与 `powershell -NoProfile -NonInteractive -Command`）；cwd 三层校验；`track_call_root` 立组与 `kill_tree` 回收，Windows 每次调用 Job Object；watchdog 取 `timeout_ms` 与 `max_timeout_ms` 较小者；stdout/stderr 分别 64 KiB 截断；退出码非零作为正常结果；`self_records_effects?` 自记账；补主对话路径 `ledger` 装配（当前 `runtime.cr` 传 `nil`）。
- 交付物：执行器、工具适配、进程树与超时故障注入 spec。
- 依赖：M8.4-WP1。
- 验收：孙进程在超时与异常退出时被回收（POSIX `pgrep` 断言；Windows 以 Job 句柄语义测）；ENOENT、非零退出、超时、输出截断各有 spec；stdin 默认关闭；三平台编译通过；既有工具面零回归。
- 风险：POSIX `ulimit` wrapper 依赖 `/bin/sh` 存在；Windows Job 行为需真机验证，未实测项须登记而不是默认通过。

### M8.4-WP3 审批接线与工具面装配（2–3 pd）

- 目标：把工具接到 L3 审批链与 per-turn 装配，并锁死默认关闭语义。
- 范围：工具声明 `SideEffect::Irreversible` / `Risk::High` / `ReplaySemantics::Effectful`；审批前调用 `CommandRules` 双闸，`args_summary` 渲染完整命令行与 cwd；展示不全只给 Deny 的口径落到管理面序列化层；`command.enabled` 为真才注册，**不进 `Tools.default_registry`**，注册后仍受 `Registry#restrict_to` 裁剪；核实 reception `READ_ONLY_TOOLS` 与 fork `DEFAULT_READ_ONLY` 不含本工具；无人值守 deny；热更新下个 turn 生效。
- 交付物：审批接线、装配与白名单 spec、reception/fork 越界负例。
- 依赖：M8.4-WP2。
- 验收：默认关闭时工具不可见；全局开但 agent 未放行时被移除；hardline 命中不进入审批；无人值守场景直接 deny；reception 前台只读档不含本工具；fork 未显式声明时不可见；approval memo 不产生免询问前缀。
- 风险：`tools.allow` 缺省 `["*"]`，若误进 `default_registry` 会变成默认全开；装配方式必须由 spec 锁死。

### M8.4-WP4 三平台验收与文档回写（2–3 pd）

- 目标：闭合 M8.4 并给出可复核证据。
- 范围：三平台 spec（POSIX 与 Windows 各自的 shell 形态、编码与退出码）；真实命令往返（`crystal spec` 类只读命令与一条写副作用命令）；超时杀树与 hardline 拒绝的真机证据；裁决 `command-execution.md` §12 三项（Windows 默认 shell kind、`max_concurrent` 排队或拒绝、ledger 装配粒度）并回写；补用户文档的网络警示与不支持交互式程序说明；证据并入 `m8-gate.md`。
- 交付物：验收记录、`m8-gate.md` 更新、文档回写与示例配置。
- 依赖：M8.4-WP3。
- 验收：三平台编译与 spec 通过；argv 与 shell 各有一条成功路径与一条 hardline 拒绝路径；`rm -rf ./build` 与 `rm -rf .` 真机对照；超时杀树有孙进程回收证据；§12 三项结论已回写且无「未实测」冒充通过；调度四条、verify docs、check_docs 全绿。
- 风险：Windows 控制台编码是最可能返工点，必须在 WP4 前拿到实测结论；不能靠「Linux 通过」代替三平台结论。
- 状态：**已交付**（#499）。三平台矩阵与命令路径证据见 [m8-gate.md](../../review/m8-gate.md)「M8.4-WP4」；
  §12 三项已裁决并回写 `command-execution.md`；`examples/config.example.yaml` 与 README 用户文档同步。

## 4. DAG

```text
M8.4-WP1 → M8.4-WP2 → M8.4-WP3 → M8.4-WP4 → M8.2-WP2（发版）
```

发布包 M8.2-WP2（#144）增加 M8.4-WP4 为前置；M8.4 全部验收后才允许打 v0.6.0 tag。

## 5. 估时合计

| 包 | 下限 | 上限 |
|---|---|---|
| M8.4-WP1 | 2 | 3 |
| M8.4-WP2 | 3 | 5 |
| M8.4-WP3 | 2 | 3 |
| M8.4-WP4 | 2 | 3 |
| **合计** | **9** | **14** |

M8 原 19 包 / 44–73.5 pd，加 M8.4 9–14 pd，扩为 **23 包 / 53–87.5 pd**（下限 44+9=53，上限 73.5+14=87.5）。

## 6. 卡片对应

| 包 | Issue |
|---|---|
| M8.4 期子卡 | [#495](https://github.com/ShiningRay/sebas/issues/495) |
| M8.4-WP1 | [#496](https://github.com/ShiningRay/sebas/issues/496) |
| M8.4-WP2 | [#497](https://github.com/ShiningRay/sebas/issues/497) |
| M8.4-WP3 | [#498](https://github.com/ShiningRay/sebas/issues/498) |
| M8.4-WP4 | [#499](https://github.com/ShiningRay/sebas/issues/499) |

五张卡均为 M8 milestone / Todo / ShiningRay；期子卡 `kind:tracking`，四张工作包无 kind label。原生 `blocked_by` 已按 §4 DAG 建立并回读；#144 增加 #499 为发版前置。
