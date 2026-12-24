# AMF（Agent Manifest Format）示例与迁移指引

本目录给出 AMF v1 的两则可导入示例与从手写主配置迁到 `agents.d/` 的指引。
契约见 [agent-manifest-format.md](../../docs/design/proposals/agent-manifest-format.md)。

## 目录

```text
examples/amf/
  README.md
  MIGRATION.md              # 从手写主配置迁到 agents.d/
  form-a/                   # 形态 A：目录内一文件一份 AMF
    writer.yml
    reviewer.yaml
    reviewer.md             # reviewer 的 persona_file
  form-b/                   # 形态 B：单 manifest（顶层 amf + agents 列表）
    manifest.yml
    personas/ops.md         # ops 的 persona_file
```

## 使用

前置：gateway 正在运行（CLI 经 IPC 由 gateway 本机读取 `path`），且 `config.yaml` 的
`providers` 中有示例引用的 `deepseek`；换厂商时同步改 `provider` / `model`。

```sh
# 先 dry-run：走完解析与校验并返回回执，不落盘、不写账本
sebas agents import examples/amf/form-a --dry-run
sebas agents import examples/amf/form-b/manifest.yml --dry-run

# 确认无误后去掉 --dry-run 导入
sebas agents import examples/amf/form-a
sebas agents import examples/amf/form-b/manifest.yml
```

- 形态 A：`path` 指向目录，直接子文件 `*.yml` / `*.yaml` 各一份 AMF，按文件名排序；
  文件名（去扩展名）即 Agent id（`id` 可省，出现须等于文件名）；子目录与非 YAML 文件忽略。
  `writer.yml` 显式写 `id`，`reviewer.yaml` 省略 `id` 以演示文件名派生。
- 形态 B：`path` 指向单个 manifest 文件，顶层 `amf: v1` + `agents:` 列表，每项必须带 `id`；
  条目可继承顶层版本（也可各自再写 `amf: v1`）。
- 成功回执为 JSON：`{batch_id, dry_run, imported, agents, count, notice}`；`imported` 与 `agents`
  同内容，每项含 `agent_id` / `id` / `origin` / `config_path` / `source` / `amf` / `sha256` / `model`。
- 失败时 CLI 在 stderr 打印 `error: ...` 并退出 1；整批回滚，错误逐条定位到来源 + id + 字段。

## AMF v1 字段速查

- 版本键：`amf: v1` 必填；缺失或非 `v1` 拒绝整批。
- 元字段：`id`（形态 A 可省；形态 B 必填；`[a-z0-9][a-z0-9_-]*`，≤64 字符）、
  `source`（可选分发来源标识，只进回执/账本，无运行行为）。
- 配置字段闭集（与 `AgentConfig` 非遗留字段一一对应）：
  `model` / `provider` / `fallbacks` / `retry` / `display_name` / `avatar` / `memory` /
  `tools` / `skills` / `session` / `category` / `tags` / `compaction`。
  未知键（含嵌套映射里的未知键）一律拒绝。
- 人格四选一：`template`（可加 `persona_patch`，`persona_patch` 单独出现拒绝）、
  `persona`（内联正文）、`persona_file`（外置文件）、全缺（默认 `SOUL.md`）。
  导入时人格落到 `agents_root/<id>/SOUL.md`；写回 `agents.d/<id>.yml` 的规范化 AMF
  不含这四个人格输入字段。`persona_file` 相对路径基准：形态 A 为输入目录，形态 B 为
  manifest 所在目录，内联 `manifest` 为 `config.yaml` 所在目录。
- 凭据：`api_key` 与遗留 `provider_ref` 出现即拒绝整批；凭据只走 `providers.<name>` + vault。
- 模板治理字段：`template_version` / `description` / `deprecated` 只允许出现在
  `<data_dir>/templates/<id>/template.yml`（模板容错档），导入路径视为未知键。
- `model` 可在 AMF 中省略，导入按 `template` → `main` 解析并写回落盘文件；示例为独立性显式给出。

## 未实测与边界

- 本目录示例的 `--dry-run` 实测记录见 PR 描述；未在真实 provider 上发起模型调用。
- `--dry-run` 只做解析、映射、撞名、template 与 model 继承、`persona_file` 可读性校验，
  不执行 reload；`provider` 引用存在性等装载级校验在真实导入的 reload 阶段执行并触发整批回滚。
- 自动导入（丢文件即建档）、目录包与 front-matter 形态、AMF 继承、`agents.delete`
  均不在首版范围。
