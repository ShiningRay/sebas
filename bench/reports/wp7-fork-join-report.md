# M6.6-WP7 fork/join 快照、执行与汇聚首轮实测报告（ad-hoc）

> **NOT A BASELINE — 开发机 ad-hoc 脏树实测（`tree_state: dirty`、`contamination.status: unmeasured`），仅供首轮分段延迟剖析、四路径完整对账与边界护栏核验参考，严禁作为正式基线引用，亦不进入 `bench/results/`。**
> 工作包：M6.6-WP7（[#357](https://github.com/ShiningRay/sebas/issues/357)）｜契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §2、§6。

## 1. 运行环境与构建事实

| 字段 | 实测值 |
|---|---|
| `classification` / `tree_state` | `ad_hoc` / `dirty`（基于 `be432134c725037ea2542fbd4b9db31cd70b588e` 整改分支） |
| `build_flags` | `["--release"]` |
| `crystal_version` | `Crystal 1.22.1 [23828b0a40] (2026-10-23)` |
| `sqlite_version` | `3.54.1`（运行时链接 libsqlite3） |
| `lockfile_sha256` | `02dc7dbd87f4612bf933a9a4cdedb216b234825103227fe7488639fb7a7866cd` |
| `binary_sha256` | `9fcb6373f980f0aa039c63b9a74f124137aef2ceed73dae626bc27f3a7f35ce4` |
| `host_alias` / `os` / `arch` | `local-bench-host` / `windows`（`x64-mingw-ucrt`）/ `x64`（`logical_cores: 8`） |
| `disallowed_probes_excluded` | `{"temperature": false, "power": false}` |
| `contamination.status` | `unmeasured`（本地开发机，无独立后台负载基线） |

## 2. 零延迟对照（`provider_delay_ms=0`，1/3/8/16 成员 × 四路径 × 2 轮，共 30 次）

配置：`bench/scenarios/fork-join.json`（`parent_transcript_lines=40`、`snapshot_window=50`、`max_concurrent=3`、`tools=nil` 默认只读）。口径说明：单成员（`m=1`）数学上无法产生混合 `done/failed` 的部分完成，故 `m=1` 自动跳过 `partial`（仅跑 3 路径），真实混合部分完成由 `m=3/8/16` 承担；`total_ms` 为包裹 `Executor#run` + 首次 `JoinWriter#write` 的真实端到端单调时钟耗时，`dispatch_ovh` 单独承载派发建任务/建 expectation/timeout 预取消等控制面开销。

| 成员数 | 路径 / `mode` | 终态 (`done/fail`) | `snapshot` (ms) | `execute` (ms) | `judge` (ms) | `join_write` (ms) | `dispatch_ovh` (ms) | `memo_replay` (ms) | 真实端到端中位 [min..max] (ms) |
|---:|---|---|---:|---:|---:|---:|---:|---:|---|
| 1 | `success` / `all` | `settled` (1/0) | 0.081 | 3.209 | 0.133 | 0.444 | 0.399 | 0.077 | 4.266 [2.664..5.868] |
| 1 | `failure` / `all` | `failed` (0/1) | 0.079 | 0.039 | 0.107 | 0.522 | 0.276 | 0.080 | 1.022 [0.980..1.064] |
| 1 | `timeout` / `any` | `expired` (0/1) | 0.077 | 0.000 | 0.080 | 0.493 | 0.399 | 0.070 | 1.049 [0.977..1.120] |
| 3 | `success` / `all` | `settled` (3/0) | 0.110 | 13.425 | 0.175 | 0.542 | 0.635 | 0.078 | 14.888 [14.494..15.282] |
| 3 | `failure` / `all` | `failed` (0/3) | 0.099 | 0.084 | 0.144 | 0.497 | 0.560 | 0.066 | 1.385 [1.242..1.527] |
| 3 | `partial` / `allSettled` | `settled` (2/1) | 0.099 | 8.607 | 0.213 | 0.664 | 0.561 | 0.084 | 10.144 [10.126..10.161] |
| 3 | `timeout` / `any` | `expired` (0/3) | 0.101 | 0.000 | 0.128 | 0.652 | 0.759 | 0.090 | 1.640 [1.279..2.000] |
| 8 | `success` / `all` | `settled` (8/0) | 0.131 | 31.874 | 0.413 | 0.754 | 0.974 | 0.093 | 34.146 [33.232..35.059] |
| 8 | `failure` / `all` | `failed` (0/8) | 0.107 | 0.187 | 0.258 | 0.668 | 0.808 | 0.080 | 2.028 [1.935..2.120] |
| 8 | `partial` / `allSettled` | `settled` (4/4) | 0.155 | 4.571 | 0.260 | 0.577 | 0.994 | 0.082 | 6.557 [6.278..6.836] |
| 8 | `timeout` / `any` | `expired` (0/8) | 0.075 | 0.000 | 0.161 | 0.803 | 1.196 | 0.094 | 2.234 [1.835..2.633] |
| 16 | `success` / `all` | `settled` (16/0) | 0.160 | 17.655 | 0.490 | 2.297 | 1.584 | 0.112 | 22.187 [18.807..25.566] |
| 16 | `failure` / `all` | `failed` (0/16) | 0.120 | 0.317 | 0.309 | 0.877 | 1.187 | 0.079 | 2.811 [2.731..2.890] |
| 16 | `partial` / `allSettled` | `settled` (8/8) | 0.171 | 9.832 | 0.394 | 0.894 | 1.497 | 0.101 | 12.789 [11.738..13.840] |
| 16 | `timeout` / `any` | `expired` (0/16) | 0.101 | 0.000 | 0.150 | 0.853 | 1.732 | 0.080 | 2.835 [2.736..2.934] |

## 3. 固定延迟 10ms 对照（`provider_delay_ms=10`，`max_concurrent=3`，30 次）

| 成员数 | `success` 总耗时 / `execute` (ms) | `failure` 总耗时 / `execute` (ms) | `partial` 总耗时 / `execute` (ms) | `timeout` 总耗时 / `dispatch_ovh` (ms) |
|---:|---:|---:|---:|---:|
| 1 | 13.052 / 11.768 | 11.890 / 10.660 | —（`m=1` 跳过 `partial`） | 1.463 / 0.450 |
| 3 | 36.469 / 34.981 | 34.801 / 31.715 | 38.563 / 36.886 | 1.245 / 0.513 |
| 8 | 110.697 / 108.556 | 87.750 / 84.278 | 103.185 / 100.946 | 1.500 / 0.851 |
| 16 | 234.923 / 232.277 | 171.664 / 168.469 | 202.834 / 199.356 | 2.702 / 1.269 |

### 关键发现

- **分段成本闭合**：在 16 成员（父窗口 40 行）下，`SnapshotBuilder` 约 `0.16 ms`、`Expectations#judge` 约 `0.49 ms`、`JoinWriter#write` 约 `0.85–2.30 ms`、`dispatch_overhead`（成员建任务、建 expectation 及 `timeout` 预取消 SQLite 写入）随成员数线性扩展（1→16 成员对应 `0.40 → 1.73 ms`），`memo_replay` 约 `0.08–0.11 ms`。
- **并发闸与执行模型实测事实**：当前生产 `Fork::Executor#run`（`src/orchestration/fork/executor.cr`）在 `input.count.times` 循环内同步调用 `acquire_slot`，因此 10ms 固定延迟组中 `execute` 随成员数线性按 `N × 10ms` 增长（1→3→8→16 对应 `11.8 → 35.0 → 108.6 → 232.3 ms`），`semaphore_wait_ms` 为 `0 ms`。本基线如实测得现状，不在基准卡内擅改生产并发语义。
- **超时闸门零无效执行**：`timeout` 路径（`deadline=0`）在派发前即拦停（`execute=0.0 ms`），`dispatch_overhead` 完整计入 16 成员建任务与预取消成本（`1.732 ms`），`Expectations#judge` 落 `expired`，`JoinWriter#write` 写出 `outcome=expired` 报告且零遗留 `running` 任务。

## 4. 完整性、边界核验与未测项披露

- **全量对账通过**：60 次（444 成员）全部 `correctness_passed=true`、`member_tasks_complete=true`、`member_sessions_valid=true`、`cross_session_violations=0`、`l1_join_report_count=1`（`role="system"`，父会话行数精确等于 `40 + 1`）、`l2_member_transcripts_valid=true`、`l3_index_triples_valid=true`（成员 `task_id` 无重复完整双射）、`memo_replay_duplicate_ok=true`、`recover_idempotent_ok=true`，两份 `result-v1` 摘要全过 `bench-verify`。
- **能力衰减与 L3 审批边界（零绕过）**：全部 60 次均验证默认 `tools=nil` 衰减为 `["memory.search", "session.read"]` 且与任务表持久化 `payload` 一致、显式越权请求（`fork` / `file.write`）被剔除进 `removed`、经 `executor.member_context`（`unattended=true, approval_mode="deny"`）调用 `SideEffect::Irreversible` 探针工具恒返回 `approval denied` + `unattended` 且 `l3_side_effects_executed=0`。
- **缺失与未测项**：
  - `outcome_paths_untested=[]`（`success`/`failure`/`partial`/`timeout` 四路径全部实测，`partial` 由 `m=3/8/16` 承担混合 `done/fail` 实测）。
  - Windows 无 `/proc/self/status`，`resources.rss_start_mb` / `rss_end_mb` 均为 `null`（`rss_missing_reason` 已写明）；Linux 固定基准机上的 `clean` + `baseline` + `contamination.status=not_observed` 正式基线待 Maintainer 在固定机器按 [bench/README.md](../README.md) 执行入库 `bench/results/`。
