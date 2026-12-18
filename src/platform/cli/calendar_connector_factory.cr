require "../../orchestration/calendar/caldav_adapter"
require "../../orchestration/calendar/connector"
require "../../orchestration/calendar/google_calendar_adapter"
require "../../orchestration/calendar/microsoft_graph_adapter"
require "../../orchestration/calendar/oauth_token_provider"
require "../config/schema"
require "../keys/vault"

module Sebas
  module Platform
    module CLI
      # calendar.connectors → MirrorConnector 装配（只读镜像，契约 §9.13）。
      #
      # 凭据只从 vault 的 calendar/<account>/ 命名空间读（与写侧 projection 同一命名空间）。
      # 缺条目、URL 非法、适配器构造失败一律记 issue 并跳过该连接器——宁可不装配，
      # 也不拿半可信的凭据去打 provider。构造适配器不触网，初始化阶段安全。
      module CalendarConnectorFactory
        VAULT_NAMESPACE = "calendar"
        alias MirrorConnector = ::Sebas::Orchestration::Calendar::MirrorConnector
        alias ConnectorIssue = ::Sebas::Orchestration::Calendar::ConnectorIssue

        # Graph 省略时间窗时的缺省观测域：按月对齐的 [3 个月前月初, 13 个月后月初)。
        # 窗口编进 cursor_scope，只在装配时算一次——进程存活期间保持稳定，增量才有效。
        GRAPH_DEFAULT_MONTHS_BACK  =  3
        GRAPH_DEFAULT_MONTHS_AHEAD = 13

        class MissingCredential < ::Exception
          getter vault_key : String

          def initialize(@vault_key : String)
            super("缺少 vault 凭据 #{vault_key}")
          end
        end

        record Outcome,
          connectors : Array(MirrorConnector),
          issues : Array(ConnectorIssue)

        def self.build(calendar : Config::CalendarConfig, vault : Keys::Vault,
                       now : Time = Time.utc) : Outcome
          connectors = [] of MirrorConnector
          issues = [] of ConnectorIssue
          calendar.connectors.each do |config|
            unless config.enabled?
              issues << issue(config, "disabled", "配置里 enabled: false，不装配也不同步")
              next
            end
            begin
              connectors << assemble(config, vault, now)
            rescue ex : MissingCredential
              issues << issue(config, "missing_credential",
                "#{ex.message}；用 `sebas mcp token set #{ex.vault_key}` 从标准输入写入")
            rescue ex : ArgumentError
              issues << issue(config, "invalid_config", ex.message.to_s)
            end
          end
          Outcome.new(connectors, issues)
        end

        private def self.issue(config : Config::ConnectorConfig, code : String, message : String)
          ConnectorIssue.new(config.provider, config.account, code, message)
        end

        private def self.assemble(config : Config::ConnectorConfig, vault : Keys::Vault, now : Time)
          case config.provider
          when "caldav"
            password = secret(vault, config, config.credential_name)
            username = config.username || vault.get(VAULT_NAMESPACE, config.account, "username")
            adapter = ::Sebas::Orchestration::Calendar::CalDAVAdapter.new(
              config.base_url.to_s, config.calendar_home_path, username, password)
            mirror(config, adapter, opaque_policy("caldav", config))
          when "google"
            adapter = ::Sebas::Orchestration::Calendar::GoogleCalendarAdapter.new(
              base_url: config.base_url || ::Sebas::Orchestration::Calendar::GoogleCalendarAdapter::DEFAULT_BASE_URL,
              token_provider: token_provider(config, vault))
            mirror(config, adapter, opaque_policy("google", config))
          when "microsoft"
            adapter = ::Sebas::Orchestration::Calendar::MicrosoftGraphAdapter.new(
              base_url: config.base_url || ::Sebas::Orchestration::Calendar::MicrosoftGraphAdapter::DEFAULT_BASE_URL,
              mailbox: config.mailbox || "me",
              token_provider: token_provider(config, vault),
              include_todo: config.include_todo?)
            from, to = graph_window(config, now)
            policy = ::Sebas::Orchestration::Calendar::GraphScopePolicy.new(adapter, from, to)
            mirror(config, adapter, policy)
          else
            raise ArgumentError.new("不支持的 provider：#{config.provider}")
          end
        end

        private def self.mirror(config : Config::ConnectorConfig,
                                adapter : ::Sebas::Orchestration::Calendar::ReadOnlyCalendarAdapter,
                                policy : ::Sebas::Orchestration::Calendar::ScopePolicy)
          MirrorConnector.new(
            provider: config.provider,
            account: config.account,
            adapter: adapter,
            scope_policy: policy,
            collections: config.collections.reject(&.strip.empty?),
            privacy_profile: config.privacy
          )
        end

        private def self.opaque_policy(provider : String, config : Config::ConnectorConfig)
          window = config.window
          ::Sebas::Orchestration::Calendar::OpaqueScopePolicy.new(
            provider, window.try(&.from_time), window.try(&.to_time))
        end

        # OAuth 刷新：vault 三件套 client_id / client_secret / refresh_token；缺任一即不装配
        private def self.token_provider(config : Config::ConnectorConfig, vault : Keys::Vault)
          if config.auth.oauth?
            provider = ::Sebas::Orchestration::Calendar::OAuthRefreshTokenProvider.new(
              config.auth.token_url.to_s,
              secret(vault, config, "client_id"),
              secret(vault, config, "client_secret"),
              secret(vault, config, "refresh_token"),
              scope: config.auth.scope
            )
            -> { provider.token }
          else
            token = secret(vault, config, config.credential_name)
            -> { token }
          end
        end

        private def self.graph_window(config : Config::ConnectorConfig, now : Time) : {Time, Time}
          if window = config.window
            return {window.from_time, window.to_time}
          end
          index = now.to_utc.year * 12 + now.to_utc.month - 1
          {month_start(index - GRAPH_DEFAULT_MONTHS_BACK), month_start(index + GRAPH_DEFAULT_MONTHS_AHEAD)}
        end

        private def self.month_start(month_index : Int32) : Time
          Time.utc(month_index // 12, month_index % 12 + 1, 1)
        end

        private def self.secret(vault : Keys::Vault, config : Config::ConnectorConfig, name : String) : String
          value = vault.get(VAULT_NAMESPACE, config.account, name)
          raise MissingCredential.new("#{VAULT_NAMESPACE}/#{config.account}/#{name}") if value.nil? || value.empty?
          value
        end
      end
    end
  end
end
