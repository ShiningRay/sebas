# 插件管理面契约：plugins.* 九命令与 capability 服务端确认

> 状态：**accepted-design**（2026-12-11，[#694 裁决](https://github.com/ShiningRay/sebas/issues/694#issuecomment-7611661947)）
> 排期：M9.7（随 v0.6.0 交付，order 9），5 个实现包 8.5–13 pd，全部以 [M9.1-WP1 #677](https://github.com/ShiningRay/sebas/issues/677) 为前置
> 工作包：[m9-plugins.md](../plan/wbs/m9-plugins.md)｜协同：#675（写命令鉴权口径）、#676（Plugins 视图）
> 实现进度（2026-12-14）：WP1 #743、WP2 #744、WP3 #745、WP4 #746 均已合并，WP5 #747 完成 §9.2 契约行回写；
> 包表与交付记录见 [m9-plugins.md](../plan/wbs/m9-plugins.md)
> 2026-12-19 收尾修订：文中「读命令匿名 / 匿名可读」是定稿时口径，已随 2026-12-16 Maintainer 收紧裁决（#853）废止——
> HTTP 仅 `sessions.list` 匿名，其余读命令一律要求 token；正文保留定稿表述，现行口径以 [09-admin-protocol.md](../spec/09-admin-protocol.md) §9.3 为准。

## 1. 背景

`docs/design/spec/09-admin-protocol.md` §9.2 声明了 9 个 `plugins.*` 命令，`src` 零实现；
插件装卸只能敲 `sebas plugin …`。`src/plugins/` 的运行时（manifest、hook bus、dispatch、runner、
registry）已完整，**缺的是管理面传输层**，不是插件能力本身。

本契约把管理面补成「校验 + 调既有 `PluginService` + 形状化回执」，并把 `spec §12.7` 的
「新增 capability 必须显式确认」从 CLI 的布尔开关升级为**服务端差集比对**——这是本契约唯一的新安全逻辑。

## 2. 事实基线（2026-12-11，main `f5b3e8c`）

提案初稿的一半前提已被现有实现覆盖，先钉住，避免把既有行为重复实现：

| 事实 | 证据 |
|---|---|
| 命令面零命中 | `git grep 'plugins\.' src` 只命中配置键与 `Log.for("plugins.*")`；`plugins.list\|install\|validate` 0 命中 |
| 状态机与写入口已具备 | `PluginService` 的 `activate` / `rollback` / `enable` / `disable` / `uninstall` / `list`（`src/plugins/service.cr`） |
| `uninstall` 引用检查已 fail-closed | `service.cr:208-234` 先 `find_references`（`:356`）扫 `plugin:<id>` / `plugins.<id>`，有引用即 raise；`purge` 另需 `confirmed`，拒绝发生在任何删除之前 |
| `capability_driver_missing` 已 fail-closed | `src/plugins/capabilities.cr:51`、`src/plugins/runner.cr:508` |
| 已安装事实源已有 | `plugins/registry.json`（`Installer::PluginRecord`：versions / sha256 / enabled / active_version / approved_capabilities） |
| `activate` / `enable` / `rollback` 语义已定 | spec §12.8：`enable` 首启、`activate` 版本原子热切换（含迁移协调）、`rollback` = activate 到旧版本；三者不可合并 |
| **真缺口一** | 首装首次 `enable` 在 `Installer#enable`（`src/plugins/installer.cr:188-200`）无 `previous` 时**无条件**把 manifest 全量 capability 登记为 approved，不看任何确认标记 |
| **真缺口二** | 无 `get` / `validate` 的管理面形状；CLI `validate` 只打印 OK/FAIL 行 |

## 3. 裁决要点

1. **落点单一**：`src/admin/service/plugins.cr` 薄封装 `PluginService`，不复制插件逻辑、不直连 registry 文件。
2. **确认在服务端**：新增 `PluginService#capability_diff(id, version)`，返回 `new` / `already` 两份列表；
   管理面 `install` / `enable` 必须带 `confirm_new_capabilities`，服务端比对不等即拒绝。前端弹窗不构成约束。
3. **`disable` 不 fail-closed**：按 spec §12.9 只回执 `references` 提示并继续执行；引用拒绝只留在 `uninstall`。
   disable 若拒绝，「先停旧后端、再改引用」的顺序不可逆。
4. **写命令鉴权随 #675**：本契约不自定网络可达性；只规定 `install` 接受服务器本地路径、无 URL 下载分支。
   若 #675 定「仅环回」，插件写命令随之收紧。
5. **rollback 按 spec**：默认保留「当前版 + 上一已知可回滚版」，管理面不暴露 N 版保留策略与磁盘占用。

## 4. 命令面

| 命令 | 认证 | 载荷 | 回执要点 |
|---|---|---|---|
| `plugins.list` | 匿名 | 空 | `plugins:[{id, versions[], active, enabled, approved_capabilities[]}]`，按 id 升序 |
| `plugins.get {id}` | 匿名 | id | 上述条目 + 每版本 `{version, api_version, capabilities[], hooks[], entry, sha256}` |
| `plugins.validate {path}` | **token** | 本地目录路径 | `{valid, id?, version?, capabilities[], hooks[], errors[]}`，不写盘 |
| `plugins.install {path, confirm_new_capabilities[]}` | token | 本地包路径 | `{id, version, enabled:false, new_capabilities[], already_approved[], installed:true}` |
| `plugins.enable {id, confirm_new_capabilities[]}` | token | id | `{id, enabled:true, active_version, approved_capabilities[]}` |
| `plugins.disable {id}` | token | id | `{id, enabled:false, references[]}`（引用只提示） |
| `plugins.activate {id, version}` | token | id + 版本 | `{id, active_version, migrated, restored}` |
| `plugins.rollback {id, version}` | token | id + 版本 | 同 activate；版本不兼容即 `not_compatible` |
| `plugins.uninstall {id, purge?, confirm_purge?}` | token | id | `{id, removed_code, purged, references[]}` |

`plugins.validate` 走 token 而非匿名：它读服务器本地路径的 `manifest.json`，匿名开放等于路径存在性探测，
与 `models.refresh` 的出站探测同一处置。读命令 `list` / `get` 只读 registry，维持匿名。

## 5. capability 差集与确认

```
POST plugins.enable {id, confirm_new_capabilities: ["cache_store.get", "hooks.timer"]}
  → capability_diff(id, 目标版本) = {new: ["hooks.timer"], already: ["cache_store.get"]}
  → new 与 confirm_new_capabilities 排序后逐项相等？否 → capability_confirmation_mismatch
     回执 { missing: [...], unexpected: [...] }，不调用 enable
  → 是 → installer.enable(id, approve_new_capabilities: true)
```

- `capability_diff` 的「已授权集」取 `PluginRecord#approved_capabilities`；「目标集」取目标版本 manifest 的
  `capabilities_list`（`version_manifest` 已能按版本读）。`new = 目标集 - 已授权集`。
- 绑定 CLI：`sebas plugin enable --approve-capabilities` 保持布尔语义（本地可信入口），但拒绝时的错误消息改用
  `capability_diff` 输出**逐项列出**新增能力，替代今天的整串拼接；管理面才要求列表。
- 首装路径同样比对：`Installer#enable` 的无条件登记只在服务层比对通过后才被调用，语义不变、闸门前移。
- 空差集（无新增）时 `confirm_new_capabilities` 可省略；传了非空列表而差集为空 → `unexpected` 拒绝，防止盲发全量清单。

## 6. 状态机与幂等

`absent → staged → installed(disabled) → enabled(active)`，沿用 spec §12.7：

- `install` 只落版本目录并注册，**不启用**；同 ID 同版本同摘要重复安装幂等返回 `installed:true`，
  同版本不同摘要 `invalid_package`（要求递增版本）。
- `enable` 重复调用对已启用同版本幂等短路（`PluginService#enable` 已有）。
- `activate` 走既有迁移事务：排空 → 检查点 → 迁移 → 校验 → 换指针；失败保持封锁并上抛 `lifecycle_failed`。
- `rollback` 只接受 registry 中已安装且 `data_schema` 不低于当前的版本，否则 `not_compatible`。
- `uninstall` 默认只删代码与注册项，保留 `plugin-config/` 与 `plugin-data/`；`purge:true` 必须同时
  `confirm_purge:true`，否则 `purge_confirmation_required`（fail-before-mutate，拒绝发生在删除之前）。

## 7. 错误码

| 情形 | code | 备注 |
|---|---|---|
| id 未安装 | `not_found` | 不触达 registry 之外的状态 |
| manifest / 白名单校验失败 | `invalid_package` | 附带 `errors[]`，与 CLI `validate` 同口径 |
| 差异清单不匹配 | `capability_confirmation_mismatch` | 附 `missing[]` / `unexpected[]` |
| host driver 未登记 | `capability_driver_missing` | 既有 fail-closed，透传 |
| uninstall 被引用 | `referenced` | 附 `references[]` |
| uninstall 时仍 enabled | `enabled` | 提示先 disable |
| purge 未确认 | `purge_confirmation_required` | 附删除范围（config + data 路径） |
| 生命周期动作或迁移失败 | `lifecycle_failed` | 附 `error_code` / `error_message` |
| rollback 数据 schema 不兼容 | `not_compatible` | 提示恢复匹配备份 |

## 8. spec §9.2 契约行

```
| 插件 | `plugins.list / get / validate / install / enable / disable / activate / rollback / uninstall`；写命令 token 认证（鉴权口径随 §9.1 与 #675）；install/validate 只接受服务器本地路径；新增 capability 由服务端差集比对确认（`capability_confirmation_mismatch`）；卸载前引用检查 fail-closed（§12.7~§12.10） |
```

该行与 `09-admin-protocol.md` §9.2 逐字一致。写命令鉴权口径随 #675 统一裁决：本契约只声明
「写命令必须 token」，不预先决定 gateway 的网络可达性与 token 发放范围；IPC 与 HTTP 两种传输
共用同一命令语义（`src/admin/service/commands.cr` 是单点）。

## 9. 非目标

- `pack` / `dev` / `bench`（离线开发命令，不需要 gateway 权限，spec §12.10 已划）。
- 远程 URL 安装、插件市场、在线升级通道。
- N 版保留策略、磁盘占用展示（rollback 只按 spec 的两版口径）。
- 新的 capability driver 或能力种类。
- 前端以弹窗承担确认责任——确认只认服务端差集。

## 10. 风险

| 风险 | 处置 |
|---|---|
| 远程可达的 `install` 等效代码执行面 | 只接受本地路径；写命令 token；网络可达性随 #675 统一裁决，不单独放宽 |
| 差集比对被绕过（客户端直发 `enable` 不带清单） | 清单缺失即 `capability_confirmation_mismatch`；服务层是唯一入口，IPC/HTTP 均薄适配 |
| `purge` 不可逆 | `confirm_purge` + 回执列出删除范围；拒绝在删除前 |
| 并发 install / enable 竞态 | registry 写经既有 installer 串行；命令层不缓存 registry 读 |
| 管理面回执泄露 capability 细节 | 回执只含 id 与能力名，不含包内容、路径之外的宿主信息 |

## 11. 验收

- 九个命令各有形状断言；`plugins.list` 与 `PluginService#list` 字段一一对应，`get` 附每版本 manifest 摘要。
- `enable` 带错误清单 → `capability_confirmation_mismatch` 且**未发生任何授权写入**（registry 前后一致）。
- 首装 `enable` 在服务层比对通过后才登记全量 capability；不传清单 → 拒绝。
- `disable` 有引用时仍执行，回执带 `references[]`；`uninstall` 有引用时 `referenced` 且未删任何文件。
- `purge` 缺 `confirm_purge` → `purge_confirmation_required`，config 与 data 均存在。
- 写命令无 token 一律 401；`plugins.validate` 匿名 401，`list` / `get` 匿名 200。
- 幂等：重复 install 同摘要、重复 enable 同版本均返回成功且 registry 不变。

## 12. 排期

M9.7 五包 8.5–13 pd：WP1 只读面与形状 2–3｜WP2 `capability_diff` 与确认闸门 2.5–3.5｜
WP3 状态机写命令 2–3｜WP4 uninstall 引用与 purge 1.5–2｜WP5 §9.2 契约行与文档 0.5–1。
