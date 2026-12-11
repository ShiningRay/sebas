# M9.4 WBS：Provider 管理面（v0.7.0）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[provider-admin.md](../../proposals/provider-admin.md)
> 里程碑：M9 · v0.7.0（order 9，track main）｜ 提案 issue：[#695](https://github.com/ShiningRay/sebas/issues/695)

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
