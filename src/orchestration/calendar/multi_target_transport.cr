require "./projection"

module Sebas
  module Orchestration
    module Calendar
      # 多目标写传输（M7 #645）。
      #
      # `ProjectionWriter` / `ProjectionRevoker` 持有的是**单个** transport，而一个
      # gateway 可能配置多个日历账户与集合。这里按 `ProjectionTarget#key` 分派，
      # 把「多目标」收在一个传输实现里，写端口的幂等键与批次语义不受影响。
      #
      # 未登记的目标一律 fail-closed：不猜目标、不回落到第一个传输。
      class MultiTargetTransport < ProjectionTransport
        def initialize(@transports : Hash(String, ProjectionTransport))
        end

        def size : Int32
          @transports.size
        end

        def probe(target : ProjectionTarget) : CapabilityProbe?
          transport_for(target).probe(target)
        end

        def write(target : ProjectionTarget, member : WriteMember,
                  idempotency_key : String) : WriteOutcome
          transport_for(target).write(target, member, idempotency_key)
        end

        def revoke(target : ProjectionTarget, remote_ref : String,
                   etag : String?) : RevokeOutcome
          transport_for(target).revoke(target, remote_ref, etag)
        end

        private def transport_for(target : ProjectionTarget) : ProjectionTransport
          @transports[target.key]? ||
            raise ProjectionError.new(
              "未配置的投影目标：#{target.account_id}/#{target.collection_id}", "unknown_target")
        end
      end
    end
  end
end
