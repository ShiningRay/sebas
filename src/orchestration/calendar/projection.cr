require "digest/sha256"
require "json"
require "../../log"

# 受控投影写端口（M7.1-WP1 #88；契约 calendar-adapter-contract.md §9）。
#
# 定位：M6 交付的是只读适配器契约（§2.1 明确禁止 create/update/put/delete/
# sync_bidirectional）。本节不放开那些禁止项，而是**另开一个写端口**：
# 写能力只能经 ProjectionWriter + ProjectionTransport 暴露，读适配器接口保持
# 只读不变。写端口的所有调用都以「有批次身份」为前提（§9.8）。
#
# 三条硬规则（对应 §9.3 / §9.7 / §9.4）：
# 1. 幂等：幂等键由批次内不变量派生（批次身份 + 成员序号 + 操作 + 目标三元组 +
#    规范化载荷摘要），同一请求重放拿到同一批次与同一键，直接回读既有结果，
#    不会产生第二条远端实体；
# 2. 部分失败：单条失败不吞掉同批已成功的写，批次落 partial_failure，失败成员
#    保持可重试（retry 只对 failed/unknown 成员再次发起，键不变）；
# 3. 启停与能力探测：全局关闭或目标不在允许清单时不发任何远端请求；能力探测
#    返回 nil 或未宣称条件写（非 supported）时 fail-closed，同样不写。
module Sebas
  module Orchestration
    module Calendar
      # 投影目标三元组（§9.1：不按名称匹配）
      record ProjectionTarget,
        provider : String,
        account_id : String,
        collection_id : String do
        def key : String
          "#{provider}\u0000#{account_id}\u0000#{collection_id}"
        end
      end

      # 批次内单条写意图。
      # - create：payload 是规范化资源载荷，remote_ref 为空；
      # - update / delete：必须带 remote_ref 与（可选）etag 做条件写。
      record WriteMember,
        operation : String,
        subject_type : String,
        subject_id : String,
        payload : String,
        remote_ref : String? = nil,
        etag : String? = nil

      # 一次计划批次的写入请求（§9.2：同一 Commitment、同一决策时刻、同一目标）
      record WriteRequest,
        target : ProjectionTarget,
        source_type : String,
        source_id : String,
        decided_at : String,
        approved_by : String,
        members : Array(WriteMember)

      # 单条写的执行结果
      record WriteOutcome,
        result : String,
        remote_ref : String? = nil,
        remote_etag : String? = nil,
        # 稳定短码（#647）：conflicted/absent/http_<code> 等，落库后作为审计证据；
        # 成功结局为 nil。原先没有这个字段，failed 落库时 error_code 只能是空。
        error_code : String? = nil do
        def ok? : Bool
          result.in?("created", "updated", "adopted", "skipped", "deleted")
        end
      end

      # 单条撤销的传输层结果（§9.2 撤销侧；M7.1-WP2 #89）
      # - revoked：远端已删除（或等价地已经不存在）
      # - absent：远端本来就没有该对象，按已撤销记账并留证据
      # - conflicted：远端版本与落库版本不一致，拒绝覆盖
      record RevokeOutcome,
        result : String,
        remote_etag : String? = nil,
        error_code : String? = nil

      # 能力探测结果（§4 三值；写端口只认 supported）
      record CapabilityProbe,
        conditional_write_probe : String do
        def writable? : Bool
          conditional_write_probe == "supported"
        end
      end

      # 批次内单条写的持久化结果
      record MemberOutcome,
        member_id : String,
        member_index : Int32,
        idempotency_key : String,
        result : String,
        remote_ref : String? = nil,
        remote_etag : String? = nil,
        error_code : String? = nil do
        def ok? : Bool
          result.in?("created", "updated", "adopted", "skipped", "deleted")
        end
      end

      # 批次报告：committed / partial_failure / failed
      record BatchReport,
        batch_id : String,
        status : String,
        members : Array(MemberOutcome) do
        def committed? : Bool
          status == "committed"
        end

        def failures : Array(MemberOutcome)
          members.reject(&.ok?)
        end

        def succeeded : Array(MemberOutcome)
          members.select(&.ok?)
        end
      end

      # 投影侧错误：code 稳定短码，便于上层映射与测试断言
      class ProjectionError < ::Exception
        getter code : String

        def initialize(message : String, @code : String = "projection_error")
          super(message)
        end
      end

      # 写传输抽象：生产实现走 CalDAV/Google/Graph 写端点，
      # spec 注入假 provider 回放（与只读侧 HttpTransport 同样可注入）
      abstract class ProjectionTransport
        abstract def probe(target : ProjectionTarget) : CapabilityProbe?
        abstract def write(target : ProjectionTarget, member : WriteMember,
                           idempotency_key : String) : WriteOutcome

        # 撤销一个已确认写入的远端对象（§9.2 撤销侧；M7.1-WP2 #89）。
        # 撤销前做版本比对：etag 为落库时的远端版本，传输层自行决定是否冲突。
        abstract def revoke(target : ProjectionTarget, remote_ref : String,
                            etag : String?) : RevokeOutcome
      end

      # 批次身份与幂等键的派生（§9.2 / §9.3：只用不变量，不含时间/重试次数/进程标识）
      module ProjectionIdentity
        extend self

        def batch_id(request : WriteRequest) : String
          parts = [request.source_type, request.source_id, request.decided_at,
                   request.approved_by, request.target.key]
          request.members.each { |member| parts << member_digest(member) }
          ::Digest::SHA256.hexdigest(parts.join("\u0000"))[0, 40]
        end

        def member_digest(member : WriteMember) : String
          ::Digest::SHA256.hexdigest(
            [member.operation, member.subject_type, member.subject_id,
             member.payload, member.remote_ref.to_s].join("\u0000")
          )
        end

        def idempotency_key(batch_id : String, index : Int32, member : WriteMember) : String
          ::Digest::SHA256.hexdigest([batch_id, index.to_s, member_digest(member), "v1"].join("\u0000"))
        end

        def member_id(batch_id : String, index : Int32) : String
          "#{batch_id}:#{index}"
        end
      end

      # 受控投影执行器：把「批次意图」落库后逐条写远端，汇总批次状态。
      class ProjectionWriter
        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @transport : ProjectionTransport,
                       @enabled : Bool = false,
                       @allowed_targets : Array(ProjectionTarget)? = nil)
        end

        def enabled? : Bool
          @enabled
        end

        # 请求级写入：同一请求（同源、同目标、同成员载荷）重放返回首次结果。
        def write(request : WriteRequest) : BatchReport
          ensure_enabled!
          ensure_target_allowed!(request.target)
          ensure_members!(request)

          # 重放先于能力探测：幂等命中不需要、也不应该再触碰远端
          batch_id = ProjectionIdentity.batch_id(request)
          if existing = @store.projection_batch(batch_id)
            return report(batch_id, existing.status)
          end

          ensure_writable!(request.target)

          persist(batch_id, request)
          @store.set_projection_batch_status!(batch_id, "committing")
          @store.projection_members(batch_id).each { |member| attempt(batch_id, member) }
          finish(batch_id)
        end

        # 重试：只对 failed / unknown 成员再次发起，幂等键不变（§9.7）
        def retry(batch_id : String) : BatchReport
          batch = @store.projection_batch(batch_id)
          raise ProjectionError.new("批次 #{batch_id} 不存在", "unknown_batch") if batch.nil?
          ensure_enabled!
          ensure_target_allowed!(target_of(batch))
          ensure_writable!(target_of(batch))

          retryable = @store.projection_members(batch_id).select { |member| !outcome_ok?(member.result) }
          raise ProjectionError.new("批次 #{batch_id} 没有可重试成员", "nothing_to_retry") if retryable.empty?

          @store.set_projection_batch_status!(batch_id, "committing")
          retryable.each { |member| attempt(batch_id, member) }
          finish(batch_id)
        end

        private def persist(batch_id : String, request : WriteRequest) : Nil
          now = ::Time.utc.to_rfc3339(fraction_digits: 9)
          members = request.members.map_with_index do |member, index|
            ::Sebas::Platform::Store::ProjectionMemberRow.new(
              member_id: ProjectionIdentity.member_id(batch_id, index),
              batch_id: batch_id,
              member_index: index,
              operation: member.operation,
              subject_type: member.subject_type,
              subject_id: member.subject_id,
              idempotency_key: ProjectionIdentity.idempotency_key(batch_id, index, member),
              payload_digest: ProjectionIdentity.member_digest(member),
              payload: member.payload,
              remote_ref: member.remote_ref,
              remote_etag: member.etag,
              attempt: 0,
              result: "pending",
              error_code: nil,
              revoke_state: "not_applicable",
              created_at: now,
              updated_at: now
            )
          end
          batch = ::Sebas::Platform::Store::ProjectionBatchRow.new(
            batch_id: batch_id,
            provider: request.target.provider,
            account_id: request.target.account_id,
            collection_id: request.target.collection_id,
            source_type: request.source_type,
            source_id: request.source_id,
            decided_at: request.decided_at,
            approved_by: request.approved_by,
            status: "confirmed",
            created_at: now,
            updated_at: now
          )
          @store.insert_projection_batch(batch, members)
        end

        private def attempt(batch_id : String, member : ::Sebas::Platform::Store::ProjectionMemberRow) : Nil
          batch = @store.projection_batch(batch_id)
          return if batch.nil?
          target = target_of(batch)
          write_member = WriteMember.new(
            operation: member.operation,
            subject_type: member.subject_type,
            subject_id: member.subject_id,
            payload: member.payload,
            remote_ref: member.remote_ref,
            etag: member.remote_etag
          )
          begin
            outcome = @transport.write(target, write_member, member.idempotency_key)
            @store.update_projection_member_result!(
              member.member_id, outcome.result, outcome.remote_ref, outcome.remote_etag,
              outcome.error_code
            )
          rescue ex : ProjectionError
            @store.update_projection_member_result!(member.member_id, "failed", nil, nil, ex.code)
          rescue ::IO::TimeoutError
            # 超时属「结果不确定」：不重试、不声称成功，交重试入口显式决定（§9.7）
            @store.update_projection_member_result!(member.member_id, "unknown", nil, nil, "timeout")
          rescue error
            Log.warn { "projection transport error: #{error.class}" }
            @store.update_projection_member_result!(member.member_id, "unknown", nil, nil, "transport_error")
          end
        end

        private def finish(batch_id : String) : BatchReport
          members = @store.projection_members(batch_id)
          successes = members.count { |member| outcome_ok?(member.result) }
          failures = members.size - successes
          status = if failures.zero?
                     "committed"
                   elsif successes.zero?
                     "failed"
                   else
                     "partial_failure"
                   end
          @store.set_projection_batch_status!(batch_id, status)
          report(batch_id, status)
        end

        private def report(batch_id : String, status : String) : BatchReport
          members = @store.projection_members(batch_id).map do |member|
            MemberOutcome.new(
              member_id: member.member_id,
              member_index: member.member_index,
              idempotency_key: member.idempotency_key,
              result: member.result,
              remote_ref: member.remote_ref,
              remote_etag: member.remote_etag,
              error_code: member.error_code
            )
          end
          BatchReport.new(batch_id, status, members)
        end

        private def outcome_ok?(result : String) : Bool
          result.in?("created", "updated", "adopted", "skipped", "deleted")
        end

        private def target_of(batch : ::Sebas::Platform::Store::ProjectionBatchRow) : ProjectionTarget
          ProjectionTarget.new(batch.provider, batch.account_id, batch.collection_id)
        end

        private def ensure_enabled! : Nil
          return if @enabled
          raise ProjectionError.new("受控投影已停用，未发起任何写入", "projection_disabled")
        end

        private def ensure_target_allowed!(target : ProjectionTarget) : Nil
          allowed = @allowed_targets
          return if allowed.nil?
          return if allowed.any? { |candidate| candidate.key == target.key }
          raise ProjectionError.new(
            "目标 #{target.provider}/#{target.collection_id} 不在允许清单内", "target_not_allowed"
          )
        end

        private def ensure_writable!(target : ProjectionTarget) : Nil
          probe = @transport.probe(target)
          if probe.nil?
            raise ProjectionError.new(
              "目标 #{target.provider}/#{target.collection_id} 能力探测失败，拒绝写入", "capability_probe_failed"
            )
          end
          return if probe.writable?
          raise ProjectionError.new(
            "目标 #{target.provider}/#{target.collection_id} 未宣称条件写能力（#{probe.conditional_write_probe}），拒绝写入",
            "write_not_supported"
          )
        end

        private def ensure_members!(request : WriteRequest) : Nil
          raise ProjectionError.new("批次没有任何成员", "empty_batch") if request.members.empty?
          request.members.each do |member|
            unless member.operation.in?("create", "update", "delete")
              raise ProjectionError.new("未知写入操作 #{member.operation}", "invalid_operation")
            end
            if !member.operation.in?("update", "delete") || member.remote_ref
              next
            end
            raise ProjectionError.new("#{member.operation} 缺少 remote_ref", "missing_remote_ref")
          end
        end
      end
    end
  end
end
