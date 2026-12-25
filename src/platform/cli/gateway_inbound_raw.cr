# Gateway admission 后的 inbound_raw 索引接线（M12.3-WP2 #1039，契约
# email-inbound-normalization.md §5.3）：独立文件守住 gateway_dispatch.cr 的
# 物理行/等效屏幕行 ≤400 体量纪律（#632）。
module Sebas
  module Platform
    module CLI
      module GatewayInboundRaw
        Log = Sebas::Log.for("gateway")

        # admission accepted（含前台路径）且原件文件存在时写 inbound_raw 行；
        # duplicate/rejected 不写；行写入失败只记 warn，不翻转 admission。
        private def index_inbound_raw(event : Bus::InboundMessage, session_key : String) : Nil
          return unless event.channel_type == "email"
          @store.record_inbound_raw(
            event.event_id, session_key, event.channel_type, event.account_id, event.peer
          )
        rescue ex : ::Exception
          Log.warn(exception: ex) { "inbound raw index failed (event=#{event.event_id})" }
        end
      end
    end
  end
end
