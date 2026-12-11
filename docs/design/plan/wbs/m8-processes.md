# development-plan M8.5 · 进程视图与受控终止（8–12 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M8.4 本地命令执行](m8-command.md) ｜ [M8.6 斜杠命令集](m8-commandset.md)
> 契约：[command-execution.md](../../proposals/command-execution.md) §7（进程与资源边界）；Proposal [#511](https://github.com/ShiningRay/sebas/issues/511) 已 accepted-design。

## 1. 范围与裁决

M8.5 回答一个运维问题：**本机现在有哪些进程在跑、谁启动的、能不能停下来**。

- 登记：统一进程登记表（`ProcessRegistry`）收四类来源——`command.exec`、插件 runner、MCP stdio server、未来来源；只存元数据，不存输出。
- 终止：`processes.terminate` 走 `Approvals::Center` L3 审批、不复用 memo，等退出确认才落终态。
- 呈现：TUI 左栏顶层 `Processes` 分区（跨 agent 全局、与 Agents 同级），折叠计数 + 展开行 + 主区详情 + 终止确认。
- 认证：进程域是「读也认证」的唯一显式例外——`processes.list` 与 `processes.terminate` 都要求 token。

非目标：HTTP `/api/v1/processes/*` 镜像、输出流推送、进程历史落库、远程跨机进程视图、资源限额（CPU/内存）强制。

## 2. 外部依赖

无外部账号或服务依赖。与 M8.3（MCP）共用同一登记表，但独立成卡；不改变 M8.3 与 M8.4 既有契约。

## 3. 工作包

### M8.5-WP1 进程登记表与受控终止（#587，2–3 pd）

- 目标：定义登记表与 `processes.list` / `processes.terminate` 两帧。
- 范围：`src/platform/process_registry.cr`（id `proc:<n>` 单调不复用、运行表 + 最近 50 条已结束环、`finish` 幂等、`terminate` 五态、事件不携输出）；`src/admin/ipc/process_commands.cr` 与管理面接线；`args_summary` 服务端构造；`process_id` 字段避开帧信封 `id`。
- 交付物：登记表、管理命令、spec 15 例。
- 依赖：无。
- 验收：字段形状与 512 截断、`already_exited`、`terminating` 不谎报、无 token 拒绝、无人值守 deny、并发一致。

### M8.5-WP2 `command.exec` 来源接入（#588，1–2 pd）

- 目标：命令执行器把在跑进程登记进表。
- 范围：`CommandRunner` 注入 `registry`（nil 零副作用）；spawn 后登记、输出收口后注销；`bytes_out` 截断后继续计数；终态 `exited/timeout/terminated/crashed`。
- 交付物：接线、spec 6 例。
- 依赖：M8.5-WP1。
- 验收：运行中可见、正常退出配对、超时/终止终态、spawn 失败不登记。

### M8.5-WP3 插件 runner 来源接入（#589，1–2 pd）

- 目标：mruby 插件宿主进程同样可见。
- 范围：`Plugins::Runner#run_plugin` 在解释器 spawn 后登记（`source=plugin:<id>`、`owner_ref` 恒 null）；`exchange_frames` 累加 `bytes_out`；`ensure` 按四类终态注销。
- 交付物：接线、spec 5 例。
- 依赖：M8.5-WP1。
- 验收：正常返回/超时/崩溃/协议违规四条退出路径、并发独立 id、帧格式零改动。

### M8.5-WP4 MCP stdio 来源接入（#590，1–2 pd）

- 目标：常驻 MCP server 进程可见，且区分「连着但空闲」与「在途调用」。
- 范围：`StdioClient` 连接就绪后登记、`stop`/`degrade!`/`reconnect!` 注销；`Entry#activity`（`idle|busy`）与 `set_activity`；`processes.list` 载荷增 `activity`。
- 交付物：接线、spec 8 例。
- 依赖：M8.5-WP1、M8.3 stdio Client。
- 验收：单条登记可见、调用回 `idle`、在途 `busy` 且超时回 `idle`、崩溃即注销、重连新 id。
- 未实测：Windows `job:0x<addr>` 只登记不透明串，以 CI windows spec 为准。

### M8.5-WP5 TUI 进程面板（#591，2–3 pd）

- 目标：左栏能看到、能选中、能终止。
- 范围：`process_data.cr`（载荷解析与格式化）、`console_state.cr`（集合/展开/选中/终止确认）、`widget/process_panel.cr`（折叠计数 / 展开行 / 主区七项详情 / 行数配额）、`composer.cr`（左栏底部贴底、主区详情优先）、`app.cr`（`Ctrl-P` 折叠展开、`↑↓`/`Esc`/`t`+`y`、事件增量、启动与 tick 对账、`processes.terminate`）。
- 交付物：面板、键位、spec 7 例。
- 依赖：M8.5-WP1（帧）、M7.3（三 Tab 信息架构）。
- 验收：折叠计数、展开六字段与 owner=null 占位、详情七项、`↑↓`/`Esc`、终止确认、事件增量与快照失败保留、窄终端 `< 80` 列只留计数行、三 Tab 不变。
- 键位迁移：`Ctrl-P` 让位给进程分区，分身回上游移至 `Ctrl-U`；协议与验收文档同步。

### M8.5-WP6 端到端验收与文档回写（#592，0.5–1 pd）

- 目标：把四类来源、两条命令的安全口径与 TUI 分区收成可复核证据。
- 范围：三类来源同时活跃的 `processes.list` 一致性；`owner_ref` 语义（插件/MCP 为 null、命令有 owner）；无 token 拒绝；返回体不含输出与正文；`terminate` 走 L3 并等退出确认、`already_exited` 可复现；`args_summary` 客户端回传被拒、memo 不产生免询问；无人值守 deny；TUI 折叠/详情/终止确认/断线对账/窄终端逐项；三平台门禁；`src/platform/` 分层核验；五处文档回写。
- 交付物：端到端验收记录、`m8-gate.md` 证据段、文档 diff、CHANGELOG 核验。
- 依赖：WP1–WP5 全部合入。
- 验收：上列项全有实测记录、失败项 0；三平台门禁全绿；分层核验 0 处引用；`check_docs.rb` FAIL=0。

## 4. 依赖图

```
WP1 ──┬── WP2 ──┐
      ├── WP3 ──┤
      ├── WP4 ──┼── WP5 ── WP6
      └─────────┘
```

WP2/WP3/WP4 可并行；WP5 依赖 WP1 的帧形状；WP6 收口。

## 5. 期级验收

- `processes.list` 在三类来源同时活跃时返回全部条目，字段形状与 `09-admin-protocol.md` §9.2 一致，且不含 stdout/stderr 与会话正文。
- `processes.list` 无 token 被拒、有 token 可读；`args_summary` 只由服务端构造，客户端回传被拒。
- `processes.terminate` 走 L3 审批、`reuse_memo: false`、等退出确认；`already_exited`、无人值守 deny 两条路径可复现。
- TUI `Processes` 分区与主区详情可用，窄终端折叠优先级符合契约，三 Tab 信息架构不变。
- 三平台 `crystal spec` / `format --check` / ameba 0 issues 全绿；`src/platform/` 零处引用 sessions 层类型。
- 文档回写齐备：`09-admin-protocol.md`、`13-module-layout.md`、`tui-agent-view.md`、本分册、`m8-gate.md`；CHANGELOG `[Unreleased]` 含 M8.5 条目。

## 6. 风险

- **登记表成为旁路**：来源接入分散在四处，新增来源若忘记登记，进程面板会「看不见但确实在跑」；以来源 spec 锁死，新增来源必须同时加登记断言。
- **终止竞态**：进程可能在被终止时恰好自然退出；`terminate` 五态与幂等 `finish` 是唯一防线，不得以「大概已死」简化。
- **TUI 键位迁移**：`Ctrl-P` 语义变化会影响既有肌肉记忆与 M6/M7 验收条款；已在 `tui-acceptance.md` 显式改成 `Ctrl-U` 并保留原条目。
- **窄终端退化**：行数配额与详情隐藏必须与契约一致，否则「展开后——什么都看不到」会被当作故障。
