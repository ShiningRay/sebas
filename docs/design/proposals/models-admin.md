# Models 管理面契约：models.list / models.refresh

> 状态：**accepted-design**（2026-12-11，[#696 裁决](https://github.com/ShiningRay/sebas/issues/696#issuecomment-7606202748)）
> 排期：M9.5（随 v0.6.0 交付，order 9），4 个实现包 6.5–9.5 pd，全部以 [M9.1-WP1 #677](https://github.com/ShiningRay/sebas/issues/677) 为前置
> 工作包：[m9-models.md](../plan/wbs/m9-models.md)｜协同：#695（Provider 管理面，非硬依赖）
> 2026-12-19 收尾修订：文中「读命令匿名 / 匿名可读」是定稿时口径，已随 2026-12-16 Maintainer 收紧裁决（#853）废止——
> HTTP 仅 `sessions.list` 匿名，其余读命令一律要求 token；正文保留定稿表述，现行口径以 [09-admin-protocol.md](../spec/09-admin-protocol.md) §9.3 为准。

## 1. 背景

`model` 是自由字符串，`src` 无任何 `/models` 拉取实现，配置期零校验：写错模型名要到首次请求才 4xx 暴露；
Web/TUI 给不出候选清单。本契约补两个只读命令，把「远端模型清单」作为带来源与时间的易失事实暴露出来。

## 2. 裁决要点

1. §9.2 增 models 域（新增契约）。
2. 软校验：只在缓存命中时警告，不拒绝配置；缓存未命中不为写路径拉取。
3. 协议级分派解析，失败显式返回 `unsupported` / `unauthorized` / `unreachable`，绝不空数组冒充。
4. 两命令均要求 admin token（出站请求可探测内网，有意偏离读命令匿名惯例）；进程内缓存 TTL 600s，refresh 绕过。
5. 不过滤非对话模型：wire 无可靠类型字段，返回原样条目。

## 3. 命令面

| 命令 | 认证 | 载荷 |
|---|---|---|
| `models.list { provider }` | token | `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}` |
| `models.refresh { provider }` | token | 同上，`cached:false` |
| `models.add { name, model }` | token | `{name, model, applied, extra_models, hidden_models}` |
| `models.remove { name, model }` | token | 同上 |
| `models.enable { name, model }` | token | 同上 |

手动条目管理（M9.5 扩展）：`models.add` 追加 `providers.<name>.extra_models`（与远端拉取合并去重，
解除同名隐藏）；`models.remove` 对 extra 条目直接移除、对远端拉取条目写入 `hidden_models` 隐藏
（不碰缓存本体）；`models.enable` 从 `hidden_models` 移除隐藏（未隐藏时幂等 200）。三者走
providers 写管线同一份「reload 先验后换 + 原子落盘」；空列表不落键。展示层合并：payload 返回
全集（远端 ∪ extra ∪ hidden），hidden 条目 `enabled: false` 供滑块灰显——禁用条目留在清单里
才滑得回来；extra 条目 `owned_by: "manual"`。

错误码（`error_response`，不返回空清单）：

| 情形 | code | 备注 |
|---|---|---|
| provider 不存在（配置与 SPEC_TABLE 均无） | `not_found` | 不触发出站 |
| 协议无枚举实现 | `unsupported` | `protocol` 不在 `PROTOCOL_FORMATS` 时 |
| 401/403 | `unauthorized` | 不回显响应体 |
| 网络/超时/非 JSON | `unreachable` | 含传输守卫拒绝（明文 http） |
| 端点 404 | `unsupported` | 厂商未实现该端点 |

## 4. 拉取与解析

- `GET <base_url>/models`，openai-compatible 用 `Authorization: Bearer <key>`，anthropic 用 `x-api-key` +
  `anthropic-version`（常量 `2023-06-01`）。
- 解析：`{data:[{id, owned_by?}]}`；`data` 缺失或非数组 → `unreachable`（格式不符不猜）。
- 传输守卫复用发送路径口径：远程明文 http 拒绝，环回放行，`providers.<name>.allow_insecure_http: true` 显式放行。
  守卫从 `HttpProvider#transport_guard` 抽成 `Providers::Transport.guard(uri, allow_insecure)` 单一实现，两条路径共用。
- 超时 10s；失败不重试（命令可重发）。

## 5. 缓存

- 进程内每 provider 一条：`{models, fetched_at, base_url}`；TTL 固定 600s，不做配置键。
- `models.list` 命中即返回 `cached:true`；未命中执行拉取。
- `models.refresh` 恒拉取并覆盖缓存。
- 缓存键含 `base_url`：配置热更新换端点后旧缓存不命中（对比后丢弃）。
- 不落 SQLite：远端易失事实，落库引入同步与失效问题。

## 6. 与 agents 软校验

`agents.create` / `agents.update` 在写成功后（不阻断）做一次纯内存检查：provider 缓存命中且 `model` 不在
`models[].id` 中 → 回执加 `warnings: ["model '<x>' not found in <provider> model list"]`；缓存未命中或拉取失败
→ 不加警告、不拉取。`model` 的自由字符串语义不变。

## 7. spec §9.2 契约行

```
| 模型 | `models.list {provider}` / `models.refresh {provider}`（token 认证；进程内缓存 600s；失败显式 unsupported/unauthorized/unreachable） |
```

## 8. 非目标

- 模型元数据（context_window / 价格 / 能力）承诺——字段以 wire 实际返回为准。
- 配置期硬校验、自动选模、模型能力路由。
- embedding / rerank 过滤（无可靠类型字段）。
- 缓存持久化与跨进程共享。

## 9. 风险

| 风险 | 处置 |
|---|---|
| 恶意 base_url 借拉取探测内网 | 传输守卫 + token 认证；不跟随重定向 |
| 厂商 `/models` 不稳定或字段漂移 | 显式失败码；解析只认 `data[].id`，多余字段忽略 |
| 缓存与配置热更新不一致 | 缓存键含 base_url，端点变更即失效 |
| 出站请求日志泄露密钥 | 请求日志只记 method/url/status，不记 header |

## 10. 验收

- `models.list` 命中缓存 `cached:true`、refresh 后 `cached:false` 且 `fetched_at` 前进。
- 401 / 404 / 网络错误 / 明文 http 四类显式错误码，均不返回空数组。
- 环回 http 放行；远程明文 http 默认拒绝、`allow_insecure_http:true` 放行。
- `agents.update` 缓存命中且模型不存在 → 回执带 warning，配置照常写入。
- 两命令无 token 均 401；请求日志无 header。

## 11. 排期

M9.5 四包 6.5–9.5 pd：WP1 拉取与解析 3–4｜WP2 缓存与命令接线 2–3｜WP3 软校验 1–1.5｜WP4 契约行与文档 0.5–1。

**落地记录（2026-12-14）**：WP1 #726（PR #807，合并 `58f4b5e`）｜WP2 #727（PR #809，合并 `a8aaae0`）｜
WP3 #728（PR #810，合并 `856d804`）｜WP4 #729。实现载荷与 §3 逐字段一致：`cached` 在 `list` 命中缓存时为
`true`，`refresh` 与未命中拉取后为 `false`。
