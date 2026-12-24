# development-plan M11.8 · Agent 身份与运行环境注入（2–3.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M11 主期](m11-external-conversations.md) ｜ [M11.3 记忆分层](m11-agent-memory-layers.md)
> 契约：[agent-identity-prompt.md](../../proposals/agent-identity-prompt.md)；
> Proposal [#1134](https://github.com/ShiningRay/sebas/issues/1134) 已 accepted-design 并排入 M11.8。
> 期子卡：[#1147](https://github.com/ShiningRay/sebas/issues/1147)；工作包 #1215（WP1 任务包）、#1150（WP3）。
> 2026-12-24 按 [work-package-bundling.md](../../process/work-package-bundling.md) §7 收拢未开工小卡：
> 原 WP1（#1148）+ WP2（#1149）并入 #1215 任务包，旧卡 not planned 关闭。
> 实现进度（2026-12-25）：WP1 任务包 #1215（PR #1225）已合入；WP3 #1150（PR #PENDING）完成 E1–E10 复核、
> 捕获型 Provider 验收与中英身份探针矩阵/未验证清单（证据见 [m11-gate.md](../../review/m11-gate.md) M11.8 段）；
> 两卡合计 2–3.5 pd 不变。

## 1. 范围与裁决

M11 子期 M11.8，Automation order `[11, 8, n]`，排在 M11.7 之后；两个实现卡（WP1 任务包 + WP3 独立验收）串行，合计 2–3.5 pd；期子卡
不计实现包数或 pd。不改变当前 active 主线，v0.9.0 发版须等 M11 清零。

- Q1：默认注入 agent_id、display_name、product+version、model、provider、platform(OS)、日期；channel
  有值才出现；cwd 默认否；API key / base_url / 配置路径 / peer id 不进块。
- Q2：默认 `date`，`time: timestamp|date|off` 可配，易变时间只放块尾。
- Q3：`identity.inject.enabled` 默认 true、per-agent 覆盖、与 `memory.inject.enabled` 解耦。
- Q4：身份块 → SOUL/MEMORY/USER → 技能索引 → 工具协议 → 前台转介；回写 #957 契约 §4.2。
- Q5：fork 取父身份 + fork 角色，共用同一 build，role 沿用现有 role note。
- Q6：报 `Providers.resolve` 本次请求实际生效值（fallback 命中报 fallback）。
- Q7：不注入 language 字段，规则写同语言回答。
- Q8：`IdentityFacts.from_config` 单一投影，供 #1131 共用。
- Q9：自动化只断言注入内容；模型行为用中英探针矩阵人工记录。

非目标：#957 的 SOUL/MEMORY/USER 注入实现、#1131 配置自省与自改工具、按需身份查询工具、把模型行为写成
自动化断言、注入 cwd/秘密/其他 agent 信息。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| `Providers.resolve` 与 `Providers::Resolution` | 已交付 | 生效 model/provider 单点；不建边 |
| `Config::AgentConfig`（display_name/model/provider/provider_ref） | 已交付 | 身份事实配置源；不建边 |
| `Sebas.version_string` / 平台 flag | 已交付 | 产品名与版本、OS 映射；不建边 |
| #957（M11.3-WP2 启动注入） | WP1 任务包开工前 | 同一 `turn_system_prompt` 注入点，先 #957 后 M11.8；原生 blocked_by |
| #1131 配置自省工具 | 后续提案 | 只做字段口径边界（复用单一投影），不建边 |
| 真实模型身份探针 | WP3 验收前 | 中英探针矩阵人工记录，不要求公网服务自动化 |

## 3. 工作包

### M11.8-WP1 任务包：身份事实与注入接线（1.5–2.5 pd，#1215）

- 子项 A（原 #1148）：身份事实与注入纯函数。
  - 目标：`IdentityFacts` 字段闭集、`IdentityPrompt.build` 固定顺序输出、`IdentityFacts.from_config`
    单一投影与 `identity.inject` 配置继承；空值显式 `unknown`，不读文件/ENV，不注入秘密与路径。
  - 范围：`src/agents/identity_prompt.cr` 纯函数与事实结构；身份问答硬规则文案；`identity.inject.enabled`
    与 `identity.inject.time` 的 schema/Loader 校验与继承；时间三模式与可注入时钟；隐私与转义。
  - 交付物：纯函数与配置链实现、正负样例 spec、文档样例与回写。
  - 验收：契约 §10 的 E1–E4；旧配置无 `identity` 块不回归。
  - Automation scope：`src/agents/`、`src/platform/config/`、`spec/agents/`、`spec/platform/`、`docs/`。
- 子项 B（原 #1149）：turn 接线与 fork 快照。
  - 目标：`turn_system_prompt` 最前注入身份块并按 Q4 顺序接 #957 与现有段；fork 快照共用同一 build；
    开关关闭时 system 消息逐字节不变。
  - 范围：`turn_system_prompt` 接线与生效 `Resolution` 取值；时间/时区/平台/可选渠道事实；fork
    `SnapshotBuilder` 身份段与现有 role note；`agent-memory-layers.md` §4.2 顺序回写与 spec 06/08/12。
  - 交付物：接线实现、捕获型 Provider 集成 spec、契约回写。
  - 验收：契约 §10 的 E5–E8，并复核 E1–E4 集成面。
  - Automation scope：`src/platform/cli/`、`src/orchestration/fork/`、`src/agents/`、`spec/platform/`、
    `spec/agents/`、`spec/orchestration/`、`docs/`。
- 依赖：#957（M11.3-WP2）。子项 A 无本期前置；子项 B 在 #957 之后接同一 `turn_system_prompt` 注入点，
  顺序以回写后的 `agent-memory-layers.md` §4.2 为准；子项间依赖内化，不单列原生边。
- 估时：1.5–2.5 pd（子项 A 0.5–1 + 子项 B 1–1.5）。
- Automation scope：`src/agents/`、`src/platform/config/`、`src/platform/cli/`、
  `src/orchestration/fork/`、`spec/agents/`、`spec/platform/`、`spec/orchestration/`、`docs/`。

### M11.8-WP3 身份探针验收与文档回写：捕获型 Provider、探针矩阵与 v0.9.0 门禁增补（0.5–1 pd，#1150）

- 目标：完成自动化断言与人工探针留证，文档回写收口，证据归 `docs/design/review/m11-gate.md` M11.8 段。
- 范围：捕获型 Provider 与 fork 快照集成断言；中英身份探针矩阵（你是谁/什么模型/谁开发/是不是 GPT/
  OpenCode/你能做什么/现在几点）人工记录与未验证项；spec 06/08/12 与 CHANGELOG 回写。
- 交付物：集成 spec、探针矩阵记录、m11-gate M11.8 段、文档回写。
- 依赖：M11.8-WP1 任务包（#1215）。
- 验收：契约 §10 的 E10，并复核 E1–E9；WP3 未过不得打 v0.9.0 tag。
- Automation scope：`spec/agents/`、`spec/platform/`、`spec/orchestration/`、`docs/`。

## 4. DAG 与开工三闸

```text
#1215（WP1 任务包）→ #1150（WP3，M11.8 收口）
#957（M11.3-WP2）→ #1215（同一 turn_system_prompt 注入点，先 #957 后 M11.8）
```

- 两条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写 depends_on/kind。
- 两实现卡挂同一 M11.8 期子卡 #1147，期子卡挂 Proposal #1134；父卡只聚合，不能替代依赖边。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过。
- WP3 把 E1–E10 逐项映射到证据并进入 `docs/design/review/m11-gate.md` M11.8 段；允许明确「未实测」，
  不许编证据；WP3 未过不得打 v0.9.0 tag。
- 任一「身份块含秘密/路径/其他 agent 信息」「关闭开关仍有变化」「以自动化断言冒充模型行为验证」
  复现即 No-Go。

## 6. 风险

- **模型行为**：遵循度不可自动化断言，探针矩阵只作人工记录。
- **缓存抖动**：`timestamp` 模式可能打掉前缀缓存；默认 `date` 且时间放块尾。
- **#957 协同**：顺序以回写后的 §4.2 为准；#957 未完成时 WP1 任务包子项 B 不得以 stub 冒充。
- **字段口径**：#1131 复用单一投影，新增字段须回本文修订字段闭集。
