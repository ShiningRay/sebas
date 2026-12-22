# 示例模板（M10.5-WP4 #919）

两则可直接克隆的示例：`code-reviewer`（代码审查员）与 `release-engineer`（发布工程师）。
目录结构 = `SOUL.md`（人格起步）+ `template.yml`（治理字段：template_version / description / deprecated）。

## 使用

- 把整个 `templates/` 目录拷到 `<data_dir>/templates/`（或单个模板子目录拷入），`templates.list` 即列出；
- `agents.create(template: "code-reviewer", agent_id: "reviewer-1")` 直接克隆。

## 存量迁移指引（agents_root 当模板用的目录）

agents_root 内当模板用的目录可原地保留（克隆双源回退兼容，`agents.create` 先查模板库再回退 agents_root）；
迁入模板库的步骤：把该目录整体拷到 `<data_dir>/templates/<id>/`，可选补 `template.yml` 治理字段，
然后照常使用——原 agents_root 目录可留作「以现有 agent 为原型」的回退源，不做自动迁移。
