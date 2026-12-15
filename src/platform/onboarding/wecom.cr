# 企微智能机器人扫码适配器（M8.7-WP3 #822）。
# 协议见 docs/design/research/im-qr-bot-onboarding.md §1 与提案 §3.2：
#
#   GET {base}/ai/qc/generate?source=sebas&plat=<1 mac|2 win|3 linux>
#     → data.scode / data.auth_url
#   GET {base}/ai/qc/query_result?scode=<scode>
#     → data.status（success / expired / timeout / fail，其余按进行中）
#       成功回 data.bot_info.botid 与 data.bot_info.secret
#
# 硬约束（提案 §3.2 与 WBS §4）：
# - 端点白名单写死 work.weixin.qq.com，不收用户可配 base URL；
# - scode 与 secret 不进日志、不进异常消息。
require "http"
require "json"
require "uri"
require "./provider"

module Sebas
  module Platform
    module Onboarding
      module Wecom
        ACCOUNTS_BASE = "https://work.weixin.qq.com"
        ALLOWED_HOSTS = {"work.weixin.qq.com"}
        GENERATE_PATH = "/ai/qc/generate"
        QUERY_PATH    = "/ai/qc/query_result"

        # 调用方标识：平台侧按此区分接入方。
        SOURCE = "sebas"

        # 平台未给过期/间隔字段时的口径：Hermes 轮询 3 秒、总时长 5 分钟。
        DEFAULT_EXPIRES_IN = 300
        DEFAULT_INTERVAL   =   3

        # 运行平台参数：1 mac / 2 win / 3 linux。
        def self.os_plat : String
          {% if flag?(:darwin) %}
            "1"
          {% elsif flag?(:windows) %}
            "2"
          {% else %}
            "3"
          {% end %}
        end

        def self.host_of(base : String) : String
          URI.parse(base).host.to_s
        rescue URI::Error
          ""
        end

        def self.normalize(base : String) : String
          base.rstrip('/').presence || ACCOUNTS_BASE
        end

        # 单次 HTTP 往返结果。适配器只关心状态码与正文。
        record HttpResult, status : Int32, body : String

        # HTTP 传输层：真实实现走 stdlib，spec 用录制替身验证协议字段，
        # 从而在不联网的情况下覆盖各条状态路径。
        abstract class Transport
          abstract def get(url : String) : HttpResult
        end

        class HttpTransport < Transport
          def get(url : String) : HttpResult
            resp = HTTP::Client.get(url)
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
          getter scode : String

          # `base` 必须是白名单主机；spec 通过替换 `transport` 注入响应，
          # 而不是改 base，从而保持白名单在测试里同样生效。
          def initialize(@transport : Transport = HttpTransport.new,
                         @base : String = ACCOUNTS_BASE)
            unless ALLOWED_HOSTS.includes?(Wecom.host_of(@base))
              raise EndpointNotAllowedError.new("企微扫码端点不在白名单：#{@base}")
            end
            @platform = "wecom"
            @scode = ""
            @credentials = {} of String => String
          end

          def begin_authorization(now : Int64) : BeginResult
            url = "#{@base}#{GENERATE_PATH}?source=#{SOURCE}&plat=#{Wecom.os_plat}"
            data = request(url)
            scode = data["scode"]?.try(&.as_s?).to_s
            auth_url = data["auth_url"]?.try(&.as_s?).presence
            raise RegistrationError.new("generate 未返回 scode") if scode.empty?
            raise RegistrationError.new("generate 未返回 auth_url") if auth_url.nil?
            @scode = scode
            BeginResult.new(
              verification_url: auth_url,
              expires_in: int_of(data["expires_in"]?, DEFAULT_EXPIRES_IN),
              interval: int_of(data["interval"]?, DEFAULT_INTERVAL),
              domain: @base,
            )
          end

          def poll(state : PollState) : PollOutcome
            @base = Wecom.normalize(state.domain)
            unless ALLOWED_HOSTS.includes?(Wecom.host_of(@base))
              raise EndpointNotAllowedError.new("企微轮询域越界：#{state.domain}")
            end
            data = request("#{@base}#{QUERY_PATH}?scode=#{URI.encode_path_segment(state.device_code)}")
            status = data["status"]?.try(&.as_s?) || ""
            case status
            when "success"
              authorized_outcome(data)
            when "expired", "timeout"
              PollOutcome.new(PollStatus::Expired)
            when "fail"
              PollOutcome.new(PollStatus::Denied)
            else
              # 其余状态按进行中处理：平台在用户扫码前只回 errcode=0 与空 data。
              PollOutcome.new(PollStatus::Waiting)
            end
          end

          def credentials : Hash(String, String)
            raise CredentialMissingError.new("尚未完成授权，无凭据可写") if @credentials.empty?
            @credentials
          end

          def device_code : String
            @scode
          end

          private def authorized_outcome(data : JSON::Any) : PollOutcome
            bot = data["bot_info"]?
            botid = bot.try(&.["botid"]?).try(&.as_s?).presence
            secret = bot.try(&.["secret"]?).try(&.as_s?).presence
            if botid.nil? || secret.nil?
              raise CredentialMissingError.new("平台返回 success 但 bot_info 缺字段")
            end
            @credentials = {"bot_id" => botid, "aibot_secret" => secret}
            PollOutcome.new(PollStatus::Authorized)
          end

          private def request(url : String) : JSON::Any
            result = @transport.get(url)
            unless (200..299).includes?(result.status)
              raise RegistrationError.new("扫码端点 http #{result.status}", result.status)
            end
            body = JSON.parse(result.body)
            code = body["errcode"]?.try(&.as_i?) || 0
            raise RegistrationError.new("扫码端点 errcode=#{code}") unless code.zero?
            body["data"]? || JSON.parse("{}")
          rescue JSON::ParseException
            raise RegistrationError.new("扫码端点返回非 JSON")
          end

          private def int_of(value : JSON::Any?, fallback : Int32) : Int32
            value.try(&.as_i?) || fallback
          end
        end
      end
    end
  end
end
