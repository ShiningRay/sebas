require "json"
require "http/client"
require "../platform/config/reload"
require "../platform/config/schema"
require "../platform/store/store"

# 平台名称查询与缓存（M11-WP4 #930，契约 external-conversation-session-model.md
# §4.6）：群名只用于管理面展示；用户显示名同时供管理面展示与 LLM 来源标记
# 的 sender_name 字段（后者由 Agents::TranscriptMessages.enrich 按需补齐，
# 未命中仍是 ID 回退 + 后台刷新，不阻塞读路径）。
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
        # 未配置或没有可用查询凭据的渠道账号不必起后台刷新（也避免测试环境
        # 无账号时产生无意义的后台任务）。注入 fetcher 时不受此限。
        return if @@fetcher.nil? && !PlatformFetcher.queryable?(channel, account_id)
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

    # 平台查询器：只实现接口明确的渠道（Lark / Slack / Telegram / 企业微信应用
    # 回调）；其余渠道取不到名称时返回 nil，调用方回退 ID（未实测的渠道不宣称
    # 可用；Telegram / 钉钉入站本身随消息带显示名，不依赖此查询）。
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

      # 该渠道账号是否有可执行的名称查询（缺凭据/未支持渠道返回 false，免得
      # 每次未命中都起一个注定失败的后台任务并写退避标记）。
      def queryable?(channel : String, account_id : String) : Bool
        account = account_for(channel, account_id)
        return false unless account
        case channel
        when "lark"
          lark_account = account.as?(::Sebas::Platform::Config::LarkAccount)
          !!(lark_account && lark_account.credentials["app_id"]?.try(&.strip.presence) &&
            lark_account.credentials["app_secret"]?.try(&.strip.presence))
        when "slack"
          slack_account = account.as?(::Sebas::Platform::Config::SlackAccount)
          !!(slack_account && slack_account.credentials["bot_token"]?.try(&.strip.presence))
        when "telegram"
          telegram_account = account.as?(::Sebas::Platform::Config::TelegramAccount)
          !!(telegram_account && telegram_account.effective_bot_token)
        when "wecom"
          wecom_account = account.as?(::Sebas::Platform::Config::WecomAccount)
          !!(wecom_account && wecom_queryable?(wecom_account))
        else
          false
        end
      end

      def fetch(channel : String, account_id : String, kind : String, id : String) : String?
        account = account_for(channel, account_id)
        return unless account
        case channel
        when "lark"     then lark(account, kind, id)
        when "slack"    then slack(account, kind, id)
        when "telegram" then telegram(account, kind, id)
        when "wecom"    then wecom(account, kind, id)
        end
      rescue ex
        Log.warn { "platform name query failed (#{channel}/#{account_id}, #{ex.class.name})" }
        nil
      end

      # 企业微信仅应用回调模式有 corpid + secret 可查通讯录成员名；aibot 长连接
      # 无应用 secret（且入站帧不含昵称），不宣称可查。
      private def wecom_queryable?(account : ::Sebas::Platform::Config::WecomAccount) : Bool
        !!(account.mode == "app-callback" &&
          account.credentials["corpid"]?.try(&.strip.presence) &&
          account.credentials["secret"]?.try(&.strip.presence))
      end

      private def wecom(account : ::Sebas::Platform::Config::AccountBase, kind : String, id : String) : String?
        return unless kind == NameLookup::USER
        wecom_account = account.as?(::Sebas::Platform::Config::WecomAccount)
        return unless wecom_account && wecom_queryable?(wecom_account)
        corpid = wecom_account.credentials["corpid"]?.try(&.strip)
        secret = wecom_account.credentials["secret"]?.try(&.strip)
        return if corpid.nil? || secret.nil? || corpid.empty? || secret.empty?
        base = (wecom_account.api_base_url.try(&.strip.rstrip('/')) || "https://qyapi.weixin.qq.com")
        token = wecom_token(base, corpid, secret)
        return unless token
        wecom_user(base, token, id)
      end

      private def wecom_token(base : String, corpid : String, secret : String) : String?
        body = get_json("#{base}/cgi-bin/gettoken?corpid=#{URI.encode_www_form(corpid)}&corpsecret=#{URI.encode_www_form(secret)}")
        return if body.nil? || body["errcode"]?.try(&.as_i?) != 0
        token = body["access_token"]?.try(&.as_s?)
        return if token.nil? || token.empty?
        token
      end

      private def wecom_user(base : String, token : String, id : String) : String?
        body = get_json("#{base}/cgi-bin/user/get?access_token=#{URI.encode_www_form(token)}&userid=#{URI.encode_www_form(id)}")
        return if body.nil? || body["errcode"]?.try(&.as_i?) != 0
        body["name"]?.try(&.as_s?)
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
