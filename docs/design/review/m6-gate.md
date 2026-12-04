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

#86 仍在进行：Google 一家的 round-trip 与能力矩阵已实测，Microsoft Graph 未跑，
tag 动作未执行。本小节状态是 **未完成**，因此 v0.4.0 尚不具备发版条件。

**验证装置**：`spec/orchestration/calendar/live_round_trip_spec.cr` 的 7 个真机用例覆盖
全量、增量（delta 路径）、增量对账（改期/取消/完成/物删除）、游标失效重建与三条时间边界；
无凭据时全部按 `Spec::ExamplePending` 呈现，不会假绿。
操作手册见 [process/calendar-live-check.md](../process/calendar-live-check.md)
（凭据只走环境变量或 spec 侧 `.env.test`、标记事件 UID 表、分支判读口径、证据如何写回本表）。

证据表（空 = 未实测，不得计入验收）：

| Provider | 全量建立镜像 | 增量：改期 | 增量：取消 | 增量：完成 | 游标失效重建 | 物删除 | DST 缺口 | 秋季重复 | 全天跨时区 |
|---|---|---|---|---|---|---|---|---|---|
| Google Calendar | ✅ 25 条(1) | ✅ 次日 15:00(3) | ✅ 增量删除(3) | ⚠️ 不支持 VTODO(4) | ✅ 重建 id 集一致(2) | ✅ 物理删除(3) | ✅ 接受分支①(5) | ✅ 同一 UTC(6) | ✅ DATE 不漂移(7) |
| Microsoft Graph | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| CalDAV | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |

(1) 2026-12-04 真机：Google Calendar `shiningray.nirvana@gmail.com`（主日历），`SEBAS_LIVE_STAGE=baseline`，
`crystal spec -e "真机 round-trip（M6.4-WP1 #86）"` 一次进程跑 8 例 → `8 examples / 0 failures /
1 pending`（pending 的是 after-mutation），证据 `tmp/live-calendar/google-baseline.json`：
`report_status=synced`、`mode=full`、镜像 25 条资源、`upserted=25`、游标前推、原文 sha256 与库内自洽。

> 口径说明：这里 25 条是**新建镜像首轮完整同步**的结果；早期一次同名用例记录过 119 条，
> 那是旧镜像历次增量累积后的规模，两者不是同一口径，不可直接对比。

(2) 同批 `mode=full` 重建：清游标后全量重建的 id 集与基线逐条相等，且游标重新前推。
增量路径本身：`google-incremental.json` 为 `mode=delta`、`status=synced`、`upserted=0`、
基线 id 集无缺失。同日另有一次 delta 轮询返回 `status=unknown`（未记错误码），随后两轮均
`synced`，引擎按 fail-closed 不前进游标，属可恢复抖动，照实记录不掩盖。
(3) 夹具 `sebas-live-*` 由 `tools/live_calendar_fixtures.rb` 导入（6 个 VEVENT），
`mutate --apply` 改远端后再跑 `SEBAS_LIVE_STAGE=after-mutation` 的单例
（`crystal spec -e "改期/取消/完成/物删除"` → `1 example / 0 failures / 0 pending`）。
首次对账轮（2026-12-04T04:33Z）记录 `mode=delta`、`status=synced`、`upserted=1`、`deleted=2`、
镜像 23 条；为验证用例可重跑又跑了一轮，改动已被上一轮吃掉，`upserted=0`、`deleted=0`，
证据文件保留最后一轮。
- 改期：`sebas-live-move` 的 `start_at` 从基线 `2026-12-11T10:00:00+08:00` 变为
  `2026-12-12T15:00:00+08:00`，与基线不同即证增量把远端改动带了回来；
- 物删除：`sebas-live-delete` 在镜像里不再有 live 实例；
- 取消：Google 适配器把 `cancelled` 当删除处理，镜像里不再有 `sebas-live-cancel`，
  `google-cancel-verdict.json` 记 `branch=removed_by_delta`。
  该形态与「保留原文 `STATUS:CANCELLED`」并列合法，判读口径见手册 §3；
  取消项不靠「本轮 `deleted ≥ 1`」判定（重跑必为 0），只断言没有存活实例。
(4) **完成项判 unsupported**：`src/orchestration/calendar/google_calendar_adapter.cr` 的能力矩阵
硬编码 `vtodo_read_mirror: unsupported`（Google 日历 API 不含 VTODO，待办走 Tasks），
真机实测 `google-capabilities.json` 与该声明一致。装置不再要求造 VTODO 夹具，改为断言
镜像里没有 TODO 被冒充成事件，并落 `google-todo-verdict.json`（`verdict=unsupported`）。
VTODO 完成对账在 Graph / CalDAV 两家再验。
(5) DST 缺口：夹具 `sebas-live-dst-gap` 用显式偏移 `2026-03-08T02:30:00-05:00`
（America/New_York），Google 归一后返回 `07:30Z`，引擎记
`start_at=2026-03-08T07:30:00Z`、`wall_start=2026-03-08T03:30:00`、`ambiguous_local_time=false`，
走「接受分支①」（UTC 不漂移、无 ±1h 伪造），`google-dst-gap-branch.json` 记 `branch=accepted`。
(6) 秋季重复：夹具 `2026-11-01T01:30:00-04:00` 两轮同步后
`google-fall-back.json` 为 `start_at=2026-11-01T05:30:00Z`、`ambiguous_local_time=true`，
两轮映射到同一 UTC 瞬时。
(7) 全天：date-only `2026-12-20`，镜像 `all_day=true`、`wall_start=2026-12-20`、`start_at` 为空，
跨时区不漂移（`google-all-day.json`）。

**能力矩阵（Google，11 格实测）**：`vevent_read_mirror=supported`、`vtodo_read_mirror=unsupported`、
`valarm_preserve=supported`、`recurrence_master_and_exception=supported`、
`recurrence_lossless_cross_platform=unclaimed`、`incremental_cursor=supported`、
`conditional_write_probe=supported`、`server_rewrite_zero_diff=unclaimed`、
`bidirectional_full_sync=unsupported`、`change_push_hint=supported`、
`push_as_complete_changelog=unsupported`（证据 `tmp/live-calendar/google-capabilities.json`）。
其中 `conditional_write_probe` 由集合的 `accessRole` 推出：`owner`/`writer` → `supported`，
订阅型只读日历（如公共节假日）→ `unsupported`。装置默认挑可写集合
（`spec/orchestration/calendar/live_round_trip_spec.cr` 的 `pick_collection`），
因此不经 `SEBAS_LIVE_COLLECTION` 指定时也不会误选只读订阅而把这一格记成 `unsupported`。

**链路事实（写进手册不掩盖）**：本机到 `www.googleapis.com` 的 TLS 握手间歇被重置，
实测 `curl` 连发 5 次有 2 次返回 `000`。装置对**只读 GET** 做退避重试（6 次），
非 GET 不重试以免改变协议语义；写操作靠 `tools/live_calendar_fixtures.rb` 的连接级重试完成。
另：一次 401 过期后引擎把集合置 `revoked` 并粘住，删掉
`tmp/live-calendar/<provider>-mirror.db` 才能重跑——产品面无恢复入口，本卡只记录，修复另开 issue。

「至少两 provider 真机全绿」按 [wbs/m6-calendar-mirror.md](../plan/wbs/m6-calendar-mirror.md)
M6.4-WP1 的口径裁断：回放不计入；CalDAV 可顺延 v0.4.1，但 Google + Graph 两家必须真机全绿。
当前只完成 Google 一家，故 **不发 v0.4.0**。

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
