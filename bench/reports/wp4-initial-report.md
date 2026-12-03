# M6.6-WP4 首轮端到端实测报告（ad-hoc）

> **NOT A BASELINE — 开发机 ad-hoc 脏树实测（`tree_state: dirty`、`contamination.status: unmeasured`），仅供首轮功能与多轮离散度参考，严禁作为正式基线引用，亦不进入 `bench/results/`。**
> 工作包：M6.6-WP4（[#354](https://github.com/ShiningRay/sebas/issues/354)）｜契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §4、§6。
> 口径声明：固定延迟组结果仅用于验证 Pool 并发上限与 open-loop 排空行为，**不把固定 provider 延迟称为平台性能**。

## 1. 运行环境与构建事实

| 字段 | 实测值 |
|---|---|
| `classification` / `tree_state` | `ad_hoc` / `dirty`（基于 `bd3d302d2f6861573f7be2a9f9768351e0c6535e` 整改分支） |
| `build_flags` | `["--release"]` |
| `crystal_version` | `Crystal 1.22.1 [23828b0a40] (2026-10-23)` |
| `sqlite_version` | `3.54.1`（由运行时链接 libsqlite3 `SELECT sqlite_version()` 返回） |
| `lockfile_sha256` | `02dc7dbd87f4612bf933a9a4cdedb216b234825103227fe7488639fb7a7866cd` |
| `binary_sha256` | `c1e3b715a69e8153d7017e4a02e66ed989741049aa7afaca4f2c2363a70e075d` |
| `host_alias` / `os` / `arch` | `local-bench-host` / `windows`（`x64-mingw-ucrt`）/ `x64` |
| `logical_cores` | `8` |
| `disallowed_probes_excluded` | `{"temperature": false, "power": false}` |
| `contamination.status` | `unmeasured`（本地开发机，无独立后台负载基线） |

## 2. 场景 1：端到端突发（`bench/scenarios/e2e-burst.json`）

配置：`sessions=8`、`active_sessions=8`、`execution_concurrency=4`、`burst_size=80`、`message_bytes=256`、`workload_mode=open_loop`、`seed=42`、`duplicate_probes=4`。零延迟对照（`delay=0ms`）与固定延迟（`delay=25ms`）按 `r1/r2/r3` 交错执行，另加 1 轮受控失败（`failure_every=8`，吞吐列为 settled `done+failed` 总速率）。

### 2.1 原始多轮摘要

| `run_id` | 延迟 / 失败 | `admitted` / `completed` / `failed` | `admit_ms` | `drain_ms` | 注入末在途 / 最深队列 | `throughput` (msg/s) | `p50` / `p95` / `p99` (ms) | Pool 峰值/上限 | SQLite 增量 (B) |
|---|---|---:|---:|---:|---:|---:|---|---:|---:|
| `wp4-burst-zero-r1` | `0ms` / 关 | 80 / 80 / 0 | 27.721 | 107.310 | 80 / 9 | 592.456 | 62.935 / 120.929 / 124.722 | 1 / 4 | 4,236,336 |
| `wp4-burst-zero-r2` | `0ms` / 关 | 80 / 80 / 0 | 27.611 | 86.964 | 80 / 9 | 698.237 | 56.524 / 98.879 / 103.367 | 1 / 4 | 4,236,336 |
| `wp4-burst-zero-r3` | `0ms` / 关 | 80 / 80 / 0 | 28.589 | 82.001 | 80 / 9 | 723.395 | 53.877 / 93.281 / 99.123 | 1 / 4 | 4,236,336 |
| `wp4-burst-d25-r1` | `25ms` / 关 | 80 / 80 / 0 | 25.661 | 556.555 | 80 / 9 | 137.406 | 300.128 / 530.814 / 556.499 | 4 / 4 | 4,223,976 |
| `wp4-burst-d25-r2` | `25ms` / 关 | 80 / 80 / 0 | 27.937 | 574.443 | 80 / 9 | 132.807 | 320.737 / 547.516 / 574.294 | 4 / 4 | 4,223,976 |
| `wp4-burst-d25-r3` | `25ms` / 关 | 80 / 80 / 0 | 29.120 | 561.345 | 80 / 9 | 135.486 | 301.327 / 536.217 / 561.304 | 4 / 4 | 4,223,976 |
| `wp4-burst-fail8-r1` | `0ms` / 每 8 次 | 80 / 70 / 10 | 27.292 | 104.505 | 80 / 9 | 606.998 | 54.652 / 117.544 / 120.694 | 1 / 4 | 4,191,040 |

### 2.2 多轮离散程度与关键观察

- **open-loop 独立性**：无论零延迟（`27.6–28.6 ms`）或固定延迟 25ms（`25.7–29.1 ms`），80 条突发注入耗时完全一致且注入结束时 `80/80` 条仍在途、每会话队列深度达 `9`（1 在途 + 9 排队），证明 open-loop 注入绝不随执行完成速度降载。
- **零延迟对照组（3 轮）**：真实排空耗时 `82.0–107.3 ms`（中位 `87.0 ms`），`p50` 53.877–62.935 ms（中位 56.524 ms），`p95` 93.281–120.929 ms（中位 98.879 ms），吞吐 592.5–723.4 msg/s（中位 698.2 msg/s）。
- **固定延迟 25ms 组（3 轮）**：排空 `556.6–574.4 ms`（理论下界 `80 × 25ms / 4 = 500ms`），吞吐 132.8–137.4 msg/s（极差 3.4%），Pool 并发峰值稳定命中 `4 / 4` 且无超限。
- **受控失败（`failure_every=8`）**：80 条中 70 条 `done`、10 条 `failed`，`db_batches_failed=10`、`db_inputs_failed=10`、`provider_error_turns=10`、全部 80 批具备 `dispatched_at` 与 `settled_at`、`correctness_passed=true`。

## 3. 场景 2：端到端持续低频（`bench/scenarios/e2e-sustained.json`）

配置：`sessions=8`、`active_sessions=8`、`execution_concurrency=4`、`arrival_rate_msg_per_sec=8.0`、`warmup_seconds=1`（8 条预热）、`duration_seconds=5`（40 条测量窗）、`message_bytes=256`、`seed=42`。

| `run_id` | 延迟 | 输入 / 完成速率 (msg/s) | `drain_ms` | 峰值积压 | `p50` / `p95` / `p99` (ms) | 前后半窗 p95 漂移比 | Pool 峰值/上限 | SQLite 增量 (B) |
|---|---|---:|---:|---:|---|---:|---:|---:|
| `wp4-sustained-zero-r1` | `0ms` | 8.0 / 8.0 | 2.065 | 0 | 1.651 / 4.321 / 5.824 | 0.686 | 1 / 4 | 4,100,928 |
| `wp4-sustained-zero-r2` | `0ms` | 8.0 / 8.0 | 0.962 | 0 | 1.264 / 3.058 / 5.615 | 1.672 | 1 / 4 | 4,100,928 |
| `wp4-sustained-zero-r3` | `0ms` | 8.0 / 8.0 | 1.291 | 0 | 1.304 / 2.518 / 7.186 | 0.878 | 1 / 4 | 4,100,928 |
| `wp4-sustained-d25-r1` | `25ms` | 8.0 / 8.0 | 26.995 | 0 | 27.174 / 29.389 / 34.590 | 1.150 | 1 / 4 | 4,100,928 |
| `wp4-sustained-d25-r2` | `25ms` | 8.0 / 8.0 | 27.090 | 0 | 27.234 / 29.302 / 31.746 | 1.056 | 1 / 4 | 4,100,928 |

- 零延迟 3 轮离散度：`p50` 1.264–1.651 ms，`p95` 2.518–4.321 ms，尾批排空 0.962–2.065 ms，前后半窗 p95 漂移比 0.686–1.672，无慢性积压（窗口峰值积压均为 `0`）。
- 固定延迟 25ms 2 轮离散度：`p50` 27.174–27.234 ms，`p95` 29.302–29.389 ms（扣除 25ms provider 延迟后与零延迟对照一致），输入/完成速率均保持 `8.0 / 8.0 msg/s`。

## 4. 正确性对账、缺失项与未测项披露

- **对账全过**：12 轮全部 `summary.correctness_passed=true`、`reconciliation.passed=true`、`failures=[]`、`ordering_violations=0`、`crosstalk_transcripts=0`、`cross_session_mismatches=0`、`orphan_empty_batches=0`、`db_batches_running=0`、`db_batches_pending=0`，且 12 份摘要全部通过 `ruby bench/bin/bench-verify`；仓库外 `--artifacts-root` 12 轮落盘后正确裁剪为最近 5 轮。
- **平台采样缺失（非静默置 0）**：
  - `resources.rss_start_mb` / `rss_end_mb` 均为 `null`（`rss_missing_reason: "rss sampling unavailable on this platform (no /proc/self/status)"`）；Linux 固定基准机将经 `/proc/self/status` `VmRSS` 自动采集。
  - `machine` 3 项（`cpu_model`、`memory_total_bytes`、`filesystem`）及 `background_load`（五项：`load_avg_1m/5m/15m`、`cpu_busy_pct`、`memory_used_pct`）在 Windows 元数据探针中为 `null`，均已按 `missing_fields` 写明原因。
- **未测项**：
  - 正式 `clean` + `baseline` 基线尚未在指定 Linux 固定基准机运行与验收，待 Maintainer 在固定机器按 [bench/README.md](../README.md) 流程核验后台负载后以 `--classification baseline --contamination-status not_observed` 执行并入库 `bench/results/`。
  - 100 会话容量扫描归 M6.6-WP6（#356），崩溃恢复归 WP5（#355），fork/join 归 WP7（#357），本报告不作外推。
