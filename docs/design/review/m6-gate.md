# M6 门禁记录（design.md §14 M6 展开勾稽，M6.5-WP7 #270 建立）

> 环境：Windows 11 x64、Crystal 1.22.3 (2026-11-13) `x86_64-pc-windows-msvc`、MSVC 14.44、
> sqlite3 3.45.1 导入库。本机无 `make`，下表四条以等价命令执行（命令列同时给出 `make` 目标名）。
> 本文件由 M6.5-WP7（#270）建立并承载 **M6.5 的端到端验收证据**；
> M6.4 期级门禁（v0.4.0 发版闸）随 #86 补齐其余小节。

## 门禁调度四条

| 命令 | 本机等价命令 | 结果 |
| --- | --- | --- |
| `make format-check` | `crystal tool format --check src spec` | 通过（exit 0，无输出） |
| `make spec` | `crystal spec` | `907 examples, 1 failure, 2 errors, 1 pending` |
| `make lint` | `./bin/ameba` | `299 inspected, 7 failures` |
| `make release` | `crystal build --release -o bin/sebas src/main.cr` | 成功（`bin/sebas.exe` 6.51 MB / 6,829,056 B，exit 0） |

三条失败与本机环境相关，全部集中在 `spec/plugins/`，与 M6 各包改动无关：

- `spec/plugins/plugin_lifecycle_spec.cr:216`、`:360`：Windows 建符号链接被拒
  （`客户端没有所需的特权`，缺 `SeCreateSymbolicLinkPrivilege`）。
- `spec/plugins/runner_wp5_spec.cr:58`：后代进程清理断言；同一用例在 CI Windows 上
  偶发以 `run_evloop` 崩溃形式出现（既有 flaky，见 PR #517 / #518 的 CI 记录）。

`7 failures` 是 ameba 的既存量（`bench/src/capacity_sweep.cr` 三处、
`src/channels/telegram/bot_api.cr` 两处、`src/sessions/scheduling/admission_burst_harness.cr` 一处、
`spec/orchestration/calendar/caldav_adapter_spec.cr` 一处），M6 各包的 PR 均以「不新增」为门禁口径。

三平台必检以 CI 为准（PR #517 / #518 / #519 / #520 的 `spec / ubuntu-latest`、`spec / macos-latest`、
`spec / windows-latest`、`ameba`、`verify`、`docs` 全绿）。

docs 同步：`ruby tools/check_docs.rb` → **FAIL 0，WARN 49**（均为历史存档长行存量）。

## §14 M6 展开勾稽（六条）

> 条目原文见 [spec/14-roadmap.md](../spec/14-roadmap.md) 的「M6 展开」段。

### 1. M6.0 适配器契约 = 评审通过 ✅

契约文档已合入：`docs/design/proposals/calendar-adapter-contract.md`（能力矩阵模板、失败语义、
隐私档模板）。属纯文档包，命令门禁以评审通过替代（[gates.md](../plan/schedule/gates.md) 第 22 行）。

### 2. M6.1 镜像与同步引擎 / M6.2 三 provider 适配器 / M6.3 变化驱动重估 ✅

`external_mirror_store` 与同步引擎、Google / Microsoft / CalDAV 三适配器、评估触发与隐私语义
均已随 M6.0–M6.3 各包合入；证据见对应 PR 与 `spec/platform/store/external_mirror_*` 系列用例。

### 3. M6.4 真机验证与 v0.4.0 发版 ⏳

#86 仍在进行。当前真实状态：**Microsoft Graph 一家在单一集合上跑完了完整一轮**
（全量、增量、改期/取消/物删除、重建、三条时间边界），待独立核验方复核；
**Google 一家为零证据**（原有证据跨两个日历、不能拼成一次 round-trip，已整体作废并移出证据目录）；
CalDAV 未实测。因此「至少两 provider 真机全绿」不成立，v0.4.0 尚不具备发版条件。

**验证装置**：`spec/orchestration/calendar/live_round_trip_spec.cr` 的 7 个真机用例覆盖
全量、增量（delta 路径）、增量对账（改期/取消/完成/物删除）、游标失效重建与三条时间边界；
无凭据时全部按 `Spec::ExamplePending` 呈现，不会假绿。
操作手册见 [process/calendar-live-check.md](../process/calendar-live-check.md)
（凭据只走环境变量或 spec 侧 `.env.test`、标记事件 UID 表、分支判读口径、证据如何写回本表）。

**证据一致性硬约束**：同一 provider 的全部 round-trip 证据必须来自**同一个** `collection_id`。
`ruby tools/live_calendar_report.rb` 会逐行印出集合，并在混集合时以非零退出码拒绝出表
（回归见 `tools/tests/process/test_live_calendar_report.rb`）。下表凡未满足该约束的格子一律记
「待重测」，不再保留 ✅。

证据表（未实测/待重测不得计入验收）：

| Provider | 全量建立镜像 | 增量：改期 | 增量：取消 | 增量：完成 | 游标失效重建 | 物删除 | DST 缺口 | 秋季重复 | 全天跨时区 |
|---|---|---|---|---|---|---|---|---|---|
| Google Calendar | 未实测(1) | 未实测(1) | 未实测(1) | 未实测(1) | 未实测(1) | 未实测(1) | 未实测(1) | 未实测(1) | 未实测(1) |
| Microsoft Graph | ✅ 7 条(2) | ✅ 次日 15:00(2) | ✅ 增量删除(2) | ⚠️ 不支持 VTODO(2) | ✅ 重建 7 条一致(2) | ✅ 物理删除(2) | ✅ 接受分支①(2) | ✅ 同一 UTC(2) | ✅ DATE 不漂移(2) |
| CalDAV | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |

(0) **两条时间边界在 Graph 上只证一半（写清限制，不冒充全证）**：Graph 把夹具的时区一律
归一成 `timeZone=UTC` 的瞬时（`start.dateTime=2026-03-08T07:30:00Z`、`2026-11-01T05:30:00Z`），
引擎走的是「带偏移的绝对时刻」解析路径，**没走到**「无偏移墙钟 + IANA 时区 → 缺口/重复判定」
那条分支。所以 Graph 行只能证明「远端给出的瞬时原样保住、两轮不变、DATE 不漂移」，
`ambiguous_local_time` 恒为 `false` 是这条路径的真实结果，不是断言通过。
缺口/重复的引擎侧语义由 Google/CalDAV（返回 `TZID` 墙钟时）与 replay 用例覆盖。

(1) **Google：原有证据跨集合，已全部作废，现为零证据。** 逐文件核对当时 `tmp/live-calendar/google-*.json`：

| 证据文件 | `collection_id` | 资源数 |
|---|---|---|
| `google-baseline.json` | `48istohm5h38acq0ppuucacuk4@group.calendar.google.com` | 30 |
| `google-incremental.json` | 同上 | 30 |
| `google-rebuild.json` | 同上 | 30 |
| `google-dst-gap.json` | 同上 | 30 |
| `google-capabilities.json` | 同上 | — |
| `google-after-mutation.json` | `shiningray.nirvana@gmail.com` | 23 |
| `google-cancel-verdict.json` / `google-todo-verdict.json` | 后者为 `shiningray.nirvana@gmail.com` | — |
| `google-fall-back.json` / `google-all-day.json` / `google-dst-gap-branch.json` | 无 `collection_id`（分支载荷当时未写该字段） | — |

基线组（30 条，BitRabbit 日历）与 after-mutation（23 条，主日历）的快照互不相干，
「改期/取消/物删除经增量回流」从未在同一集合上被证明。先前本表写的「25 条」「119 条」两个数字
也都与现存证据文件不符（实际分别为 30 条与不存在该轮），一并作废。
这批文件已移到 `tmp/live-calendar/invalid/`（不进报告口径），Google 行的证据数回到 0。
重测要求：固定单一 `SEBAS_LIVE_COLLECTION`，删除 `<provider>-mirror.db*` 与旧证据后一次跑完
baseline → mutate → after-mutation → 三条时间边界，再由 `tools/live_calendar_report.rb` 出表。
重测需要新签发的 OAuth token（`https://www.googleapis.com/auth/calendar`，约 1 小时有效）。

(2) **Microsoft Graph：单一集合的完整一轮，2026-12-04T06:52–06:53Z 重跑。**
全部 `graph-*.json` 来自 `AAkALgAAAAAAHYQDEapmEc2byACqAC-EWg0AC-idb3Ko0E_SLtauVjqn4QAAAA9hmwAA`
（`/me/calendars` 的 Primary，`canEdit=true`），且分支类载荷自本次起都带 `provider` +
`collection_id`，报告不再把它们记成「缺失」：
baseline `full/synced` 7 条 `upserted=7`、incremental `delta/synced` 7 条 `upserted=0`、
after-mutation `delta/synced` 5 条（`upserted=1`、`deleted=2`）、rebuild `full` 7 条、
dst-gap `delta` 7 条、`dst-gap-branch` 接受分支（`start_at=2026-03-08T07:30:00Z`）、
`fall-back`（`2026-11-01T05:30:00Z`、`ambiguous_local_time=false`）、
`all-day`（`wall_start=2026-12-20`、`start_at` 空）。
改期目标 `2026-12-12T15:00:00Z`（**UTC**：夹具建档在 `Asia/Shanghai`，但 Graph 读回时把
`start` 归一成 `timeZone=UTC`，`mutate` 用回显的 `timeZone` 去 PATCH，所以实际改到 UTC 15:00，
即上海时间 23:00——契约测试里的假服务器原样回显时区，抓不到这个差异）；取消走 `POST /events/{id}/cancel`（202 → 事件随即不可见，
`graph-cancel-verdict.json` 记 `branch=removed_by_delta`）；物删除 `204`。
完成项按 `vtodo_read_mirror=unsupported` 记矩阵并落 `graph-todo-verdict.json`。
**Graph 的 UID 从哪里来（防证据与夹具错位）**：Graph 不接受调用方指定 `iCalUId`，
服务端重新生成，只有 `subject` 保留 `sebas-live-*` 标记。装置因此**从镜像已落库的原始载荷
反查**映射（`raw_payload.subject → iCalUId`，含已软删的行），不读 `<provider>-uid-map.json`
这类旁路文件——旁路文件会被任何一次 `seed` 或离线契约测试覆盖，一旦覆盖，断言就对着错误的
UID 跑。事后用同一反查逻辑交叉核验（临时脚本，不入库），六条夹具逐条对上：
`move …769F78EB8223`、`delete …A7F7FBBDA4FC`、`cancel …12A322342CA6`、
`dst-gap …7C08DAB52FF0`、`fall-back …06DFD8E00F6A`、`all-day …6A5D065973AA`，
基线各 1 行，改动后 delete/cancel 各 0 行。
**复核要求**：两处适配器改动（见下）仍需独立确认，且本门禁文档的作者与改动者是同一人，
按验收分离原则，Graph 这一行的 ✅ 需由独立核验方复核后才算终局。

**真机暴露的产品缺陷（2026-12-04，已修 + 有可证伪回归）**

1. `calendarView/delta` 不接受 `$top`。Graph 直接回 `400 ErrorInvalidUrlQuery`：
   「The '$top' parameter is not supported with change tracking over the 'CalendarView'
   resource as page size cannot be guaranteed」，页大小只能走 `Prefer: odata.maxpagesize`。
   修法：`src/orchestration/calendar/microsoft_graph_adapter.cr` 的
   `build_calendar_view_delta_url` 去掉 `$top`，新增 `calendar_view_prefer_headers`
   （与 `IdType="ImmutableId"` 合并在同一条 `Prefer` 头）。
   回归：`microsoft_graph_adapter_spec.cr` 的「expresses calendarView page size via
   Prefer: odata.maxpagesize, never `$top`」，移除修复后即红。
2. `@odata.deltaLink` 用 OData 键字面量描述集合
   （`/v1.0/me/calendars('AAkALg…')/calendarView/delta`），而构造请求用路径段形式，
   导致 `odata_link_scope_mismatch` 把合法链接判成越界。
   修法：`assert_path_within_prefix!` 先经 `expand_odata_key_path` 把 `('字面量')` 归一成
   `/字面量` 再比前缀；字面量含 `/` 直接判 `invalid_odata_link`。
   回归：同一 spec 的「accepts OData key-literal deltaLink … but still rejects links pointing
   at another collection」同时断言「指向别的集合仍被拒（`odata_link_scope_mismatch`，零请求外发）」
   与「字面量塞路径分隔符被拒」，证明不是放宽前缀。
3. `%2e%2e` / `%2f` 编码穿越能绕过同一个前缀守卫（复核发现，非真机暴露）。
   根因：`uri.path` 保持百分号编码原样，按字面比较段名看不见 `..`，于是
   `/calendarView/%2e%2e/%2e%2e/me/messages` 既过段检查也过前缀检查、请求真的发出（同源内）。
   修法：`assert_path_within_prefix!` 先经 `normalize_encoded_path` 把 `%2e` 解码成 `.`，
   `%2f` / `%5c` / `%25` 一律判 `invalid_odata_link`（会改变路径结构或允许二次编码）。
   回归：同一 spec 的「rejects percent-encoded traversal and separator smuggling in OData links」
   覆盖五种形态并断言零请求外发；移除修复后该例即红。属防御纵深加固——攻击面受同源约束，
   不涉及凭据外泄。

**能力矩阵（11 格）**：Google 一列现为「未实测」（原值随跨集合证据作废）；
Graph `AAkALg…9hmwAA` 实测：`vevent_read_mirror=supported`、`vtodo_read_mirror=unsupported`、
`valarm_preserve=supported`、`recurrence_master_and_exception=supported`、
`recurrence_lossless_cross_platform=unclaimed`、`incremental_cursor=supported`、
`conditional_write_probe=supported`、`server_rewrite_zero_diff=unclaimed`、
`bidirectional_full_sync=unsupported`、`change_push_hint=supported`、
`push_as_complete_changelog=unsupported`。
`conditional_write_probe` 由集合的 `accessRole`（Google）或 `canEdit`（Graph）推出：
可写集合 → `supported`，只读订阅 → `unsupported`，故矩阵值随所选集合变化，
引用时必须连同集合 id 一起记。

**链路事实（写进手册不掩盖）**：本机到 `www.googleapis.com` 的 TLS 握手间歇被重置，
实测 `curl` 连发 5 次有 2 次返回 `000`。装置对**只读 GET** 做退避重试（6 次），
非 GET 不重试以免改变协议语义；写操作靠 `tools/live_calendar_fixtures.rb` 的连接级重试完成。
另：一次 401 过期后引擎把集合置 `revoked` 并粘住，删掉
`tmp/live-calendar/<provider>-mirror.db` 才能重跑——产品面无恢复入口，本卡只记录，已开 #524 跟踪（凭据失效被当成管理员停用，共用一个 `enabled=0` 位）。

「至少两 provider 真机全绿」按 [wbs/m6-calendar-mirror.md](../plan/wbs/m6-calendar-mirror.md)
M6.4-WP1 的口径裁断：回放不计入；CalDAV 可顺延 v0.4.1，但 Google + Graph 两家必须真机全绿。
当前两家都无「单一集合、未被后续改动污染」的完整证据，故 **不发 v0.4.0**。

### 4. M6.5 对话式 TUI = 全链路通过 ✅（见下节证据）

`sebas tui` 的「启动 → 会话列表 → 选中 → 发送 → agent 回复 → 退出」在真实二进制上跑通；
审批问答与控制命令由自动化覆盖（真实 gateway + 真实 `App` + 真实 IPC），二进制级未手按，
见下节「未实测」。自动化侧共 31 例 TUI 用例：8 例 gateway 渠道 e2e（`tui_channel_spec.cr`）、
20 例状态/渲染/键位/审批（`console_spec.cr`）、3 例 App e2e（`app_spec.cr`）。

### 5. M6.6 运行性能基线 ✅

7 包已合入（含 #353 fork/join 基线）；结果结构可验证（`bench/reports/wp4-initial-report.md`、
`wp5-recovery-report.md`、`wp6-capacity-report.md`、`wp7-fork-join-report.md` 与 `bench/results/`，
对应 `spec/orchestration/fork/fork_join_benchmark_spec.cr`），不以未裁决阈值卡发版。

### 6. M6.7 分身生命周期归档 ⏳

- WP1 归档事务与存量回填（#410 / PR #504）：已合入。
- WP1b 生产装配 lifecycle（#505 / PR #512）：已合入。
- WP2 会话查询过滤与归档回放（#411 / PR #494）：已合入（`#503` 修 review 遗留）。
- WP3 `session.archived` 事件（#412 / PR #513）：已合入。
- WP4 TUI 三分区呈现 + 归档只读（#413）：**仍 open**，故本子期未完成。

## M6.5 提案 §8 验收（六条）

| # | 条目 | 结果 |
| --- | --- | --- |
| 1 | 路线 A（TUI 作为 `channel_type="tui"` 接入完整链路）评审通过 | ✅ 提案 #507 转 accepted-design |
| 2 | 事件契约（`transcript.appended` / `approval.*` / `tui.admission`）落地 | ✅ #265 / #267 / #412 |
| 3 | `/stop` 最小口径（无 redirect / 无协作式取消） | ✅ #266 |
| 4 | `/flush` 单桶 seal（不暴露 flush_all） | ✅ #266 |
| 5 | TUI 端零解析，命令原样作为 `tui.input` content | ✅ #269 |
| 6 | 端到端手动验收清单评审通过并逐项打勾 | ✅ 见下节（清单本体在受保护的提案文档里，见说明） |

> 说明：提案 `docs/design/proposals/tui-conversational-console.md` §8 的复选框清单本身
> 属 Proposal 文档，受 `tools/check_proposal_paths.rb` 的作者门禁（仅 Maintainer/Scribe 可改），
> 故本卡不改提案正文，而把逐项结果回写在本文件的验收表里；提案侧的打勾由 Maintainer 在本卡合并后补。

## M6.5-WP7 端到端手动验收（真实二进制）

拓扑：`bin/sebas.exe gateway --config <cfg>` + 本地 OpenAI 兼容 stub（`127.0.0.1:18099`，
返回固定文本「这是本地 stub 的回复」）+ `bin/sebas.exe tui --config <cfg>`。
按键经文件流注入（`type keys.bin | sebas.exe tui`），用 `ping` 间隔制造「发送 → 等回复 → 退出」的时序。

驱动命令（cmd）：

```bat
(type k_send.bin & ping -n 7 127.0.0.1 > nul & type k_quit.bin) | bin\sebas.exe tui --config <cfg>
```

实测结果：

| 验收项 | 证据 |
| --- | --- |
| 启动列出会话、选中显示历史 | 首帧含 `Sessions` 与 `agent:main:local:tui:operator`，主区显示历史 transcript |
| 输入框对 TUI 会话可编辑 | 底部 `> ` 提示行可输入；`Tab` 收起左栏后主区变宽 |
| 发送 `hello stub` → agent 回复 | `transcripts` 落 `user | hello stub`（id 5）与 `agent | 这是本地 stub 的回复`（id 6），同一秒提交 |
| 回复出现在对话流 | 18 帧输出中 **17 帧**含 `[agent] 这是本地 stub 的回复`（每次重绘整帧） |
| `q` 退出且不影响 gateway | TUI 进程 exit 0；退出后 `gateway` 进程仍在，后续 IPC 查询正常 |
| 静默丢事件靠对账补齐 | `spec/admin/tui/app_spec.cr` 的 tick 用例：直插 transcript 不广播，200 ms tick 内补齐且只渲染一次 |
| 审批问答（弹卡 → `y` 批准 → 工具继续） | `spec/admin/tui/app_spec.cr` 真实 gateway + 真实 `App`：`memory.save` 弹卡，`y` 后 `approved == true`；`n` 后 `false` |
| `/steer` `/stop` `/flush` 全链路 | `spec/platform/cli/control_commands_spec.cr`（`/stop` 三处边界、`/flush` seal_reason=flush、归档会话拒绝） |

### 未实测（诚实记录）

- **二进制级审批问答**：`y` 批准路径只在自动化 e2e（真实 gateway + 真实 `App` + 真实 IPC）中验证，
  未在真实终端里手按。原因：需要 agent 触发 L3 工具，而 stub provider 只返回固定文本。
- **多终端并发**：两个 TUI 同时连同一 gateway 未实测（spec 覆盖两 peer 不串会话的服务端行为）。
- **Linux/macOS 终端**：raw 模式走 `stty raw -echo` 分支，仅由 CI spec 覆盖，未在真机手动验证。
- **手动证据未入库**：本节的驱动命令是一次性脚本（`type keys.bin` + `ping` 控时序 + 本地
  OpenAI 兼容 stub），未提交进仓库；复核请按
  [tui-acceptance.md](../process/tui-acceptance.md) 的步骤在真实终端重跑。

## 待补小节（随 #86 完成 M6.4 时补）

- 真实 provider round-trip 记录（Google / Microsoft / CalDAV）。
- 能力矩阵验证与隐私档复核。
- v0.4.0 tag 动作与产物校验。
