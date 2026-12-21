# M9.5 WBS：Models 管理面（随 v0.6.0 交付）

> 导航：[计划索引](../README.md) ｜ [WBS 总览](README.md) ｜ 契约：[models-admin.md](../../proposals/models-admin.md)
> 里程碑：M9 · 随 v0.6.0 交付（order 9，track main）｜ 提案 issue：[#696](https://github.com/ShiningRay/sebas/issues/696)

## 期目标与口径

- **目标**：补 `models.list` / `models.refresh`——按 provider 拉取远端模型清单，带来源、时间与缓存标记；
  失败显式返回 `unsupported` / `unauthorized` / `unreachable`，不返回空数组冒充；`agents.create/update`
  在缓存命中时做软警告。
- **门禁**：标准四条（`make format-check` + `crystal spec` + `make lint` + `make release`）+
  `ruby tools/check_docs.rb` FAIL=0。
- **周期**：4 个实现包合计 6.5–9.5 pd；与 M9.1–M9.4 共用 M9 周块，按单人容量在 B.2 重排。
- **设计前置**：契约已于 2026-12-11 定稿（[#696 裁决](https://github.com/ShiningRay/sebas/issues/696)）。
- **共享前置**：四包都以 M9.1-WP1（共享命令服务，[#677](https://github.com/ShiningRay/sebas/issues/677)）
  为前置；与 #695 协同（复用 provider 解析视图），非硬依赖。

## 包总览

| 包 | 主题 | 估时 | 前置 |
|---|---|---|---|
| M9.5-WP1 | 拉取与解析（协议分派、传输守卫抽取、显式错误码） | 3–4 pd | #677 |
| M9.5-WP2 | 缓存与 models.list / models.refresh 接线 | 2–3 pd | #677、WP1 |
| M9.5-WP3 | agents.create / update 软校验 warning | 1–1.5 pd | #677、WP2 |
| M9.5-WP4 | spec §9.2 契约行与文档回写 | 0.5–1 pd | WP2、WP3 |

依赖 DAG（与原生 `blocked_by` 一致，无环）：

```
#677 ─┬─> WP1 ─> WP2 ─┬─> WP3 ─┐
      │               └────────┴─> WP4
```

## M9.5-WP1 拉取与解析

- **目标**：`GET <base_url>/models` 两种 wire 的分派与解析；`Providers::Transport.guard` 从
  `HttpProvider#transport_guard` 抽出共用；四类显式错误码。
- **范围**：`src/providers/`（新增 models 拉取模块 + 守卫抽取）、`spec/providers/`。
- **交付物**：openai/anthropic 解析器、认证头、10s 超时、`data[].id` 解析、错误码映射、守卫单点。
- **非目标**：缓存；命令接线；模型元数据承诺。
- **验收**：两种 wire 的 stub 响应解析正确；401/404/非 JSON/明文 http 四类错误码；环回放行；
  不跟随重定向；`crystal spec`、`make lint`、`make release` 全绿。
- **估时**：3–4 pd。

**交付记录（2026-12-14，#726）**：

- `src/providers/transport.cr`：`Providers::Transport.guard(uri, allow_insecure)` 守卫单点，
  由 `HttpProvider#transport_guard` 与模型拉取共用；https 放行、环回（`localhost`/`127.0.0.1`/`::1`，
  IPv6 方括号先剥离）放行、远程明文 http 默认拒绝、`allow_insecure_http: true` 显式放行；
  host 为空/缺省 fail-closed。
- `src/providers/models.cr`：`Models.fetch?(base_url, format, api_key, allow_insecure_http, timeout)`，
  返回 `Ok{models:[{id, owned_by?}], fetched_at}` 或 `Failure{code, message}`；openai 用
  `Authorization: Bearer`、anthropic 用 `x-api-key` + `anthropic-version: 2023-06-01`；路径
  `<base_url path>/models`；超时 10s、不重试、不跟随重定向；401/403→`unauthorized`、404→`unsupported`、
  非 JSON/缺 data 数组/网络与超时→`unreachable`、非白名单协议→`unsupported`，绝不以空清单冒充成功。
- `src/providers/providers.cr`：`transport_guard` 改为委托 `Transport.guard`（删 7 行重复判定）。
- `spec/providers/models_spec.cr`：12 例——两种 wire 的 stub 解析与认证头、401/404/非 JSON/缺 data、
  未知协议、远程明文拒绝、守卫单点四类（https/环回/allow_insecure/缺 host）。
- 验证：`crystal spec spec/providers/models_spec.cr` 12 例绿；`crystal spec spec/providers/` 66 例绿；
  `crystal tool format --check` 通过；全仓 `crystal spec` 除既有 `spec/tools/command_runner_spec.cr:68`
  （Windows 环境既有失败，`main` 同样复现，与本改动无关）外 0 failures；ameba 0 issues；`--release` 构建通过。

## M9.5-WP2 缓存与命令接线

- **目标**：进程内缓存（键含 base_url，TTL 600s）与 `models.list` / `models.refresh` 两命令。
- **范围**：`src/admin/service/`、`src/admin/ipc/`、`src/admin/http/` 接线、缓存模块。
- **交付物**：两命令（token 认证）、`cached`/`fetched_at` 字段、refresh 绕过、端点变更失效。
- **非目标**：缓存持久化；TTL 配置键；跨进程共享。
- **验收**：命中 `cached:true`；refresh 后 `cached:false` 且 `fetched_at` 前进；换 base_url 后旧缓存不命中；
  无 token 401；IPC/HTTP 形状一致。
- **估时**：2–3 pd。

**交付记录（2026-12-14，#727）**：

- `src/providers/models.cr` 增 `Models::Cache`：进程内每 provider 一条 `{models, fetched_at, base_url}`，
  TTL 固定 600s；命中要求 provider + base_url 一致且未过期（换端点即失效）；`reset` 供测试清空。
- `src/admin/service/models_view.cr`：`models.list` / `models.refresh`。
  - `list` 命中缓存回 `cached:true`；未命中拉取并写缓存（`cached:false`）。
  - `refresh` 恒拉取，成功才覆盖；失败保留旧缓存。
  - 载荷 `{provider, base_url, fetched_at, cached, models:[{id, owned_by?}]}`；provider 不存在 →
    `not_found` 404 且不出站；401/403 → `unauthorized` 401；其余上游失败 → `unreachable` 502。
- 接线：`Commands` 两命令（token 认证，AUTH_REQUIRED）+ `models_view` setter；HTTP
  `POST /api/v1/models.list|models.refresh`；`GatewayHooks#wire_models_view` 按 `Config::CURRENT`
  配置快照 + 同一 vault 装配，缓存实例随网关进程存活。
- `spec/admin/models_view_spec.cr`：10 例——未命中拉取后命中不重复请求、refresh 覆盖、端点变更失效、
  not_found/unauthorized/unreachable、空 provider 400、未注入 501、缓存 TTL 与 reset。
- 验证：该 spec 10 例绿；`spec/providers/models_spec.cr` 12 例绿；全仓 `crystal spec` 除既有
  `spec/tools/command_runner_spec.cr:68`（Windows 环境既有失败，`main` 复现）外 0 failures；
  ameba 674 files 0 issues；`crystal tool format --check` 通过；`--release` 构建通过。

## M9.5-WP3 agents.create / update 软校验

- **目标**：写成功后只读缓存检查 model 是否在清单；缺失加 `warnings`，不拒绝；未命中不拉取。
- **范围**：`src/admin/`（agents 写路径）、`spec/admin/`。
- **交付物**：warning 字段与检查路径；不改变 `model` 自由字符串语义。
- **非目标**：硬校验；写路径触发网络请求。
- **验收**：缓存命中且模型不存在 → warning 且配置写入；缓存未命中 → 无 warning 无请求；
  `crystal spec`、`make lint`、`make release` 全绿。
- **估时**：1–1.5 pd。

**交付记录（2026-12-14，#728）**：

- `ModelsView#cached_model_ids(provider)`：缓存命中且端点可解析时回模型 id 列表，
  未命中/不可解析回 `nil`——只读缓存，不触发拉取（契约 §6「不拉取、不阻断」）。
- `Commands` 增 `model_catalog : (String -> Array(String)?)?` setter 与
  `with_model_warnings(receipt)`：`agents.create` / `agents.update` 写成功后读
  `Config::CURRENT` 的 provider/model，缓存命中且 model 不在清单 →
  回执加 `warnings: ["model '<x>' not found in <provider> model list"]`；未命中、
  未注入、provider 不可解析均不加警告。provider 取值顺序
  `provider` → `provider_ref` → `model` 前缀（`provider/model` 旧写法）。
- `GatewayHooks#wire_models_view` 装配同一缓存实例为 `model_catalog`（与
  `models.list` 共用，无额外拉取）。
- `spec/admin/agents_model_warning_spec.cr`：5 例——create 命中且缺模型带 warning
  且配置写入、命中且存在无 warning、未命中不警告且回调仅调一次、未注入无
  warnings 字段、update 改清单外 model 带 warning 且配置写入。
- 验证：该 spec 5 例绿；`spec/admin/models_view_spec.cr` 10 例绿；
  `spec/agents/agent_admin_spec.cr` 15 例绿；ameba 675 files 0 issues；
  format 通过；全仓 spec 与 `--release` 见门禁日志（除既有
  `spec/tools/command_runner_spec.cr:68` Windows 失败外 0 failures）。

## M9.5-WP4 spec §9.2 契约行与文档回写

- **目标**：§9.2 增「模型」行，契约正文与实现载荷对齐。
- **范围**：`docs/design/spec/09-admin-protocol.md`、`docs/design/proposals/models-admin.md`、
  `docs/design/plan/wbs/m9-models.md` 交叉引用。
- **交付物**：契约行、分组更新、文档一致性自检。
- **非目标**：其他管理面命令的契约行；行号锚（docs 门禁拦截）。
- **验收**：`check_docs` FAIL=0；`verify docs` 改动文件 0 blocker；spec 字段与实现载荷一一对应。
- **估时**：0.5–1 pd。

**交付记录（2026-12-14，#729）**：

- `docs/design/spec/09-admin-protocol.md` §9.2 增「模型」行（紧邻厂商域，token 认证、600s 进程内缓存、
  显式错误码、agents 软校验 warning），字段与契约 §3 载荷一一对应。
- `docs/design/proposals/models-admin.md` §11 补四包落地记录与 PR/commit 指针。
- 本 WBS 与提案交叉引用无死链；`check_docs.rb` FAIL 0、`verify docs` 0 blocker。
