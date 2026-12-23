# 扫码落地后的连接探测（M8.7-WP4 #823；提案 §3.3、§4）。
#
# 探测结果只写回执，不写配置；失败一律转成 verified=false（回执由落地服务
# 拼成「已保存、连接未验证」），不把失败包成成功。真实实现走网络，spec
# 通过注入替身 `Prober` 验证回执路径，不必联网。
require "http"
require "http/web_socket"
require "json"
require "uri"
require "random/secure"
require "../config/schema"
require "../../channels/qqbot/gateway"
require "../../channels/telegram/bot_api"
require "./state"

module Sebas
  module Platform
    module Onboarding
      record ProbeResult, verified : Bool, message : String do
        def self.ok(message : String = "探测通过") : ProbeResult
          new(true, message)
        end

        def self.failed(message : String) : ProbeResult
          new(false, message)
        end
      end

      # 渠道探测契约（飞书 tenant_access_token / 企微 aibot 长连接握手）。
      abstract class Prober
        abstract def probe(channel : String, platform : String?,
                           credentials : Hash(String, String)) : ProbeResult
      end

      class NetworkProber < Prober
        FEISHU_OPEN = "https://open.feishu.cn"
        LARK_OPEN   = "https://open.larksuite.com"
        # 官方路径带 /open-apis 前缀（2026-12-18 真机实证：无前缀恒 404，
        # 假凭据打正确路径回 200 + code=10003 invalid param）。
        TOKEN_PATH      = "/open-apis/auth/v3/tenant_access_token/internal"
        WECOM_AIBOT_WS  = "wss://openws.work.weixin.qq.com"
        CONNECT_TIMEOUT = 5.seconds
        READ_TIMEOUT    = 10.seconds

        # 钉钉探测与 QQ 探测的 transport 可注入，其余渠道保持既有直连实现；
        # 缺省构造与既有调用完全兼容。
        def initialize(@dingtalk_probe : DingtalkProbe = DingtalkProbe.new,
                       @qqbot_transport : ::Sebas::Channels::Qqbot::Transport::ApiTransport = ::Sebas::Channels::Qqbot::Transport::HttpApiTransport.new)
        end

        def probe(channel : String, platform : String?,
                  credentials : Hash(String, String)) : ProbeResult
          case channel
          when "lark"     then probe_lark(platform, credentials)
          when "wecom"    then probe_wecom(credentials)
          when "weixin"   then probe_weixin(platform, credentials)
          when "telegram" then probe_telegram(credentials)
          when "qqbot"    then probe_qqbot(credentials)
          when "dingtalk" then @dingtalk_probe.probe(credentials)
          else                 ProbeResult.failed("#{channel} 不支持连接探测")
          end
        end

        # 飞书：用 app_id/app_secret 换 tenant_access_token；失败不回显秘密。
        private def probe_lark(platform : String?,
                               credentials : Hash(String, String)) : ProbeResult
          app_id = credentials["app_id"]?.to_s
          app_secret = credentials["app_secret"]?.to_s
          if app_id.empty? || app_secret.empty?
            return ProbeResult.failed("缺少 app_id 或 app_secret，未做连接验证")
          end
          base = platform == "larksuite.com" ? LARK_OPEN : FEISHU_OPEN
          client = HTTP::Client.new(URI.parse(base))
          client.connect_timeout = CONNECT_TIMEOUT
          client.read_timeout = READ_TIMEOUT
          begin
            resp = client.post(TOKEN_PATH,
              headers: HTTP::Headers{"Content-Type" => "application/json"},
              body: {app_id: app_id, app_secret: app_secret}.to_json)
            unless resp.success?
              return ProbeResult.failed("飞书 tenant_access_token 端点 http #{resp.status_code}")
            end
            body = JSON.parse(resp.body)
            code = body["code"]?.try(&.as_i?) || 0
            unless code.zero?
              return ProbeResult.failed("飞书 tenant_access_token 校验失败（code=#{code}）")
            end
            ProbeResult.ok("飞书 tenant_access_token 校验通过")
          ensure
            client.close
          end
        rescue ex
          ProbeResult.failed("飞书连接探测失败：#{ex.message}")
        end

        # 企微：WSS 建连 + aibot_subscribe 握手，等对应 req_id 的 ack 帧。
        # 微信 iLink：getconfig 只读握手（M10.2-WP3 #877，契约 §5.3）。
        # 尚未真机验证（M10.2-WP9）——失败按「已保存、连接未验证」回执，
        # 不回显 token。base 主机取 platform（Provider confirmed.baseurl），
        # 缺省官方主机。
        private def probe_weixin(platform : String?,
                                 credentials : Hash(String, String)) : ProbeResult
          token = credentials["bot_token"]?.to_s
          if token.empty?
            return ProbeResult.failed("缺少 bot_token，未做连接验证")
          end
          host = platform.presence || ::Sebas::Platform::Config::WEIXIN_DEFAULT_API_BASE.sub("https://", "")
          unless ::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS.includes?(host)
            return ProbeResult.failed("api_base_url 主机不在白名单，未做连接验证")
          end
          client = HTTP::Client.new(host, tls: true)
          client.read_timeout = READ_TIMEOUT
          resp = client.post("/ilink/bot/getconfig",
            headers: HTTP::Headers{"Content-Type"  => "application/json",
                                   "Authorization" => "Bearer #{token}"},
            body: ({} of String => String).to_json)
          if resp.status.success?
            ProbeResult.ok
          else
            ProbeResult.failed("getconfig HTTP #{resp.status}")
          end
        rescue ex
          ProbeResult.failed("微信连接探测失败：#{ex.message}")
        end

        # QQ 探测（M10.2-WP8 #882，契约 §6.3）：appId/appSecret 换
        # access_token 再 GET /gateway 换官方 WSS URL——两步都过才算连接
        # 验证通过（只换到 token 不验证 gateway 主机白名单）。
        private def probe_qqbot(credentials : Hash(String, String)) : ProbeResult
          app_id = credentials["app_id"]?
          app_secret = credentials["app_secret"]?
          if app_id.nil? || app_id.strip.empty? || app_secret.nil? || app_secret.strip.empty?
            return ProbeResult.new(false, "app_id/app_secret 缺失")
          end
          base = ::Sebas::Platform::Config::QQBOT_DEFAULT_API_BASE
          token_result = @qqbot_transport.post_json(base + "/app/getAppAccessToken",
            {"appId" => ::JSON::Any.new(app_id), "clientSecret" => ::JSON::Any.new(app_secret)},
            nil, 10)
          unless ok_status?(token_result.status)
            return ProbeResult.new(false, "getAppAccessToken HTTP #{token_result.status}")
          end
          token = parse_qqbot_token(token_result.body)
          return ProbeResult.new(false, "getAppAccessToken 响应无 token 字段") if token.nil? || token.empty?
          verify_qqbot_gateway(token)
        rescue ex
          ProbeResult.new(false, "qqbot 探测失败：#{ex.message}")
        end

        private def parse_qqbot_token(body : String) : String?
          parsed = ::JSON.parse(body)
          parsed.dig?("token").try(&.as_s?) || parsed.dig?("access_token").try(&.as_s?) ||
            parsed.dig?("data", "token").try(&.as_s?)
        rescue
          nil
        end

        private def verify_qqbot_gateway(token : String) : ProbeResult
          base = ::Sebas::Platform::Config::QQBOT_DEFAULT_API_BASE
          gateway_result = @qqbot_transport.get_json(base + "/gateway", token, 10)
          unless ok_status?(gateway_result.status)
            return ProbeResult.new(false, "gateway HTTP #{gateway_result.status}")
          end
          gateway = ::JSON.parse(gateway_result.body)
          url = gateway["url"]?.try(&.as_s?).presence
          return ProbeResult.new(false, "gateway 响应缺少 url") if url.nil?
          return ProbeResult.new(false, "gateway 返回的 WSS 主机不在白名单") unless qqbot_wss_url?(url)
          ProbeResult.ok("QQ gateway 端点与 WSS 主机校验通过")
        rescue ex : ::JSON::ParseException
          ProbeResult.new(false, "gateway 响应不是合法 JSON（#{ex.message}）")
        end

        private def qqbot_wss_url?(url : String) : Bool
          uri = ::URI.parse(url)
          uri.scheme == "wss" &&
            ::Sebas::Platform::Config::QQBOT_ALLOWED_WSS_HOSTS.includes?(uri.host || "")
        rescue ::URI::Error
          false
        end

        private def ok_status?(status : Int32) : Bool
          status >= 200 && status < 300
        end

        # Telegram 探测（M10.2-WP7 #881，卡面「Telegram 探测只用 getMe」）：
        # token 有效（getMe ok）即连接验证通过；失败回执「已保存、连接未验证」。
        private def probe_telegram(credentials : Hash(String, String)) : ProbeResult
          token = credentials["bot_token"]?
          return ProbeResult.new(false, "bot_token 缺失") if token.nil? || token.strip.empty?
          api = ::Sebas::Channels::Telegram::BotApi.new(token, nil, poll_timeout: 10)
          api.me ? ProbeResult.ok : ProbeResult.new(false, "getMe 失败：token 无效或网络不可达")
        rescue ex : ::Sebas::Channels::Telegram::BotApiError
          ProbeResult.new(false, "getMe 失败：#{ex.message}")
        end

        private def probe_wecom(credentials : Hash(String, String)) : ProbeResult
          bot_id = (credentials["bot_id"]? || credentials["corpid"]?).to_s
          secret = credentials["aibot_secret"]?.to_s
          if bot_id.empty? || secret.empty?
            return ProbeResult.failed("缺少 bot_id 或 aibot_secret，未做连接验证")
          end
          req_id = "sebas_probe_#{Random::Secure.hex(6)}"
          ack = Channel(Int32).new(1)
          socket = HTTP::WebSocket.new(WECOM_AIBOT_WS)
          socket.on_message { |raw| route_wecom_ack(raw, req_id, ack) }
          spawn(name: "sebas-wecom-probe-reader") { run_socket_quietly(socket) }
          subscribe_and_wait(socket, req_id, bot_id, secret, ack)
        rescue ex
          ProbeResult.failed("企微连接探测失败：#{ex.message}")
        end

        private def route_wecom_ack(raw : String, req_id : String, ack : Channel(Int32)) : Nil
          parsed = JSON.parse(raw)
          if parsed["headers"]?.try(&.["req_id"]?).try(&.as_s?) == req_id
            ack.send(parsed["errcode"]?.try(&.as_i?) || 0) rescue nil
          end
        rescue JSON::ParseException
        end

        private def run_socket_quietly(socket : HTTP::WebSocket) : Nil
          socket.run
        rescue
        end

        private def subscribe_and_wait(socket : HTTP::WebSocket, req_id : String,
                                       bot_id : String, secret : String,
                                       ack : Channel(Int32)) : ProbeResult
          frame = wecom_subscribe_frame(req_id, bot_id, secret)
          socket.send(frame)
          code = select
          when value = ack.receive
            value
          when timeout(CONNECT_TIMEOUT)
            -1
          end
          if code.zero?
            ProbeResult.ok("企微 aibot 长连接握手通过")
          elsif code.negative?
            ProbeResult.failed("企微 aibot 握手超时")
          else
            ProbeResult.failed("企微 aibot 握手被拒绝（errcode=#{code}）")
          end
        ensure
          socket.close rescue nil
        end

        private def wecom_subscribe_frame(req_id : String, bot_id : String, secret : String) : String
          JSON.build do |json|
            json.object do
              json.field "cmd", "aibot_subscribe"
              json.field "headers" do
                json.object { json.field "req_id", req_id }
              end
              json.field "body" do
                json.object do
                  json.field "bot_id", bot_id
                  json.field "secret", secret
                end
              end
            end
          end
        end
      end

      # 钉钉探测单次 HTTP 往返结果（M10.3-WP1 #887）。
      record DingtalkProbeReply, status : Int32, body : String

      # 钉钉 token → users/me → connections/open 的可注入传输口；spec 用录制
      # 替身验证三步顺序与请求形状，生产实现只连接固定 api.dingtalk.com。
      abstract class DingtalkProbeTransport
        abstract def post(url : String, body : Hash(String, JSON::Any),
                          headers : HTTP::Headers) : DingtalkProbeReply

        abstract def get(url : String, headers : HTTP::Headers) : DingtalkProbeReply
      end

      class DingtalkProbeHttpTransport < DingtalkProbeTransport
        def initialize(@timeout_s : Int32 = 10)
        end

        def post(url : String, body : Hash(String, JSON::Any),
                 headers : HTTP::Headers) : DingtalkProbeReply
          request("POST", url, body, headers)
        end

        def get(url : String, headers : HTTP::Headers) : DingtalkProbeReply
          request("GET", url, nil, headers)
        end

        private def request(method : String, url : String,
                            body : Hash(String, JSON::Any)?,
                            headers : HTTP::Headers) : DingtalkProbeReply
          uri = URI.parse(url)
          client = HTTP::Client.new(uri)
          client.connect_timeout = @timeout_s.seconds
          client.read_timeout = @timeout_s.seconds
          begin
            if method == "GET"
              resp = client.get(uri.request_target, headers: headers)
            else
              post_headers = HTTP::Headers.new
              headers.each do |key, values|
                values.each { |value| post_headers.add(key, value) }
              end
              post_headers["Content-Type"] = "application/json"
              resp = client.post(uri.request_target, headers: post_headers,
                body: (body || {} of String => JSON::Any).to_json)
            end
            DingtalkProbeReply.new(resp.status_code, resp.body)
          ensure
            client.close
          end
        end
      end

      # 钉钉连接探测：POST accessToken → GET users/me → 一次 Stream
      # connections/open 握手。只验证握手响应含 endpoint/ticket，不建立长期
      # WebSocket，不做重连；任一步失败即 Unverified，不视为连接可用。
      class DingtalkProbe
        API_BASE              = "https://api.dingtalk.com"
        TOKEN_PATH            = "/v1.0/oauth2/accessToken"
        ME_PATH               = "/v1.0/contact/users/me"
        CONNECTIONS_OPEN_PATH = "/v1.0/gateway/connections/open"
        STREAM_TOPIC          = "/v1.0/im/bot/messages/get"

        class ProbeFailure < Error
        end

        def initialize(@transport : DingtalkProbeTransport = DingtalkProbeHttpTransport.new)
        end

        def probe(credentials : Hash(String, String)) : ProbeResult
          client_id = credentials["client_id"]?.to_s.strip
          client_secret = credentials["client_secret"]?.to_s.strip
          if client_id.empty? || client_secret.empty?
            return ProbeResult.failed("缺少 client_id 或 client_secret，未做连接验证")
          end

          token = fetch_token(client_id, client_secret)
          verify_user(token)
          handshake(client_id, client_secret)
          ProbeResult.ok("钉钉 token、users/me 与 Stream 握手探测通过")
        rescue ex : ProbeFailure
          ProbeResult.failed(ex.message.to_s)
        rescue ex
          # 不回显异常正文或响应体：它们可能含 token/secret。
          ProbeResult.failed("钉钉连接探测失败（#{ex.class.name}）")
        end

        private def fetch_token(client_id : String, client_secret : String) : String
          token_reply = @transport.post(API_BASE + TOKEN_PATH, {
            "appKey"    => JSON::Any.new(client_id),
            "appSecret" => JSON::Any.new(client_secret),
          } of String => JSON::Any, HTTP::Headers.new)
          unless success_status?(token_reply.status)
            fail!("钉钉 accessToken 端点 HTTP #{token_reply.status}")
          end
          token_body = parse_object!(token_reply.body, "钉钉 accessToken 响应不是合法 JSON 对象")
          token = token_body["accessToken"]?.try(&.as_s?).presence
          fail!("钉钉 accessToken 响应缺少 accessToken") if token.nil?
          token
        end

        private def verify_user(token : String) : Nil
          me_reply = @transport.get(API_BASE + ME_PATH,
            HTTP::Headers{"x-acs-dingtalk-access-token" => token})
          unless success_status?(me_reply.status)
            fail!("钉钉 users/me 端点 HTTP #{me_reply.status}")
          end
          parse_object!(me_reply.body, "钉钉 users/me 响应不是合法 JSON 对象")
        end

        private def handshake(client_id : String, client_secret : String) : Nil
          open_reply = @transport.post(API_BASE + CONNECTIONS_OPEN_PATH, {
            "clientId"      => JSON::Any.new(client_id),
            "clientSecret"  => JSON::Any.new(client_secret),
            "subscriptions" => JSON::Any.new([
              JSON::Any.new({
                "topic" => JSON::Any.new(STREAM_TOPIC),
                "type"  => JSON::Any.new("CALLBACK"),
              } of String => JSON::Any),
            ]),
          } of String => JSON::Any, HTTP::Headers.new)
          unless success_status?(open_reply.status)
            fail!("钉钉 connections/open 端点 HTTP #{open_reply.status}")
          end
          open_body = parse_object!(open_reply.body, "钉钉 connections/open 响应不是合法 JSON 对象")
          endpoint = open_body["endpoint"]?.try(&.as_s?).presence
          ticket = open_body["ticket"]?.try(&.as_s?).presence
          fail!("钉钉 connections/open 响应缺少 endpoint/ticket") if endpoint.nil? || ticket.nil?
        end

        private def success_status?(status : Int32) : Bool
          status >= 200 && status < 300
        end

        private def parse_object!(raw : String, message : String) : JSON::Any
          parsed = JSON.parse(raw)
          fail!(message) unless parsed.as_h?
          parsed
        rescue
          fail!(message)
        end

        private def fail!(message : String) : NoReturn
          raise ProbeFailure.new(message)
        end
      end
    end
  end
end
