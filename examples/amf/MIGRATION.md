# 从手写主配置迁移到 `agents.d/`

目标：把 `config.yaml` 的 `agents.<id>` 手写节点迁为 `agents.d/<id>.yml`（AMF v1），
让配置真相与人格真相分离：

- 配置真相：`<config.yaml 同目录>/agents.d/<id>.yml`；
- 人格真相：`agents_root/<id>/SOUL.md`（运行层只读这里，`persona` / `persona_file` 等创建输入不进配置）。

契约与装载规则见 [agent-manifest-format.md](../../docs/design/proposals/agent-manifest-format.md) §4.3，
热更新与删除语义见 [spec/11-hot-reload.md](../../docs/design/spec/11-hot-reload.md) §11.3。

## 迁移前检查

1. 备份 `config.yaml`、`agents.d/` 与 `agents_root/`。
2. 确认代理引用的 `providers.<name>` 已定义（凭据走 `providers` + vault）。
3. 确认旧 `agents_root/<id>/SOUL.md` 存在；迁移不改人格文件。
4. 记下引用该 Agent 的 `bindings[]`，迁移后仍按同一 id 路由。

## 路径一：手工迁移已有 Agent

1. 在 `agents.d/<id>.yml` 写 AMF：

   ```yaml
   amf: v1
   id: writer
   provider: deepseek
   model: deepseek-chat
   display_name: 写手
   category: writing
   tags: [draft, review]
   memory: { window: 50 }
   tools: { allow: ["*"] }
   ```

   - 只搬配置字段（闭集见 [README](README.md)）；`persona` / `persona_file` / `template` /
     `persona_patch` 不是配置字段，运行人格继续由 `agents_root/<id>/SOUL.md` 提供。
   - 旧 `api_key` 迁到 `providers.<name>.api_key` 并走 vault，配置里只留 `provider: <name>`；
     `provider_ref` 为遗留兼容字段，AMF 拒绝。
   - `model` 建议显式填写；省略时装载层回退 `main` 的模型（导入路径则按 `template` → `main` 解析并写回）。

2. 从 `config.yaml` 删除同名 `agents.<id>` 节点。

   主配置 `agents.<id>` 是**整节点覆盖** `agents.d` 同名条目（不做字段合并）并记 info 日志；
   不删主配置节点，`agents.d` 里的改动不会生效，且 `agents.list` 的 `origin` 仍为 `config`。

3. 触发热更新（`config.reload` 或等文件监听/轮询），确认装载成功。

4. 验证：`agents.list` 中该 id 的 `origin` 为 `agents.d`；人格、模型、工具与迁移前一致；
   `bindings` 路由到同名 id。

5. 回滚：恢复 `config.yaml` 原节点并删除 `agents.d/<id>.yml`，再重载；装载失败时旧配置保留，
   修正前不会半生效。

## 路径二：用 `sebas agents import` 导入新 Agent

适合从模板或外部团队拿到 AMF 资产时批量建档，工具同时写配置与人格：

```sh
# 形态 A：目录内一文件一份 AMF；形态 B：单 manifest（顶层 amf + agents 列表）
sebas agents import examples/amf/form-a --dry-run
sebas agents import examples/amf/form-b/manifest.yml --dry-run
```

通过后去掉 `--dry-run` 真正导入：写入 `agents.d/<id>.yml` 与 `agents_root/<id>/SOUL.md`，
记 `agent.imported` 账本并一次 reload；失败整批回滚。

注意：导入拒绝与主配置、`agents.d`、`agents_root`、模板库已有 id 撞名，因此**不能直接覆盖已有同 id 的 Agent**。
已有 Agent 走上面的手工迁移；确需用 import 重建时，先备份并移走旧 `agents_root/<id>/`、
删除主配置节点并确认重载后无冲突，再导入。

## 字段对照与拒绝项

| 手写主配置字段 | 迁入 `agents.d/<id>.yml` 的形态 |
|---|---|
| `model` / `provider` / `fallbacks` / `retry` | 同名配置字段（闭集内） |
| `display_name` / `avatar` / `category` / `tags` | 同名配置字段 |
| `memory` / `tools` / `skills` / `session` / `compaction` | 同名配置字段（嵌套未知键也拒绝） |
| `api_key` | 不允许；迁 `providers.<name>.api_key` + vault，配置只写 `provider` |
| `provider_ref` | 不允许；由 `provider` 取代 |
| `persona_file` | 不在配置真相中；人格文件保持 `agents_root/<id>/SOUL.md` |

AMF 导入路径另外要求：`amf: v1`、字段闭集、人格四选一互斥、`id` 词法与来源一致。

## 删改与热更新语义

- 改 `agents.d/<id>.yml` 或增删文件都触发先验后换；非法 AMF（未知键、缺 `amf`、`id` 与文件名不符等）
  被拒且旧配置继续生效。
- 删除 `agents.d/<id>.yml` 与从主配置删除 `agents.<id>` 同语义：重载成功后该 id 从配置与
  `agents.list` 消失。若仍有 `Binding` 指向它，`Loader.validate` 拒绝本次重载，须先删除/改绑 Binding；
  运行中的实例与归档会话不强制卸载。
- `agents.update` 修改 `agents.d` 条目时写回其真相文件（`.yml` 或 `.yaml`），不在主配置新增节点；
  手改主配置 `agents.<id>` 仍会整节点覆盖同名 `agents.d` 条目。
- 首版不支持丢文件自动建档（`agents.d/` 的 watch 只承担热更新）、AMF 继承与 `agents.delete`。
