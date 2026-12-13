## 变更内容

实现 M9.4-WP2（#721）的 provider 写管线，按 `provider-admin.md` §3–§6：

- 新增 `src/admin/service/providers_writer.cr`（`ProvidersWriter`）：create / update / delete
  三步提交——校验入参 → 原子写回 YAML → 经配置管理器重载；重载被拒时旧注册保留并回滚
  文件，重载失败返回 500。
- create：名称格式与重复、`protocol` 枚举、provider 不在 `SPEC_TABLE` 时必须给
  `base_url`、远程明文 http 必须同时给 `allow_insecure_http`、可带 `api_key`；
- update：只允许 `base_url` / `allow_insecure_http`；改 `protocol` 返回 400 并说明；
  改 `base_url` 不做引用阻断；未知 provider 404；
- delete：拒绝删除仍被 agent（`provider` / `provider_ref` / `fallbacks`）引用的 provider，
  返回 `referenced_by`（`{agent, field}`）；删除后同步清理 vault 中的 `api_key`。
- 写 `base_url` 后立即调用 `Providers.resolve` 预检，远程明文 http 未声明 allow 时 400。
- `api_key` 只写入密钥库，成功响应不回显；vault 不可用只进 `warnings`（不落日志、
  不做回显）。
- 接线：`Commands`（`providers.create/update/delete`，token 保护）、HTTP 三条 POST 路由、
  `GatewayHooks#wire_providers_writer` 注入 reload + vault。
- 文档：`docs/design/plan/wbs/m9-provider-admin.md` 追加 M9.4-WP2 交付记录；CHANGELOG
  Unreleased/Added 增一条。

## 测试与门禁

- `crystal spec spec/admin/providers_writer_spec.cr`：10 例全绿；`spec/admin` 343 例全绿。
- `crystal spec`：2108 examples, 0 failures, 0 errors, 10 pending（Windows 首跑收尾
  异常崩溃一次，重跑绿）。
- `crystal tool format --check`：0 失败。
- `./bin/ameba`：665 files, 0 issues。
- `ruby tools/check_docs.rb`：FAIL 0，WARN 58（既有存档）。
- `ruby tools/sebas-process verify docs docs/design/plan/wbs/m9-provider-admin.md`：ok。
- 已知既有状态：`CHANGELOG.md` 600 行，超过 400 行上限（`verify docs` 会报 must_fix，
  改前即如此），本 PR 仅追加 4 行。

## 关联

Fixes #721
