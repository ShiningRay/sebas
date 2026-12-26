# Context Strategy（摘要 + 最近消息 + FTS5 检索示例）

演示如何用 `context.builder` 与 `session.compactor` 两个显式扩展点实现组合式上下文管理：
固定保留宿主不可删段（含宿主话题摘要段）→ 对较早历史生成示例摘要 → 经受控 capability
`context.retrieval` 做 FTS5 记忆检索 → 保留最近消息窗口与当前输入/ReAct 中间消息；压缩动作
输出确定性摘要、保留边界和来源消息标识。所有持久化、预算、审计与提交仍由宿主完成。

> 本目录是可直接运行的示例插件（不含真实凭据，不访问文件/网络/环境变量）。真实 mruby 沙箱
> 验收由 `mruby-sandbox` workflow 覆盖；本地 spec 缺省用 CRuby 协议 shim。

## 文件

- `manifest.json`：声明 `provides: ["context.builder", "session.compactor"]`、
  `actions: ["context.build", "context.compact"]` 与唯一 capability `context.retrieval`；
  `timeout_ms: 2000`。
- `plugin.rb`：两个显式 action handler；不声明/使用任何 hook（尤其不声明
  `llm.request.before`，避免与 builder 双路径冲突）。

## 行为

### `context.build`

输入 payload 转述宿主契约 `ContextBuilderInput`：`scope`、`current_input`、`history`、
`memory`、`model`、`budget`、`mandatory_segments`、`react_messages`、`round`、
`history_window`。

1. 原样输出宿主 `mandatory_segments`（`mandatory=true` + `segment=kind`，含宿主注入的
   身份/安全/话题摘要段）；宿主 `validate_host_preservation!` 会复核不可删。
2. 超出最近窗口的较早历史生成确定性示例摘要（`mode: plugin:summary`），不调用外部模型。
3. 以当前输入为 query 调用 capability `context.retrieval`（参数 `query`、`limit`）；
   宿主在每次调用内独立执行 `BoundedRetrieval`（默认 8 次调用/250ms 超时/64 条缓存/
   20 条结果/512 字节 query 上限），只返回宿主 SQLite FTS5 的受控记忆条目。结果非空时追加
   `plugin:retrieval` system 消息；失败（超时/次数耗尽/无效 query/不可用）抛出携带稳定
   `retrieval_*` 错误码的 `SebasPluginError`，由宿主按 Q3 默认 fail-closed 或显式
   `on_error: builtin` 有界回退处理，绝不静默忽略。
4. 保留最近消息窗口（`recent_messages` 配置，缺省取输入 `history_window`，再缺省 8）与
   当前输入（若末条 user 已代表当前输入则以内容/来源行后缀去重）、ReAct 中间消息。

### `context.compact`

输出 `summary`（确定性文本摘要）、`summary_version: "context-strategy.compactor.v1"`、
`retention_boundary`（保留最近 2 条消息）与 `source_message_ids`（输入范围全部 id）。
宿主 `CompactionRuntime` 仍负责输出校验、来源 hash、保留边界提交、摘要版本/插件版本快照、
审计落库与失败回退；插件不直接写 Store 或 checkpoint。

## 配置与启用

在 agent 配置中显式选择（缺省仍是 `builtin`，不会静默替换）：

```yaml
agents:
  main:
    context:
      builder: "plugin:context-strategy"
      compactor: "plugin:context-strategy"
      on_error: "fail_closed" # 可选显式 "builtin"（宿主审计/响应可见）
```

插件配置位于用户数据目录 `plugin-config/context-strategy.yaml`（不由包覆盖；文件顶层为映射，无外层
`plugins:` 键）：

```yaml
recent_messages: 8
max_retrieval_items: 3
retrieval_enabled: true
```

生产装配中 `src/plugins/context_gateway_wiring.cr` 在既有 `context_builder_resolver`
seam 缺省时自动从 `GatewayPlugins` 的 §12 `Dispatch` 构造派发桥；显式注入的 resolver
优先。派发桥也可手动装配：

```crystal
bridge = Sebas::Plugins::ContextBridge.new(dispatch, catalog, store: store)
gateway.context_builder_resolver = bridge.builder_resolver # 可选显式覆盖
# SessionCompactor 经 Context::CompactionRuntime.resolve(..., resolver: bridge.compactor_resolver)
```

未声明 action/capability、未批准 capability、插件崩溃、超时、超调用上限或输出越权时，
桥在派发层拒绝或映射为契约稳定错误码；宿主不会把插件结果视为天然可信。本示例不含生产
凭据，也不应把任何真实密钥写入插件脚本或配置。
