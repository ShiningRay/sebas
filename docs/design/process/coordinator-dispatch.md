# Coordinator 派发与持久 Worker 连续派卡

> 性质：Coordinator 执行模式的 runbook，不是新增的业务角色。
> 不变量不变：一卡一 lease / 分支 / worktree / PR / scope，禁止一个 PR 关联多张卡。

## 1. 两个容量

| 容量 | 含义 | 约束方 |
|---|---|---|
| `capacity` | 在途租约数（含等 CI/合并的卡） | `.github/agents.yml` 的 `capacity`，`plan` / `claim` 判定 |
| `worker_capacity` | 活跃 Worker 会话数 | Coordinator 运行侧约束，建议先设 2 |

实际能否认领仍以 `plan` 与 `claim --dry-run` 为准，不要只算
`capacity_limit - capacity_used`。

## 2. 连续派卡流程

1. Coordinator 跑 `plan`：`invalid_plan` 全局停止；`release_ready` 清理租约；
   已有租约按逐租约动作处理；剩余容量内从 `candidates` 选无 scope 冲突的新卡。
2. Worker 槽位优先复用：保持会话（Orca `worker-start ... --keep-open`，或对已有
   worker 用 `worker-keep-open --dispatch <id>`）。只有没有可复用 Worker（未启动、
   已退出/失败/停止）时才 `worker-start` 新 Worker。
3. 每张卡先 `claim <issue> --dry-run` → `claim <issue> --apply`，准备独立
   worktree/branch，再把完整 assignment（issue + lease_id + branch + worktree +
   scope + 验收要求）发给 Worker。
4. Worker 完成当前卡、跑本地门禁、推送分支并创建 PR（`Fixes #<N>` + CHANGELOG），
   用 `mark-review <issue> --apply` 推进状态，报告 PR 编号、head SHA、已运行测试、
   未测试项、scope 是否越界；**报告后保持会话等待下一 assignment**，不自行退出或选卡。
5. Coordinator 处理该 PR 的独立 Verifier / 合并队列后，若还有剩余容量且 `candidates`
   有 scope 不重叠的新卡：claim 下一张、准备新的 worktree/branch，再通过同一 Worker
   会话发送下一 assignment（如 Orca `orchestration send --to dispatch:<id>`）。
   不要重复 `worker-start`；前一张 PR 等 CI/合并期间同一 Worker 可继续做下一张。
6. 每张卡仍是独立 lease / branch / worktree / PR / scope；Worker 仍禁止
   `next` / `claim` / `unclaim` / `queue` / `merge`；Coordinator 独占 claim /
   unclaim / queue 与收口。

## 3. 失败与回收

- Worker 失败、退出或停止：先按工具证据确认原 Worker 已停（如 Orca 的
  `worker-show` / `worker-list`），再决定用新 Worker 重派同一 assignment 或按租约
  规则恢复；状态不明（`unknown` / `unverifiable`）一律 fail-closed，不重复派工。
- Worker A 失败不影响 Worker B 的独立租约；只处理失败 Worker 当前卡。
- 无就绪候选时让 Worker 保持空闲等待（`--keep-open`），或按 Coordinator 判断回收；
  Worker 自己不得 `unclaim` 或关闭会话。
- 心跳只由 Worker 自己写；Coordinator 不代写，也不伪造不存在的本机 PID。

## 4. Orca 示例

同一 Worker 连续两张卡（第一张保持会话，第二张用 `send` 续派）：

```sh
orca orchestration worker-start --environment local --spec-file w1.md \
  --worktree new-top-level --repo id:<repoId> --name sebas-<issueA> --agent <agent> --keep-open

orca orchestration send --to dispatch:<dispatch_id> \
  --subject "下一张卡 #<issueB>" --body-file w2.md
```

每张新卡仍使用独立 worktree/branch；若 Worker 运行环境无法切换到新 worktree 路径，
Worker 立即报告，Coordinator 可为该卡启动新 Worker（仍受 `worker_capacity` 约束）。
