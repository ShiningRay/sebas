# 钉钉渠道生产装配与 owner 配对接线（M10.3-WP4 #890；dingtalk-channel-onboarding.md
# §5–§7、§8）。
#
# - 装配：每账号 StreamAdapter（凭据经 GatewayChannelCredentials 从 vault 解析），
#   注册进 Registry + Supervisor；boot 由 start_all 统一启动，热新增/reapply 显式
#   start。同 client_id 去重由 Loader + Supervisor 指纹兜底。
# - 热更新：仅账号增删、client_id 或解析后的凭据变化才停旧建新；写入绑定（配对）
#   触发的 reload 不重建适配器，避免配对成功时停掉正在处理消息的连接。
# - 配对：DingtalkPairingService 持有存储/热更新通道；管理面命令
#   dingtalk.pairing.regenerate 与适配器入站闸共用同一实例；绑定写复用
#   BindingsWriter#ensure_exact（同一 reload/原子落盘路径），不另造配置写路径。
require "json"
require "digest/sha256"
require "../../channels/dingtalk/stream_longconn"
require "../../admin/service/bindings_writer"
require "../../admin/service/dingtalk_pairing"
require "../keys/credential_ref"
require "../store/dingtalk_pairing_store"

module Sebas
  module Platform
    module CLI
      module GatewayDingtalk
        @gateway_bindings_writer : ::Sebas::Admin::Service::BindingsWriter? = nil
        @dingtalk_pairing_service : ::Sebas::Admin::Service::DingtalkPairingService? = nil
        @dingtalk_signatures : Hash(String, String)?

        # bindings 写通道（GatewayHooks 与配对服务共用同一实例）：无配置文件 /
        # 无 ReloadManager 上下文时 nil（不注入命令，不另写盘）。
        def gateway_bindings_writer : ::Sebas::Admin::Service::BindingsWriter?
          if writer = @gateway_bindings_writer
            return writer
          end
          manager = @reload_manager
          path = @config_path
          return if manager.nil? || path.empty?
          writer = ::Sebas::Admin::Service::BindingsWriter.new(
            Path[path],
            ->(text : String) { manager.reload_from_content(text) },
            -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
            -> { ::Sebas::Platform::Config::CURRENT.get.channels },
            -> { ::Sebas::Platform::Config::CURRENT.get.agents },
          )
          @gateway_bindings_writer = writer
        end

        # 配对协调器（懒构造）：adapter 入站闸（即使在无配置路径场景下也 fail-closed
        # 丢弃未配对消息）与管理面命令共用；绑定写失败时返回明确错误、仍不放行。
        def dingtalk_pairing_service : ::Sebas::Admin::Service::DingtalkPairingService
          if service = @dingtalk_pairing_service
            return service
          end
          store = ::Sebas::Platform::Store::DingtalkPairingStore.new(@store.db)
          service = ::Sebas::Admin::Service::DingtalkPairingService.new(
            store,
            -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
            -> { ::Sebas::Platform::Config::CURRENT.get.channels.dingtalk.try(&.accounts) || [] of ::Sebas::Platform::Config::DingtalkAccount },
            -> { ::Sebas::Platform::Config::CURRENT.get.agents.keys },
            ->(account_id : String, peer : String, agent_id : String) : ::Sebas::Admin::Service::Result do
              writer = gateway_bindings_writer
              if writer
                writer.ensure_exact("dingtalk", account_id, peer, agent_id)
              else
                ::Sebas::Admin::Service::Result.unavailable(
                  "dingtalk pairing binding not wired: config path/reload unavailable")
              end
            end
          )
          @dingtalk_pairing_service = service
        end

        # 生产适配器入站闸：未配对/配对码/不可路由 peer 在落 inbox、Bus、Agent 前丢弃。
        def dingtalk_inbound_gate(account_id : String) : ::Sebas::Channels::Dingtalk::InboundGate
          ->(inbound : ::Sebas::Channels::Dingtalk::NormalizedInbound, replay : Bool) do
            dingtalk_pairing_service.handle_inbound(account_id, inbound, replay)
          end
        end

        private def wire_dingtalk_pairing_service : Nil
          writer = gateway_bindings_writer
          return if writer.nil?
          @ipc.commands.dingtalk_pairing_service = dingtalk_pairing_service
        end

        private def register_dingtalk_adapter(account : ::Sebas::Platform::Config::DingtalkAccount,
                                              start : Bool = false) : Nil
          adapter = ::Sebas::Channels::Dingtalk::StreamAdapter.new(
            account, @bus, @store, @vault,
            inbound_gate: dingtalk_inbound_gate(account.id))
          attach_channel_adapter(adapter, start)
          dingtalk_signatures[account.id] = dingtalk_credential_signature(account)
        end

        private def dingtalk_signatures : Hash(String, String)
          @dingtalk_signatures ||= {} of String => String
        end

        # 解析后的凭据指纹（只存哈希）：vault 轮换后即使 refs 未变也重建适配器；
        # 绑定写入触发的 reload 指纹不变，不重启连接。
        private def dingtalk_credential_signature(account : ::Sebas::Platform::Config::DingtalkAccount) : String
          values = account.credential_refs.keys.sort!.map do |name|
            raw = account.credential_refs[name]? || ""
            begin
              ::Sebas::Platform::Keys::CredentialRef.parse(raw).resolve(@vault)
            rescue
              ""
            end
          end
          Digest::SHA256.hexdigest("#{account.client_id}\n#{values.join("\n")}")
        end

        # 仅账号增删/身份或凭据变化才重建：绑定写入触发的 reload 不重启连接。
        private def reapply_dingtalk_accounts(new_config : ::Sebas::Platform::Config::Config) : Nil
          old_accounts = @config.channels.dingtalk.try(&.accounts) || [] of ::Sebas::Platform::Config::DingtalkAccount
          new_accounts = new_config.channels.dingtalk.try(&.accounts) || [] of ::Sebas::Platform::Config::DingtalkAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            unless new_ids.includes?(old.id)
              detach_channel_account("dingtalk", old.id)
              dingtalk_signatures.delete(old.id)
            end
          end
          new_accounts.each do |account|
            existing = old_accounts.find(&.id.==(account.id))
            unless account.credentials_complete?
              detach_channel_account("dingtalk", account.id) if existing
              dingtalk_signatures.delete(account.id)
              next
            end
            fresh = dingtalk_credential_signature(account)
            next if existing && existing.client_id == account.client_id &&
                    dingtalk_signatures[account.id]? == fresh
            detach_channel_account("dingtalk", account.id) if existing
            register_dingtalk_adapter(account, start: true)
          end
        end
      end
    end
  end
end
