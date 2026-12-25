require "../../admin/service/accounts"
require "../../admin/service/onboarding"
require "../../channels/email/adapter"

# 账号命令服务装配（M8.8-WP1 #846）：AccountsService 接入 Commands（IPC 与
# HTTP 经同一 Commands 实例共用一份语义），替代 M8.2 的 AccountsAdmin handler
# 直连（旧进程内 @disabled 集合由配置 enabled 开关 + 热更新管线替代）。
#
# 注入依赖：config 路径 + ReloadManager 先验后换通道（与 providers_writer 同
# 源）；registry/supervisor 供只读投影与双键摘除；vault 供 rotate 写命名空间；
# rebuild 回调按渠道重建适配器。channels/bindings 走 CURRENT 取值 proc，
# 热更新整根替换后恒为新快照。
module Sebas
  module Platform
    module CLI
      module GatewayAccountsAdmin
        def wire_accounts_service : Nil
          manager = @reload_manager
          path = @config_path
          return if manager.nil? || path.empty?
          @ipc.commands.accounts_service = ::Sebas::Admin::Service::AccountsService.new(
            Path[path],
            ->(text : String) { manager.reload_from_content(text) },
            -> { ::Sebas::Platform::Config::CURRENT.get.channels },
            -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
            @channels, @supervisor, @vault,
            ->(channel : String, account_id : String) { channel_last_event[{channel, account_id}]? },
            ->(channel : String, account_id : String) { rebuild_channel_account(channel, account_id); nil })
          wire_onboarding_service
        end

        # onboarding.begin / poll / cancel 装配（Web 扫码接线 #867）：会话与
        # device_code 驻网关内存，落地复用 Landing（唯一扫码写路径），写后经
        # 同一 ReloadManager 热生效；与 CLI setup/扫码经 Setup::Lock 互斥。
        # 随 wire_accounts_service 一并挂上（同属账号域命令面，gateway.cr 受
        # 400 行拆分回归闸约束不再单列调用点）。
        private def wire_onboarding_service : Nil
          manager = @reload_manager
          path = @config_path
          return if manager.nil? || path.empty?
          @ipc.commands.onboarding_service = ::Sebas::Admin::Service::OnboardingService.new(
            Path[path], @data_dir, @vault,
            ->(text : String) { manager.reload_from_content(text) })
        end

        # 总线事件到达即记录（健康上报「最近 event 时刻」的唯一事实源）。
        def record_channel_event(channel : String, account_id : String) : Nil
          channel_last_event[{channel, account_id}] = Time.utc.to_rfc3339
        end

        private def channel_last_event : Hash(Tuple(String, String), String)
          @channel_last_event ||= {} of Tuple(String, String) => String
        end

        # 按渠道重建单个适配器（enable / rotate / update 后生效；凭据经
        # config/vault 解析）。抛错由服务层转 typed 回执。
        private def rebuild_channel_account(channel : String, account_id : String) : Nil
          config = ::Sebas::Platform::Config::CURRENT.get
          case channel
          when "email"
            account = config.channels.email.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: email/#{account_id}") unless account
            attach_channel_adapter(Channels::Email::EmailChannelAdapter.new(account, @bus,
              inbound_raw: config.inbound_raw, store: @store, data_dir: @data_dir))
          when "wecom"
            account = config.channels.wecom.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: wecom/#{account_id}") unless account
            register_wecom_adapter(account)
          when "lark"
            account = config.channels.lark.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: lark/#{account_id}") unless account
            register_lark_adapter(account)
          when "slack"
            account = config.channels.slack.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: slack/#{account_id}") unless account
            register_slack_adapter(account)
          when "telegram"
            account = config.channels.telegram.try(&.accounts.find(&.id.==(account_id)))
            raise ::Exception.new("account not found: telegram/#{account_id}") unless account
            # 先摘旧 generation 再注册新实例（账号可能已在 Registry；remove 幂等）。
            @channels.remove("telegram", account_id)
            @supervisor.remove_account("telegram", account_id)
            register_telegram_adapter(account, start: true)
          else
            raise ::Exception.new("unknown channel: #{channel}")
          end
        end
      end
    end
  end
end
