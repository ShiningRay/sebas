# M6.6-WP6 1/10/50/100 会话容量扫描首轮实测报告（ad-hoc）

> **NOT A BASELINE — 开发机 ad-hoc 脏树实测（`tree_state: dirty`、`contamination.status: unmeasured`），仅供首轮多档位扩展趋势、Pool 拐点归因与拒绝/热点隔离核验参考，严禁作为正式基线引用，亦不进入 `bench/results/`。**
> 工作包：M6.6-WP6（[#356](https://github.com/ShiningRay/sebas/issues/356)）｜契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §3.2、§4.3、§6。
> 术语口径：以下严格区隔 `sessions`（会话数）、`active_sessions`（活跃会话数）、`execution_concurrency`（Pool 全局并发上限，本轮固定 `4`）与 `per_session_rate`（单会话速率），**绝不将 100 会话称为「100 并发」**。

## 1. 运行环境与构建事实

| 字段 | 实测值 |
|---|---|
| `classification` / `tree_state` | `ad_hoc` / `dirty`（基于 `91de84ddb79781788acbf6f6deda518e75a3adb6` 开发分支） |
| `build_flags` | `["--release"]` |
| `crystal_version` | `Crystal 1.22.1 [23828b0a40] (2026-10-23)` |
| `sqlite_version` | `3.54.1`（运行时链接 libsqlite3） |
| `lockfile_sha256` | `02dc7dbd87f4612bf933a9a4cdedb216b234825103227fe7488639fb7a7866cd` |
| `binary_sha256` | `cae4edfd7814c1559030726e5c32f51e3d5b0b035407992618d0aabbbf12fbc6` |
| `host_alias` / `os` / `arch` | `local-bench-host` / `windows`（`x64-mingw-ucrt`）/ `x64`（`logical_cores: 8`） |
| `disallowed_probes_excluded` | `{"temperature": false, "power": false}` |
| `contamination.status` | `unmeasured`（本地开发机，非共享 CI runner 亦非专用固定基准机） |

## 2. 扫描 A：零延迟对照组（`1 / 10 / 50 / 100` 会话 × 2 轮）

配置：`bench/scenarios/capacity-sweep.json`（`per_session_rate=1.0 msg/s`、`execution_concurrency=4`、`provider_delay_ms=0`、`warmup=1s`、`duration=4s`、每档每轮独立建库）。全部轮次全数披露，不挑选最佳值：

| 档位 (`sessions`) | 总输入率 (msg/s) | 轮次 | `admitted` / `completed` / `rejected` | 输入 / 完成速率 (msg/s) | `p50` / `p95` / `p99` (ms) | Pool 等待 p95 (ms) | 最老排队 (ms) | `drain` (ms) | SQLite 增量 (B) |
|---:|---:|---|---:|---:|---|---:|---:|---:|---:|
| `1` | 1.0 | #1 / #2 | 4 / 4 / 0 · 4 / 4 / 0 | 1.0/1.0 · 1.0/1.0 | 1.226/1.469/1.469 · 1.286/1.607/1.607 | 0.042 · 0.034 | 0.315 · 0.272 | 1.157 · 1.471 | 535,600 |
| `10` | 10.0 | #1 / #2 | 40 / 40 / 0 · 40 / 40 / 0 | 10.0/10.0 · 10.0/10.0 | 1.602/3.645/7.353 · 1.108/2.477/7.647 | 0.035 · 0.021 | 1.264 · 0.526 | 1.253 · 2.409 | 4,100,928 |
| `50` | 50.0 | #1 / #2 | 200 / 200 / 0 · 200 / 200 / 0 | 50.0/50.0 · 50.0/50.0 | 1.126/2.982/9.499 · 1.078/3.478/10.614 | 0.027 · 0.029 | 8.617 · 10.136 | 1.087 · 1.124 | 4,666,224 |
| `100` | 100.0 | #1 / #2 | 400 / 400 / 0 · 400 / 400 / 0 | 100.0/100.0 · 100.0/100.0 | 1.041/3.453/10.778 · 1.035/4.368/14.194 | 0.052 · 0.034 | 11.015 · 8.233 | 1.309 · 0.833 | 5,276,648 |

- **零延迟扩展观察**：在 `provider_delay_ms=0` 下，调度 + SQLite WAL + Pool + Fiber 路径从 `1` 会话扩展至 `100` 会话（100 msg/s）无拐点出现，`p95` 中位数仅从 `1.538 ms` 缓升至 `3.910 ms`，完成速率 100% 跟上输入速率，最终 pending 均为 `0`。

## 3. 扫描 B：固定延迟 50ms 扩展拐点扫描（`1 / 10 / 50 / 100` 会话 × 2 轮）

配置：`per_session_rate=1.0 msg/s`、`execution_concurrency=4`、`provider_delay_ms=50`（Pool 全局理论服务上限 `4 / 0.05s = 80 msg/s`；**固定 provider 延迟不称为平台延迟，仅用于验证执行并发饱和拐点**）：

| 档位 (`sessions`) | 总输入率 (msg/s) | 中位完成率 (msg/s) | `p95` 区间 [min..max] (ms) | Pool 等待 p95 中位 (ms) | 最老排队 (ms) | 中位 `drain` (ms) | Pool 峰值/上限 | SQLite 增量 (B) |
|---:|---:|---:|---|---:|---:|---:|---:|---:|
| `1` | 1.0 | 1.000 | 53.332 [53.298..53.367] | 0.034 | 0.321–0.431 | 53.098 | 1 / 4 | 535,600 |
| `10` | 10.0 | 10.000 | 54.116 [53.584..54.648] | 0.026 | 0.455–1.583 | 53.040 | 1 / 4 | 4,100,928 |
| `50` | 50.0 | 49.585 | 55.656 [54.997..56.316] | 0.028 | 6.088–8.302 | 52.536 | 4 / 4 | 4,703,304 |
| **`100`（拐点）** | **100.0** | **75.267** | **1264.198 [1234.956..1293.440]** | **1211.077** | **11.222–31.278** | **1323.708** | **4 / 4** | **5,313,704–5,317,824** |

- **拐点归因（`50 → 100` 会话）**：当总输入由 `50 msg/s`（低于 Pool 80 msg/s 理论上限）跨过至 `100 msg/s`（125% 饱和）时，完成速率在 `74.787–75.746 msg/s` 触顶（扣除单 turn SQLite 与计时开销后的 Pool 服务上界）；端到端 `p95` 跃升 22.7× 至 `1264.2 ms`，其中 `pool_wait_ms.p95` 达 `1211.1 ms`（占 95.8%），清晰定位瓶颈为 `execution_concurrency × provider_delay`，而非 SQLite 单写者瓶颈；停止注入后 1.32s 内完全排空（`final_pending_batches=0`）。

## 4. 扫描 C：热点会话与紧容量拒绝隔离（`max_pending_batches=2`、`hot_session`）

配置：`tiers=10,50`、`per_session_rate=2.0 msg/s`、`execution_concurrency=4`、`max_pending_batches=2`、`provider_delay_ms=50`、`distribution=hot_session`（80% 流量落 `sess-0`）、`--expect-rejections`：

| 档位 (`sessions`) | 总输入率 (msg/s) | `admitted` / `completed` / `rejected` | 总拒绝率 / 单会话最大拒绝率 | 被拒仍执行数 | 总体 `p95` (ms) | 非热点会话 `p95` (ms) | `drain` (ms) | `final_pending` |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `10` | 20.0 | 60 / 60 / 0 | 0.00 / 0.00 | 0 | 73.162 | 55.327 | 57.871 | 0 |
| `50` | 100.0 | 120 / 120 / 180 | 0.60 / 0.75 | 0 | 155.430 | 57.898 | 144.346 | 0 |

- 在 `50` 会话热点超载下，`sess-0` 按每会话串行上限与 `max_pending_batches=2` 触发明确容量拒绝（单会话拒绝率 75%，总拒绝 180 条），**`rejected_executed_count=0`**（无一条被拒事件落库或执行），同时其余 49 个非热点会话完成延迟保持 `57.898 ms`（接近单次 50ms 延迟无饿死），全部 120 条已接受批次正常排空。

## 5. 正确性对账、异常披露与未测项

- **对账全过**：三组扫描全部 `correctness_passed=true`、`rejected_executed_count=0`、`crosstalk_transcripts=0`、`ordering_violations=0`、`final_pending_batches=0`，且 3 份 `result-v1` 摘要全部通过 `ruby bench/bin/bench-verify`。三组均未触发异常重跑（`anomaly_detected=false`）；异常重跑与不挑最佳值机制已由 `spec/agents/capacity_sweep_spec.cr` 专项实测覆盖。
- **平台采样缺失（非静默置 0）**：Windows 宿主机无 `/proc/self/status`，`resources.rss_start_mb` / `rss_end_mb` 均为 `null`（`rss_missing_reason` 显式写明原因）；`machine` 3 项与 `background_load`（五项）在 Windows 探针中均为 `null` 并写明 `missing_fields`。
- **未测项**：指定 Linux 固定基准机上的 `clean` + `baseline` + `contamination.status=not_observed` 正式容量基线扫描与 `/proc/self/status` `VmRSS` 自动采集，待 Maintainer 在固定机器执行后入库 `bench/results/`。
