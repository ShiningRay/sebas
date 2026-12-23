# 钉钉设备授权扫码适配器（M10.3-WP1 #887；dingtalk-channel-onboarding.md
# §3.1、§4、§10）。
#
# 协议面（真机扫码留 M10.3-WP6）：
#   init（source=openClaw）→ begin（nonce）→ poll（device_code）
#   WAITING/SUCCESS/FAIL/EXPIRED → 既有 PollStatus
# SUCCESS 必须同时返回 client_id 与 client_secret，缺任一按失败处理，不写半套凭据。
#
# 安全口径：注册只允许固定 HTTPS 主机 oapi.dingtalk.com；不读取用户可配 base；
# nonce 只驻本次调用内存，device_code 只留在适配器内存与轮询入参；所有回执与
# 异常只含步骤与状态码，绝不包含响应正文或凭据值。
require "http/client"
require "json"
require "uri"
require "./provider"

module Sebas
  module Platform
    module Onboarding
      module Dingtalk
        DEFAULT_BASE  = "https://oapi.dingtalk.com"
        ALLOWED_HOSTS = {"oapi.dingtalk.com"}
        # 官方文档（creat-dingtalk-application-scan-process）：当前已支持的 source 含
        # openClaw（回显规范化为 OPEN_CLAW）；定制 source 需联系钉钉小二申请。
        # 未登记的 sebas 会被接受但 URI 不带 source、回落默认 openClaw 页。
        SOURCE       = "openClaw"
        INIT_PATH    = "/app/registration/init"
        BEGIN_PATH   = "/app/registration/begin"
        POLL_PATH    = "/app/registration/poll"
        TIMEOUT_S    =  10
        DETAIL_LIMIT = 240

        # 单次 HTTP 往返结果（weixin/feishu 同款录制口）。
        record HttpResult, status : Int32, body : String

        abstract class Transport
          abstract def post_json(url : String, body : Hash(String, JSON::Any),
                                 timeout_s : Int32) : HttpResult
        end

        class HttpTransport < Transport
          def post_json(url : String, body : Hash(String, JSON::Any),
                        timeout_s : Int32) : HttpResult
            uri = URI.parse(url)
            client = HTTP::Client.new(uri)
            client.connect_timeout = timeout_s.seconds
            client.read_timeout = timeout_s.seconds
            begin
              resp = client.post(uri.request_target,
                headers: HTTP::Headers{"Content-Type" => "application/json"},
                body: body.to_json)
              HttpResult.new(resp.status_code, resp.body)
            ensure
              client.close
            end
          end
        end

        # 端点不在白名单或不是 HTTPS：拒绝发起请求，绝不回退到别的主机。
        class EndpointNotAllowedError < Error
        end

        # 平台返回错误码、非 2xx、畸形响应或缺少必需字段。
        class RegistrationError < Error
        end

        class Provider < Onboarding::Provider
          getter platform : String
          getter device_code : String

          @base : String
          @nonce : String
          @credentials : Hash(String, String)

          # `base` 只允许白名单内的官方 HTTPS 主机；spec 通过替换 transport
          # 注入响应，而不是改 base，从而保持白名单在测试里同样生效。
          def initialize(@transport : Transport = HttpTransport.new,
                         @base : String = DEFAULT_BASE,
                         @timeout_s : Int32 = TIMEOUT_S)
            @base = normalize_base!(@base)
            @platform = "dingtalk"
            @device_code = ""
            @nonce = ""
            @credentials = {} of String => String
          end

          def self.host_of(url : String) : String
            URI.parse(url).host || ""
          end

          # 扫码人身份由平台配对阶段确认；设备授权不回传 creator，故固定 nil。
          def creator : String?
            nil
          end

          # 不扩状态机：钉钉不需要二次验证码。
          def verify_capable? : Bool
            false
          end

          def begin_authorization(now : Int64) : BeginResult
            reset_attempt!
            init_body = request(INIT_PATH, {"source" => JSON::Any.new(SOURCE)}, "init")
            ensure_no_errcode!(init_body, "init")
            nonce = required_string(init_body, "nonce", "init")
            @nonce = nonce
            begin_body = request(BEGIN_PATH, {"nonce" => JSON::Any.new(nonce)}, "begin")
            ensure_no_errcode!(begin_body, "begin")
            device_code = required_string(begin_body, "device_code", "begin")
            verification_url = required_string(begin_body, "verification_uri_complete", "begin")
            expires_in = positive_int(begin_body, "expires_in", "begin")
            interval = positive_int(begin_body, "interval", "begin")
            @device_code = device_code
            BeginResult.new(
              verification_url: verification_url,
              expires_in: expires_in,
              interval: interval,
              domain: @base,
            )
          end

          def poll(state : PollState) : PollOutcome
            validate_poll_domain!(state.domain)
            device_code = state.device_code.presence || @device_code
            raise RegistrationError.new("poll 缺少 device_code") if device_code.empty?
            body = request(POLL_PATH, {"device_code" => JSON::Any.new(device_code)}, "poll")
            ensure_no_errcode!(body, "poll")
            map_poll_status(body, device_code)
          end

          def credentials : Hash(String, String)
            raise CredentialMissingError.new("尚未完成授权，无凭据可写") if @credentials.empty?
            @credentials
          end

          private def reset_attempt! : Nil
            @device_code = ""
            @nonce = ""
            @credentials = {} of String => String
          end

          private def normalize_base!(raw : String) : String
            uri = URI.parse(raw)
            host = uri.host || ""
            if uri.scheme != "https" || !ALLOWED_HOSTS.includes?(host)
              raise EndpointNotAllowedError.new("钉钉设备授权端点不在白名单：#{raw}")
            end
            raw.rstrip("/")
          rescue URI::Error
            raise EndpointNotAllowedError.new("钉钉设备授权端点非法：#{raw}")
          end

          private def validate_poll_domain!(domain : String) : Nil
            uri = URI.parse(domain)
            host = uri.host || ""
            if uri.scheme != "https" || !ALLOWED_HOSTS.includes?(host)
              raise EndpointNotAllowedError.new("钉钉轮询域越界：#{domain}")
            end
          rescue URI::Error
            raise EndpointNotAllowedError.new("钉钉轮询域非法：#{domain}")
          end

          private def map_poll_status(body : JSON::Any, effective_device_code : String) : PollOutcome
            status = body["status"]?.try(&.as_s?).to_s
            case status
            when "WAITING"
              PollOutcome.new(PollStatus::Waiting)
            when "SUCCESS"
              client_id = body["client_id"]?.try(&.as_s?).presence
              client_secret = body["client_secret"]?.try(&.as_s?).presence
              if client_id.nil? || client_secret.nil?
                raise RegistrationError.new("SUCCESS 缺少 client_id/client_secret，拒绝写半套凭据")
              end
              @credentials = {"client_id" => client_id, "client_secret" => client_secret}
              @nonce = ""
              PollOutcome.new(PollStatus::Authorized)
            when "FAIL"
              reason = sanitize_detail(body["fail_reason"]?.try(&.as_s?), effective_device_code)
              PollOutcome.new(PollStatus::Denied, detail: reason)
            when "EXPIRED"
              PollOutcome.new(PollStatus::Expired)
            else
              raise RegistrationError.new("钉钉轮询返回未知状态 #{status}")
            end
          end

          private def required_string(body : JSON::Any, key : String, step : String) : String
            value = body[key]?.try(&.as_s?).to_s.strip
            raise RegistrationError.new("钉钉 #{step} 缺少 #{key}") if value.empty?
            value
          end

          private def positive_int(body : JSON::Any, key : String, step : String) : Int32
            value = body[key]?.try(&.as_i?)
            if value.nil? || value <= 0
              raise RegistrationError.new("钉钉 #{step} 缺少合法 #{key}")
            end
            value
          end

          # 钉钉旧式 oapi 响应顶层可能带 errcode（0 成功）；非 0 一律拒绝。
          private def ensure_no_errcode!(body : JSON::Any, step : String) : Nil
            raw = body["errcode"]?
            return unless raw
            code = raw.as_i? || raw.as_s?.try(&.to_i?)
            raise RegistrationError.new("钉钉 #{step} 返回非法 errcode") if code.nil?
            raise RegistrationError.new("钉钉 #{step} 返回 errcode=#{code}") unless code.zero?
          end

          # FAIL 的 fail_reason 允许进回执以便排查，但必须移除本次会话的
          # nonce/device_code，并限制长度，避免平台把请求字段原样回显。
          private def sanitize_detail(raw : String?, effective_device_code : String) : String?
            text = raw.to_s.strip
            return if text.empty?
            # 覆盖实际发送的 state.device_code（可能不同于 begin 保存的值）、
            # 本次 nonce，以及复用实例时上一轮可能残留的 credential 值。
            [@nonce, @device_code, effective_device_code, *@credentials.values].each do |secret|
              next if secret.empty?
              text = text.gsub(secret, "[已脱敏]")
            end
            text = text[0, DETAIL_LIMIT] + "…" if text.size > DETAIL_LIMIT
            text
          end

          private def request(path : String, payload : Hash(String, JSON::Any),
                              step : String) : JSON::Any
            url = "#{@base}#{path}"
            result = @transport.post_json(url, payload, @timeout_s)
            unless result.status >= 200 && result.status < 300
              raise RegistrationError.new("钉钉 #{step} HTTP #{result.status}")
            end
            parsed = begin
              JSON.parse(result.body)
            rescue
              raise RegistrationError.new("钉钉 #{step} 响应不是合法 JSON")
            end
            unless parsed.as_h?
              raise RegistrationError.new("钉钉 #{step} 响应形状非法")
            end
            parsed
          rescue ex : RegistrationError
            raise ex
          rescue
            raise RegistrationError.new("钉钉 #{step} 请求失败")
          end
        end
      end
    end
  end
end
