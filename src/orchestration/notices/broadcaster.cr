require "json"
require "../../platform/store/store"
require "./types"

# 广播编排核心（M12.6-WP1 #1065；契约 agent-broadcast-notices.md §5.1/§5.2）。
#
# `emit` 是唯一发射入口：
#   校验请求/上限 → 首次原子写 broadcast + 每目标 delivery → 逐目标调用注入
#   的 admission 回调并更新行状态 → 聚合回执（按 agent 排序）。
# 同 broadcast_id 同指纹重发不新建广播、不改 targets 快照：已 accepted 的目标
# 计入 duplicate 且不再入队，上次 rejected / skipped 的目标重试；不同指纹抛
# `BroadcastConflictError`（code=`broadcast_id_conflict`）。部分失败不回滚，
# 无自动重试；本核心不依赖 Gateway/调度器/渠道适配器。
module Sebas
  module Orchestration
    module Notices
      class Broadcaster
        getter store : ::Sebas::Platform::Store::Store
        getter limits : Limits

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @limits : Limits = Limits.default)
          @limits.validate!
        end

        # 便捷发射：broadcast_id 缺省生成；targets 必须显式传入（生产取
        # Config.agents.keys），created_at 缺省 now；admit 为逐目标 admission。
        def emit(*, body : String, targets : Array(String),
                 broadcast_id : String? = nil,
                 kind : String = "operator",
                 severity : String = "info",
                 title : String? = nil,
                 source : String = "operator",
                 created_at : String? = nil,
                 now : Time = Time.utc,
                 limits : Limits? = nil,
                 admit : Proc(BroadcastDelivery, AdmissionOutcome)? = nil) : BroadcastReceipt
          request = build_request(body, targets, broadcast_id, kind, severity, title, source,
            created_at, now)
          if callback = admit
            run(request, limits || @limits, now, wrap_admit(callback))
          else
            run(request, limits || @limits, now, nil)
          end
        end

        def emit(*, body : String, targets : Array(String),
                 broadcast_id : String? = nil,
                 kind : String = "operator",
                 severity : String = "info",
                 title : String? = nil,
                 source : String = "operator",
                 created_at : String? = nil,
                 now : Time = Time.utc,
                 limits : Limits? = nil,
                 admit : Proc(BroadcastDelivery, T)) : BroadcastReceipt forall T
          request = build_request(body, targets, broadcast_id, kind, severity, title, source,
            created_at, now)
          run(request, limits || @limits, now, wrap_admit(admit))
        end

        def emit(*, body : String, targets : Array(String),
                 broadcast_id : String? = nil,
                 kind : String = "operator",
                 severity : String = "info",
                 title : String? = nil,
                 source : String = "operator",
                 created_at : String? = nil,
                 now : Time = Time.utc,
                 limits : Limits? = nil,
                 &admit : BroadcastDelivery -> T) : BroadcastReceipt forall T
          request = build_request(body, targets, broadcast_id, kind, severity, title, source,
            created_at, now)
          emit(request, limits, now, &admit)
        end

        # 以广播值对象发射（字段均已给出；targets 会规范化排序去重）。
        def emit(request : Broadcast, limits : Limits? = nil, now : Time = Time.utc) : BroadcastReceipt
          run(request, limits || @limits, now, nil)
        end

        def emit(request : Broadcast, admit : Proc(BroadcastDelivery, T),
                 limits : Limits? = nil, now : Time = Time.utc) : BroadcastReceipt forall T
          run(request, limits || @limits, now, wrap_admit(admit))
        end

        def emit(request : Broadcast, limits : Limits? = nil, now : Time = Time.utc,
                 &admit : BroadcastDelivery -> T) : BroadcastReceipt forall T
          run(request, limits || @limits, now, wrap_admit(admit))
        end

        # 类入口（`Notices::Broadcaster.emit(store, broadcast, ...)`）。
        def self.emit(store : ::Sebas::Platform::Store::Store, request : Broadcast,
                      limits : Limits? = nil, now : Time = Time.utc,
                      admit : Proc(BroadcastDelivery, AdmissionOutcome)? = nil) : BroadcastReceipt
          broadcaster = new(store, limits || Limits.default)
          if callback = admit
            broadcaster.emit(request, callback, limits, now)
          else
            broadcaster.emit(request, limits, now)
          end
        end

        def self.emit(store : ::Sebas::Platform::Store::Store, request : Broadcast,
                      limits : Limits? = nil, now : Time = Time.utc,
                      &admit : BroadcastDelivery -> T) : BroadcastReceipt forall T
          new(store, limits || Limits.default).emit(request, limits, now, &admit)
        end

        private def build_request(body : String, targets : Array(String),
                                  broadcast_id : String?, kind : String, severity : String,
                                  title : String?, source : String, created_at : String?,
                                  now : Time) : Broadcast
          id = broadcast_id || Notices.generate_broadcast_id
          stamp = created_at || now.to_rfc3339
          Broadcast.new(id, kind, severity, title, body, source, stamp, targets)
        end

        private def run(request : Broadcast, limits : Limits, now : Time,
                        admit : Proc(BroadcastDelivery, AdmissionOutcome)?) : BroadcastReceipt
          limits.validate!
          broadcast = Validation.normalize_broadcast!(request, limits)
          fingerprint = broadcast.fingerprint

          if existing = @store.broadcast?(broadcast.broadcast_id)
            ensure_same_fingerprint!(existing.broadcast_id, fingerprint)
            return retry_existing(existing, now, admit)
          end

          if @store.create_broadcast_with_deliveries(broadcast, fingerprint)
            return dispatch_new(broadcast, now, admit)
          end

          # 并发首建：另一 fiber 已写入；按幂等/冲突规则处理已存在广播。
          existing = @store.broadcast?(broadcast.broadcast_id)
          if existing.nil?
            raise Error.new("broadcast #{broadcast.broadcast_id} 写入冲突后不可读",
              "broadcast_store_error", broadcast.broadcast_id)
          end
          ensure_same_fingerprint!(existing.broadcast_id, fingerprint)
          retry_existing(existing, now, admit)
        end

        private def wrap_admit(admit : Proc(BroadcastDelivery, T)) : Proc(BroadcastDelivery, AdmissionOutcome) forall T
          ->(delivery : BroadcastDelivery) do
            raw = admit.call(delivery)
            normalize_raw(raw)
          end
        end

        private def ensure_same_fingerprint!(broadcast_id : String, fingerprint : String) : Nil
          stored = @store.broadcast_fingerprint(broadcast_id)
          return if stored == fingerprint
          raise BroadcastConflictError.new(broadcast_id)
        end

        # 首次发射：所有占位行已写入；逐目标 admission 后按目标更新。
        private def dispatch_new(broadcast : Broadcast, now : Time,
                                 admit : Proc(BroadcastDelivery, AdmissionOutcome)?) : BroadcastReceipt
          accepted = 0
          rejected = [] of AgentReason
          skipped = [] of AgentReason
          broadcast.targets_snapshot.each do |agent_id|
            delivery = @store.delivery(broadcast.broadcast_id, agent_id)
            outcome = admit_one(admit, delivery)
            status, reason, batch_id = normalize_outcome(outcome)
            stamp = now.to_rfc3339
            updated = @store.update_broadcast_delivery(
              broadcast.broadcast_id, agent_id, status, reason, batch_id, stamp
            )
            unless updated
              raise Error.new("broadcast delivery update failed #{broadcast.broadcast_id}/#{agent_id}",
                "broadcast_store_error", broadcast.broadcast_id)
            end
            case status
            when "accepted"
              accepted += 1
            when "rejected"
              rejected << AgentReason.new(agent_id, reason || ADMISSION_REJECTED_REASON)
            when "skipped"
              skipped << AgentReason.new(agent_id, reason || "unknown_agent")
            end
          end
          receipt(broadcast.broadcast_id, broadcast.targets_snapshot.size, accepted, 0,
            rejected, skipped)
        end

        # 同指纹重发：已 accepted 目标计 duplicate 不入队；rejected/skipped 重试。
        private def retry_existing(broadcast : Broadcast, now : Time,
                                   admit : Proc(BroadcastDelivery, AdmissionOutcome)?) : BroadcastReceipt
          existing = {} of String => BroadcastDelivery
          @store.deliveries(broadcast.broadcast_id).each { |row| existing[row.agent_id] = row }
          accepted = 0
          duplicate = 0
          rejected = [] of AgentReason
          skipped = [] of AgentReason
          broadcast.targets_snapshot.each do |agent_id|
            delivery = existing[agent_id]?
            if delivery.nil?
              # 仅在库被外部部分写入时兜底；正常首建已写齐每目标一行。
              delivery = placeholder_delivery(broadcast, agent_id)
              @store.insert_delivery(delivery)
            end
            if delivery.status == "accepted"
              duplicate += 1
              next
            end
            outcome = admit_one(admit, delivery)
            status, reason, batch_id = normalize_outcome(outcome)
            stamp = now.to_rfc3339
            updated = @store.update_broadcast_delivery(
              broadcast.broadcast_id, agent_id, status, reason, batch_id, stamp
            )
            unless updated
              raise Error.new("broadcast delivery update failed #{broadcast.broadcast_id}/#{agent_id}",
                "broadcast_store_error", broadcast.broadcast_id)
            end
            case status
            when "accepted"
              accepted += 1
            when "rejected"
              rejected << AgentReason.new(agent_id, reason || ADMISSION_REJECTED_REASON)
            when "skipped"
              skipped << AgentReason.new(agent_id, reason || "unknown_agent")
            end
          end
          receipt(broadcast.broadcast_id, broadcast.targets_snapshot.size, accepted, duplicate,
            rejected, skipped)
        end

        private def placeholder_delivery(broadcast : Broadcast, agent_id : String) : BroadcastDelivery
          BroadcastDelivery.new(
            broadcast_id: broadcast.broadcast_id,
            agent_id: agent_id,
            delivery_id: broadcast.delivery_id_for(agent_id),
            session_key: broadcast.session_key_for(agent_id),
            status: "rejected",
            reason: ADMISSION_REJECTED_REASON,
            batch_id: nil,
            updated_at: broadcast.created_at
          )
        end

        private def admit_one(admit : Proc(BroadcastDelivery, AdmissionOutcome)?,
                              delivery : BroadcastDelivery) : AdmissionOutcome
          return AdmissionOutcome.rejected if admit.nil?
          begin
            admit.call(delivery)
          rescue
            # admission 异常按该目标拒收处理；不回滚其他目标，不把异常语义
            # 扩张成整批失败（原因闭集只保留 admission_rejected）。
            AdmissionOutcome.rejected
          end
        end

        # 回调返回值适配：主口径为 AdmissionOutcome；也接受 Bool/Symbol/String/
        # nil 的常见简写（true=accepted，false/nil=rejected；skipped 原因只接受
        # unknown_agent / session_archived；其它一律 fail-closed 记 rejected）。
        private def normalize_raw(value : T) : AdmissionOutcome forall T
          case value
          when AdmissionOutcome
            value
          when Bool
            value ? AdmissionOutcome.accepted : AdmissionOutcome.rejected
          when Symbol
            case value
            when :accepted
              AdmissionOutcome.accepted
            when :unknown_agent, :session_archived
              AdmissionOutcome.skipped(value.to_s)
            else
              AdmissionOutcome.rejected
            end
          when String
            case value
            when "accepted"
              AdmissionOutcome.accepted
            when "unknown_agent", "session_archived"
              AdmissionOutcome.skipped(value)
            else
              AdmissionOutcome.rejected
            end
          when Nil
            AdmissionOutcome.rejected
          else
            AdmissionOutcome.rejected
          end
        end

        private def normalize_outcome(outcome : AdmissionOutcome) : Tuple(String, String?, String?)
          case outcome.status
          when "accepted"
            {"accepted", nil, outcome.batch_id}
          when "rejected"
            {"rejected", ADMISSION_REJECTED_REASON, nil}
          when "skipped"
            reason = outcome.reason
            unless reason && SKIPPED_REASONS.includes?(reason)
              return {"rejected", ADMISSION_REJECTED_REASON, nil}
            end
            {"skipped", reason, nil}
          else
            {"rejected", ADMISSION_REJECTED_REASON, nil}
          end
        end

        private def receipt(broadcast_id : String, total : Int32, accepted : Int32,
                            duplicate : Int32, rejected : Array(AgentReason),
                            skipped : Array(AgentReason)) : BroadcastReceipt
          rejected.sort_by!(&.agent)
          skipped.sort_by!(&.agent)
          result = BroadcastReceipt.new(broadcast_id, total, accepted, duplicate, rejected, skipped)
          unless result.consistent?
            raise Error.new(
              "broadcast receipt 不一致: total=#{total} accepted=#{accepted} duplicate=#{duplicate} " \
              "rejected=#{rejected.size} skipped=#{skipped.size}",
              "broadcast_receipt_inconsistent", broadcast_id
            )
          end
          result
        end
      end
    end
  end
end
