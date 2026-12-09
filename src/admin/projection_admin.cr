require "json"
require "../log"
require "../platform/store/store"
require "../orchestration/calendar/projection_revoke"

# 受控投影管理面（M7.1-WP2 #89，calendar-adapter-contract.md §9.5 审计查询、
# §9.7 撤销语义）：IPC 与 HTTP 两个入口共用本类，只产 (code, body)。
#
# 命令集闭集（卡面 #89）：读 projections.list；写 projections.revoke。
# 撤销执行委托 ProjectionRevoker（与写端口同口径的启停与允许清单），本类只做
# 参数收集、结果渲染与错误码映射，不实现撤销语义。
#
# 三条纪律：
# 1. revoker 未装配（nil）即 503 fail-closed——没有装配就不假装撤销成功；
# 2. actor 必填：撤销是审计事件，没有发起人的撤销不成立；
# 3. 结果如实渲染成员逐条结论与计数：一批 5 条中 1 条失败必须显示 4 成功
#    1 失败，不得压成「已撤销」。
module Sebas
  module Admin
    class ProjectionAdmin
      Log = ::Sebas::Log.for("admin.projections")

      READ_COMMANDS  = %w[projections.list]
      WRITE_COMMANDS = %w[projections.revoke]

      DEFAULT_LIMIT =  20
      MAX_LIMIT     = 100

      getter store : ::Sebas::Platform::Store::Store

      def initialize(@store : ::Sebas::Platform::Store::Store,
                     @revoker : ::Sebas::Orchestration::Calendar::ProjectionRevoker? = nil)
      end

      def revoker? : Bool
        !@revoker.nil?
      end

      # 命令表分发；分支即命令本身（同 CommitmentAdmin#handle 口径）
      def handle(command : String, params : ::JSON::Any) : Tuple(Int32, String)
        case command
        when "projections.list"   then list(params)
        when "projections.revoke" then revoke(params)
        else
          {400, %({"error": "unknown command: #{command}"})}
        end
      rescue ex : ::Sebas::Orchestration::Calendar::ProjectionError
        {projection_status(ex.code),
         %({"error": #{ex.message.to_s.inspect}, "code": #{ex.code.inspect}})}
      rescue ex : ArgumentError
        {400, %({"error": #{ex.message.to_s.inspect}})}
      end

      # ---- 读命令：批次审计查询（按批次、状态、时间窗、结果） ----

      private def list(params : ::JSON::Any) : Tuple(Int32, String)
        limit = param_int(params, "limit", DEFAULT_LIMIT, 1, MAX_LIMIT)
        status = param_string(params, "status")
        batch_id = param_string(params, "batch_id")
        since = time_param(params, "since")
        before = time_param(params, "before")

        batches = if batch_id
                    # 按批次精确查：不存在即空列表，不报错（读命令不产生副作用）
                    batch = @store.projection_batch(batch_id)
                    batch && (status.nil? || batch.status == status) ? [batch] : [] of ::Sebas::Platform::Store::ProjectionBatchRow
                  else
                    @store.projection_batches(status: status, limit: limit, since: since, before: before)
                  end

        body = batches.map do |row|
          summary = @store.projection_batch_summary(row)
          {
            batch_id:      row.batch_id,
            provider:      row.provider,
            account_id:    row.account_id,
            collection_id: row.collection_id,
            status:        row.status,
            created_at:    row.created_at,
            updated_at:    row.updated_at,
            revoked_by:    row.revoked_by,
            revoked_at:    row.revoked_at,
            counts:        summary.counts,
            verification:  verification_json(row.provider),
          }
        end
        {200, {batches: body, total: body.size}.to_json}
      end

      # ---- 写命令：整批撤销 ----

      private def revoke(params : ::JSON::Any) : Tuple(Int32, String)
        revoker = @revoker
        unless revoker
          # fail-closed：没装配撤销器就明确拒绝，不返回假的成功
          return {503, %({"error": "projection revoker not wired", "code": "revoker_not_wired"})}
        end

        batch_id = required_string(params, "batch_id")
        actor = required_string(params, "actor")
        report = revoker.revoke(batch_id, actor)

        body = {
          batch_id:      report.batch_id,
          status:        report.status,
          actor:         report.actor,
          counts:        report.counts,
          fully_revoked: report.fully_revoked?,
          verification:  verification_json(@store.projection_batch(batch_id).try(&.provider) || ""),
          members:       report.members.map do |member|
            {
              subject_id:   member.subject_id,
              outcome:      member.outcome,
              revoke_state: member.revoke_state,
              error_code:   member.error_code,
            }
          end,
        }
        {200, body.to_json}
      end

      # 写路径的验证标注（#637）：与读路径共用 verification.cr 的三值口径。
      # 未知 provider 返回「实验/未验证」，管理面因此不可能读成「已与真实服务互通」。
      private def verification_json(provider : String) : Hash(String, ::JSON::Any)
        view = ::Sebas::Orchestration::Calendar::Verification.write_annotation(provider)
        {
          "status"       => ::JSON::Any.new(view.status),
          "label"        => ::JSON::Any.new(view.label),
          "experimental" => ::JSON::Any.new(view.experimental),
        }
      end

      # 错误码 → HTTP 语义：未知批次 404；未装配/停用 503；越权 403；状态冲突 409
      private def projection_status(code : String) : Int32
        case code
        when "unknown_batch"                            then 404
        when "missing_actor"                            then 400
        when "projection_disabled", "revoker_not_wired" then 503
        when "target_not_allowed"                       then 403
        when "batch_not_revocable", "nothing_to_revoke" then 409
        else                                                 400
        end
      end

      private def required_string(params : ::JSON::Any, key : String) : String
        value = param_string(params, key)
        raise ArgumentError.new("#{key} 不能为空") if value.nil?
        value
      end

      private def param_string(params : ::JSON::Any, key : String) : String?
        raw = params.as_h?.try(&.[key]?)
        return if raw.nil?
        value = raw.as_s?.try(&.strip)
        return if value.nil? || value.empty?
        value
      end

      private def param_int(params : ::JSON::Any, key : String, fallback : Int32,
                            min : Int32, max : Int32) : Int32
        raw = params.as_h?.try(&.[key]?)
        return fallback if raw.nil?
        value = raw.as_i? || raw.as_s?.try(&.to_i?)
        raise ArgumentError.new("#{key} 必须是整数") if value.nil?
        raise ArgumentError.new("#{key} 超出范围 #{min}..#{max}") if value < min || value > max
        value
      end

      # 时间窗参数接受 ISO8601 UTC（...Z）；无法解析即 400，不静默忽略
      private def time_param(params : ::JSON::Any, key : String) : String?
        value = param_string(params, key)
        return if value.nil?
        begin
          ::Time.parse_utc(value, "%FT%TZ")
        rescue ::Time::Format::Error
          raise ArgumentError.new("#{key} 必须为 ISO8601 UTC（YYYY-MM-DDTHH:MM:SSZ）")
        end
        value
      end
    end
  end
end
