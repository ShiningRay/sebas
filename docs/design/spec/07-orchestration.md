# design.md §7 编排引擎（硬需求②）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§6](06-session-memory.md) ｜ 下一节：[§8](08-multi-agent.md)

## 7. 编排引擎（硬需求②专章：用户可编排）

### 7.1 三段式原语

**触发 → 条件 → 动作** 是编排的唯一原语；cron、事件触发器、webhook 统一归入触发源：

```
TriggerEvent ──→ [条件求值] ──→ [动作序列执行（持久 Task）] ──→ 产出（发消息/写状态/审批）
   ↑
   ├─ cron 触发（At / Every / Cron 表达式三态，autobot A10）
   ├─ 消息事件（email/wecom/lark 消息到达，含账号维度过滤）
   ├─ 账号事件（连接断开/恢复、token 失效等生命周期信号）
   ├─ 审批回执（approval 结果回流）
   └─ webhook（外部系统 POST /hooks/<name>，带鉴权）
```

### 7.2 执行语义：效应三明治 + 持久 Task（Pi §2 采纳）

编排执行采用 Pi Durable 的**效应三明治**（明确拒绝事件溯源）：

1. **执行前**：意图先落库（Task 表 insert：workflow_id、参数、phase=0）——写完即崩，重启后看到已验证输入、尚未运行的操作，直接接着运行。
2. **执行中**：每个动作一个 phase，phase 尾 commit checkpoint；崩溃后从**最后一个 checkpoint** 续跑（重放单位 = phase，不是事件流）。
3. **执行后**：结果落库，三明治完成，中间态可弃（留审计 trace）。

**任务树**：编排 run 是 Task 树（run → 动作节点 → 工具调用），subagent 动作是**被拥有的子任务**（Pi ownership 模式：崩溃重跑经 ownerTaskId 找回同一个子任务）。

### 7.3 幂等三件套（全采纳，Pi §4）

| 层 | 机制 | 本平台落地 |
|---|---|---|
| 提交级 | `requestId` exactly-once，建议直接用入站事件 ID | 触发事件 ID 即 requestId；重复投递（企微重试 3 次、飞书超时重推、webhook 重试）返回原结果不重跑 |
| 工具级 | `replay: "safe"` 显式二分；**未标注一律不重跑**，模型收到 interrupted 自行决策 | 工具注册表类型级字段；只读/整文件写入标 safe |
| 决策级 | memo first-write-wins | 审批结论、条件求值结果存 memo，崩溃重跑读到已存答案不再重复决策 |

**发消息类工具必须带幂等键**（Pi 笔记推论 §7.5 关键风险点）：`send:${account_id}:${msg_uuid}`——否则崩溃恢复会**重复发信**。类比 Pi 官方支付示例 `payment-${task.id}`。

**运行回执幂等键**（M11.4）：`report:${trigger.event_id}:${status}`——同一事件同一终态至多发出一封回执；
重放、恢复重跑或收口重扫命中同键（或判定 Run 的账本已有 `report.*` 事件）即不再发送；恢复谱系按原事件
共用作用域，详见 §7.6 与 [workflow-report-channel.md](../proposals/workflow-report-channel.md) §11。

**崩溃循环防护**：`restartLimit`（默认 5）——确定性崩溃（如内存耗尽）导致 resume-再崩循环时，连续被打断 5 次的任务**终止而非再跑**，错误上报（Pi §4）。

### 7.4 任务 lease、回收与预算（旁证 §一.1 六坑迁移）

- **lease + 过期回收**：动作任务带租约与超时，超时未心跳即回收重派或标记失败（旁证：队列型机制「任务须 lease+过期回收」最值得抄进编排内核；autobot 教训 B8：无上限无回收的 subagent 是放大器）。
- **预算**：每 workflow / 每 agent 可配 token 花费上限（`pi.usage` 式逐 provider/model/工具记账，Pi §6）；超限熔断并告警（旁证坑 5：token 花费须聚合）。
- **append-only 事件账本**：触发、条件求值、动作执行、审批全记入不可变账本（SQLite append-only 表），供审计与 runs 回放（旁证：vibey-engine append-only 账本）。

### 7.5 人工审批节点

- approval 动作节点：`pending → approved / denied / timeout`。
- **超时即拒（fail-closed）**：默认 300s（Hermes §6 层 2）。
- **无人值守默认 deny**：由 cron / webhook / 事件触发（无人可答场景）的 workflow 中，危险动作默认拒绝（Hermes：`cron_mode`/`unattended_mode` 三键默认 deny）。
- **审批模式**（借鉴 Hermes）：`smart`（辅助 LLM 评风险）/ `manual` / `off`，默认 manual 起步。
- **hardline blocklist**（不可 override 的地板）：`rm -rf /` 及变体、fork bomb、mkfs 活动根、Windows `Format-Volume`/`rd /s /q C:\`、`Restart/Stop-Computer` 等——在一切模式之上仍拒绝。
- 审批通道：管理面（TUI/HTTP）+ 绑定的消息渠道（审批卡）双通道；**看不全的命令只给 Deny 选项**（Hermes 细节级借鉴：绝不让人批准被截断的命令）。

### 7.6 Workflow 字段、执行身份与 DSL 示例（YAML）

**workflow 字段**：

| 字段 | 必填 | 说明 |
|---|---|---|
| `id` | 是 | 唯一标识；错误定位用 `workflow.<id>` |
| `description` | 否 | 人类可读说明 |
| `enabled` | 否 | 缺省 `true`；`false` 时不装载触发器 |
| `trigger` | 是 | 统一触发模型：`cron` / `webhook` / `event` / `account`；`webhook` 可选子段 `security`（闭集 `mode: none|hmac` 缺省 `none`、`timestamp_tolerance_seconds` 仅 hmac 1..3600 缺省 300、`rate_limit.rps` 正有限数缺省 5.0 / `burst` 整数 ≥1 缺省 10；未知键、错误类型、越界/非正数、非 webhook 声明与 `mode:none` 显式容差均在装载/写命令/重载同路径拒绝并定位 `workflow.<id>.trigger.security.<field>`） |
| `condition` | 否 | 声明式谓词（v1 不做图灵完备） |
| `actions` | 是 | 工具调用序列（含内置工具） |
| `batch` | 否 | 会话批处理策略（§5.5 会话输入调度） |
| `agent` | 否 | 执行身份；非 solo 缺省 `main`，solo 恒归唯一 agent，见下方派生规则与 [§3.5](03-core-concepts.md) |
| `recovery` | 否 | 安全动作自动恢复（M10，[unattended-recovery.md](../proposals/unattended-recovery.md) §7）：`enabled`（缺省 `true`，`false` 显式禁用）/ `max_attempts`（缺省 3，含原 Run 的总 Attempt 预算）/ `deadline_seconds`（可选，跨层共享最终 deadline 秒数）。缺省口径 Q7=C——只有 `replay: safe` 动作的结构化 transient 错误自动恢复；未标注动作、未分类错误与未启用配置行为不变 |
| `compaction` | 否 | 顶层 `compaction.seal_on_run_end`（M11.7，[compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md) §4.6）：布尔，缺省 `true`；键闭集 `{seal_on_run_end}`，非 mapping / 非布尔 / 未知键装载期拒绝（disabled workflow 不校验）；`false` 时 run 起始不登记、终态不封口 |
| `report` | 否 | 运行终态回执（M11.4，[workflow-report-channel.md](../proposals/workflow-report-channel.md) §4.1/§4.3）：`on` / `channel` / `account` / `peer` / `template`；缺省无 `report` 块行为不变 |

**恢复预算 `recovery`（M10 契约，实现 #831）**：workflow 可选声明恢复预算与禁用开关。动作失败时
Engine 在失败审计（memo / fail / ledger / task.end）落定后按 §8 顺序建恢复记录，到期扫描经原子
claim 派发安全 Attempt（复用 replay run id、`replay_of`、`tasks.parent_id`、原 trigger scope 与
幂等键）；effectful 动作缺稳定幂等键或含 fork/join 编排原语时不自动重放（fail-closed 转
`needs_attention`）；手工 `runs.replay` 与自动恢复共用同一原子 claim，同一恢复记录只有一个执行者。

workflow 可选声明 `recovery.deadline_seconds` 作为跨层共享最终 deadline（M10 §7）：Provider / Action /
Intent/Checkpoint 各层预算共同服从该 deadline，`retry_after` 可延后本次唤醒但不得越过；到期后不再
安排新等待或新 Attempt，预算不能通过切换 Run id 重置。失败恢复 payload 携带 `deadline_at`
（`Replan.deadline_at`，失败时刻 + `deadline_seconds`），供恢复建议与可观测面展示剩余窗口。

**受控重计划（M10 契约 §12，实现 #834）**：进入 `waiting_user` 且装配 provider 时，`RecoveryDispatcher`
生成结构化「失败解释 + 重计划建议」：输入只含脱敏错误、允许的 checkpoint 摘要、工具元数据、剩余预算
与共享 deadline；模型只产出建议，retry / reconcile 与预算的裁决权仍归 §6 纯函数。建议经确定性三值闸
`Replan.gate`——仅含既有安全动作 `auto_ok`；新增动作（无论 safe / effectful）或既有动作改 effectful
语义 `needs_confirmation`，不得静默应用；建议重试已判 `outcome_unknown` 副作用 `rejected`。
工具白名单、审批、hardline、执行身份和幂等键均不可由模型修改（`Replan::FORBIDDEN_KEYS` 在解析层剥除）。
建议与闸结论落账本 `recovery.replan`（gate / explanation / actions）；provider 生成失败只降级跳过，
不阻塞恢复派发。

**恢复可观测性（M10 契约 §13，实现 #829–#835）**：恢复全链账本锚定原 Run 身份，事件 kind 闭集——
创建/裁决 `recovery.created` / `recovery.decision`（verdict + delay）、派发 `recovery.attempt_started` /
`recovery.watch`（在途 watch 不双发）、事实刷新 `recovery.failure_refreshed`（Attempt 失败回挂原 Run，
调度权归扫描期谱系对账）、迁移 `recovery.wait_user` / `recovery.needs_attention`（reason 闭集：
budget_exhausted / deadline_risk / verdict_fail / unreconciled_failure 等）、对账 `recovery.reconciled`、
重计划 `recovery.replan`、用户操作 `recovery.resumed` / `recovery.retry_requested` / 终态（skip/cancel
经写命令审计）、终局 `recovery.resolved`；通知 `recovery.notify`（载荷键闭集 reason / recovery_id /
message，message=原因词本身）；手工派发 `recovery.user_dispatch`。记录完成后 payload 清空，单读
`run_recovery` 不可见，终局以 `recovery.resolved` 账本锚定。日志与通知均不记录 secret 或完整敏感响应：
通知只携带闭集原因词、投影走脱敏白名单（§9.2）、LLM 输入只含错误码与工具元数据（§12）。

**运行回执 `report` 与恢复时序（M11.4，实现 #964–#966，文档回写 #967）**：workflow 可选声明 `report` 块
（`on` 闭集 `done / failed / stopped`，缺省 `[failed, stopped]`；`channel` / `account` / `peer` /
`template` 装载期 fail-closed 校验），run 终态落定后按 `${...}` 七变量模板渲染并经内部
`message.send` 投递一封回执，幂等键 `report:${trigger.event_id}:${status}`，账本记
`report.requested` / `report.sent` / `report.failed`；投递失败不重试、不改 run 终态。
模板只替换七个变量 `${workflow.id}` / `${run.id}` / `${run.status}` / `${run.failed_action}` /
`${run.error}` / `${trigger.event_id}` / `${trigger.source}`，未命中的 `${...}` 原样保留；
`run.failed_action` / `run.error` 只在 `failed` 时有值，`run.error` 与失败审计同源并截断至 500 字符——
其内容来自工具错误串（插件工具错误串不受控），模板作者自行决定是否输出。
恢复谱系（按原 Run 判定）存在活动恢复记录（`retry_wait` / `waiting_user` / `reconciling` /
`needs_attention` 或租约态 `claimed`）时终态一律暂缓回执：Attempt `done` 收口时先以 `done`
回执再 `complete_run_recovery`（投递失败不阻塞收口）；用户 `skip` / `cancel` 收口按谱系最近 Run
终态回执（`stopped` → `stopped`，其余 → `failed`，失败事实取恢复记录 payload 的 `action_id`
与该失败 Run 的 `tasks.result`）；`needs_attention` / `waiting_user` 期间不出回执（通知归
unattended-recovery）；手工 `runs.replay` 与自动恢复同谱系、同判定。
可装载示例见 [examples/workflows/report-on-failure.yaml](../../../examples/workflows/report-on-failure.yaml)。

**执行身份 `agent`（M9.6 契约，实现 #737–#740）**：workflow 可选声明 `agent`，非 solo 下 run 的
`ctx_session` 由 `Engine#ctx_session_for` 单点派生为 `agent:<owner>:engine:orchestration`
（`workflow.agent` 去空白非空优先，否则 `main`）；cron / webhook / event / account 四条触发路径
同派生，webhook hook 会话键为 `agent:<owner>:hooks:webhook:<name>`（五段形状不变）。未知 agent
在装载期由 `Validator` 整条拒绝（fail-closed），不静默改投。契约见
[workflow-exec-agent.md](../proposals/workflow-exec-agent.md)。

- **solo 归属**：`mode: solo` 下新 run 的 `ctx_session` 恒为 `agent:<solo_agent>:engine:orchestration`
  （即使热切换前注册的旧 workflow 对象仍带别的 `agent`）；未声明或空白 `workflow.agent` 同派生，
  `agent` 指向其他 id 的 workflow 文件装载/写校验报错。
  webhook hook 会话键为 `agent:<solo_agent>:hooks:webhook:<name>`；MCP 分支查 agent、run 起始
  lifecycle 登记与终态封口的 `RunEndCompaction.agent_id` / 压缩设置解析都取同一唯一 agent，不落字面量 `main`。
- **显式会话与历史恢复**：非 solo 下显式 `ctx_session`、payload session 与 admission 冻结会话键
  原样优先；solo 下 workflow 的 `start` / `run_sync` / `replay` / `resume_interrupted` 均经
  `RunSession.lock_owner` 将 agent 段锁到唯一 agent（保留其余段），已 admission 聊天批次仍按冻结调度键收口。
- 普通工具动作经 `ToolContext(ctx_session, ...)` 继承该会话；workflow 声明不扩权，MCP 工具仍按该
  agent 的 `tools.allow` 精确名单校验，其余动作沿用 Executor 的审批、hook、台账与预算边界。

**run 会话登记与终态封口（M11.7，实现 #1213）**：无人值守 run 在起始（`Engine#start` /
`#replay` 的 run 行落库后、`#resume_interrupted` 续跑段开头）按适用判定对本次 `ctx_session`
登记归属会话并开段（适用判定四条件：workflow 未关闭、该 workflow agent 的 compaction `enabled`、
触发类型属 `cron/event/webhook/account`、`ctx_session` 为内部归属会话或 hook 会话键；显式对话会话键不登记）；
`Engine#emit_run_terminal` 在回执评估之后调用第二个封口挂接方 `on_run_terminal_seal`（异常隔离只 warn，不改
run 终态/账本/回执），经 `Sessions::Compaction::RunTerminalSealer` 按快照锚点封口（无 open 段返回、空段跳过、
低于该 agent 的 `min_tokens` 无摘要直封、否则经共用封口出摘要；锚点取快照最后一条原文 id；同步执行、不重试）。
登记副作用是归属会话稳定出现在 `sessions.list`（`agent_id` = workflow agent、`kind=user`）；hook 准入
`handle_hook_submission` 按非 solo 的 `workflow.agent`（缺省 `main`）或 solo 的唯一 agent 取归属，压缩配置与 provider 指向同一 agent。默认开启属行为变更：
关闭用 workflow 的 `compaction.seal_on_run_end: false` 或该 agent compaction `enabled: false`。规则与失败语义见
[spec/06](06-session-memory.md) §6.1.1 及契约 [compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md)。

```yaml
workflows:
  - id: inbox-triage
    description: "工作邮箱收件分流摘要"
    enabled: true
    trigger:
      type: event                          # 统一触发模型
      source: email.work-outlook.message.received
    condition:                             # 声明式谓词（v1 不做图灵完备）
      all:
        - from_matches: "*.notify@github.com"
        - subject_contains: "PR merged"
    actions:
      - id: record
        tool: memory.save                  # 动作 = 工具调用（含内置工具）
        args:
          content: "PR merged: ${trigger.subject}"
        replay: safe                       # 幂等，可安全重跑
      - id: notify
        tool: message.send
        args:
          channel: lark
          account: feishu-main             # 显式指定出站账号
          peer: "oc_review_group"
          content: "${trigger.subject}"
        idempotency_key: "notify:${trigger.event_id}"   # 发信幂等键
      - id: archive
        tool: label.apply
        args: { mailbox: work-outlook, label: processed }

  - id: weekly-report
    agent: scribe                          # 执行身份（可选；缺省 main）——工具面按 scribe 的 allow 裁剪
    trigger:
      type: cron
      schedule: "0 9 * * 1-5"              # 工作日 9 点（cron 三态之表达式态，A10）
    actions:
      - id: gather
        tool: memory.search
        args: { query: "工作邮箱 本周要点", budget_tokens: 20000 }
      - id: send
        tool: message.send
        args:
          channel: wecom
          account: company-a
          peer: "userid_of_me"
          content: "${gather.result}"
        idempotency_key: "weekly:${trigger.scheduled_at}"
        approval:                          # 人工审批节点
          mode: manual
          timeout_seconds: 3600            # 超时即拒（fail-closed）

  - id: nightly-sync
    description: "夜间同步失败回报"
    trigger:
      type: cron
      schedule: "0 2 * * *"              # 每日 2 点
    actions:
      - id: sync
        tool: memory.save
        args: { content: "nightly sync" }
        replay: safe
    report:                              # 运行终态回执（§7.6 说明段）
      on: [failed, stopped]              # 闭集 done / failed / stopped；缺省 [failed, stopped]
      channel: email
      account: personal-mailbox
      peer: "ops@example.com"
      template: |
        workflow ${workflow.id} ${run.status}（run ${run.id}）
        失败动作：${run.failed_action}：${run.error}
```

> 注（M4x-Comm-WP3 #187）：`subagent.ask`（跨 agent 求助并取结果）已自 `KNOWN_TOOLS`
> 白名单移除——校验期即报 `unknown tool`，不再存在「白名单有、执行无」的运行期失败路径。
> 「LLM 求助并取结果」类编排原语待后续 WP 设计（fork/join 是并行/汇聚原语，不是求助原语），
> 示例已改用既有原语表达；`label.apply` 为预留形态（同不在白名单）。

外部 webhook 触发示例：`POST /hooks/wake`、`POST /hooks/<name>`（带鉴权；OpenClaw §8 inbound webhooks 同构）。

**Webhook `trigger.security` 与 per-hook secret（M12.2-WP1 #1026，契约 §4.1/§4.2）**：
`security` 是 webhook trigger 的可选子段，与 `type`/`source` 同层；省略时与既有全局 Bearer 行为逐项一致。

```yaml
trigger:
  type: webhook
  source: github
  security:                      # 全段可省；非 webhook trigger 声明即装载失败
    mode: hmac                   # none | hmac，缺省 none
    timestamp_tolerance_seconds: 300  # 仅 hmac 合法，1..3600，缺省 300
    rate_limit:                  # 可省；声明即启用，缺省 5 rps / 10 burst
      rps: 5                     # 正有限数（> 0）
      burst: 10                  # 整数 >= 1
```

- 闭集与校验：`security` 只允许 `mode` / `timestamp_tolerance_seconds` / `rate_limit`，`rate_limit` 只允许
  `rps` / `burst`；未知键、错误类型、`timestamp_tolerance_seconds` 非整数/越界、`mode: none` 显式声明
  容差、非正/非有限 `rps`、非整数/< 1 的 `burst` 均在解析/校验期拒绝，错误定位
  `workflow.<id>.trigger.security.<field>`；`enabled: false` 的 workflow 不注册触发器且保持既有装载语义。
- 解析与生效路径：`DSL::Parser.parse_trigger` 解析为 `TriggerSecurity`（`mode` / `timestamp_tolerance_seconds` /
  `rate_limit`，`Trigger` 第四字段默认 nil 保持旧三参构造兼容）；`Validator.validate` 纯函数校验；
  装载扫描、workflow 写命令与热重载共用同一路径。`security` 存在时启用 per-hook 限流（默认 5/10），
  无 `security` 的 hook 不建桶。
- per-hook secret 只存 vault 命名空间 `hooks/<name>/secret`（`<name>` 为 `trigger.source` 原文，允许 `/`；
  vault 键为扁平字符串），不进入 workflow 配置、日志或回执；缺失 secret 不阻止装载，WP2 运行期按
  fail-closed 处理。CLI：`sebas hooks secret set|delete|rotate <name>` 只从 stdin 读一行 secret
  （空/纯空白拒绝），不接受 argv 传 secret、不回显、不依赖 gateway；`set` 新建且已存在失败提示 rotate，
  `delete` 幂等，`rotate` 要求条目存在并即时覆盖（无宽限窗）。

**Webhook HMAC 验签与防重放（M12.2-WP2 #1027，契约 §4.3/§4.4/§4.7）**：

- 鉴权分流：`/hooks/<name>` 每请求从当前已注册 workflow 取一次 policy 快照（不读启动快照）。
  `mode: hmac` 不查全局 `Authorization`，也不要求 gateway 配置全局管理 token；`mode: none`、
  无 `security` 与未知 hook 仍走原全局 Bearer 闸。策略随 workflow 装载/写命令/热重载在下一请求生效；
  非法 `security` 重载被拒且旧注册保留。
- 签名头：`X-Sebas-Timestamp: <ASCII 十进制 Unix 秒>`（拒绝符号/空白/非数字/越界数字）与
  `X-Sebas-Signature: sha256=<64 位小写 hex>`；签名串为
  `<timestamp 原文> + "." + <原始请求体字节>` 的 HMAC-SHA256（不解析/重序列化 JSON）。
- 顺序与闭集：头缺失/形态非法 → 401；1 MiB 限读超限 → 413；时间窗（过去/未来同窗，边界相等通过，
  容差取本次 policy 的 `timestamp_tolerance_seconds`，缺省 300、范围 1..3600）或签名不等或 vault
  secret 不可用 → 401 `{"error":"unauthorized"}`（不区分失败原因、不进入 admission）；验签通过后
  hmac 缺或空白 `Idempotency-Key` → 400 `{"error":"idempotency key required"}`（不进入 admission）；
  带 key 的正常/重放请求沿用既有 admission 与 event_id 去重（同 key → 202 duplicate）。
- 常量时间比较：对期望 `sha256=<hex>` 用 `Crypto::Subtle.constant_time_compare`，签名长度不等也先走
  同一比较路径再判长度；失败原因仅进审计日志，不进入 401 body。
- 当前 secret：每次验签经 vault `reload!` + `get`（锁内串行，`Vault#current` / `HookSecretStore#current`）
  读取盘上当前值，不用启动时内存快照；`rotate` 成功后旧 secret 下一次请求即 401、新 secret 下一次即生效，
  无需重启 gateway；secret 缺失或读取失败 fail-closed 401，审计 reason 为 `secret_unavailable`。
- 审计：hmac 拒绝记一条 `sebas.gateway` `Log.warn` 的 `audit: hook ingress rejected hook=<name>
  reason=<code> status=<401|400|413>`，只含 hook 名、reason 码与状态码，不落请求体、签名、时间戳原值、
  secret 或 `Authorization`。

**Webhook 鉴权顺序与响应闭集（M12.2-WP2/WP3，契约 §4.3/§4.5/§4.6）**：

| 阶段/情形 | `mode: hmac` | `mode: none` / 无 `security`（legacy） | 进入 admission |
|---|---|---|---|
| 头形态与凭据 | 忽略 `Authorization`；缺/畸形 `X-Sebas-Timestamp` 或 `X-Sebas-Signature` → 401 | 只认全局 `Authorization: Bearer <token>`；token 未配或不等 → 401；未知 hook 也先过此闸 | 否 |
| 1 MiB 限读 | 头形态通过后读原始请求体；超限 → 413 `payload too large` | Bearer 通过后读体；超限 → 413 `payload too large` | 否 |
| 时间窗/签名/secret | 双向容差边界相等通过；越窗、签名不符或 secret 缺失/读取失败 → 401 `unauthorized`（不区分原因） | 不适用 | 否 |
| Idempotency-Key | 缺或仅空白 → 400 `idempotency key required`；带 key 沿用 `webhook:<name>:<key>` | 缺省随机 event_id，不强制（既有） | 否 |
| per-hook 限流 | `security` 存在即建桶；无令牌 → 429 `rate limited`（`retryable:true`） | `security: none` 同一桶；无 `security` 不建桶、不新增 429 | 否 |
| 未知 hook / 容量满 | 未知 hook 走 legacy Bearer，通过后 404 `unknown hook`；容量满 → 429 `capacity exceeded` | 同左（既有） | 否 |
| 成功 / 同 key 重放 | 202 accepted；同 key → 202 duplicate（既有 event_id/去重） | 同左（既有） | 是 |

HMAC workflow 示例（占位、无 secret；可装载文件见
[examples/workflows/webhook-hmac.yaml](../../../examples/workflows/webhook-hmac.yaml)）：

```yaml
id: github-hmac
trigger:
  type: webhook
  source: github
  security:
    mode: hmac
    timestamp_tolerance_seconds: 300
    rate_limit: { rps: 5.0, burst: 10 }
actions:
  - id: record
    tool: memory.save
    args: { key: "github:${trigger.event_id}", body: "webhook event" }
```

secret 只经 `sebas hooks secret set github` 从 stdin 写入 vault `hooks/github/secret`，不写入 workflow 配置或日志。

**Webhook per-hook 限流、暴露告警与指标（M12.2-WP3 #1028，契约 §4.5–§4.7）**：

- `security` 存在（mode none 或 hmac）即为该 hook 建独立 token bucket（`Channels::Common::RateLimiter`
  口径：容量 `burst`、每秒回填 `rps`，缺省 5.0/10，非阻塞）；检查点位于鉴权（及 hmac 的
  Idempotency-Key 检查）通过后、admission 前，未鉴权/缺 key/超限体不消耗令牌；超限回 429
  `{"error":"rate limited","retryable":true}` 且不进入 admission；`mode: none` 保留 401→413 顺序后
  限流；无 `security` 的 hook 不建桶、不新增 429；重载按新策略重建桶（旧桶清零）并保留计数器。
- 非回环 HTTP bind（`127.0.0.0/8`、`::1`、`localhost` 之外）且存在 effective mode=none 的已装载
  webhook 时，启动后与 workflow 重载后各记一条 `Log.warn`（含 bind、hook 数与名单），不阻断；
  回环或全 hmac 不告警。拒绝路径可观测为 `sebas.gateway` `audit:` warn（hmac 验签/越窗/缺 key/
  超限体/限流/容量满/secret 缺失及 mode none 的限流/超限体/容量满；无 security legacy 保持无新增
  审计），只含 hook/reason/status；另有只读命令 `metrics.hooks`（IPC 与 `/api/v1/metrics.hooks`，
  按 hook 返回 mode/rate_limit/八计数器；进程内、重启清零、查询无副作用；未装配 503）。
