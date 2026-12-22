# workflow 写命令闭环：写前校验与装载同源、写后对账、禁用态与手写文件可管理（Proposal）

> 状态：**implemented**（2026-12-22，M10.4-WP5 #908 转状态）；实现进度以 [#903](https://github.com/ShiningRay/sebas/issues/903) 为准。
> Tracking：[Proposal #899](https://github.com/ShiningRay/sebas/issues/899)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/899#issuecomment-7860100379) ｜
> [研判](https://github.com/ShiningRay/sebas/issues/899#issuecomment-7859891948)。
> 关联：[#693 编排写命令](orchestration-write-commands.md)——本提案修订其契约，不取代；
> [spec/07 编排](../spec/07-orchestration.md)、[spec/09 管理协议](../spec/09-admin-protocol.md)、
> [proposal-lifecycle.md](../process/proposal-lifecycle.md)、
> [M10.4 WBS](../plan/wbs/m10-workflow-write-consistency.md)。
> 本文职责：定义 workflow 写命令的四项契约——写前校验、写后对账、删除与定位前置、列表语义。
> 工具白名单、幂等键、无人值守审批、cron 对账不在本文。
> 修订记录：2026-12-19 初稿；2026-12-19 定稿并排入 M10.4（Q1–Q6 取建议项，§9 落卡号，§10 转裁决记录）；
> 2026-12-22 落地（M10.4-WP1–WP5，#908 转状态）：WP1 #904 PR [#1089](https://github.com/ShiningRay/sebas/pull/1089)
> d7ae768（classify 单一真源 + F7 文案）、WP2 #905 PR [#1090](https://github.com/ShiningRay/sebas/pull/1090)
> ce1c6d2（写前查重 + 写后对账）、WP3 #906 PR [#1091](https://github.com/ShiningRay/sebas/pull/1091)
> 08e37ad（删除前置 + file_for）、WP4 #907 PR [#1094](https://github.com/ShiningRay/sebas/pull/1094)
> a87e611（directory 四段语义）；母提案 [orchestration-write-commands.md](orchestration-write-commands.md)
> 契约订正随 WP5 PR 回写。

## 1. 背景

#693 交付了 `workflows.list / create / update / delete / enable` 与 `WorkflowReloader`，
正常路径符合契约。缝隙在于：三个环节各有一套判定，写后又不核对结果。

### 1.1 现状结构

| 环节 | 实现 | 判定规则 |
|---|---|---|
| 写前校验 | `WorkflowWriter` 的 `parse_source` | `DSL::Parser` + `DSL::Validator` |
| 装载分类 | `WorkflowDirectory.scan` | 同上，另加「webhook source 不得含冒号」与跨文件 `duplicate_id` |
| 写后回执 | `WorkflowWriter` 的 `reload_or_fail` | 只看 `Report.failed`；目标落进 `skipped` 不算失败 |

另有两处前置假设：`delete` 要求目标已注册；写命令一律按 `<id>.yaml` 定位文件。
`Report.skipped` 的元素只有 id 或文件名，不带原因，写命令即使想核对也无从判断。

### 1.2 实测证据

2026-12-19 隔离实例实测，环境与基线见 §12。

| # | 操作 | 回执 | 实际状态 |
|---|---|---|---|
| F1 | create，`trigger.source: deploy:prod` | 201 + 落盘 | 列入 `skipped: invalid`；新 hook 名 404；delete 回 404 `not loaded` |
| F2 | update，把已装载工作流改成含冒号 source | 200 + 新 revision | 引擎保留旧注册：旧 hook 名 202；`workflows[]` 看不到它 |
| F3 | enable，对 F1 的工作流 | 200 | 仍 `invalid`，未装载 |
| F4 | create `enabled: false`；或 disable 后 delete | 201 / 200 | delete 回 404 `workflow not loaded` |
| F5 | 目录有异名同 id 的手写文件（未对账）时 create 同 id | 201 | 二者按文件名排序，落败方 `duplicate_id`，见下 |
| F6 | 手写文件落盘后读 `workflows.list` | 200 | `directory.loaded` 列出它，但引擎未注册，hook 404 |
| F7 | hook 名写裸 `on` / `off` / `yes` / `no` | 400 | 拒收正确，文案却是 `trigger.source is required` |
| F8 | 手写 `zz-hand.yaml`（id `handmade`）对账后已注册 | — | `enable` / `update` / `delete` 全部 404 `not found`，hook 照常 202 |

F5 的两个方向都错：手写文件排在前面，命令写的文件被跳过，生效的是手写定义；
排在后面，手写文件被顶掉，它的 hook 名直接 404。回执都是 201。

F2 最重：回执声称更新成功，实际仍按旧定义运行，只读面看不出来。
F1 / F4 / F8 让文件进入「命令管不了」的状态，只能 `update` 自救或绕过命令手删。

### 1.3 对照组

正常 create、update 改 hook 名（旧名 404、新名 202）、enable 开关、delete 已装载工作流、
`if_revision` 不一致 409，均符合契约。本提案不动这些路径的可观察行为。

## 2. 根因

命令面与装载面对「一个 workflow 文件」各有一套假设，写后不对账：

- **规则两套**：`scan` 的单文件判定比 `Validator` 多一条冒号禁令，`duplicate_id` 只在对账时判。
- **回执不对账**：`reload_or_fail` 只认 `failed`，不核对本次目标在 `Report` 里的落点。
- **前置错位**：`delete` 把「已注册」当作可删条件，而禁用与被跳过都是合法的未注册状态。
- **定位假设**：写命令默认文件名等于 `<id>.yaml`，手写文件不受此约束。

## 3. 目标与非目标

目标：

- 写命令回 2xx 当且仅当对账后目标工作流处于回执所声称的状态；否则回失败并给出原因。
- 单文件可判定的非法内容在写盘前被拒，不落盘。
- `data_dir/workflows/` 下的 workflow 文件都能被 `update` / `delete` / `enable` 管理，
  不论是否装载、文件名是否等于 `<id>.yaml`。
- `workflows.list` 能区分「已注册」「可装载但未对账」「文件失效但旧注册仍在跑」。
- 装载与写命令共用同一份单文件判定。

非目标：

- 不改 DSL 的工具白名单、幂等键规则、无人值守审批口径。
- 不新增 `workflows.reload` 命令，不做目录监听（手写文件的对账入口见 Q5）。
- 不改 `runs.*`、cron 对账与 `TriggerManager`。
- 不提供按文件名定位的命令：同 id 多文件时，非先装载者仍需手删。
- 不改 Web / TUI 界面。

## 4. 设计

### 4.1 单文件判定单一真源

- 新增 `WorkflowDirectory.classify(raw, file, agent_ids) : Entry`，内容即今天 `scan` 的单文件段，
  顺序不变：parse → `Disabled`（`enabled: false` 短路）→ 冒号 → `Validator` → `Loaded`。
- `Unreadable` 仍由 `scan` 在读盘失败时给出。
- `scan` 改为「读盘 → `classify` → 跨文件 `seen` 判 `DuplicateId`」，输出与现状逐条相同，
  用现有 `workflows_list_spec` 与 `workflow_write_spec` 锁定。
- `WorkflowWriter` 的 `parse_source` 改调 `classify`。`id` 在 parse 之后才知道，先用占位文件名判定。
  - `Loaded`：通过。
  - `Disabled`：另跑 `Validator.validate`，有错即拒。
    写入口保持「禁用态也须合法」的现状，装载口径不变。
  - 其余：`invalid_argument`，`errors` 取 `Entry.errors`，不落盘。
- 效果：F1、F2、F3 在写盘前转为 400；F7 的文案在 parse 阶段订正（§4.6）。

### 4.2 写前查重与写后对账

写前（仅 create）：现扫目录，存在 `workflow.id == id` 的条目（不论状态、不论文件名）即
`conflict` 409，载荷带 `file`，不写盘。这取代现有「`<id>.yaml` 存在」与「已注册」两条判断，
它们漏掉异名文件与未对账文件（F5）。

写后（create / update / enable）：`Report` 增加 `entries`（本次扫描的全量条目），
`skipped` 保留供日志使用。对账看三样——目标文件的条目、id 的注册状态、revision：

| 条目状态 | 注册状态 | 判定 |
|---|---|---|
| `Loaded` | 已注册，且 revision 等于本次写入内容的 sha256 | 成功 |
| `Disabled` | 未注册，且 revision 同上 | 成功：禁用是合法终态 |
| `DuplicateId` | 不看 | `conflict` 409，载荷带 `conflicts_with` |
| 其余，或状态与注册不一致 | 不看 | `internal` 500 |

文件处置：

- create 落入后两行：删除本次写入的新文件。它此前不存在、从未注册，删除即恢复原状，
  不引入母提案 §3.7 所说的「第三份事实」，也无需再对账。
- update / enable 落入后两行：保留文件。沿用母提案「重载失败不回滚」的取舍，
  回执已带原因，操作者可据 `workflows.list` 决定下一步。

ledger 新增 `workflow.not_loaded`，载荷 `{workflow_id, event, file, reason}`；
`internal` 路径继续记 `workflow.reload_failed`。

有 §4.1 之后，「其余」行只能来自 IO 竞态或跨文件规则，是兜底而非主路径。
`if_revision` 挡 update 的并发写，create 的重复由写前查重挡；残余竞态按 `internal` 暴露，
不静默成 2xx。

### 4.3 删除前置

- `delete` 的前置由「文件存在且已装载」改为「文件存在」；不存在回 `not_found`。
- 非终态 run 检查不变：按 `run:<id>:` 前缀查 `tasks`，与是否装载无关。
  禁用工作流若有在途 run，仍回 `conflict` 并附 `run_ids`。
- 删除后 reload：已注册者注销（含「保留旧注册」者），未注册者无事可做。
- 回执形状不变；ledger `workflow.deleted` 载荷增加 `was_loaded : Bool`，供审计区分。

### 4.4 按 id 定位文件

- `WorkflowWriter` 增加 `file_for(id)`：现扫目录，取 `workflow.id == id` 的首个条目的 `file`，
  优先 `Loaded` / `Disabled`；无命中回退 `<id>.yaml`。
- `update` / `delete` / `enable` 的「文件存在」判断与读写路径都走 `file_for`。
- `create` 仍写 `<id>.yaml`，回执 `file` 字段照实返回。
- `file_for` 只在 `data_dir/workflows/` 内解析，不接受调用方传入路径。

### 4.5 列表语义

`workflows.list` 的 `directory` 段改为三段加原 `skipped`：

| 段 | 含义 | 元素 |
|---|---|---|
| `loaded[]` | 引擎已注册，且目录条目为 `Loaded` | id；与 `workflows[]` 的 id 集合一致 |
| `pending[]` | 目录条目为 `Loaded`，但引擎未注册 | `{file, id, revision}` |
| `retained[]` | 引擎已注册，但目录条目不是 `Loaded` | `{file, id, reason}` |
| `skipped[]` | 不变 | `{file, reason}` |

- `pending` 回答「我手写的文件为什么没生效」；`retained` 回答「为什么文件坏了 hook 还在跑」。
  这正是 `directory` 段的设计初衷，现状在这两类文件上表达反了（F6、F2）。
- 计算所需信息 `Workflows.list` 已齐备：`registered_ids` 加一次现扫，不需要新的 getter。
- `workflows[]` 的形状不变。

### 4.6 错误文案

- `trigger.source` / `trigger.schedule` 给了值但不是字符串时，`DSLError` 文案改为
  `must be a string (quote YAML literals such as on/off/yes/no)`（F7）。
- 冒号禁令的文案在 `classify` 里只有一处：`trigger.source must not contain ':'`。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）。

| 位置 | 变更 |
|---|---|
| `orchestration-write-commands.md` §3.1、§3.11 | 「只读命令匿名」订正为现行口径：仅 `sessions.list` 匿名，其余一律要 token |
| 同上 §3.2 | `directory` 四段语义 |
| 同上 §3.3、§3.4、§3.6 | 写前校验口径；写前查重；对账失败的回执与文件处置 |
| 同上 §3.5 | 前置改为「文件存在」；ledger 载荷 `was_loaded` |
| 同上 §3.7 | `Report` 增 `entries`；补「写后对账」 |
| spec §9.2 | `workflows.*` 契约行补「写后对账」 |
| CHANGELOG | `[Unreleased]` 条目 |

## 6. 失败矩阵（变更后）

| 操作 | 条件 | 回执 | 文件 |
|---|---|---|---|
| create | 单文件判定非 `Loaded` / `Disabled` | 400 `invalid_argument` | 不写 |
| create | 目录已有同 id 条目 | 409 `conflict`，带 `file` | 不写 |
| create | 对账落 `DuplicateId`（竞态） | 409，带 `conflicts_with` | 删除新文件 |
| create | 对账落「其余」 | 500 `internal` | 删除新文件 |
| update | 对账落 `DuplicateId` 或「其余」 | 409 / 500 | 保留 |
| enable | 目标布尔与对账结果不一致 | 409 / 500 | 保留 |
| delete | 文件不存在 | 404 `not_found` | 不动 |
| delete | 文件存在，有非终态 run | 409 `conflict`，带 `run_ids` | 不动 |
| delete | 文件存在，无在途 run | 200 | 删除 |
| update | `if_revision` 不一致 | 409 `conflict` | 不动（不变） |

## 7. 审计与安全边界

- 认证口径不变：除 `sessions.list` 外一律要 token，写命令全部记账。
- create 失败只删除本次命令自己写入的文件，不触碰其他路径。
- 不新增写路径；`file_for` 的解析范围限于 `data_dir/workflows/`。

## 8. 验收口径

每条对应 §1.2 的证据编号，HTTP 与 IPC 用同一份服务层断言：

- F1：create 含冒号 source 回 400，目录无新文件。
- F2：update 已装载工作流为含冒号 source 回 400，文件与注册均为旧值，旧 hook 名 202。
- F3：对目录里的非法文件 enable 回 400，文件不动。
- F4：create `enabled: false` 回 201，随后 delete 回 200；disable 后 delete 回 200。
- F5：异名同 id 手写文件在前、在后两种排序下，create 均回 409，手写文件与注册不被改动。
- F6：手写文件落盘后，`pending` 含它、`loaded` 不含；任一写命令对账后转入 `loaded`。
- F7：裸 `on` 作 source 回 400，文案提示加引号。
- F8：手写 `zz-hand.yaml` 的 enable / update / delete 均回 200，作用于该文件。
- F2 的可见性：手写把已注册工作流的文件改坏后，`retained` 含它。
- 对照组（§1.3）不回归；`scan` 输出在重构前后逐条相同。

## 9. 工作包切片（M10.4）

2026-12-19 排入 M10 子期 M10.4，期子卡 [#903](https://github.com/ShiningRay/sebas/issues/903)；
WBS 见 [m10-workflow-write-consistency.md](../plan/wbs/m10-workflow-write-consistency.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 抽 `classify`，`scan` 与写前校验共用；错误文案 | 0.5–1 pd | #904 |
| WP2 | 写前查重、`Report.entries` 与写后对账；ledger 事件 | 0.5–1 pd | #905 |
| WP3 | 删除前置与 `file_for` | 0.5 pd | #906 |
| WP4 | `workflows.list` 四段语义 | 0.5 pd | #907 |
| WP5 | 契约回写、spec §9.2、CHANGELOG | 0.5 pd | #908 |
| WP6 | 独立验收：§8 验收口径、IPC 双传输、`m10-gate` 增补 | 1–1.5 pd | #909 |

合计 3.5–5 pd。WP2 依赖 WP1；WP5 依赖 WP1–WP4；WP6 依赖 WP5。WP6 按 M10 各子期惯例新增。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 10. 裁决记录

2026-12-19 Maintainer 指令「通过 #899，排 M10」，判 accepted-design。Q1–Q6 取本文建议项；
六项未经 Maintainer 逐项指定，按整体通过取建议项。如需改动在裁决评论下追加说明，Scribe 据此修订。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | 校验前移的形态 | A：抽单文件判定纯函数，两处共用 |
| Q2 | 对账失败的文件处置 | A：create 删新文件，update / enable 保留 |
| Q3 | `delete` 前置 | A：文件存在即可删 |
| Q4 | `workflows.list` 形状 | A：`loaded` 收敛，新增 `pending` / `retained` |
| Q5 | 手写文件的对账入口 | A：不在本提案范围，另议 |
| Q6 | 文档归宿 | A：修订折回母提案，本文档转 `implemented` 并指向它 |

补充裁决：`sebas-web` 对 `directory` 段的消费在 WP4 落地前核对；IPC 与 Windows / Linux 验证列入 WP6。
Q1 未选 B 是因为规则仍会是两处；Q2 未选 C 是因为它要求 update / enable 在写前留存旧文本；
Q6 选 A 是为了避免同一命令族出现两份平行说法。

## 11. 风险与兼容性

- **`directory` 形状变化**：本仓 `src/` 内按 `"directory"` / `"skipped"` / `"loaded"` 键检索，
  除 `workflows.cr` 外没有消费点；`sebas-web` 是独立仓，未核对。M10.4-WP4 落地前须核对，
  必要时在过渡期同时保留旧字段。
- **create 由 201 变 400 / 409**：只影响原本就不可用、或会顶掉别的定义的写入。
- **`delete` 放宽**：禁用工作流若有在途 run 仍拒删；未注册者删除不触发注销以外的副作用。
- **`classify` 抽取**：判定顺序必须逐条保持，尤其是 `Disabled` 先于冒号与 `Validator` 短路——
  reloader 靠 `disabled` 与 `invalid` 的区分决定「注销」还是「保留旧注册」。

## 12. 未验证与来源

- 实测环境：2026-12-19，macOS arm64；隔离实例用临时 `SEBAS_HOME`、显式 `--config`、
  HTTP 与 IPC 端口置 0、一次性 `SEBAS_HTTP_TOKEN`，走 HTTP 传输。
- 基线：二进制构建于 2026-12-18 22:20；涉及源文件在 `aa70a6b..d2b0f12` 间无变化。
- 未实测：IPC 传输（与 HTTP 同服务层，预期同形）；Windows / Linux；`sebas-web` 的消费。
- 源码依据：`src/admin/service/workflow_writer.cr`、`src/admin/service/workflows.cr`、
  `src/admin/service/commands.cr`、`src/orchestration/workflow_directory.cr`、
  `src/orchestration/dsl/dsl.cr`、`src/orchestration/reload/workflow_reloader.cr`。
