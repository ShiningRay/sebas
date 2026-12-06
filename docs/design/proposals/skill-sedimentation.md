# Skill 沉淀闭环：从 SKILL.md 加载器到可治理的程序性记忆

> 状态：**accepted**（2026-12-02 定稿）；实现排期 M7.4，工作包由 Scribe 按 Maintainer 指令拆解。
> 关联：Proposal [#441](https://github.com/ShiningRay/sebas/issues/441)；裁决评论 [#441#issuecomment-7344594222](https://github.com/ShiningRay/sebas/issues/441#issuecomment-7344594222)。
> 本文职责：定义 Sebas 技能库、技能工具面、后台 review、渐进式披露与治理契约。实现计划由 M7.4 工作包承载，不写进本文。

## 1. 背景与问题

Sebas 已把 `SKILL.md` 定位为主要知识扩展通道，但当前只有静态加载器，没有形成「从任务中沉淀、跨会话复用、持续治理」的闭环。

2026-12-02 核实 `feat/334@59b29a8`：

- `src/agents/skills/skills.cr` 能发现目录、解析 `SKILL.md` frontmatter（`name` / `description` / `role`）并渲染文本。
- `AgentConfig.skills` 字段已存在，但当前生产代码没有消费者。
- `Gateway#agent_turn` 只注入工具协议，没有注入 skills；`handle_fork_command` 仍给 executor 传空 `skills_text`。
- 原始提交 `bfe20f3` 曾在 `feat/54` 给 fork role 加过生产注入，但 squash 合入主线的 `612eb5f`（#181）遗漏 `gateway_dispatch` 的调用。
- 没有 `skill_manage` / `skills_list` / `skill_view` 工具面，没有后台 skill review，没有 usage、stale/archive、pin/lock 或审计回滚。

结果是：Sebas 能读取人工写好的技能，但不能从执行过程中自动提炼技能，也不能保证技能库随使用演化。当前 `render` 还是全量注入，技能增多后会直接放大每个 turn 的 system prompt。

Hermes v0.23.4 已形成可参照的闭环：`SKILL.md` 持久化 + `skill_manage` 写入 + 后台 review 复盘 + progressive disclosure 按需加载 + curator 治理。Sebas 不照搬其全部形态，只补齐关键环节。

## 2. 目标与非目标

### 2.1 目标

1. 已有 `SKILL.md` 能可靠接入 Agent 与 fork 的生产执行链。
2. Agent 能在任务中发现可复用流程、用户纠正和排障经验，并通过受限工具创建或更新技能。
3. 技能采用渐进式披露：system prompt 只放紧凑索引，正文与参考资料按需加载。
4. 技能具备 usage、审计、审批、归档与恢复能力，避免越写越乱。
5. 自动沉淀默认受控，不把一次性叙事、瞬时环境故障或未验证尝试固化成「最佳实践」。

### 2.2 非目标

- 不做技能市场、Hub、远端自动下载或自动安装。
- 首版不执行 `scripts/` 中任意代码；`references/` 仅作为按需知识，代码能力仍走插件/工具层。
- 不做项目级技能覆盖或技能命名空间层级；首版只支持全局库 + Agent allowlist。
- 不做 LLM 自动合并/去重；首版只做确定性 usage、stale/archive 与人工恢复。
- 不重做 #162 / #54 的 Agent Template 与角色卡语义；两者通过 `role` 字段协作。
- 不把技能当作权限提升通道；技能不能声明或绕过 `tools.allow`、审批或 sandbox 边界。

## 3. 已定决策

Maintainer 2026-12-02 勾选并批准：

| 问题 | 选定方案 |
|---|---|
| Q1 技能库作用域 | 全局 `<SEBAS_HOME>/skills/` + `AgentConfig.skills` allowlist |
| Q2 后台 review 自动写入 | 默认审批；用户明确要求「保存为技能」的前台写可直接执行 |
| Q3 usage 与审计存储 | 技能目录 sidecar 文件，不引入核心 SQLite schema 迁移 |
| Q4 可执行脚本 | 首版不允许；`references/` 仅作知识，代码能力走插件/工具层 |

## 4. 技能库模型

### 4.1 目录与命名

- 技能库根目录：`<SEBAS_HOME>/skills/`。
- 每个技能一个目录：`skills/<name>/SKILL.md`。
- 首版保持扁平目录，不递归发现分类层级；分类信息放 frontmatter 或后续再评估。
- `name` 使用小写字母、数字、连字符、点或下划线，必须以字母或数字开头，最长 64 字符。
- 同名技能拒绝覆盖；创建已存在的名称必须显式报错。

### 4.2 SKILL.md 契约

```markdown
---
name: example-skill
description: Use when a recurring task needs a verified procedure.
role: researcher
---

# Example Skill

## When to Use

触发条件与适用范围。

## Procedure

按执行顺序写的步骤、工具调用与决策点。

## Pitfalls

可复用规则 + 一句机制原因；不写事故叙事。

## Verification

怎样确认结果有效。
```

- `name` 必填，`description` 必填，`role` 可选。
- 正文必须非空；坏 frontmatter、超长名称或超限文件转为可读错误，不崩溃进程。
- `references/` 可放按需读取的知识文件；首版不执行 `scripts/`。

### 4.3 Agent 与 fork 的作用域

- `AgentConfig.skills` 是 Agent 级 allowlist：`nil` 表示通用技能全集，非空表示只注入指定名称。
- `role` 继续作为 fork 角色卡挂点：通用技能与匹配角色的技能可注入分身。
- `Gateway#agent_turn` 与 `handle_fork_command` 必须真实消费技能库；只测 loader 不算完成。
- fork 快照只携带当前角色需要的技能索引或已加载正文，避免无关技能污染分身上下文。

## 5. 技能工具面

工具命名与现有工具风格一致：

| 工具 | 契约 |
|---|---|
| `skills.list` | 只返回名称、描述、角色、路径等紧凑索引，不返回正文 |
| `skills.view` | 按名称读取完整 `SKILL.md`，或读取 `references/` 下的指定文件 |
| `skills.manage` | 支持 `create` / `patch` / `write_file` / `remove_file` / `archive`，批量操作原子提交 |

硬约束：

- frontmatter、名称、文件大小与路径校验；拒绝路径穿越、绝对路径逃逸和 symlink 逃逸。
- 写操作记录审计日志；破坏性操作走审批或至少显式确认。
- 批量操作任一失败全部回滚，不留下半成品。
- 技能内容会进入 system prompt，必须按不可信输入处理：限制大小、扫描明显注入/凭据外传模式、保留人工审批入口。
- 不支持自动下载或安装远端技能。

## 6. 后台 review

在 turn 结束后启动一个受限 review turn：

- 输入为最近对话快照与本次加载的技能列表。
- review 只拥有 skills 读写工具，没有 terminal、网络或消息发送能力。
- 触发间隔可配置，支持关闭；默认值必须计入 token 成本，不能无限触发。
- 后台自动写默认进入审批；用户明确要求「保存为技能」的前台写可直接执行。

更新优先级：

1. 更新本次已加载技能。
2. 更新既有类级技能。
3. 在既有技能下补 `references/`。
4. 最后才新建类级技能。

捕获信号：

- 用户纠正流程、风格或输出。
- 可复用的多步流程。
- 验证有效的排障路径。
- 已有技能缺失、过时或误导。

明确排除：

- 一次性任务叙事。
- 瞬时环境故障。
- 未解决问题的失败尝试。
- 凭据、敏感数据与个人隐私。

## 7. 渐进式披露

- system prompt 只注入技能索引（名称 + 描述 + 触发条件），不再全量渲染正文。
- Agent 通过 `skills.view` 加载正文；参考资料再次按需读取。
- 会话中新增/修改技能后，下一条消息携带简短变更通知；完整索引在后续 turn 或 compaction 时刷新。
- 技能索引必须稳定、紧凑，避免每次 turn 重排导致 prompt cache 失效。

## 8. usage 与 curator 治理

首版使用技能目录下的 sidecar 文件：

- `.usage.json`：记录 `use_count` / `view_count` / `patch_count` / `last_activity_at`。
- `.ledger.jsonl`：记录每次 create/patch/archive/restore 的操作者、时间与前后摘要。
- 支持 `pin` / `lock`：pin 防止自动归档，lock 禁止 Agent 修改。
- 长期未使用技能可转 `stale` 或 `archive`；archive 必须可恢复，不自动永久删除。
- LLM 合并/去重默认关闭；只有显式开启或人工触发时才做类级归并。

sidecar 写入必须串行化或原子替换，避免多进程互相覆盖；损坏时 fail-open 为「无 usage 证据」，不得据此自动归档。

## 9. 安全与权限

- 技能不能绕过 `tools.allow`、审批或 sandbox 边界。
- 后台 review 的写入必须可审计、可拒绝、可回滚。
- `lock` 技能对所有 Agent 写路径生效；`pin` 只影响自动归档，不阻止显式编辑。
- archive 只移动目录，不删除内容；恢复必须校验目标不存在，避免覆盖新技能。
- 不执行技能内任意脚本，避免 supply-chain 与沙箱风险。

## 10. 验收标准

1. `Gateway#agent_turn` 与 `handle_fork_command` 的生产接线 spec 通过，技能正文或索引真实进入 prompt。
2. `skills.list` / `skills.view` / `skills.manage` 工具面通过正常与失败路径测试。
3. 后台 review 能生成技能候选，默认进入审批；批准后落盘并记录 ledger。
4. system prompt 只含技能索引，正文与 references 按需加载。
5. usage、pin/lock、stale/archive/restore 有确定性测试；archive 不永久删除。
6. 路径穿越、symlink 逃逸、超限文件、坏 frontmatter 与批量回滚均有回归测试。
7. `crystal spec`、`crystal tool format --check`、`ameba`、`verify docs`、`ruby tools/check_docs.rb` 全绿。
8. 文档回写 `spec/12-plugin-layer.md` 与 M7.4 WBS，行为与契约一致。

## 11. 风险与缓解

| 风险 | 缓解 |
|---|---|
| 自动 review 产生错误或噪声技能 | 默认审批；优先更新旧技能；明确排除一次性与未验证内容 |
| 技能库污染 prompt | 渐进式披露；只注入紧凑索引；正文按需加载 |
| sidecar 并发写入损坏 | 原子替换 + 串行锁；损坏时无证据不自动归档 |
| 技能内容成为注入面 | 不可信输入处理、大小限制、明显注入扫描、人工审批 |
| 与 Agent Template 语义重叠 | 本提案只补 skill 运行时闭环；模板与角色卡仍归 #162 / #54 |

## 12. 实施边界

M7.4 按五包落地：生产接线与技能库模型、技能工具面、后台 review 与渐进式披露、usage/curator 治理、端到端验收与文档回写。详细依赖、估时与验收以 M7.4 WBS 为准。

### 12.1 实施记录：WP1 生产接线（#447）

M7.4-WP1 落地后，本节与 §4 的实际口径如下（**以代码为准**，差异在此显式登记而不是留给读者猜）：

| 契约条目 | 实际实现 | 备注 |
|---|---|---|
| §4.1 根目录 `<SEBAS_HOME>/skills/` | `Skills.root(home)`；Gateway 未显式接线时用同一 `HomeResolver` 解析 `SEBAS_HOME` | 刻意**不**跟 `gateway.data_dir` 走：技能是用户手写内容而非运行时数据 |
| §4.1 名称规则 | `[a-z0-9][a-z0-9._-]*`，≤64；**目录名须与 frontmatter `name` 一致** | 一致性校验是新增约束，防止「名字来自 frontmatter、路径来自目录」两套事实源 |
| §4.2 坏 frontmatter 转可读错误 | 非 YAML 或顶层非 mapping 均转 `SkillError` | 旧实现把坏 YAML 静默降级为「无 frontmatter」，两类错误不可区分 |
| §4.2 正文非空 / 大小上限 | `description` 与正文强制非空；单文件 64 KiB | 上限取 `Skills::MAX_SKILL_BYTES` |
| §4.3 `AgentConfig.skills` allowlist | 三态：`nil`=全集、非空=指定名称、`[]`=一个都不要 | 此前该字段只有配置校验、无消费点 |
| §4.3 fork role 只注入通用 + 匹配角色卡 | `handle_fork_command` 已接线（IPC fork 命令面） | 对话内 `ForkTool` 走 `src/tools/fork_tool.cr`，不在 WP1 的 scope 内，留给后续包 |
| §7 渐进式披露（只注入索引） | **未实现**，WP1 仍全量注入正文 | 属 WP3（#446）范围 |
| §5 工具面 / §6 后台 review / §8 治理 | **未实现** | 分属 WP2（#445）、WP3（#446）、WP4（#444） |

技能库当前**不做缓存**：每个 turn 重新扫描目录，保证用户改文件后下次生效。若后续技能库规模变大，缓存必须按目录 mtime 失效，不能按进程生命周期——否则「热更新」与「缓存」会互相抵消。
