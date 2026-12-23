# 企微/飞书渠道生产装配（M4x-Setup-前置B #561）。
#
# 此前这两类渠道"配置校验通过、账号却没绑定"：`spawn_adapters` /
# `apply_config` 只装 email/telegram/tui，`WecomCallbackAdapter` 与
# `LarkCallbackAdapter` 仅在 spec 里构造。配置能过 Loader 却静默不接线，
# 比缺引导更危险（用户以为账号已就绪）。本 module 按渠道形态分派：
#
#   wecom app-callback   → WecomCallbackAdapter（回调形态）
#   wecom aibot-longconn → AibotLongconnAdapter（AI Bot WSS 长连接，M8.1-WP3 #233）
#   lark  webhook        → LarkCallbackAdapter（已落地）
#   lark  ws-longconn    → 无适配器实现（WS 协议帧待核对）
#
# runtime 不支持的形态不静默跳过：登记到 `unsupported_channel_forms` 并打
# error 级日志（含"该改成哪种形态"的可操作提示），管理面与 spec 可查。
# 装配失败按账号隔离——一个账号凭据坏不阻断其它账号与其它渠道。
require "../../channels/wecom/app_callback"
require "../../channels/wecom/aibot_longconn"
require "../../channels/lark/callback"
require "../../channels/telegram/bot_api"
require "../../channels/telegram/manager_listener"
require "../store/telegram_manager_store"
require "../keys/credential_ref"

require "../../channels/lark/ws_longconn"
require "../../channels/slack/adapter"
require "../../channels/weixin/runtime"

module Sebas
  module Platform
    module CLI
      module GatewayMessengers
        # 未装配形态标记的惰性容器（含入 Gateway 后即其实例变量）。
        @unsupported_forms : Array(String)?

        # Telegram manager listener（M10.2-WP7 #881）：不注册 Registry/
        # Supervisor 的独立 fiber，热更按对象停旧起新。
        @telegram_manager_listener : ::Sebas::Channels::Telegram::ManagerListener?

        # runtime 未支持、已显式拒绝装配的渠道形态（`<channel>/<account>:<form>`）。
        # 只反映当前配置状态：账号改装成受支持形态或删除后标记会消失。
        def unsupported_channel_forms : Array(String)
          unsupported_forms.dup
        end

        private def unsupported_forms : Array(String)
          @unsupported_forms ||= [] of String
        end

        # spawn_adapters 与 apply_config 共用的入口：按渠道分发，形态不支持的
        # 账号记显式失败，其余照常绑定。Q4（M8.8-WP1 #846）：凭据不齐的显式
        # 账号不装配（accounts.create 落盘即此形态）。
        private def spawn_messenger_channels : Nil
          @config.channels.wecom.try(&.accounts.each { |account| register_wecom_adapter(account) if account.credentials_complete? })
          @config.channels.lark.try(&.accounts.each { |account| register_lark_adapter(account) if account.credentials_complete? })
          @config.channels.slack.try(&.accounts.each { |account| register_slack_adapter(account) if account.credentials_complete? })
          @config.channels.qqbot.try(&.accounts.each { |account| register_qqbot_adapter(account) if account.credentials_complete? })
          @config.channels.weixin.try(&.accounts.each { |account| register_weixin_adapter(account) if account.credentials_complete? })
          spawn_telegram_manager_listener
        end

        # Telegram manager listener（M10.2-WP7 #881，§6.5）：manager_bot 配置
        # 齐备才 spawn；独立 token/offset，不注册 Registry/Supervisor（manager
        # 不是 Channel Account）。token 经 manager_bot.token_ref 解析 vault，
        # 解析失败打 error 日志并跳过（不阻断其它渠道装配）。配置热更由
        # reapply_telegram_manager 统一停旧起新。
        private def spawn_telegram_manager_listener : Nil
          manager = @config.channels.telegram.try(&.manager_bot)
          return unless manager
          owner = manager.owner_user_id
          return unless owner
          token = resolve_manager_token(manager.token_ref)
          return unless token
          store = ::Sebas::Platform::Store::TelegramManagerStore.new(Store::Store.new(@data_dir / "sebas.db").db)
          ::Sebas::Platform::Store::TelegramManagerStore.ensure_runtime_schema(store.db)
          api = ::Sebas::Channels::Telegram::BotApi.new(token, nil, poll_timeout: 35)
          listener = ::Sebas::Channels::Telegram::ManagerListener.new(
            ::Sebas::Channels::Telegram::ManagerListener::Setup.new(
              ::Sebas::Channels::Telegram::ManagerListener::MANAGER_ACCOUNT_ID,
              owner, token, nil, store),
            api)
          listener.start
          @telegram_manager_listener = listener
        end

        private def resolve_manager_token(token_ref : String) : String?
          ref = ::Sebas::Platform::Keys::CredentialRef.parse(token_ref)
          token = @vault.get(ref.channel_type, ref.account_id, ref.name)
          if token.nil? || token.strip.empty?
            Log.error { "telegram manager 凭据引用在 vault 中无对应值（#{ref.channel_type}/#{ref.account_id}/#{ref.name}），listener 未启动" }
            return
          end
          token
        rescue ex
          Log.error(exception: ex) { "telegram manager 凭据引用解析失败，listener 未启动" }
          nil
        end

        # 热更新：增删=监督体启停；形态或凭据变更重建适配器（适配器持有配置快照，
        # 不重建则旧凭据继续生效——与"配置免重启热更新"的产品承诺相违）。
        private def reapply_messenger_accounts(new_config : Config::Config) : Nil
          reapply_wecom_accounts(new_config)
          reapply_qqbot_accounts(new_config)
          reapply_weixin_accounts(new_config)
          reapply_telegram_manager(new_config)
          reapply_lark_accounts(new_config)
          reapply_slack_accounts(new_config)
        end

        private def reapply_slack_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.slack.try(&.accounts) || [] of Config::SlackAccount
          new_accounts = new_config.channels.slack.try(&.accounts) || [] of Config::SlackAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            detach_channel_account("slack", old.id) unless new_ids.includes?(old.id)
          end
          new_accounts.each do |account|
            existing = old_accounts.find(&.id.==(account.id))
            if !account.credentials_complete?
              # Q4（M8.8-WP1 #846）：凭据不齐的显式账号不装配；曾在册则摘除
              detach_channel_account("slack", account.id) if existing
              next
            end
            next if existing && slack_same?(existing, account)
            detach_channel_account("slack", account.id) if existing
            register_slack_adapter(account, start: true)
          end
        end

        private def slack_same?(old_account : Config::SlackAccount, new_account : Config::SlackAccount) : Bool
          old_account.credentials == new_account.credentials &&
            old_account.api_base_url == new_account.api_base_url
        end

        # QQ 适配器持有 access_token 与长连接；扫码覆盖可能只换 vault 里的
        # app_secret（app_id / credential_refs 不变），YAML 差异发现不了，所以
        # 重载时对在册 QQ 账号先摘旧再起新（session 由 DB 续传）；停用/删除
        # 或凭据不齐的账号摘除且不重启。
        private def reapply_qqbot_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.qqbot.try(&.accounts) || [] of Config::QqbotAccount
          new_accounts = new_config.channels.qqbot.try(&.accounts) || [] of Config::QqbotAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            detach_channel_account("qqbot", old.id) unless new_ids.includes?(old.id)
          end
          new_accounts.each do |account|
            existing = old_accounts.find(&.id.==(account.id))
            if !account.enabled? || !account.credentials_complete?
              detach_channel_account("qqbot", account.id) if existing
              next
            end
            detach_channel_account("qqbot", account.id) if existing
            register_qqbot_adapter(account, start: true)
          end
        end

        # manager listener 热更：manager_bot 增删/owner/token 变更 → 停旧起新
        # （stop 锚定旧实例；配置删除即停，不建半套）。
        private def reapply_telegram_manager(new_config : Config::Config) : Nil
          manager = new_config.channels.telegram.try(&.manager_bot)
          old = @telegram_manager_listener
          if manager.nil? || manager.owner_user_id.nil?
            old.try(&.stop)
            @telegram_manager_listener = nil
            return
          end
          token = resolve_manager_token(manager.token_ref)
          if token.nil?
            old.try(&.stop)
            @telegram_manager_listener = nil
            return
          end
          owner = manager.owner_user_id
          unless owner
            old.try(&.stop)
            @telegram_manager_listener = nil
            return
          end
          if old && old.same_config?(owner, token)
            return
          end
          old.try(&.stop)
          store = ::Sebas::Platform::Store::TelegramManagerStore.new(Store::Store.new(@data_dir / "sebas.db").db)
          ::Sebas::Platform::Store::TelegramManagerStore.ensure_runtime_schema(store.db)
          api = ::Sebas::Channels::Telegram::BotApi.new(token, nil, poll_timeout: 35)
          listener = ::Sebas::Channels::Telegram::ManagerListener.new(
            ::Sebas::Channels::Telegram::ManagerListener::Setup.new(
              ::Sebas::Channels::Telegram::ManagerListener::MANAGER_ACCOUNT_ID,
              owner, token, nil, store),
            api)
          listener.start
          @telegram_manager_listener = listener
        end

        private def reapply_wecom_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.wecom.try(&.accounts) || [] of Config::WecomAccount
          new_accounts = new_config.channels.wecom.try(&.accounts) || [] of Config::WecomAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            detach_channel_account("wecom", old.id) unless new_ids.includes?(old.id)
          end
          new_accounts.each do |account|
            existing = old_accounts.find(&.id.==(account.id))
            if !account.credentials_complete?
              detach_channel_account("wecom", account.id) if existing
              next
            end
            next if existing && wecom_same?(existing, account)
            detach_channel_account("wecom", account.id) if existing
            register_wecom_adapter(account, start: true)
          end
        end

        private def reapply_lark_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.lark.try(&.accounts) || [] of Config::LarkAccount
          new_accounts = new_config.channels.lark.try(&.accounts) || [] of Config::LarkAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            detach_channel_account("lark", old.id) unless new_ids.includes?(old.id)
          end
          new_accounts.each do |account|
            existing = old_accounts.find(&.id.==(account.id))
            if !account.credentials_complete?
              detach_channel_account("lark", account.id) if existing
              next
            end
            next if existing && lark_same?(existing, account)
            detach_channel_account("lark", account.id) if existing
            register_lark_adapter(account, start: true)
          end
        end

        # 形态与凭据都未变才跳过重建：形态变了要走另一条装配分支。
        private def wecom_same?(old_account : Config::WecomAccount, new_account : Config::WecomAccount) : Bool
          old_account.mode == new_account.mode &&
            old_account.callback_path == new_account.callback_path &&
            old_account.credentials == new_account.credentials
        end

        private def lark_same?(old_account : Config::LarkAccount, new_account : Config::LarkAccount) : Bool
          old_account.platform == new_account.platform &&
            old_account.receive == new_account.receive &&
            old_account.credentials == new_account.credentials
        end

        # 微信 iLink（M10.2-WP4 #878）：增删/停用/字段或引用变更都重建适配器；
        # bot_token 实体由运行时启动时按 ("weixin", account.id, "bot_token") 从
        # vault 读取（Loader 已强制 credential_refs.bot_token）。凭据是 vault
        # 实体而非适配器快照：仅 vault 轮换无需重建，下一次轮询即取新值。
        private def reapply_weixin_accounts(new_config : Config::Config) : Nil
          old_accounts = @config.channels.weixin.try(&.accounts) || [] of Config::WeixinAccount
          new_accounts = new_config.channels.weixin.try(&.accounts) || [] of Config::WeixinAccount
          new_ids = new_accounts.map(&.id)
          old_accounts.each do |old|
            detach_channel_account("weixin", old.id) unless new_ids.includes?(old.id)
          end
          new_accounts.each do |account|
            existing = old_accounts.find(&.id.==(account.id))
            if !account.enabled? || !account.credentials_complete?
              detach_channel_account("weixin", account.id) if existing
              next
            end
            next if existing && weixin_same?(existing, account)
            detach_channel_account("weixin", account.id) if existing
            register_weixin_adapter(account, start: true)
          end
        end

        private def weixin_same?(old_account : Config::WeixinAccount, new_account : Config::WeixinAccount) : Bool
          old_account.bot_type == new_account.bot_type &&
            old_account.bot_id == new_account.bot_id &&
            old_account.api_base_url == new_account.api_base_url &&
            old_account.credential_refs == new_account.credential_refs &&
            old_account.enabled? == new_account.enabled?
        end

        # QQ Gateway（M10.2-WP5 #879）：手工凭据 WebSocket 适配器装配。
        private def register_qqbot_adapter(account : Config::QqbotAccount, start : Bool = false) : Nil
          attach_channel_adapter(Channels::Qqbot::GatewayAdapter.new(account, @bus, @store, @vault), start)
        end

        # 微信 iLink（M10.2-WP4 #878）：装配失败按账号隔离并记 error，不阻断其它
        # 账号；微信只有 iLink 一途、无形态分派，不伪造 unsupported 形态标记。
        private def register_weixin_adapter(account : Config::WeixinAccount, start : Bool = false) : Nil
          adapter = Channels::Weixin::RuntimeAdapter.new(account, @bus, @store, @vault)
          attach_channel_adapter(adapter, start)
        rescue ex : ::Exception
          Log.error(exception: ex) { "weixin channel account NOT bound: weixin/#{account.id}（装配失败）" }
          detach_channel_account("weixin", account.id)
        end

        private def register_wecom_adapter(account : Config::WecomAccount, start : Bool = false) : Nil
          if account.mode == "aibot-longconn"
            attach_channel_adapter(Channels::Wecom::AibotLongconnAdapter.new(account, @bus, @store), start)
            return
          end
          unless account.mode == "app-callback"
            reject_channel_form("wecom", account.id, account.mode,
              "企微适配器目前只实现 mode: app-callback；mode: #{account.mode} 的" \
              "AIBot 长连接主路待接口核对（§15.1.1）——把账号改成 app-callback 并补齐 " \
              "callback_path 与 token/aes_key/agentid 后方能绑定")
            return
          end
          adapter = Channels::Wecom::WecomCallbackAdapter.new(account, @bus, @store)
          # 出站注入 TokenProvider（M8.1-WP2 #232）：corpid + secret 换 access_token，
          # agentid 已在 adapter 内取；api_base_url 缺省官方 qyapi（反代/mock 可配）。
          if secret = account.credentials["secret"]?
            provider = Channels::Common::WecomTokenProvider.new(
              account.credentials["corpid"]? || "",
              secret,
              account.api_base_url.try(&.strip.rstrip('/')) || "https://qyapi.weixin.qq.com"
            )
            # 刷新成功/失败喂账号事件环（M8.8-WP2 #847）：provider 需账号身份。
            provider.observes("wecom", account.id)
            adapter.with_token_provider(provider)
          end
          attach_channel_adapter(adapter)
        rescue error : ::Sebas::Channels::Wecom::CryptoError
          reject_channel_form("wecom", account.id, account.mode, "凭据无效：#{error.message}")
        end

        # 飞书两形态（M8.1-WP4 #234）：ws-longconn 主路 + webhook 备选；出站共用
        # `LarkOutbound`（tenant token + `(account, chat)` 5/s + 230020 退避）。
        private def register_lark_adapter(account : Config::LarkAccount, start : Bool = false) : Nil
          domain = Channels::Lark::WsEndpoint.domain_for(account.platform)
          outbound = build_lark_outbound(account, domain)
          case account.receive
          when "ws-longconn"
            adapter = Channels::Lark::LarkWsAdapter.new(account, @bus, @store, outbound: outbound)
            attach_channel_adapter(adapter, start)
          when "webhook"
            callback = Channels::Lark::LarkCallbackAdapter.new(account, @bus, @store)
            callback.with_outbound(outbound) if outbound
            attach_channel_adapter(callback, start)
          else
            reject_channel_form("lark", account.id, account.receive,
              "飞书适配器支持 receive: ws-longconn | webhook；receive: #{account.receive} " \
              "未实现——改成 ws-longconn（主路）或 webhook（备选）后方能绑定")
          end
        rescue error : ::Exception
          reject_channel_form("lark", account.id, account.receive, "装配失败：#{error.message}")
        end

        # Slack（M8.1-WP5 #141）：Socket Mode 主路；双 token 由 credentials 提供，
        # 缺任一键则在装配期 fail-loud（记显式失败，不静默跳过）。
        private def register_slack_adapter(account : Config::SlackAccount, start : Bool = false) : Nil
          missing = ["app_token", "bot_token"].reject { |key| account.credentials[key]?.try(&.strip.empty?) == false }
          unless missing.empty?
            reject_channel_form("slack", account.id, "socket-mode",
              "Slack 账号缺少凭据：#{missing.join(", ")}——在 credentials/credential_refs 补齐双 token 后方能绑定")
            return
          end
          adapter = Channels::Slack::SlackChannelAdapter.new(account, @bus, @store,
            api_base: account.api_base_url.try(&.strip.rstrip('/')) || "https://slack.com/api")
          attach_channel_adapter(adapter, start)
        rescue error : ::Exception
          reject_channel_form("slack", account.id, "socket-mode", "装配失败：#{error.message}")
        end

        private def build_lark_outbound(account : Config::LarkAccount,
                                        domain : String) : Channels::Lark::LarkOutbound?
          app_id = account.credentials["app_id"]?
          app_secret = account.credentials["app_secret"]?
          return unless app_id && app_secret
          provider = Channels::Common::LarkTokenProvider.new(app_id, app_secret, domain)
          # 刷新成功/失败喂账号事件环（M8.8-WP2 #847）：provider 需账号身份。
          provider.observes("lark", account.id)
          Channels::Lark::LarkOutbound.new(domain, provider)
        end

        # Registry（回调路由按 `/cb/<channel>/<account>` 查表）+ 监督体（fiber 与
        # 健康上报）。parked 是重复凭据的正常归宿，只降级告警不抛。
        # start（M10.2-WP2 #876，契约 §7）：热新增/轮换路径显式启动新实例
        # （Supervisor#register 不自动 start）；boot 路径保持 register-only，
        # 由 start_all 统一启动——适配器 start 自守卫，两路叠加幂等无害。
        private def attach_channel_adapter(adapter : Channels::ChannelAdapter, start : Bool = false) : Nil
          @channels.register(adapter)
          forget_unsupported(adapter.channel_type, adapter.account_id)
          if @supervisor.register(adapter) == :parked
            Log.warn { "channel account parked (duplicate credentials): #{adapter.channel_type}/#{adapter.account_id}" }
          else
            Log.info { "channel account bound: #{adapter.channel_type}/#{adapter.account_id}" }
            @supervisor.start_account(adapter) if start
          end
        end

        # 摘除沿用 telegram/email 的现行口径（先 Registry 再监督体）。监督体按
        # 复合键 (channel_type, account_id) 摘除，跨渠道同名账号互不干扰（#844）。
        private def detach_channel_account(channel_type : String, account_id : String) : Nil
          @channels.remove(channel_type, account_id)
          @supervisor.remove_account(channel_type, account_id)
          forget_unsupported(channel_type, account_id)
        end

        private def reject_channel_form(channel : String, account_id : String, form : String, message : String) : Nil
          marker = "#{channel}/#{account_id}:#{form}"
          list = unsupported_forms
          list << marker unless list.includes?(marker)
          Log.error { "channel account NOT bound (#{marker}): #{message}" }
        end

        private def forget_unsupported(channel : String, account_id : String) : Nil
          prefix = "#{channel}/#{account_id}:"
          unsupported_forms.reject!(&.starts_with?(prefix))
        end
      end
    end
  end
end
