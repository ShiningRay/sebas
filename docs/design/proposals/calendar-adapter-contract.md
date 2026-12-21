# 外部日历与 TODO 适配器契约、同步元数据与能力矩阵（M6.0-WP1）

> 状态：**实现契约定稿候选**（M6.0-WP1 交付，#78，2026-12-02；待评审）。
> 来源契约：[commitments-calendar-integration.md](commitments-calendar-integration.md) §6–§7、§9（下称「提案」）、[commitments-calendar-semantics.md](commitments-calendar-semantics.md) §2.6/§2.10–§2.11、[time-semantics-storage.md](time-semantics-storage.md) §1–§3。
> 本文职责：为 CalDAV / Google Calendar / Microsoft Graph 三 provider 定义**单一只读适配器契约**、六类同步元数据、无空格三值能力矩阵、四态失败语义与隐私档，供 M6.1–M6.4 实现与验收直接消费。
> 删减尺：采用 canonical superset + adapter；**仅暴露读操作与条件写能力探测，不暴露全字段写或双向同步**；JMAP Calendars 不进首期；领域枚举保留的 `todoist` 不在 M6 三 provider 实现范围内。

## 1. 定位与反蔓延边界

- **接入深度**：本文覆盖提案 §6.1 的**深度 1（只读镜像与观察）**与**深度 2（显式关联，不复制）**；深度 3（受控投影）的写/撤销接口留待 M7.0-WP1 扩充 §9，M6 不得提前引入任何写回方法。
- **所有权不变式**：外部会议/邀请/RSVP 归原日历系统，外部 TODO 清单/状态归原 TODO 系统，Sebas 意图/跟进/提醒归 Sebas；外部事件取消或 TODO 完成**不自动关闭**关联 Commitment（见 [commitments-calendar-semantics.md](commitments-calendar-semantics.md) §2.11）。
- **变化处理边界**：同步引擎只把外部变更写入本地镜像并派发评估事件，**不直接发通知、不直接改 Commitment 或 WorkSession**（重估归 M6.3）。
- **差异落地方式**：调用方（同步引擎、仓储、重估器）只面向本文接口；三 provider 语义差异一律由能力矩阵（§4）与各适配器内部消化，禁止调用方按 `provider == ...` 分叉业务流程。

## 2. 统一适配器接口（只读 + 条件写探测）

| 操作 | 输入 | 输出 | 关键契约 |
|---|---|---|---|
| `list_collections` | `account` | `Array(CollectionDescriptor)` | 返回集合 id、名称、类型（`calendar` / `todo_list`）、权限（`read_only` / `read_write`）、默认时区与声明组件；同步仅限用户显式选定集合 |
| `fetch_page` | `collection`, `scope`, `page_token?` | `PageResult(items, next_page_token?, final_cursor?)` | 全量或时间窗分页拉取；每条 `item` 必带六类元数据与原始载荷；`next_page_token` 为不透明串；仅全轮零错误完成时才做差集删除对账，且观测域边界按 §3.1 第 7 条限定 |
| `fetch_delta` | `collection`, `cursor` | `DeltaResult(changes, next_page_token?, next_cursor?)` | 按 `(cursor_value, cursor_scope)` 增量拉取；变更区分为 `upsert` / `delete`；仅在**末页**返回可落库的 `next_cursor`；游标失效返回 `CursorExpired` |
| `probe_capabilities` | `collection` | `CapabilityMatrix`（§4） | 按集合实测或查服务端元数据得出能力三值；`conditional_write` **只探测前提（写权限 + ETag/changeKey 可用性），不执行写入** |
| `preserve_raw` | 拉取响应帧 | `RawSnapshot(content_type, encoding, payload, sha256)` | 原始载荷保留契约：适配器必须在每次拉取中把完整原文原样交付上层本地留存，不裁剪未知属性与原始重复/提醒定义 |

### 2.1 禁止暴露的接口面（防双向蔓延硬护栏）

- M6 适配器接口**明确禁止**暴露 `create_resource`、`update_resource`、`put_full_resource`、`delete_resource`、`sync_bidirectional`。
- CalDAV 即使底层支持 `PUT`、Google/Graph 即使存在写端点，在 M6 适配器中也只允许在 `probe_capabilities` 里返回探测结果，禁止输出可执行写方法；M6.2 只读账户（E.1#9）只授予只读 scope。
- `RawSnapshot` 保留底线：CalDAV 完整 `.ics`（含全部未知 `IANA`/`X-` 属性、原始 `RRULE`/`RDATE`/`EXDATE`/`VALARM`）；Google Event 完整 JSON（含 `reminders`、`extendedProperties`、`recurrence`）；Graph Event / TodoTask 完整 JSON（含结构化 `recurrence`、`extensions`）。本地重放解析必须仅靠已落库原文即可完成，不依赖远端回取。

## 3. 同步元数据六类与主键契约

依据提案 §7.4，所有外部对象与同步通道拆为**六类元数据**，分别承载资源身份、版本与游标。

| 类别 | 字段 | 归属粒度 | CalDAV | Google Calendar | Microsoft Graph |
|---|---|---|---|---|---|
| 1. 作用域 | `provider`, `account_id`, `collection_id` | 集合/资源 | `caldav` + 账户 + 集合路径 | `google` + 账户 + `calendarId` | `microsoft` + 账户/mailbox + `calendarId`/`taskListId` |
| 2. 资源定位 | `resource_id`, `resource_href` | 单资源 | 资源名 + 规范化 `href` | `event.id` + `htmlLink` | Immutable `id` + `@odata.id` |
| 3. 重复身份 | `uid`, `series_id`, `original_recurrence_key` | 逻辑实例 | `UID` + 同资源主组件 + `RECURRENCE-ID` | `iCalUID` + `recurringEventId` + `originalStartTime` | `iCalUId` + `seriesMasterId` + 例外原开始键 |
| 4. 资源版本 | `etag`, `change_key`, `sequence`, `remote_updated_at` | 单资源 | HTTP `ETag` + `SEQUENCE` + `LAST-MODIFIED` | `etag` + `sequence` + `updated` | `@odata.etag` + `changeKey` + `lastModifiedDateTime` |
| 5. 同步游标 | `cursor_kind`, `cursor_value`, `cursor_scope` | 集合+作用域 | `caldav_sync_token` + `sync-token` + 集合范围 | `google_sync_token` + `syncToken` + 查询参数 | `graph_delta_link` + `deltaLink` + `[window_start, window_end]` |
| 6. 变更订阅 | `watch_id`, `watch_resource_id`, `watch_expiration` | 集合 | 不宣称（§4.1） | `channel.id` + `resourceId` + `expiration` | `subscription.id` + `resource` + `expirationDateTime` |

### 3.1 主键、分列存储与游标不变量（M6.1 强制约束）

1. **复合主键（禁 UID 归并）**：严禁以 `uid` / `iCalUID` 作跨平台或单表主键。镜像唯一自然键为 `(provider, account_id, collection_id, resource_id, original_recurrence_key)`（非重复或整资源主组件 `original_recurrence_key = ""`）。同一外部对象重复 upsert 不得产生第二行。
2. **资源级原文归属**：CalDAV 单个 `.ics` 资源可含主重复组件及多条 `RECURRENCE-ID` 例外；`RawSnapshot` 按 `(provider, account_id, collection_id, resource_id)` 归属资源级留存，逻辑实例行引用同一份原文快照。该 `.ics` 重拉后若某条例外被移除，按同 `resource_id` 下的新组件集合差集收口。
3. **版本与游标分列独立存储**：第 4 类（资源版本）归资源镜像行；第 5 类（同步游标）与第 6 类（变更订阅）归集合通道状态表。严禁将 `sequence` 或 `syncToken` 当作条件写版本，严禁让资源更新覆盖游标。
4. **游标前推事务边界**：同步引擎只认 `(cursor_value, cursor_scope)` 不透明二元组。游标仅在**完整一轮分页全部成功且镜像写入提交**后才前推；中途崩溃、`partial_failure`、`unknown` 或分页中断严禁前推游标，亦严禁推断删除。
5. **410 / 失效重建**：收到 `CursorExpired`（Google HTTP 410、CalDAV `valid-sync-token` 失败、Graph `deltaLink` 失效或 `cursor_scope` 时间窗变化）时，先清除旧游标，再对同一作用域执行全量重建并做差集删除对账。
6. **与 ExternalLink 衔接**：扩展 [commitments-calendar-semantics.md](commitments-calendar-semantics.md) §2.10 的 `ExternalLink`，内部对象通过显式关联键指向镜像复合主键；未来 M7 投影写入外部扩展字段时只放简短、命名空间化的 Sebas 关联键，原始载荷始终留在本地。
7. **差集删除的观测域边界**：全量对账的差集删除只允许在**同一观测域**内执行——观测域 = 本次拉取显式声明的 `(collection_id, 作用域)`；时间窗全量扫描（`delta_mode: window_full_scan`）的观测域即该时间窗本身。仅窗内消失的对象可判删除；窗口外仍存在、或本次窗口未覆盖到的对象一律**不得推断为删除**，按 upsert 更新或维持 `stale`，防止往返/被移出时间窗的重复事件被误删。

## 4. 三 Provider 能力矩阵（零「假设支持」空格）

每格严格取值 **`支持`** / **`不支持`** / **`不宣称`** 三值之一；任何随服务端差异或未验证互通的项均记为 `不宣称`，禁止出现「假设支持」「通常支持」或空白格。

| 能力维度 | 子能力 | CalDAV（RFC 5545/4791/6578） | Google Calendar | Microsoft Graph |
|---|---|---|---|---|
| **VEVENT** | 事件只读镜像与完整原文保留 | 支持 | 支持 | 支持 |
| **VTODO** | 任务/待办独立资源镜像 | 不宣称 | 不支持 | 支持 |
| **VALARM** | 原始提醒定义保留（VALARM / 平台 reminder） | 不宣称 | 支持 | 支持 |
| **重复** | 主系列规则保留与单次例外定位 | 支持 | 支持 | 支持 |
| **重复** | 任意 RRULE 跨平台无损互通 | 不宣称 | 不宣称 | 不宣称 |
| **增量同步** | 服务端游标增量（sync-token / syncToken / deltaLink） | 不宣称 | 支持 | 支持 |
| **条件写** | 写前版本与权限能力探测（ETag / changeKey） | 支持 | 支持 | 支持 |
| **条件写** | 服务端静默改写字段后零差异保留 | 不宣称 | 不宣称 | 不宣称 |
| **条件写** | 全字段、全对象双向覆盖同步 | 不支持 | 不支持 | 不支持 |
| **通知** | 变更推送提示（watch / subscription） | 不宣称 | 支持 | 支持 |
| **通知** | 通知即完整变更日志（免增量对账） | 不支持 | 不支持 | 不支持 |

### 4.1 每个「不宣称」项的明确后果（全量 10 格 / 6 组）

矩阵中全部 10 格 `不宣称` 均对应确定的运行时降级行为，调用方不得绕过或静默假定支持：

| 矩阵项 | 原因 | 运行时行为与降级后果 |
|---|---|---|
| CalDAV · `VTODO`（1 格） | RFC 4791 允许集合仅支持 `VEVENT`，各服务端差异大 | `probe_capabilities` 读取 `supported-calendar-component-set`；未含 `VTODO` 则跳过任务拉取，管理面标 `vtodo: unsupported` |
| CalDAV · `VALARM`（1 格） | 服务端可能过滤、归一或限制 `VALARM` 属性 | 原文保留服务端返回的完整 `.ics`；Sebas 提醒纪律由本地 Reminder 驱动，不依赖远端 `VALARM` 触发 |
| CalDAV · 增量游标（1 格） | RFC 6578 `sync-collection` 非所有 CalDAV 服务端必备 | 探测支持时用 `sync-token` 增量；不支持时降级为时间窗全量对账，并在集合状态标注 `delta_mode: window_full_scan` |
| CalDAV · 变更推送提示（1 格） | 核心 CalDAV 标准无统一 push 协议 | 第 6 类订阅元数据留空，统一走低频轮询 + 增量或时间窗对账 |
| 三家 · 任意 RRULE 跨平台无损互通（3 格） | Google/Graph 对复合 `RRULE`、`RDATE`/`EXDATE` 与结构化 recurrence 表达不同构 | 保留各 provider 原始重复定义与例外实例，按窗口展开观察；绝不把一家重复规则静默转写后写给另一家 |
| 三家 · 服务端改写后零差异保留（3 格） | CalDAV 服务端可能重排/剥离属性，Google/Graph 可能规范化时区或字段 | 探测到版本变化即重拉完整原文覆盖本地 `RawSnapshot`，不做本地合并推断；M7 写回前必重取最新资源做字段级 diff |

> 注：M6.4 真机 round-trip 前，各 provider 适配器在产品面标「实验/未验证」（见 [m6-calendar-mirror.md](../plan/wbs/m6-calendar-mirror.md) M6.4-WP1）；矩阵 `支持` 在 M6.0 为协议契约基线，经 M6.4 真机证据填实后晋升为实测支持。

## 5. Provider 语义差异与时间边界口径

### 5.1 三 Provider 特有约束（封装在适配器内）

- **CalDAV**：主重复组件与例外位于同一 `.ics` 资源时，按 `UID + RECURRENCE-ID` 展开为同 `resource_href` 下的多条逻辑镜像；未来 M7 写路径严禁按展开实例分别 `PUT` 覆盖。`sync-collection` 与 `VTODO` 先探测再启用。
- **Google Calendar**：首次全量、后续 `syncToken` 增量；`watch` 仅产出「集合有变化」hint，channel 过期后重建订阅并用增量对账收敛；无原生 `VTODO` 资源（Google Tasks 属独立 API，不在 M6 范围）。
- **Microsoft Graph**：`calendarView/delta` 绑定具体日历与时间窗，时间窗变化必须视为新 `cursor_scope` 并使旧 `deltaLink` 失效；强制请求并保存 Immutable ID 与 account/mailbox 作用域；To Do（`todoTaskList`/`todoTask`）与日历 Event 独立建模，任务时间块须显式关联 WorkSession，To Do 完成不关闭 Commitment；通知可能仅含资源 ID，漏通知靠 delta 对账收敛。

### 5.2 外部同步中的时间边界（对齐 M5.0-WP2 与 M6.4-WP1）

- **四类时间保真**：沿用 [time-semantics-storage.md](time-semantics-storage.md) §1 的 Instant / WallClock / AllDay / Floating 四类分离；全天 `DATE` 不绑定时区，跨时区读取不漂移。
- **DST 缺口双分支**：外部事件携带春季缺口本地时刻（如 `America/New_York` 2026-03-08 02:30）时：provider 已归一化返回（接受分支）→ 显示 provider 归一化时刻并标注 `ambiguous_local_time`，禁止本地改写却仍展示原缺口时间；provider 拒绝（拒绝分支）→ 记录原始错误响应，**不创建本地镜像与 ExternalLink**。
- **秋季重复**：保留 provider 返回的精确偏移/UTC 时刻并标 `ambiguous_local_time`，回读不得漂移 1 小时。

## 6. 失败语义（四态与 fail-closed）

依据提案 §6.4，适配器、同步引擎与管理面统一使用四类失败/异常语义，严禁把局部失败掩盖为全量成功：

| 状态 | 触发条件 | 引擎与视图行为 | 对关联 Commitment / 提醒的影响 |
|---|---|---|---|
| `stale` | 游标过期（410/deltaLink 失效）、订阅过期未续、轮询超时或预览基于旧版本 | 视图显式标「镜像已过期（含最后成功对账时刻）」；后台触发全量重建或增量对账 | 禁止基于过期镜像自动升级或生成新计划建议；已有未投递提醒等待对账后重估 |
| `conflicted` | 版本不匹配（ETag/changeKey 变更）、外部对象在预览后已改期/删除 | 拒绝覆盖，展示旧版本 vs 最新外部事实与差异原因，交用户决策 | 不自动修改 WorkSession 或 Commitment；保留冲突记录供审计 |
| `partial_failure` | 多集合或批次中部分成功、部分失败（限流/单对象解析失败/单集合 403） | 逐集合/逐项报告成功数与失败项及错误码；失败集合**不前推游标**，成功集合独立落库 | 未成功对账的关联对象标 `stale` 或保留旧态，绝不报告「同步全部成功」 |
| `unknown` | 网络超时、响应截断、未知协议错误或无权限但结果不可确认 | **fail-closed**：不前推游标、不推断删除、不盲目重试副作用动作；视图标 `unknown` 与诊断摘要 | 关联对象维持原态；涉及撤销或外部依赖判断时交人工确认 |

### 6.1 与 `ExternalLink.sync_state` 映射

| 失败/运行事实 | `ExternalLink.sync_state` | 关联提醒处理 |
|---|---|---|
| 最近一轮对账成功且未过新鲜度窗口 | `synced` | 正常参与评估 |
| `stale` / `conflicted` | `stale` | 暂缓基于该镜像的自动建议，待对账/确认 |
| `partial_failure`（命中本对象）/ `unknown` | `failed` | fail-closed，不自动关闭或重排 |
| 凭据失效（401/403 持久拒绝）或用户停用/撤销集合授权 | `revoked` | 该链路上未投递 `scheduled` Delivery 置 `superseded`（见 [commitments-calendar-semantics.md](commitments-calendar-semantics.md) §2.11） |

## 7. 隐私档、可观测性与连接器停用

- **隐私档枚举**：
  - `busy_only`（**跨工作/私人账户默认**）：跨账户查询、Today 容量计算与重估视图仅暴露 `(start_at, end_at, busy, generic_label)`，严禁透出标题、描述、参与者、地点或原始载荷；容量计算只消费 busy 时段，不得反推详情。
  - `details`（需账户/集合级显式授权）：允许在授权范围内展示标题、地点、来源链接与必要正文摘要。
- **对象可观测六元展示**（管理面与视图必填）：每条外部镜像对象均须可见 `source`（provider + account + collection）、`writer`（原系统或 Sebas）、`access`（`read_only` / `read_write`）、`sync_direction`（M6 固定 `inbound_read_only`）、`privacy_profile`（`busy_only` / `details`）与 `last_reconcile_status`（`synced` / 四失败态 / `revoked` + 时间戳）。
- **连接器停用边界**：停用或移除外部连接器后，Sebas 保留全部本地 `Commitment`、历史记录与复盘，仅将关联 `ExternalLink.sync_state` 置为 `revoked` 并停止拉取；若存在 M7 投影对象，其保留或清理由用户显式选择。

## 8. 下游工作包衔接清单

| 工作包 | 消费本文章节 | 验收硬契约 |
|---|---|---|
| M6.1-WP1（#79 表与仓储） | §3、§6.1、§7 | 六类元数据分列落表；复合主键防重复 upsert；`RawSnapshot` 本地留存可重放 |
| M6.1-WP2（#80 增量引擎） | §2、§3.1、§6 | 不透明游标+作用域；中途 kill 不前推游标；410 清游标全量重建；部分失败标 `partial_failure` |
| M6.2-WP1/2/3（#81–#83 适配器） | §2、§4、§5 | 三家共用同一接口；矩阵零空格；原文未知属性无损；无全字段写方法 |
| M6.3-WP1/2（#84–#85 重估/隐私） | §1、§6、§7 | 变化只触发评估；`busy_only` 查不到标题；四失败态可见；停用不删意图 |
| M6.4-WP1（#86 真机与门禁） | §4、§5.2 | 真机 round-trip 填实矩阵；DST 缺口接受/拒绝双分支留证；至少两 provider 真机绿方发 v0.4.0 |
| M7.1-WP1（#88 写路径与幂等） | §9.2、§9.3、§9.5 | 批次身份不可变；幂等键先落库再写远端；审计可追溯到批准人 |

## 9. 受控投影与撤销批次契约（M7.0-WP1）

> 本节由 M7.0-WP1（v0.5.0）在 M6.4 门禁通过后填入，兑现提案 §6.1 深度 3、§6.4 与 §9 第 6 条。
> M6 阶段的约束不变：§2.1 的禁止项对只读适配器继续有效；写路径走本节定义的独立端口，
> 不通过放宽 §2.1 获得。

### 9.1 投影目标（独立 Sebas 日历优先）

| 目标类别 | 允许 | 约束 |
|---|---|---|
| 独立 Sebas 日历（新建的 Google 或 CalDAV 集合） | 默认目标 | 不复用用户主日历；写 scope 单列授权 |
| 用户显式指定的其他集合 | 逐批确认 | 每次确认记 `actor`；不得缓存为默认 |
| 用户主日历 / 已共享的他人日历 | 禁止 | 不作为任何批次的写入目标 |

- 目标身份用六类元数据的前两列定位：`provider` + `account_id` + `collection_id`，不按名称匹配。
- 写权限账户与 M6 只读账户不通用：Google 需 `calendar.events`，CalDAV 需集合写权限；只读账户不得被写端口复用。
- 撤销验证需要可清理的第三日历（提案 §9 第 6 条），同样按上述三元组登记。

### 9.2 批次身份：一次计划批次 = 一个撤销单元

- `batch_id`：批次创建时生成并落库，创建后不可变；不得用时间戳拼接代替。
- 一次批次 = 同一 Commitment、同一决策时刻、同一目标集合上的一次投影发布；
  成员是批次内的单条写（WorkSession、截止标记、任务）。
- 批次状态机：`staged → confirmed → committing → committed | partial_failure | failed`；
  撤销侧 `revoking → revoked | revoke_failed`。`unknown` 是可停留的观察态，不是成功态。
- 撤销以批次为粒度：撤销整批，不提供「只撤其中一条」的对外契约；
  单条成员处置只在批次内记成员状态，不产生独立撤销单元。
- 跨目标集合的一次意图变化视为新批次；不得把两批合并成一次撤销。

### 9.3 写幂等键

- `idempotency_key` 由批次内不变量派生：`batch_id` + 成员序号 + 操作类型 + 目标三元组 + 规范化载荷摘要；
  不得包含当前时间、重试次数、进程标识等易变量。
- 顺序固定为「先落库写入意图（含键与载荷摘要），再发远端请求」；
  崩溃后按已落库意图恢复，不产生第二次实体。
- 同键重复提交返回首次结果，不重复写远端；网络失败、5xx、超时按同键重试，
  退避与上限由计划侧统一配置。
- 远端已存在等价资源（唯一标识或 etag 命中）时记 `adopted` 并视为成功；
  等价性判定必须留证据，不靠标题模糊匹配。

### 9.4 整体启停开关

- 三级开关，全部默认关闭：全局 `calendar.projection.enabled`、目标集合允许清单、单 Commitment 的显式加入。
- 关闭语义：立刻停止创建新批次；`committed` 批次不自动撤销，撤销必须显式发起；
  `committing` 中的批次就地停在可审计态，不得静默丢弃。
- 每次开关变更记审计（`actor`、时间、前后值、影响范围）；停用连接器不删除批次与审计记录。

### 9.5 审计字段（谁批的、写了什么、结果、撤销状态）

| 字段 | 语义 |
|---|---|
| `batch_id` / `member_id` | 批次与批次内成员身份 |
| `actor` / `decided_at` | 批准人与批准时刻（人批准，不是进程） |
| `source` | 来源对象与决策依据（Commitment、Checkpoint 或用户指令） |
| `target` | `provider` + `account_id` + `collection_id` |
| `operation` | `create` / `update` / `delete` / `probe` |
| `idempotency_key` | §9.3 的键，随写入意图一起落库 |
| `payload_digest` | 规范化载荷摘要，用于回放与比对 |
| `remote_ref` / `etag` | 远端标识与版本，写入后回填 |
| `attempt` | 第几次尝试，按键递增 |
| `result` | `created` / `updated` / `adopted` / `skipped` / `failed` / `unknown` |
| `sync_state` | 与 §6.1 的 `stale` / `conflicted` / `partial_failure` / `unknown` 对齐 |
| `revoke_state` | `not_applicable` / `pending` / `revoked` / `revoke_failed` |

- 审计只追加：结果变化写新记录，不改写历史；撤销本身也产生审计记录。
- 保留期不短于被投影对象与对应 Commitment 的生命周期。
- 对外展示必须能回答「这条是谁在何时批准、写了什么、结果如何、是否已撤」；
  缺任一字段即视为审计不完整，按 `unknown` 处理。

### 9.6 涉及他人默认需确认

- 目标资源含其他参与者（attendees 非空且非账户本人）时，默认需要成员级确认；
  批次级 `confirmed` 不覆盖成员级确认。
- 成员级确认单独记 `actor` 与时刻；不得用批次批准人代替他人的同意。
- 不代发邀请、取消、改期或消息；这些动作即使在同一批次语境下也默认不做（提案 §6.3）。
- 无法判定参与者身份时按「涉及他人」处理，fail-closed。

### 9.7 失败与撤销语义

- 部分成员写入失败：批次标 `partial_failure`，不显示全量成功；
  撤销只作用于已确认写入的成员，未写入成员记 `skipped`。
- 撤销失败：批次与成员标 `revoke_failed`，保留远端残留记录与重试入口；不得声称已撤销。
- 结果不确定（超时、进程崩溃、响应丢失）：标 `unknown`，先探测远端现状再决定，
  禁止直接重试造成重复实体。
- 预览过期或外部已变化：标 `stale` 并要求重新确认；不得用旧预览直接提交。

### 9.8 与 §2.1 的边界

- §2.1 的禁止项继续约束只读适配器；写能力只经本节的投影端口暴露，
  不复用只读接口，也不在 `probe_capabilities` 之外新增写方法。
- 写端口的所有方法都以批次的 `confirmed` 为前提；没有批次身份的写调用一律拒绝。
- 非目标：双向同步、写入用户主日历、代发邀请、自动撤销未确认批次。

### 9.9 实现落地（M7.1-WP1 / #88）

- 写端口：`src/orchestration/calendar/projection.cr` 的 `ProjectionWriter` + `ProjectionTransport`；
  只读适配器接口（§2.1）未新增任何写方法。
- 存储：`src/platform/store/projection_store.cr`，schema v15 建 `projection_batches` 与
  `projection_members` 两表；`idempotency_key` 由 UNIQUE 约束兜底。
- 幂等：批次身份与成员键全部由 `ProjectionIdentity` 从请求不变量派生；重放先于能力探测，
  命中即回读既有结果，不触碰远端。
- 启停：`ProjectionWriter` 的 `enabled` 默认关闭，另有目标允许清单；关闭时在任何远端请求前拒绝。
- 能力探测：`probe` 返回空或未宣称条件写（非 `supported`）时 `fail-closed`，不落批次。
- 撤销：本包只交付写路径与幂等，`revoke_state` 列与 `revoking/revoked/revoke_failed`
  状态已就位；撤销动作与审计管理面见 §9.10（M7.1-WP2 / #89）。
- 真机段：账户（E.1#11）未就绪，本包以假 provider 回放覆盖幂等、部分失败与不确定态；
  真机「写→读回→撤销→读回为空」在 M7 门禁按未验证列示。

### 9.11 CalDAV 条件写传输落地（#643）

- 实现：`src/orchestration/calendar/caldav_transport.cr` 的 `CalDAVProjectionTransport`，
  只经 `ProjectionTransport` 暴露给 `ProjectionWriter` / `ProjectionRevoker`；读适配器的只读
  护栏（§2.1）不动。
- 条件写：新建发 `If-None-Match: *`，更新发 `If-Match: <etag>`；服务端 412/409 折算
  `conflicted`，绝不重发覆盖。撤销发 `DELETE` 带 `If-Match`：404/410 → `absent`（按已撤销
  记账），412 → `conflicted` 并交回远端版本，其余 4xx/5xx → `failed` 带 `http_<code>`。
- 远端版本：优先取响应 `ETag`，缺失时用返回体里的 `getetag` 兜底，仍缺失留 `nil`，由 writer
  记 `unknown` 而不是编造版本。
- 地址推导：成员带 `remote_ref` 时按它定位；新建在集合下派生稳定文件名（主体 + 幂等键摘要），
  同一成员重放落在同一 UID。
- 未接线（E 项）：`Admin::ProjectionAdmin` 目前仍以 `revoker: nil` 装配，因为配置树里没有
  日历写目标（账户 / 集合 / 凭据引用）的声明面；`projections.revoke` 在装配前保持 503
  `revoker_not_wired`。接线需要新增配置键与凭据读取，属下一张卡。
- 证据等级：本卡提供 L1–L3（桩传输的行为断言），L4 真机段仍需可用日历账户跑
  「写 → 读回 → 批量撤销 → 读回为空」。

### 9.10 撤销与管理面落地（M7.1-WP2 / #89）

- 撤销端口：`src/orchestration/calendar/projection_revoke.cr` 的 `ProjectionRevoker` 与
  `ProjectionTransport#revoke`。作用域只限批次内 `created` / `updated` / `adopted` 成员，
  未写入成员记 `skipped`；入口是批次级，不提供单条撤销。
- 版本比对：撤销携带写入时回填的 `etag`；远端版本不符返回 `conflicted`，成员撤销位保持
  `pending` 且 `sync_state=conflicted`，不覆盖用户手工修改。
- 远端已不存在（`absent`）按已撤销处理并记 `already_absent`；超时、崩溃或响应丢失记
  `revoke_failed`，不声称已撤销。
- 状态与审计：批次先落 `revoking` 并写 `actor` / `revoked_at` 审计再发远端；终态只由成员结果决定——
  任一成员 `revoke_failed` 或 `conflicted` 则批次 `revoke_failed`，否则 `revoked`。
  批次与成员行只追加审计列（`revoked_by` / `revoked_at` / `revoke_state` / `sync_state`），
  不改写 `result`。
- 存储：schema v16 为 `projection_members` 加 `sync_state`（默认 `current`），为
  `projection_batches` 加 `revoked_by` / `revoked_at`；`projections.list` 汇总成员计数，
  用于「4 成功 1 失败」这类展示。
- 管理面：`projections.list`（只读，按批次、状态、时间窗过滤）与 `projections.revoke`
  （写命令，需已认证调用方）；IPC 与 HTTP 双入口同源（`src/admin/projection_admin.cr`）。
  撤销器未装配、投影关闭或目标不在允许清单时 `fail-closed` 返回 503 / 403，零远端调用。
- 未落地：真实 provider 的 `ProjectionTransport#revoke` 尚无实现，gateway 以 `revoker: nil`
  装配，线上 `projections.revoke` 恒 503；真机「写→撤销→读回为空」仍按 E.1#11 未验证列示。
- 验证标注（B.3 第 6 条配套 / #637）：写路径与读路径共用 `verification.cr` 的三值口径，
  `ProjectionWriter` 的批次 provider 经 `Verification.write_annotation` 得出
  `{status, label, experimental}`，由 `projections.list` 的批次行与 `projections.revoke`
  的响应一并输出。未知 provider 一律按 `experimental_unverified` 处理——没有 L4 真机证据
  就不得在产品面读成「已与真实服务互通」。TUI Commitments Tab 在批次未验证时于列表标题下
  显示「⚠ 投影写入：实验/未验证」，批次全部验证后该行消失。

## 9.12 写目标配置面与 gateway 装配（#645 落地注，2026-12-09）

真机 CalDAV 写/读/撤销已在 E.1#11 的机械段通过（证据见 #90 评论），本节把「传得到」补成
「配得上」：配置面声明往哪写，gateway 启动时装配，缺件即 fail-closed。

- 配置面：`calendar.projection`，`enabled`（默认 `false`）+ `targets[]`。目标字段
  `account` / `provider`（目前只支持 `caldav`）/ `base_url`（必须 `https://`）/ `collection`
  （集合路径，必须以 `/` 开头）/ `username`（可选）/ `credential`（vault 键名，默认 `password`）。
  加载期校验：启用但无目标、provider 不符、非 https、集合路径不合法、同 `account/collection`
  重复，一律 `ValidationError` 拒启。
- 凭据不进配置文件：`credential` 只是 vault 指针，gateway 装配时用
  `Keys::Vault#get("calendar", account, name)` 解析；`username` 缺省也走 vault 的 `username` 条目。
  缺凭据的目标记错误并跳过，全部缺失则不装配（`projection_writer` 为 nil、
  `projections.revoke` 维持 503）——宁可不装配，也不发半可信的写请求。
- 多目标：`MultiTargetTransport` 按 `ProjectionTarget#key`（provider/account/collection 三元组）
  分派到各自的 `CalDAVProjectionTransport`；未登记目标抛 `unknown_target`，不回落、不猜测。
  `ProjectionWriter` 与 `ProjectionRevoker` 仍是单传输接口，批次幂等键与失败语义不变。
- 装配面：`Gateway#projection_writer`（批次事务入口）与 `Gateway#projection_admin`
  （含真实撤销器）；`ProjectionAdmin` 不再以 `revoker: nil` 装配，未知批次返回 404 而非 503。
- 成员路径拼接（#649）：集合路径与派生文件名一律按 POSIX 拼接（去尾斜杠后补一个 `/`），
  不使用 `File.join`——Windows 上它产出反斜杠 URL，服务器直接 400；集合不带尾斜杠时也不会
  拼出 `.../workxxx.ics`。回归见 `spec/orchestration/calendar/caldav_transport_spec.cr`。
- 成员结局与证据（#647）：`projection_members.result` 的白名单在 v17 迁移里补上
  `conflicted`（412/409）、`absent`（404/410）、`deleted`（DELETE 成功）——此前这三类结局
  落不进 CHECK，写端口的宽 rescue 把它们掩成 `unknown`，真机 412/404 的证据当场丢失。
  同时 `WriteOutcome`/`RevokeOutcome` 带 `error_code`（`conflicted`/`absent`/`http_<code>`），
  由写端口原样落库；`deleted` 计入批次成功，`conflicted`/`absent` 计入失败面。
  SQLite 改不了 CHECK，迁移按「建新表 → 全列拷贝（含 v16 的 `sync_state`）→ 删旧 → 改名 →
  重建索引」执行，老库升级后行与同步态都在（`spec/platform/store/projection_v17_spec.cr`）。

- 未落地（E 项）：① 管理面尚无批次写入命令，写端口由调用方持 `ProjectionWriter` 发起；
  ② `partial_failure` 与 412 `conflicted` 已能落库留证（#647），但真机造这两条路径仍待 E.1#11 收口；
  ③ `CHANGELOG.md` 已超 400 行闸（453 行），本包未写条目，待独立清理卡。

## 9.13 连接器配置面与 gateway 装配（只读镜像，2026-12-18）

M6.0–M6.3 交付的是适配器与引擎，真机装置直接构造适配器、不经 gateway
（见 `process/calendar-live-check.md` §6）。本节把读侧补成产品面：配置声明从哪读，
gateway 装配并按间隔驱动，管理面看得见状态。

- 配置面：`calendar.connectors[]`，一条 = 一个外部账户。字段 `account`（唯一）/
  `provider`（`caldav` / `google` / `microsoft`）/ `enabled`（默认 `true`）/
  `privacy`（`busy_only` 默认，`details` 才在管理面显示标题）/ `base_url`
  （CalDAV 必填；https 或回环 http）/ `calendar_home_path` / `mailbox` / `include_todo` /
  `username` / `collections`（集合白名单，留空 = 全部）/ `window`（固定日期窗
  `from` / `to`，UTC 日界，`to` 排他）/ `auth`（`token_url` 给出即走 OAuth 刷新，
  `scope` 可选，`credential` 改静态凭据条目名）。`calendar.sync.poll_interval_seconds`
  统一轮询间隔（默认 900，下限 30）。加载期校验账号唯一、闭集、窗口先后与 URL scheme。
- 凭据只从 vault 的 `calendar/<account>/` 读：CalDAV 取 `password`（或 `credential`）与可选
  `username`；Google / Microsoft 静态取 `access_token`，OAuth 取 `client_id` /
  `client_secret` / `refresh_token` 三件。写入用既有的 `sebas mcp token set`。
  缺条目、URL 非法、适配器构造失败一律记 issue 跳过该连接器，管理面报 `not_assembled`
  与 vault 键路径（不含秘密）。
- 装配：`CalendarConnectorFactory` 产出 `MirrorConnector`（适配器 + 作用域策略 + 白名单 +
  隐私档），`SyncRunner` 在 gateway `run` 起循环：启动即跑首轮，此后按间隔轮询，
  构造期零网络 I/O。provider 差异收敛在作用域策略（引擎仍不按 provider 分叉）：
  CalDAV / Google 用不透明作用域，可带时间窗；Microsoft 的 `calendarView/delta` 窗口编进
  `cursor_scope`，省略时取按月对齐的缺省窗口，进程存活期间保持稳定，增量才有效。
- 隐私档回写：引擎登记新集合固定写 `busy_only`；连接器声明 `details` 时由驱动在同步后
  经幂等 upsert 回写（游标、订阅、停用态与对账结果保留原值）。
- 热更新：比较连接器签名（不含秘密），变了才停旧起新；签名不变保留同一驱动。
  停机停循环，在途一轮跑完即退。
- 管理面：读 `external.collections.list`（集合通道 + 驱动状态 + provider 验证标注；
  游标值与订阅 id 不出管理面），写 `external.sync.trigger`（异步唤醒：未装配 503、
  驱动未运行 409、受理 202）。停用与恢复沿用 §7 的 `external.connectors.disable` 与
  `external.collections.restore`。
- 未落地（E 项）：① 重估链路 `RevaluationPipeline` 仍无生产调用方，驱动只落镜像、
  不派发评估；② `.ics` 订阅链接型适配器要新增 provider 值，镜像四表的 DDL `CHECK`
  写死现有四值，须先做一次四表重建迁移；③ OAuth 刷新路径只过录制回放，未经真机；
  ④ `CHANGELOG.md` 仍超行数闸，本包未写条目。
