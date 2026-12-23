require "json"
require "http/client"
require "../platform/config/reload"
require "../platform/config/schema"
require "../platform/store/store"

# 平台名称查询与缓存（M11-WP4 #930，契约 external-conversation-session-model.md
# §4.6）：群名 / 用户显示名只用于管理面展示，不进 LLM 消息。
#
# - 缓存复用 memo 表（不新建表）：键含渠道 / 账号 / 对话或用户 ID，值含名称与
#   取回时刻；TTL 24 小时。
# - 未命中或过期时返回 nil（调用方回退 ID），并在后台 fiber 刷新，不阻塞读请求；
#   同一键并发刷新合并；查询失败 10 分钟退避，期间直接回退 ID。
# - 凭据只用于平台请求，不写缓存、回执与日志（日志只记渠道/账号与异常类名）。
module Sebas
  module Channels
    module NameLookup
      Log = Sebas::Log.for("channels.name_lookup")

      TTL          = 24.hours
      BACKOFF      = 10.minutes
      CONVERSATION = "conversation"
      USER         = "user"

      CACHE_PREFIX = "name:v1:"
      FAIL_PREFIX  = "name-fail:v1:"

      @@mutex = Mutex.new
      @@inflight = Set(String).new
      @@fetcher : Proc(String, String, String, String, String)? = nil
      @@clock : Proc(::Time) = -> { ::Time.utc }

      # 测试注入点：自定义平台查询器（channel, account_id, kind, id → 名称；失败抛异常）。
      def self.fetcher=(fetcher : Proc(String, String, String, String, String)?)
        @@fetcher = fetcher
      end

      def self.clock=(clock : Proc(::Time))
        @@clock = clock
      end

      def self.reset_for_spec : Nil
        @@mutex.synchronize { @@inflight.clear }
        @@fetcher = nil
        @@clock = -> { ::Time.utc }
      end

      # 读取名称：新鲜缓存直接返回；未命中 / 过期 / 退避中 / 刷新中返回 nil，
      # 调用方回退 ID。未命中或过期且不在退避期时触发后台刷新。
      def self.name_for(store : ::Sebas::Platform::Store::Store, channel : String,
                        account_id : String, kind : String, id : String?) : String?
        return if id.nil? || id.empty?
        return if store.closed?
        key = cache_key(channel, account_id, kind, id)
        now = @@clock.call
        if raw = store.memo_get(key)
          if entry = parse_entry(raw)
            return entry[:name] if fresh?(entry[:fetched_at], now)
          end
        end
        # 未配置的渠道账号没有可查询的凭据，不必起后台刷新（也避免测试环境
        # 无账号时产生无意义的后台任务）。注入 fetcher 时不受此限。
        return if @@fetcher.nil? && PlatformFetcher.account_for(channel, account_id).nil?
        unless backoff_active?(store, fail_key(channel, account_id, kind, id), now)
          schedule_refresh(store, channel, account_id, kind, id, key)
        end
        nil
      rescue ex
        Log.warn { "name cache read failed (#{ex.class.name})" }
        nil
      end

      # 账号展示名：取账号配置的可选 display_name，未配置或空白回退 account_id。
      def self.account_name(channel : String, account_id : String) : String
        account = PlatformFetcher.account_for(channel, account_id)
        name = account.try(&.display_name).try(&.strip)
        name && !name.empty? ? name : account_id
      rescue
        account_id
      end

      # 等待后台刷新结束（spec 用；生产读请求不等待）。
      def self.wait_idle(timeout : ::Time::Span = 3.seconds) : Bool
        deadline = ::Time.monotonic + timeout
        loop do
          return true if @@mutex.synchronize { @@inflight.empty? }
          return false if ::Time.monotonic > deadline
          sleep 10.milliseconds
        end
      end

      private def self.cache_key(channel : String, account_id : String, kind : String, id : String) : String
        "#{CACHE_PREFIX}#{channel}:#{account_id}:#{kind}:#{id}"
      end

      private def self.fail_key(channel : String, account_id : String, kind : String, id : String) : String
        "#{FAIL_PREFIX}#{channel}:#{account_id}:#{kind}:#{id}"
      end

      private def self.fresh?(fetched_at : ::Time, now : ::Time) : Bool
        now - fetched_at < TTL
      end

      private def self.parse_entry(raw : String) : NamedTuple(name: String, fetched_at: ::Time)?
        obj = JSON.parse(raw)
        name = obj["name"]?.try(&.as_s?)
        fetched = obj["fetched_at"]?.try(&.as_s?)
        return unless name && fetched
        {name: name, fetched_at: ::Time.parse_rfc3339(fetched)}
      rescue
        nil
      end

      private def self.backoff_active?(store : ::Sebas::Platform::Store::Store, key : String, now : ::Time) : Bool
        raw = store.memo_get(key)
        return false unless raw
        now - ::Time.parse_rfc3339(raw) < BACKOFF
      rescue
        false
      end

      private def self.schedule_refresh(store : ::Sebas::Platform::Store::Store, channel : String,
                                        account_id : String, kind : String, id : String, key : String) : Nil
        return if store.closed?
        job_key = "#{channel}:#{account_id}:#{kind}:#{id}"
        start = @@mutex.synchronize do
          if @@inflight.includes?(job_key)
            false
          else
            @@inflight << job_key
            true
          end
        end
        return unless start
        spawn do
          name = fetch_name(channel, account_id, kind, id)
          now = @@clock.call
          unless store.closed?
            if name && !name.strip.empty?
              store.memo_replace(key, {name: name.strip, fetched_at: now.to_rfc3339}.to_json)
              store.memo_delete(fail_key(channel, account_id, kind, id))
            else
              store.memo_replace(fail_key(channel, account_id, kind, id), now.to_rfc3339)
            end
          end
        rescue ex
          unless store.closed?
            begin
              store.memo_replace(fail_key(channel, account_id, kind, id), @@clock.call.to_rfc3339)
            rescue
            end
          end
          Log.warn { "name lookup failed (#{channel}/#{account_id}, #{ex.class.name})" }
        ensure
          @@mutex.synchronize { @@inflight.delete(job_key) }
        end
      end

      private def self.fetch_name(channel : String, account_id : String, kind : String, id : String) : String?
        if fetcher = @@fetcher
          fetcher.call(channel, account_id, kind, id)
        else
          PlatformFetcher.fetch(channel, account_id, kind, id)
        end
      end
    end

    # 平台查询器：只实现接口明确的渠道（Lark / Slack / Telegram）；其余渠道
    # 取不到名称时返回 nil，调用方回退 ID（未实测的渠道不宣称可用）。
    module PlatformFetcher
      Log = Sebas::Log.for("channels.name_lookup.platform")
      extend self

      def account_for(channel : String, account_id : String,
                      config : ::Sebas::Platform::Config::Config = ::Sebas::Platform::Config::CURRENT.get) : ::Sebas::Platform::Config::AccountBase?
        accounts = case channel
                   when "email"    then config.channels.email.try(&.accounts)
                   when "wecom"    then config.channels.wecom.try(&.accounts)
                   when "lark"     then config.channels.lark.try(&.accounts)
                   when "slack"    then config.channels.slack.try(&.accounts)
                   when "telegram" then config.channels.telegram.try(&.accounts)
                   when "tui"      then config.channels.tui.try(&.accounts)
                   when "weixin"   then config.channels.weixin.try(&.accounts)
                   when "qqbot"    then config.channels.qqbot.try(&.accounts)
                   when "dingtalk" then config.channels.dingtalk.try(&.accounts)
                   end
        return unless accounts
        accounts.find { |account| account.id == account_id }.try(&.as(::Sebas::Platform::Config::AccountBase))
      end

      def fetch(channel : String, account_id : String, kind : String, id : String) : String?
        account = account_for(channel, account_id)
        return unless account
        case channel
        when "lark"     then lark(account, kind, id)
        when "slack"    then slack(account, kind, id)
        when "telegram" then telegram(account, kind, id)
        end
      rescue ex
        Log.warn { "platform name query failed (#{channel}/#{account_id}, #{ex.class.name})" }
        nil
      end

      private def lark(account : ::Sebas::Platform::Config::AccountBase, kind : String, id : String) : String?
        lark_account = account.as?(::Sebas::Platform::Config::LarkAccount)
        return unless lark_account
        app_id = lark_account.credentials["app_id"]?
        app_secret = lark_account.credentials["app_secret"]?
        return unless app_id && app_secret
        base = lark_account.platform == "larksuite.com" ? "https://open.larksuite.com" : "https://open.feishu.cn"
        token = lark_token(base, app_id, app_secret)
        return unless token
        headers = HTTP::Headers{"Authorization" => "Bearer #{token}"}
        if kind == NameLookup::USER || id.starts_with?("ou_")
          lark_user(base, headers, id)
        elsif id.starts_with?("oc_")
          lark_chat(base, headers, id)
        end
      end

      private def lark_user(base : String, headers : HTTP::Headers, id : String) : String?
        user_id = id.starts_with?("ou_") ? id : "ou_#{id}"
        body = get_json("#{base}/open-apis/contact/v3/users/#{URI.encode_path_segment(user_id)}?user_id_type=open_id", headers)
        return unless body && body["code"]?.try(&.as_i?) == 0
        body["data"]?.try(&.["user"]?).try(&.["name"]?).try(&.as_s?)
      end

      private def lark_chat(base : String, headers : HTTP::Headers, id : String) : String?
        body = get_json("#{base}/open-apis/im/v1/chats/#{URI.encode_path_segment(id)}", headers)
        return unless body && body["code"]?.try(&.as_i?) == 0
        body["data"]?.try(&.["name"]?).try(&.as_s?)
      end

      private def lark_token(base : String, app_id : String, app_secret : String) : String?
        resp = HTTP::Client.post("#{base}/open-apis/auth/v3/tenant_access_token/internal",
          headers: HTTP::Headers{"Content-Type" => "application/json"},
          body: {app_id: app_id, app_secret: app_secret}.to_json)
        return unless resp.success?
        body = JSON.parse(resp.body)
        return unless body["code"]?.try(&.as_i?) == 0
        body["tenant_access_token"]?.try(&.as_s?)
      rescue
        nil
      end

      private def slack(account : ::Sebas::Platform::Config::AccountBase, kind : String, id : String) : String?
        slack_account = account.as?(::Sebas::Platform::Config::SlackAccount)
        return unless slack_account
        token = slack_account.credentials["bot_token"]?
        return unless token
        base = (slack_account.api_base_url || "https://slack.com/api").rstrip('/')
        headers = HTTP::Headers{"Authorization" => "Bearer #{token}"}
        if kind == NameLookup::USER
          slack_user(base, headers, id)
        else
          slack_channel(base, headers, id)
        end
      end

      private def slack_user(base : String, headers : HTTP::Headers, id : String) : String?
        body = get_json("#{base}/users.info?user=#{URI.encode_www_form(id)}", headers)
        return unless body && body["ok"]?.try(&.as_bool?)
        user = body["user"]?
        return unless user
        profile = user["profile"]?
        name = profile.try(&.["display_name"]?).try(&.as_s?)
        name = profile.try(&.["real_name"]?).try(&.as_s?) if name.nil? || name.empty?
        name = user["name"]?.try(&.as_s?) if name.nil? || name.empty?
        name
      end

      private def slack_channel(base : String, headers : HTTP::Headers, id : String) : String?
        body = get_json("#{base}/conversations.info?channel=#{URI.encode_www_form(id)}", headers)
        return unless body && body["ok"]?.try(&.as_bool?)
        body["channel"]?.try(&.["name"]?).try(&.as_s?)
      end

      private def telegram(account : ::Sebas::Platform::Config::AccountBase, kind : String, id : String) : String?
        telegram_account = account.as?(::Sebas::Platform::Config::TelegramAccount)
        return unless telegram_account
        token = telegram_account.effective_bot_token
        return unless token
        base = (telegram_account.api_base_url || "https://api.telegram.org").rstrip('/')
        body = get_json("#{base}/bot#{token}/getChat?chat_id=#{URI.encode_www_form(id)}")
        return unless body && body["ok"]?.try(&.as_bool?)
        result = body["result"]?
        return unless result
        title = result["title"]?.try(&.as_s?)
        return title if title && !title.empty?
        first = result["first_name"]?.try(&.as_s?)
        last = result["last_name"]?.try(&.as_s?)
        full = [first, last].compact.reject(&.empty?).join(" ")
        return full unless full.empty?
        result["username"]?.try(&.as_s?)
      end

      private def get_json(url : String, headers : HTTP::Headers = HTTP::Headers.new) : JSON::Any?
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = 5.seconds
        client.read_timeout = 5.seconds
        begin
          resp = client.get(uri.request_target, headers)
          return unless resp.success?
          JSON.parse(resp.body)
        ensure
          client.close
        end
      rescue ex
        Log.warn { "platform name query HTTP failed (#{ex.class.name})" }
        nil
      end
    end
  end
end
