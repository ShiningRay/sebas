require "json"
require "../plugins/hook_bus"
require "../platform/store/store"
require "../tools/executor"
require "../platform/config/reload"
require "./ledger"
require "./dsl/dsl"
require "./run_session"
require "./run_recovery"
require "./run_cancellations"
require "./run_id"
require "./run_end_compaction"
require "../log"
require "../sessions/lifecycle/lifecycle"

# 持久 Task 引擎（M2-WP2，design.md §7.2 效应三明治 + §7.3 幂等三件套）：
# workflow run = Task 树；每个动作一个 phase，phase 尾 checkpoint；
# 崩溃重放单位 = phase：已 checkpoint 的动作经 memo 决策幂等跳过，不重复执行。
# restartLimit 由 store 层防护（连续崩溃 5 次 → failed）。
module Sebas
  module Orchestration
    class Engine
      # hook 门面（M3-WP5，#17）：task×2 注入；缺省 disabled 零开销
      property hook_bus : ::Sebas::Plugins::HookBus = ::Sebas::Plugins::HookBus.disabled
      Log = Sebas::Log.for("orchestration.engine")

      # 恢复服务挂钩（M10-WP3 #831，unattended-recovery.md §8「Engine 先保存原
      # 失败 Run、memo 与账本，再建立恢复记录」）：动作失败落库后由失败路径调用，
      # 由恢复服务裁决并落恢复记录。nil（缺省）= 不接恢复——未装配时失败行为与
      # 既有完全一致（「显式禁用/未标注动作不变」兼容面）。Proc 类型避免 Engine
      # ↔ Dispatcher 循环依赖，gateway 装配时闭包桥接。
      property on_action_failed : Proc(DSL::Workflow, String, DSL::Action, Tools::ToolResult, Nil)? = nil

      # run 终态挂钩（M11.4-WP2 #965）：tasks.status 已落定后调用，参数 =
      # (workflow, run_id, ctx_session, status, failed_action, error)。
      # nil = 不接，既有行为不变；回调异常隔离，不改变 run 返回值。
      property on_run_terminal : Proc(DSL::Workflow, String, String, String, String?, String?, Nil)? = nil

      # run 终态封口挂钩（M11.7-WP2 #1213）：同属终态单一出口，排在回执
      # 挂钩之后；参数与 on_run_terminal 一致。nil = 不接，行为与现状一致；
      # 回调异常只记 warn，不改变 run 终态、账本与回执。
      property on_run_terminal_seal : Proc(DSL::Workflow, String, String, String, String?, String?, Nil)? = nil

      getter store : ::Sebas::Platform::Store::Store
      # 工具执行器暴露（M11.4-WP3 #966）：恢复派发器收口回执复用同一实例
      # （与 Engine 终态挂钩同一通道解析 / memo / hook 门面）。
      getter executor : Tools::Executor

      # 账本只读暴露（M10-WP3 #831）：恢复派发器与 Engine 共用同一实例（§13
      # 恢复审计与 run.start/action.* 同账本）；nil = 未装配账本的测试构造。
      getter ledger : Ledger?

      # 会话生命周期装配（M6.7-WP1b #505）：DSL fork 动作构造 Executor 时透传，
      # 使分身在 Join 之前即有 kind='fork_child' 的 sessions 行。nil 时 Executor
      # 跳过 touch（Join 事务补行兜底），既有直接构造 Engine 的调用方行为不变。
      getter lifecycle : ::Sebas::Sessions::Lifecycle::Store?

      # M12-WP2 #1017：workflow 工具上下文的有效治理装配与 MCP 授权投影。
      property approvals : ::Sebas::Orchestration::Approvals::Center? = nil
      property config_provider : Proc(::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get }
      # 按 agent_id 返回含当前 generation MCP 工具投影的 Executor；缺省回落
      # 全局 @executor（无 MCP 的既有测试/装配行为不变）。
      property mcp_executor_provider : Proc(String, Tools::Executor)? = nil

      # provider_factory：DSL fork 分身 provider 装配入口（M4.1-WP5 复审——
      # gateway 构造 Engine 时注入；缺省抛错 fail-closed，DSL fork 明确报
      # 「工厂未接线」而非静默跳过）。
      # 协作式取消标记（M9.2-WP3 #710）：gateway 构造时与命令面共享同一实例；
      # 缺省自建一份，既有直接构造 Engine 的调用方行为不变（无命令登记即不取消）。
      getter cancellations : RunCancellations

      # run 启动事件出口（管理面 SSE 旁路，#952 测试链发现画布需要）：gateway
      # 经 wire_event_sinks 注入，把 workflow.started 推给 events.subscribe 订阅方
      # （概览画布触发器脉冲）。参数 = (workflow_id, trigger_event_id, ctx_session)。
      # 缺省 nil = 不发事件，既有调用方行为不变；发射异常由注入方兜（不波及 run）。
      property on_run_started : Proc(String, String, String, Nil)? = nil

      def initialize(@store : ::Sebas::Platform::Store::Store,
                     @executor : Tools::Executor, @account_id : String = "engine",
                     @ledger : Ledger? = nil,
                     @fork_provider_factory : -> Providers::Provider = -> { raise ::Sebas::Platform::Store::StoreError.new("engine fork provider 工厂未接线（gateway 构造时注入）") },
                     @lifecycle : ::Sebas::Sessions::Lifecycle::Store? = nil,
                     @cancellations : RunCancellations = RunCancellations.new)
      end

      # run 归属会话的缺省值（M9.6-WP2 #737，契约 §6）：未配置 agent 的
      # workflow 继续落主账号会话。
      DEFAULT_CTX_SESSION = RunSession::DEFAULT

      # run 的归属会话唯一派生点（M9.6-WP2 #737，契约 §6）：非 solo 为 workflow.agent > main；
      # solo 恒为唯一 agent。显式传参（恢复/重放/批量）优先于派生——见 start/run_sync。
      # M11.7-WP1 #993：派生抽到 RunSession，供封口适用判定共用。
      def ctx_session_for(workflow : DSL::Workflow) : String
        RunSession.for(workflow, @config_provider.call)
      end

      # start / run_sync / replay 的统一入口：显式 ctx_session 仍决定后缀与优先级，
      # solo 下由 lock_owner 把 agent 段锁到唯一 agent，杜绝重放/续跑旧身份。
      private def workflow_session(workflow : DSL::Workflow, explicit : String?) : String
        RunSession.lock_owner(explicit || ctx_session_for(workflow), @config_provider.call)
      end

      # 启动一次 workflow run：意图先落库（效应三明治第①步）→ 逐动作执行（第②步）→ 结果落库（第③步）
      # 返回 run task id。幂等：同 trigger_event_id 二次启动不重跑。
      def start(workflow : DSL::Workflow, trigger_event_id : String,
                batch_id : String? = nil, batch_event_ids : Array(String)? = nil,
                ctx_session : String? = nil) : String?
        session = workflow_session(workflow, ctx_session)
        run_id = "run:#{workflow.id}:#{trigger_event_id}"
        return unless @store.record_intent(run_id, "workflow_run", workflow.id)
        @store.finish_intent(run_id, "dispatched")
        # 批量模式（M4.5-WP5）：run payload 记录 batch 与全部 event IDs——
        # batch→run→events 完整审计；ctx_session 持久化（hook 准入会话贯通
        # 执行上下文，恢复续跑同上下文——CodeRabbit bn4j）；逐事件保持精简
        payload = if batch_event_ids
                    {workflow: workflow.id, batch_id: batch_id, event_ids: batch_event_ids, session: session}.to_json
                  else
                    {workflow: workflow.id, session: session}.to_json
                  end
        task = @store.create_task(run_id, "run", payload: payload)
        register_run_session(workflow, session)
        # task.start（M3-WP5，#17 §12.11）：持久 workflow 创建并落库后；
        # 重放语义：phase 重放经 memo 幂等跳过，不重复创建任务
        hook_bus.observe("task.start", JSON.parse("{}"),
          JSON.parse(%({"run_id": #{run_id.to_json}, "workflow_id": #{workflow.id.to_json}})),
          idempotency_key: "task.start:#{run_id}")
        emit_run_started(workflow.id, trigger_event_id, session)
        spawn_run(task.id, workflow, trigger_event_id, session)
        run_id
      end

      # workflow.started 事件（SSE 旁路）：record_intent 之后才发——重放/重复
      # 投递的同 event_id 二次启动在此前已 return，事件与真实 run 一一对应。
      # 发射失败只记日志，不波及 run 本身（与 emit_transcript_appended 同口径）。
      private def emit_run_started(workflow_id : String, trigger_event_id : String, session : String) : Nil
        sink = @on_run_started
        return unless sink
        begin
          sink.call(workflow_id, trigger_event_id, session)
        rescue ex
          Log.warn(exception: ex) { "workflow.started event skipped (workflow=#{workflow_id})" }
        end
      end

      # run id → 原 trigger event id（M9.2-WP4 #711）：`${trigger.event_id}` 的
      # 展开源。去 `run:<workflow>:` 前缀与 `:replay:<n>` 后缀——重放 run 的
      # 副作用去重必须与原始 run 同一组键。
      def self.trigger_scope_for(run_id : String) : String
        RunId.trigger_scope_for(run_id)
      end

      # 重放（M9.2-WP4 #711，契约 §3.10）：新 run id 形状 `<orig>:replay:<n>`，
      # 整 run 从 phase 0 重跑（memo 按新 run id 天然空）；副作用唯一防线是
      # idempotency_key，展开源沿用原 run 的 trigger event id。
      # 前置校验（终态/outcome_unknown/effectful 键）由调用方 RunReplayWriter 负责。
      # tasks.parent_id 落 replay_of（M10-WP3 #831，unattended-recovery.md §5
      # 「tasks.parent_id 连接 Attempt 与原 Run」）——Attempt 谱系在 tasks 行
      # 即可追溯，不依赖 payload JSON。
      def replay(workflow : DSL::Workflow, run_id : String, replay_of : String, attempt : Int32,
                 trigger_event_id : String,
                 ctx_session : String? = nil) : String?
        session = workflow_session(workflow, ctx_session)
        return unless @store.record_intent(run_id, "workflow_run", workflow.id)
        @store.finish_intent(run_id, "dispatched")
        payload = {workflow: workflow.id, session: session, replay_of: replay_of, attempt: attempt}.to_json
        @store.create_task(run_id, "run", parent_id: replay_of, payload: payload)
        register_run_session(workflow, session)
        hook_bus.observe("task.start", JSON.parse("{}"),
          JSON.parse(%({"run_id": #{run_id.to_json}, "workflow_id": #{workflow.id.to_json}})),
          idempotency_key: "task.start:#{run_id}")
        spawn_run(run_id, workflow, trigger_event_id, session)
        run_id
      end

      # 异步启动（gateway 口径）：spawn 逐动作执行
      private def spawn_run(run_id : String, workflow : DSL::Workflow, idempotency_scope : String,
                            ctx_session : String) : Nil
        spawn(name: "sebas-run:#{run_id}") do
          execute_phases(run_id, workflow, ctx_session, idempotency_scope: idempotency_scope)
          @store.finish_intent(run_id, "done")
        rescue ex : ::Exception
          Log.error(exception: ex) { "run #{run_id} crashed" }
        end
      end

      # 同步执行（spec/测试口径）：逐动作推进，phase 尾 checkpoint
      def run_sync(workflow : DSL::Workflow, trigger_event_id : String,
                   ctx_session : String? = nil) : Tools::ToolResult
        session = workflow_session(workflow, ctx_session)
        run_id = "run:#{workflow.id}:#{trigger_event_id}"
        unless @store.record_intent(run_id, "workflow_run", workflow.id)
          return Tools::ToolResult.success("already dispatched (intent exists)")
        end
        @store.finish_intent(run_id, "dispatched")
        task = @store.create_task(run_id, "run", payload: %({"workflow": "#{workflow.id}"}))
        hook_bus.observe("task.start", JSON.parse("{}"),
          JSON.parse(%({"run_id": #{run_id.to_json}, "workflow_id": #{workflow.id.to_json}})),
          idempotency_key: "task.start:#{run_id}")
        emit_run_started(workflow.id, trigger_event_id, session)
        execute_phases(task.id, workflow, session, idempotency_scope: trigger_event_id)
      end

      # 崩溃恢复（M5.1-WP4 Run 恢复层）：interrupted 的 run 先经恢复裁决再续跑——
      # effectful 动作中断（memo running，效应可能已发生）→ Run 结果 outcome_unknown：
      # 不自动重放（验收：同一 Run 不重复投递副作用），标记任务留账本，走人工/下一
      # 检查点复核；仅 safe 中断 / 未开始 → 从最近 checkpoint 续跑（重放单位=phase，
      # 已完成 phase 的动作经 memo 幂等跳过）。续跑段复用 tasks/leases 租约，
      # 他机持有即跳过（多进程不双续）。
      def resume_interrupted : Int32
        resumed = 0
        owner = "engine:#{System.hostname}:#{Process.pid}"
        @store.recover!.each do |task|
          next unless task.kind == "run"
          workflow_id = task.id.split(":")[1]? || ""
          next if workflow_id.empty?
          workflow = workflows[workflow_id]?
          next unless workflow
          review = RunRecovery.review_run(task.id, workflow.actions, ->(key : String) { @store.memo_get(key) })
          @ledger.try(&.append(task.id, "run.recover", recovery_payload(task, review)))
          unless review.resumable?
            # outcome_unknown（验收②）：结果未知不盲目重试——fail-closed 标记
            @store.record_run_outcome_unknown(task.id, RunRecovery.unknown_result(review))
            @ledger.try(&.append(task.id, "run.outcome_unknown",
              %({"unknown_effects": #{review.unknown_effects.to_json}})))
            Log.warn { "run #{task.id} outcome_unknown: #{review.unknown_effects.join(",")} 中断未重放，待人工/下一检查点复核" }
            next
          end
          next unless @store.lease_acquire(task.id, owner)
          begin
            @store.resume_task(task.id)
            @store.checkpoint(task.id, task.phase) # 保持 checkpoint（续跑起点）
            resume_session = RunSession.lock_owner(stored_run_session(task.id), @config_provider.call)
            register_run_session(workflow, resume_session)
            execute_phases(task.id, workflow, resume_session, from_phase: task.phase, lease_owner: owner,
              idempotency_scope: self.class.trigger_scope_for(task.id))
            resumed += 1
          ensure
            @store.lease_release(task.id, owner)
          end
        end
        notify_restart_limit_exhausted
        resumed
      end

      # 启动恢复中由存储层直接置 failed 的崩溃循环终止（recover! 的
      # "restart limit exceeded"）也必须进入统一终态出口。gateway 在构造
      # Engine 前已经调用过一次 store.recover!，因此不能只看本次 recover!
      # 的返回；按账本标记去重，保证每个 run 只评估一次。
      private def notify_restart_limit_exhausted : Nil
        return unless @on_run_terminal || @on_run_terminal_seal
        candidates = [] of {String, Int32}
        @store.db.query("SELECT id, restart_count FROM tasks WHERE kind = 'run' AND status = 'failed' AND result = 'restart limit exceeded'") do |result_set|
          result_set.each { candidates << {result_set.read(String), result_set.read(Int64).to_i32} }
        end
        candidates.each do |run_id, restart_count|
          workflow_id = run_id.split(":")[1]? || ""
          next if workflow_id.empty?
          workflow = workflows[workflow_id]?
          next unless workflow
          marker = @store.ledger_append_once(
            run_id, "run.restart_limit_exhausted", %({"restart_count": #{restart_count}}))
          next unless marker
          failed_session = RunSession.lock_owner(stored_run_session(run_id), @config_provider.call)
          emit_run_terminal(workflow, run_id, failed_session, "failed", nil, "restart limit exceeded")
        end
      end

      private def stored_run_session(run_id : String) : String
        raw = @store.db.query_one?("SELECT payload FROM tasks WHERE id = ?", run_id, as: String)
        parsed = JSON.parse(raw.to_s)
        parsed["session"]?.try(&.as_s?) || DEFAULT_CTX_SESSION
      rescue
        DEFAULT_CTX_SESSION
      end

      # 统一终态出口：所有路径在 tasks.status 已写后调用；异常只记日志。
      private def emit_run_terminal(workflow : DSL::Workflow, run_id : String, ctx_session : String,
                                    status : String, failed_action : String? = nil,
                                    error : String? = nil) : Nil
        if handler = @on_run_terminal
          begin
            handler.call(workflow, run_id, ctx_session, status, failed_action, error)
          rescue ex
            Log.error(exception: ex) { "run terminal hook failed for run #{run_id} (#{status})" }
          end
        end
        if seal_handler = @on_run_terminal_seal
          begin
            seal_handler.call(workflow, run_id, ctx_session, status, failed_action, error)
          rescue ex
            Log.warn(exception: ex) { "run terminal seal hook failed for run #{run_id} (#{status})" }
          end
        end
      end

      # run 起始登记（M11.7-WP2 #1213，契约 §4.2）：受 WP1 适用判定管；
      # 不适用 / lifecycle 未装配不登记；登记失败只记 warn，不改变 run 启动。
      private def register_run_session(workflow : DSL::Workflow, ctx_session : String) : Nil
        lifecycle = @lifecycle
        return unless lifecycle
        begin
          config = @config_provider.call
          return unless RunEndCompaction.applicable?(workflow, ctx_session, config)
          lifecycle.touch(ctx_session, RunEndCompaction.agent_id(workflow, config), "user")
        rescue ex
          Log.warn(exception: ex) { "run start session touch skipped (session=#{ctx_session})" }
        end
      end

      # run.recover 账本载荷（评估留痕：恢复裁决的可审计快照）
      private def recovery_payload(task : ::Sebas::Platform::Store::TaskRow,
                                   review : RunRecovery::Review) : String
        %({"phase": #{task.phase}, "restart_count": #{task.restart_count}, "unknown_effects": #{review.unknown_effects.to_json}, "interrupted_safe": #{review.interrupted_safe.to_json}, "failed_actions": #{review.failed_actions.to_json}})
      end

      # workflow 注册表（M2-WP3 触发器共用；由网关/DSL 装载）
      getter workflows = {} of String => DSL::Workflow

      def register(workflow : DSL::Workflow) : Nil
        @workflows[workflow.id] = workflow
      end

      # 注销：workflow 文件被删除/改型后由热重载调用（契约 §3.7 三段 diff 的
      # 「消失注销」）。返回是否确有该条目，便于对账报告只记真实变更。
      def unregister(workflow_id : String) : Bool
        @workflows.delete(workflow_id) != nil
      end

      # fork/join 编排动作处理（M4.1-WP5）：登记 expectation（fork）/ 返回
      # 汇聚状态（join）。分身执行由 ForkManager 执行体在触发面完成。
      # 派发异常收口：已创建的 fork_child 任务 fail 落终态、expectation 置
      # expired（members_final=0 行 judge 跳过，须直接 transition）。
      private def close_dispersed_fork(executor : ::Sebas::Orchestration::Fork::Executor,
                                       _run_id : String) : Nil
        fork_id = executor.last_fork_id
        return if fork_id.nil?
        row = @store.expectation?(fork_id)
        return if row.nil?
        # 终态保护与计数分离（CodeRabbit）：已终态成员保留；其余成员尝试
        # fail_task 后重读状态，只统计实际处于终态者（fail_task 抛错不递增）。
        Array(String).from_json(row.members).each do |task_id|
          status = @store.task_status?(task_id)
          next if status && %w[done failed cancelled].includes?(status) # 已终态不覆写
          @store.fail_task(task_id, "fork dispatch failed") rescue nil
        end
        settled = Array(String).from_json(row.members).count do |task_id|
          status = @store.task_status?(task_id)
          status && %w[done failed cancelled].includes?(status)
        end
        @store.transition_expectation(row.id, "open", "expired",
          settled_count: settled, result: "dispatch failed")
      rescue
        nil # 收口本身失败不掩盖原始异常
      end

      # snapshot.window 解析：as_i64? 先查 Int32 范围再转换——越界值返回 nil
      # 交由校验错误通路（不在字段校验前抛 OverflowError 绕过 ToolResult 通路）。
      private def parse_window(args : JSON::Any) : Int32?
        args.dig?("snapshot", "window").try(&.as_i64?).try do |value|
          value.in?(Int32::MIN..Int32::MAX) ? value.to_i32 : nil
        end
      end

      # fork 必填字段校验（ Validator 前置：缺字段不被运行时默认值吞掉）。
      # ameba:disable Metrics/CyclomaticComplexity — 字段逐项校验直译卡面规则
      private def fork_arg_errors(args : JSON::Any) : Array(String)
        errors = [] of String
        task = args["task"]?.try(&.as_s?)
        count = args["count"]?.try(&.as_i?)
        mode = args["mode"]?.try(&.as_s?)
        deadline = args["deadline"]?.try(&.as_i?)
        window = parse_window(args)
        errors << "缺 task" if task.nil? || task.empty?
        errors << "缺 count（必填）" if count.nil?
        errors << "count 必须为正整数" if count && count <= 0
        errors << "缺 mode（必填）" if mode.nil?
        errors << "mode 必须为 all/any/allSettled" if mode && !%w[all any allSettled].includes?(mode)
        errors << "缺 deadline（必填）" if deadline.nil?
        if args.dig?("snapshot", "window") && (window.nil? || window < 0)
          errors << "snapshot.window 必须为非负整数（Int32 范围内）"
        end
        errors
      end

      # fork/join 编排动作处理（M4.1-WP5）：fork 经 Executor 实际派发分身并等
      # 终态（JoinWriter 回写父会话在 Executor 内完成）；join 返回汇聚状态。
      # 保存真实 run_id 与 ctx_session（CodeRabbit：父子关系与回写归属必须锚
      # 当前 run 与调用会话，不用固定占位）。
      private def fork_join_action(action : DSL::Action, run_id : String,
                                   ctx_session : String) : Tools::ToolResult
        args = ::JSON.parse(action.args)
        case action.tool
        when "fork"
          validation_errors = fork_arg_errors(args)
          unless validation_errors.empty?
            return Tools::ToolResult.fail("fork #{action.id}: #{validation_errors.join("；")}", "invalid_args", Tools::ErrorCategory::Permanent)
          end

          # 校验通过后字段必有值；从 args 重读（nil 已被 fork_arg_errors 拒绝）。
          # snapshot.window/include 透传 DSL 显式声明（缺失用默认，不覆盖声明）
          input = ::Sebas::Orchestration::Fork::SnapshotBuilder::Input.new(
            task: args["task"]?.try(&.as_s?) || "", count: args["count"]?.try(&.as_i?) || 0,
            window: args.dig?("snapshot", "window").try(&.as_i?),
            include: args.dig?("snapshot", "include").try(&.as_a?)
              .try(&.map { |item| item.as_s? || "" }),
            tools: nil, role: nil,
            mode: args["mode"]?.try(&.as_s?) || "allSettled",
            deadline: args["deadline"]?.try(&.as_i?) || 3600
          )
          executor = ::Sebas::Orchestration::Fork::Executor.new(
            @store, ::Sebas::Orchestration::Fork::Expectations.new(@store), @fork_provider_factory,
            lifecycle: @lifecycle
          )
          # 派发异常收口（CodeRabbit）：任何异常（工厂/provider/存储）发生时，
          # 已创建子任务与 expectation 进入终态（fail_task + expired），动作
          # 失败交给引擎既有失败处理（memo 不留 running，重放重跑动作）。
          begin
            # 分身 agent 段 = 父会话键首段（五段键 agent:...），非 account_id
            # （CodeRabbit：执行与回写须用同一会话键 agent 段）
            parent_agent_id = ctx_session.split(":")[1]? || @account_id
            fork_id, results = executor.run_with_fork_id(run_id, ctx_session, parent_agent_id, "", "", input)
          rescue ex
            close_dispersed_fork(executor, run_id)
            # 派发失败但残留已确定性收口（子任务终态 + memo 不留 running，重放
            # 重跑动作）：结果已定，瞬态/永久不可判定 → 稳定码不带分类
            return Tools::ToolResult.fail("fork #{action.id} 派发失败：#{ex.message}", "fork_dispatch_failed", nil)
          end
          ::Sebas::Orchestration::Fork::JoinWriter.new(@store).write(fork_id)
          Tools::ToolResult.success(%({"fork_id": "#{fork_id}", "members": #{results.size}}))
        else # join
          fork_id = args["fork_id"]?.try(&.as_s?) || ""
          row = @store.expectation?(fork_id)
          row ? Tools::ToolResult.success(%({"fork_id": "#{fork_id}", "status": "#{row.status}"})) : Tools::ToolResult.fail("join: unknown fork_id #{fork_id}", "join_unknown_fork", Tools::ErrorCategory::Permanent)
        end
      end

      # 协作式取消收口（M9.2-WP3 #710，proposal §3.9）：清标记 → 终态落
      # `stopped`（区别于 failed/done，审计可区分人工中止）→ ledger
      # `run.cancelled`；intent 保持 dispatched，由 run 终态单独表达中止。
      private def stop_cancelled_run(workflow : DSL::Workflow, run_id : String, ctx_session : String,
                                     phase : Int32) : Tools::ToolResult
        @cancellations.clear(run_id)
        @store.stop_task(run_id, %({"cancelled": true, "phase": #{phase}}))
        @ledger.try(&.append(run_id, "run.cancelled", %({"phase": #{phase}, "mode": "cooperative"})))
        emit_run_terminal(workflow, run_id, ctx_session, "stopped")
        Log.info { "run #{run_id} cancelled at phase #{phase} (cooperative)" }
        Tools::ToolResult.fail("run #{run_id}: cancelled at phase #{phase}", "run_cancelled", Tools::ErrorCategory::Permanent)
      end

      # 动作实参（M9.2-WP4 #711）：DSL `idempotency_key` 展开 `${trigger.event_id}`
      # 后注入 message.send 实参；显式 args 已有键时不覆盖（动作级声明优先）。
      # 其余工具不额外注入，避免无关工具收到未知字段。
      private def action_args(action : DSL::Action, idempotency_scope : String) : ::JSON::Any
        args = ::JSON.parse(action.args)
        key = expand_idempotency_key(action.idempotency_key, idempotency_scope)
        return args if key.empty?
        if hash = args.as_h?
          hash["idempotency_key"] = ::JSON::Any.new(key) unless hash.has_key?("idempotency_key")
        end
        args
      end

      private def expand_idempotency_key(key : String, scope : String) : String
        return "" if key.empty?
        scope.empty? ? key : key.gsub("${trigger.event_id}", scope)
      end

      private def execute_phases(run_id : String, workflow : DSL::Workflow,
                                 ctx_session : String, from_phase : Int32 = 0,
                                 lease_owner : String? = nil,
                                 idempotency_scope : String = "") : Tools::ToolResult
        @ledger.try(&.append(run_id, "run.start", %({"workflow": "#{workflow.id}", "actions": #{workflow.actions.size}})))
        effects_ledger = Tools::EffectsLedger.new
        workflow.actions.each_with_index do |action, index|
          next if index < from_phase # 重放：跳过已 checkpoint 的 phase（不重复执行）

          # 协作式取消（M9.2-WP3 #710）：每个动作开始前查标记，命中即不再
          # 开始后续动作；上一步动作已跑完才走到这里，不存在半途打断。
          if @cancellations.cancelled?(run_id)
            return stop_cancelled_run(workflow, run_id, ctx_session, index)
          end

          # 续跑租约保活（#350 review 意见①）：租约失守（过期被他者接管）即停，
          # 不带病执行后续动作——执行权竞争由下方 memo 原子认领兜底
          if owner = lease_owner
            unless @store.lease_heartbeat(run_id, owner)
              detail = "recovery lease lost (taken over by another owner); stopping"
              @store.fail_task(run_id, detail)
              @ledger.try(&.append(run_id, "run.lease_lost", %({})))
              emit_run_terminal(workflow, run_id, ctx_session, "failed", action.id, detail)
              return Tools::ToolResult.fail("run #{run_id}: #{detail}", "run_lease_lost", Tools::ErrorCategory::OutcomeUnknown)
            end
          end

          # 决策级幂等（M5.1-WP4 Run 恢复层口径）：done 终态跳过；failed 终态
          # 拒绝重跑（#350 review 意见②——memo_replace(failed) 与 fail_task 间
          # 崩溃时，恢复重跑 failed 动作会在副作用类工具上跨崩溃循环重复投递；
          # 失败重试语义归上层，不由恢复路径承担）；执行权经 memo 原子认领
          # （INSERT OR IGNORE 恰一胜，接管竞态下恰一进程执行）——认领失败时
          # 仅 safe 可直接执行（双执行无害），effectful fail-closed 不静默重放
          # （旧实现把 running 当完成推进 checkpoint，正是 outcome_unknown 要修的缺陷）
          memo_key = "action:#{run_id}:#{action.id}"
          existing = @store.memo_get(memo_key)
          state = RunRecovery.classify_action(existing)
          if state.completed?
            @store.checkpoint(run_id, index + 1)
            next
          end
          if state.failed?
            detail = "action #{action.id} previously failed (memo kept); recovery refuses retry"
            @store.fail_task(run_id, detail)
            @ledger.try(&.append(run_id, "action.retry_refused", %({"id": "#{action.id}"})))
            emit_run_terminal(workflow, run_id, ctx_session, "failed", action.id, detail)
            return Tools::ToolResult.fail("run #{run_id} failed at #{action.id}: previously failed", "action_previously_failed", Tools::ErrorCategory::Permanent)
          end
          claimed = @store.memo_insert?(memo_key, "running")
          unless claimed || RunRecovery.replayable?(action.replay)
            detail = "action #{action.id} execution claim not acquired (interrupted residue or concurrent owner); outcome_unknown"
            @store.fail_task(run_id, detail)
            @ledger.try(&.append(run_id, "action.outcome_unknown", %({"id": "#{action.id}", "reason": "claim_lost"})))
            emit_run_terminal(workflow, run_id, ctx_session, "failed", action.id, detail)
            return Tools::ToolResult.fail("run #{run_id} outcome_unknown at #{action.id}", "action_claim_lost", Tools::ErrorCategory::OutcomeUnknown)
          end

          @ledger.try(&.append(run_id, "action.start", %({"id": "#{action.id}", "tool": "#{action.tool}"})))
          # fork/join 不走默认工具注册表（不支持这两个原语）——编排处理路径：
          # fork 经 Executor 实际派发分身并等待终态（M4.1-WP3 执行体），join 返回
          # 汇聚状态；生产 agent_turn 不动（Q3）。
          result = if {"fork", "join"}.includes?(action.tool)
                     fork_join_action(action, run_id, ctx_session)
                   else
                     execute_workflow_tool(workflow, action, run_id, ctx_session,
                       idempotency_scope, effects_ledger)
                   end
          persist_workflow_effects(run_id, effects_ledger)

          if result.ok?
            # phase 尾 commit checkpoint + 结果 memo（效应三明治第②③步）
            @store.memo_replace(memo_key, "done:#{result.output[0, 120]}")
            @store.checkpoint(run_id, index + 1)
            @ledger.try(&.append(run_id, "action.done", %({"id": "#{action.id}"})))
          else
            return action_failed(workflow, run_id, ctx_session, action, memo_key, result)
          end
        end
        @store.complete_task(run_id, %({"workflow": "#{workflow.id}", "actions": #{workflow.actions.size}}))
        @cancellations.clear(run_id) # 正常终态也清理标记，避免集合条目泄漏
        @ledger.try(&.append(run_id, "run.done", %({"workflow": "#{workflow.id}"})))
        hook_bus.observe("task.end", JSON.parse("{}"),
          JSON.parse(%({"task_id": #{run_id.to_json}, "status": "done"})))
        emit_run_terminal(workflow, run_id, ctx_session, "done")
        Tools::ToolResult.success("run #{run_id} completed")
      end

      # 统一治理上下文：workflow 动作经既有 Executor（审批/hook/台账/预算），
      # MCP 动作按 workflow.agent（缺省 main）取有效投影并重查精确 allow；
      # 未授权时不进入 Executor/远端 Caller（零远端请求）。
      private def execute_workflow_tool(workflow : DSL::Workflow, action : DSL::Action,
                                        run_id : String, ctx_session : String,
                                        idempotency_scope : String,
                                        effects_ledger : Tools::EffectsLedger) : Tools::ToolResult
        args = action_args(action, idempotency_scope)
        mode = action.approval_mode.empty? ? "deny" : action.approval_mode
        unless action.tool.starts_with?("mcp.")
          ctx = Tools::ToolContext.new(ctx_session, @account_id, run_id, @store,
            effects_ledger, @approvals, true, mode)
          return @executor.run(action.tool, args, ctx)
        end
        config = @config_provider.call
        agent_id = RunSession.agent_id(workflow, config)
        agent = config.agents[agent_id]?
        unless agent
          return Tools::ToolResult.fail("MCP tool '#{action.tool}' denied: unknown agent '#{agent_id}'",
            "permission_denied", Tools::ErrorCategory::Permanent)
        end
        allow = agent.tools.try(&.allow) || ["*"]
        unless allow.includes?(action.tool)
          return Tools::ToolResult.fail(
            "MCP tool '#{action.tool}' not allowed for agent '#{agent_id}' (exact allow required)",
            "permission_denied", Tools::ErrorCategory::Permanent)
        end
        executor = @mcp_executor_provider.try(&.call(agent_id)) || @executor
        request_id = "#{run_id}:#{action.id}"
        ctx = Tools::ToolContext.new(ctx_session, agent_id, request_id, @store,
          effects_ledger, @approvals, true, mode)
        executor.run(action.tool, args, ctx)
      end

      private def persist_workflow_effects(run_id : String,
                                           effects_ledger : Tools::EffectsLedger) : Nil
        return if effects_ledger.entries.empty?
        payload = effects_ledger.entries.map(&.to_json_object).to_json
        @store.update_task_effects(run_id, payload)
      rescue ex
        Log.warn(exception: ex) { "persist workflow effects failed (run=#{run_id})" }
      end

      # 动作失败收口（M10-WP3 #831 从 execute_phases 拆出守圈复杂度）：顺序即
      # §8 契约——先失败审计（memo/fail_task/ledger/task.end），后恢复服务挂钩，
      # run 级返回值原样透传结构化错误面。
      private def action_failed(workflow : DSL::Workflow, run_id : String, ctx_session : String,
                                action : DSL::Action, memo_key : String,
                                result : Tools::ToolResult) : Tools::ToolResult
        # 动作失败：意图 memo 标 failed 允许重试；run 标 failed；intent 保持 dispatched
        @store.memo_replace(memo_key, "failed:#{result.error}")
        @store.fail_task(run_id, "action #{action.id} failed: #{result.error}")
        @ledger.try(&.append(run_id, "action.failed", %({"id": "#{action.id}", "error": #{result.error.to_json}})))
        # task.end（observe）：终态不得被改变，失败原因结构化（code 必带）。
        # code 改传工具结果的稳定码（M10-WP1 §4「task.end 稳定码与 ToolResult
        # 一致」）；未分类工具错误保留 action_failed 兼容映射与审计语义
        end_code = result.code || "action_failed"
        end_payload = {
          "task_id": run_id, "status": "failed",
          "error": {"code": end_code,
                    "message": "action #{action.id} failed: #{result.error}"},
        }
        hook_bus.observe("task.end", JSON.parse("{}"), JSON.parse(end_payload.to_json))
        # 恢复服务挂钩（§8 顺序契约）：失败审计已全部落定，此后才允许建/刷新
        # 恢复记录。挂钩异常不改变本次失败返回值（恢复是失败审计的下游）。
        if handler = @on_action_failed
          begin
            handler.call(workflow, run_id, action, result)
          rescue ex
            Log.error(exception: ex) { "recovery hook failed for run #{run_id} action #{action.id}" }
          end
        end
        emit_run_terminal(workflow, run_id, ctx_session, "failed", action.id, result.error)
        # run 级返回值传播结构化错误面（code/category/retry_after 原样透传，
        # 未分类保持 nil——不猜分类）；code 缺失时补 action_failed 兼容映射
        Tools::ToolResult.fail("run #{run_id} failed at #{action.id}: #{result.error}",
          end_code, result.category, result.retry_after)
      end
    end
  end
end
