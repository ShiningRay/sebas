# 真机日历 round-trip 验收流程（M6.4-WP1 #86）

> 本文是 `docs/design/review/m6-gate.md` §3 的操作手册：如何在**真实** Google / Microsoft 365 /
> CalDAV 只读账户上跑一轮「全量 → 增量 → 改期/取消/完成 → 游标失效 → 物删除」，
> 并给三条时间边界（DST 缺口 / 秋季重复 / 全天跨时区）留可复核证据。
> 装置：`spec/orchestration/calendar/live_round_trip_spec.cr`（无凭据时 6 例全 pending）。

## 1. 前置条件（E.1#9）

| Provider | 需要什么 | 环境变量 |
|---|---|---|
| Google Calendar | OAuth 只读 scope（`calendar.readonly`）换来的 access token | `SEBAS_LIVE_TOKEN` |
| Microsoft 365 | Graph `Calendars.Read`（+ `Tasks.Read`，若要 VTODO 完成项） | `SEBAS_LIVE_TOKEN`，可选 `SEBAS_LIVE_MAILBOX`（默认 `me`） |
| CalDAV | 服务端 base URL + 账号 + 应用专用密码 | `SEBAS_LIVE_CALDAV_URL` / `SEBAS_LIVE_CALDAV_USER` / `SEBAS_LIVE_CALDAV_PASSWORD` |

- 凭据**只走环境变量**，不写进配置文件、不写进证据、不提交仓库；本装置不打印 token。
- **`.env.test` 便捷方式**：把 `.env.test.example` 复制成仓库根目录的 `.env.test` 并填值，
  `spec/orchestration/calendar/live_round_trip_spec.cr` 加载它（`spec/support/env_file_loader.cr`）。
  规则：已有同名环境变量优先（命令行压过文件）、`CI` 存在时整份跳过、`.env.test` 本身被
  `.gitignore` 忽略只保留 `.env.test.example` 模板。**生产入口不读 `.env.test`**——这是 spec 侧
  便利，不是产品能力。
- Google 的 access token 一小时过期：过期后重跑即可，装置不实现刷新（刷新属产品面，M7 才需要写 scope）。
- 公共变量：`SEBAS_LIVE_PROVIDER`（`google` / `graph` / `caldav`）、`SEBAS_LIVE_ACCOUNT`
  （默认 `live-<provider>`）、`SEBAS_LIVE_COLLECTION`（默认取第一个 `calendar` 集合）、
  `SEBAS_LIVE_EVIDENCE_DIR`（默认 `tmp/live-calendar`，内含阶段间复用的 `*-mirror.db` 与证据 JSON）。

### 1.1 先跑凭据自检

拿到 token 后先确认「token 有效 + 列得出日历集合」，再动 7 个标记事件：

```powershell
$env:SEBAS_LIVE_PROVIDER = "google"   # 或 graph / caldav
$env:SEBAS_LIVE_TOKEN    = "<token>"
crystal spec -e "凭据自检"
```

通过时会打印可用集合（`[collection] <id> (<type>) <name>`），多日历账号把要用的 id 填进
`SEBAS_LIVE_COLLECTION`。未给凭据时该例为 `pending`，不算失败也不算通过。

### 1.2 链路抖动与「revoked」状态的恢复

两条实操经验（都在这台机器上真实踩过，属于环境与状态语义，不是适配器缺陷）：

- **TLS 握手会被间歇重置**：直连 `www.googleapis.com` 时 `SSL_connect: Unexpected EOF` 约占 2/5
  （`curl` 同样复现）。装置因此给**只读 GET** 加了连接级退避重试（`RetryingTransport`，最多 6 次，
  非 GET 一律不重试——重试写请求会改变协议语义）。夹具工具 `tools/live_calendar_fixtures.rb` 也做了
  同样的重试与 IPv4 钉定（本机 IPv6 实际不可达，而这版 Ruby 的 Happy Eyeballs 不生效）。
- **`revoked` 是粘性状态**：一次 401/403 会让引擎把该集合置为 `revoked`，之后**即使换了有效 token**，
  同步仍直接返回 `status=revoked`、不再尝试网络。恢复办法是删掉镜像库重来：

  ```powershell
  Remove-Item tmp\live-calendar\<provider>-mirror.db -Force   # 连同 -wal/-shm
  ```

  也就是说：token 过期导致的中断，要先清镜像再重跑 baseline，否则后续用例会一直读到「已撤销」。

## 2. 阶段一：基线（`SEBAS_LIVE_STAGE=baseline`）

### 2.1 先导入标记事件（推荐用工具）

装置按 **iCalUID 精确匹配** 标记事件，而 Google 网页版建不出指定 UID 的事件，所以夹具要用 API
导入。工具：`tools/live_calendar_fixtures.rb`（默认 dry-run，`--apply` 才写远端；只碰
`sebas-live-*` 前缀的事件）。

```powershell
# .env.test 里放 SEBAS_LIVE_TOKEN（需要 https://www.googleapis.com/auth/calendar 写权限）
$env:SEBAS_LIVE_COLLECTION = "<calendarId>"
ruby tools/live_calendar_fixtures.rb seed            # 打印将导入的 6 个事件
ruby tools/live_calendar_fixtures.rb seed --apply    # 真导入
ruby tools/live_calendar_fixtures.rb list            # 回读确认
```

导入的是 6 个 VEVENT（`move` / `delete` / `cancel` / `dst-gap` / `fall-back` / `all-day`）。
标记名同时写进事件的 `iCalUID` 和 `summary`——Google 的自由文本 `q=` 只索引
`summary`/`description`/`location`，不索引 `iCalUID`，只写 UID 的夹具 `list` 会报「0 个」、
`cleanup` 静默不删。`list`/`cleanup` 先按 `q=sebas-live-` 搜，搜不到再退回
「宽时间窗扫描（2000–2100）+ 客户端前缀过滤」，所以早期版本的残留夹具也删得掉。
**没有 VTODO 夹具**：Google 适配器的 `vtodo_read_mirror` 是 `Unsupported`（VTODO 走 Google Tasks，
不在日历 API 内），所以「完成」这一格在 Google 上按 `Unsupported` 记入能力矩阵，不建夹具。

手工建也行，但必须让事件的 `iCalUID` 等于下表 UID；否则装置按 pending 处理。

先在目标日历里建好下面 7 个标记事件（UID 前缀 `sebas-live-`，装置按 UID 回读定位）：

| UID | 内容 | 用途 |
|---|---|---|
| `sebas-live-move` | 任一未来时段的 1 小时事件 | 阶段二会被改期 |
| `sebas-live-delete` | 任一未来时段的 1 小时事件 | 阶段二会被**物理删除** |
| `sebas-live-cancel` | 任一未来时段的 1 小时事件 | 阶段二会被取消（`STATUS:CANCELLED`） |
| `sebas-live-complete` | 一个 VTODO 任务 | 阶段二会被标记完成 |
| `sebas-live-dst-gap` | `2026-03-08 02:30`，时区 `America/New_York`，1 小时 | DST 缺口 |
| `sebas-live-fall-back` | `2026-11-01 01:30`，时区 `America/New_York`，1 小时 | 秋季重复 |
| `sebas-live-all-day` | 全天事件，日期 `2026-12-20`，时区 `Asia/Shanghai` | 全天跨时区 |

然后跑：

```sh
SEBAS_LIVE_PROVIDER=google SEBAS_LIVE_TOKEN=... \
  crystal spec -e "真机 round-trip" -- spec/orchestration/calendar/live_round_trip_spec.cr
```

预期：`全量同步…`、`游标失效…`、三条时间边界用例绿；`改期/取消/完成…` 例 pending
（提示先改日历）。证据落 `tmp/live-calendar/<provider>-baseline.json`、
`-dst-gap.json`、`-dst-gap-branch.json`、`-fall-back.json`、`-all-day.json`。

## 3. 阶段二：改日历后对账（`SEBAS_LIVE_STAGE=after-mutation`）

在 provider 的网页/客户端里：把 `sebas-live-move` 改期、把 `sebas-live-delete` 彻底删除、
把 `sebas-live-cancel` 取消、把 `sebas-live-complete` 标记完成。然后**同一条命令**加阶段变量重跑。
装置断言：

- 改期：同一 UID 的 `start_at` 与基线不同（增量把远端改动带了回来）；
- 物删除：本地不再有该 UID 的 live 实例；
- 取消：两种形态都算通过——要么原文仍留 `STATUS:CANCELLED`，要么适配器把 cancelled 当删除处理、
  镜像里不再有该 UID（Google 就是这一类）。判定分支写进 `<provider>-cancel-verdict.json`
  （`branch=kept_cancelled_raw` / `removed_by_delta`）。该证据只记「本轮 deleted 计数」作参考，
  不作为通过条件，因为重跑时改动已被上一轮吃掉、`deleted` 会是 0；
- 完成：provider 支持 VTODO 时 `todo_state` 为 `completed`；provider 不暴露 VTODO（Google 日历 API 就是
  这一类）时改断言「镜像里没有冒充成事件的 TODO 实例」，并把判定写进 `<provider>-todo-verdict.json`
  （`verdict=unsupported`）。**不因为这格 pending 就让整条用例挂起**。

证据落 `<provider>-after-mutation.json`。

## 4. 三条时间边界的判读口径

| 边界 | 通过条件 | 证据格填什么 |
|---|---|---|
| DST 缺口（接受分支） | 两种合法形态之一：① provider 归一为显式偏移 → `start_at = 2026-03-08T07:30:00Z`（03:30 EDT）；② provider 返回无偏移墙钟 02:30 + `TZID` → `wall_start` 保 `02:30`、`start_at` 为空、`ambiguous_local_time = true`。**出现 `06:30:00Z` / `08:30:00Z` 即为平移伪造，判失败** | 对象 id + provider 返回时间 + 本地显示（`wall_start`/`wall_tz`）+ 标记 |
| DST 缺口（拒绝分支） | provider 未返回该 UID，且本地无半条镜像 | provider 原始拒绝响应（HTTP 状态/错误码/原文）+ `external_mirror_*` 无新增行 |
| 秋季重复 | 两轮同步 `start_at` 相同且 ∈ {`2026-11-01T05:30:00Z`, `2026-11-01T06:30:00Z`} | 该 UTC 时刻 + 是否标 ambiguous |
| 全天跨时区 | `all_day = true` 且 `wall_start` 仍以 `2026-12-20` 开头 | `wall_start` / `wall_tz` 原值 |

两个 DST 分支任一路径走通即该项通过，但证据必须写明走的是哪一支；`*-branch.json` 的 `branch`
字段就是这一判定（`accepted` / `rejected`），不得只写「已验证」。

## 5. 把证据写进门禁

1. 跑 `ruby tools/live_calendar_report.rb`：它把 `tmp/live-calendar/*.json` 汇总成两张 Markdown 表
   （逐用例的 `report_mode`/`report_status`/资源数/upsert/delete/错误数与能力矩阵 11 格），
   缺口一律印「未实测」而不是留空；
2. 把这两张表粘进 `docs/design/review/m6-gate.md` §3，再按需补：任务命令、四类变更各自的对象 id
   与差异前后时间、时间边界分支与数值；
3. 未跑的 provider 保持「未实测」，并在 §3 末尾「未验证项」登记（`gates.md` 第 5 条：
   未实测不得计入验收）；
4. 证据 JSON 本身**不入库**（可能含日历 id），只在门禁文档里摘录字段；
5. **口径按分层走**（来源 [calendar-test-layering.md](../proposals/calendar-test-layering.md) §3；契约 §10 由 Maintainer 落稿）：
   本手册产出的属于 **L4 真机证据**，可直接进 m6-gate §3 的真机证据表（`calendar-test-layering.md` §3
   把 L4 执行面指向顶层 `e2e/` 与 `e2e/bin/run`，那是 #523 的 M6.9 交付面；本手册是同一层的另一条执行路径，
   不替代它）；L1 单元、L2 录制回放、
   L3 进程内假服务的证据**不得**并进该表，也不得写成「已与某 provider 互通」或「某 provider 已验证」——
   L3 只能写「协议层最小子集通过」，且唯有 L4 能支撑去掉 `experimental_unverified`。
   同一 provider 的一轮证据还须来自同一 `collection_id`（硬约束见 `docs/design/review/m6-gate.md` §3
   的「证据一致性硬约束」，由 `tools/live_calendar_report.rb` 在混集合时非零退出执行）。

## 6. 已知限制

- 适配器是只读的：本流程不写远端，改期/取消/完成/删除一律由验收人在 provider 侧操作。
- 产品面已有配置入口（`calendar.connectors`，gateway 装配并按间隔同步，见
  `calendar-adapter-contract.md` §9.13），但本装置仍**直接构造适配器**、用 `tmp/` 下的独立镜像库、
  不经 gateway：装置要的是可复核的 L4 证据，不该受本机配置与轮询节奏影响。v0.4.0 的能力矩阵
  仍是「引擎 + 适配器」级证据；经配置入口跑通的同步目前只有 L3（进程内假服务）证据，
  不得据此改写验证标注。
- `SEBAS_LIVE_TOKEN` 走 bearer 直连，不做 OAuth 刷新；token 过期表现为 `401` → 重新取 token 重跑。
- 单账户单集合：多集合/多账户往返归 M6.1 引擎 spec 覆盖，不在本装置内重复。
- 三 provider 的 `delta_mode` 不同（Google `syncToken` / Graph `deltaLink` / CalDAV `ctag`），
  装置只断言「游标前推 + 重建等价」，不解析游标内部格式。
