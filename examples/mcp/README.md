# MCP Server 示例（`sebas mcp serve`）

外部 MCP client 连接本机 facade 的最小配置。凭据只放在环境变量里，文件里写 `replace-with-a-long-random-token` 占位。

## 启动

```sh
export SEBAS_MCP_TOKEN="$(openssl rand -hex 32)"   # 单 principal 模式的 token
sebas mcp serve \
  --port 18792 \
  --principals examples/mcp/principals.example.json \
  --catalog examples/mcp/catalog.example.json \
  --ipc 127.0.0.1:18791 \
  --ipc-token-env SEBAS_ADMIN_TOKEN
```

- `--principals` 决定 token → principal 映射与白名单；没有配置的凭据一律 401。
- `--catalog` 只暴露静态只读资源与提示词，不提供任意文件路径读取。
- `--ipc` 指向本机 gateway；`tools/call` 经 gateway 的 `Tools::Executor` 执行（hook、L3 审批、台账、预算复用），serve 进程不打开 SQLite。
- 未给 `--ipc` 时 `tools/call` 直接失败（fail-closed），`tools/list` 为空。

## 客户端侧

```jsonc
{
  "mcpServers": {
    "sebas": {
      "url": "http://127.0.0.1:18792/mcp",
      "headers": { "Authorization": "Bearer ${SEBAS_MCP_TOKEN}" }
    }
  }
}
```

`prompts/get` 只返回模板内容，不执行、不扩大权限；资源与 prompt 正文按不可信数据处理。

## 网关挂载（`mcp.server`）

不必另起 `sebas mcp serve`：把 `/mcp` 挂到 gateway 的 HTTP 监听器上，复用同一个 Executor。

```yaml
mcp:
  server:
    enabled: true
    transport: streamable-http
    http_path: /mcp
    auth:
      mode: token
      token_ref: mcp/server/token
    expose:
      tools: [memory.search, session.read]
      resources: []
      prompts: []
```

- `token_ref` 是 vault 引用，形态 `<channel_type>/<account_id>/<name>`；token 本体只存 vault，不写配置。
- 工具按 `expose.tools` 白名单过滤（与 `sebas mcp serve --allow-tools` 同一口径），`tools/call` 走 gateway 的
  `Tools::Executor`；`resources`/`prompts` 走静态目录（本挂载当前为空集，未知 URI 报 `-32602`）。
- 未配置 `mcp.server` 时 `/mcp` 不存在（404），不改变现有 HTTP 行为。

写入 token（只从标准输入读，不回显）：

```sh
sebas mcp token set mcp/server/token < token.txt   # 或 printf '%s\n' "$TOKEN" | sebas mcp token set ...
sebas mcp token status mcp/server/token            # present / absent
sebas mcp token delete mcp/server/token            # 幂等
```

客户端侧把 `url` 换成 `http://127.0.0.1:<gateway 端口>/mcp` 即可，`Authorization` 用同一个 token。

## MCP Client（`mcp.servers`，M12-WP3 只读管理示例）

完整双 transport 安全样例见 [`client.example.yaml`](client.example.yaml)：`local-demo`（stdio，argv 不经 shell、
仅白名单 env）与 `remote-demo`（Streamable HTTP，HTTPS + `auth.token_ref: mcp/remote-demo/oauth`）。
两个 server 默认 `enabled: false`，避免示例配置直接拉起进程或访问示例域名；确认命令/URL 后再改为 `true`。
样例不含真实 token、URL 凭据或宿主秘密。

- MCP 来源默认 **default-deny**：目标 Agent 的 `tools.allow` 必须精确列出 `mcp.<server_id>.<tool_name>`
  （`"*"` 不隐含放行 MCP），`local-demo` 示例只列了两个示例名；实际工具名以 `mcp.bridge.tools.list` 为准。
- 配置是唯一写真相；IPC / admin HTTP / CLI / sebas-web 只读，不提供新增、启停或删除 server 命令。
- CLI（经本机已运行 gateway 的 IPC discovery，不直读 SQLite）：

```sh
sebas mcp servers list
sebas mcp servers get local-demo
```

- 管理 HTTP（均须 `Authorization: Bearer <SEBAS_HTTP_TOKEN>`；IPC 同一 JSON）：

```sh
curl -H "Authorization: Bearer $SEBAS_HTTP_TOKEN" http://127.0.0.1:18790/api/v1/mcp.servers.list
curl -H "Authorization: Bearer $SEBAS_HTTP_TOKEN" http://127.0.0.1:18790/api/v1/mcp.servers.get?server_id=local-demo
curl -H "Authorization: Bearer $SEBAS_HTTP_TOKEN" http://127.0.0.1:18790/api/v1/mcp.bridge.tools.list
curl -H "Authorization: Bearer $SEBAS_HTTP_TOKEN" "http://127.0.0.1:18790/api/v1/mcp.calls.get?request_id=<opaque-id>"
```

- `mcp.servers.get` 的 `config` 只含预算/策略/auth 模式摘要，不含 env、URL、token_ref、client_id 或命令；
  `discovery_errors` 与 schema 摘要均有界脱敏，`mcp.calls.get` 只返回结果摘要而非完整正文。
  既有 `mcp.tools.list` / `mcp.tools.call` 仍是 Server Facade 专有 IPC 帧，不混用。
- 本地 fake server / 环回示例只证明协议与治理链，不代表真实外部 MCP 服务或 OAuth 兼容性；真实服务未实测。
