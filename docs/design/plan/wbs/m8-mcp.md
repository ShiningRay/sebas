# development-plan M8.3 · MCP 协议支持（24–40 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md) ｜ 上一节：[M8 渠道补齐](m8-channels.md)
> 契约：[mcp-protocol-support.md](../../proposals/mcp-protocol-support.md)；Proposal [#456](https://github.com/ShiningRay/sebas/issues/456) 已 accepted-design 并排入 M8。

## 1. 范围与裁决

M8.3 交付 Sebas 作为 MCP Client 与 Server 的双向能力：

- Client：stdio + Streamable HTTP，tools/resources/prompts，版本协商，OAuth 2.1。
- Server：HTTP `/mcp` + `sebas mcp serve` stdio IPC 桥，principal/scope，显式 expose。
- 工具统一经 `Tools::Registry` / `Tools::Executor`，默认 `Effectful` / `High` / `NetWrite`。
- Client 兼容 `2026-07-28`、`2025-11-25`、`2025-06-18`；Server 兼容前两版。
- 首版不做 MCP Apps / Tasks，不做 Dynamic Client Registration，不自动安装 MCP server。

## 2. 外部依赖

| 编号 | 依赖 | 就绪时点 | 说明 |
|---|---|---|---|
| E.1#15 | 官方 Python/TypeScript MCP SDK、本地 stdio 测试 server、Streamable HTTP 测试 server、OAuth 测试授权服务器 | M8.3-WP1 spike 前 | 用于协议 fixture 与互操作验收；CI 使用固定版本与本地 mock，不访问公网工具 |

## 3. 工作包

### M8.3-WP1 协议基线与依赖 spike（1–2 pd）

- 目标：固定 MCP 版本矩阵、JSON Schema 校验路线与互操作 fixture。
- 范围：整理 `2026-07-28` / `2025-11-25` / `2025-06-18` 请求响应样本；评估 Crystal JSON Schema shard 与受限 validator；记录未知关键字 fail-closed 规则。
- 交付物：协议 fixture、依赖决策记录、`src/mcp/` 目录骨架。
- 依赖：无。
- 验收：fixture 可被官方 Python/TypeScript SDK 消费；依赖决策写入 Proposal §16；`check_docs` FAIL=0。
- 风险：SDK 版本漂移；固定版本并记录 hash。[推演]
- 状态：**已交付**（#462）。fixture 18 份 + `spec/mcp/protocol_fixtures_spec.cr` 7 例 + `src/mcp/protocol/version.cr` 骨架；
  JSON Schema 路线与 SDK 未实测的边界记在 Proposal §16-7/8/9。

### M8.3-WP2 MCP 协议核心（3–5 pd）

- 目标：实现 JSON-RPC 2.0、MCP 类型、版本协商、内容块、错误码与 schema 校验。
- 范围：`server/discover` / `initialize` 双模式；字段闭集；单帧/总量限制；`ttlMs` / `cacheScope`；工具、资源、提示词类型。
- 交付物：`src/mcp/protocol/` 与单测。
- 依赖：M8.3-WP1。
- 验收：协议单测覆盖新旧版本、非法帧、未知版本、schema 拒绝与大小边界；`crystal spec` / format / ameba 全绿。
- 风险：JSON Schema 子集不足；未知关键字一律拒绝，不静默忽略。

### M8.3-WP3 stdio Client 与进程生命周期（3–5 pd）

- 目标：连接常驻 stdio MCP server，管理发现、调用、取消与进程树回收。
- 范围：argv spawn、环境最小化、stdout NDJSON、stderr 有界排空、`setpgid` / Job Object、空闲超时、断线重连。
- 交付物：`src/mcp/transport/stdio_client.cr`、`src/mcp/client/` 基础件与故障注入 spec。
- 依赖：M8.3-WP2。
- 验收：孙进程在超时/停止/shutdown 时被回收；stdout 污染终止连接；重连后重新发现；三平台编译通过。
- 风险：POSIX 父死联动不承诺；Windows Job 行为需真机验证。

### M8.3-WP4 Streamable HTTP Client（3–5 pd）

- 目标：实现无状态 Streamable HTTP 请求、SSE 响应、取消与字节/时长上限。
- 范围：`MCP-Protocol-Version` / `Mcp-Method` / `Mcp-Name`；独立 POST；SSE 事件解析；401/429；SSRF/TLS/重定向护栏。
- 交付物：HTTP transport、Client 调用骨架与 mock server spec。
- 依赖：M8.3-WP2。
- 验收：现代无状态请求互通；SSE 有界；私网/重定向/超大响应被拒；429 仅只读调用有界重试。
- 风险：HTTP 客户端线程安全；不在 fiber 间共享可变 client。

### M8.3-WP5 OAuth 2.1 与 token_ref（3–5 pd）

- 目标：为 HTTP MCP 接入实现 protected resource 授权与 vault 凭据生命周期。
- 范围：RFC 9728 / RFC 8707 / RFC 9207、PKCE、环回回调、issuer/resource 校验、预注册 + CIMD、token_ref 读写与刷新。
- 交付物：`src/mcp/auth/`、vault 适配与 OAuth 负例 spec。
- 依赖：M8.3-WP4。
- 验收：token 不跨 AS/资源复用；回调 state 一次性；秘密不出现在日志/配置/transcript；401 刷新失败 fail-closed。
- 风险：授权服务器实现差异；只支持规范子集并明确错误。

### M8.3-WP6 工具桥接与治理（3–5 pd）

- 目标：把 MCP tools 接入现有工具面，并复用审批、hook、台账与预算。
- 范围：`mcp.<server>.<tool>` 命名冲突、schema 预校验、annotation 不提权、`ToolResult` 映射、未知结果不重放。
- 交付物：`src/mcp/bridge/`、Registry/Executor 适配与治理 spec。
- 依赖：M8.3-WP2、M8.3-WP3、M8.3-WP4、M8.3-WP5。
- 验收：默认 Effectful/High/NetWrite；L3 不可逆工具未批拒绝；输出截断；工具描述标记不可信；白名单与 fork 衰减生效。
- 风险：远端 schema/描述漂移；变化后重新审批或隐藏。

### M8.3-WP7 Resources 与 Prompts（2–3 pd）

- 目标：向 Agent 提供受控的 MCP 资源与提示词访问。
- 范围：每 server 四个通用工具；URI template 展开；scope 检查；字节上限；prompt 不自动执行。
- 交付物：resource/prompt catalog、通用工具与 spec。
- 依赖：M8.3-WP6。
- 验收：具体 URI 与模板展开 URI 均可读但受 scope/字节限制；未知 URI 拒绝；prompt 内容不扩大权限。
- 风险：外部文本 prompt injection；统一按不可信数据处理。

### M8.3-WP8 MCP Server Facade（3–5 pd）

- 目标：向外部 MCP client 暴露经授权的 Sebas 工具、资源与提示词。
- 范围：HTTP `/mcp` 独立鉴权；`sebas mcp serve` IPC 薄桥；principal/scope；`tools/list` / `tools/call`；resources/prompts provider。
- 交付物：`src/mcp/server/`、CLI/IPC 桥、HTTP 路由与互操作 spec。
- 依赖：M8.3-WP2、M8.3-WP6、M8.3-WP7。
- 验收：官方 Python/TypeScript client 可发现并调用；未授权 principal 拒绝；外部调用经 Executor；不直接打开 SQLite。
- 风险：管理 token 与 MCP 鉴权混用；必须独立配置与校验。

### M8.3-WP9 硬化、热更新与三平台验收（3–5 pd）

- 目标：补齐 MCP 的运行期治理与发布证据。
- 范围：generation 热更新、drain、指标、管理命令、失败矩阵、互操作与 Windows Job 真机验收。
- 交付物：运维命令、指标、`m8-gate.md` 证据、示例配置与用户文档。
- 依赖：M8.3-WP3、M8.3-WP4、M8.3-WP5、M8.3-WP6、M8.3-WP7、M8.3-WP8。
- 验收：热更新不丢在途身份；删除 server 有界回收；三平台 spec/互操作/Release build 通过；秘密与正文不泄露。
- 风险：跨平台 SSE/Job 差异；未实测项明确登记，不冒充通过。

## 4. DAG

```text
M8.3-WP1 → M8.3-WP2 → M8.3-WP3 ───────────────┐
                    ├→ M8.3-WP4 → M8.3-WP5 ────┤
                    └──────────────────────────┤
                                               ▼
                                        M8.3-WP6 → M8.3-WP7 → M8.3-WP8 → M8.3-WP9
```

发布包 M8.2-WP2（#144）增加 M8.3-WP9 为前置；M8.3 全部验收后才允许打 v0.6.0 tag。

## 5. 估时合计

| 包 | 下限 | 上限 |
|---|---|---|
| M8.3-WP1 | 1 | 2 |
| M8.3-WP2 | 3 | 5 |
| M8.3-WP3 | 3 | 5 |
| M8.3-WP4 | 3 | 5 |
| M8.3-WP5 | 3 | 5 |
| M8.3-WP6 | 3 | 5 |
| M8.3-WP7 | 2 | 3 |
| M8.3-WP8 | 3 | 5 |
| M8.3-WP9 | 3 | 5 |
| **合计** | **24** | **40** |

M8 原 20–33.5 pd 加 M8.3 24–40 pd，扩为 **44–73.5 pd / 19 包**。

## 6. 卡片对应

| 包 | Issue |
|---|---|
| M8.3 期子卡 | [#461](https://github.com/ShiningRay/sebas/issues/461) |
| M8.3-WP1 | [#462](https://github.com/ShiningRay/sebas/issues/462) |
| M8.3-WP2 | [#463](https://github.com/ShiningRay/sebas/issues/463) |
| M8.3-WP3 | [#464](https://github.com/ShiningRay/sebas/issues/464) |
| M8.3-WP4 | [#465](https://github.com/ShiningRay/sebas/issues/465) |
| M8.3-WP5 | [#466](https://github.com/ShiningRay/sebas/issues/466) |
| M8.3-WP6 | [#467](https://github.com/ShiningRay/sebas/issues/467) |
| M8.3-WP7 | [#468](https://github.com/ShiningRay/sebas/issues/468) |
| M8.3-WP8 | [#469](https://github.com/ShiningRay/sebas/issues/469) |
| M8.3-WP9 | [#470](https://github.com/ShiningRay/sebas/issues/470) |

十张卡均为 M8 milestone / Todo / ShiningRay；期子卡 `kind:tracking`，九张工作包无 kind label。原生 `blocked_by` 已按 §4 DAG 建立并回读；#144 增加 #470 为发版前置。
