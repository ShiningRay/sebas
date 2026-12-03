# M6.6-WP7 fork/join 快照、执行与汇聚首轮实测报告（ad-hoc）

> **NOT A BASELINE — 开发机 ad-hoc 脏树实测（`tree_state: dirty`、`contamination.status: unmeasured`），仅供首轮分段延迟剖析、四路径完整对账与边界护栏核验参考，严禁作为正式基线引用，亦不进入 `bench/results/`。**
> 工作包：M6.6-WP7（[#357](https://github.com/ShiningRay/sebas/issues/357)）｜契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §2、§6。

## 1. 运行环境与构建事实

| 字段 | 实测值 |
|---|---|
| `classification` / `tree_state` | `ad_hoc` / `dirty`（基于 `b2200c784300dd8193033773a71607010cdae003` 开发分支） |
| `build_flags` | `["--release"]` |
| `crystal_version` | `Crystal 1.22.1 [23828b0a40] (2026-10-23)` |
| `sqlite_version` | `3.54.1`（运行时链接 libsqlite3） |
| `lockfile_sha256` | `02dc7dbd87f4612bf933a9a4cdedb216b234825103227fe7488639fb7a7866cd` |
| `binary_sha256` | `7f5a2387bff01744d0e802895d7ff67e24ab9c5e2e34fb338b46b502266cab93` |
| `host_alias` / `os` / `arch` | `local-bench-host` / `windows`（`x64-mingw-ucrt`）/ `x64`（`logical_cores: 8`） |
| `disallowed_probes_excluded` | `{"temperature": false, "power": false}` |
| `contamination.status` | `unmeasured`（本地开发机，无独立后台负载基线） |

## 2. 零延迟对照（`provider_delay_ms=0`，1/3/8/16 成员 × 四路径 × 2 轮，共 32 次）

配置：`bench/scenarios/fork-join.json`（`parent_transcript_lines=40`、`snapshot_window=50`、`max_concurrent=3`、`tools=nil` 默认只读）。下表列各 `(成员数, 路径)` 2 轮中位数及总耗时 `[min..max]`：

| 成员数 | 路径 / `mode` | 终态 (`done/fail`) | `snapshot` (ms) | `execute` (ms) | `judge` (ms) | `join_write` (ms) | `memo_replay` (ms) | 总耗时中位 [min..max] (ms) |
|---:|---|---|---:|---:|---:|---:|---:|---|
| 1 | `success` / `all` | `settled` (1/0) | 0.076 | 1.405 | 0.171 | 0.433 | 0.067 | 2.085 [1.504..2.665] |
| 1 | `failure` / `all` | `failed` (0/1) | 0.073 | 0.041 | 0.111 | 0.549 | 0.078 | 0.774 [0.724..0.824] |
| 1 | `partial` / `allSettled` | `settled` (1/0) | 0.073 | 2.176 | 0.137 | 0.414 | 0.068 | 2.798 [2.301..3.296] |
| 1 | `timeout` / `any` | `expired` (0/1) | 0.065 | 0.000 | 0.080 | 0.774 | 0.174 | 0.919 [0.635..1.202] |
| 3 | `success` / `all` | `settled` (3/0) | 0.076 | 5.162 | 0.256 | 1.699 | 0.134 | 7.193 [5.570..8.815] |
| 3 | `failure` / `all` | `failed` (0/3) | 0.076 | 0.084 | 0.153 | 0.431 | 0.067 | 0.743 [0.743..0.743] |
| 3 | `partial` / `allSettled` | `settled` (2/1) | 0.079 | 4.432 | 0.162 | 0.548 | 0.078 | 5.221 [4.359..6.083] |
| 3 | `timeout` / `any` | `expired` (0/3) | 0.062 | 0.000 | 0.120 | 0.527 | 0.067 | 0.708 [0.699..0.717] |
| 8 | `success` / `all` | `settled` (8/0) | 0.109 | 13.513 | 0.397 | 0.666 | 0.074 | 14.686 [13.130..16.242] |
| 8 | `failure` / `all` | `failed` (0/8) | 0.086 | 0.177 | 0.214 | 1.128 | 0.080 | 1.606 [1.043..2.168] |
| 8 | `partial` / `allSettled` | `settled` (4/4) | 0.186 | 6.304 | 0.228 | 0.529 | 0.069 | 7.249 [5.887..8.610] |
| 8 | `timeout` / `any` | `expired` (0/8) | 0.084 | 0.000 | 0.177 | 3.017 | 0.141 | 3.278 [0.859..5.697] |
| 16 | `success` / `all` | `settled` (16/0) | 0.146 | 20.658 | 0.480 | 0.980 | 0.096 | 22.267 [21.106..23.427] |
| 16 | `failure` / `all` | `failed` (0/16) | 0.130 | 0.412 | 0.361 | 1.017 | 0.085 | 1.921 [1.867..1.975] |
| 16 | `partial` / `allSettled` | `settled` (8/8) | 0.139 | 11.642 | 0.386 | 0.830 | 0.079 | 12.998 [11.379..14.617] |
| 16 | `timeout` / `any` | `expired` (0/16) | 0.070 | 0.000 | 0.158 | 1.410 | 0.079 | 1.639 [1.127..2.151] |

## 3. 固定延迟 10ms 对照（`provider_delay_ms=10`，`max_concurrent=3`，32 次）

| 成员数 | `success` 总耗时 / `execute` (ms) | `failure` 总耗时 / `execute` (ms) | `partial` 总耗时 / `execute` (ms) | `timeout` 总耗时 / `execute` (ms) |
|---:|---:|---:|---:|---:|
| 1 | 12.487 / 11.830 | 11.643 / 10.726 | 12.035 / 11.436 | 0.774 / 0.000 |
| 3 | 38.028 / 36.834 | 32.507 / 31.650 | 34.857 / 34.147 | 0.666 / 0.000 |
| 8 | 99.447 / 98.018 | 86.010 / 84.596 | 93.570 / 92.453 | 0.726 / 0.000 |
| 16 | 199.704 / 198.416 | 172.856 / 170.631 | 181.890 / 180.222 | 1.070 / 0.000 |

### 关键发现

- **分段成本清晰**：在 16 成员（父窗口 40 行）下，`SnapshotBuilder` 仅耗时 `0.146 ms`、`Expectations#judge` 仅 `0.480 ms`、`JoinWriter#write` 仅 `0.980 ms`、`memo_replay` 仅 `0.096 ms`；零延迟下成本主要在每成员 2 次 transcript + 1 次 task SQLite 写入（`20.658 ms`）。
- **并发闸与执行模型实测事实**：当前生产 `Fork::Executor#run`（`src/orchestration/fork/executor.cr`）在 `input.count.times` 循环内同步调用 `acquire_slot`，因此 10ms 固定延迟组中 `execute` 随成员数线性按 `N × 10ms` 增长（1→3→8→16 对应 `11.8 → 36.8 → 98.0 → 198.4 ms`），`semaphore_wait_ms` 为 `0 ms`。本基线如实测得现状，不在基准卡内擅改生产并发语义。
- **超时闸门零无效执行**：`timeout` 路径（`deadline=0`）在派发前即拦停（`execute=0.0 ms`），`Expectations#judge` 落 `expired`，`JoinWriter#write` 写出 `outcome=expired` 报告且零遗留 `running` 任务。

## 4. 完整性、边界核验与未测项披露

- **全量对账通过**：64 次（448 成员）全部 `correctness_passed=true`、`member_tasks_complete=true`、`member_sessions_valid=true`、`l1_join_report_count=1`、`l2_member_transcripts_valid=true`、`l3_index_triples_valid=true`、`memo_replay_duplicate_ok=true`、`recover_idempotent_ok=true`，两份 `result-v1` 摘要全过 `bench-verify`。
- **能力衰减与 L3 审批边界（零绕过）**：全部 64 次均验证默认 `tools=nil` 衰减为 `["memory.search", "session.read"]`、显式越权请求（`fork` / `file.write`）被剔除进 `removed`、经 `executor.member_context`（`unattended=true, approval_mode="deny"`）调用 `SideEffect::Irreversible` 探针工具恒被 `Approvals` 门拒绝且 `l3_side_effects_executed=0`。
- **缺失与未测项**：
  - `outcome_paths_untested=[]`（`success`/`failure`/`partial`/`timeout` 四路径已全部实测）。
  - Windows 无 `/proc/self/status`，`resources.rss_start_mb` / `rss_end_mb` 均为 `null`（`rss_missing_reason` 已写明）；Linux 固定基准机上的 `clean` + `baseline` + `contamination.status=not_observed` 正式基线待 Maintainer 在固定机器按 [bench/README.md](../README.md) 执行入库 `bench/results/`。
