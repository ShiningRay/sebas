# Lesson 落点清单与状态索引

> M5.5-WP2（#370）。契约：[lesson-experience-archive.md](../proposals/lesson-experience-archive.md)
> §1、§6–§7。本文件定义 Lesson 规则固化的**四类落点**与选择判据；
> [`LESSONS.md`](../../../LESSONS.md) 是全部 Lesson 的**只读索引**——只做检索，
> 不承载当前有效规则，不复制规则正文。

## 1. 四类落点与选择判据

规则 PR 固化（晋升条件见 [提案 §6](../proposals/lesson-experience-archive.md)）时，
按规则的**可检查性**选择唯一落点；能机器检查时不落人工文档：

| 落点 | 判据 | 例 |
|---|---|---|
| **机器检查**（spec / lint / 校验器） | 违反可用代码或数据形状判定 | 正则插值反斜杠陷阱 → 单测锁定 |
| `AGENTS.md` | 每次编码都适用的工作约定，需 agent 开工即见 | 提交前门禁清单条目 |
| `CONTRIBUTING.md` | 面向人类贡献者的流程与规范 | PR 描述、变更范围惯例 |
| `docs/design/process/*.md` | 特定角色/流程环节的裁决与口径 | 选卡、合并队列口径修订 |

选择顺序即上表顺序：能落机器检查就不落文档；落文档时按受众选 AGENTS.md
（agent 每轮必读）、CONTRIBUTING.md（人类贡献者）或 process 文档（角色流程）。
**不新建平行规范体系**，不改设计正文（非目标）。

## 2. Lesson 生命周期

```text
lesson（新建，kind:manual + lesson 标签）
  → [≥3 独立案例无反例 | 严重例外一次晋升] → 规则 PR 落四类落点之一
  → lesson:codified（正文挂规则 PR 链接）
  → 有效反例成立 → 规则 PR 修订/废止 → lesson:revised / lesson:retired
```

- 状态互斥、由标签承载（§7），正文只放最近一次规则 PR 链接；
- 晋升由规则 PR 驱动，支持数量不自动放行；不做夜间扫描、自动计数、
  完成硬门禁（§1 边界）。

## 3. 校验

`tools/check_lessons.rb`（只读，默认 dry-run，`--apply` 才回写索引）：

1. 全仓扫描带 `lesson` 标签的 issue，按标签读状态；
2. `lesson:codified` 条目必须有可解析的规则链接（正文「规则链接」字段
   指向存在的 PR/commit）；
3. 索引行与 GitHub 状态不一致时提示重跑 `--apply` 再生（索引是派生物，
   冲突以 GitHub 为准重建）。

## 4. 索引

[`LESSONS.md`](../../../LESSONS.md)：标题（链接到 issue）、状态标签、规则链接、
最近更新。由校验脚本生成或按格式手工登记；状态只从标签派生，不手改。
