# M9.7 WBS：插件管理面（随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[plugins-admin.md](../../proposals/plugins-admin.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：[#694](https://github.com/ShiningRay/sebas/issues/694)｜ 期子卡：[#742](https://github.com/ShiningRay/sebas/issues/742)

## 期目标与口径

- **目标**：九个 `plugins.*` 命令接进管理面，全部薄封装既有 `PluginService`；新增 capability 由服务端
  差集比对确认（`PluginService#capability_diff`），首装 `enable` 不再无条件登记全量授权。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0。
- **周期**：5 个实现包合计 8.5–13 pd；与 M9.1–M9.6 共用 M9 周块，按单人容量在 B.2 重排。
- **设计前置**：契约已于 2026-12-11 定稿（[#694 裁决](https://github.com/ShiningRay/sebas/issues/694#issuecomment-7611661947)）。
- **管理面前置**：全部以 [M9.1-WP1 #677](https://github.com/ShiningRay/sebas/issues/677)（共享命令服务与 HTTP 接线）
  为前置；#677 未落地前本批不开工。

## 包总览

| 包 | 主题 | 估时 | 前置 | issue |
|---|---|---|---|---|
| M9.7-WP1 | `plugins.list / get / validate` 只读面与形状 | 2–3 pd | #677 | [#743](https://github.com/ShiningRay/sebas/issues/743) |
| M9.7-WP2 | `capability_diff` 与服务端确认闸门 | 2.5–3.5 pd | WP1 | [#744](https://github.com/ShiningRay/sebas/issues/744) |
| M9.7-WP3 | 状态机写命令 `install / enable / disable / activate / rollback` | 2–3 pd | WP2 | [#745](https://github.com/ShiningRay/sebas/issues/745) |
| M9.7-WP4 | `uninstall` 引用检查透传与 `purge` 确认 | 1.5–2 pd | WP1 | [#746](https://github.com/ShiningRay/sebas/issues/746) |
| M9.7-WP5 | spec §9.2 契约行与文档回写 | 0.5–1 pd | WP3、WP4 | [#747](https://github.com/ShiningRay/sebas/issues/747) |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
#677 ─> WP1 ─> WP2 ─> WP3 ─> WP5
          └────> WP4 ────────┘
```

## M9.7-WP1 只读面与形状

- **目标**：`plugins.list` / `plugins.get` / `plugins.validate` 三命令，字段与 `PluginService#list` 一一对应；
  `get` 附每版本 manifest 摘要；`validate` 复用 `Package.read_manifest` + 白名单扫描，不写盘。
- **范围**：`src/admin/service/plugins.cr`、`spec/admin/plugins*`、`src/admin/ipc/`、`src/admin/http/`。
- **交付物**：三命令方法、两种传输的同形状断言、`validate` 的 token 认证。
- **非目标**：任何写命令（WP2–WP4）；前端页面。
- **验收**：`list` 与 `PluginService#list` 同序同字段；`get` 未安装 id → `not_found`；`validate` 合法/非法包
  各一条；匿名调 `validate` → 401，匿名调 `list` / `get` → 200；`crystal spec` 全绿。
- **估时**：2–3 pd。

## M9.7-WP2 capability 差集与确认闸门

- **目标**：`PluginService#capability_diff(id, version)` 返回 `new` / `already`；管理面 `install` / `enable`
  要求 `confirm_new_capabilities`，排序后逐项比对，不等即 `capability_confirmation_mismatch`（附
  `missing` / `unexpected`）且不写 registry；CLI 拒绝消息改用同一 diff 逐项列出。
- **范围**：`src/plugins/service.cr`、`src/platform/cli/plugin.cr`、`src/admin/service/plugins.cr`、spec。
- **交付物**：diff 方法、比对闸门、CLI 消息改造；`approve_new_capabilities` 布尔语义保留给本地 CLI。
- **非目标**：改 `Installer#enable` 的登记语义（闸门前移到服务层）；driver 注册（既有）。
- **验收**：差集为空与不为空两态；清单缺项、多项、乱序三态；拒绝路径下 registry 前后完全一致
  （`approved_capabilities` 未变、版本目录未落）；CLI 错误消息含逐项能力名。
- **估时**：2.5–3.5 pd。

## M9.7-WP3 状态机写命令

- **目标**：`install` / `enable` / `disable` / `activate` / `rollback` 五命令接进管理面，幂等与错误码按契约 §6/§7；
  `disable` 回执带 `references[]` 但**不阻断**。
- **范围**：`src/admin/service/plugins.cr`、`spec/admin/plugins*`、`spec/plugins/service*` 补用例。
- **交付物**：五命令、错误映射表、幂等断言。
- **非目标**：`uninstall` / `purge`（WP4）；新增状态机状态。
- **验收**：同摘要重复 install 幂等；重复 enable 同版本短路；`activate` 迁移失败 → `lifecycle_failed`；
  `rollback` 到低 schema → `not_compatible`；`disable` 有引用仍执行且回执列引用；写命令无 token → 401。
- **估时**：2–3 pd。

## M9.7-WP4 uninstall 引用与 purge

- **目标**：`plugins.uninstall {id, purge?, confirm_purge?}` 透传既有 fail-closed 引用检查；
  `purge` 必须 `confirm_purge:true`，拒绝发生在删除前（fail-before-mutate）。
- **范围**：`src/admin/service/plugins.cr`、`spec/admin/plugins*`。
- **交付物**：命令、错误码 `referenced` / `enabled` / `purge_confirmation_required`、回执 `references[]`。
- **非目标**：改 `find_references` 扫描面；审批链接线（随 §10 审批面单列）。
- **验收**：被 agent / workflow 引用 → `referenced` 且文件与 registry 均未动；仍 enabled → `enabled`；
  `purge` 缺确认 → `purge_confirmation_required` 且 config / data 目录仍在；正常卸载保留 config / data。
- **估时**：1.5–2 pd。

## M9.7-WP5 spec §9.2 契约行与文档回写

- **目标**：`docs/design/spec/09-admin-protocol.md` 插件行按契约 §8 更新；契约与 WBS 交叉引用对齐。
- **范围**：`docs/design/spec/09-admin-protocol.md`、`docs/design/proposals/plugins-admin.md`。
- **交付物**：契约行、认证与错误码摘要、与 #675 的口径衔接说明。
- **非目标**：其他章节；行号锚（docs 门禁拦截）。
- **验收**：`check_docs` FAIL=0；`verify docs` 改动文件 0 blocker；契约行与实现一致。
- **估时**：0.5–1 pd。

## 交付记录

### M9.7-WP1 只读面与形状（#743，2026-12-13）

- `src/admin/service/plugins_view.cr`：`PluginsView` 薄封装 `PluginService`。
  `list` 按 id 升序回 `{plugins:[{id, versions[], active, enabled, approved_capabilities[]}]}`；
  `get {id}` 附 `version_details[{version, api_version, capabilities[], hooks[], entry, sha256}]`
  （manifest 来自 `Installer#version_manifest`，摘要取 registry 的 `versions[version].sha256`），
  未安装 `404 not_found`，registry 损坏/未知 schema → `500 registry unavailable`（不静默空态）。
- `validate {path}`：token 命令；`Manifest.parse` 语义校验 + 包根白名单（`Package::WHITELIST`，
  manifest 声明 `multi-file-v1` 才放行 `lib`；`spec`/`examples` 与 CLI 同口径容忍），不写盘；
  缺 path → 400；缺 manifest / 非法 manifest / 非白名单条目均回 200 + `valid:false` + `errors[]`。
- 接线：`Commands` 增 `plugins.list`/`plugins.get`/`plugins.validate`（`plugins.validate` 进
  `AUTH_REQUIRED`）、`plugins_view` setter 与三分支；HTTP `GET /api/v1/plugins.list`、
  `GET /api/v1/plugins.get`、`POST /api/v1/plugins.validate`；`GatewayHooks#wire_plugins_view`
  按 gateway `data_dir` 装配 `PluginService`。
- 证据：`spec/admin/plugins_view_spec.cr` 7 例全绿；全仓 `crystal spec` 2119 examples 0 failures；
  `crystal tool format --check` 通过；`./bin/ameba` 666 files 0 issues。

### M9.7-WP2 capability 差集与确认闸门（#744，2026-12-13）

- `PluginService#capability_diff(id, version?)`：目标集取目标版本 manifest 的
  `capabilities_list`（`Installer#version_manifest`），已授权集取 registry 的
  `approved_capabilities`；回 `{new: Array(String), already: Array(String)}`（均排序）。
- `PluginService#install_with_confirmation(path, confirm_new_capabilities)`：先用
  `Package.read_manifest` 取包内目标集比对确认清单，通过才调 `install`；拒绝路径
  registry 与版本目录均不变（闸门在落盘之前）。
- `PluginService#enable_with_confirmation(id, confirm_new_capabilities)`：清单与
  `capability_diff` 的 `new` 排序后逐项比对，不等抛 `CapabilityConfirmationMismatch`
  （`missing[]` 漏报 / `unexpected[]` 盲发，含空差集传非空清单），不调用 `installer.enable`、
  不写 registry；通过后调 `enable(id, approve_new_capabilities: true)`。
- `enable` 的 CLI 布尔语义保留，拒绝消息改为逐项列出新增能力名（`  - <capability>`）；
  `capability_driver_missing` 与 `Installer#enable` 登记逻辑不变（闸门前移服务层）。
- 证据：`spec/plugins/capability_confirmation_spec.cr` 8 例全绿（差集空/非空、清单缺项/多项/
  乱序、差集空传清单、拒绝路径 registry 不变）；全仓 `crystal spec` 2127 examples 0 failures；
  `crystal tool format --check` 通过；`./bin/ameba` 666 files 0 issues。

### M9.7-WP3 状态机写命令（#745，2026-12-13）

- `src/admin/service/plugins_writer.cr`：`PluginsWriter` 薄封装 `PluginService`，五命令
  `install / enable / disable / activate / rollback` 共用同一份状态机实现；入参校验、
  回执整形、确认清单比对与 §7 错误码映射收敛在这里，传输层不各自翻译。
- 回执：`install` 回 `{id, version, enabled:false, new_capabilities[], already_approved[],
  installed:true}`（差集由 `PluginService#package_capability_diff` 按包内 manifest 与
  registry 计算）；`enable` 回 `{id, enabled:true, active_version, approved_capabilities[]}`；
  `disable` 回 `{id, enabled:false, references[]}`（引用只提示不阻断）；
  `activate` / `rollback` 回 `{id, active_version, migrated, restored}`。
- 错误映射（§7）：未安装 `not_found` 404；确认清单缺项/多项 `capability_confirmation_mismatch`
  409（附 `missing[]` / `unexpected[]`）；包校验失败 `invalid_package` 422（附 `errors[]`）；
  `data schema` 回退 `not_compatible` 409；启用中卸载 `enabled` 409；引用未迁走
  `referenced` 409；其余生命周期失败 `lifecycle_failed` 500（附 `error_code` / `error_message`）。
- `PluginService` 增两个公开入口：`package_capability_diff(path)`（install 回执与确认闸门
  共用同一份减法）与 `references(id, config_root)`（disable 回执与 uninstall 引用裁决同源）。
- 接线：`Commands` 增五条命令（全部进 `AUTH_REQUIRED` 与 `COMMANDS`）、`plugins_writer`
  setter 与 `plugins_write` 分支；HTTP `POST /api/v1/plugins.{install,enable,disable,activate,
  rollback}`；`GatewayHooks#wire_plugins_writer` 按 gateway `data_dir` 装配服务，config 根取
  配置文件所在目录（引用扫描口径与 uninstall 一致），未注入时 501。
- 证据：`spec/admin/plugins_writer_spec.cr` 7 例全绿（install 回执/幂等、确认不匹配 409 且
  registry 不变、enable 缺确认 409、disable 引用提示、activate 迁移 migrated、rollback 低
  schema `not_compatible`、未安装 404、认证口径与 501）；全仓 `crystal spec` 0 failures；
  `crystal tool format --check` 通过；`./bin/ameba` 0 issues。

### M9.7-WP4 uninstall 引用与 purge（#746，2026-12-14）

- `src/admin/service/plugins_writer.cr` 增 `uninstall {id, purge?, confirm_purge?}`：先
  `PluginService#references(id, config_root)` 取引用，再 `uninstall(...)` 透传；回执
  `{id, removed_code, purged, references[]}`。`referenced` 409 回 `references[]`；
  `enabled` 409 提示先 disable；`purge` 缺 `confirm_purge` → `purge_confirmation_required` 409，
  回执 `scope[]` 列出将被删除的 config / data 目录（消息 `scope: A + B` 解析）。新增 `boolean`
  参数 helper：缺省 false、类型错 400。
- 拒绝路径 fail-before-mutate：registry 记录、版本目录、`plugin-config/`、`plugin-data/` 均未变；
  正常卸载只移除代码与注册项，保留 config / data。接线：`Commands` 加 `plugins.uninstall`
  （token 命令）、`POST /api/v1/plugins.uninstall`。
- 测试：`spec/admin/plugins_writer_spec.cr` 4 例（referenced 409 全未动、enabled 409、
  purge 缺确认 409 目录仍在、正常卸载保留 config/data）。

### M9.7-WP5 §9.2 契约行与文档回写（#747，2026-12-14）

- `docs/design/spec/09-admin-protocol.md` §9.2 插件行替换为契约 §8 完整行：九命令、写命令 token
  认证（口径随 §9.1 与 #675）、本地路径、`capability_confirmation_mismatch`、卸载引用检查
  fail-closed（§12.7~§12.10）。
- `docs/design/proposals/plugins-admin.md` 状态行补实现进度（WP1 #743 / WP2 #744 / WP3 #745 /
  WP4 #746 已合并，WP5 #747 回写），§8 行与 spec 逐字一致，并注明写命令鉴权随 #675 统一裁决、
  IPC 与 HTTP 共用 `Commands` 单点，不预先决定网络可达性。
