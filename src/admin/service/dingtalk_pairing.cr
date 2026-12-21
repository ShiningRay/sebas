# 钉钉 owner 配对协调器（M10.3-WP4 #890；dingtalk-channel-onboarding.md §7.3、§8、§10）。
#
# 职责：
# - 生成/重发一次性配对码：随机 8 位码表字符、只持久化加盐 SHA-256 与盐，
#   每账号同时仅一条 active（旧码重发即 superseded）；明文码只出现在本方法
#   回执（终端/管理面展示），不进日志、配置、inbox 或 Bus。
# - 入站闸（前置到 adapter 落 inbox 之前）：已配对账号走既有 Binding 路由，
#   仅放行路由命中的 peer（单聊 owner / 显式群聊绑定）；码形消息即使已消费也
#   在落库/Bus 前丢弃。未配对账号群聊永不配对；单聊在限时、限次、限速内核对
#   配对码，命中后先原子消费（active→used），再经 BindingsWriter#ensure_exact
#   写既有 bindings 并热更新，随后仍丢弃该码消息（不触发 Agent）。
# - 错码达上限（exhausted）或超时（expired）即失效；超限/过期后须管理面重发。
# - 配对只写单聊 exact-peer Binding，不改 elevated_allow_from / 工具权限。
require "json"
require "../../channels/dingtalk/dingtalk"
require "../../channels/dingtalk/pairing_code"
require "../../platform/config/schema"
require "../../platform/store/dingtalk_pairing_store"
require "../../routing/binding"
require "./result"

module Sebas
  module Admin
    module Service
      class DingtalkPairingService
        Log = ::Sebas::Log.for("dingtalk.pairing")

        DEFAULT_AGENT_ID   = "main"
        CODE_TTL_MS        = 10 * 60 * 1000
        MAX_WRONG_ATTEMPTS = 5
        RATE_WINDOW_MS     = 10 * 1000
        RATE_MAX_ATTEMPTS  = 3
        ACTIVE_STATUS      = "active"
        USED_STATUS        = "used"
        EXHAUSTED_STATUS   = "exhausted"
        EXPIRED_STATUS     = "expired"

        alias Inbound = ::Sebas::Channels::Dingtalk::NormalizedInbound
        alias BindProc = Proc(String, String, String, Result)

        @mutex = Mutex.new

        # bindings/accounts/agent ids 经 proc 读 CURRENT（热更新后始终为新快照）；
        # bind 回调由网关注入 BindingsWriter#ensure_exact（同一 #692 写路径 + 热更新）。
        def initialize(@store : ::Sebas::Platform::Store::DingtalkPairingStore,
                       @bindings : Proc(Array(::Sebas::Platform::Config::BindingConfig)),
                       @accounts : Proc(Array(::Sebas::Platform::Config::DingtalkAccount)),
                       @agent_ids : Proc(Array(String)),
                       @bind : BindProc,
                       @clock : Proc(::Time) = -> { ::Time.utc })
        end

        # 管理面命令 dingtalk.pairing.regenerate：返回一次性配对码（仅本次回执可见）。
        def regenerate(params : ::JSON::Any) : Result
          hash = params.as_h?
          return Result.invalid("params must be an object") unless hash
          account_id = string_field(hash, "account_id")
          return Result.invalid("account_id is required") if account_id.nil? || account_id.empty?
          agent_id = string_field(hash, "agent_id").presence || DEFAULT_AGENT_ID

          @mutex.synchronize do
            unless @accounts.call.any?(&.id.==(account_id))
              return Result.failure("dingtalk account not found: #{account_id}", 404)
            end
            unless @agent_ids.call.includes?(agent_id)
              return Result.invalid("agent not found: #{agent_id}")
            end
            if paired?(account_id)
              return Result.failure(
                "already_paired: dingtalk/#{account_id} 已有单聊访问绑定；如需更换 owner 请先 bindings.remove", 409)
            end

            now = @clock.call
            now_ms = now.to_unix_ms
            expires_at_ms = now_ms + CODE_TTL_MS
            code = ::Sebas::Channels::Dingtalk::PairingCode.generate
            salt = ::Sebas::Channels::Dingtalk::PairingCode.salt
            code_hash = ::Sebas::Channels::Dingtalk::PairingCode.hash(salt, code)
            @store.create_active(account_id, code_hash, salt, agent_id,
              MAX_WRONG_ATTEMPTS, expires_at_ms, now_ms)
            Log.info { "dingtalk pairing code regenerated (account=#{account_id} agent=#{agent_id})" }
            Result.ok({
              "channel"    => ::JSON::Any.new("dingtalk"),
              "account_id" => ::JSON::Any.new(account_id),
              "agent_id"   => ::JSON::Any.new(agent_id),
              "code"       => ::JSON::Any.new(::Sebas::Channels::Dingtalk::PairingCode.display(code)),
              "expires_at" => ::JSON::Any.new(::Time.unix((expires_at_ms // 1000).to_i64).to_rfc3339),
            } of String => ::JSON::Any)
          end
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : ::Exception
          Log.error { "dingtalk pairing regenerate failed: #{ex.class.name}" }
          Result.failure("internal: dingtalk pairing regenerate failed")
        end

        # 是否有单聊访问绑定（peer 省略/*/c2c:* 视为单聊 allowlist）。
        def paired?(account_id : String) : Bool
          @bindings.call.any? do |binding|
            next false unless binding.channel == "dingtalk" || binding.channel == "*"
            account = binding.account
            next false unless account.nil? || account == "*" || account == account_id
            peer = binding.peer
            peer.nil? || peer.empty? || peer == "*" || peer.starts_with?("c2c:")
          end
        end

        # adapter 入站闸：true = 走既有 inbox→Bus 路径；false = 在落库/Bus/Agent
        # 之前审计丢弃。replay=true 时不再尝试配对（只重放已放行且仍匹配路由的行）。
        def handle_inbound(account_id : String, inbound : Inbound, replay : Bool = false) : Bool
          @mutex.synchronize { handle_locked(account_id, inbound, replay) }
        rescue ex : ::Exception
          audit("internal_failure account=#{account_id} event=#{inbound.event_id} error=#{ex.class.name}")
          false
        end

        private def handle_locked(account_id : String, inbound : Inbound, replay : Bool) : Bool
          if paired?(account_id)
            normalized = ::Sebas::Channels::Dingtalk::PairingCode.normalize(inbound.content)
            if normalized && matches_any_record?(account_id, normalized)
              audit("code_replay_dropped account=#{account_id} event=#{inbound.event_id}")
              return false
            end
            allowed = route_allows?(account_id, inbound.peer)
            audit("paired_route_denied account=#{account_id} peer=#{inbound.peer} event=#{inbound.event_id}") unless allowed
            return allowed
          end

          unless inbound.chat_type == "p2p"
            audit("unpaired_non_c2c_dropped account=#{account_id} chat_type=#{inbound.chat_type} event=#{inbound.event_id}")
            return false
          end
          if replay
            audit("unpaired_replay_dropped account=#{account_id} event=#{inbound.event_id}")
            return false
          end

          attempt_pair(account_id, inbound)
          false
        end

        private def attempt_pair(account_id : String, inbound : Inbound) : Nil
          now_ms = @clock.call.to_unix_ms
          record = @store.active_for(account_id)
          unless record
            audit("no_active_code account=#{account_id} event=#{inbound.event_id}")
            return
          end
          if now_ms >= record.expires_at_ms
            @store.invalidate(record.id, EXPIRED_STATUS, now_ms)
            audit("expired account=#{account_id} event=#{inbound.event_id}")
            return
          end

          window_started = record.rate_window_started_ms
          window_count = record.rate_window_attempts
          if now_ms - window_started >= RATE_WINDOW_MS
            window_started = now_ms
            window_count = 0
          end
          if window_count >= RATE_MAX_ATTEMPTS
            audit("rate_limited account=#{account_id} event=#{inbound.event_id}")
            return
          end
          window_count += 1

          normalized = ::Sebas::Channels::Dingtalk::PairingCode.normalize(inbound.content)
          if normalized && matches_other_record?(account_id, record.id, normalized)
            @store.update_attempt(record.id, record.failed_attempts, window_started,
              window_count, ACTIVE_STATUS, nil, now_ms)
            audit("stale_code account=#{account_id} event=#{inbound.event_id}")
            return
          end

          if normalized && ::Sebas::Channels::Dingtalk::PairingCode.secure_compare(
               ::Sebas::Channels::Dingtalk::PairingCode.hash(record.salt, normalized), record.code_hash)
            unless @store.consume(record.id, now_ms)
              audit("consume_race account=#{account_id} event=#{inbound.event_id}")
              return
            end
            write_binding(account_id, inbound.sender_staff_id, record.agent_id)
            return
          end

          failed = record.failed_attempts + 1
          status = failed >= record.max_attempts ? EXHAUSTED_STATUS : ACTIVE_STATUS
          terminal = status == EXHAUSTED_STATUS ? now_ms : nil
          @store.update_attempt(record.id, failed, window_started, window_count,
            status, terminal, now_ms)
          audit("wrong_code account=#{account_id} attempts=#{failed}/#{record.max_attempts} status=#{status} event=#{inbound.event_id}")
        end

        private def write_binding(account_id : String, sender_staff_id : String, agent_id : String) : Nil
          peer = "c2c:#{sender_staff_id}"
          result = begin
            @bind.call(account_id, peer, agent_id)
          rescue ex : ::Exception
            Result.failure("bind failed: #{ex.class.name}", 500)
          end
          if result.ok?
            Log.info { "dingtalk owner paired (account=#{account_id} agent=#{agent_id} peer=#{peer})" }
          else
            audit("binding_failed account=#{account_id} status=#{result.status}")
          end
        end

        private def route_allows?(account_id : String, peer : String) : Bool
          rules = @bindings.call.map do |binding|
            ::Sebas::Routing::BindingRule.new(binding.channel, binding.account || "*",
              binding.peer || "*", binding.agent)
          end
          !::Sebas::Routing::Table.resolve(rules, "dingtalk", account_id, peer).nil?
        end

        private def matches_any_record?(account_id : String, normalized : String) : Bool
          @store.records_for(account_id).any? { |record| matches_record?(record, normalized) }
        end

        private def matches_other_record?(account_id : String, active_id : Int64, normalized : String) : Bool
          @store.records_for(account_id).any? do |record|
            record.id != active_id && matches_record?(record, normalized)
          end
        end

        private def matches_record?(record : ::Sebas::Platform::Store::DingtalkPairingRecord,
                                    normalized : String) : Bool
          candidate = ::Sebas::Channels::Dingtalk::PairingCode.hash(record.salt, normalized)
          ::Sebas::Channels::Dingtalk::PairingCode.secure_compare(candidate, record.code_hash)
        end

        private def string_field(hash : Hash(String, ::JSON::Any), key : String) : String?
          value = hash[key]?
          return unless value
          text = value.as_s?
          raise ArgumentError.new("#{key} must be a string") unless text
          text.strip
        end

        private def audit(message : String) : Nil
          Log.warn { "audit: dingtalk pairing #{message}" }
        end
      end
    end
  end
end
