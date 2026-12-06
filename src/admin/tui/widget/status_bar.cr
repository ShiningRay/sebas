require "./text"
require "../console_state"

# 状态行 widget（M7.8-WP2 #581）：整帧最后一行。
module Sebas
  module Admin
    module TUI
      module Widget
        module StatusBar
          extend self

          def render(state : ConsoleState, width : Int32) : Backdrop::Line
            message = state.status_message
            message = "就绪" if message.empty?
            tone = error?(message) ? Backdrop::Tone::Error : Backdrop::Tone::Muted
            Backdrop::Line.tone(Text.fit(" #{message}", width).text, tone)
          end

          # 失败类状态用错误色（服务端拒绝、连接断开、审批超时等）
          def error?(message : String) : Bool
            message.includes?("失败") || message.includes?("错误") ||
              message.includes?("断开") || message.includes?("超时") ||
              message.includes?("拒绝")
          end
        end
      end
    end
  end
end
