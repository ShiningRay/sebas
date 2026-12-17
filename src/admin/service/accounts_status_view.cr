require "json"
require "./result"
require "../../channels/common/account_events"

# accounts.status 运行期内省（M8.8-WP2 #847，契约 accounts-admin-write.md §4.1）。
#
# 拆自 AccountsService（单文件体量口径）：status 与其载荷渲染是自成一体的
# 只读视图。只读匿名：健康/绑定来自监督体双键快照 + 适配器；disabled/parked
# 是独立状态不伪装为 offline；token/限流为渠道只读 API（快照不触发刷新、
# 不消耗令牌）；last_error/last_success_at 来自进程内事件环，last_event_at
# 沿用入站事件记录。无绑定运行态时 token/rate_limit 为 null——不伪造空对象；
# 查询不写 SQLite、不触发发送与重建。
module Sebas
  module Admin
    module Service
      module AccountsStatusView
        def status(params : JSON::Any) : Result
          channel, account_id = target(params)
          return unknown_channel(channel) unless channel && ConfigWritePipeline::CHANNELS.includes?(channel)
          account = find_account(channel, account_id)
          return not_found_account(channel, account_id) unless account

          bound_adapter = @registry.find(channel, account.id)
          health = if !account.enabled?
                     "disabled"
                   elsif @supervisor.parked?(channel, account.id)
                     "parked"
                   elsif bound_adapter
                     # 适配器 health 是活值（监督体 2s 轮询才有快照），活值优先、
                     # 双键快照兜底；与 list/get 的投影口径一致。
                     bound_adapter.health != "unknown" ? bound_adapter.health : (@supervisor.health_status(channel, account.id) || "unknown")
                   elsif !account.credentials_complete?
                     "missing"
                   else
                     "unbound"
                   end

          last_error = ::Sebas::Channels::Common::ACCOUNT_EVENTS.last_error(channel, account.id)
          payload = {
            "channel"         => JSON::Any.new(channel),
            "account_id"      => JSON::Any.new(account.id),
            "health"          => JSON::Any.new(health),
            "bound"           => JSON::Any.new(!bound_adapter.nil?),
            "token"           => token_payload(bound_adapter),
            "rate_limit"      => rate_limit_payload(bound_adapter),
            "last_error"      => last_error_payload(last_error),
            "last_success_at" => JSON::Any.new(::Sebas::Channels::Common::ACCOUNT_EVENTS.last_success_at(channel, account.id).try(&.to_rfc3339)),
            "last_event_at"   => JSON::Any.new(@last_event_at.call(channel, account.id)),
          } of String => JSON::Any
          Result.ok(payload)
        end

        # token 段：仅绑定运行态可内省（快照来自适配器 provider 缓存读）。
        private def token_payload(adapter : ::Sebas::Channels::ChannelAdapter?) : JSON::Any
          return JSON::Any.new(nil) unless adapter
          snapshot = adapter.token_snapshot
          JSON::Any.new({
            "state"      => JSON::Any.new(snapshot.state),
            "expires_at" => JSON::Any.new(snapshot.expires_at.try(&.to_rfc3339)),
          } of String => JSON::Any)
        end

        private def rate_limit_payload(adapter : ::Sebas::Channels::ChannelAdapter?) : JSON::Any
          return JSON::Any.new(nil) unless adapter
          snapshot = adapter.rate_limit_snapshot
          return JSON::Any.new(nil) unless snapshot
          JSON::Any.new(snapshot.to_payload)
        end

        private def last_error_payload(error : ::Sebas::Channels::Common::AccountEventRing::Event?) : JSON::Any
          return JSON::Any.new(nil) unless error
          JSON::Any.new({
            "at"        => JSON::Any.new(error.at.to_rfc3339),
            "operation" => JSON::Any.new(error.operation),
            "message"   => JSON::Any.new(error.message),
          } of String => JSON::Any)
        end
      end
    end
  end
end
