require "./projection"
require "../../log"

# 受控投影的整批撤销（M7.1-WP2 #89；契约 calendar-adapter-contract.md
# §9.2 撤销侧状态机、§9.5 撤销审计、§9.7 失败与撤销语义）。
#
# 三条边界：
# 1. 撤销以批次为粒度，不提供「只撤其中一条」的入口（§9.2）；成员结果只记在
#    批次内，不产生独立撤销单元。
# 2. 撤销只作用于已确认写入的成员（result ∈ created/updated/adopted 且带
#    remote_ref）。从未写成的成员记 skipped，不假装撤过。
# 3. 撤销前做版本比对：远端 etag 与落库 etag 不一致即 conflicted，交用户决定，
#    不覆盖别人的手工修改；该成员不发删除请求。
#
# 撤销的失败面不压缩成一个布尔：单条失败保留「4 成功 1 失败」的可数事实
# （卡面验收），批次终态取 revoked / revoke_failed 两值之一（§9.2）。
module Sebas
  module Orchestration
    module Calendar
      record RevokeMemberOutcome,
        member_id : String,
        member_index : Int32,
        subject_id : String,
        revoke_state : String,
        outcome : String,
        error_code : String? = nil do
        def revoked? : Bool
          outcome == "revoked"
        end

        def conflicted? : Bool
          outcome == "conflicted"
        end

        def skipped? : Bool
          outcome == "skipped"
        end

        def failed? : Bool
          outcome == "failed"
        end
      end

      # 撤销报告：成员逐条可见 + 四类计数（管理面展示的事实来源）
      record RevokeReport,
        batch_id : String,
        status : String,
        actor : String,
        members : Array(RevokeMemberOutcome) do
        def revoked : Array(RevokeMemberOutcome)
          members.select(&.revoked?)
        end

        def failures : Array(RevokeMemberOutcome)
          members.select { |member| member.failed? || member.conflicted? }
        end

        def skipped : Array(RevokeMemberOutcome)
          members.select(&.skipped?)
        end

        def counts : Hash(String, Int32)
          {
            "revoked"    => revoked.size,
            "failed"     => members.count(&.failed?),
            "conflicted" => members.count(&.conflicted?),
            "skipped"    => skipped.size,
          }
        end

        def fully_revoked? : Bool
          status == "revoked"
        end
      end

      # 整批撤销执行器：与 ProjectionWriter 共用启停与目标允许清单口径。
      class ProjectionRevoker
        Log = ::Sebas::Log.for("calendar.projection.revoke")

        # 已确认写入的成员结果（§9.7「撤销只作用于已确认写入的成员」）
        WRITTEN_RESULTS = %w[created updated adopted]
        # 允许发起撤销的批次状态：写入已停（committing 在途不撤，§9.4）
        REVOCABLE_STATUSES = %w[committed partial_failure revoke_failed]

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @transport : ProjectionTransport,
                       @enabled : Bool = false,
                       @allowed_targets : Array(ProjectionTarget)? = nil)
        end

        def revoke(batch_id : String, actor : String) : RevokeReport
          batch = @store.projection_batch(batch_id)
          raise ProjectionError.new("批次 #{batch_id} 不存在", "unknown_batch") if batch.nil?
          if actor.strip.empty?
            raise ProjectionError.new("撤销必须记录发起人（actor）", "missing_actor")
          end

          ensure_enabled!
          ensure_target_allowed!(target_of(batch))

          # 幂等：已撤销的批次再撤一次不产生第二次远端删除
          return report(batch_id, "revoked", actor) if batch.status == "revoked"

          unless REVOCABLE_STATUSES.includes?(batch.status)
            raise ProjectionError.new(
              "批次 #{batch_id} 当前状态 #{batch.status} 不可撤销", "batch_not_revocable"
            )
          end

          written = @store.projection_members(batch_id).select { |member| revocable?(member) }
          if written.empty?
            raise ProjectionError.new("批次 #{batch_id} 没有可撤销的成员", "nothing_to_revoke")
          end

          # 先落审计（谁在何时发起）再做远端动作：中途崩溃也留得下发起记录
          target = target_of(batch)
          @store.set_projection_batch_revoke!(
            batch_id, "revoking", actor, ::Time.utc.to_rfc3339(fraction_digits: 9)
          )

          members = @store.projection_members(batch_id)
          members.each { |member| revoke_member(target, member) }

          status = terminal_status(batch_id)
          @store.set_projection_batch_revoke!(
            batch_id, status, actor, ::Time.utc.to_rfc3339(fraction_digits: 9)
          )
          report(batch_id, status, actor)
        end

        private def revocable?(member : ::Sebas::Platform::Store::ProjectionMemberRow) : Bool
          WRITTEN_RESULTS.includes?(member.result) && !member.remote_ref.nil?
        end

        private def revoke_member(target : ProjectionTarget,
                                  member : ::Sebas::Platform::Store::ProjectionMemberRow) : Nil
          unless revocable?(member)
            # 从未写成的成员：不假装撤过（§9.7），撤销状态保持 not_applicable
            return
          end

          # revocable? 已保证 remote_ref 非空；这里再显式收窄一次类型
          remote_ref = member.remote_ref
          return if remote_ref.nil?
          begin
            outcome = @transport.revoke(target, remote_ref, member.remote_etag)
            case outcome.result
            when "revoked"
              @store.set_projection_member_revoke!(member.member_id, "revoked", "current", nil)
            when "absent"
              # 远端已无此对象：按已撤销记账，但把「本来就不在」留成证据
              @store.set_projection_member_revoke!(
                member.member_id, "revoked", "current", "already_absent"
              )
            when "conflicted"
              # 撤销前版本比对不一致：不覆盖别人的手工修改，交用户决定
              @store.set_projection_member_revoke!(
                member.member_id, "pending", "conflicted", "conflicted"
              )
            else
              @store.set_projection_member_revoke!(
                member.member_id, "revoke_failed", "current",
                outcome.error_code || "revoke_failed"
              )
            end
          rescue error : ProjectionError
            @store.set_projection_member_revoke!(
              member.member_id, "revoke_failed", "current", error.code
            )
          rescue ::IO::TimeoutError
            # 撤销超时属结果不确定：标 revoke_failed 不声称已撤销（§9.7）
            @store.set_projection_member_revoke!(member.member_id, "revoke_failed", "current", "timeout")
          rescue error
            Log.warn { "projection revoke error: #{error.class}" }
            @store.set_projection_member_revoke!(
              member.member_id, "revoke_failed", "current", "transport_error"
            )
          end
        end

        # 终态：可撤销成员全部 revoked 才算 revoked，其余一律 revoke_failed
        private def terminal_status(batch_id : String) : String
          members = @store.projection_members(batch_id)
          pending_failures = members.any? do |member|
            member.revoke_state == "revoke_failed" || member.sync_state == "conflicted"
          end
          pending_failures ? "revoke_failed" : "revoked"
        end

        private def report(batch_id : String, status : String, actor : String) : RevokeReport
          members = @store.projection_members(batch_id).map do |member|
            RevokeMemberOutcome.new(
              member_id: member.member_id,
              member_index: member.member_index,
              subject_id: member.subject_id,
              revoke_state: member.revoke_state,
              outcome: outcome_of(member),
              error_code: member.error_code
            )
          end
          RevokeReport.new(batch_id, status, actor, members)
        end

        private def outcome_of(member : ::Sebas::Platform::Store::ProjectionMemberRow) : String
          case member.revoke_state
          when "revoked"       then "revoked"
          when "revoke_failed" then "failed"
          else
            member.sync_state == "conflicted" ? "conflicted" : "skipped"
          end
        end

        private def target_of(batch : ::Sebas::Platform::Store::ProjectionBatchRow) : ProjectionTarget
          ProjectionTarget.new(batch.provider, batch.account_id, batch.collection_id)
        end

        private def ensure_enabled! : Nil
          return if @enabled
          # 关闭时零远端请求的口径同样约束撤销（§9.4）：要撤销先显式开开关
          raise ProjectionError.new("受控投影已停用，未发起任何撤销", "projection_disabled")
        end

        private def ensure_target_allowed!(target : ProjectionTarget) : Nil
          allowed = @allowed_targets
          return if allowed.nil?
          return if allowed.any? { |candidate| candidate.key == target.key }
          raise ProjectionError.new(
            "目标 #{target.provider}/#{target.collection_id} 不在允许清单内", "target_not_allowed"
          )
        end
      end
    end
  end
end
