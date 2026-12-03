# M6.6-WP4 首轮端到端实测报告（ad-hoc）

> 工作包：M6.6-WP4（[#354](https://github.com/ShiningRay/sebas/issues/354)）｜契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §4、§6。
> 口径声明：本报告全部数据来自开发工作站 `ad_hoc`（`tree_state: dirty`、`contamination.status: unmeasured`）多轮实测，**非正式基线**，不进入 `bench/results/`；固定延迟组结果仅用于验证 Pool 并发上限与 open-loop 排空行为，**不把固定 provider 延迟称为平台性能**。

## 1. 运行环境与构建事实

| 字段 | 实测值 |
|---|---|
| `classification` / `tree_state` | `ad_hoc` / `dirty`（基于 `19a68e01b9a921dcc98f6960e2c1218e9405442a` 开发分支） |
| `build_flags` | `["--release"]` |
| `crystal_version` | `Crystal 1.22.1 [23828b0a40] (2026-10-23)` |
| `sqlite_version` | `3.54.1`（由运行时链接 libsqlite3 `SELECT sqlite_version()` 返回） |
| `lockfile_sha256` | `02dc7dbd87f4612bf933a9a4cdedb216b234825103227fe7488639fb7a7866cd` |
| `binary_sha256` | `158546f10a6fbc85d35932e40694772ba75ab8625fee696a6063d2f7eeb77e2a` |
| `host_alias` / `os` / `arch` | `local-bench-host` / `windows`（`x64-mingw-ucrt`）/ `x64` |
| `logical_cores` | `8` |
| `disallowed_probes_excluded` | `{"temperature": false, "power": false}` |
| `contamination.status` | `unmeasured`（本地开发机，无独立后台负载基线） |

## 2. 场景 1：端到端突发（`bench/scenarios/e2e-burst.json`）

配置：`sessions=8`、`active_sessions=8`、`execution_concurrency=4`、`burst_size=80`、`message_bytes=256`、`workload_mode=open_loop`、`seed=42`、`duplicate_probes=4`。零延迟对照（`delay=0ms`）与固定延迟（`delay=25ms`）按 `r1/r2/r3` 交错执行，另加 1 轮受控失败（`failure_every=8`）。

### 2.1 原始多轮摘要

| `run_id` | 延迟 / 失败 | `admitted` / `completed` / `failed` | `admit_ms` | `drain_ms` | 注入末在途 | `throughput` (msg/s) | `p50` / `p95` / `p99` (ms) | Pool 峰值/上限 | SQLite 增量 (B) |
|---|---|---:|---:|---:|---:|---:|---|---:|---:|
| `wp4-burst-zero-r1` | `0ms` / 关 | 80 / 80 / 0 | 184.106 | 0.050 | 0 | 434.416 | 0.977 / 2.503 / 52.015 | 1 / 4 | 4,191,064 |
| `wp4-burst-zero-r2` | `0ms` / 关 | 80 / 80 / 0 | 115.868 | 0.049 | 0 | 690.143 | 0.853 / 3.013 / 9.948 | 1 / 4 | 4,191,064 |
| `wp4-burst-zero-r3` | `0ms` / 关 | 80 / 80 / 0 | 127.302 | 0.052 | 0 | 628.172 | 0.956 / 2.670 / 9.868 | 1 / 4 | 4,191,064 |
| `wp4-burst-d25-r1` | `25ms` / 关 | 80 / 80 / 0 | 37.549 | 531.435 | 76 | 140.601 | 271.092 / 503.124 / 529.396 | 4 / 4 | 4,215,736 |
| `wp4-burst-d25-r2` | `25ms` / 关 | 80 / 80 / 0 | 39.399 | 525.781 | 76 | 141.548 | 267.110 / 499.950 / 525.330 | 4 / 4 | 4,215,736 |
| `wp4-burst-d25-r3` | `25ms` / 关 | 80 / 80 / 0 | 54.743 | 525.610 | 76 | 137.847 | 272.861 / 499.101 / 525.726 | 4 / 4 | 4,215,736 |
| `wp4-burst-fail8-r1` | `0ms` / 每 8 次 | 80 / 70 / 10 | 133.477 | 0.054 | 0 | 599.111 | 1.041 / 2.666 / 10.321 | 1 / 4 | 4,191,088 |

### 2.2 多轮离散程度与关键观察

- **零延迟对照组（3 轮）**：`p50` 0.853–0.977 ms（中位 0.956 ms），`p95` 2.503–3.013 ms（中位 2.670 ms），吞吐 434.4–690.1 msg/s（中位 628.2 msg/s）；`r1` 出现一次 52.015 ms 单点尾延迟（开发机后台/WAL 抖动），如实保留。
- **固定延迟 25ms 组（3 轮）**：注入耗时 37.5–54.7 ms，注入结束时 `76/80` 条仍在途（open-loop 不随完成速度降载）；排空 525.6–531.4 ms（理论下界 `80 × 25ms / 4 = 500ms`），吞吐 137.8–141.5 msg/s（极差 2.6%），Pool 并发峰值稳定命中 `4 / 4` 且无超限。
- **受控失败（`failure_every=8`）**：80 条中 70 条 `done`、10 条 `failed`，`db_batches_failed=10`、`db_inputs_failed=10`、`provider_error_turns=10`、全部 80 批具备 `dispatched_at` 与 `settled_at`、`correctness_passed=true`。

## 3. 场景 2：端到端持续低频（`bench/scenarios/e2e-sustained.json`）

配置：`sessions=8`、`active_sessions=8`、`execution_concurrency=4`、`arrival_rate_msg_per_sec=8.0`、`warmup_seconds=1`（8 条预热）、`duration_seconds=5`（40 条测量窗）、`message_bytes=256`、`seed=42`。

| `run_id` | 延迟 | 输入 / 完成速率 (msg/s) | `drain_ms` | 峰值积压 | `p50` / `p95` / `p99` (ms) | 前后半窗 p95 漂移比 | Pool 峰值/上限 | SQLite 增量 (B) |
|---|---|---:|---:|---:|---|---:|---:|---:|
| `wp4-sustained-zero-r1` | `0ms` | 8.0 / 8.0 | 0.052 | 0 | 1.316 / 3.142 / 6.968 | 0.981 | 1 / 4 | 4,100,928 |
| `wp4-sustained-zero-r2` | `0ms` | 8.0 / 8.0 | 0.054 | 0 | 1.388 / 3.368 / 6.264 | 1.185 | 1 / 4 | 4,100,928 |
| `wp4-sustained-zero-r3` | `0ms` | 8.0 / 8.0 | 0.052 | 0 | 1.201 / 2.411 / 6.042 | 0.971 | 1 / 4 | 4,100,928 |
| `wp4-sustained-d25-r1` | `25ms` | 8.0 / 8.0 | 27.629 | 0 | 27.102 / 28.115 / 33.459 | 1.023 | 1 / 4 | 4,100,928 |
| `wp4-sustained-d25-r2` | `25ms` | 8.0 / 8.0 | 28.550 | 0 | 27.156 / 28.699 / 33.697 | 0.995 | 1 / 4 | 4,100,928 |

- 零延迟 3 轮离散度：`p50` 1.201–1.388 ms，`p95` 2.411–3.368 ms，前后半窗 p95 漂移比 0.971–1.185，无慢性积压（窗口峰值积压均为 `0`）。
- 固定延迟 25ms 2 轮离散度：`p50` 27.102–27.156 ms，`p95` 28.115–28.699 ms（扣除 25ms provider 延迟后与零延迟对照一致），输入/完成速率均保持 `8.0 / 8.0 msg/s`。

## 4. 正确性对账、缺失项与未测项披露

- **对账全过**：12 轮全部 `summary.correctness_passed=true`、`reconciliation.passed=true`、`failures=[]`、`ordering_violations=0`、`crosstalk_transcripts=0`、`cross_session_mismatches=0`、`orphan_empty_batches=0`、`db_batches_running=0`、`db_batches_pending=0`，且 12 份摘要全部通过 `ruby bench/bin/bench-verify`；仓库外 `--artifacts-root` 12 轮落盘后正确裁剪为最近 5 轮。
- **平台采样缺失（非静默置 0）**：
  - `resources.rss_start_mb` / `rss_end_mb` 均为 `null`（`rss_missing_reason: "rss sampling unavailable on this platform (no /proc/self/status)"`）；Linux 固定基准机将经 `/proc/self/status` `VmRSS` 自动采集。
  - `machine.cpu_model`、`memory_total_bytes`、`filesystem` 及 `background_load` 五项在 Windows 元数据探针中为 `null`，均已按 `missing_fields` 写明原因。
- **未测项**：
  - 正式 `clean` + `baseline` 基线尚未在指定 Linux 固定基准机运行与验收，待 Maintainer 在固定机器按 [bench/README.md](../README.md) 流程执行后入库 `bench/results/`。
  - 100 会话容量扫描归 M6.6-WP6（#356），崩溃恢复归 WP5（#355），fork/join 归 WP7（#357），本报告不作外推。
