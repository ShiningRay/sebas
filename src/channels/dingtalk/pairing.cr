# 钉钉 Owner 配对分支（M10.3-WP4 #890；dingtalk-channel-onboarding.md §7.3）。
#
# 单聊消息经配对分支：
#   - 未配对（无 bound）：检查文本是否为正确配对码——正确绑定 senderStaffId；
#     错误计数限次；超限/超时失效需重新生成。
#   - 已配对：bound_sender 为单聊 allowlist 本人。
#   - 群聊不参与配对且保持默认关闭。
#
# 绑定写入经 bind_callback 注入（由 gateway 装配层绑定 BindingsWriter），
# pairing.cr 不直接依赖 admin service（避免循环 require）。
# 配对码本身与哈希均不进日志/回执/Bus。
require "crypto/bcrypt/password"
require "json"

require "../../platform/store/dingtalk_pairing_store"

module Sebas
  module Channels
    module Dingtalk
      class PairingManager
        MAX_FAILURES = 3

        @pairing_store : ::Sebas::Platform::Store::DingtalkPairingStore
        @account_id : String
        @bind_callback : Proc(String, Nil)?

        def initialize(@pairing_store : ::Sebas::Platform::Store::DingtalkPairingStore,
                       @account_id : String,
                       @bind_callback : Proc(String, Nil)? = nil)
        end

        # 生成一次性配对码：随机、限时、单活跃。返回明文码（终端显示）。
        def generate_code : String
          code = Random::Secure.hex(4)
          code_hash = Crypto::Bcrypt::Password.create(code, cost: 10).to_s
          expires = ::Time.utc + 30.minutes
          @pairing_store.pairing_create(@account_id, code_hash, expires)
          code
        end

        # 已配对的 senderStaffId；未配对返回 nil。
        def bound_sender : String?
          @pairing_store.pairing_bound_sender(@account_id)
        end

        # 处理单聊消息。返回 :bound / :already_bound / :failed / :max_failures。
        def handle_pairing_message(sender_staff_id : String, text : String) : Symbol
          pairing = @pairing_store.pairing_active(@account_id)
          return :already_bound unless pairing

          bcrypt = Crypto::Bcrypt::Password.new(pairing.code_hash)
          if bcrypt.verify(text.strip)
            @pairing_store.pairing_set_bound(pairing.id, sender_staff_id)
            @bind_callback.try(&.call(sender_staff_id))
            Log.info { "dingtalk owner pair ok (sender=#{sender_staff_id})" }
            return :bound
          end

          failures = @pairing_store.pairing_increment_failures(pairing.id)
          if failures >= MAX_FAILURES
            @pairing_store.pairing_set_expired(pairing.id)
            Log.warn { "dingtalk pair max failures, regenerate required" }
            return :max_failures
          end
          :failed
        end
      end
    end
  end
end
