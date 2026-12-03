# frozen_string_literal: true

# TUI 本地渠道适配层（M6.5-WP4 #267；提案 §2/§3.2）。
#
# TUI 的入站不来自网络套接字，而是管理面 IPC 的 `tui.input` 帧：校验与幂等
# 落库都在 gateway 侧完成，再由 bus 统一 admission。因此本适配器只有出站面——
# agent 的 `message.send` 走到这里就换成一条 `tui.output` 帧（经 EventTap 扇出
# 到订阅了 `events.subscribe` 且 caps 含 `tui.subscribe` 的连接）。
#
# `start` 是空操作：入站由 IPC server 的连接生命周期驱动，不占独立 fiber。
require "../base"

module Sebas
  module Channels
    module Tui
      # 出站回调：peer、正文、event_id → 发布端（gateway 注入 EventTap 发布闭包）。
      # event_id 取 `message.send` 的幂等键（同一条出站只发一次），前端据此去重。
      alias TuiOutputSink = Proc(String, String, String?, Nil)

      class TuiChannelAdapter < ChannelAdapter
        @sink : TuiOutputSink?

        def initialize(account_id : String = "local", @sink : TuiOutputSink? = nil)
          super("tui", account_id)
        end

        def sink=(sink : TuiOutputSink?) : Nil
          @sink = sink
        end

        # 本地渠道：无收信循环（入站经 IPC tui.input）
        def start : Nil
        end

        def stop : Nil
        end

        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          sink = @sink
          return SendResult.error("tui.output sink 未装配：gateway 未接 EventTap") unless sink
          sink.call(peer, content, idempotency_key)
          SendResult.success("tui-output:#{peer}:#{::Random::Secure.hex(6)}")
        rescue ex : ::Exception
          SendResult.error("tui.output publish failed: #{ex.message}")
        end

        # 本地渠道恒可用（无远端连接可失联）
        def health : String
          "local"
        end
      end
    end
  end
end
