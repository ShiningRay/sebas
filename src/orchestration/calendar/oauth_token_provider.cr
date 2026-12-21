require "json"
require "uri"
require "../../log"
require "./adapter"
require "./http_transport"

# OAuth refresh_token 刷新器（RFC 6749 §6）：给 Google / Microsoft 适配器的
# token_provider 用——适配器只认 `-> String`（access token），刷新与缓存收在这里。
#
# 失败语义（对齐 calendar-adapter-contract.md §6 四失败态）：
# - 400 / 401 / 403：refresh_token 被撤销、过期或客户端凭据不符 → AuthRevokedError，
#   引擎据此把集合标 revoked 并进入 auth 退避（#524），不会拿坏凭据反复打 provider；
# - 其余非 2xx、网络/TLS、响应缺 access_token：UnknownSyncError（fail-closed，不缓存）。
# - CWE-319：token_url 仅允许 https 或回环 http（录制回放桩用），禁止明文发 client_secret。
module Sebas
  module Orchestration
    module Calendar
      class OAuthRefreshTokenProvider
        DEFAULT_TOKEN_LIFETIME_SECONDS = 3600
        EXPIRY_SKEW                    =   60
        MAX_ERROR_LENGTH               =  200

        Log = ::Sebas::Log.for("orchestration.calendar.oauth")

        getter token_url : String
        getter refresh_count : Int32 = 0

        @access_token : String?
        @expires_at : Time?
        @mutex : Mutex

        def initialize(@token_url : String,
                       @client_id : String, @client_secret : String, @refresh_token : String,
                       @scope : String? = nil,
                       @transport : HttpTransport = LiveHttpTransport.new,
                       @clock : -> Time = -> { Time.utc },
                       @skew : Time::Span = EXPIRY_SKEW.seconds)
          validate_token_url!(@token_url)
          @mutex = Mutex.new
        end

        # 适配器的 token_provider 入口：缓存未过期直接返回，否则刷新（同进程串行，不并发打端点）
        def token : String
          @mutex.synchronize do
            cached = @access_token
            exp = @expires_at
            if cached && exp && @clock.call < exp
              cached
            else
              refresh!
            end
          end
        end

        private def refresh! : String
          body = ::URI::Params.build do |form|
            form.add "grant_type", "refresh_token"
            form.add "refresh_token", @refresh_token
            form.add "client_id", @client_id
            form.add "client_secret", @client_secret
            scope = @scope
            form.add "scope", scope unless scope.nil? || scope.empty?
          end
          resp = @transport.request("POST", @token_url, REQUEST_HEADERS, body)
          if resp.status_code == 400 || resp.status_code == 401 || resp.status_code == 403
            raise AuthRevokedError.new(
              "OAuth refresh 被拒（HTTP #{resp.status_code} #{error_code(resp.body)}）：" \
              "refresh_token 可能已撤销或过期，client 凭据可能不符")
          end
          unless (200..299).includes?(resp.status_code)
            raise UnknownSyncError.new(
              "OAuth refresh 失败（HTTP #{resp.status_code} #{error_code(resp.body)}）", "token_refresh_failed")
          end
          access_token, lifetime = parse_token_response(resp.body)
          @access_token = access_token
          @expires_at = @clock.call + lifetime.seconds
          @refresh_count += 1
          Log.info { "oauth refresh completed (lifetime=#{lifetime}s)" }
          access_token
        rescue ex : SyncError
          raise ex
        rescue ex : ::IO::Error | ::Socket::Error | ::OpenSSL::SSL::Error
          raise UnknownSyncError.new("OAuth refresh 网络/TLS 失败：#{ex.message}", "network_error")
        end

        REQUEST_HEADERS = {
          "Content-Type"  => "application/x-www-form-urlencoded",
          "Accept"        => "application/json",
          "Cache-Control" => "no-store",
        } of String => String

        # 返回 [access_token, 有效秒数]；expires_in 缺省按 1 小时，扣除时钟偏移后不短于 1 秒
        private def parse_token_response(body : String) : {String, Int32}
          node = ::JSON.parse(body)
          token = node.as_h?.try(&.["access_token"]?).try(&.as_s?)
          raise UnknownSyncError.new("OAuth refresh 响应缺少 access_token", "invalid_token_response") if token.nil? || token.empty?
          if token.includes?('\n') || token.includes?('\r')
            raise UnknownSyncError.new("OAuth refresh 响应的 access_token 含控制字符", "invalid_token_response")
          end
          lifetime = node.as_h?.try(&.["expires_in"]?).try(&.as_i?) || DEFAULT_TOKEN_LIFETIME_SECONDS
          skew = @skew.total_seconds.to_i
          {token, Math.max(lifetime - skew, 1)}
        rescue ex : ::JSON::ParseException
          raise UnknownSyncError.new("OAuth refresh 响应不是合法 JSON：#{ex.message}", "invalid_token_response")
        end

        # 只取 error 码与截断后的描述——响应里不会有凭据，但也不原样透传整段正文
        private def error_code(body : String) : String
          node = ::JSON.parse(body)
          code = node.as_h?.try(&.["error"]?).try(&.as_s?) || "-"
          detail = node.as_h?.try(&.["error_description"]?).try(&.as_s?)
          text = detail ? "#{code}: #{detail}" : code
          text.size > MAX_ERROR_LENGTH ? "#{text[0, MAX_ERROR_LENGTH]}…" : text
        rescue ::JSON::ParseException
          "unparseable error body"
        end

        private def validate_token_url!(url : String) : Nil
          raise ArgumentError.new("OAuth token_url 不能为空") if url.strip.empty?
          uri = ::URI.parse(url)
          raise ArgumentError.new("OAuth token_url 格式非法") if uri.host.nil? || uri.host.to_s.empty?
          if uri.user || uri.password
            raise ArgumentError.new("OAuth token_url 不得内嵌 userinfo（#{uri.host}）")
          end
          return if uri.scheme == "https"
          if uri.scheme == "http" && LOOPBACK_HOSTS.includes?(uri.host.to_s.downcase)
            return
          end
          raise ArgumentError.new(
            "OAuth token_url 仅允许 https 或回环 http（收到 scheme=#{uri.scheme}），禁止明文发送 client_secret")
        rescue ex : ::URI::Error | ArgumentError
          raise ArgumentError.new(ex.message.to_s)
        end

        LOOPBACK_HOSTS = {"localhost", "127.0.0.1", "::1", "[::1]"}
      end
    end
  end
end
