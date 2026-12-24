require "json"
require "../log"
require "../platform/store/store"
require "../tools/executor"
require "./ledger"
require "./dsl/dsl"
require "./run_id"

# workflow 运行回执（M11.4-WP2 #965，workflow-report-channel.md §4.2/§4.4）。
# 终态事实落定后，以合成 message.send 发出声明式回执；不回写 run 状态，
# 投递失败只留账本，不重试。活动恢复记录存在时暂缓（M11.4-WP3 #966），
# 恢复收口后经 `on_recovery_closed` 按原 Run 谱系补发一次。
module Sebas
  module Orchestration
    module ReportRenderer
      extend self

      # 只替换七个已定义变量；未知 `${...}` 原样保留。失败事实只在
      # failed 状态有值，错误文本与 ledger action.failed 同源并截断至 500 字符。
      def render(template : String, workflow_id : String, run_id : String, status : String,
                 trigger_event_id : String, trigger_source : String,
                 failed_action : String? = nil, error : String? = nil) : String
        failed = status == "failed"
        values = {
          "workflow.id"       => workflow_id,
          "run.id"            => run_id,
          "run.status"        => status,
          "run.failed_action" => failed ? (failed_action || "") : "",
          "run.error"         => failed ? (error || "")[0, 500] : "",
          "trigger.event_id"  => trigger_event_id,
          "trigger.source"    => trigger_source,
        }
        template.gsub(/\$\{([^}]+)\}/) do |whole, match|
          values[match[1]]? || whole
        end
      end
    end

    class ReportDelivery
      Log = Sebas::Log.for("orchestration.report")

      def initialize(@store : ::Sebas::Platform::Store::Store,
                     @executor : ::Sebas::Tools::Executor,
                     @ledger : Ledger)
      end

      # Engine 终态挂钩入口。参数与 Engine#on_run_terminal 一致。
      def on_run_terminal(workflow : DSL::Workflow, run_id : String, ctx_session : String,
                          status : String, failed_action : String? = nil,
                          error : String? = nil) : Nil
        policy = workflow.report
        return unless policy
        return unless policy.on.includes?(status)
        # 有活动恢复记录（四持久态或 claimed）的谱系暂缓：终态暂不回执，
        # 留待恢复收口（§4.3）。
        return if recovery_deferred?(run_id)
        deliver(workflow, policy, run_id, ctx_session, status, failed_action, error)
      end

      # 恢复收口回执入口（M11.4-WP3 #966）：收口时记录仍处于活动/claimed
      # 状态，故绕过活动记录暂缓；仍受 `on` 过滤与幂等屏障约束。
      def on_recovery_closed(workflow : DSL::Workflow, run_id : String, ctx_session : String,
                             status : String, failed_action : String? = nil,
                             error : String? = nil) : Nil
        policy = workflow.report
        return unless policy
        return unless policy.on.includes?(status)
        deliver(workflow, policy, run_id, ctx_session, status, failed_action, error)
      end

      private def deliver(workflow : DSL::Workflow, policy : DSL::ReportPolicy,
                          run_id : String, ctx_session : String, status : String,
                          failed_action : String?, error : String?) : Nil
        # 收口重扫/崩溃循环重扫的幂等屏障：已有任何 report.* 事件即已评估，
        # 包括只有 report.requested 的丢失窗口——不补发、不重试。
        return if report_evaluated?(run_id)

        trigger_event_id = RunId.trigger_scope_for(run_id)
        key = "report:#{trigger_event_id}:#{status}"
        content = ReportRenderer.render(
          policy.template, workflow.id, run_id, status,
          trigger_event_id, workflow.trigger.source, failed_action, error
        )
        payload = {
          "status"          => status,
          "idempotency_key" => key,
          "channel"         => policy.channel,
          "account"         => policy.account,
        }
        begin
          @ledger.append(run_id, "report.requested", payload.to_json)
        rescue ex
          Log.error(exception: ex) { "could not record requested report for run #{run_id} (#{status})" }
          return
        end

        args = JSON.parse({
          channel:         policy.channel,
          account:         policy.account,
          peer:            policy.peer,
          content:         content,
          idempotency_key: key,
        }.to_json)
        ctx = ::Sebas::Tools::ToolContext.new(ctx_session, "engine", run_id, @store)
        begin
          result = @executor.run("message.send", args, ctx)
        rescue ex
          Log.error(exception: ex) { "report delivery failed for run #{run_id} (#{status})" }
          append_outcome(run_id, "report.failed", payload.merge({"error_code" => "send_failed"}))
          return
        end

        if result.ok?
          append_outcome(run_id, "report.sent", payload)
        else
          append_outcome(run_id, "report.failed", payload.merge({"error_code" => result.code || "send_failed"}))
        end
      end

      # 按原 Run 判定活动恢复记录（Attempt 的终态同样回挂原 Run 身份）。
      # 查询失败 fail-closed 暂缓：宁可留给收口，不冒险双报。
      private def recovery_deferred?(run_id : String) : Bool
        @store.active_run_recovery_for?(RunId.original_for(run_id))
      rescue ex
        Log.warn(exception: ex) { "could not inspect active recovery for run #{run_id}; deferring report" }
        true
      end

      # 投递结果已确定后的账本写入。写失败只能留 requested 证据，不能
      # 把已送达回执改写成 failed；也不向调用方抛出、不触发重试。
      private def append_outcome(run_id : String, kind : String, payload : Hash(String, String)) : Nil
        @ledger.append(run_id, kind, payload.to_json)
      rescue ex
        Log.error(exception: ex) { "could not record #{kind} for run #{run_id}" }
      end

      private def report_evaluated?(run_id : String) : Bool
        @ledger.replay(run_id).any?(&.kind.starts_with?("report."))
      rescue ex
        Log.warn(exception: ex) { "could not inspect report ledger for run #{run_id}" }
        true
      end
    end
  end
end
