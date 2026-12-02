# 运行性能基线：调度、持久化与恢复

> 状态：**accepted**（2026-11-30 定稿）；实现进度以 [#349](https://github.com/ShiningRay/sebas/issues/349) 关联工作包为准。
> 裁决：[accepted-design 与 M6 排期](https://github.com/ShiningRay/sebas/issues/349#issuecomment-7269414552)；纳入 M6.6，工作包 #351–#357。
> 修订记录：2026-11-30 初稿；同日按独立核验把 #351 的真实前置 #65 补入原生依赖（已完成，不改变可执行状态），并标记 B.2 缓冲历史基线。

## 1. 目标与边界

为 Sebas 建立可复现、可比较、机器可读的运行性能基线。测量真实生产装配路径的调度、SQLite 持久化、执行、恢复与 fork/join，不用孤立函数跑分代替端到端结论。

每条结果必须同时回答：负载是什么、环境是什么、系统是否正确、性能是多少。消息丢失、跨会话串扰、永久未排空或非契约允许的副作用重复，均使该场景失败，不能用吞吐抵销。

本设计不承诺某个未测的延迟或容量数字，不把真实 LLM 延迟当作 Sebas 内核性能，不做跨 Agent 平台综合排行榜，不建立任务成功率/token 成本评测。插件初始化、冷热启动和缓存专项仍归 #26。

## 2. 阶段与工作包

M6.6 共 7 包、8–16 pd。P1–P4 是首批两条场景的拆解，不是四种独立场景。

| 包 | 范围 | 估时 | 依赖 |
|---|---|---:|---|
| M6.6-WP1 #351 | 结果 schema、运行清单、环境元数据与校验器 | 1–2 pd | M5.1-WP1 #65 |
| M6.6-WP2 #352 | 批次阶段时间与单调时钟内存采样 | 1–2 pd | WP1 |
| M6.6-WP3 #353 | 持久 admission 突发 | 1–2 pd | WP2 |
| M6.6-WP4 #354 | FakeProvider 端到端突发与持续低频 | 2–3 pd | WP3 |
| M6.6-WP5 #355 | 崩溃恢复成本与正确性 | 1–2 pd | WP4 |
| M6.6-WP6 #356 | 1/10/50/100 会话容量扫描 | 1–3 pd | WP4 |
| M6.6-WP7 #357 | fork/join 快照、执行与汇聚 | 1–2 pd | WP4 |

WP5–WP7 可并行设计，但不能绕过 WP4 的采样与正确性基础。三包均为 v0.4.0 的完成边界，不是不计入 milestone 的远期愿望。

WP1 的唯一前期代码依赖是 M5.1-WP1 #65 的迁移器。日历、真实渠道、插件 #26、TUI 与 M6.0–M6.5 均非本轨代码前置；实际执行仍受 active milestone 与开工三闸限制。M6.4-WP1 发版须额外等待 WP5–WP7 完成。

## 3. 测量契约

### 3.1 阶段时间戳与重试

`session_batches` 新增可空 `dispatched_at` / `settled_at`，由追加的 schema migration 承载，不修改已发布 migration。

- `dispatched_at`：Queued→Running 迁移成功时，在同一 UPDATE 中赋值。
- `settled_at`：Running→Done/Failed 收敛时，在既有事务的同一 UPDATE 中赋值。
- Running→Queued 回退是**未完成重试**，必须同时清空 `dispatched_at` 与 `settled_at`；下一次派发重写前者，后者保持空。
- Sealed→Queued 只改变排队状态，不产生执行时刻。恢复扫描同样遵循这些规则。

上述字段不增加每事件 UPDATE。它们是批次墙钟，用于对账和审计，不用 RFC3339/TEXT 相减得到精确段耗时。实现不得从 `session_inputs.received_at` 推导性能。

harness 在同一进程、同一单调时钟域记录 admission、dispatch、settle 的实际时刻并关联 `run_id / scenario_id / event_id / batch_id / attempt`。跨进程样本须明确标记；无时钟转换证据不得合并成精确差值。批次的多次 attempt 分开保存，不能只留一次覆盖后的样本。

不新增权威 events 表，不把 SSE tap 当作计时或恢复事实源。采样器失败必须显式进入 failures，不能静默改成零延迟。

### 3.2 公平性与容量

容量拒绝以 per-session `max_pending_batches` / `max_pending_bytes` 为主；Pool 另有 `max_concurrency` 与 `session_queue_capacity`。本设计不声称当前不存在跨会话等待，而是测量：

- per-session 拒绝率、队列深度与最老等待批次；
- Pool 获取全局执行槽前后的等待时间（可取得时）；
- 热点会话存在时，其他会话的完成延迟和最终排空；
- SQLite 单写者、fiber/CPU、provider 固定延迟各自造成的扩展限制。

结果必须区分会话数、活跃会话数、执行并发、到达率与每会话串行队列，不能统称“100 并发”。

## 4. 负载形状

### 4.1 突发（WP3、WP4 先做）

空闲系统中短时注入固定数量消息，停止注入后等待排空。记录 burst 大小、注入窗口、会话与消息分布。

输出 admission/完成吞吐、p50/p95/p99/max、拒绝与错误、各会话最深队列、drain time、最终未决数。drain time 从最后一条注入到全部成功或明确终态，不能只报平均值。

WP3 的 dispatch callback 只保留批次并记录，不调用 provider，使 SQLite/scheduler 成为主变量。结束后必须 settle 合法终态并核对输入、批次与成员关系，不能遗留人为 running 批次。

WP4 使用真实装配的 Scheduler/Registry、Pool、执行体、Store 与 FakeProvider。首批配置零延迟或固定延迟；受控失败必须扩展 FakeProvider 后才能启用，不得声称现有类已支持。

### 4.2 持续低频（WP4 后做）

固定若干会话、明确总到达率与间隔分布，预热后持续测量。报告时段窗口、输入/完成速率、分位延迟、RSS、SQLite 文件与队列变化。

低频是相对容量的负载名称，配置必须给出消息/秒。它不证明最大容量；重点是长期稳定、慢性积压和资源增长。

### 4.3 容量扫描（WP6）

对 1、10、50、100 会话分档独立建库、预热和测量。每档记录每会话速率与总速率；例如每会话 0.2 msg/s 时，100 会话对应总输入 20 msg/s，而非 100 路同时执行。

每档输出完成速率、延迟、拒绝率、RSS、最终队列和正确性。只有容量扫描才可讨论扩展拐点。

### 4.4 open-loop 与 closed-loop

突发和固定到达率默认采用 open-loop：按独立日程注入，不能等前一条完成再发下一条，避免系统越慢负载越轻。closed-loop 仅作为明确标注的补充，配置与结果不得混用两种口径。

## 5. 结果与保留

仓库内维护：

- 版本化结果 JSON schema、生成器、场景配置和验证器；
- 经明确验收的正式基线摘要，目录由 WP1 建立并登记；
- 人读摘要只解释原始数据，失败与未测项不可省略。

固定基准机产物目录保存逐事件 JSONL 与环境采样，按 run 原子落盘，最近 5 轮保留；它们不进 Git。摘要不以样本路径作为仓库外强制依赖，重跑和复算所需配置必须入库。

`verify` 只校验入库摘要的 schema、commit 与环境字段，不校验 p95、吞吐等性能数值，不设 CI 性能门禁。普通 PR 最多跑短小的确定性 harness 冒烟与 schema 测试；完整基线由固定机器手动运行。

> **WP1 落位（#351）**：契约 schema 位于 `bench/schema/result-v1.schema.json` 与 `bench/schema/run-config-v1.schema.json`，生成器与验证器位于 `bench/lib/sebas_bench/` 及 `bench/bin/bench-gen`、`bench/bin/bench-verify`，正式基线摘要目录登记于 `bench/results/README.md`，使用说明见 `bench/README.md`，离线测试归 `tools/tests/bench/`。

### 5.1 最小结果结构

```json
{
  "schema": 1,
  "run_id": "example-only",
  "scenario": {},
  "build": {},
  "machine": {},
  "load": {},
  "measurement": {},
  "summary": {},
  "contamination": {},
  "failures": []
}
```

字段名和类型以 WP1 的 schema 为准；本例不含任何实测值。正式摘要必须记录 git commit、tree 状态、构建参数、Crystal/SQLite 版本、二进制与 lockfile 摘要。dirty 构建可保留为 ad-hoc 结果，不能进入正式基线。

### 5.2 环境口径

首批不采温度或电源。记录可得的 OS/kernel、CPU/逻辑核数、内存、文件系统与运行模式。后台负载只用白名单的系统级匿名指标，不保存完整进程命令行、凭据或真实消息。

采样缺失写 `null` 和原因。污染状态只有 `not_observed / suspected / unmeasured`，不能用 `clean: true` 证明没有干扰。正式基线要求固定机器与固定采集方式；A/B 比较采用相同配置，尽可能交错运行并披露离散程度。

## 6. 正确性门槛

| 场景 | 契约允许的重复/终态 | 必须失败 |
|---|---|---|
| admission | 同 event_id 重投返回 duplicate，不新增成员 | 重复落库、丢失接受消息、超容量仍接受 |
| 端到端 | 按既有 intent 幂等键去重的重复投递 | 会话串扰、永久未排空、重复外部副作用 |
| 恢复 | 未完成批次/任务的契约内重派 | 已完成副作用重放、恢复后重复成员或游离批次 |
| 容量 | 明确回执的容量拒绝和合法排队 | 拒绝后仍执行、无限积压且注入已停止 |
| fork/join | 同一 memo/回写的幂等重放 | 成员丢失、跨会话回写、join 重复副作用 |

性能 harness 不替代既有幂等与崩溃 spec。每场景都必须有确定的对账查询与最终状态断言。

## 7. 非目标与后续

- 不把结果 schema 变成运行时 API 或用户 DSL。
- 不在首批接公网 provider、真实渠道或真实消息。
- 不擅自加入持续 CI 压测、自动发布性能成绩或绝对延迟门禁。
- 不用性能数据反向放宽调度、恢复、审批和安全约束。
- 真实渠道与多账号压力数据可在 M8 另行扩展；届时分离上游网络与本地内核耗时。

设计与计划由本 PR 交付；实现工作包由 GitHub issue 跟踪，未实测的性能数字不得写成结论。
