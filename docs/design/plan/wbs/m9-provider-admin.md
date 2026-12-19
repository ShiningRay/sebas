# M9.4 WBS：Provider 管理面（随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[provider-admin.md](../../proposals/provider-admin.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：[#695](https://github.com/ShiningRay/sebas/issues/695)

## 期目标与口径

- **目标**：把 `providers.<name>` 从「只能手改 YAML」升级为管理面六命令——只读视图（list/get）、
  写管线（create/update/delete，预检 + 原子写 + 回滚）、密钥轮换（rotate-key 只写 vault）。
  配置仍是唯一事实源，写产出与手写 YAML 同形状。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0。
- **周期**：4 个实现包合计 7–10 pd；与 M9.1–M9.3 共用 M9 周块，按单人容量在 B.2 重排。
- **设计前置**：契约已于 2026-12-11 定稿（[#695 裁决](https://github.com/ShiningRay/sebas/issues/695#issuecomment-7605704305)）。
- **共享前置**：四包都以 M9.1-WP1（共享命令服务，[#677](https://github.com/ShiningRay/sebas/issues/677)）
  为前置。

## 包总览

| 包 | 主题 | 估时 | 前置 |
|---|---|---|---|
| M9.4-WP1 | providers.list / get 只读视图与来源标注 | 2–2.5 pd | #677 |
| M9.4-WP2 | create / update / delete 写管线与引用检查 | 3.5–5 pd | #677、WP1 |
| M9.4-WP3 | rotate-key 与密钥脱敏 | 1–1.5 pd | #677、WP1 |
| M9.4-WP4 | spec §9.2 契约行与文档回写 | 0.5–1 pd | WP2、WP3 |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
#677 ─┬─> WP1 ─┬─> WP2 ─┐
      │        └─> WP3 ─┴─> WP4
```

## M9.4-WP1 providers.list / get 只读视图与来源标注

- **目标**：只读命令先落地，`base_url_source`（config / spec_table）与 `api_key.status` 口径定死，
  为写命令提供同一份解析视图。
- **范围**：`src/admin/service/`（providers 域方法）、`src/admin/ipc/`、`src/admin/http/` 接线、
  `src/providers/providers.cr`（只读 `spec_for` 复用，不改 resolve）。
- **交付物**：两命令、`base_url_source` 判定（配置字段非空 → config；否则 SPEC_TABLE 命中 → spec_table）、
  `api_key.status`（vault.get 有值 → configured；否则 missing）。
- **非目标**：任何写命令；不回显密钥值；不返回明文 api_key 字段。
- **验收**：`deepseek` 无 base_url 时 `base_url_source=spec_table`；自定义厂商显示 config 值；
  密钥状态区分配置/缺失；未知 name `not_found`；IPC/HTTP 形状一致；读命令匿名。
- **估时**：2–2.5 pd。

## M9.4-WP2 create / update / delete 写管线与引用检查

- **目标**：§5 写管线——`YAML::Any` 单段合并 → `reload_from_content` 预检 → 原子写 → 失败回滚；
  delete 前做引用检查。
- **范围**：`src/admin/service/`、两种传输接线、`src/platform/config/`（`reload_from_content` 复用，
  不改语义）、`src/platform/setup/document.cr`（抽取可复用的 YAML::Any 合并助手，或同口径新写）。
- **交付物**：三命令、校验规则表、`Providers.resolve` 写后预检、原子写与回滚、引用检查
  （`agents.<id>.provider` / `provider_ref` / `fallbacks[].provider`）、`reload_failed` 错误回执。
- **非目标**：loader 强制 base_url（裁决 Q2 明确不做）；保留 YAML 注释；级联清空引用。
- **验收**：预检失败不落盘、配置不动；写失败回滚到旧配置；重名/非法 protocol/缺 base_url 三类拒绝；
  delete 被引用 `conflict` 并列引用者；写入产出可被 loader 重新加载。
- **估时**：3.5–5 pd。

## M9.4-WP3 rotate-key 与密钥脱敏

- **目标**：`providers.rotate-key` 只写 `vault("provider", name, "api_key")`；密钥值全程脱敏。
- **范围**：`src/admin/service/`、两种传输接线、`src/platform/keys/vault`（只调用 `set`）、
  日志/账本调用点（确认不落密钥）。
- **交付物**：命令、provider 存在性检查、vault 失败 fail-closed 回执、脱敏 spec。
- **非目标**：YAML 明文迁移（已有 GatewaySecrets 闭环）；密钥查看/回读命令。
- **验收**：rotate 后 `vault.get` 为新值；错误消息/账本/日志无密钥值；vault 不可用回执 `internal`
  且不返回旧值；未知 provider `not_found`。
- **估时**：1–1.5 pd。

## M9.4-WP4 spec §9.2 契约行与文档回写

- **目标**：§9.2 增「厂商」行，并把命令分组、契约正文与实现载荷对齐。
- **范围**：`docs/design/spec/09-admin-protocol.md`、`docs/design/proposals/provider-admin.md`、
  `docs/design/plan/wbs/m9-provider-admin.md` 交叉引用。
- **交付物**：契约行、分组更新、文档一致性自检。
- **非目标**：其他管理面命令的契约行；行号锚（docs 门禁拦截）。
- **验收**：`check_docs` FAIL=0；`verify docs` 改动文件 0 blocker；spec 字段与实现载荷一一对应。
- **估时**：0.5–1 pd。

## 交付记录

### M9.4-WP1 providers.list / get 只读视图与来源标注（#720，2026-12-13）

- 新增 `src/admin/service/providers_view.cr`：`ProvidersView#list` / `#get`。配置侧由注入 proc 提供
  `Hash(String, Config::ProviderConfig)`（生产取 `Config::CURRENT.providers`，热更新后立即可见，
  不另读 YAML 原文）；密钥侧只调 `vault.get("provider", name, "api_key")` 回答有无。
- `base_url_source` 两态定死：配置 `base_url` 非空白 → `config`；缺省/空白且 `SPEC_TABLE` 命中
  → `spec_table`（`deepseek` 无 base_url 时回退规格表地址）；两者皆无 → `base_url: null`、
  来源记 `config`（无值可来源），resolve 侧仍 fail-closed。
- `api_key.status` 只有 `configured | missing`：vault 未装配或读取抛 `VaultError` 一律 `missing`
  （fail-closed，不猜）。密钥值不出视图——载荷、错误消息、404 文案都不含值，spec 断言
  `to_json` 不含测试密钥。
- 接线：`Commands` 两命令（未注入 501）、`COMMAND_ROUTES` 两条 GET、`GatewayHooks#wire_providers_view`。
- 证据：`spec/admin/providers_view_spec.cr` 六例全绿（spec_table/config/空白串、vault 两态与读取键、
  无 vault、404/400、Commands 注入前后同形）；全仓 `crystal spec` 2098 examples 0 failures
  （10 pending 既有）；`ameba` 0 issues；`crystal tool format --check` 通过；`check_docs` FAIL=0。

### M9.4-WP2 create / update / delete 写管线与引用检查（#721，2026-12-13）

- 新增 `src/admin/service/providers_writer.cr`：三段式写管线。① 入参校验（name 正则/长度、
  protocol 白名单、base_url 绝对 http(s)、远程明文 http 须 allow、新 provider 不在规格表时
  base_url 必填）→ ② `Providers.resolve(name, nil, "<name>/probe", cfg, spec, nil, nil)` 预检，
  解析失败整体拒绝且不落盘 → ③ `YAML::Any` 合并 `providers.<name>` 段（只改该段，其余键保留；
  往返丢注释与 `setup/document.cr` 同口径）→ `reload_from_content` 先验后换（拒绝时进程内配置
  不动）→ 同目录 tmp+fsync+rename 原子写回；写盘失败用旧文本回滚配置引用并回 `internal`。
- 回执（create/update/delete 同形）：`{name, applied:true, restart_required, degraded, warnings}`
  ——`restart_required`/`degraded` 透传 `ReloadResult`。delete 的 `referenced_by` 载荷为
  `[{agent, field}]`（`provider` / `provider_ref` / `fallbacks` 三字段），409。
- `update` 只改 `base_url` / `allow_insecure_http`（显式传不同 `protocol` → 400）；`base_url`
  传空串 = 回退规格表；省略 `allow_insecure_http` = 保持现值。改 base_url 不做引用检查
  （契约 §6：同一 provider 换端点不阻断）。
- 密钥：create/update 的 `api_key` 在文件写成功后才写 `vault("provider", name, "api_key")`，
  vault 未装配或报错只进回执 `warnings`（不改进程内配置、不回显密钥值、不落日志）；delete
  落盘后 `vault.delete` 清残留，失败同样只警告。
- 接线：`Commands` 三写命令（`AUTH_REQUIRED` + 未注入 501 + 入参分派）、`COMMAND_ROUTES` 三条
  POST、`GatewayHooks#wire_providers_writer`（复用运行中 `ReloadManager`；config 未落盘或嵌入式
  不注入，不自行写文件）。
- 证据：`spec/admin/providers_writer_spec.cr` 十例全绿（create/重名/非法入参/远程明文 http/
  update/404/引用 409/delete 清 vault/reload 拒绝保文件/vault 缺失 warnings 不含密钥）。

### M9.4-WP3 rotate-key 与密钥脱敏（#722，2026-12-13）

- 新增 `ProvidersWriter#rotate_key`：`{name, api_key}` 只写 `vault.set("provider", name,
  "api_key", secret)`，不碰 YAML、不触发热重载；provider 不存在 `not_found`（先查配置）。
- fail-closed：vault 未装配或抛 `VaultError` 时回 `internal`（500），配置与旧值都不动；
  回执与日志只带 provider 名，密钥值不进回执、日志或错误消息。
- 接线：`Commands#providers_rotate`（`providers.rotate-key` 入 `AUTH_REQUIRED`/`COMMANDS`，
  未注入 501）+ `COMMAND_ROUTES` 一条 POST；载荷不进日志（传输层只记命令名）。
- 证据：`spec/admin/providers_writer_spec.cr` 新增四例（rotate 只写 vault 且 YAML 不动、
  回执不含密钥；未知 provider 404 且不写 vault；缺 `api_key` 400；vault 失败 500 且回执无密钥、
  文件不动），全套十四例全绿；`ameba` 0 issues、`crystal tool format --check` 通过。

### M9.4-WP4 spec §9.2 契约行与文档回写（#723，2026-12-13）

- 契约行核对：`docs/design/spec/09-admin-protocol.md` 的「厂商」行列出六命令
  （`providers.list / get / create / update / delete`、`providers.rotate-key`）并注明
  「密钥只写 vault，命令永不回显值」，与实现一一对应；只读命令 `list` / `get` 在
  「匿名可读命令」分组，四条写命令（`create` / `update` / `delete` / `rotate-key`）在
  token 命令分组，与 §3 认证栏一致。
- 字段对照：`providers.list` 回执 `{providers:[{name, protocol, base_url, base_url_source,
  allow_insecure_http, api_key:{status}}]}`（`providers_view.cr` 逐字段核对）；
  create/update/delete 回执 `{name, applied, restart_required, degraded, warnings}`；
  delete 冲突载荷 `{referenced_by:[{agent, field}]}`；rotate-key 回执
  `{name, api_key:{status}}`——与 §3 表一致。
- 文档回写：提案状态行保留 `accepted-design` 并增「2026-12-13 实现落地」修订记录，
  §12 排期补落地日期；本文件交付记录补 WP4。
- 证据：`ruby tools/check_docs.rb` FAIL=0（WARN 58 既有）；`verify docs` 三个改动文件均 ok。
