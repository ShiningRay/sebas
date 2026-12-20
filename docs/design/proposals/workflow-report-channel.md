# workflow 运行回执通道：cron/webhook run 终态的可配置回报出口（Proposal）

> 状态：**draft**（2026-12-20 初稿，待研判）。
> Tracking：[Proposal #948](https://github.com/ShiningRay/sebas/issues/948)。
> 关联：[spec/07-orchestration.md](../spec/07-orchestration.md)（workflow 字段表与恢复契约）、
> [workflow-write-consistency.md](workflow-write-consistency.md)（写命令与装载）、
> [unattended-recovery.md](unattended-recovery.md)（恢复态通知边界）、
> [fork-join-semantics.md](fork-join-semantics.md)（join.report 回写先例）、
> [web-agent-console.md](web-agent-console.md)（控制台呈现）。
> 本文职责：定义 run **终态回执**的声明字段、模板展开最小集、投递与幂等语义。
> 动作间数据流（`${<action>.result}`）与 webhook payload 注入仅划清边界不在本文（§2.5）。
> 修订记录：2026-12-20 初稿。

## 1. 背景

### 1.1 现状：结果只落库，不出口

cron / webhook 触发的是 workflow run——确定性动作序列，**不跑 agent turn、没有 LLM 总结**。run 结束后「结果」的现状去向：

| 去向 | 形态 | 不足 |
|---|---|---|
| `tasks` / `memos` / ledger | run 终态行 + 动作 memo（键含 event_id 展开） | 只读证据，不推送（2026-12-20 实测：webhook-echo run done，证据仅此两表） |
| 归属会话 `agent:<owner>:engine:orchestration` | 转录 | 实测 **0 行**——动作不写转录 |
| hook 会话 `agent:<owner>:hooks:webhook:<name>` | 会话行 | 转录同样为空 |
| 手写 `message.send` 动作 | 唯一主动出站 | 参数不做模板展开，只能发静态文案 |

参数不展开的根因：engine 的全部变量展开只有幂等键里的 `${trigger.event_id}`
（[来源: 仓库:src/orchestration/engine.cr:349-352]）——spec 示例里的 `${gather.result}`、
`${trigger.subject}` **均未实现**；webhook 请求体也进不了动作（`fire_webhook` 的 payload
形参未使用，[来源: 仓库:src/orchestration/triggers/triggers.cr:95-107]，探针实证）。

结论：一条 workflow 想「跑完告诉某人结果」，今天只能拼一条静态文案的 `message.send`，
报不了「结果是什么」，甚至报不了「哪个动作、什么错误」。

### 1.2 核心判断

> run 是否回报、回报到哪、回报什么，应当是 workflow 的一段声明（与 `trigger`/`actions`
> 同层的 `report` 块），而不是每条 workflow 手工拼出站动作；回报内容至少覆盖终态与失败摘要，
> 模板展开按**最小集**实现（§2.3），动作间数据流与 payload 注入另案。

## 2. 契约

### 2.1 字段形态（workflow 级 `report` 块）

```yaml
report:
  on: [failed, expired]          # 对哪些终态回报；缺省 [failed, expired]
  channel: email                 # 复用 message.send 通道闭集（email/lark/wecom/tui/...）
  account: personal-mailbox      # 同 message.send 语义
  peer: you@example.com
  template: |                    # 模板最小集（§2.3）；未命中变量原样保留
    workflow {{workflow.id}} {{run.status}}（run {{run.id}}）
    失败动作：{{run.failed_action}}：{{run.error}}
```

- **缺省无 `report` 块 = 现状零变化**（不回报）；
- 装载期校验（Validator，fail-closed）：`channel`/`account` 必须命中已配置出站账号，
  `on` 取值限于终态闭集 `done / failed / expired`，`template` 非空。

### 2.2 投递语义

- **时机**：run 终态落定后合成一次内部投递——复用 `message.send` 通道适配器与解析
  （[来源: 仓库:src/tools/executor.cr:207-208] 的 `no_adapter` fail-closed 口径），
  不新增通道抽象；
- **与恢复的关系**：恢复重试期间不报中间态，仅终态；
  `waiting_user` / `needs_attention` 的通知边界归 unattended-recovery，本提案不碰；
- **幂等键**：`report:${trigger.event_id}:${status}`——重放/恢复重跑同一事件不双发；
- **投递失败**：不改 run 终态，ledger 落一条 `report.failed` 供运维查，不自动重试（Q6）。

### 2.3 模板变量最小集

| 变量 | 来源 | 说明 |
|---|---|---|
| `{{workflow.id}}` / `{{run.id}}` / `{{run.status}}` | run 上下文 | |
| `{{run.failed_action}}` / `{{run.error}}` | 失败审计（#831 在 memo/fail/ledger 落定的失败内容） | failed / expired 时可用 |
| `{{trigger.event_id}}` / `{{trigger.source}}` | 触发上下文 | cron 与 webhook 同形（payload 字段不在本提案） |

未命中变量**原样保留**（不空串、不抛错）——模板错误不吞回报。

### 2.4 与审批的关系

`message.send` 是 Risk::High，但 workflow 动作路径现状不设审批（morning-brief 先例）；
`report` 的目标 peer 是 workflow 作者**声明式固定**的，非模型动态决定——建议同口径免审批
（Q4），裁决若要求过审批须在 §7 记录对价。

### 2.5 非目标

- 不做动作间数据流（`${<action>.result}`）与 webhook payload 注入动作上下文——两者是
  「报动态结果」的前置，依赖动作结果结构化暴露，**另案提案**；
- 不改 `trigger` / `condition` / `actions` 语义与 KNOWN_TOOLS 白名单
  （[来源: 仓库:src/orchestration/dsl/dsl.cr:158]）；
- 不做 run 中间态推送（进度通知）与前端实时横幅；
- 不做 recovery `waiting_user` / `needs_attention` 的出站通知；
- 不做 fork 路径的 join.report 改动（其回写父会话语义不变）。

## 3. 裁决点（各带建议，定稿时 §7 落记录）

| # | 问题 | 建议 |
|---|---|---|
| Q1 | `on` 缺省口径：A=`[failed, expired]`（异常才报）；B=`[done, failed, expired]` | A——成功回执易噪声化，需要 done 回报的显式声明 |
| Q2 | 模板集范围：A=最小集（§2.3）；B=连带 `${action.result}` 与 payload 注入 | A——B 依赖两个前置（动作结果结构化、payload 注入），混入会把本提案拖成大改；B 另案 |
| Q3 | 字段位置：A=workflow 级 `report` 块；B=新内置工具 `run.report`（动作显式调用） | A——声明式、与 `recovery` 同层、不占动作序列 |
| Q4 | 审批：A=免审批（声明式固定 peer）；B=过 L3 | A——destination 非模型动态决定，过审批只增加摩擦 |
| Q5 | 幂等键：`report:${trigger.event_id}:${status}` | 照此——重放与恢复重跑不双发 |
| Q6 | 投递失败：A=ledger 记 `report.failed` 不重试；B=并入恢复自动重试 | A——回执是最佳努力面，挂恢复会放大失败边界 |

## 4. 验收口径

- E1 `cron-echo` 加 `report`（`on` 含 done）→ 每 slot 恰一封，幂等键逐 event 不同；
  `on` 不含 done → done 不出站；
- E2 动作失败（如 `account` 不存在）→ `report` 按模板报 failed，含 `failed_action` 与 `error`；
- E3 同一事件重放/恢复重跑 → 回执不双发（幂等 memo 拦截）；
- E4 缺省无 `report` 块 → 现状零变化（全量 spec 对照组）；
- E5 `channel: tui` → 回执经 `bridge.send`（[来源: 仓库:src/channels/tui/bridge.cr:38]）落控制台；
- E6 模板含未声明变量 → 原样保留，投递成功；
- E7 出站不可达（`no_adapter`）→ ledger 有 `report.failed`，run 终态不变；
- E8 Validator 装载期拒绝未知 `on` 值与不存在的 channel/account（fail-closed）；
- E9 文档同步：spec/07 字段表加 `report` 行。

## 5. 工作包切片（建议 2–3.5 pd）

| WP | 内容 | pd |
|---|---|---|
| WP1 | `report` 块解析与 Validator（终态闭集、通道/账号引用 fail-closed）＋ DSL/文档 | 0.5–1 |
| WP2 | Engine 终态合成投递：模板渲染最小集＋内部 message.send＋幂等键＋`report.failed` ledger | 1–1.5 |
| WP3 | spec/07 字段表与双端控制台文档回写、spec 覆盖 | 0.5–1 |

排期不预挂，由 Maintainer 裁决时定。

## 6. 实测证据与环境

- engine 展开面唯一性（仅幂等键 event_id）：
  [来源: 仓库:src/orchestration/engine.cr:349-352]；
- webhook run 终态与动作 memo 落库实测（回报证据只在库内）：
  run `run:webhook-echo:webhook:test-ping:zcode-test-1` done、
  memo `action:run:...:save` done（2026-12-20，本机 gateway）；
- 归属会话与 hook 会话转录 0 行实测（sessions.read，2026-12-20）；
- webhook payload 形参未使用：
  [来源: 仓库:src/orchestration/triggers/triggers.cr:95-107]（仓库外探针实证，2026-12-20）；
- `message.send` 通道解析与 `no_adapter` fail-closed：
  [来源: 仓库:src/tools/executor.cr:207-208]；tui 出站 send：
  [来源: 仓库:src/channels/tui/bridge.cr:38]；KNOWN_TOOLS 白名单：
  [来源: 仓库:src/orchestration/dsl/dsl.cr:158]；
- 环境：macOS，worktree 自 origin/main（fb11e21）；本机 gateway（127.0.0.1:18790）
  可复现全部证据。

## 7. 裁决记录

（待定稿：Q1–Q6 各项取舍与理由、Tracking issue 裁决评论链接、排期落点由 Maintainer 回填。）
