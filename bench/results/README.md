# bench/results · 经验收的正式基线摘要目录

> 契约：[runtime-benchmark.md](../../docs/design/proposals/runtime-benchmark.md) §5｜工作包：M6.6-WP1（[#351](https://github.com/ShiningRay/sebas/issues/351)）。

## 入库准入规则

本目录**只存放经过明确验收的正式基线摘要 JSON**，入库前必须通过严格模式校验：

```sh
ruby bench/bin/bench-verify --baseline bench/results/<file>.json
```

硬性准入条件：

1. `schema == 1`、`classification == "baseline"`、`summary.measured == true`。
2. `build.tree_state == "clean"`（`dirty` 构建只能标 `ad_hoc`，禁止进入本目录）。
3. `build.git_commit`（40 位）、`build.binary_sha256`（64 位）、`build.lockfile_sha256`（64 位）、`build.crystal_version`、`build.sqlite_version` 与环境元数据齐备。
4. 不包含真实消息、凭据、token 或完整进程命令行；`measurement.raw_samples_in_git == false`。

## 逐事件样本保留（不进 Git）

逐事件 JSONL 样本与高频环境采样只保存在**固定基准机的仓库外目录**（例如 `~/.sebas-bench-runs/`），由 `SebasBench::Generator.write_run_artifacts` 按 run 目录原子落盘并**自动保留最近 5 轮**，严禁提交到本目录。

当前 M6.6-WP1 仅交付契约与目录登记，尚无实测基线摘要入库（首批场景由 WP3/WP4 产出）。
