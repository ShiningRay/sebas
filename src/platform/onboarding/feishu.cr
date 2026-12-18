# 飞书设备授权适配器（M8.7-WP2 #821）。
# 协议见 docs/design/research/im-qr-bot-onboarding.md §1 与提案 §3.2：
#
#   POST {accounts}/oauth/v1/app/registration
#     action=init  → supported_auth_methods
#     action=begin → device_code / verification_uri_complete / interval / expires_in
#     action=poll  → authorization_pending / slow_down / access_denied / expired_token
#                    （RFC 8628：轮询态以非 2xx + error body 表达，2026-12-18 真机
#                    实证 pending → HTTP 400 + {"error":...,"code":20094}）
#                    成功回 client_id / client_secret / user_info.open_id / tenant_brand
#
# 硬约束（提案 §3.2 与 WBS §4）：
# - 端点白名单写死，只允许 accounts.feishu.cn 与 accounts.larksuite.com；
# - 不放宽成用户可配 base URL，自建反代走账号的 `api_base_url`，与本流程无关；
# - device code 与 client_secret 不进日志、不进回执。
require "http"
require "json"
require "base64"
require "compress/gzip"
require "uri"
require "./provider"

module Sebas
  module Platform
    module Onboarding
      module Feishu
        # 端点白名单：两个账号体系各自独立，互不回退。
        FEISHU_ACCOUNTS = "https://accounts.feishu.cn"
        LARK_ACCOUNTS   = "https://accounts.larksuite.com"

        ALLOWED_HOSTS = {"accounts.feishu.cn", "accounts.larksuite.com"}

        REGISTRATION_PATH = "/oauth/v1/app/registration"

        # 调用方标识：平台侧按此区分接入方。
        SOURCE = "sebas"

        # 扫码页只允许新建，避免误改已有应用（提案 §3.2）。
        CREATE_ONLY = "true"

        # `addons` 预置的权限与订阅项：只列 `src/channels/lark/` 现用能力——
        # 出站 `im/v1/messages` 需要 `im:message:send_as_bot`，入站事件订阅
        # `im.message.receive_v1` 需要 `im:message`；卡片回调随卡片消息走。
        record Addons,
          tenant_scopes : Array(String),
          user_scopes : Array(String),
          events : Array(String),
          callbacks : Array(String),
          preset : Bool = false do
          def self.default : Addons
            new(
              tenant_scopes: ["im:message:send_as_bot", "im:message"],
              user_scopes: [] of String,
              events: ["im.message.receive_v1"],
              callbacks: ["card.action.trigger"],
            )
          end

          # 提供给扫码页的 JSON 形状。字段顺序固定，便于逐字段比对。
          def to_payload : Hash(String, JSON::Any)
            {
              "preset" => JSON::Any.new(@preset),
              "scopes" => JSON::Any.new({
                "tenant" => JSON::Any.new(@tenant_scopes.map { |scope| JSON::Any.new(scope) }),
                "user"   => JSON::Any.new(@user_scopes.map { |scope| JSON::Any.new(scope) }),
              }),
              "events"    => JSON::Any.new(@events.map { |event| JSON::Any.new(event) }),
              "callbacks" => JSON::Any.new(@callbacks.map { |callback| JSON::Any.new(callback) }),
            }
          end

          # gzip 后 base64url（去 padding）：飞书 SDK 的 `addons` 编码口径。
          def encode : String
            io = IO::Memory.new
            Compress::Gzip::Writer.open(io) { |gzip| gzip << to_payload.to_json }
            Base64.urlsafe_encode(io.to_slice, padding: false)
          end

          def self.decode(encoded : String) : Addons
            padded = encoded.presence || raise Error.new("addons 为空")
            padded += "=" * ((4 - padded.size % 4) % 4)
            padded = padded.tr("-", "+").tr("_", "/")
            raw = Base64.decode(padded)
            io = IO::Memory.new(raw)
            text = Compress::Gzip::Reader.open(io, &.gets_to_end)
            parse(JSON.parse(text))
          end

          def self.parse(payload : JSON::Any) : Addons
            scopes = payload["scopes"]?
            new(
              tenant_scopes: strings(scopes.try(&.["tenant"]?)),
              user_scopes: strings(scopes.try(&.["user"]?)),
              events: strings(payload["events"]?),
              callbacks: strings(payload["callbacks"]?),
              preset: payload["preset"]?.try(&.as_bool?) || false,
            )
          end

          private def self.strings(value : JSON::Any?) : Array(String)
            return [] of String unless value
            value.as_a.map(&.as_s) rescue [] of String
          end
        end

        # 单次 HTTP 往返结果。适配器只关心状态码与正文。
        record HttpResult, status : Int32, body : String

        # HTTP 传输层：真实实现走 stdlib，spec 用录制替身验证协议字段，
        # 从而在不联网的情况下覆盖六条状态路径。
        abstract class Transport
          abstract def post(url : String, form : Hash(String, String)) : HttpResult
        end

        class HttpTransport < Transport
          def post(url : String, form : Hash(String, String)) : HttpResult
            resp = HTTP::Client.post(url,
              headers: HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"},
              form: form)
            HttpResult.new(resp.status_code, resp.body)
          end
        end

        # 端点不在白名单：拒绝发起请求，绝不回退到别的主机。
        class EndpointNotAllowedError < Error
        end

        # 平台返回错误码或非 2xx。
        class RegistrationError < Error
          getter status : Int32

          def initialize(message : String, @status : Int32 = 0)
            super(message)
          end
        end

        class Provider < Onboarding::Provider
          getter platform : String
          getter? domain_switched : Bool
          getter brand : String?
          getter device_code : String
          getter creator : String?

          # `base` 必须是白名单主机；spec 通过替换 `transport` 注入响应，
          # 而不是改 base，从而保持白名单在测试里同样生效。
          def initialize(@transport : Transport = HttpTransport.new,
                         @base : String = FEISHU_ACCOUNTS,
                         @addons : Addons = Addons.default)
            host = Feishu.host_of(@base)
            unless ALLOWED_HOSTS.includes?(host)
              raise EndpointNotAllowedError.new("飞书设备授权端点不在白名单：#{@base}")
            end
            @platform = Feishu.platform_for(host)
            @domain_switched = false
            @brand = nil
            @device_code = ""
            @creator = nil
            @credentials = {} of String => String
          end

          def begin_authorization(now : Int64) : BeginResult
            body = request({
              "action"            => "begin",
              "archetype"         => "PersonalAgent",
              "auth_method"       => "client_secret",
              "request_user_info" => "open_id",
              "addons"            => @addons.encode,
              "from"              => SOURCE,
              "source"            => SOURCE,
              "tp"                => SOURCE,
              "createOnly"        => CREATE_ONLY,
            })
            device_code = body["device_code"]?.try(&.as_s?).to_s
            url = body["verification_uri_complete"]?.try(&.as_s?).presence ||
                  body["verification_uri"]?.try(&.as_s?).presence
            raise RegistrationError.new("begin 未返回 device_code") if device_code.empty?
            raise RegistrationError.new("begin 未返回验证地址") if url.nil?
            @device_code = device_code
            BeginResult.new(
              verification_url: Feishu.with_source(url, SOURCE),
              expires_in: int_of(body["expires_in"]?, 600),
              interval: int_of(body["interval"]?, 5),
              domain: @base,
            )
          end

          def poll(state : PollState) : PollOutcome
            @base = Feishu.normalize(state.domain)
            Feishu.host_of(@base).tap do |host|
              unless ALLOWED_HOSTS.includes?(host)
                raise EndpointNotAllowedError.new("飞书轮询域越界：#{state.domain}")
              end
            end
            body = request({"action" => "poll", "device_code" => state.device_code},
              allow_oauth_errors: true)
            @brand = Feishu.brand_of(body) || @brand
            @creator = body.dig?("user_info", "open_id").try(&.as_s?).presence || @creator
            error = Feishu.error_of(body)
            return poll_error(error, body) if error
            authorized_outcome(body)
          end

          def credentials : Hash(String, String)
            raise CredentialMissingError.new("尚未完成授权，无凭据可写") if @credentials.empty?
            @credentials
          end

          private def poll_error(error : String, body : JSON::Any) : PollOutcome
            case error
            when "authorization_pending"
              PollOutcome.new(PollStatus::Waiting)
            when "slow_down"
              PollOutcome.new(PollStatus::SlowDown, interval_delta: int_of(body["interval"]?, 0))
            when "access_denied"
              PollOutcome.new(PollStatus::Denied)
            when "expired_token"
              PollOutcome.new(PollStatus::Expired)
            else
              # 未知状态：切换域后重试一次是唯一的「可继续」语义，其余按拒绝处理。
              switch = pending_domain_switch
              return switch if switch
              raise RegistrationError.new("飞书轮询返回未知状态 #{error}")
            end
          end

          private def authorized_outcome(body : JSON::Any) : PollOutcome
            app_id = body["client_id"]?.try(&.as_s?).presence
            secret = body["client_secret"]?.try(&.as_s?).presence
            if app_id.nil? || secret.nil?
              # 平台说成功却没给全凭据：按域切换补一次，否则判失败，不假装成功。
              return switch_or_raise
            end
            @credentials = {"app_id" => app_id, "app_secret" => secret}
            @platform = "larksuite.com" if @brand == "lark"
            PollOutcome.new(PollStatus::Authorized)
          end

          private def switch_or_raise : PollOutcome
            switch = pending_domain_switch
            return switch if switch
            raise CredentialMissingError.new("平台未返回完整凭据（client_id/client_secret）")
          end

          # brand 只有在轮询途中就能看出来时才切域；已授权后不再切换。
          private def pending_domain_switch : PollOutcome?
            return unless @brand == "lark"
            return if @domain_switched
            return unless @base == FEISHU_ACCOUNTS
            @domain_switched = true
            PollOutcome.new(PollStatus::DomainSwitch, domain: LARK_ACCOUNTS)
          end

          # RFC 8628 §3.5：authorization_pending / slow_down 等轮询态以非 2xx +
          # error body 表达（2026-12-18 真机实证：pending → HTTP 400 +
          # {"error":"authorization_pending","error_description":"","code":20094}）。
          # `allow_oauth_errors`（poll 侧专用）放行带 error 字段的非 2xx，交
          # poll_error 映射；begin 无等待语义，任何非 2xx 仍按失败。
          private def request(form : Hash(String, String), allow_oauth_errors : Bool = false) : JSON::Any
            result = @transport.post("#{@base}#{REGISTRATION_PATH}", form)
            body = parse_body(result)
            oauth_error = Feishu.error_of(body)
            if (200..299).includes?(result.status)
              code = body["code"]?.try(&.as_i?) || 0
              raise RegistrationError.new(%(设备授权端点 code=#{code})) unless code.zero?
              return body
            end
            return body if allow_oauth_errors && oauth_error
            detail = oauth_error || body["code"]?.try(&.as_i?)
            raise RegistrationError.new(
              "设备授权端点 http #{result.status}#{": #{detail}" if detail}", result.status)
          end

          private def parse_body(result : HttpResult) : JSON::Any
            JSON.parse(result.body)
          rescue JSON::ParseException
            raise RegistrationError.new("设备授权端点返回非 JSON（http #{result.status}）")
          end

          private def int_of(value : JSON::Any?, fallback : Int32) : Int32
            value.try(&.as_i?) || fallback
          end
        end

        # ---- 纯函数：域名/URL/字段提取，便于逐条 spec ----

        def self.host_of(base : String) : String
          URI.parse(base).host.to_s
        rescue URI::Error
          ""
        end

        def self.normalize(base : String) : String
          base.rstrip('/').presence || FEISHU_ACCOUNTS
        end

        def self.platform_for(host : String) : String
          host.ends_with?("larksuite.com") ? "larksuite.com" : "feishu.cn"
        end

        # 验证地址追加调用方标识，供扫码页记录来源。
        def self.with_source(url : String, source : String) : String
          uri = URI.parse(url)
          params = uri.query_params
          params["from"] = source unless params.has_key?("from")
          params["source"] = source unless params.has_key?("source")
          uri.query = params.to_s
          uri.to_s
        rescue URI::Error
          url
        end

        # 平台错误字段：OAuth 风格 `error`，飞书部分接口用 `status`。
        def self.error_of(body : JSON::Any) : String?
          direct = body["error"]?.try(&.as_s?)
          return direct if direct && !direct.empty?
          status = body["status"]?.try(&.as_s?)
          return status if status && !status.empty?
          nil
        end

        def self.brand_of(body : JSON::Any) : String?
          body["tenant_brand"]?.try(&.as_s?) ||
            body.dig?("user_info", "tenant_brand").try(&.as_s?)
        end
      end
    end
  end
end
