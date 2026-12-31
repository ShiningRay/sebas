require "../../admin/service/messages"

# messages.send 管理面装配（M12.5-WP4 #1058）：把 MessagesService 注入共享
# Commands（IPC 与 HTTP 同一实例）；admission 回调复用 GatewayCliMessages#
# admit_cli_message（统一 Registry#inject_cli 入口，WP0 #1054 裁决 A）。
module Sebas
  module Platform
    module CLI
      module GatewayMessagesAdmin
        private def wire_messages_admin : Nil
          @ipc.commands.messages_service = ::Sebas::Admin::Service::MessagesService.new(
            @store,
            ->(session_key : String, agent_id : String, event_id : String, payload_json : String, default_key : Bool) { admit_cli_message(session_key, agent_id, event_id, payload_json, default_key) }
          )
        end
      end
    end
  end
end
