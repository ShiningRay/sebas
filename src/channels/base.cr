# 渠道适配层（M0-WP4）：abstract ChannelAdapter——每账号一个 adapter fiber
# （design.md §4.1/§5.2；两形态归并：长连接型/回调型；M0 落 email，M1 落企微/飞书）
require "http"

require "./common/account_events"
require "./common/token_provider"

module Sebas
  module Channels
    Log = Sebas::Log.for("channels")

    # 回调入站结果（§5.2 回调面共享监听）
    record CallbackResult, status : Int32, body : String, content_type : String do
      def self.json(status : Int32, body : String) : CallbackResult
        new(status, body, "application/json")
      end

      def self.plain(status : Int32, body : String) : CallbackResult
        new(status, body, "text/plain")
      end
    end

    # 出站投递结果（typed rescue 转值）
    record SendResult, ok : Bool, message_id : String?, error : String? do
      def self.success(message_id : String? = nil) : SendResult
        new(true, message_id, nil)
      end

      def self.error(message : String) : SendResult
        new(false, nil, message)
      end

      def ok? : Bool
        ok
      end
    end

    abstract class ChannelAdapter
      getter account_id : String
      getter channel_type : String

      def initialize(@channel_type : String, @account_id : String)
      end

      # 凭据指纹（重复凭据检测 park 口径，§5.1/§10.1）：默认 account_id
      def credential_fingerprint : String
        account_id
      end

      # 启动收信循环（fiber-per-account；实现须幂等防御重复 start）
      abstract def start : Nil

      # 优雅停止：drain 在途消息后 close（§11.3 账号删除行）
      abstract def stop : Nil

      # 出站发送。idempotency_key 由调用方（工具执行器，M0-WP6）携带；
      # 渠道层不自行排重，幂等三件套的提交级在 intents、工具级在 registry。
      abstract def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult

      # 回复上下文出站（M10.2-WP4 #878，weixin 契约 §5.3）：按 event_id 从
      # 加密 inbox 取回 context_token/run_id，仅目标 peer、来源 peer 与
      # account 一致时附加；缺省不可用（context_missing）——实现了上下文
      # 回执的适配器覆写。
      def send_with_context(event_id : String, peer : String, account_id : String,
                            content : String, idempotency_key : String) : SendResult
        SendResult.error("context_missing: 该渠道不支持回复上下文出站")
      end

      # 回复上下文能力声明：声明出站必须携带入站 event_id 上下文
      # （weixin/dingtalk 覆写 true；缺省 false 保持既有 send 直发路径）。
      # 工具执行器据此改走 send_with_context；不改变 send_with_context
      # 缺省 context_missing 语义，避免影响其它渠道。
      def reply_context_required? : Bool
        false
      end

      # 健康状态（§5.1 监督体上报；M1-WP2 起 TUI 可查）
      def health : String
        "unknown"
      end

      # 只读内省（M8.8-WP2 #847，accounts.status）：token 快照缺省
      # not_applicable——无 token 刷新流的渠道（email 静态口令、Slack 直接持
      # token、无出站 token 的长连接）；有缓存 provider 的适配器覆盖。
      def token_snapshot : Common::TokenSnapshot
        Common::TokenSnapshot.new("not_applicable", nil)
      end

      # 限流器只读快照：无限流器的渠道返回 nil（status 输出 null，不造示意值）。
      def rate_limit_snapshot : Common::LimitSnapshot?
        nil
      end

      # 出站/连接等运行态事件喂环（连接与 token 刷新在监督体/Provider 内喂）。
      protected def record_event(operation : String, ok : Bool, message : String? = nil) : Nil
        Common::ACCOUNT_EVENTS.record(@channel_type, @account_id, operation, ok, message)
      end

      def handle_callback(request : HTTP::Request) : CallbackResult
        CallbackResult.plain(404, "callback not supported by this adapter")
      end
    end
  end
end
