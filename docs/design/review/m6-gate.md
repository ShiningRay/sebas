# M6 门禁记录（design.md §14 M6 展开勾稽，M6.5-WP7 #270 建立）

> 环境：Windows 11 x64、Crystal 1.22.3 (2026-11-13) `x86_64-pc-windows-msvc`、MSVC 14.44、
> sqlite3 3.45.1 导入库。本机无 `make`，下表四条以等价命令执行（命令列同时给出 `make` 目标名）。
> 本文件由 M6.5-WP7（#270）建立并承载 **M6.5 的端到端验收证据**；
> M6.4 期级门禁（v0.4.0 发版闸）随 #86 补齐其余小节。
>
> 最近一次全量复核：**2026-12-06，main `d1e619e`**（#508 / #524 / #546 合并之后）。
> 独立核验结论与整改状态见文末「独立核验与整改」节。

## 门禁调度四条

| 命令 | 本机等价命令 | 结果（2026-12-06，main `d1e619e`） |
| --- | --- | --- |
| `make format-check` | `crystal tool format --check` | 通过（exit 0，无输出） |
| `make spec` | `crystal spec` | `1020 examples, 1 failure, 2 errors, 10 pending` |
| `make lint` | `./bin/ameba` | `337 inspected, 7 failures` |
| `make release` | `crystal build --release -o bin/sebas src/main.cr` | 成功（`bin/sebas.exe` 6,919,168 B，exit 0） |

三条失败与本机环境相关，全部集中在 `spec/plugins/`，与 M6 各包改动无关：

- `spec/plugins/plugin_lifecycle_spec.cr:216`、`:360`：Windows 建符号链接被拒
  （`客户端没有所需的特权`，缺 `SeCreateSymbolicLinkPrivilege`）。
- `spec/plugins/runner_wp5_spec.cr:37`：后代进程清理断言（Windows 无 `sleep` 可执行文件）；
  同一用例在 CI Windows 上偶发以 `run_evloop` 崩溃形式出现（既有 flaky，见 #367 与 PR #517/#518 的 CI 记录）。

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

### 3. M6.4 真机验证与 v0.4.0 发版 ⏳（证据成立，tag 未执行 + 1 格待重测）

#86（M6.4-WP1）已随 PR #521 合并（2026-12-04T10:54:04Z）并以 COMPLETED 关闭；**v0.4.0 的 tag
与 Release 尚未创建**（`git tag` 仅有 v0.1.0–v0.3.0），按 gates.md「M6 侧的 tag 实际在 M6-W18
执行（M6.4-WP1 承载发版动作）」的口径，tag 是本门禁通过后由 minor 发版流程
（`.github/workflows/auto-release.yml` 的 `workflow_dispatch track=minor`）执行的**发版动作**，
不是本卡代码交付的一部分。当前真实状态：**Google 与 Microsoft Graph 各自在一个集合上跑完了
完整一轮**（全量、增量、改期/取消/物删除、重建、三条时间边界），两家证据分别见脚注 (1)(2)；
CalDAV 未实测；Google「全天跨时区」一格按脚注 (3) 记待重测。按 #86 的口径，Google + Graph
真机全绿即满足「至少两 provider」，CalDAV 可顺延 v0.4.0 之后（记入 §15.1）；但本表的数字由
实现者本人采集，**v0.4.0 的 tag 要等独立核验方复核后才打**。

**验证装置**：`spec/orchestration/calendar/live_round_trip_spec.cr` 的 8 个真机用例覆盖
全量、增量（delta 路径）、增量对账（改期/取消/完成/物删除）、游标失效重建与三条时间边界；
另有两例装置自检（证据读写、UID 反查必须显式失败）与一例凭据自检；
无凭据时全部按 `Spec::ExamplePending` 呈现，不会假绿。
操作手册见 [process/calendar-live-check.md](../process/calendar-live-check.md)
（凭据只走环境变量或 spec 侧 `.env.test`、标记事件 UID 表、分支判读口径、证据如何写回本表）。

**证据一致性硬约束**：同一 provider 的全部 round-trip 证据必须来自**同一个** `collection_id`。
`ruby tools/live_calendar_report.rb` 会逐行印出集合，并在混集合时以非零退出码拒绝出表
（回归见 `tools/tests/process/test_live_calendar_report.rb`）。下表凡未满足该约束的格子一律记
「待重测」，不再保留 ✅。

**证据分层与口径红线（M6.8-WP1 #528）**：本表**只放 L4 真机证据**（真实账户 + 真实往返），
L1 单元 / L2 录制回放 / L3 进程内假服务的证据一律不并入本表，另记在对应工作包小节或装置说明里。
写证据、PR 描述与能力矩阵时逐字执行三条红线（逐字引自 `docs/design/proposals/calendar-test-layering.md` §3；
契约 §10 由 Maintainer 落稿，落稿前以本段为准）：

- L2 通过**不得**写成「已与 Google/Graph 互通」；
- L3 通过**不得**写成「CalDAV 已验证」，只能写「协议层最小子集通过」；
- 唯有 L4 能支撑去掉 `experimental_unverified`（M6.4 门禁，口径不变）。

另有一条同性质红线：本机或 CI 的**二进制端到端不等于 L4**——它证明进程拓扑与接线，不证明与真实
provider 互通，证据强度按「L3 + 进程接线」记账（M6.5-WP7 那一节即属此类）。

**收口口径（Maintainer 2026-12-04 裁决）**：M6.8-WP1 以本段口径与手册写回落库为完成，PR #538 用
`Fixes #528` 关闭。契约 §10 的正文落稿受 `tools/check_proposal_paths.rb` 的作者门禁（`docs/design/proposals/`
只允许 Maintainer/Scribe 提交），草稿在分支 `docs/528-contract-s10`（commit `b1ee18a`）等 Maintainer 落稿；
该缺口作为合并后待办跟踪，不阻塞本卡关闭，也不因关闭而被视为已落稿。

证据表（未实测/待重测不得计入验收）：

| Provider | 全量建立镜像 | 增量：改期 | 增量：取消 | 增量：完成 | 游标失效重建 | 物删除 | DST 缺口 | 秋季重复 | 全天跨时区 |
|---|---|---|---|---|---|---|---|---|---|
| Google Calendar | ✅ 25 条(1) | ✅ 次日 15:00(1) | ✅ 增量删除(1) | ⚠️ 不支持 VTODO(1) | ✅ 重建 25 条一致(1) | ✅ 物理删除(1) | ✅ 接受分支①(1) | ✅ 同一 UTC、ambigu=true(1) | ⚠️ 待重测：`wall_start` 已断言，LA 侧交叉读取未做(1)(3) |
| Microsoft Graph | ✅ 7 条(2) | ✅ 次日 15:00(2) | ✅ 增量删除(2) | ⚠️ 不支持 VTODO(2) | ✅ 重建 7 条一致(2) | ✅ 物理删除(2) | ✅ 接受分支①(2) | ✅ 同一 UTC(2) | ✅ DATE 不漂移(2) |
| CalDAV | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |

(0) **两条时间边界在 Graph 上只证一半（写清限制，不冒充全证）**：Graph 把夹具的时区一律
归一成 `timeZone=UTC` 的瞬时（`start.dateTime=2026-03-08T07:30:00Z`、`2026-11-01T05:30:00Z`），
引擎走的是「带偏移的绝对时刻」解析路径，**没走到**「无偏移墙钟 + IANA 时区 → 缺口/重复判定」
那条分支。所以 Graph 行只能证明「远端给出的瞬时原样保住、两轮不变、DATE 不漂移」，
`ambiguous_local_time` 恒为 `false` 是这条路径的真实结果，不是断言通过。
缺口/重复的引擎侧语义由 Google/CalDAV（返回 `TZID` 墙钟时）与 replay 用例覆盖。

(1) **Google：单一集合的完整一轮，2026-12-04T09:38–09:59Z 采集。**
集合固定为 `shiningray.nirvana@gmail.com`（`accessRole=owner`，9 个日历里主日历），
采集前已删 `google-mirror.db*` 与旧证据，六个夹具重新导入后一次跑完：
baseline `full/synced` 25 条 `upserted=25`（09:38:30Z）、incremental `delta/synced` 25 条
`upserted=0`（09:43:53Z）、rebuild `full` 25 条（09:46:34Z）、dst-gap `delta` 25 条（09:49:16Z）、
after-mutation `delta/synced` 23 条（`upserted=1`、`deleted=2`，09:59:39Z）。
改期目标 `2026-12-12T15:00:00+08:00 tz=Asia/Shanghai`（Google 保留墙钟 + 偏移，与 Graph 的
UTC 归一是两条不同路径）；取消 `PATCH` 后 `status=cancelled`、随后被 delta 当删除吃掉，
`google-cancel-verdict.json` 记 `branch=removed_by_delta`；物删除 204。
`dst-gap-branch` 为接受分支（`start_at=2026-03-08T07:30:00Z`、`wall_start=2026-03-08T03:30:00`、
`wall_tz=America/New_York`）；**`fall-back` 这条是 Graph 证不到的分支**——Google 返回
`TZID` 墙钟，引擎真的标了 `ambiguous_local_time=true`（`start_at=2026-11-01T05:30:00Z`）；
`all-day` 为 `wall_start=2026-12-20`、`start_at` 空、`wall_tz=null`。
三条时间边界证据的对象 id（Google 事件 id / 标记 UID，便于复核者直接查远端或证据 JSON）：
`dst-gap` = `_edim4obj5lm6itj55li76t1dctgn0` / `sebas-live-dst-gap`，
`fall-back` = `_edim4obj5lm6itj55lj62r3c5lh62orb` / `sebas-live-fall-back`，
`all-day` = `_edim4obj5lm6itj55lgmor1dchgni` / `sebas-live-all-day`；
本轮全天用例只断言了 `wall_start=2026-12-20`（`wall_tz=null`），
**没有**再从 `America/Los_Angeles` 侧读一次做交叉；装置里已补该断言，但下一轮真机尚未执行
（本轮结束时读 token 已过期，不补造数据）。按本文件「凡未满足约束的格子一律记待重测」的口径，
上表该格自 2026-12-06 起改为「待重测」，不再保留 ✅——见 (3)。

(3) **全天跨时区 LA 侧交叉读取未做（2026-12-06 独立核验指出）**：Google 行「全天跨时区」一格
原先标 ✅，但脚注 (1) 自己写明「没有再从 `America/Los_Angeles` 侧读一次做交叉」。按
「未实测不得计入验收」的硬约束，该格改记**待重测**：已证的是「`DATE` 型全天事件建档后
`wall_start` 不漂移、`start_at` 为空、`wall_tz=null`」，未证的是「换 `America/Los_Angeles`
视角回读仍落在同一天」。补齐方式：恢复 Google 只读凭据后按
[process/calendar-live-check.md](../process/calendar-live-check.md) 跑一次 `all-day` 用例，
把两侧读数一并写回本表。
完成项按 `vtodo_read_mirror=unsupported` 记矩阵并落 `google-todo-verdict.json`。
能力矩阵 11 格见下表（`conditional_write_probe=supported` 依赖该集合可写）。

口径历史（不掩盖）：更早那批 `google-*.json` 跨了 `48istohm5h38acq0ppuucacuk4@group.calendar.google.com`
（30 条）与 `shiningray.nirvana@gmail.com`（23 条）两个日历，不能拼成一次 round-trip，
已整体作废并移到 `tmp/live-calendar/invalid/`，本轮是重测结果。

夹具侧的一个真实缺陷（本轮暴露并已修）：`b98988a` 之前脚本把标记名只写进 `iCalUID`，
而 Google 的 `q=` 不索引 `iCalUID`，于是 `list` 报「0 个」、`cleanup` 静默不删；
本轮导入的五个残留已按事件 id 手工删除（各有 204/410 回执），脚本改成把标记名同时写进
`summary` 并在 `q=` 落空时退回「宽时间窗扫描 + 前缀过滤」，契约测试
`tools/tests/process/test_live_calendar_fixtures.rb` 新增两条对应用例（去掉修复后四条红）。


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
这批 `graph-*.json` 采集于「证据里写 `uid_map` 快照」之前，故文件内没有该字段
（从头重跑会自动带上）；上面的映射由独立核验方直接用 `tmp/live-calendar/graph-mirror.db`
的 `raw_payload` 复算并复核一致，可复现方式：读该库
`SELECT raw_payload FROM external_mirror_resources WHERE provider='microsoft'`，
取 `subject` 以 `sebas-live-` 开头的行，用其 `iCalUID` 与证据 JSON 的 `instances[].uid` 对齐
（`subject` 是标记名，本身不是 UID）。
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

**能力矩阵（11 格）**：两家实测值完全一致（都是 `supported`/`unsupported`/`unclaimed` 三元），
分别为 Google `shiningray.nirvana@gmail.com`（`accessRole=owner`）与 Graph `AAkALg…9hmwAA`
（`canEdit=true`）：`vevent_read_mirror=supported`、`vtodo_read_mirror=unsupported`、
`valarm_preserve=supported`、`recurrence_master_and_exception=supported`、
`recurrence_lossless_cross_platform=unclaimed`、`incremental_cursor=supported`、
`conditional_write_probe=supported`、`server_rewrite_zero_diff=unclaimed`、
`bidirectional_full_sync=unsupported`、`change_push_hint=supported`、
`push_as_complete_changelog=unsupported`；CalDAV 未实测。
`conditional_write_probe` 由集合的 `accessRole`（Google）或 `canEdit`（Graph）推出：
可写集合 → `supported`，只读订阅 → `unsupported`，故矩阵值随所选集合变化，
引用时必须连同集合 id 一起记（装置已按 accessRole 自动判定，回归见
`live_round_trip_spec.cr` 的能力矩阵用例与 `writable_collection?`）。

**链路事实（写进手册不掩盖）**：本机到 `www.googleapis.com` 的 TLS 握手间歇被重置，
实测 `curl` 连发 5 次有 2 次返回 `000`。装置对**只读 GET** 做退避重试（6 次），
非 GET 不重试以免改变协议语义；写操作靠 `tools/live_calendar_fixtures.rb` 的连接级重试完成。
另：一次 401 过期后引擎曾把集合置 `revoked` 并粘住、只能删
`tmp/live-calendar/<provider>-mirror.db` 才能重跑——该缺陷已由 **#524 修复**（PR #555，合并
`7101845`）：凭据失效与运维停用分列（迁移 v13 新增 `auth_blocked` / `auth_failed_count` /
`last_auth_error` / `next_auth_probe_at`），凭据失效走 60s→1800s 指数退避并在到期后自动重试，
成功即清零；运维侧另有 `external.collections.restore`（IPC + `POST /api/v1/external.collections.restore`，
审计 `connector.restored`），恢复时游标保留。**本条不再需要删库规避**，下一轮真机可原地恢复。

「至少两 provider 真机全绿」按 [wbs/m6-calendar-mirror.md](../plan/wbs/m6-calendar-mirror.md)
M6.4-WP1 的口径裁断：回放不计入；CalDAV 可顺延 v0.4.1，但 Google + Graph 两家必须真机全绿。
当前 Google 与 Graph 两家都已在各自**单一集合**上跑完整一轮（脚注 (1)(2)），
满足「至少两 provider 真机全绿」的口径；CalDAV 顺延 v0.4.1 并记入 [§15.1](../spec/15-risks.md)。
`v0.4.0` 的 tag 属 minor 发布，由 Maintainer 在本 PR 合并、独立核验通过后按
[quickstart.md](../process/quickstart.md) 的 flow 执行，门禁文档不自行打 tag。

### 4. M6.5 对话式 TUI = 全链路通过 ✅（见下节证据）

`sebas tui` 的「启动 → 会话列表 → 选中 → 发送 → agent 回复 → 退出」在真实二进制上跑通；
审批问答与控制命令由自动化覆盖（真实 gateway + 真实 `App` + 真实 IPC），二进制级未手按，
见下节「未实测」。自动化侧共 48 例 TUI 用例：8 例 gateway 渠道 e2e（`tui_channel_spec.cr`）、
36 例状态/渲染/键位/审批（`console_spec.cr`）、4 例 App e2e（`app_spec.cr`）；控制命令另有
5 例（`control_commands_spec.cr`）。

### 5. M6.6 运行性能基线 ✅

7 包已合入（含 #353 fork/join 基线）；结果结构可验证（`bench/reports/wp4-initial-report.md`、
`wp5-recovery-report.md`、`wp6-capacity-report.md`、`wp7-fork-join-report.md` 与 `bench/results/`，
对应 `spec/orchestration/fork/fork_join_benchmark_spec.cr`），不以未裁决阈值卡发版。

### 6. M6.7 分身生命周期归档 ✅（代码合入口径，手验清单待办）

四包全部合入并关闭：WP1（#410 / PR #504）、WP1b（#505 / PR #512）、WP2（#411 / PR #494，
`#503` 修 review 遗留）、WP3（#412 / PR #513）、WP4（#413 / PR #526）。按 Maintainer
2026-12-04 裁决，WP4 以「代码合入」为完成（PR 用 `Fixes #413` 关闭）；下节手验清单 8 步与
#525 的引擎侧缺口（`on_archive` 接线、`dormant` 翻回、归档元数据暴露）是合并后待办，
不阻塞本卡关闭，也不因关闭而被视为已验收。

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

## M6.8 三包验收（2026-12-04 追加子期，tag 前置）

| 包 | issue | PR | 结果 |
| --- | --- | --- | --- |
| M6.8-WP1 测试分层契约 §10 与门禁口径回写 | #528 | #538 | ✅ 已合入；本文件上方「证据分层与口径红线」即其产物 |
| M6.8-WP2 CalDAV 进程内假服务与真传输集成 spec | #529 | #543 | ✅ 已合入（L3 进程内假服务，按红线**不得**写成「CalDAV 已验证」） |
| M6.8-WP3 Google/Graph fixture 外置与请求形状基线 | #530 | #544 | ✅ 已合入（L2 录制回放） |

口径：L2/L3 证据不并入本节上方的 L4 真机表；L3 通过只能写「协议层最小子集通过」。
仍未落稿的遗留：契约 §10 正文在分支 `docs/528-contract-s10`（`b1ee18a`）等 Maintainer 落稿，
属合并后待办（作者门禁：`docs/design/proposals/` 仅 Maintainer/Scribe 可改）。

## M6.9 三包验收（2026-12-04 追加子期，tag 前置）

| 包 | issue | PR | 结果 |
| --- | --- | --- | --- |
| M6.9-WP1 e2e 目录、入口与配置契约骨架 | #533 | #545 | ✅ 已合入（顶层 `e2e/`，不接入 CI 与 `make check`） |
| M6.9-WP2 静态隔离检查与 CI 接线 | #534 | #547 | ✅ 已合入（`e2e static` job：隔离性断言 + `--dry-run` 编译检查） |
| M6.9-WP3 首批 provider 用例与机读报告 | #535 | #548 | ✅ 已合入（真机报告只作 gate 辅助引用面，不入库、不带凭据） |

口径：e2e 不接入 CI（真实凭据不进 GitHub），#86 的人工验收口径不变。

## v0.4.0 发版前置核对（gates.md「M6 侧的 tag」条目）

| 前置 | 状态 | 证据 |
| --- | --- | --- |
| M6.5-WP7 端到端手动验收 | ✅ | 本文件「M6.5-WP7 端到端手动验收」节（真实二进制 + stub provider；未实测项已列） |
| M6.6-WP5–WP7 完成 | ✅ | #355/#356/#357，PR #489/#490/#492；报告见 `bench/reports/` |
| M6.7 四包验收 | ✅ | #410–#413，PR #504/#494/#513/#526（代码合入口径，手验待办见该节） |
| M6.8 三包验收 | ✅ | #528–#530，PR #538/#543/#544（见上节） |
| M6.9 三包验收 | ✅ | #533–#535，PR #545/#547/#548（见上节） |
| 两 provider L4 真机（CalDAV 可顺延 v0.4.1） | ⚠️ 有条件 | Google + Graph 单集合完整一轮；Google「全天跨时区」LA 侧交叉读取待重测（脚注 (3)），CalDAV 顺延并已登记 §15.1 第 15 条 |
| 调度四条 | ✅ | 本文件「门禁调度四条」（2026-12-06 全量复核） |
| §14 勾稽 | ✅ | 上述六条 + 本节 M6.8/M6.9 追加子期 |
| docs 同步 | ✅ | `ruby tools/check_docs.rb` → FAIL 0 / WARN 49 |
| 未实测项登记 §15.1 | ⚠️ 有条件 | 已登记 CalDAV（第 15 条）；本轮新增的 TUI/手验/基线类未实测见文末「独立核验与整改」待补条目 |
| v0.4.0 tag 与产物校验 | ⏳ 未执行 | 由 minor 发版流程（`auto-release.yml` `track=minor`）在本门禁通过后执行；tag 后需补 sha256 校验与 Linux 裸容器 `sebas version` 输出 |

## 独立核验与整改（2026-12-06，main `d1e619e`）

独立 Verifier（只读、独立上下文）按 gates.md B.3 五项 + M6 侧 tag 前置复核，结论**打回**（3 阻断 + 8 应修）。
本文件已按证据整改，整改后须再复核一轮；未闭合项不在本文件内自我认证。

阻断项处置：①「tag 不存在而 #86 已 COMPLETED」→ 已在 §3 写明 tag 是门禁通过后的发版动作
（`auto-release.yml track=minor`），不复用「卡已关闭」当「已发版」，是否接受此口径需 Maintainer 裁断；
②「§14 勾稽漏 M6.8/M6.9/发版前置」→ 已补上述三节；③「Google 全天跨时区标 ✅ 但 LA 侧未读」→
已改「待重测」并加脚注 (3)。

应修项处置：质量数字更新为 2026-12-06 实测（1020 examples / 337 inspected / 6,919,168 B）；
`runner_wp5_spec.cr:58`→`:37`；TUI 用例 31→48（另 5 例控制命令）；#524 口径回写 §3；M6.4/M6.7
状态与卡片状态、Maintainer 裁决对齐。仍未闭合：契约 §6.1/§7 未反映 #524 通道（提案面仅
Maintainer/Scribe 可改）、「产品面标实验/未验证」未接线（`experimental_unverified` 常量无消费者、
CalDAV 无 `verification_status`）、契约 §10 未落稿、`bench/results/` 无正式基线——均记 §15.1 第 16–20 条。
## M6.7-WP4 TUI 三分区与归档只读（#413）手动验收

前置同上一节（真实 `bin/sebas.exe gateway` + `bin/sebas.exe tui`，配置含 tui binding）。
构造归档会话：让 gateway 侧把某会话 `status` 置 `archived` 并写 `archived_path`
（GC 导出的 JSON 数组，schema 为 `{created_at, role, content}`），或用 `sessions.archive`
入口（若该部署启用了 lifecycle 归档）；没有现成入口时可直接对开发库执行：

```sql
UPDATE sessions SET status = 'archived', archived_path = 'archive/tui/operator.json'
 WHERE session_key = 'agent:main:local:tui:operator';
```

| # | 操作 | 期望 |
| --- | --- | --- |
| 1 | 启动后看左栏 | `─Active (n)` / `─Fork (running) (n)` / `─Archived (n · Ctrl-A)` 三分区；空分区不占行；分区内按会话键升序（`sessions.list` 不返回 `last_active_at`，时间倒序待 #525） |
| 2 | 按 `Ctrl-A` | Archived 折叠 ↔ 展开；折叠时只显示计数，展开后逐条列出 |
| 3 | 选中归档会话 | 横幅 `[ARCHIVED] 归档会话 · 只读` + 归档时刻 + 来源；主区为归档文件回放 |
| 4 | 在归档会话输入草稿并回车 | 状态行给出只读原因，输入保留、不发 `tui.input`（provider 一帧都不该被调用） |
| 5 | 选中运行中的分身会话 | 横幅 `[FORK] 运行中的分身 · 输入禁用` + `fork_id`/`member`；主区可读、不能发送 |
| 6 | 在分身会话按 `Ctrl-P` | 回到上一次选中的非分身上游会话；无目标时状态行说明原因 |
| 7 | 选中 dormant 会话 | 横幅 `[DORMANT] 休眠会话 · 仍可发送`；发送后 `last_active_at` 刷新 |
| 8 | 归档事件到达（`event.session.archived`） | 左栏立即重排（选中项所在分区自动展开）、当前选中转只读、草稿保留（仅当生产侧接线了 `on_archive`，见 #525；未接线时本步不可执行） |

> 本表是**待执行**清单：PR #526 只交付代码、自动化用例与清单本体，以上 8 步还没有人手工跑过，
> 合并前不记作已验收。第 8 步依赖生产侧 `on_archive` 接线（#525）；当前 main 上真实归档不会发事件，
> 只能按上面的 SQL 构造归档状态来覆盖第 3–7 步。

自动化侧覆盖（`spec/admin/tui/console_spec.cr` 与 `app_spec.cr`）：分区排序/计数、
折叠后选中项回可见区间、归档与分身只读判定、`mark_archived` 观察时刻与来源、
`fork_parts` 解析、三分区渲染与横幅文案、`Ctrl-A`/`Ctrl-P` 键位解码，
以及真实 gateway + IPC 的端到端用例「归档事件把会话推进 Archived 分区并转只读，
输入保留但不能发送」（含归档文件回放与「Enter 被拦住、provider 一次未被调用」）。

> 未实测项：多终端并发下的分区刷新、Linux/macOS 终端手按（与上一节同口径）。
> 已知产品缺口（不在本卡范围）：`archived_at` 列不存在、`archived_path`/`parent_session`
> 未经 `sessions.list` 暴露、`lifecycle.touch` 不把 dormant 翻回 active、
> `on_archive` 在生产装配里未接线——见 #525。
