# TUI 前端手动验收（M6.5-WP5 #268）

> `sebas tui` 的 CLI 接线归 M6.5-WP7（#270）。在此之前的验收走下面的临时入口，
> 验证的是 `Sebas::Admin::TUI::App` 本身，而不是 CLI 子命令。
> 实现位置：`src/admin/tui/`（`app.cr` / `console_state.cr` / `render.cr` / `keys.cr` / `terminal.cr`）。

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
   `sebas --ipc-port` 若自定义端口，下面的临时入口会从 discovery 文件读端口，无需额外参数。

## 临时入口

在仓库根目录执行（等价于未来的 `sebas tui`）：

```sh
crystal eval 'require "./src/admin/tui/app"
path = `ls ~/.sebas/ipc/*.json 2>/dev/null || true`.lines.first?
abort "未找到 IPC discovery 文件，确认 gateway 已启动" if path.nil?
exit ::Sebas::Admin::TUI::App.run(path)'
```

Windows 下把反引号命令换成显式路径，例如
`App.run("#{ENV["USERPROFILE"]}/.sebas/ipc/gateway.json")`。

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

## 已知限制

- 审批弹层、事件尾栏（`Ctrl-E`）只做到状态行提示与事件名堆积，交互式审批问答归 M6.5-WP6（#269）。
- 游标对账只覆盖「同一会话的增量」；切换会话会重新拉全量历史（上限 200 条）。
- 非 TTY 场景（管道重定向）不做 raw 切换，仅输出 ANSI 帧，便于脚本化捕获。
