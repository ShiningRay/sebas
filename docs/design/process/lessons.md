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
| **机器检查**（spec / lint / 校验器） | 违反可用代码或数据形状判定 | 字符串字面量未知转义陷阱 → 单测锁定 |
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

## 4. 规则固化与修订示例（#379 端到端演练）

试点 Lesson [#379](https://github.com/ShiningRay/sebas/issues/379)
（Crystal 字符串字面量未知转义吞反斜杠——字符类数字段用 `0-9` 区间）按 §6 清单
完成端到端晋升，并在有效反例出现后修订根因与适用范围，作为后续 Lesson 的可引用样例：

- **案例与证据**：[#379 初始案例](https://github.com/ShiningRay/sebas/issues/379)
  （症状/影响/根因/复现命令）+ [反例复核](https://github.com/ShiningRay/sebas/issues/379#issuecomment-7289785418)
  + 修复轮回归证据（#374 整改轮的 `capture_spec` 数字日期用例）；
- **操作规则**：普通字符串字面量里的 `\d`、`\s` 等未知转义会折叠为 `d`、`s`，
  与正则插值无关；字符类数字段用 `0-9`，或把字符串源码写成 `\\d`。
  改动后打印 `.source` 断言模式形状再跑用例；
- **验证（机器检查）**：`spec/orchestration/capture_spec.cr` 的数字日期与
  非法日期用例已随 #374/#381 落 main——违反即在 CI 必检被拒；
- **落点**：机器检查已承载（上述 spec），本节是 process 文档落点的**索引
  与示例**，不复制规则正文之外的裁决。

本例同时覆盖修订路径：有效反例成立后，由规则 PR 修订正文、注释与索引，
并将标签从 `lesson:codified` 改为 `lesson:revised`。

## 5. 索引


[`LESSONS.md`](../../../LESSONS.md)：标题（链接到 issue）、状态标签、规则链接、
最近更新。由校验脚本生成或按格式手工登记；状态只从标签派生，不手改。

## 5. 独立案例判例（§5 判据的可引用口径）

`support` 评论要成立，必须写明**实际差异**并给出证据。三类差异的正例与反例：

| 差异类型 | 正例（成立） | 反例（不成立） |
|---|---|---|
| 环境不同 | 同一正则陷阱在 Linux CI 必现、Windows 本地不触发——OS/构建模式差异改变失效面 | 同为 Windows 本地、同为 release 构建——只换了一台机器 |
| 执行路径不同 | 缓存陈旧走「重启恢复」分支必挂，正常启动路径不触发——状态机分支不同 | 两个入口最终都走同一段恢复代码——入口不同但路径汇合 |
| 失效条件不同 | 输入含多字节字符才触发，纯 ASCII 不触发——数据形状差异 | 输入规模翻倍仍走同一分支——只是频率不是条件 |

判定由评论者写明，Scribe/Triager 仅在归并时核对（§5「不做自动计数」）。
同一根因的重复发生可证明频率，但环境与路径相同只计一个案例。

`counterexample` 评论成立时（§4）：反例给出失效版本与原始证据，规则 PR 须
**缩小适用范围或废止**（§6-3）——修订后在原 Lesson 评论回链说明哪部分被
替代，历史保留不删除。

## 6. 晋升检查清单

规则 PR 发起前逐项勾选（判据原文见
[提案 §6](../proposals/lesson-experience-archive.md)）：

**触发条件（任一）**

- [ ] ≥3 个独立、有证据的 `support` 案例（按 §5 判据逐个核对独立性），
      且无未解决的有效反例；
- [ ] 严重例外：属**数据丢失 / 重复副作用 / 安全边界 / 反复阻塞交付**四类
      之一，且已有 Bug 或修复 PR 落地（Q5=A 为主、B 兜底）；超出四类须
      Maintainer 一次性例外并写明理由与风险；
- [ ] 已有规则的有效反例成立 → 走修订 / 缩小范围 / 废止，不新开 Lesson。

**「支持数不能压过有效反例」**：有效 `counterexample` 未被反驳或回链说明
前，`support` 数量再多也不触发晋升（§6 明文）。

**规则 PR 必含**

- [ ] 案例与反例链接、适用范围、操作规则与验证方式；
- [ ] 明确落点（§1 四类之一），不新建平行规范体系；
- [ ] 能机器检查时附测试/lint/校验器；不能时写明人工检查点与失效条件；
- [ ] 正常评审与必要 Maintainer 裁决。

## 7. 角色分工接线

只在角色文档加指针，不重写正文：

- Implementer：收口时自问本轮有无可复用教训；有则新建/追加 Lesson，无则跳过，
  不做硬门禁，见 [implementer.md](implementer.md)；
- Scribe：每个 milestone 归并一次候选、刷新索引、列出未决反例，见 [scribe.md](scribe.md)；
- Triager：`support`/`scope`/`counterexample` 归并核对按本文件 §5 判据；
- Maintainer：晋升裁决（严重例外与一次性例外）按本文件 §6 清单。

Implementer 的收口检查和 Scribe 的 milestone 归并都是轻量流程节拍，不进入 CI、
Verifier 结论或合并前置。无候选、无未决反例时明确记录并跳过。
