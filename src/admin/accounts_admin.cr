require "json"
require "../platform/config/schema"
require "../channels/registry"
require "../platform/supervisor/supervisor"
require "../platform/keys/vault"

# 渠道账号管理面（M8.2-WP1 #143）：accounts.list / disable / enable /
# rotate-credential / channels.probe 的语义实现，IPC 与 HTTP 共用同一份。
#
# 口径：
# - 枚举以**配置**为准（email/wecom/lark/slack 四渠道），adapter 注册表只补
#   bound/health——未绑定账号也要能列出（否则「配置了但没起来」正是最该看见的状态）；
# - disable = 摘除注册表 + 监督体停 fiber（停是协作式，适配器自带 drain 语义）；
#   enable 重新按配置装配（凭据仍来自 config/vault，不在管理面写配置）；
# - rotate-credential 写 vault 命名空间并重建该账号适配器，明文只在内存里过一手，
#   不回显、不进日志；
# - probe 返回每账号的可达性判定；失败给 typed error 字符串而不是抛异常。
module Sebas
  module Admin
    class AccountsAdmin
      Log = Sebas::Log.for("admin.accounts")

      CHANNELS = %w[email wecom lark slack]

      record Entry,
        channel : String, account_id : String, bound : Bool, health : String,
        last_event_at : String?, error : String?

      # rebuild(channel, account_id)：按当前配置重建适配器（Gateway 注入）。
      def initialize(@config : ::Sebas::Platform::Config::Config,
                     @registry : ::Sebas::Channels::Registry,
                     @supervisor : ::Sebas::Platform::Supervisor::Supervisor,
                     @vault : ::Sebas::Platform::Keys::EncryptedFileVault?,
                     @last_event_at : Proc(String, String, String?),
                     @rebuild : Proc(String, String, Nil))
        @disabled = Set(String).new
      end

      def entries : Array(Entry)
        CHANNELS.flat_map { |channel| channel_entries(channel) }
      end

      def probe : Array(Entry)
        entries.map do |entry|
          error = if entry.error
                    entry.error
                  elsif !entry.bound
                    "not bound"
                  elsif entry.health == "offline" || entry.health == "degraded"
                    "unhealthy: #{entry.health}"
                  end
          Entry.new(entry.channel, entry.account_id, entry.bound, entry.health, entry.last_event_at, error)
        end
      end

      # 优雅停止账号：先摘注册表（出站不再命中），再交监督体 stop。
      # 返回 nil=成功，否则 typed error 字符串。
      def disable(channel : String, account_id : String) : String?
        return "unknown channel: #{channel}" unless CHANNELS.includes?(channel)
        return "account not found: #{channel}/#{account_id}" if account_config(channel, account_id).nil?
        return "already disabled: #{channel}/#{account_id}" if @disabled.includes?(key(channel, account_id))
        @registry.remove(channel, account_id)
        @supervisor.remove_account(channel, account_id)
        @disabled << key(channel, account_id)
        Log.info { "channel account disabled (channel=#{channel}, account=#{account_id})" }
        nil
      end

      def enable(channel : String, account_id : String) : String?
        return "unknown channel: #{channel}" unless CHANNELS.includes?(channel)
        return "account not found: #{channel}/#{account_id}" if account_config(channel, account_id).nil?
        unless @disabled.delete(key(channel, account_id))
          return "not disabled: #{channel}/#{account_id}"
        end
        @rebuild.call(channel, account_id)
        Log.info { "channel account enabled (channel=#{channel}, account=#{account_id})" }
        nil
      rescue ex : ::Exception
        @disabled << key(channel, account_id)
        "rebuild failed: #{ex.message}"
      end

      # 凭据轮换：vault 写入命名空间条目，再重建适配器让新值生效。
      def rotate(channel : String, account_id : String, name : String, secret : String) : String?
        return "unknown channel: #{channel}" unless CHANNELS.includes?(channel)
        return "account not found: #{channel}/#{account_id}" if account_config(channel, account_id).nil?
        return "blank secret" if secret.strip.empty?
        vault = @vault
        return "vault unavailable" if vault.nil?
        vault.set(channel, account_id, name, secret)
        apply_rotated_credential(channel, account_id, name, secret)
        @rebuild.call(channel, account_id) unless @disabled.includes?(key(channel, account_id))
        nil
      rescue ex : ::Exception
        "rotate failed: #{ex.message}"
      end

      # 凭据类型在子类上（Email/WeCom/Lark/SlackAccount#credentials 各是一份
      # Hash），基类没有 credentials 字段——按渠道分派到具体子类再改。
      private def apply_rotated_credential(channel : String, account_id : String,
                                           name : String, secret : String) : Nil
        case channel
        when "email"
          @config.channels.email.try(&.accounts.find(&.id.==(account_id))).try { |account| account.credentials[name] = secret }
        when "wecom"
          @config.channels.wecom.try(&.accounts.find(&.id.==(account_id))).try { |account| account.credentials[name] = secret }
        when "lark"
          @config.channels.lark.try(&.accounts.find(&.id.==(account_id))).try { |account| account.credentials[name] = secret }
        when "slack"
          @config.channels.slack.try(&.accounts.find(&.id.==(account_id))).try { |account| account.credentials[name] = secret }
        end
      end

      private def channel_entries(channel : String) : Array(Entry)
        channel_accounts(channel).map do |account|
          bound_adapter = @registry.find(channel, account.id)
          disabled = @disabled.includes?(key(channel, account.id))
          health = if disabled
                     "disabled"
                   elsif bound_adapter
                     bound_adapter.health
                   else
                     "unbound"
                   end
          error = disabled ? "disabled" : nil
          Entry.new(channel, account.id, !bound_adapter.nil?, health,
            @last_event_at.call(channel, account.id), error)
        end
      end

      private def account_config(channel : String, account_id : String) : ::Sebas::Platform::Config::AccountBase?
        channel_accounts(channel).find(&.id.==(account_id))
      end

      private def channel_accounts(channel : String) : Array(::Sebas::Platform::Config::AccountBase)
        case channel
        when "email" then @config.channels.email.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
        when "wecom" then @config.channels.wecom.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
        when "lark"  then @config.channels.lark.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
        when "slack" then @config.channels.slack.try(&.accounts.map(&.as(::Sebas::Platform::Config::AccountBase))) || [] of ::Sebas::Platform::Config::AccountBase
        else              [] of ::Sebas::Platform::Config::AccountBase
        end
      end

      private def key(channel : String, account_id : String) : String
        "#{channel}/#{account_id}"
      end
    end
  end
end
