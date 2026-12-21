# TokenProvider 统一抽象（M0-WP4 骨架，M1-WP3 全量：design.md §5.3）。
# 三渠道 token 生命周期同构：缓存 + 临期提前刷新 + 失效重取。
# email 应用专用密码路线无 token 流——StaticTokenProvider 占位。
# M8.8-WP2 #847：`snapshot` 只读内省（不触发刷新），刷新成功/失败喂账号事件环。
require "http/client"
require "json"
require "uri"

require "./account_events"

module Sebas
  module Channels
    module Common
      record Token, value : String, expires_at : Time do
        def expired?(buffer : Time::Span = 30.minutes) : Bool
          Time.utc >= expires_at - buffer
        end
      end

      # token 只读快照（accounts.status 契约 §4.1）：
      # state ∈ valid / expiring / expired / unknown / not_applicable。
      # expires_at 仅缓存型 provider 可知时给出；静态凭据为 nil。
      record TokenSnapshot, state : String, expires_at : Time?

      abstract class TokenProvider
        # 返回有效 token：缓存命中直返；临期（剩余<30min）提前刷新
        abstract def token : Token

        # 上游报失效（401/错误码）时标记失效，下次 token 重取
        abstract def invalidate : Nil

        # 只读快照：读当前缓存状态，不触发刷新、不消耗任何配额。
        # 缺省 unknown（子类按各自语义覆盖）。
        def snapshot : TokenSnapshot
          TokenSnapshot.new("unknown", nil)
        end
      end

      # 静态 token（email 应用专用密码；永不过期）
      class StaticTokenProvider < TokenProvider
        def initialize(@secret : String)
        end

        def token : Token
          Token.new(@secret, Time.utc + 3650.days)
        end

        def invalidate : Nil
          # 静态凭据无可刷新语义；换 secret 走配置热更新（M1-WP8）
        end

        def snapshot : TokenSnapshot
          # 无 token 刷新流的渠道（契约 §4.1）：不报 3650 天假到期。
          TokenSnapshot.new("not_applicable", nil)
        end
      end

      # 通用缓存型 provider：fetch 回调由渠道子类注入（M1-WP3 企微/飞书）
      class CachedTokenProvider < TokenProvider
        @cached : Token?
        @mutex = Mutex.new

        def initialize(@refresh_buffer : Time::Span = 30.minutes, &@fetch : -> Token)
        end

        def token : Token
          @mutex.synchronize do
            cached = @cached
            return cached if cached && !cached.expired?(@refresh_buffer)
            begin
              token = @fetch.call
            rescue ex
              record_event(false, ex)
              raise ex
            end
            record_event(true, nil)
            @cached = token
          end
        end

        def invalidate : Nil
          @mutex.synchronize { @cached = nil }
        end

        def snapshot : TokenSnapshot
          @mutex.synchronize do
            cached = @cached
            # 从不读取缓存之外的状态，不触发 fetch（查询无副作用口径）。
            return TokenSnapshot.new("unknown", nil) if cached.nil?
            if Time.utc >= cached.expires_at
              TokenSnapshot.new("expired", cached.expires_at)
            elsif cached.expired?(@refresh_buffer)
              TokenSnapshot.new("expiring", cached.expires_at)
            else
              TokenSnapshot.new("valid", cached.expires_at)
            end
          end
        end

        # 绑定账号身份：设置后刷新成功/失败喂账号事件环（operation=token_refresh）。
        # 由装配点（gateway）注入；未绑定则不喂环。
        def observes(channel_type : String, account_id : String) : Nil
          @observes = {channel_type, account_id}
        end

        private def record_event(ok : Bool, ex : ::Exception?) : Nil
          identity = @observes
          return unless identity
          # 摘要只留异常类短名（如 TokenFetchError）：异常文本可能含上游细节。
          message = ex ? ex.class.name.split("::").last : nil
          ACCOUNT_EVENTS.record(identity[0], identity[1], "token_refresh", ok, message)
        end
      end

      # 企微 gettoken（§5.3）：expires_in 7200s；有效期内重复获取返回相同 token
      class WecomTokenProvider < CachedTokenProvider
        def initialize(corpid : String, secret : String, base_url : String = "https://qyapi.weixin.qq.com")
          super(30.minutes) do
            resp = HTTP::Client.post("#{base_url}/cgi-bin/gettoken?corpid=#{URI.encode_www_form(corpid)}&secret=#{URI.encode_www_form(secret)}")
            # 非 2xx 先 typed 报错：错误页 body 非 JSON，直接 parse 会抛裸
            # JSON::ParseException（2026-12-18 lark 旧路径 404 body "404 page
            # not found" 真机实证）；带状态码便于诊断，不回显秘密。
            raise TokenFetchError.new("wecom gettoken endpoint http #{resp.status_code}") unless resp.success?
            body = JSON.parse(resp.body)
            errcode = body["errcode"]?.try(&.as_i?) || 0
            raise TokenFetchError.new("wecom gettoken errcode=#{errcode} errmsg=#{body["errmsg"]?}") unless errcode.zero?
            expires = body["expires_in"]?.try(&.as_i?) || 7200
            Token.new(body["access_token"].as_s, Time.utc + expires.seconds)
          end
        end
      end

      # 飞书 tenant_access_token（§5.3）：最长 2h 以 expires_in 为准；Header 预留 4KB（§15.2.19）
      class LarkTokenProvider < CachedTokenProvider
        def initialize(app_id : String, app_secret : String, base_url : String = "https://open.feishu.cn")
          super(30.minutes) do
            resp = HTTP::Client.post("#{base_url}/open-apis/auth/v3/tenant_access_token/internal",
              headers: HTTP::Headers{"Content-Type" => "application/json"},
              body: {app_id: app_id, app_secret: app_secret}.to_json)
            # 同上：非 2xx 先 typed 报错再 parse（旧路径 404 body 真机实证）。
            raise TokenFetchError.new("lark tenant_access_token endpoint http #{resp.status_code}") unless resp.success?
            body = JSON.parse(resp.body)
            code = body["code"]?.try(&.as_i?) || 0
            raise TokenFetchError.new("lark tenant_access_token code=#{code} msg=#{body["msg"]?}") unless code.zero?
            expires = body["expire"]?.try(&.as_i?) || 7200
            Token.new(body["tenant_access_token"].as_s, Time.utc + expires.seconds)
          end
        end
      end

      # 钉钉企业内部应用 accessToken（M10.3-WP2 #888；契约 §6）：
      # POST /v1.0/oauth2/accessToken，body {appKey, appSecret}，响应
      # {accessToken, expireIn}。默认只访问固定官方主机；base_url 仅供测试
      # 指向本机替身（与 Wecom/Lark provider 同口径）。错误只带状态码/短原因，
      # 不把凭据或响应体写进异常。
      class DingtalkTokenProvider < CachedTokenProvider
        def initialize(client_id : String, client_secret : String,
                       base_url : String = "https://api.dingtalk.com")
          super(30.minutes) do
            url = "#{base_url.rstrip('/')}/v1.0/oauth2/accessToken"
            resp = HTTP::Client.post(url,
              headers: HTTP::Headers{"Content-Type" => "application/json"},
              body: {"appKey" => client_id, "appSecret" => client_secret}.to_json)
            raise TokenFetchError.new("dingtalk accessToken endpoint http #{resp.status_code}") unless resp.success?
            body = begin
              JSON.parse(resp.body)
            rescue
              raise TokenFetchError.new("dingtalk accessToken response invalid JSON")
            end
            value = body["accessToken"]?.try(&.as_s?).presence
            raise TokenFetchError.new("dingtalk accessToken response missing accessToken") if value.nil?
            expires = body["expireIn"]?.try(&.as_i?) || 7200
            Token.new(value, Time.utc + expires.seconds)
          end
        end
      end

      class TokenFetchError < ::Exception; end
    end
  end
end
