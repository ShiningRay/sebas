# M5 迭代复盘：implementer-loop 五卡闭环（#68–#72）

> 性质：迭代复盘与经验教训存档——对应 [implementer-loop.md](../../process/implementer-loop.md) §2.4 三层证据体系中的**复盘证据**层（教训沉淀；人写复盘，不进门禁）。
> 目录约定：`docs/design/review/retrospectives/` 专存迭代复盘/经验教训类文档，**单独存放**，不与门禁/验收存档（本目录上层）混放；后续此类文档一律落此目录，文件名 `YYYY-MM-DD-<主题>.md`。
> 迭代范围：2026-11-30 单日，五卡 #68–#72 全链闭环（认领 → 独立 worktree → 实现+spec → 六项本地门禁 → CodeRabbit 整改 → CI 三平台绿 → 队列合并 → unclaim → 记忆库落档）。

| 卡 | 工作包 | PR | 合并提交 |
|---|---|---|---|
| #68 | M5.1-WP4 Run 持久恢复与副作用幂等 | #350 | 99707ce |
| #69 | M5.2-WP1 Checkpoint 评估器与静默策略 | #360 | 4a7211c |
| #70 | M5.2-WP2 统一 admission 注入入口 | #361 | f50f97a |
| #71 | M5.2-WP3 Delivery 状态机与渠道投递 | #362 | 5bf66f0 |
| #72 | M5.2-WP4 Today 视图与日终四操作 | #363 | 094e0e8 |

教训条目统一按「位置 / 现象 / 根因 / 建议」组织；标 ★ 的为跨会话可复用的最高价值条目。

## 一、工具链与环境（Windows 本机 + CI）

1. ★ **Windows ld 静默失败：输出目录不存在**（本轮复发 3 次）
   - 位置：新 worktree 首次 `crystal build -o bin/ameba` / `crystal build --release -o bin/sebas`。
   - 现象：链接阶段只报 `collect2.exe: error: ld returned 1 exit status`，无任何具体原因。
   - 根因：`bin/` 目录不存在时 Windows ld 静默失败（Makefile 的 lint-build/release 目标有 `mkdir -p`，绕过 make 直呼 crystal 就会踩）。
   - 建议：worktree 首次构建前先 `mkdir -p bin`；worktree 内 lint 不重编 ameba，直接用主仓已构建的 `bin/ameba.exe` 扫描（结果与门禁一致，多轮 212–219 inspected 全绿验证）。

2. ★ **crystal spec 全量链接 collect2 失败：编译缓存损坏**（本轮复发 3 次）
   - 现象：编译完成、链接阶段失败，报错同样只有一个 collect2 行。
   - 根因：项目级 crystal 编译缓存（`%LOCALAPPDATA%/crystal/cache/<项目路径哈希>`）中 .obj 损坏——并发编译（两个后台 crystal 同时跑）或重编译中断会触发；另一形态是 `crystal-run-spec.tmp.exe` 残留。
   - 建议：固定 `CRYSTAL_CACHE_DIR=/tmp/<project>-cache` 使用独立缓存目录规避；复发时删项目缓存目录即恢复（代码无罪，先清缓存再查代码）。并注：串行重跑也复发的场次，换全新缓存目录是唯一可靠解。

3. **Crystal 1.22.1（mingw 本机）「别名常量::枚举成员」解析失败**
   - 位置：spec 断言 `EV_ACTION = SomeEnum` 后写 `EV_ACTION::Close`。
   - 现象：`undefined constant EV_ACTION::Close`；最小复现连 `Time::DayOfWeek` 别名同样失败，而全路径 `::Sebas::...::EvalAction::Close` 正常。
   - 建议：枚举成员断言一律全路径；常量上的**方法调用**不受影响。CI（1.22.3 MSVC）无此问题——代码必须双环境可编译，按本机最严口径写。

4. **runner_wp5 类「真实子进程 + 超时窗」测试的时序敏感判定法**
   - 现象：`runner_wp5_spec`（watchdog 400ms 窗口内等子进程 stderr 诊断行）在 diff 零交集的分支上失败，单文件复跑仍失败。
   - 判定（三证据法）：①主仓（纯净基线）同测试同机同时段绿；②热缓存二轮全量复跑绿；③改动与该测试的 require 图零交集。三条齐 → 判定环境时序 flake（Windows 实时扫描对新编译二进制首跑的启动延迟），非代码问题。
   - 建议：遇到「与 diff 无交集的失败」先跑三证据法再动手；不要改测试迎合环境。

5. **Windows CI IOCP 退出竞争：rerun 不再「必绿」**（教训⑥复发升级）
   - 现象：main tip 收尾期 `Invalid memory access (C0000005)`（同址），两连败，第三次 rerun 才恢复。
   - 建议：仍按 rerun 处置，但两连败即应触发「另卡查证 Crystal 1.22 iocp 退出竞争」而不是无限刷；若第三轮仍败，按串行点人工恢复口径上报 Maintainer。

6. **nilable 断言编译期错误**：`String?` 直接 `.should contain(...)` 报 `undefined method 'includes?' for Nil`（编译期）——用 `.to_s.should contain(...)` 或 `should_not be_nil` + `try`（engine_spec 先例）。

7. **ameba:disable 指令必须单行且紧贴违规 def 上一行**
   - 现象：两行注释块（第二行才是 disable 行）→ `UnneededDisableDirective` + 原规则双报；放在隔行注释后同罪。
   - 建议：单行 disable 紧贴违规行；纯函数链上的 `Performance/ChainedCallWithNoBang` 属误报（`sort_by!` 会变异调用方传入的行集），行内 disable 带理由（engine.cr / ipc server.cr 先例）。

8. **块参单字母命名被禁（Naming/BlockParameterName）**：`{ |c| }` 报警——用语义名（row / commitment / id）。

9. **内联脚本编码坑**：Ruby `-e` 补丁在 Windows GBK 环境改写 UTF-8 中文文件报 `Encoding::CompatibilityError`——复杂编辑一律用编辑工具按 UTF-8 落盘，不走内联字符串替换。

## 二、implementer-loop 流程运行经验

1. ★ **本地 runs/ 记录按 CWD 解析**：claim 在主仓执行后，worktree 里跑 `heartbeat`/`unclaim` 报「没有本地运行记录」——认领/心跳/收口命令必须在**同一 CWD（主仓）**执行。worktree 只承载代码。

2. **heartbeat 不编造**：heartbeat 要求 `--pid` 提供长期 worker 的存活证据；交互式会话没有持久 pid，直接跳过（租约凭据已保护在途卡）——宁可不写心跳，不伪造 pid。

3. ★ **合并队列的 verify_pre 步是核验记录唯一写入点**：直接跑 `verify merge --pre` 即使「通过」也不落核验记录，队列仍 blocked——必须经 `queue --apply` 让 verify_pre 步自己跑核验并写 verified_head；update_branch 步（main 有新提交）会作废旧核验，需重走。

4. **git worktree remove 从仓外执行**：以 worktree 为 CWD 的进程（哪怕上一个命令的 cd 残留）会导致 Permission denied——先回到主仓再删，然后 `git worktree prune`。

5. **docs 门禁是真实打回项**：src 有实质改动而 docs 无变更、PR 正文也未声明「无行为变更」→ verify_pre must_fix。行为新增卡必须回写契约文档（#70 补 session-input-scheduling.md §4.2 后通过）。

6. **逐租约动作的输出要整段看**：队列 `--apply` 的 refusal 详情在输出中段（verify counts / reasons），只 grep 顶层字段会把 refused 误读成成功——按 status 字段判断，refused 时整段读。

## 三、契约与语义设计沉淀（CodeRabbit 整改回溯）

1. ★ **memo "running" 的语义是「效应可能已发生」**（#68）：中断动作不得静默当完成——旧实现把 running memo 当 done 推进 checkpoint，中断动作被吞成 done。配套两件：执行权用 **memo 原子认领**（INSERT OR IGNORE 恰一胜）封租约接管/并发恢复竞态；`failed:` memo **拒绝恢复重跑**，封死「memo_replace(failed)→fail_task 崩溃窗口」的跨循环重复投递。

2. ★ **副作用先行、状态行收尾**（#69 review）：先落副作用（投递/收口）再写评估/状态行——反序会留下「notified 评估行 + 无投递」的假成功并抑制补投；崩溃重放按已落库副作用继续，成功重放保持幂等。

3. **私有守卫不可达即死码**（#70）：要冻结「旁路必须失败」的断言，就把通用入口设为公开（inject_reminder/inject_work 作薄封装），守卫才真实可达、可测。

4. **审计差异即旁路证据**（#70）：统一入口成功留 `admission.inject` 条目；绕过入口的直写无条目——「有审计」落成可断言的差异，而不是一句日志。

5. **收紧应用层校验时，既有 DB 触发器用例的处置**（#71）：新表前置校验会让「撞触发器」的旧用例变成「撞应用层守卫」——拒绝语义等价时改断言类型（StoreError + 新口径文案），并在注释注明 DB 触发器仍在兜底（纵深防御不删）。

6. **验收断言前先读既有隔离设计**（#70）：聚合桶键含 source（sender/source 隔离）是既有设计——「共用同一批次」的正确观测口径是同一 admission 机制 + 同源聚合同批，不是与用户消息物理混桶。

7. ★ **语义契约缺口要双向闭合**（#72 review 五条）：§3.4 日终四操作与 §3.2 转移矩阵缺 to_inbox 边——补 T29 边时代码与语义文档必须同步（只改代码会让矩阵转录漂移）；操作↔目标态配对校验防「complete 但仍 active」假收口；并发守卫必须含计划时间（仅守 state 挡不住两次改期互相覆写）；due_wall/due_at 互斥 CHECK 意味着改 due_at 前必须先判墙钟（fail-closed 冻结优于撞 DB 约束）。

8. **无 completed 态**（#71）：Delivery 的 sent/seen/actioned 不反推 Commitment 完成——状态面正交是「投递结果不污染承诺状态」的结构保证，不是约定自觉。

## 四、遗留与建议（另卡项）

1. Crystal 1.22 IOCP 退出竞争在 main tip 两连败复发——建议另卡专项查证（既有教训⑥的「另卡查证」建议在本轮生效并升级）。
2. 记忆库 TIDY 提示累计 800+ 条待整理——建议 Scribe 择机执行三轮整理。
3. `tools/backfill_m5_automation.rb` 仍未落库（主 checkout 未跟踪）——待 Maintainer 点名或并入 Scribe 卡。

## 复核方式

- 工具链类条目：在任一新 worktree 上按「建议」复跑一遍即可复验（构建/lint/spec 全链）。
- 流程类条目：下一张卡的认领/合并链自然复验。
- 语义类条目：对应 spec 用例即长期回归（run_recovery_spec 11 例、evaluator_spec 10 例、inject_spec 5 例、delivery_spec 6 例、today_spec 9 例）。
