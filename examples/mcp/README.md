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
