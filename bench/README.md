# bench/ · Sebas 运行性能基线契约与工具

> 契约：[docs/design/proposals/runtime-benchmark.md](../docs/design/proposals/runtime-benchmark.md)｜排期：[docs/design/plan/wbs/m6-runtime-benchmark.md](../docs/design/plan/wbs/m6-runtime-benchmark.md)｜工作包：M6.6-WP1（[#351](https://github.com/ShiningRay/sebas/issues/351)）。

本目录维护 Sebas 运行性能基线的**版本化结果契约、运行配置契约、生成器、环境元数据采集器与确定性验证器**。本模块不进入生产 DSL，也不建立 CI 延迟门禁。

## 目录结构

| 路径 | 职责 |
|---|---|
| `bench/schema/result-v1.schema.json` | 结果摘要契约（`schema: 1`）：来源、构建、机器、负载、测量、摘要、污染、失败 |
| `bench/schema/run-config-v1.schema.json` | 可复现场景运行配置契约（`schema: 1`） |
| `bench/lib/sebas_bench/metadata.rb` | 构建事实与白名单匿名环境元数据采集（不采温度/电源/进程命令行） |
| `bench/lib/sebas_bench/validator.rb` | 结构、来源、dirty 拦截、隐私红线与污染三态确定性验证器 |
| `bench/lib/sebas_bench/generator.rb` | 结果摘要生成器与仓库外逐事件样本原子落盘（最近 5 轮保留） |
| `bench/bin/bench-gen` | 生成合契约摘要骨架（或落盘至仓库外产物目录） |
| `bench/bin/bench-verify` | 校验摘要 JSON 或运行配置 JSON（退出码 `0` 通过 / `1` 拒绝 / `2` 用法错） |
| `bench/bin/bench-run-admission-burst` | WP3（#353）持久 admission 突发基线运行器：跑真实 SQLite+Scheduler 并输出通过 `result-v1` 校验的摘要与逐事件 JSONL |
| `bench/src/admission_burst_cli.cr` | WP3 独立 Crystal 突发 harness CLI 入口（不接入生产 `src/main.cr`） |
| `bench/scenarios/admission-burst.json` | WP3 可复现持久 admission 突发场景配置（`open_loop`、固定 `seed`） |
| `bench/bin/bench-run-e2e` | WP4（#354）FakeProvider 端到端突发与持续低频运行器：跑真实 Scheduler+Pool+AgentRuntime+FakeProvider+Store 并输出校验通过的摘要与原始明细 |
| `bench/src/e2e_cli.cr` | WP4 独立 Crystal 端到端 harness CLI 入口（不接入生产 `src/main.cr`） |
| `bench/scenarios/e2e-burst.json` | WP4 可复现端到端突发场景配置（`kind: e2e_burst`、`open_loop`、默认零延迟对照） |
| `bench/scenarios/e2e-sustained.json` | WP4 可复现端到端持续低频场景配置（`kind: e2e_sustained`、`8 msg/s`、`1s` 预热 + `5s` 测量窗） |
| `bench/reports/wp4-initial-report.md` | WP4 首轮 ad-hoc 实测报告（机器配置、原始摘要、多轮离散度与缺失/未测项披露） |
| `bench/bin/bench-run-recovery` | WP5（#355）崩溃恢复成本与正确性基线运行器：支持真实 OS 强杀重启（`real_process_kill`）与多档位历史量缩放对账 |
| `bench/src/recovery_*.cr` | WP5 独立 Crystal 崩溃恢复模块与 CLI（`recovery_types`/`recovery_reconciler`/`recovery_seeder`/`recovery_harness`/`recovery_cli`，不接入 `src/main.cr`） |
| `bench/scenarios/recovery.json` | WP5 可复现崩溃恢复场景配置（`kind: recovery`，支持 `small`/`medium`/`large` 历史量档位） |
| `bench/reports/wp5-recovery-report.md` | WP5 首轮 ad-hoc 真实强杀重启实测报告（3 档位 × 3 轮恢复耗时缩放、幂等副作用台账与缺失项披露） |
| `bench/bin/bench-run-capacity` | WP6（#356）1/10/50/100 会话容量扫描运行器：每档独立建库、预热、open-loop 测量、异常档重跑披露与扩展拐点分析 |
| `bench/src/capacity_*.cr` | WP6 独立 Crystal 容量扫描模块与 CLI（`capacity_types`/`capacity_sweep`/`capacity_cli`，不接入 `src/main.cr`） |
| `bench/scenarios/capacity-sweep.json` | WP6 可复现 1/10/50/100 会话容量扫描场景配置（`kind: capacity_sweep`，每会话固定到达率，区分会话数与执行并发） |
| `bench/reports/wp6-capacity-report.md` | WP6 首轮 ad-hoc 1/10/50/100 容量扫描实测报告（零延迟对照、50ms 拐点扫描、热点与紧容量拒绝及缺失项披露） |
| `bench/bin/bench-run-fork-join` | WP7（#357）fork/join 分段基线运行器：覆盖 1/3/8/16 成员与 success/failure/partial/timeout 四路径及三层回写/边界核验 |
| `bench/src/fork_join_*.cr` | WP7 独立 Crystal fork/join 基线模块与 CLI（`fork_join_types`/`fork_join_harness`/`fork_join_cli`，不接入 `src/main.cr`） |
| `bench/scenarios/fork-join.json` | WP7 可复现 fork/join 分段场景配置（`kind: fork_join`、固定 FakeProvider 与多成员数） |
| `bench/reports/wp7-fork-join-report.md` | WP7 首轮 ad-hoc fork/join 分段与四路径实测报告（快照/执行/汇聚/回写/重放耗时、能力衰减与审批边界实证） |
| `bench/examples/` | 类型占位示例配置与示例摘要（不含实测性能数字） |
| `bench/results/` | 经验收的正式基线摘要目录（仅收 `clean` + `baseline`，逐事件样本不进 Git） |

## 常用命令

```sh
# 1. 校验示例配置与示例摘要（ad-hoc 模式）
ruby bench/bin/bench-verify --config bench/examples/run-config.admission-burst.json
ruby bench/bin/bench-verify bench/examples/result-v1.example.json

# 2. 按正式基线口径校验（拒绝 dirty 与未实测占位结果）
ruby bench/bin/bench-verify --baseline bench/results/<summary>.json

# 3. 采集本机构建与匿名环境元数据，生成未实测占位摘要
ruby bench/bin/bench-gen \
  --config bench/examples/run-config.admission-burst.json \
  --output /tmp/bench-summary.json

# 4. 运行 WP3 持久 admission 突发基线（输出通过 result-v1 校验的摘要与仓库外逐事件 JSONL）
ruby bench/bin/bench-run-admission-burst \
  --config bench/scenarios/admission-burst.json \
  --artifacts-root /tmp/sebas-bench-runs \
  --output /tmp/admission-burst-summary.json
ruby bench/bin/bench-verify /tmp/admission-burst-summary.json

# 5. 运行 WP4 端到端突发基线（零延迟对照 / 固定延迟 / 受控失败）
crystal build --release -o /tmp/sebas-e2e-cli bench/src/e2e_cli.cr
ruby bench/bin/bench-run-e2e \
  --config bench/scenarios/e2e-burst.json \
  --runner-binary /tmp/sebas-e2e-cli \
  --build-flag=--release \
  --provider-delay-ms 0 \
  --artifacts-root /tmp/sebas-bench-runs \
  --output /tmp/e2e-burst-summary.json \
  --raw-output /tmp/e2e-burst-raw.json
ruby bench/bin/bench-verify /tmp/e2e-burst-summary.json

# 6. 运行 WP4 端到端持续低频基线（固定到达率 + 预热 + 窗口稳定性）与受控失败验证
ruby bench/bin/bench-run-e2e \
  --config bench/scenarios/e2e-sustained.json \
  --runner-binary /tmp/sebas-e2e-cli \
  --build-flag=--release \
  --provider-delay-ms 0 \
  --artifacts-root /tmp/sebas-bench-runs \
  --output /tmp/e2e-sustained-summary.json
ruby bench/bin/bench-run-e2e \
  --config bench/scenarios/e2e-burst.json \
  --runner-binary /tmp/sebas-e2e-cli \
  --build-flag=--release \
  --failure-every 8 \
  --output /tmp/e2e-fail-summary.json

# 7. 运行 WP5 崩溃恢复成本与正确性基线（真实 OS 强杀 + 重启，small/medium/large 历史量档位）
crystal build --release -o /tmp/sebas-recovery-cli bench/src/recovery_cli.cr
ruby bench/bin/bench-run-recovery \
  --config bench/scenarios/recovery.json \
  --tier medium \
  --crash-mode real_process_kill \
  --runner-binary /tmp/sebas-recovery-cli \
  --build-flag=--release \
  --artifacts-root /tmp/sebas-bench-runs \
  --output /tmp/recovery-medium-summary.json \
  --raw-output /tmp/recovery-medium-raw.json
ruby bench/bin/bench-verify /tmp/recovery-medium-summary.json

# 8. 运行 WP6 1/10/50/100 会话容量扫描（零延迟对照 / 固定延迟拐点 / 热点容量拒绝）
crystal build --release -o /tmp/sebas-capacity-cli bench/src/capacity_cli.cr
ruby bench/bin/bench-run-capacity \
  --config bench/scenarios/capacity-sweep.json \
  --runner-binary /tmp/sebas-capacity-cli \
  --build-flag=--release \
  --tiers 1,10,50,100 \
  --provider-delay-ms 0 \
  --artifacts-root /tmp/sebas-bench-runs \
  --output /tmp/capacity-zero-summary.json \
  --raw-output /tmp/capacity-zero-raw.json
ruby bench/bin/bench-verify /tmp/capacity-zero-summary.json

# 9. 运行 WP7 fork/join 快照、执行、汇聚与回写基线（1/3/8/16 成员 × success/failure/partial/timeout 四路径）
crystal build --release -o /tmp/sebas-fork-join-cli bench/src/fork_join_cli.cr
ruby bench/bin/bench-run-fork-join \
  --config bench/scenarios/fork-join.json \
  --runner-binary /tmp/sebas-fork-join-cli \
  --build-flag=--release \
  --members 1,3,8,16 \
  --outcomes success,failure,partial,timeout \
  --provider-delay-ms 0 \
  --artifacts-root /tmp/sebas-bench-runs \
  --output /tmp/fork-join-zero-summary.json \
  --raw-output /tmp/fork-join-zero-raw.json
ruby bench/bin/bench-verify /tmp/fork-join-zero-summary.json

# 10. 运行离线单元测试
ruby tools/tests/run.rb bench
```

## 固定机器基线运行说明

1. **普通 PR 与 CI**：仅运行 `ruby tools/tests/run.rb bench` 与短小确定性 `crystal spec`，**不跑压测、不设绝对延迟/吞吐门禁**。
2. **固定基准机手动执行**（WP3/WP4 场景就绪后）：
   - 确认工作区干净（`git status --porcelain` 为空），以固定 `--release` 参数编出 `admission_burst_cli` / `e2e_cli` 并通过 `--runner-binary` 与 `--build-flag=--release` 传入，记录 64 位 `binary_sha256`；
   - 指定**仓库外**产物目录 `--artifacts-root <dir>`（例如 `~/.sebas-bench-runs`），单次运行按 `<run_id>/summary.json` 与 `<run_id>/events.jsonl` 原子落盘并自动裁剪，仅保留最近 5 轮；
   - **零延迟对照必留**：每次运行固定延迟（`--provider-delay-ms > 0`）均须与同配置零延迟对照组（`--provider-delay-ms 0`）交错运行至少 3 轮并报告各轮离散度；固定 provider 延迟只反映外部阻塞与 Pool 并发排空，不得称为 Sebas 平台延迟；
   - **受控失败单独核验**：以 `--failure-every N` 验证错误终态对账（`session_inputs.status='failed'`、`session_batches.status='failed'`、`dispatched_at`/`settled_at` 齐全），不与正常吞吐混算；
   - 确认后台负载已按固定机器口径核验后，以 `--classification baseline --contamination-status not_observed` 生成正式基线摘要（`bench-run-e2e` 自动拒绝 `dirty` 构建或 `contamination.status=unmeasured` 进入 `baseline`），仅将通过 `bench-verify --baseline` 的摘要 JSON 复制入 `bench/results/` 提 PR；开发机结果只能标 `ad_hoc`，不得入正式基线。

## 隐私与反蔓延边界

- 首批明确**不采温度或电源**（`machine.disallowed_probes_excluded` 固定为 `{"temperature": false, "power": false}`）。
- 后台负载只采白名单系统级匿名指标；采样缺失必须写 `null` 并在 `missing_fields` 记录原因，不得静默填 `0`。
- 验证器主动拦截真实消息、凭据、token、私钥与完整进程命令行字段或值形态。
- 污染状态仅允许 `not_observed` / `suspected` / `unmeasured`，禁止使用 `clean: true` 宣称无干扰。
- `bench-verify` 永不校验 `p95` 或吞吐数值门槛，避免把未裁决的性能指标变成假门禁。
