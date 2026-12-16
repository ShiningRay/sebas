require "../../admin/accounts_admin"
require "../../channels/email/adapter"

# 账号管理面装配（M8.2-WP1 #143）：把 AccountsAdmin 的语义接到 IPC/HTTP。
#
# 读写分流在 IPC server 侧：accounts.list / channels.probe 为读命令（不含秘密），
# disable / enable / rotate-credential 为写命令（token 认证）。
module Sebas
  module Platform
    module CLI
      module GatewayAccountsAdmin
        def wire_accounts_admin : Nil
          @accounts_admin = ::Sebas::Admin::AccountsAdmin.new(
            @config, @channels, @supervisor, @vault,
            ->(channel : String, account_id : String) { channel_last_event[{channel, account_id}]? },
            ->(channel : String, account_id : String) { rebuild_channel_account(channel, account_id); nil })
          handler = ->(command : String, params : ::JSON::Any) { handle_accounts_admin(command, params) }
          @ipc.accounts_admin_handler = handler
          @http.accounts_admin_handler = handler
        end

        # 总线事件到达即记录（健康上报「最近 event 时刻」的唯一事实源）。
        def record_channel_event(channel : String, account_id : String) : Nil
          channel_last_event[{channel, account_id}] = Time.utc.to_rfc3339
        end

        private def channel_last_event : Hash(Tuple(String, String), String)
          @channel_last_event ||= {} of Tuple(String, String) => String
        end

        def handle_accounts_admin(command : String, params : ::JSON::Any) : Tuple(Int32, String)
          admin = @accounts_admin
          return {503, %({"error":"accounts admin not wired"})} unless admin
          case command
          when "accounts.list"              then accounts_ok(admin.entries)
          when "channels.probe"             then accounts_ok(admin.probe)
          when "accounts.get"               then account_detail(admin, params)
          when "accounts.disable"           then toggle_accounts(admin, params, enable: false)
          when "accounts.enable"            then toggle_accounts(admin, params, enable: true)
          when "accounts.rotate-credential" then rotate_account(admin, params)
          else
            {404, %({"error":"unknown accounts command: #{command}"})}
          end
        end

        private def accounts_ok(entries : Array(::Sebas::Admin::AccountsAdmin::Entry)) : Tuple(Int32, String)
          {200, %({"accounts":#{entries_json(entries)}})}
        end

        # accounts.get：单账号事实（只读，凭据只给引用名不回显值）；账号不存在 404。
        private def account_detail(admin : ::Sebas::Admin::AccountsAdmin, params : ::JSON::Any) : Tuple(Int32, String)
          channel, account_id = split_account(params)
          return {400, %({"error":"expected params.channel and params.account_id"})} unless channel && account_id
          detail = admin.detail(channel, account_id)
          return {404, %({"error":"account not found: #{channel}/#{account_id}"})} unless detail
          {200, detail.to_json}
        end

        private def toggle_accounts(admin : ::Sebas::Admin::AccountsAdmin, params : ::JSON::Any,
                                    enable : Bool) : Tuple(Int32, String)
          channel, account_id = split_account(params)
          return {400, %({"error":"expected params.channel and params.account_id"})} unless channel && account_id
          error = enable ? admin.enable(channel, account_id) : admin.disable(channel, account_id)
          error ? {409, %({"error":#{error.to_json}})} : {200, %({"ok":true})}
        end

        private def rotate_account(admin : ::Sebas::Admin::AccountsAdmin,
                                   params : ::JSON::Any) : Tuple(Int32, String)
          channel, account_id = split_account(params)
          name = params.as_h?.try(&.["name"]?).try(&.as_s?)
          secret = params.as_h?.try(&.["secret"]?).try(&.as_s?)
          unless channel && account_id && name && secret
            return {400, %({"error":"expected params.channel/account_id/name/secret"})}
          end
          error = admin.rotate(channel, account_id, name.as(String), secret.as(String))
          error ? {409, %({"error":#{error.to_json}})} : {200, %({"ok":true})}
        end

        private def split_account(params : ::JSON::Any) : {String?, String?}
          hash = params.as_h?
          channel = hash.try(&.["channel"]?).try(&.as_s?)
          account_id = hash.try(&.["account_id"]?).try(&.as_s?)
          {channel, account_id}
        end

        private def entries_json(entries : Array(::Sebas::Admin::AccountsAdmin::Entry)) : String
          JSON.build do |json|
            json.array do
              entries.each do |entry|
                json.object do
                  json.field "channel", entry.channel
                  json.field "account_id", entry.account_id
                  json.field "bound", entry.bound
                  json.field "health", entry.health
                  json.field "last_event_at", entry.last_event_at
                  json.field "error", entry.error
                  # 展示用身份地址（email 收发地址），非秘密；无统一地址的渠道为 null
                  json.field "address", entry.address
                end
              end
            end
          end
        end

        # 按渠道重建单个适配器（enable / rotate 后生效；凭据仍来自 config/vault）。
        private def rebuild_channel_account(channel : String, account_id : String) : Nil
          case channel
          when "email"
            account = @config.channels.email.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: email/#{account_id}") unless account
            attach_channel_adapter(Channels::Email::EmailChannelAdapter.new(account, @bus))
          when "wecom"
            account = @config.channels.wecom.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: wecom/#{account_id}") unless account
            register_wecom_adapter(account)
          when "lark"
            account = @config.channels.lark.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: lark/#{account_id}") unless account
            register_lark_adapter(account)
          when "slack"
            account = @config.channels.slack.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: slack/#{account_id}") unless account
            register_slack_adapter(account)
          else
            raise ::Exception.new("unknown channel: #{channel}")
          end
        end
      end
    end
  end
end
