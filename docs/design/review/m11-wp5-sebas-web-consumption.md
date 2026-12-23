# M11-WP5 sebas-web 消费核对（#931）

- 核对日期：2026-12-24
- 被核对仓：`ShiningRay/sebas-web`，`main` @ `562a309ff442e5886c59fa9313ce3801f8cdee88`（只读 clone 核对；未修改该仓）
- 主仓基线：M11-WP4 已合入 `8745e99`（`sessions.list` 已带 `source` / `last_message`，`sessions.read` 已带 `sender`）
- 核对方式：只读查看该仓 `src/api/types.ts`、`src/api/commands.ts`、`src/pages/SessionsPage.tsx`、`src/lib/sessionLabel.ts`

## 结论

- **sessions.list**：`SessionEntry` 仍只声明 `session_key` / `agent_id` / `kind` / `status` / `last_active_at` / `archived_path` / `fork_id`；未声明也未读取 `source` / `last_message`。主仓新增字段是增量 JSON，当前 TypeScript 类型与运行时不拒绝未知字段，现有三分区列表不会被破坏。
- **sessions.read**：`TranscriptEntry` 只声明 `cursor` / `created_at` / `role` / `content`；未声明也未读取 `source` / `sender`。`entries` 仍是 JSON 字符串数组，sebas-web 的二次解析逻辑与主仓保持同口径，新增字段被忽略。
- **展示现状**：`SessionsPage` 仍是三分区（运行中 / Fork 运行中 / 归档），标题由 `sessionLabel.ts` 从 `session_key` 派生（注释已说明是等后端结构化来源字段的止血层）；尚未实现 Agent → 账号 → 渠道 → 私聊 / 群聊分组视图、来源只读提示、群聊转录发送者显示名前缀。
- **只读边界**：sebas-web 仍按 `isTuiSession` 限制 composer 可提交性；本 WP 未改该仓，E14 对主仓零构建面板生效。

## 后续（不在本卡范围）

- sebas-web 单独跟进：为 `SessionEntry` 增可选 `source` / `last_message` 类型、为 `TranscriptEntry` 增可选 `source` / `sender` 类型；Sessions 面消费后端 `title`（回退 `conversation_id`）与 `account_name`、增加分组视图与来源提示、群聊转录前缀发送者显示名（回退 `sender_id`）。
- 在上述跟进完成前，sebas-web 现有行为保持可用；本卡不改该仓、不等待其合入。

## 主仓对应验证

- `tools/web_console_group_probe.mjs`：纯函数探针，覆盖分组层级、标题回退、来源提示、群聊发送者前缀与三分区对照。
- `tools/web_console_group_dom_probe.mjs`：Edge + CDP 浏览器探针，覆盖真实 DOM 渲染、点击外部会话 composer 禁用且零写请求、tui 提交面与三分区不回归。
