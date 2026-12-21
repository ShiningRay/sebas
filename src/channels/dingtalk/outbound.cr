# 钉钉出站（M10.3-WP3 #889；dingtalk-channel-onboarding.md §7.1）。
#
# 两条路径：
#   会话内回复——sessionWebhook + token 头（POST webhook，文本/Markdown）；
#               webhook 由 DingtalkStore.incoming_webhook 取回（含过期检查）
#   主动发送——首版不可用（裁决 Q2：创建物未预置主动发送权限），显式报
#               "主动发送不可用"，不得报成功。
#
# 一致性闸（§7.1）：目标 peer 或 account 与来源不一致时不附加上下文，
# 不得发到别的会话。
#
# 出站内容只做文本与 Markdown（裁决 Q5=A）；AI Card 不做。
require "http/client"
require "json"

require "../../platform/store/dingtalk_store"
require "../base"
require "../common/token_provider"

module Sebas
  module Channels
    module Dingtalk
      Log = ::Sebas::Log.for("channels.dingtalk.outbound")

      class DingtalkOutbound
        @dt_store : ::Sebas::Platform::Store::DingtalkStore
        @vault : ::Sebas::Platform::Keys::EncryptedFileVault
        @account_id : String

        def initialize(@account_id : String,
                       @dt_store : ::Sebas::Platform::Store::DingtalkStore,
                       @vault : ::Sebas::Platform::Keys::EncryptedFileVault)
        end

        # 会话内回复（§7.1）：从加密 inbox 取回 sessionWebhook，POST 文本或
        # Markdown 回复。webhook 过期或已清理时显式报错，不报成功。
        def reply(event_id : String, content : String,
                  format : String = "text") : SendResult
          webhook = @dt_store.incoming_webhook(@account_id, event_id, @vault)
          if webhook.nil? || webhook.empty?
            return SendResult.error("dingtalk webhook 已过期或不存在（event #{event_id}），无法回复")
          end

          payload = format == "markdown" ? {"msgtype" => "markdown", "markdown" => {"title" => "Sebas", "text" => content}} : {"msgtype" => "text", "text" => {"content" => content}}
          resp = HTTP::Client.post(webhook,
            headers: HTTP::Headers{"Content-Type" => "application/json"},
            body: payload.to_json)
          unless resp.success?
            return SendResult.error("dingtalk webhook reply http #{resp.status_code}")
          end
          body = JSON.parse(resp.body)
          errcode = body["errcode"]?.try(&.as_i?) || 0
          if errcode.zero?
            SendResult.success
          else
            SendResult.error("dingtalk webhook reply errcode=#{errcode} msg=#{body["errmsg"]?}")
          end
        rescue ex
          SendResult.error("dingtalk webhook reply failed: #{ex.message}")
        end

        # 主动发送（§7.1 裁决 Q2）：首版创建物未预置主动发送权限，显式降级
        # 不报成功。WP6 真机走查确认权限后再接官方机器人发消息接口。
        def proactive_send(peer : String, content : String) : SendResult
          SendResult.error("dingtalk 主动发送不可用（创建物未预置主动发送权限，首版只支持会话内回复）")
        end
      end
    end
  end
end
