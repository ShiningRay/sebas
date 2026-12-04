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

## 9. 受控投影与撤销批次扩展位（M7.0-WP1 预留）

> 本节在 M6 阶段**刻意留空**：受控投影写路径、批次撤销、幂等键与写权限审计契约由 M7.0-WP1（v0.5.0）在 M6.4 门禁通过后追加于此。M6 任何工作包不得预先在此节添加写接口或放宽 §2.1 禁止项。

## 10. 测试分层与证据强度

本节固定「用哪种手段测、覆盖到哪一层、什么不算验证」的口径，供 M6.8 及后续适配器复用。分层来源为
[calendar-test-layering.md](calendar-test-layering.md) §3；本节只固化结论，不重复实现细节。

### 10.1 四层模型

| 层 | 手段 | 覆盖 | 不覆盖 | 算不算「已验证」 |
|---|---|---|---|---|
| L1 单元 | 纯函数（`IcsParser`、时间语义） | 解析 / 时区 / DST | 任何 I/O | 是（仅语义层） |
| L2 录制回放 | `HttpTransport` 桩 + fixture | 适配器分支逻辑、请求形状 | 真实 HTTP 解析、服务端状态机 | 否（只算逻辑覆盖） |
| L3 进程内假服务 | 真 `LiveHttpTransport` ↔ 进程内假服务（如 `FakeCalDavServer`） | 线协议、XML/JSON 往返、多轮同步与游标 | 服务端真实实现差异、认证/OAuth、provider 特有怪癖 | 否（不算真机） |
| L4 真机 round-trip | 真实只读账户（E.1#9）；执行面见 [e2e-harness.md](e2e-harness.md) | 全部 | — | 是（唯一能去掉 `experimental_unverified`） |

### 10.2 三条口径红线

写 PR 描述、门禁证据或能力矩阵时逐字执行：

1. L2 通过**不得**写成「已与 Google/Graph 互通」；
2. L3 通过**不得**写成「CalDAV 已验证」，只能写「协议层最小子集通过」；
3. 唯有 L4 能支撑去掉 `experimental_unverified`；M6.4 门禁口径（§4 能力矩阵、§5 时间边界）不因本文改变。

另有一类同性质红线：**本机/CI 二进制端到端也不等于 L4**。它证明了进程拓扑与接线，不证明与真实 provider 互通，
证据强度按「L3 + 进程接线」记账。

### 10.3 新适配器选层判据

- **有状态机**（不透明游标、多轮对账、自定义 XML/JSON 语义、条件写探测）：**至少 L3**；
- **无状态 REST**（一次性拉取、无游标语义）：**L2 即可**，但能力矩阵仍须靠 L4 填实，不得用 L2 结果声称支持。

后续 JMAP Calendars 等新 provider 按此判据选层，并在其契约小节声明所选层与理由。

### 10.4 与 M6.4 门禁的分格关系

- `docs/design/review/m6-gate.md` 的真机证据表**只放 L4 证据**（真实账户 + 真实往返）；
- L2/L3 证据另记在装置说明或工作包小节里，**不并入真机证据表**，避免「回放通过」与「真机通过」混格；
- 同一 provider 的一轮 L4 证据必须来自同一集合（集合 id 一致），否则该批证据不能作为验收依据。

### 10.5 落地约束

- L3 spec 默认随 `crystal spec` 全跑（D1 裁决）：假服务单例、每个 `it` 重置状态；`--tag` 只作本地快速迭代开关，
  不作 CI 主路径——否则「集成层是否真跑了」又变成需要人肉核对的口径。
- 平台差异按需降级但必须留痕：若某平台的进程内假服务不可用（如 Windows 的自定义动词路由），
  该平台保留 L1/L2、L3 显式跳过并写进工作包结论，不得写成「三平台均通过」。

