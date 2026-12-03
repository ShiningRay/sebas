# TUI 前端手动验收（M6.5-WP5 #268 · CLI 接线 M6.5-WP7 #270）

> 入口：`sebas tui --config <配置路径> [--peer <peer>]`（M6.5-WP7 #270 接线）。
> 子命令按配置里的 `bindings` 解析出 `agent`，拼出 `agent:<agent>:local:tui:<peer>`
> 后交 `App` 的 `sessions.ensure` 预登记，因此首次启动就有可选中、可编辑的空会话。
> 实现位置：`src/admin/tui/`（`app.cr` / `console_state.cr` / `render.cr` / `keys.cr` / `terminal.cr`），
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
| 1 | 启动后看左栏 | 列出全部会话（含只有历史的与已预登记的空会话），按最近活跃倒序；`▸` 标出选中行 |
| 2 | 预登记一个空 TUI 会话后按 `Tab` → `Tab` | 列表收起/展开，空历史会话仍在列表里 |
| 3 | 选中 TUI 会话 | 主区显示历史 transcript（`[user] …` / `[agent] …`），底部输入框可编辑 |
| 4 | 选中 email/telegram 会话 | 输入框显示「只读：不能从 TUI 向其他渠道会话发言」，回车无效果 |
| 5 | 在 TUI 会话输入 `你好` 并回车 | 状态行出现「已发送 tui-xxxx」，随后 `[agent] …` 回复出现在对话流 |
| 6 | 发送后让 gateway 侧直接写入一条 transcript（不广播事件） | 5 秒内该行出现在对话流，且不重复渲染 |
| 7 | 连发两条不同内容 | 两条按序追加，游标连续；无重复行 |
| 8 | 输入框清空时按 `q` | 退出，退出码 0，终端恢复（光标可见、无 raw 残留） |
| 9 | 输入内容后按 `Ctrl-C` | 清空输入但**不**退出；再按 `q` 才退出 |
| 10 | 拖窄窗口（< 40 列）或调矮（< 8 行） | 布局按最小宽高裁切，不抛异常、不刷屏错位 |
| 11 | 让 agent 触发一个 L3 工具（需审批） | 弹出审批卡片，显示工具名、参数摘要与时限；输入框此时不可编辑 |
| 12 | 在卡片上按 `y` | 工具继续执行，卡片消失，状态行先显示「已批准 …」、随后被 `approval.decided` 覆盖为「审批结果：通过」；若显示「审批提交失败」即为缺陷 |
| 13 | 让审批事件被丢弃（断开事件订阅后触发），等 5 秒 | 卡片经 `approvals.pending` 周期对账补出；已决卡片在对账后移除 |
| 14 | 在卡片上按 `Esc`，再等一轮对账 | 卡片收起不再弹出，审批仍在 pending；重新触发或该请求离开 pending 后恢复 |
| 15 | 在 TUI 会话输入 `/stop` 并回车 | 当前 turn 终止，状态行经 `tui.admission` 显示终态；`/flush` 同法立即封存当前批次 |

## 已知限制

- 审批弹层一次只显示一张卡片（`↑↓` 切换），卡片只覆盖对话流、不覆盖左栏。
- 游标对账只覆盖「同一会话的增量」；切换会话会重新拉全量历史（上限 200 条）。
- 非 TTY 场景（管道重定向）不做 raw 切换，仅输出 ANSI 帧，便于脚本化捕获。
