# compaction 触发补全：接近上下文上限的动态压缩（Proposal）

> 状态：**accepted**（2026-12-20 定稿）；实现进度以期子卡 #979 为准。
> Tracking：[Proposal #951](https://github.com/ShiningRay/sebas/issues/951)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/951#issuecomment-7882222071)｜
> [研判 1](https://github.com/ShiningRay/sebas/issues/951#issuecomment-7879417326)。
> 关联：[#160](https://github.com/ShiningRay/sebas/issues/160) 闲置封口、
> [#424](https://github.com/ShiningRay/sebas/issues/424) LLMCompactor、
> [#449](https://github.com/ShiningRay/sebas/issues/449) TUI 运行指标、
> [topic-segment-compaction.md](topic-segment-compaction.md)（话题段模型与封口原语）、
> [tui-runtime-metrics.md](tui-runtime-metrics.md)（usage 归一化口径）、
> [agent-memory-layers.md](agent-memory-layers.md)（启动注入增大 system 消息）、
> [spec/06](../spec/06-session-memory.md) §6.1 / §6.1.1、
> [M11.6 WBS](../plan/wbs/m11-compaction-token-trigger.md)。
> 本文职责：定义活跃会话在 turn 边界按 token 阈值自动封口的判定、锚点、usage 校准、配置链、
> 与闲置封口的关系及验收口径。
> 修订记录：2026-12-20 初稿，按研判勾选项定稿并排入 M11 子期 M11.6
> （研判 Q1–Q4 取勾选项；§7 落卡号，§8 转裁决记录）。
> 2026-12-24 按 #980–#982 已合入实现回写 §11（M11.6-WP4 #983）。

## 1. 背景

#951 指出：spec §6.1 写明「compaction：接近上下文上限时压缩，summary 落在下一 turn 边界」，而实现里只有
闲置封口（`IdleSealer`）与 `/new` 手动封段两条触发。活跃长会话永不压缩，open 段原文按 `memory.window`
（默认 50 条）截尾，头部消息无声丢弃。

2026-12-20 Maintainer 在研判评论勾选 Q1–Q4 并指令「通过 #951 排 M11」。定稿前逐项对照 main，四处事实需要在
落地时补齐（§4.1、§4.3、§4.4 与 §8）：usage 只在装配了 TUI 指标出口时才拿得到；边界封口不能封到触发本 turn
的消息；计数截尾先于 token 阈值发生；估算函数已有三处同源实现。勾选项的结论不变。

## 2. 现状与差距（2026-12-20 main `d017450` 核实）

| 事实 | 位置 | 与契约的差距 |
|---|---|---|
| 触发只有两条：`IdleSealer` 30 s 周期扫描，open 段闲置 ≥ `idle_after`（默认 30m）且原文估算 ≥ `min_tokens`（默认 2000）即封口；`/new` 手动封段 | `src/sessions/compaction/idle_sealer.cr`、`src/platform/cli/gateway_commands.cr`（`seal_new_segment`） | 无按当前上下文 token 触发的路径 |
| `agent_turn` 每 turn 重建 history：`turn_history` → `TopicPrefix.build`；open 段原文取 `last(window)`，`window` 即 `memory.window`（默认 50） | `src/platform/cli/gateway.cr`、`src/platform/cli/gateway_topic.cr`、`src/platform/cli/topic_prefix.cr`、`src/platform/config/schema.cr`（`MemoryConfig`） | token 检查的落点；计数截尾先于 token 阈值（§4.2） |
| 进入 `agent_turn` 的两条路径（批次处理、协作投递）都先追加恰好一条 `user` 行 | `src/platform/cli/gateway.cr`、`src/platform/cli/gateway_collaboration.cr` | open 段末条即本 turn 的触发消息，封口须保留（§4.3） |
| token 估算三处同源：`IdleSealer.estimate_tokens`、`LLMCompactor.estimate_tokens`、`RequestMetrics.estimate_tokens`——CJK（ord ≥ 0x2E80）每字 1，其余每 4 字符 1 | `src/sessions/compaction/idle_sealer.cr`、`src/sessions/compaction/llm_compactor.cr`、`src/agents/request_metrics.cr` | 本包是第四处使用方，先抽公共入口（§4.1） |
| usage 归一化为 `Providers::Usage`，`total_input_tokens` 按 provider 口径在解析时算好（OpenAI 兼容取 prompt_tokens，Anthropic 自加 cache read / creation）；只有流式完成事件携带 | `src/providers/stream.cr`、`src/providers/http_stream.cr` | 真实输入 token 的唯一来源（§4.4） |
| `AgentRuntime#metrics_sink` 未装配时请求走非流式 `complete`，`Completion` 不带 usage；装配后 usage 只进 `llm.request.after` hook 与指标事件 | `src/agents/runtime.cr`（`build_metrics_tracker`、`consume_stream`） | 校准需要一个与 TUI 无关的 usage 出口（§4.4） |
| `Provider#stream` 有基类默认实现（调 `complete`，completed 事件不带 usage）；`HttpProvider` 覆写为真实流式 | `src/providers/stream.cr`（`StreamDefaults`）、`src/providers/http_stream.cr` | 改走流式路径对非 HTTP 厂商安全，只是拿不到 usage |
| 封口原语单事务：校验锚点在 [段首 − 1, 转写尾]、置 sealed、锚点后有新原文即开下一段并保持 active，否则 dormant；锚点越界抛 `StoreError` 整事务回滚 | `src/platform/store/topic_segment_store.cr`（`seal_topic_segment`、`validate_seal_anchor!`） | 保留末条的锚点封口直接可用（§4.3）；后到者由锚点校验挡住（§4.5） |
| 压缩协议：`CompactionRunner#run` → before（observe）→ compactor → commit 回调（唯一提交方）→ after；`LLMCompactor` 用 agent 绑定 provider，输入超 48000 字符保尾部，失败抛 `CompactionError` | `src/sessions/compaction/compactor.cr`、`src/sessions/compaction/llm_compactor.cr` | 闲置、`/new`、归档共用同一 runner / compactor，本包不新增第二套 |
| compaction 配置：`gateway.compaction.{idle, prefix_segments}` → `agents.<id>.compaction.*`，逐字段继承，loader 校验 | `src/platform/config/schema.cr`（`CompactionConfig`）、`src/platform/config/loader.cr`（`validate_compaction`）、`src/sessions/compaction/settings.cr` | 无 token 阈值与模型窗口配置（§4.6） |
| 工具轮在 turn 内追加消息（至多 8 轮），工具结果以 `role=tool` 落转写，中间的工具调用文本不落转写 | `src/agents/runtime.cr`（`run_rounds`） | 只有首轮请求的输入等于边界组装的前缀（§4.4）；turn 内增长不检查（§3） |
| 分身（`fork_child`）不建段 | `src/sessions/lifecycle/lifecycle.cr`（`touch`） | 不触发 |

## 3. 目标与非目标

目标：

- 活跃会话在 turn 边界按 token 阈值自动封口：摘要进段行，触发消息进新段，原文不改写。
- 有真实 usage 时用其校准估算，没有时按启发式判定。
- 与闲置封口、`/new` 共存，不重复落摘要，失败不阻塞 turn。

非目标：

- 分段压缩（超单窗口先切片再层级合并）与摘要版本化（Q4=A；spec §6.1.1 后续包）。
- turn 内（工具轮之间）的检查与中途封口：只查 turn 边界，turn 内增长由比例留出的余量吸收。
- 改 `memory.window` 的计数截尾语义，或「open 段超过 window 条即封口」的计数触发：计数截尾仍先于
  token 阈值发生（§8 评审要点 1），如需收口另案。
- usage 持久化：校准样本只存进程内，重启后回退纯启发式。
- 精确 tokenizer、按厂商拆分的估算、输出 token 预算。
- `ContextBuilder` / `SessionCompactor` 可插拔（#159）；`session.compact.*` hook payload 扩展；管理面新命令。

## 4. 设计

### 4.1 估算口径（Q1=C 的兜底）

- 抽公共入口 `Sessions::Compaction::TokenEstimate`（`src/sessions/compaction/token_estimate.cr`）：
  `estimate(text)` 与对消息 / 文本列表求和的两个方法，实现即现有启发式。`IdleSealer.estimate_tokens`、
  `LLMCompactor.estimate_tokens`、`RequestMetrics.estimate_tokens` 三个既有入口签名不变、改为委托——
  [agent-memory-layers.md](agent-memory-layers.md) §4.4 引用的 `IdleSealer#estimate_tokens` 继续有效。
- 估算基数 = 本 turn 首轮请求实际发送的消息：system 消息 + history（摘要列表消息 + open 段截尾原文），
  即 `agent_turn` 组装出的 `messages` 逐条 content 估算之和。按发送内容估，不按 open 段全部原文估。
- 不计入：插件经 `llm.request.before` 追加的 `system_append`（请求期才加入）、消息封装开销、输出预留——
  输出与工具轮的增长由比例留出的余量承担。

### 4.2 触发判定（Q3=A）

落点：`Gateway#agent_turn`，`messages` 组装完成之后、`AgentRuntime#run` 之前，同步执行。判定本体是纯函数
（输入：会话 kind、`messages`、open 段、open 段原文行、解析后的 token 配置、该会话的校准样本；输出：
封口锚点与待摘要原文，或不触发），gateway 侧只留一层薄封装。

全部满足才触发：

1. 会话 kind 不是 `fork_child`，且存在 open 段。
2. `token.enabled` 为真（§4.6）。
3. 校准后估算 ≥ 阈值：`calibrated = estimate × ratio_sample`，无样本时 `ratio_sample = 1`。
4. open 段至少两条原文，且可封部分（末条之前的全部 open 段原文）估算 ≥ `min_tokens`。`min_tokens` 沿用
   闲置封口的同一配置与继承链；这一条避免 system 消息与摘要列表撑大前缀时对碎小段反复封口。

每个 turn 边界至多触发一次：封口后不重新判定。封口后的前缀仍不低于阈值时（占体积的是 system 消息与
摘要列表，封口无法降低）记一条 warn，留待下一 turn 边界再判。

触发判定之前 history 已按 `memory.window` 截尾，被截掉的头部不计入估算。这是既有行为，本包不改（§8）。

### 4.3 锚点与封口

- 锚点 = open 段倒数第二条原文的 id。末条（触发本 turn 的消息）不进摘要：封口事务里锚点后有新原文，
  紧接开下一段（first = 锚点 + 1）承接，会话保持 active、不落 dormant。
- 摘要输入 = `[open.first_transcript_id, 锚点]` 的原文 content，按 id 升序。
- 执行路径与闲置封口是同一段代码：`CompactionRunner#run(compactor, session_key, transcript)`，commit
  回调内 `Lifecycle::Store#seal_segment(session_key, anchor, TopicSegmentSummary)`。闲置、token、`/new`
  三条带摘要的封口路径收敛到同一个封口过程（从 `IdleSealer#seal` 与 `seal_new_segment` 抽出），
  runner / compactor 仍由 `wire_compaction` 装配、热更新复用。
- 成功后同一 turn 内 `turn_history` 按新状态取数：摘要列表含新封的段，open 段只剩触发消息。
- 失败（压缩器抛 `CompactionError`、封口抛 `StoreError` 或其他异常）：warn 日志，段保持 open，本 turn 按
  未封口的前缀继续，即现状行为（[topic-segment-compaction.md](topic-segment-compaction.md) §10「失败不阻塞 turn」）。
- 压缩调用同步占用户等待时间，只在触发时发生，耗时上限由 provider 既有超时决定，不设独立的封口超时。
- 与 run 终态封口的衔接（M11.7）：无人值守 run 的终态封口由 `Engine#emit_run_terminal` 第二挂接方触发
  （`compaction-run-terminal-seal.md` §4.4），作为共用封口过程第四个调用方传小段阈值（`min_tokens`）并在低于
  阈值时无摘要直封；token 触发仍只管活跃 turn 边界，两条路径不互斥，靠共用封口过程的段 id 复核（`SealConflict`）
  与锚点校验兜底。

### 4.4 usage 校准（Q1=C）

- 样本来源：每 turn **首轮**请求完成时的 `Usage#total_input_tokens`。首轮输入就是 §4.1 的估算基数，真实值与
  估算值一一对应；工具轮与上限轮的输入含 turn 内追加的消息，不参与配对。
- 出口：`AgentRuntime` 新增 `on_usage` 回调（session_key、round、model、usage）。装配该回调或 `metrics_sink`
  任一时请求走流式路径；两者都未装配时保持现状（非流式 `complete`）。回调只读指标，异常不影响 turn。
- 配对：首轮 usage 到达时，用该 turn 边界记下的估算值算 `ratio = actual / estimate`，夹取到 `[0.5, 4.0]`，
  写入进程内按会话键的样本表，最近一次有效样本覆盖。
- 不采用（样本表不变）：请求失败或 provider 未回报 usage；首轮由备用模型接棒；估算值为 0。
- 使用：§4.2 条件 3。样本带 model，与该 agent 当前主模型不一致即按无样本处理。
- 不持久化：样本表随 gateway 进程存在，重启后为空，直到下一个有效样本。

### 4.5 与闲置封口、`/new` 的关系（Q3=A）

- 三条触发各管一段：token 触发管活跃会话，每个 turn 边界先查；闲置扫描管闲置会话；`/new` 管手动。
- 同时作用于同一会话只有一种情形：闲置扫描的压缩调用在途时来了新消息。先提交者封口成功；后到者的
  `seal_topic_segment` 读到的是新开的段，锚点早于段首，抛 `StoreError` 整事务回滚。后到者若是 token 路径，
  本 turn 随后取到的已是封口后的状态；若是闲置路径，按既有口径 warn、段保持 open。不重复落摘要，
  后到者不写 `compact.after`。
- 首版不加会话级「封口在途」互斥：上述情形只出现在闲置 30 分钟后的数秒窗口内，代价是一次多余的压缩调用；
  实测频繁再加。

### 4.6 配置链（Q2=A+C）

```yaml
gateway:
  compaction:
    idle: { enabled: true, idle_after: 30m, min_tokens: 2000 }
    prefix_segments: 3
    token:                         # 动态封口（M11.6）
      enabled: true
      ratio: 0.8                   # 阈值 = context_window × ratio
      context_window: 32000        # 未列入 models 的模型所用窗口
      models:
        <model>:                   # 键取 agents.<id>.model
          context_window: 200000
          threshold_tokens: 160000 # 可省；给了即覆盖 context_window × ratio
agents:
  <id>:
    compaction:
      token:                       # 定向覆盖，字段可空
        enabled: false
```

- 继承（逐字段，可空）：内置默认 → `gateway.compaction.token.<字段>` →
  `gateway.compaction.token.models.<agent.model>.{context_window, threshold_tokens}` →
  `agents.<id>.compaction.token.<字段>`。
- 阈值：显式 `threshold_tokens` 优先；否则 `context_window × ratio`，向下取整。
- 默认值：`enabled=true`、`ratio=0.8`、`context_window=32000`、`threshold_tokens` 未设，即阈值 25600。默认窗口
  取 `LLMCompactor` 既有的「主流 32k」假设（其输入上限按该窗口的一半标定）。
- 模型表的键取 agent 的主模型名；备用模型接棒的请求既不作样本，窗口也按主模型算。
- 校验（loader，先验后换）：`ratio` 为 (0, 1) 内的数；`context_window` / `threshold_tokens` 为正整数；
  `models` 的键非空。热更新后下一个 turn 用新值，每 turn 取 `Config::CURRENT` 快照。
- AMF：`compaction` 是 `AgentConfig` 的既有字段，经 M11.2 的映射单点自动获得该块，不另作规定。

### 4.7 兼容与迁移

- 无 schema 迁移：摘要落既有 `session_topic_segments`，校准样本不落库。
- 默认开启：升级后，活跃会话的前缀估算达到 25600 token 即在 turn 边界封口。关闭用
  `gateway.compaction.token.enabled: false`（全局）或 agent 级覆盖。
- 存量会话：下一个 turn 边界即按新规则判定，已 sealed 段不变。
- hook：`session.compact.before` / `after` 照常触发，payload 不变；触发原因写日志。
- 窗口小于 32k 的模型须配置真实窗口，否则阈值高于窗口、触发晚于溢出。

## 5. 契约变更清单

实现时由 Scribe 回写，同一 PR 或紧随的文档 PR 完成（proposal-lifecycle.md §3.3）：

| 位置 | 变更 |
|---|---|
| `spec/06-session-memory.md` §6.1 | compaction 一句补「活跃会话在 turn 边界按 token 阈值封口」，指向本契约 |
| `spec/06-session-memory.md` §6.1.1 | 闲置封口作业段之后补 token 触发段：判定、锚点、校准、配置链；「边界与未决」更新 |
| `spec/13-module-layout.md` | `token_estimate.cr`、共用封口过程与 usage 出口的落位 |
| `topic-segment-compaction.md` §2.2 | 生命周期图补 token 触发一条，指向本契约（不改既有定稿值） |
| `agent-memory-layers.md` §4.4 | 估算口径引用更新为 `TokenEstimate`，`IdleSealer#estimate_tokens` 仍为委托入口 |
| `CHANGELOG.md` | `[Unreleased]` 条目（含「默认开启、如何关闭、小窗口模型须配窗口」的提示） |

## 6. 验收口径

每条可在隔离实例复现（临时目录、脚本化写入、确定性压缩器桩或 `FakeProvider`）：

- E1 触发：`threshold_tokens` 与 `min_tokens` 调低后连续对话，可封部分 ≥ `min_tokens` 且前缀估算 ≥ 阈值时，
  下一个 turn 边界发生封口——`session_topic_segments` 新增一条 sealed（带摘要）与一条 open 段，
  open 段首条 id = 触发消息 id，会话保持 active。
- E2 保留触发消息：封口后该 turn 首轮请求的消息里，触发消息原文在 open 段部分，摘要列表含新段。
- E3 不触发：估算低于阈值、`enabled=false`、open 段只有一条、可封部分 < `min_tokens` 四种情形各自不封口、
  不调用压缩器，首轮消息与引入前一致（对照组）。
- E4 分身：`fork_child` 会话不触发。
- E5 失败不阻塞：压缩器失败（provider 报错、空摘要）时段保持 open，turn 正常完成，回复与未触发时一致，
  无 `session.compact.after`。
- E6 锚点竞态：闲置路径的压缩调用在途时注入新消息并命中 token 路径，只落一条摘要，段首尾相接无空洞。
- E7 每轮至多一次：system 消息配得极大使封口后前缀仍超阈值，本 turn 只封一次并记 warn。
- E8 配置继承：gateway → models → agent 逐字段覆盖的解析结果与预期一致；loader 对非法 `ratio` /
  `context_window` / `threshold_tokens` 报错并拒绝热更新。
- E9 校准：首轮 usage 为 3000、边界估算为 1000 时，下一 turn 按 ×3 校准后判定；比值 0.2 夹到 0.5、
  比值 10 夹到 4.0。
- E10 样本不采用：首轮失败、备用模型接棒、usage 缺失三种情形样本表不变。
- E11 usage 出口独立于 TUI：未装配 `metrics_sink` 时首轮 usage 仍到达 `on_usage`；两者都未装配时走
  非流式 `complete`（现状）。
- E12 工具轮不入样本：含 3 轮工具调用的 turn 只产生一个样本（首轮）。
- E13 热更新：改 `ratio` 后下一个 turn 用新阈值，无需重启。
- E14 既有路径回归：闲置封口、`/new`、归档封口的行为与引入前一致；三个旧估算入口返回值不变。
- E15 文档同步：§5 清单各项落地，`check_docs` FAIL=0。
- 对照组：`session.read` / `session.topics` / `session.topic_read`、`sessions.list` / `sessions.read` 不回归。

## 7. 工作包切片（M11.6）

2026-12-20 排入 M11 · v0.9.0 子期 M11.6（`[11, 0, n]` 至 `[11, 5, n]` 已占用），期子卡 #979；
WBS 见 [m11-compaction-token-trigger.md](../plan/wbs/m11-compaction-token-trigger.md)。

| 包 | 内容 | 估时 | 卡 |
|---|---|---|---|
| WP1 | 配置链与估算口径：`compaction.token` 配置块、loader 校验、阈值解析、`TokenEstimate` 与旧入口委托 | 1–2 pd | #980 |
| WP2 | turn 边界触发与封口：判定纯函数、保留末条的锚点封口、三路共用封口过程、gateway 落点、失败与竞态 | 2–3 pd | #981 |
| WP3 | usage 校准：`AgentRuntime#on_usage`、首轮样本配对、夹取、样本表 | 1.5–2.5 pd | #982 |
| WP4 | 契约与文档回写：spec 06 / 13、M4x 契约衔接、CHANGELOG | 1–1.5 pd | #983 |
| WP5 | 独立验收：E1–E15、故障注入、对照组与 v0.9.0 门禁增补 | 1.5–2.5 pd | #984 |

合计 7–11.5 pd。WP1 → WP2 → WP3 → WP4 → WP5，GitHub 原生 `blocked_by`；跨子期边 #957（M11.3-WP2）→ WP2。
挂 milestone 不代表可提前开工，仍由 active milestone 与开工三闸决定。

## 8. 裁决记录

2026-12-20 Maintainer 指令「通过 #951 排 M11」，判 accepted-design。研判评论 Q1–Q4 取勾选项（勾选不是研判
首发态：评论 updated_at 晚于 created_at）。四处按代码事实修正或补入表述，勾选项的结论不变，在裁决评论与
本节标明。

| 编号 | 问题 | 裁决 |
|---|---|---|
| Q1 | token 口径 | C：启发式兜底，有 usage 时校准。**因事实修正**：usage 目前只在装配 TUI 指标出口时才有，须增一个与 TUI 无关的出口（§4.4） |
| Q2 | 阈值 | A + C：阈值 = 窗口 × 固定比例；窗口与阈值按模型可配，agent 级可覆盖 |
| Q3 | 与 idle 的次序 | A：token 阈值优先，活跃 turn 边界先检查 |
| Q4 | 首版范围 | A：仅单窗口动态封口，分段压缩另案 |
| 提案 | 锚点 | **因事实修正**：边界封口的锚点取倒数第二条，触发消息进新段（§4.3） |
| 提案 | 「不再静默截断」 | **因事实修正**：`memory.window` 的计数截尾仍先于 token 阈值发生，本包只消除 token 触发之后的截断（§4.2） |
| — | 估算入口 | **因事实补入**：三处同源实现抽公共入口，旧入口委托（§4.1） |

以下由 Scribe 按研判展开，属落地细化而非新增裁决：估算基数取实际发送的首轮前缀；可封部分 ≥ `min_tokens`
才触发；默认窗口 32000 / 比例 0.8 / 默认开启与配置键形状；校准只取首轮、按会话存进程内、夹取 `[0.5, 4.0]`；
不加封口在途互斥；hook payload 与管理面不动。如需改动在裁决评论下追加说明，Scribe 据此修订。

评审请留意四处：

1. **计数截尾先于 token 阈值**：`memory.window` 默认 50 条，按每条一两百到五百 token 估，多数聊天形态的会话
   到不了默认阈值 25600——本包主要覆盖被工具结果或长消息撑大的会话。要让典型长会话也进入摘要，须另裁
   「计数溢出即封口」或把计数截尾改为 token 预算截尾。
2. **默认开启且默认窗口 32000**：大窗口模型在未配置时按 25600 触发，封口比必要的早；小窗口模型须配真实
   窗口。默认值取自 `LLMCompactor` 的既有假设，可按裁决改为默认关闭或换窗口。
3. **usage 出口改变请求路径**：装配 `on_usage` 后所有 turn 的 LLM 请求改走流式路径（未装配 TUI 时原为
   非流式 `complete`）。
4. **压缩调用同步占首响时间**：只在触发时发生，耗时由 provider 超时兜底。

## 9. 风险与兼容性

- **行为变化**：默认开启后活跃会话的封口频率上升；每次封口是一次额外的 LLM 调用。
- **估算偏差**：启发式对代码 / JSON 偏低、对部分分词器偏高；校准只能校正系统性偏差，样本缺失时回退启发式。
- **turn 内溢出**：工具轮结果很大时单轮内仍可能超窗口（现状如此），比例 0.8 留出的余量是唯一缓冲。
- **封口后的前缀仍超阈值**：system 消息与摘要列表占主导时封口无法降低，靠 `min_tokens` 门槛与每轮一次限制
  避免反复封口，E7 以告警暴露。
- **与 M11.3 同改 turn 组装**：M11.3-WP2（#957）先行改 `turn_system_prompt`，本子期 WP2 以其为跨子期前置。
- 收尾包同改 `docs/design/spec/`、`docs/design/plan/` 与 CHANGELOG，按 order 串行；在途卡占用这些 scope 时
  `claim` 报重叠，属并行限制而非元数据错误。

## 10. 未验证与来源

- 代码事实核实：2026-12-20，macOS arm64，origin/main `d017450`；源码阅读，未运行。
- 未实测：真实 tokenizer 与启发式的比值分布（夹取范围 `[0.5, 4.0]` 与默认窗口 32000 按经验取值）；触发时
  压缩调用对首响延迟的影响；大窗口模型在默认窗口下的封口频率——实现后由 M11.6-WP5 记录。
- 源码依据：`src/sessions/compaction/{compactor,idle_sealer,llm_compactor,settings}.cr`、
  `src/platform/cli/{gateway,gateway_topic,gateway_commands,gateway_collaboration,gateway_plugins,topic_prefix}.cr`、
  `src/agents/{runtime,request_metrics}.cr`、`src/providers/{providers,stream,http_stream}.cr`、
  `src/platform/store/topic_segment_store.cr`、`src/sessions/lifecycle/lifecycle.cr`、
  `src/platform/config/{schema,loader}.cr`。

## 11. 实现偏差与口径回写（M11.6-WP4 #983）

按 [proposal-lifecycle.md](../process/proposal-lifecycle.md) §3.3/§7，对照已合入 #980–#982
（PR #1185 / #1195 / #1210）的实际实现与已裁决口径，记录与 §4–§6 正文的偏差及落地细化；只记已实现事实，
不新增契约未裁决行为。独立验收 E1–E15 仍待 M11.6-WP5（#984）逐项取证。

- **估算入口与基数（§4.1）**：`TokenEstimate`（`src/sessions/compaction/token_estimate.cr`）落为模块，
  提供 `estimate(text)` / `estimate(texts)` / `estimate(messages)` / `estimate_messages(messages)`（`estimate_texts`
  为文本列表别名），统一返回 `Int64`；口径按 `ord >= 0x2E80` 记 CJK（每字 1），其余字符每 4 字符向上取整 1，
  并非按 Unicode CJK 区块表判定。`IdleSealer.estimate_tokens`（`Array(String)` → `Int32`）、
  `LLMCompactor.estimate_tokens`（`String` 与列表 → `Int32`）、`RequestMetrics.estimate_tokens`
  （`String` → `Int64`）保留签名与返回值、改为委托；`Agents::Memory::Injection` 的注入预算也直接调用
  `TokenEstimate`。估算基数为 gateway 组装的首轮 `messages`（system + history）逐条 `content` 之和
  （`estimate_messages`）；不计 role/元数据/消息封装、`llm.request.before` 追加的 `system_append`、hook
  transform、工具轮/上限轮追加与输出预留。触发封口成功后，gateway 按封口后的新 history 重算并以此作为
  `attach_usage_calibration` 的估算基数（即实际首轮请求的 messages）；边界判定时的 `estimate` 则是封口前
  `messages` 的估算。
- **配置形状与解析（§4.6）**：`CompactionConfig#token` 为 `CompactionTokenConfig`
  （`enabled` / `ratio : (Float64 | Int64)?` / `context_window` / `threshold_tokens` /
  `models : Hash(String, CompactionTokenModelConfig)?`，模型块仅 `context_window` / `threshold_tokens`），
  `agents.<id>.compaction.token` 复用同一类型；`ratio` 兼容 YAML 整数写法并由 loader 校验拒绝 0/1。
  `models` 只在解析 `gateway.compaction.token` 时按 `agents.<id>.model` 读取；agent 级同名字段可被 schema/AMF
  接受但不参与解析（无 agent 级 `models` 覆盖）。`Settings.resolve` 每 turn 解析：`enabled` / `ratio` 取
  agent → gateway → 默认；`context_window` 取 agent → `gateway.compaction.token.models.<agent.model>` → gateway
  → 默认 32000；显式 `threshold_tokens` 取 agent → models → gateway，未设时用解析后的
  `context_window × ratio` 向下取整（默认阈值 25600）；gateway 显式 `threshold_tokens` 优先于公式但低于
  agent/models 的显式值；`Resolved` 另提供 `token_threshold` 与 `token`（`TokenSettings`）便捷访问。
  loader `validate_compaction` 校验 `ratio ∈ (0,1)`、窗口/阈值为正整数（含模型级）、`models` 键非空，
  先验后换；`AgentManifestMapper` 同步做闭集/类型校验并透传 `compaction.token`（未知字段拒绝）。
  `GatewayTopic#token_trigger_messages` 每 turn 取一次 `Settings.resolve(Config::CURRENT.get, agent)` 快照；
  封口成功后 `turn_history` 重取 history 时既有逻辑再次解析 `prefix_segments`，不缓存整根配置。
- **判定纯函数（§4.2）**：`TokenTrigger.evaluate(kind, messages, open, open_rows, settings, calibration = nil,
  agent_model = nil) : Decision?`；`Decision` 除 `anchor` / `transcript` 外还回 `estimate`（`Int64`）、
  `calibrated`（`Float64`）、`threshold` 与 `min_tokens`（`Int32`）。`open_rows` 在函数内再按
  `id >= open.first_transcript_id` 过滤并按 id 升序；`fork_child` 用 `TOPIC_SEGMENT_SKIP_KIND` 常量判断。
  校准比值经 `ratio_for`：无样本、样本 `model` 与传入 `agent_model` 任一缺失/不一致均按 1.0；判定用
  `estimate × ratio >= threshold`（`Float64` 比较）。另提供 `over_threshold?(messages, settings, calibration,
  agent_model)` 仅判前缀是否 ≥ 阈值（`enabled=false` 恒 false；不检查 `min_tokens` / 会话 kind，只供封口成功后
  warn 使用）。触发日志为 info（`reason=token_threshold`，带 anchor/estimate/calibrated/threshold/min_tokens/rows），
  成功提交后记 info；失败记 warn；封口成功且新前缀仍超阈值记 warn（`estimate` 用未校准估算）；不重新判定。
- **共用封口与竞态（§4.3/§4.5）**：`SegmentSealer.seal` 先复核当前 open 段的 `segment_id` 与快照一致，
  压缩完成、commit 回调内置 `lifecycle.seal_segment` 前再复核一次；不一致抛 `SealConflict`（runner 不触发
  `compact.after`），既有锚点范围校验 `StoreError` 仍为第二道兜底。这是对 §4.5「后到者靠锚点校验抛
  `StoreError`」的细化：单条新消息时两路锚点可能相等，单靠 `first - 1` 下界拦不住空段，故前置段 id 复核。
  `transcript` 为空或 runner/compactor 任一为 nil 时不调压缩器、直接 `lifecycle.seal_segment` 无摘要封段
  （保留 `/new` 既有退化口径）；否则经 `CompactionRunner#run` 生成摘要并提交
  `TopicSegmentSummary(summary, summary_tokens)`。三路消费：`IdleSealer#seal`（锚点取段内最后一行或段首前一位）、
  `GatewayTopic#token_trigger_messages`（锚点取判定倒数第二条）、`GatewayCommands#seal_new_segment`
  （锚点取转写尾或段首前一位）。失败语义：token 路径与闲置路径捕获异常后 warn、段保持 open；`/new` 走命令
  错误回执 `new failed: seal error (...)` 并置 intent failed（非仅 warn）。竞态后到者若为 token 路径，gateway
  在失败后复核当前 open 段：仍是原段则按未封口前缀继续，已非原段（含 nil）则按新状态重取 history 继续，
  不重复落摘要；闲置路径捕获后 warn、段保持 open。首版无封口在途互斥。
- **usage 出口与配对（§4.4）**：`AgentRuntime` 新增 `on_usage : UsageCallback?`（参数
  `session_key, round, model, usage`），`round` 即请求轮次/上限轮（`run_rounds` 的 1..8，上限轮同样传
  `MAX_TOOL_ROUNDS`）；成功且 usage 到达时回调，失败或无 usage 不回调；回调异常仅 `Log.warn`。
  `complete_provider` 分流：装配 `metrics_sink` 时走既有指标 tracker 与流式；只装配 `on_usage` 时用空 sink
  tracker（不产生 TUI 指标事件，只为拿 usage）走流式；两者都未装配保持非流式 `complete`。由于 gateway
  每 turn `attach_usage_calibration` 都装配 `on_usage`，生产 turn 请求实际始终走流式路径。provider 为
  `ResilientProvider` 时以 `last_report` 回填 `Tracker#model`（成功 attempt 的模型）与 `fallback_count`
  （`AgentRuntime#last_usage_fallback_count` 暴露）；非 resilient provider 保持初始模型名与 0。样本表落
  `src/platform/cli/usage_calibration.cr`：
  `UsageCalibration::Samples` 按 `session_key` 存进程内 `TokenTrigger::Calibration{model, ratio}`（不持久化），
  `record(session_key, round, model, usage, estimate, agent_model)` 仅在 `round == 1`、`estimate > 0`、
  `model == agent_model`、`usage.total_input_tokens` 非缺时写入，`ratio = actual / estimate` 夹取到
  `[0.5, 4.0]`（`MIN_RATIO` / `MAX_RATIO`），最近一次有效样本覆盖；无效首轮保留旧样本、返回 nil；
  `get(session_key, agent_model)` 对存档 model 不一致返回 nil。gateway 回调另在
  `runtime.last_usage_fallback_count == 0` 时才调用 `record`（`fallback_count > 0` 即使成功模型名相同也不采用）；
  `total_input_tokens` 缺失时回调仍会调用（`Usage` 可无该字段），由 `record` 拒绝。估算值在 turn 边界
  （`token_trigger_messages` 之后）捕获一次；只有 `round == 1` 配对，工具轮与上限轮的 usage 不配对。
- **口径与未验证（§4.7/§6/§10）**：默认开启属行为变更（`enabled=true`、默认阈值 25600；关闭用
  `gateway.compaction.token.enabled: false` 或 `agents.<id>.compaction.token.enabled: false`；小窗口模型须在
  `gateway.compaction.token.models.<model>.context_window` 配真实窗口）。“改配置下一 turn 生效”经每 turn
  `Config::CURRENT` 快照实现；无 schema 迁移，校准样本不落库，重启回到纯启发式。§4.2 的 `memory.window`
  计数截尾仍先于 token 判定且未改动；`session.compact.*` payload 与管理面未动。E1–E15 的隔离实例独立验收、
  真实 provider 的 usage 分布/压缩延迟/封口频率由 M11.6-WP5（#984）记录；本卡只做文档回写，未改产品源码。
