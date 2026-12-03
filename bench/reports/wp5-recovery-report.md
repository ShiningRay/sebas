# M6.6-WP5 崩溃恢复成本与正确性首轮实测报告（ad-hoc）

> **NOT A BASELINE — 开发机 ad-hoc 脏树实测（`tree_state: dirty`、`contamination.status: unmeasured`），仅供首轮强杀重启正确性与历史量缩放趋势参考，严禁作为正式基线引用，亦不进入 `bench/results/`。**
> 工作包：M6.6-WP5（[#355](https://github.com/ShiningRay/sebas/issues/355)）｜契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §2、§3.1、§6。

## 1. 运行环境、强杀边界与构建事实

- **真实强杀机制（`real_process_kill`）**：子进程 A（`recovery_cli --phase seed-and-hold`）在隔离目录构造可复现崩溃点（5 类未完成批次 + 已完成历史 + 中断任务），保持 SQLite WAL 活跃连接未关闭并输出 `READY_TO_KILL`；外层编排器 `bench/bin/bench-run-recovery` 立即发送不可拦截的 `Process.kill("KILL", pid)`（Windows `TerminateProcess`）并回收子进程；随后启动全新独立进程 B（`recovery_cli --phase recover`）重开同一 WAL 库执行 `store.recover!` → `Recovery.recover_stale` → 未完成 intent 幂等重放 → `registry.recover_dispatch` → 排空与全量对账。
- **跨进程时钟口径（§3.1）**：全部恢复阶段耗时均在重启后的独立进程 B 单调时钟域内测得（`clock_domain: monotonic_single_process`、`cross_process_merged: false`），绝不跨进程相减。

| 字段 | 实测值 |
|---|---|
| `classification` / `tree_state` | `ad_hoc` / `dirty`（基于 `1c94b894056384212875e727c8e10ec2fd12607a` 开发分支） |
| `build_flags` | `["--release"]` |
| `crystal_version` | `Crystal 1.22.1 [23828b0a40] (2026-10-23)` |
| `sqlite_version` | `3.54.1`（运行时链接 libsqlite3） |
| `lockfile_sha256` | `02dc7dbd87f4612bf933a9a4cdedb216b234825103227fe7488639fb7a7866cd` |
| `binary_sha256` | `3c0d642b614f59f82e09729ef3ce35a6998a6604fb0272de75f221dbcd4b6df5` |
| `host_alias` / `os` / `arch` | `local-bench-host` / `windows`（`x64-mingw-ucrt`）/ `x64`（`logical_cores: 8`） |
| `disallowed_probes_excluded` | `{"temperature": false, "power": false}` |
| `contamination.status` | `unmeasured`（开发机无独立后台负载基线） |

## 2. 历史量三档位真实强杀重启实测（交错 3 轮，共 9 次）

配置：`bench/scenarios/recovery.json`（`sessions=8`、`active_sessions=8`、`execution_concurrency=4`、`seed=42`、`provider_delay_ms=0`）。三档位规模：
- `small`：已完成历史 20 批 + 未完成 22 批（queued 12 / collecting 3 / running-not-started 3 / running-lost-cb 2 / running-dispatched 2）+ 中断任务 10；
- `medium`：已完成历史 100 批 + 未完成 100 批（queued 60 / collecting 12 / running-not-started 12 / running-lost-cb 8 / running-dispatched 8）+ 中断任务 40；
- `large`：已完成历史 300 批 + 未完成 300 批（queued 180 / collecting 36 / running-not-started 36 / running-lost-cb 24 / running-dispatched 24）+ 中断任务 120。

### 2.1 原始多轮摘要

| `run_id` | 档位 | 未完成批 / 任务 | 允许重派 / fail-closed | OS 强杀 (ms) | 开库 `reopen` (ms) | `task` + `stale` + `replay` + `kick` (ms) | `drain` (ms) | 恢复总计 (ms) | SQLite 前 → 后 (B) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `wp5-kill-small-r1` | `small` | 22 / 10 | 18 / 2 | 3.126 | 2.275 | 0.158 + 1.659 + 0.582 + 1.263 | 12.652 | 18.589 | 4,599,528 → 4,599,528 |
| `wp5-kill-small-r2` | `small` | 22 / 10 | 18 / 2 | 2.903 | 2.178 | 0.157 + 1.732 + 0.653 + 1.889 | 10.565 | 17.173 | 4,599,528 → 4,599,528 |
| `wp5-kill-small-r3` | `small` | 22 / 10 | 18 / 2 | 9.101 | 2.902 | 0.237 + 1.777 + 0.601 + 1.329 | 46.441 | 53.287 | 4,599,528 → 4,599,528 |
| `wp5-kill-medium-r1` | `medium` | 100 / 40 | 84 / 8 | 5.412 | 3.480 | 0.215 + 5.982 + 3.286 + 2.984 | 77.335 | 93.283 | 4,861,600 → 4,959,904 |
| `wp5-kill-medium-r2` | `medium` | 100 / 40 | 84 / 8 | 3.204 | 3.625 | 0.245 + 8.496 + 2.323 + 1.567 | 69.953 | 86.209 | 4,861,600 → 4,959,904 |
| `wp5-kill-medium-r3` | `medium` | 100 / 40 | 84 / 8 | 3.051 | 4.490 | 0.272 + 5.915 + 1.952 + 1.679 | 79.282 | 93.591 | 4,861,600 → 4,959,904 |
| `wp5-kill-large-r1` | `large` | 300 / 120 | 252 / 24 | 3.462 | 3.519 | 0.285 + 26.736 + 5.370 + 1.781 | 191.090 | 228.780 | 5,660,320 → 5,803,680 |
| `wp5-kill-large-r2` | `large` | 300 / 120 | 252 / 24 | 3.251 | 5.051 | 0.460 + 27.729 + 6.748 + 2.002 | 216.710 | 258.699 | 5,660,320 → 5,803,680 |
| `wp5-kill-large-r3` | `large` | 300 / 120 | 252 / 24 | 3.027 | 4.958 | 0.654 + 25.750 + 7.726 + 2.555 | 203.176 | 244.820 | 5,660,320 → 5,803,680 |

### 2.2 恢复耗时与历史量缩放比较

| 档位 | 未完成批倍数（相对 `small`） | 恢复总计中位数 (ms) | 总计倍数 | `stale_scan` 中位数 (ms) | `drain` 中位数 (ms) | SQLite 总尺寸增幅 (B) |
|---|---:|---:|---:|---:|---:|---:|
| `small`（22 批 / 10 任务） | 1.00× | 18.589 | 1.00× | 1.732 | 12.652 | 0 |
| `medium`（100 批 / 40 任务） | 4.55× | 93.283 | 5.02× | 5.982 | 77.335 | +98,304 |
| `large`（300 批 / 120 任务） | 13.64× | 244.820 | 13.17× | 26.736 | 203.176 | +143,360 |

- 从 `small` 到 `large`（未完成批 ×13.64、历史总批 ×14.29、任务 ×12.0），恢复总耗时中位数由 `18.589 ms` 增长至 `244.820 ms`（×13.17），整体呈线性 O(N) 扩展，主要成本集中在重派批次排空（占总恢复 68%–83%）与 `stale_scan`（占 6%–11%）；`small-r3` 出现一次 53.287 ms 开发机后台抖动，如实保留。

## 3. 幂等契约对照与正确性对账证据

9 轮真实 OS 强杀重启全部 `summary.correctness_passed=true`、`reconciliation.passed=true`、`failures=[]`，9 份摘要全过 `ruby bench/bin/bench-verify`，仓库外 `--artifacts-root` 9 轮落盘后裁剪保留最近 5 轮：

- **契约允许重派（全数恰一次执行）**：`small`/`medium`/`large` 分别重派并完成 `18` / `84` / `252` 个批次（`queued` + `collecting` 恢复封存 + `running_not_started` 回退重派），对应外部投递 `post_recovery_deliveries_total` 精确为 `18` / `84` / `252`，中断任务 `10` / `40` / `120` 全部续跑收敛 `done`。
- **禁止重复的已完成与未知态副作用（全数为 0 违规）**：
  - 已完成历史（20 / 100 / 300 批）与回调丢失已完成批（2 / 8 / 24 批）：`completed_history_replayed=0`、`lost_cb_replayed=0`、`mutated_history_settled_at=0`；
  - `running` 且 `intent=dispatched` 批（2 / 8 / 24 批）：全部 fail-closed 收敛 `failed`，其中已落库 `memo=done:` 的 1 / 4 / 12 条经真实 `MessageSendTool` 持久 memo 短路零重发（`memo_short_circuited_replays=1/4/12`），处于 `memo=intent` 未知态的 1 / 4 / 12 条返回 `interrupted` 零盲发（`fail_closed_unknown_sends=1/4/12`、`forbidden_unknown_send_deliveries=0`）；
  - 全库对账：`duplicate_member_rows=0`、`orphan_empty_batches=0`、`cross_session_mismatches=0`、`wrong_settled_at_batches=0`、`requeue_clock_clear_violations=0`、`collecting_clock_violations=0`、`forbidden_duplicate_deliveries=0`。

## 4. 平台采样缺失与未测项披露

- **缺失采样（非静默置 0）**：Windows 宿主机无 `/proc/self/status`，`resources.rss_start_mb` / `rss_end_mb` 均为 `null`（`rss_missing_reason: "rss sampling unavailable on this platform (no /proc/self/status)"`）；`machine` 3 项（`cpu_model`、`memory_total_bytes`、`filesystem`）及 `background_load`（五项）在 Windows 探针中均为 `null` 并写明 `missing_fields`。
- **未测项**：
  - Linux 固定基准机上的 `clean` + `baseline` + `contamination.status=not_observed` 正式基线运行与 RSS 自动采集待 Maintainer 在指定机器按 [bench/README.md](../README.md) 流程执行后入库 `bench/results/`。
  - 100 会话容量扫描归 M6.6-WP6（#356），fork/join 基线归 WP7（#357），本报告不作外推。
