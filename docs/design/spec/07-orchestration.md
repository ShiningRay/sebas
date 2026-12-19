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
| `trigger` | 是 | 统一触发模型：`cron` / `webhook` / `event` / `account` |
| `condition` | 否 | 声明式谓词（v1 不做图灵完备） |
| `actions` | 是 | 工具调用序列（含内置工具） |
| `batch` | 否 | 会话批处理策略（§5.5 会话输入调度） |
| `agent` | 否 | 执行身份，缺省 `main`；见下方派生规则 |

**执行身份 `agent`（M9.6 契约，实现 #737–#740）**：workflow 可选声明 `agent`，run 的 `ctx_session`
由 `Engine#ctx_session_for` 单点派生——`agent:<owner>:engine:orchestration`，未声明落
`agent:main:engine:orchestration`；cron / webhook / event / account 四条触发路径同派生，
webhook 的 hook 会话键为 `agent:<owner>:hooks:webhook:<name>`（五段形状不变）。未知 agent
在装载期由 `Validator` 整条拒绝（fail-closed），不静默落回 `main`；工具面按该 agent 自己的
`agents.<id>.tools.allow` 裁剪，workflow 声明不扩权。契约见
[workflow-exec-agent.md](../proposals/workflow-exec-agent.md)。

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
```

> 注（M4x-Comm-WP3 #187）：`subagent.ask`（跨 agent 求助并取结果）已自 `KNOWN_TOOLS`
> 白名单移除——校验期即报 `unknown tool`，不再存在「白名单有、执行无」的运行期失败路径。
> 「LLM 求助并取结果」类编排原语待后续 WP 设计（fork/join 是并行/汇聚原语，不是求助原语），
> 示例已改用既有原语表达；`label.apply` 为预留形态（同不在白名单）。

外部 webhook 触发示例：`POST /hooks/wake`、`POST /hooks/<name>`（带鉴权；OpenClaw §8 inbound webhooks 同构）。

### 7.7 工具错误契约（M10-WP1 #829）

`ToolResult`（src/tools/registry.cr）保留 `ok / output / error / digest` 四字段，新增
结构化错误面 `code / category / retry_after`，为无人值守恢复（M10-WP2 起的恢复裁决）
提供确定性输入。契约正文见 [proposals/unattended-recovery.md §4](../proposals/unattended-recovery.md)。

**category 闭集**（`Tools::ErrorCategory`，机器可读名为小写 snake_case）：

| category | 含义 | 自动恢复资格 |
|---|---|---|
| `transient` | 限流、临时不可用、明确未产生未知效应的传输失败 | 还须满足 replay、幂等和预算条件 |
| `permanent` | 参数、权限、业务规则或确定性拒绝 | 无 |
| `needs_user` | 凭据失效、缺少信息或需要用户选择 | 只进入 `waiting_user` |
| `outcome_unknown` | 请求可能已生效，但结果无法确认 | 只可 reconcile 或等待用户 |

**工厂契约**：

- `ToolResult.fail(message, code, category, retry_after = nil)`：结构化工厂，`code`
  稳定码必带；`retry_after` 仅 `transient` 语义有效，其余分类归一为 nil；
  `category` 允许 nil（有稳定码但恢复面不可判定，同样无自动恢复资格）。
- `ToolResult.error(message)`：兼容工厂保留，产出未分类错误（code/category nil）——
  未分类错误不具自动恢复资格，禁止从自由文本猜「应该安全」。
- `ToolResult.interrupted(message)`：兼容保留，error 文本仍带 `interrupted: ` 前缀
  （人类可读）；机器面映射为 `code="interrupted"` + `category=outcome_unknown`，
  消费者不再解析字符串前缀。
- `ToolResult.success` 与四参位置构造不变。

**task.end 稳定码**：编排引擎在动作失败路径（engine.cr）将 `task.end.error.code`
改传工具结果的稳定码（与 ToolResult 一致）；未分类工具错误保留 `action_failed`
兼容映射与审计语义。人类可读消息仍在 `error.message`，机器分类不进消息文本。

**稳定码清单**（闭集；新码须回写本节）：

| code | category | 语义与引入调用面 |
|---|---|---|
| `interrupted` | outcome_unknown | 中断残留短路（message.send 幂等键 intent 态 / hook deny 终态） |
| `unknown_tool` | permanent | 注册表无此工具（Executor） |
| `tool_hook_denied` | permanent | tool.call.before gate deny（Executor） |
| `preflight_denied` | permanent | 工具前置规则闸（Executor，M8.4-WP3） |
| `approval_required` | permanent | L3 无审批装配（Executor） |
| `approval_denied` | permanent | L3 审批拒绝（Executor） |
| `result_transform_denied` | permanent | tool.result.transform deny fail-closed（Executor） |
| `result_transform_failed` | （nil） | result.transform hook 异常：工具已执行完，恢复面不可判定 |
| `tool_crashed` | outcome_unknown（effectful）/ nil（只读） | 工具异常崩溃：effectful 中途崩溃=结果未知；只读工具无未知效应但瞬态/永久不可判定 |
| `invalid_args` | permanent | 缺参/参数非法（message.send、memory.*、file.write、skills.*、topic、fork、engine fork 校验、message_agent） |
| `no_adapter` | permanent | 渠道适配器未注册（Executor） |
| `scope_denied` | permanent | 跨会话/越权读取（session.read、session.topics、session.topic_read） |
| `not_configured` | permanent | 能力未装配（skills 库根缺省） |
| `path_invalid` | permanent | 文件路径语法/解析/链接层逃逸（file.write 写前守卫） |
| `io_error` | outcome_unknown | 写面失败：可能已部分落盘或批量/计数部分生效（file.write、skills.view 计数、skills.manage 批量） |
| `not_found` | permanent | 目标不存在且确定性（skills.view） |
| `manage_rejected` | permanent | skills 管理确定性拒绝（locked/未知 op 等 ManageError） |
| `internal_error` | （nil） | 只读工具内部失败，瞬态/永久不可判定（skills.list） |
| `topic_not_found` | permanent | 会话无此话题段（session.topic_read） |
| `fork_dispatch_failed` | outcome_unknown（fork 工具）/ nil（engine fork 动作） | 派发中途失败：fork 工具路径残留未收口=结果未知；engine 路径 close_dispersed_fork 已确定性收口（子任务终态+memo 不留 running），恢复面不可判定 |
| `join_unknown_fork` | permanent | join 引用未知 fork_id（engine） |
| `run_cancelled` | permanent | 协作式取消收口（engine） |
| `run_lease_lost` | outcome_unknown | 恢复租约被接管，本执行者视角结果未知（engine） |
| `action_previously_failed` | permanent | memo failed 终态，恢复拒绝重试（engine） |
| `action_claim_lost` | outcome_unknown | 执行权认领失败（interrupted 残留或并发持有者）（engine） |
| `command_denied` | permanent | command.exec 双闸拒绝：禁用/策略/白名单（command.exec） |
| `command_busy` | transient | 并发闸超限（可稍后重试） |
| `invalid_cwd` | permanent | cwd 解析失败（command.exec） |
| `command_spawn_failed` | （nil） | 进程未启动=无效应，但资源瞬态/命令缺失不可判定 |
| `unknown_agent` | permanent | message_agent 目标不存在 |
| `loop_guard_exceeded` | permanent | max_hops 防环拒发（不投递） |
| `delivery_rejected` | permanent | admission 拒投：消息未入队的确定性拒绝 |
| web 短码 | 见映射 | `timeout / transport_error / resolve_failed / tls_failed / provider_unavailable / rate_limited` → transient；`invalid_argument / invalid_url / blocked_address / blocked_redirect / host_blocked / unsupported_content_type / empty_extraction / provider_configuration_error` → permanent（Web.category_for） |

**兼容保留（未分类，范围外调用面）**：`mcp/`（bridge/result_mapper、ipc_executor）、
`platform/cli`（gateway_mcp_face、mcp.cr）、`plugins/tool.cr`、`executor.cr` 的适配器
失败透传（渠道侧效应状态工具层不可判定）——均保持 `ToolResult.error` 未分类形态，
无自动恢复资格，后续按渠道/插件层归属另建卡分类。

**调用点盘点**（M10-WP1 交付，`grep "ToolResult\.error(\|ToolResult\.interrupted(\|ToolResult\.new(" src/`，共 85 处）：

| 调用面 | 处数 | 迁移口径 |
|---|---|---|
| src/tools/executor.cr | 18 | 结构化迁移（unknown_tool / tool_hook_denied / preflight_denied / L3 双结果 / transform 双态 / 崩溃分类×2 / interrupted×3 / invalid_args×3 / no_adapter / scope_denied）；适配器失败透传 1 处兼容保留 |
| src/tools/file_write.cr | 6 | 写前守卫 permanent，写失败 outcome_unknown |
| src/tools/skills_tools.cr | 14 | 校验/未配置 permanent；批量与计数失败 outcome_unknown；只读列表失败无分类 |
| src/tools/topic_tools.cr | 7 | scope_denied / invalid_args / topic_not_found，全 permanent |
| src/tools/fork_tool.cr | 5 | 校验 permanent；派发失败 outcome_unknown |
| src/tools/command/command_tool.cr | 5 | 双闸 permanent；并发闸 transient；spawn 失败无分类 |
| src/tools/web/web_fetch_tool.cr + web_search_tool.cr | 4 | 既有短码原样入 code，按 Web.category_for 映射；错误文本不变 |
| src/orchestration/engine.cr | 8 | 见稳定码清单 engine 行；task.end 改稳定码 |
| src/orchestration/collaboration/collaboration.cr | 4 | invalid_args / unknown_agent / loop_guard / delivery_rejected，全 permanent |
| src/mcp/、src/platform/cli/、src/plugins/ | 13 | 范围外兼容保留（未分类） |
| src/tools/web/search/provider.cr（注释） | 1 | 文档注释随迁移更新，非调用点 |

**隐式前缀/文本判断清退**：全部 `src/` 内对 `interrupted: ` 前缀的解析为 0（无既有
消费点）；唯一一处错误文本嗅探（Executor#hook_after 对 `includes?("crashed")` 的
异常终态判定）已改按结构化码 `tool_crashed` 判定。`src/agents/e2e_harness.cr` 对
`(provider error` 前缀的判断针对 LLM provider 错误文本，非 ToolResult 面，不在本包范围。

**序列化与脱敏**：code/category/retry_after 为闭集短码或数值，不含响应正文、secret
或完整敏感参数；hook 与日志面字段集不变（`tool.call.after` / `task.end` 契约键集
闭校验通过），仅在既有键上承载稳定码。
