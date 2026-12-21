# Provider 管理面契约：providers.* 六命令

> 状态：**accepted-design**（2026-12-11，[#695 裁决](https://github.com/ShiningRay/sebas/issues/695#issuecomment-7605704305)）
> 排期：M9.4（随 v0.6.0 交付，order 9），4 个实现包 7–10 pd，全部以 [M9.1-WP1 #677](https://github.com/ShiningRay/sebas/issues/677) 为前置
> 工作包：[m9-provider-admin.md](../plan/wbs/m9-provider-admin.md)｜相关：#214（ProviderConfig）、#650（Web 管理台 Models 视图）
> 修订记录：2026-12-11 定稿（accepted-design，#695）。2026-12-13 实现落地：六命令已进
> spec §9.2 契约表与命令表（`providers.list` / `get` #720、`create` / `update` / `delete` #721、
> `rotate-key` #722；契约行与文档回写 #723）。
> 2026-12-19 收尾修订：文中「读命令匿名 / 匿名可读」是定稿时口径，已随 2026-12-16 Maintainer 收紧裁决（#853）废止——
> HTTP 仅 `sessions.list` 匿名，其余读命令一律要求 token；正文保留定稿表述，现行口径以 [09-admin-protocol.md](../spec/09-admin-protocol.md) §9.3 为准。

## 1. 背景

`providers.<name>` 目前只能手改 `config.yaml`，管理面零命令、spec §9.2 无 providers 域。手写两个坑：
`protocol` 只认两个值；新厂商 `base_url` 留空会回退到不存在的 SPEC_TABLE 条目，直到运行期 resolve 才失败。

## 2. 裁决要点

1. **§9.2 增 providers 行**——新增契约，不是实现既有声明；Models 视图据此可有写路径。
2. **base_url 必填由命令侧强制**，loader 不校验，历史 YAML 接受面不变；创建前用 `Providers.resolve`
   做「写后能否解析」预检。
3. **delete 被引用即拒绝**（`conflict` 列引用者），不级联。
4. **update 禁改 protocol**——改协议等于换 wire 格式，要求新建 provider 再改 agent 引用。
5. 密钥按现有 vault 命名空间：`keyring:provider/<name>/api_key`（`gateway_secrets.cr` 的
   `vault.get("provider", name, "api_key")`）；YAML 不存引用、不存明文。

## 3. 命令面

| 命令 | 性质 | 载荷 |
|---|---|---|
| `providers.list` | 读（匿名） | `{providers:[{name, protocol, base_url, base_url_source, allow_insecure_http, api_key:{status}}]}` |
| `providers.get {name}` | 读（匿名） | 单项；`name` 未知 `not_found` |
| `providers.create` | 写（token） | `{name, protocol, base_url?, allow_insecure_http?, api_key?}` |
| `providers.update` | 写（token） | `{name, base_url?, allow_insecure_http?, api_key?}`（protocol 不可改） |
| `providers.delete` | 写（token） | `{name}`；被引用 `conflict` |
| `providers.rotate-key` | 写（token） | `{name, api_key}`；只写 vault，回执 `{name, api_key:{status}}` |

`base_url_source ∈ config | spec_table`；`api_key.status ∈ configured | missing`（不区分来源，
因为 YAML 明文已被迁移抹除）。**任何命令都不回显密钥值**，`rotate-key` 的 `api_key` 字段
不进日志、不进账本、不进错误消息（错误只带 provider 名）。

## 4. 校验规则

| 字段 | 规则 | 失败码 |
|---|---|---|
| `name` | `^[a-z][a-z0-9_-]*$`，≤32 | `validation_error` |
| `protocol` | `openai-compatible` \| `anthropic`（`PROTOCOL_FORMATS`） | `validation_error` |
| `base_url` | `http(s)://` 绝对 URL；远程明文 http 须 `allow_insecure_http:true` | `validation_error` |
| `base_url` 必填 | 新 provider 且不在 `SPEC_TABLE` → 必填 | `validation_error` |
| 重名 | `create` 已存在 | `conflict` |

`create`/`update` 成功后调用 `Providers.resolve(name, nil, "#{name}/probe", cfg, spec, nil, nil)` 预检，
解析失败即整体拒绝、不落盘。

## 5. 写管线（与 §11.2 先验后换同口径）

1. 读 `config.yaml` 原文；用 `YAML::Any` 合并 `providers.<name>` 段（只改该段，其余键原样保留；
   `YAML::Any` 往返会丢注释，与 `setup/document.cr` 同口径，文档明示）。
2. `reload_from_content(candidate)`：拒绝则原样返回 `errors`，**进程内配置不动**。
3. 接受后原子写回（同目录 tmp + rename）；写失败则 `reload_from_content(old)` 回滚并返回 `internal`。
4. 回执 `{name, applied:true, restart_required, degraded}`（透传 `ReloadResult`）。

`delete` 额外步骤：引用检查通过 → 候选文本删段 → 预检 → 落盘 → `vault.delete("provider", name, "api_key")`
（vault 失败不回滚文件，但回执 `warnings` 明示残留密钥）。

## 6. 引用检查（delete / update 改 base_url 前）

扫描 `agents`：`provider == name`、`provider_ref == name`、`fallbacks[].provider == name` 任一命中即
`conflict`，载荷 `{referenced_by:[{agent, field}]}`。`update` 改 base_url 不阻断（同一 provider 换端点）。

## 7. rotate-key

`vault.set("provider", name, "api_key", secret)`；provider 不存在 `not_found`（先查配置）。成功即对
所有引用 agent 生效（下一 turn 取新 key，与 `GatewaySecrets#provider_secrets` 同源）；
vault 不可用 fail-closed，配置不动。

## 8. spec §9.2 契约行

```
| 厂商 | `providers.list / get / create / update / delete`；`providers.rotate-key`（密钥只写 vault） |
```

## 9. 非目标

- 明文 `api_key` 配置迁移（`GatewaySecrets` 已闭环，管理面不再接受 YAML 明文）。
- 测试连接 / 拉模型清单。
- SPEC_TABLE 运行期扩充。
- Models 视图前端渲染。

## 10. 风险

| 风险 | 处置 |
|---|---|
| 管写入使 `config.yaml` 丢注释 | 与 setup 同口径，文档明示；不改用 round-trip 保留注释的库 |
| `delete` 后 agent 引用失效但预检无法覆盖所有运行态 | 引用检查 + 回执列出引用者；运行期 resolve 仍 fail-closed |
| `rotate-key` 秘密泄露进日志 | 契约级禁用：字段不进日志/账本/错误，实现用专门的 redact 路径 |

## 11. 验收

- 六命令在 IPC 与 HTTP 形状一致；写命令 token 认证，读命令匿名。
- `create` 新厂商缺 base_url、protocol 非法、重名三类拒绝；`delete` 被引用拒绝并列引用者。
- 预检失败配置不动、文件不落盘；落盘失败回滚配置。
- `rotate-key` 后下一 turn 用新密钥；旧密钥 `vault.get` 不可见；账本与日志无密钥值。
- loader 接受面无变化（历史 YAML 仍可加载）。

## 12. 排期

M9.4 四包 7–10 pd：WP1 只读视图 2–2.5｜WP2 写管线（含引用检查）3.5–5｜WP3 rotate-key 1–1.5｜WP4 契约行与文档 0.5–1。
2026-12-13 四包全部落地（#720–#723）。
