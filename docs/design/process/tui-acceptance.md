# TUI 前端手动验收（M6.5-WP5 #268 · CLI 接线 M6.5-WP7 #270）

> 入口：`sebas tui --config <配置路径> [--peer <peer>]`（M6.5-WP7 #270 接线）。
> 子命令按配置里的 `bindings` 解析出 `agent`，拼出 `agent:<agent>:local:tui:<peer>`
> 后交 `App` 的 `sessions.ensure` 预登记，因此首次启动就有可选中、可编辑的空会话。
> 实现位置：`src/admin/tui/`——`app.cr` / `console_state.cr` / `render.cr`（渲染门面，转 `widget/`），
> `backdrop/`（termisu 适配：`screen.cr` / `terminal_screen.cr` / `io_renderer.cr` / `key*` / `line.cr` / `canvas.cr`），
> `widget/`（`layout` / `chrome` / `session_list` / `transcript` / `input_box` / `status_bar` / `tab_bar` /
> `approval_card` / `markdown` / `highlight` / `text` / `box` / `composer`）。
> 旧 `keys.cr` / `terminal.cr` / `terminal_windows.cr` 已在 M7.8-WP1（#580）删除；
> 子命令在 `src/platform/cli/cli.cr#run_tui`。

## 准备

1. `shards install`（或按 CI 的 `lib/` 布局），确保 `crystal spec` 能编过。
2. 准备一份带 TUI 渠道的配置，至少包含：

```yaml
channels:
  tui:
    accounts:
      - id: local
agents:
  main:
    model: <可用的 provider/model>
bindings:
  - { channel: tui, account: local, peer: operator, agent: main }
```

3. 另开一个终端启动 gateway：`./bin/sebas gateway --config <配置路径>`。
   端口取自配置的 `gateway.ipc.port`；`sebas tui` 从 discovery 文件读实际端口，无需额外参数。

## 入口

```sh
./bin/sebas tui --config <配置路径>          # peer 缺省为 operator
./bin/sebas tui --config <配置路径> --peer a # 指定 peer（需有对应 tui binding）
```

前置条件：同 `--config` 的 gateway 正在运行，且配置里至少有一条
`{ channel: tui, account: local, peer: <peer>, agent: <agent> }` binding；
缺 binding 时子命令直接报错并给出示例，不会进到界面（fail-closed）。

## 验收步骤

| # | 操作 | 期望 |
|---|---|---|
| 1 | 启动后看左栏 | 三分区呈现：`─Active (n)` / `─Fork (running) (n)` / `─Archived (n · Ctrl-A)`，无条目的分区不占行；`▸` 标出选中行 |
| 2 | 预登记一个空 TUI 会话后按 `Tab` → `Tab` | 列表收起/展开，空历史会话仍在列表里 |
| 3 | 选中 TUI 会话 | 主区显示历史 transcript（`[user] …` / `[agent] …`），底部输入框可编辑 |
| 4 | 选中 email/telegram 会话 | 输入框显示「只读：不能从 TUI 向其他渠道会话发言」，回车无效果 |
| 5 | 在 TUI 会话输入 `你好` 并回车 | 状态行出现「已发送 tui-xxxx」，随后 `[agent] …` 回复出现在对话流 |
| 6 | 发送后让 gateway 侧直接写入一条 transcript（不广播事件） | 5 秒内该行出现在对话流，且不重复渲染 |
| 7 | 连发两条不同内容 | 两条按序追加，游标连续；无重复行 |
| 8 | 输入框清空时按 `q` | 退出，退出码 0，终端恢复（光标可见、无 raw 残留） |
| 9 | 输入内容后按 `Ctrl-C` | 清空输入但**不**退出；再按 `q` 才退出 |
| 10 | 拖窄窗口（< 40 列）或调矮（< 8 行） | 收到 resize 事件即当帧重排：按最小宽高裁切，不抛异常、不刷屏错位、不依赖下一次 tick |
| 11 | 让 agent 触发一个 L3 工具（需审批） | 弹出审批卡片，显示工具名、参数摘要与时限；输入框此时不可编辑 |
| 12 | 在卡片上按 `y` | 工具继续执行，卡片消失，状态行先显示「已批准 …」、随后被 `approval.decided` 覆盖为「审批结果：通过」；若显示「审批提交失败」即为缺陷 |
| 13 | 让审批事件被丢弃（断开事件订阅后触发），等 5 秒 | 卡片经 `approvals.pending` 周期对账补出；已决卡片在对账后移除 |
| 14 | 在卡片上按 `Esc`，再等一轮对账 | 卡片收起不再弹出，审批仍在 pending；重新触发或该请求离开 pending 后恢复 |
| 15 | 在 TUI 会话输入 `/stop` 并回车 | 当前 turn 终止，状态行经 `tui.admission` 显示终态；`/flush` 同法立即封存当前批次 |
| 16 | 按 `Ctrl-A` | Archived 分区在折叠/展开间切换：折叠时只显示计数，展开后逐条列出归档会话；<br>手动折过一次之后，后续刷新不再擅自展开（未手动折叠时，选中项落进 Archived 会自动展开） |
| 17 | 选中归档会话 | 主区横幅 `[ARCHIVED] 归档会话 · 只读`，列出归档时刻与来源；输入框禁用，回车给出只读原因、草稿保留 |
| 18 | 选中运行中的分身会话 | 横幅 `[FORK] 运行中的分身 · 输入禁用` + `fork_id`/`member`，主区可读 transcript、不能发送 |
| 19 | 在分身会话上按 `Ctrl-U` | 回到上一次选中的非分身上游会话；没有可回退目标时状态行说明原因（`Ctrl-P` 自 #591 起用于进程分区） |
| 20 | 选中 dormant 会话 | 横幅 `[DORMANT] 休眠会话 · 仍可发送`；发送后 `last_active_at` 刷新（状态翻回 active 需引擎侧支持，见「已知限制」） |
| 21 | 归档事件到达时（`event.session.archived`） | 左栏立即重排、当前选中转只读，输入草稿保留不可发送 |
| 22 | 空登记表时看左栏底部 | `▸ Processes (0)` 一行；展开（`Ctrl-P`）后不出空面板、不占额外行 |
| 23 | 跑一条 `command.exec`（或 MCP 调用）后展开进程分区 | `▾ Processes (n)` 逐条列出：来源图标、可执行名、owner（无归属显示「（无归属会话）」）、cwd、已运行时长、状态；对应进程行数 = 登记数 |
| 24 | 选中一条进程看主区 | 七项详情：命令行、pid、pgid_or_job、启动时间、stdout/stderr 字节、超时预算、状态；`↑↓` 换选中、`Esc` 回原 Tab |
| 25 | 在进程上按 `t` 再按 `y` | 弹审批卡（与 `command.exec` 同格式）；批准后进程终止，行在 `process.exited` 到达后移除，最近终态留在详情区 |
| 26 | 在进程上按 `t` 再按 `n`/`Esc` | 只取消确认，不发 `processes.terminate`，进程继续运行 |
| 27 | 把窗口拖到 70 列展开进程分区 | 折叠优先级生效：只剩 `▾ Processes (n)` 计数行，主区不出进程详情 |
| 28 | 在分身会话上按 `Ctrl-U` / 在任意 Tab 按 `Ctrl-P` | 前者回上游会话；后者折叠/展开进程分区，两者互不干扰（#591 键位迁移） |

## 已知限制

- 审批弹层一次只显示一张卡片（`↑↓` 切换），卡片只覆盖对话流、不覆盖左栏。
- 游标对账只覆盖「同一会话的增量」；切换会话会重新拉全量历史（上限 200 条）。
  归档会话走全量回放（服务端不接受 `after_cursor`），因此归档后不再做增量对账。
- 非 TTY 场景（管道重定向）不做 raw 切换，仅输出 ANSI 帧，便于脚本化捕获。
- 服务端当前不暴露三项 TUI 需要的信息：`archived_at`（无该列）、`archived_path`/`parent_session`
  （`sessions.list` 只回键、`sessions.lifecycle` 只回状态与活跃时间）。因此归档横幅的「归档时刻」
  只在本次运行收到过归档事件时才显示，否则明确写「未知（服务端未提供 archived_at）」；
  分身的「父会话」同理，`Ctrl-U` 退回的是「上一次选中的非分身会话」而非真实父键（#525）；`Ctrl-P` 自 #591 起折叠/展开进程分区。
- dormant 会话发送只会刷新 `last_active_at`，`lifecycle.touch` 不把 `status` 翻回 active；
  界面不谎称已翻回，该行为需引擎侧改动（#525）。
