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

        def probe(channel : String, platform : String?,
                  credentials : Hash(String, String)) : ProbeResult
          case channel
          when "lark"     then probe_lark(platform, credentials)
          when "wecom"    then probe_wecom(credentials)
          when "weixin"   then probe_weixin(platform, credentials)
          when "telegram" then probe_telegram(credentials)
          when "qqbot"    then probe_qqbot(credentials)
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
          transport = ::Sebas::Channels::Qqbot::Transport::HttpApiTransport.new
          base = ::Sebas::Platform::Config::QQBOT_DEFAULT_API_BASE
          token_result = transport.post_json(base + "/app/getAppAccessToken",
            {"appId" => ::JSON::Any.new(app_id), "clientSecret" => ::JSON::Any.new(app_secret)},
            nil, 10)
          unless token_result.status.to_s.starts_with?("2")
            return ProbeResult.new(false, "getAppAccessToken HTTP #{token_result.status}")
          end
          parsed = ::JSON.parse(token_result.body)
          token = parsed.dig?("token").try(&.as_s?) || parsed.dig?("access_token").try(&.as_s?) ||
                  parsed.dig?("data", "token").try(&.as_s?)
          return ProbeResult.new(false, "getAppAccessToken 响应无 token 字段") if token.nil? || token.empty?
          gateway_result = transport.post_json(base + "/gateway", {} of String => ::JSON::Any, token, 10)
          unless gateway_result.status.to_s.starts_with?("2")
            return ProbeResult.new(false, "gateway HTTP #{gateway_result.status}")
          end
          ProbeResult.ok
        rescue ex
          ProbeResult.new(false, "qqbot 探测失败：#{ex.message}")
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
    end
  end
end
