# 话题段压缩：Personal Agent 单会话的闲置封口与摘要前缀（Proposal）

> 状态：**accepted**（2026-12-04 定稿）；实现进度以 [#160](https://github.com/ShiningRay/sebas/issues/160) 关联工作包为准。
> 裁决：[accepted-design 与 M4x 排期](https://github.com/ShiningRay/sebas/issues/160#issuecomment-7414152836)。
> 修订记录：2026-12-04 初稿（PR #537）；同日按定稿裁决回填 §7/§11 默认值与状态行。
> 关联：[issue #160](https://github.com/ShiningRay/sebas/issues/160)（Proposal 本体与研判）、[issue #192](https://github.com/ShiningRay/sebas/issues/192)（设计工作包）、[issue #424](https://github.com/ShiningRay/sebas/issues/424)（实现层硬前置：生产级 LLM 压缩器）、[issue #159](https://github.com/ShiningRay/sebas/issues/159)（ContextBuilder/SessionCompactor 扩展点，设计输入非前置）。
> 权威输入：Maintainer 2026-12-04 诉求重述评论（[#160 comment](https://github.com/ShiningRay/sebas/issues/160#issuecomment-7413711904)）。
> 本文职责：定义话题段模型的**唯一权威契约**——段生命周期、摘要存储、turn 前缀组装、取回工具、配置与边界。实施 WBS 以工作包 issue 为权威。

## 1. 前提与核心判断

### 1.1 Maintainer 前提（设计公理，不再论证）

1. **Personal Agent 是单会话模型**。用户不会像 Coding Harness 那样按任务主题开会话，只对一个常驻 Agent 说话。这是与 Coding 工具的根本差异。
2. **长时间不回复 ≈ 话题已切换**。下次发消息大概率是新话题，旧上下文用不上。
3. **旧上下文常驻两害**：prompt cache 命中率低（每 turn 全价重建长前缀）+ 稀释 LLM 注意力（无关前文干扰当前任务）。
4. **到处置阈值就把本段压缩成历史摘要**，原文留存。
5. **下次聊天只带最近几段摘要**；LLM 判断相关时可自行检索该段或整段灌入。
6. **不做复杂检索**——不要 embedding/RAG，摘要 + 按段取原文即可。

### 1.2 核心判断

> **会话不是「不断增长的 transcript」，而是「按时间排列的话题段序列」。闲置即话题边界：段封口时压缩成摘要，新话题开启时只带最近 N 段摘要作索引，原文按需由 LLM 自主取回。**

这与 [fork-join-shadow-clone-positioning.md](fork-join-shadow-clone-positioning.md) 的「弱化 Session」定位自洽：用户面对的是常驻 Agent，系统在背后做垂直维护（话题段压缩）让前缀始终短小，用户永远不需要管理上下文。

### 1.3 被取代的模型

#160 原正文的 **T1/T2/T3 三档分治**（按 cache TTL 设预热窗口）**予以取代**，理由：

- T2 窗口的经济性只在「压缩完成后一个 TTL 内回话」成立，过窄；
- 三档服务于 cache 预热这一附带目标，而真正的主收益是**稳态每 turn 前缀缩短**与**注意力不被旧话题稀释**——两者都不需要 TTL 窗口；
- Maintainer 前提（闲置≈换题）与 T3「退回 passive」直接冲突：长闲置恰恰是最该封口的信号，不是放弃压缩的理由。

cache 预热降级为附带收益，不再是设计目标。

## 2. 话题段模型

### 2.1 段定义

**话题段（topic segment）** = 一个会话内一段连续对话的边界单位，由「闲置封口」划分。

- 每个段有：`segment_id`、`session_key`、原文范围（`first_transcript_id` ~ `last_transcript_id`）、状态（`open` / `sealed`）、摘要（sealed 后非空）、起止时间。
- 同一会话任意时刻**至多一个 open 段**（当前活跃段），其余均为 sealed 历史段。
- 段按 `last_transcript_id` 单调排列，无重叠、无空洞（原文覆盖完整 transcript）。

### 2.2 生命周期

```text
用户活跃对话
   │  消息持续进入当前 open 段
   ▼
闲置超过 idle_after（per-agent 可配）
   │  后台扫描发现：open 段闲置超时 且 距上次封口有新消息
   │  或活跃 turn 边界：校准后前缀估算 ≥ token 阈值（compaction-token-trigger.md；M11.6 #951）
   │  锚点取 open 段倒数第二条，触发消息进新段（下一段 first = 锚点 + 1）
   │  或无人值守 run 终态：done / failed / stopped（compaction-run-terminal-seal.md；M11.7 #985）
   │  空段不封；低于 min_tokens 无摘要直封，否则摘要；锚点取快照最后一条原文 id
   ▼
封口（seal）：LLM 压缩该段原文 → 摘要 + 元数据，段状态置 sealed
   │
   ▼
下一条用户消息到来 → 开启新 open 段（不延续旧段原文上下文）
   │  turn 前缀 = system + 最近 N 段摘要 + 当前新段原文
   ▼
（循环）
```

要点：

- **封口是段的终点，不是会话的终点**。会话本身持续，dormant 仅表示「当前无 open 段」。
- **唤醒即开新段**：旧段原文不自动进入新 turn 前缀，只有摘要列表进入。
- **段不跨话题合并**：每次封口产生独立段，不做跨段增量滚动（前提 2：闲置即换题）。

### 2.3 段摘要内容

每段摘要由 LLM 生成，须包含（结构化）：

- **主题**：一句话概括（如「配置邮箱收发」）。
- **关键事实与决策**：本段达成的结论、确定的配置、产生的副作用。
- **未决项**：本段未完成的任务、待用户回答的问题（若有）。
- **时间范围与标识**：`#<序号> · <起止时间> · <主题>`，供摘要列表展示与 LLM 引用。

摘要目标长度 200~400 token（2026-12-04 定稿）。摘要是「近期话题索引」，不是「完整对话压缩」——细节留给原文取回。

## 3. 存储契约

### 3.1 新增表 `session_topic_segments`

| 字段 | 类型 | 说明 |
|---|---|---|
| `segment_id` | TEXT PK | `seg:<session_key 哈希或序号>:<n>` |
| `session_key` | TEXT NOT NULL | 所属会话 |
| `seq` | INTEGER NOT NULL | 会话内单调序号（从 1 起） |
| `status` | TEXT NOT NULL | `open` / `sealed` |
| `first_transcript_id` | INTEGER NOT NULL | 段首 transcript id（含） |
| `last_transcript_id` | INTEGER NOT NULL | 段尾 transcript id（含） |
| `summary_text` | TEXT | sealed 后非空 |
| `summary_tokens` | INTEGER | 摘要 token 数 |
| `topic_title` | TEXT | 一句话主题 |
| `has_open_items` | INTEGER NOT NULL DEFAULT 0 | 是否含未决项（§8 待办关联） |
| `model` | TEXT | 生成摘要所用模型 |
| `created_at` / `sealed_at` | TEXT | 段开启/封口时刻 |

约束与索引：

- `UNIQUE(session_key, seq)`；
- 部分唯一索引保证**同会话至多一个 open 段**：`CREATE UNIQUE INDEX ... ON session_topic_segments(session_key) WHERE status='open'`；
- `(session_key, last_transcript_id)` 索引供「取最近 N 段」与「锚点后原文」查询。

### 3.2 与既有表的关系

- `transcripts`：**原文永不删除、永不修改**。段只是原文上的逻辑分区，不改写任何 transcript 行。
- `sessions`（#55 元数据表）：`status` 语义按 §4 重定义；段信息不塞进 sessions 行，独立成表。
- `session_summaries`（#160 原提议）：**不单独建表**——摘要即段的属性，并入 `session_topic_segments`，避免「段」与「摘要」两处事实源。
- FTS5 `search` 表：原文索引已存在（`src/platform/store/store.cr`），摘要文本**不进 FTS5**（首版）——取回靠 `session.topic_read` 按段取原文，不靠全文检索摘要。

## 4. dormant / archived 语义重定义

### 4.1 dormant = 当前无 open 段（已封口）

- dormant 表示「当前话题段已封口压缩」，会话处于话题间隙。
- **唤醒即回 active**：新消息到来时开启新 open 段，`sessions.status` 置回 active。**废止现行 dormant 不可逆口径**（`src/sessions/lifecycle/lifecycle.cr` 的 touch 不写 status、全仓无 dormant→active 路径，需新增该转换）。
- dormant 会话**可继续对话**（开新段），与现行「dormant 仍可收发」行为兼容，但语义从「14 天未活跃」变为「段已封口」。

### 4.2 archived = 整会话只读

- archived 与 dormant 的区别**从「是否压缩」变为「是否可写」**：
  - dormant：可写（开新段继续聊）；
  - archived：只读（所有段已 sealed，写路径拒绝，沿用既有 `archived?` 检查）。
- 归档时若存在 open 段，先封口再归档；若全部段已 sealed，**不重复压缩**（现行 `archive` 必跑 compaction 的口径需按此调整）。

### 4.3 fork 分身

- `kind='fork_child'` 的会话**跳过话题段逻辑**：短生命周期、单话题，Join 即归档（M6.7）。
- 跳过标记：五段会话键的 `channel_type=fork` 段，零新增配置。

## 5. turn 前缀组装

### 5.1 组装规则

新 turn 的消息序列：

```text
[system 前缀]                                  （既有：工具协议 + persona/skills，见 §9 现状差距）
+ [最近 N 段摘要列表]                           （作为一条 system 或 user 消息，见下）
+ [当前 open 段的原文]                          （新段通常很短；无 open 段时为空）
```

摘要列表消息的形态（示例）：

```text
以下是本会话近期的话题摘要，仅供你判断是否需要回顾细节。
若某段与当前对话相关，可用 session.topic_read 按编号取回该段原文。

#3 · 12月3日 14:00–15:20 · 配置邮箱收发
  完成 IMAP/SMTP 配置并测试通过；未决：无。
#4 · 12月3日 20:10–20:40 · 排查 cron 未触发
  定位为时区配置错误，已修复；未决：观察明早是否触发。
#5 · 12月4日 09:00–09:15 · 讨论会话压缩方案
  确定采用话题段模型；未决：闲置阈值默认值待定。
```

- **N 默认 3**（2026-12-04 定稿），超出 N 的更老段不进前缀，但可用 `session.topics` 列出。
- **当前 open 段原文全量进入**（新段短，无需截断）；若 open 段异常长，按 token 预算截尾部（沿用 `memory.window` 语义）。
- **无 sealed 段时**（全新会话）：前缀 = system + 当前 open 段原文，与现状行为一致。

### 5.2 组装点

- 落点：`Gateway#agent_turn` 的 history 重建处（`src/platform/cli/gateway.cr` 的 `transcripts(session_key).last(window)` 段），改为「摘要列表 + open 段原文」组装。
- 摘要列表与原文的拼接由宿主完成，**不经插件**（§12.11 compact 钩子首版仅 observe，不 veto/替换）。
- 该组装是 #159 `ContextBuilder` 的**内置默认实现**；#159 把它抽成可替换扩展点是后续事，不阻塞本设计。

## 6. 取回工具

LLM 判断某段相关时自主取回，宿主不做检索算法。两个工具：

### 6.1 `session.topics`

- **作用**：列出本会话各段摘要与标识（含超出前缀 N 的更老段）。
- **入参**：`session_key`（限当前会话，越权拒绝，同 `SessionReadTool` 口径）、可选 `limit`（默认 20）。
- **返回**：段列表（`seq / topic_title / 时间范围 / summary_text / has_open_items`），按 seq 倒序。
- **风险**：只读，`Risk::Low` / `SideEffect::ReadOnly`，与既有 `session.read` 同档。

### 6.2 `session.topic_read`

- **作用**：按段标识取回该段原文。
- **入参**：`session_key`（限当前会话）、`seq`（段序号）、可选 `max_entries`（默认全量；超长段可分页）。
- **返回**：该段 `[first_transcript_id, last_transcript_id]` 范围内的 transcript 行（role + content），按 id 升序。
- **风险**：只读，同档。
- **超长段**：若原文超 token 预算，工具返回截断 + 总条数，LLM 可多次调用分页取回；首版不做自动摘要嵌套。

## 7. 配置契约

### 7.1 per-agent 可配（Maintainer 已定项）

```yaml
agents:
  <id>:
    compaction:
      idle:
        enabled: true        # 可整体关闭，回到纯手动/归档压缩
        idle_after: 30m      # 闲置多久后封口，per-agent 覆盖
        min_tokens: 2000     # 段新增内容低于此量不封口，避免亏本
```

- **继承链**：内置默认 → `gateway.compaction.idle`（全局默认）→ `agents.<id>.compaction.idle`（定向覆盖）。与 `agents.<id>.session` 调度配置同口径。
- **热更新生效**：改 YAML 后新扫描周期即用新值，不重启；在途封口作业按开始时快照执行，不中断。
- **`enabled: false`**：该 agent 不做闲置封口，仅保留手动/归档压缩。
- **默认值**（2026-12-04 定稿）：`idle_after=30min`、`min_tokens=2000`，均 per-agent 可覆盖。`min_tokens` 按压缩输入即段原文 token 标定，非输出；首版为启发式起点，实测后可在小改 PR 中校准，不重开 Proposal。

### 7.2 前缀摘要段数

- `agents.<id>.compaction.prefix_segments`（默认 3，2026-12-04 定稿）：turn 前缀带几段摘要。

## 8. 待办登记（不在本期范围）

### 8.1 跨天长任务的处理

「闲置即新话题」是强假设，与长任务跨天场景（如「盯部署明早告诉我结果」）存在张力：明早回来会开新段，原文不自动带，LLM 须靠摘要里的未决项判断延续并主动 `topic_read` 取回。

Maintainer 明确**先放一边，作为待办记录在案**，不阻塞话题段主体设计。

建议方向（**不定稿**，待后续裁决）：

- 封口时若段内含未决任务，`has_open_items=1` 且摘要显式标注未决项；
- 新 turn 前缀对 `has_open_items` 的段优先保留（不受 N 限制或加权）。

本设计已在存储（`has_open_items` 字段）与摘要 schema（未决项段）预留该维度，后续实现不待重构。

### 8.2 其他留待后续

- 摘要版本化（记录压缩时 model + prompt 版本，支持审计与重放口径的精细控制）；
- 跨段语义检索（embedding/RAG）——前提 6 明确不做，未来若加属增量；
- `session.topic_read` 的自动摘要嵌套（超长段再压缩）。

## 9. 现状差距与实现边界（事实订正）

以下为 2026-12-04 对 `origin/main` 的核实结果，供实现者避免按不存在的机制估工：

| 项 | 现状 | 本设计要求 |
|---|---|---|
| 生产压缩器 | 仅 `CompactionTailCompactor`（尾部 50 条拼 2000 字符，非 LLM），仅 `archive` 时触发 | **硬前置 #424**：须先落地 `LLMCompactor` 生成真摘要 |
| turn 前缀 | `agent_turn` 取 transcripts 尾部 `memory.window`（默认 50）条直交 provider，无摘要层、无 persona/MEMORY 注入 | 改为「摘要列表 + open 段原文」组装（§5） |
| 后台扫描 | 无周期扫描器；`sessions/scheduling/scheduler.cr` 是每会话派发器，非周期作业 | 封口作业须新建独立 supervisor 子树，不挂既有 scheduler |
| `last_active_at` | `sessions` 表已有（#55），touch 刷新 | 闲置判定扫描源，可直接用 |
| dormant | 手动 `sessions.dormant` 命令产生，不可逆，无运行时行为 | 重定义为「无 open 段」，新增 dormant→active 转换（§4） |
| 归档压缩 | `archive` 必跑 compaction | 全 sealed 则不重复压缩（§4.2） |
| SnapshotBuilder / JoinWriter | 纯函数/结构化组装，**均无 LLM 压缩**；join 报告 `role=system`，`join.report` 是 content JSON 的 type 字段 | 不作为「已有压缩能力」引用；分身跳过话题段（§4.3） |

## 10. 安全与失败边界

- **原文永不删除**：段只是逻辑分区，审计与回放不受压缩影响。
- **封口原子性**：封口按 `last_transcript_id` 锚点切片；新消息到来若封口未开始则取消本轮，若已开始则新消息 id 必大于锚点、自然落入下一段，无竞态。
- **失败不阻塞 turn**：压缩失败则段保持 open，下次 turn 退回读原文尾部（现状行为），慢但不错。
- **provider 隔离**：压缩调用走该 agent 绑定的 provider 独立通道，不与用户 turn 抢实例（§6.2 既有纪律）。
- **工具越权**：`session.topics` / `session.topic_read` 限当前会话，与 `SessionReadTool` 同口径。
- **摘要敏感**：摘要文本属会话内容，`session.compact.after` hook 已标 sensitive（M3-WP5），不额外暴露。

## 11. 定稿结论（2026-12-04 裁决）

| 项 | 定稿值 | 说明 |
|---|---|---|
| `idle_after` 全局默认 | **30min** | IM 回话间隔量级，per-agent 可覆盖 |
| `min_tokens` 门槛 | **2000** | 按段原文 token 标定；启发式起点，实测后小改校准 |
| 前缀段数 N | **3** | `prefix_segments`，per-agent 可覆盖 |
| 摘要目标长度 | **200~400 token** | 「近期话题索引」定位 |
| 摘要版本与重放 | **总是用最新话题段摘要列表** | 重放=重做 turn 非复现 |
| 与 §6.2 巩固流程关系 | **首版只做话题段摘要，不碰 MEMORY.md** | 巩固流程另案 |
| `session_summaries` 独立表 | **不建**，并入 `session_topic_segments` | 单一事实源（§3.2） |

以上七项经 Maintainer 2026-12-04 裁决定稿，不再是开放问题。后续实测校准默认值走小改 PR（§3.1 分级），行为变更才开新 Proposal。

## 12. 非目标

- 不做跨段语义检索（embedding/RAG）；
- 不做跨天长任务的特殊处理（§8.1 待办）；
- 不实现 `ContextBuilder` 可插拔扩展点（#159）；
- 不实现 `LLMCompactor` 本体（#424，硬前置）；
- 不改写/删除 transcripts 原文；
- 不做摘要的 FTS5 索引（首版）；
- 不做 fork 分身的话题段逻辑。

## 13. 落地路径（已定稿，排期 M4x）

1. **#424**（M7）：实现 `LLMCompactor`，让压缩真正发生——本设计的硬前置。
2. 实现工作包（排期 M4x 并行轨，以 issue 为权威）：
   - WP-A：`session_topic_segments` 表 + 段生命周期 + dormant 重定义；
   - WP-B：封口后台作业（独立 supervisor 子树）+ per-agent 配置；
   - WP-C：turn 前缀组装改造（摘要列表 + open 段原文）；
   - WP-D：`session.topics` / `session.topic_read` 工具。
3. 本文已定稿（accepted）；实现开工仍受开工三闸约束（active milestone / 前置完成证据 / 外部依赖就绪），#424 未落地前 WP-B/WP-C 的摘要生成只能以占位实现联调，不得伪装成真压缩。
