# 微信 iLink 扫码适配器（M10.2-WP3 #877；weixin-qqbot-telegram-channel-onboarding.md
# §3、§5.1、§5.3）。
#
# 协议面（全部本包实现为协议骨架，真机验证留 M10.2-WP9）：
#   get_bot_qrcode → get_qrcode_status →（可选）verify_code → confirmed → Landing
#
# 状态映射（§5.1）：wait/scaned → polling（scaned 只表示已扫码，未确认不写凭据）；
# need_verifycode → verification_required；verify_code_blocked → 失败（可重新 begin）；
# scaned_but_redirect → redirect_host 白名单校验后切换本次轮询主机（不写账号）；
# binded_redirect → BindedRedirectError（幂等规则 §4：提示选择已有账号）；
# confirmed → 校验 ilink_bot_id/bot_token/baseurl 后进 Landing；expired → 走既有
# 刷新（≤3 次，耗尽转 expired）。
#
# 本地策略（§5.1「不是平台承诺」）：attempt 总时限 8 分钟、1 秒轮询、35 秒长轮询
# 超时、初始二维码后最多 3 次刷新；刷新计数单点在状态机 Attempt（CLI 与 Web 共用）。
#
# 安全口径：二维码只编码 qrcode_img_content 返回的 URL（不编码裸 qrcode hex）；
# local_token_list 最多 10 个且不进日志/回执；redirect_host 与 confirmed.baseurl
# 分开校验分开存储——前者只改本次轮询主机，后者才是运行期 api_base_url。
require "json"
require "http/client"
require "../config/schema"
require "./provider"

module Sebas
  module Platform
    module Onboarding
      module Weixin
        # 扫码 redirect 白名单（§5.1）：scaned_but_redirect 的 redirect_host 必须
        # 在内，未知主机 fail-closed 不发起请求。生产缺省收敛到 API 官方主机；
        # 腾讯完整域名白名单在真机确认后收紧（M10.2-WP9），构造器可注入扩展
        # 供 spec 与后续 WP 登记。
        REDIRECT_ALLOWED_HOSTS = ::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS

        # 本地策略（§5.1）：秒为单位；不是平台承诺。
        ATTEMPT_TTL_SECONDS    = 480
        POLL_INTERVAL_SECONDS  =   1
        LONG_POLL_TIMEOUT_S    =  35
        LOCAL_TOKEN_LIST_LIMIT =  10

        # iLink 返回的本地 token 列表超限：拒绝发起（防把整册 token 泄给请求）。
        class TokenListTooLargeError < Error
        end

        # binded_redirect：bot 已绑定——按 §4 幂等规则提示选择已有账号，
        # 不猜测身份、不覆盖 vault。
        class BindedRedirectError < Error
        end

        # 单次 HTTP 往返结果（feishu 同款录制口）。
        record HttpResult, status : Int32, body : String

        abstract class Transport
          # JSON POST；`timeout_s` 为客户端超时（长轮询 35s；spec 替身忽略）。
          abstract def post_json(url : String, body : Hash(String, JSON::Any),
                                 timeout_s : Int32) : HttpResult

          # JSON GET（状态轮询与验证码走查询参数；spec 替身忽略）。
          abstract def get_json(url : String, timeout_s : Int32) : HttpResult
        end

        class HttpTransport < Transport
          def post_json(url : String, body : Hash(String, JSON::Any),
                        timeout_s : Int32) : HttpResult
            client = HTTP::Client.new(URI.parse(url))
            client.read_timeout = timeout_s.seconds
            resp = client.post(url,
              headers: HTTP::Headers{"Content-Type" => "application/json"},
              body: body.to_json)
            HttpResult.new(resp.status_code, resp.body)
          end

          def get_json(url : String, timeout_s : Int32) : HttpResult
            client = HTTP::Client.new(URI.parse(url))
            client.read_timeout = timeout_s.seconds
            resp = client.get(url)
            HttpResult.new(resp.status_code, resp.body)
          end
        end

        # 端点/redirect 主机不在白名单：拒绝发起请求。
        class EndpointNotAllowedError < Error
        end

        # 平台返回错误码或非 2xx。
        class RegistrationError < Error
        end

        class Provider < Onboarding::Provider
          getter platform : String
          getter device_code : String
          getter creator : String?

          # 扫码绑定的平台元数据（非秘密）：经 `platform_metadata` 进
          # LandingRequest.account_fields（白名单校验后落账号结构字段）。
          getter bot_id : String
          getter confirmed_api_base : String

          @base : String
          @redirect_host : String?
          @local_token_list : Array(String)

          # `base` 必须在 API 白名单内；spec 经 `transport` 注入响应而不改 base，
          # 保持白名单在测试里同样生效。`local_token_list`（本地已有 bot token
          # 标识，最多 10 个）只随请求上送，不进日志与回执。
          def initialize(@transport : Transport = HttpTransport.new,
                         @base : String = ::Sebas::Platform::Config::WEIXIN_DEFAULT_API_BASE,
                         @redirect_hosts : Array(String) = REDIRECT_ALLOWED_HOSTS.to_a,
                         local_token_list : Array(String) = [] of String)
            host = Provider.host_of(@base)
            unless ::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS.includes?(host)
              raise EndpointNotAllowedError.new("微信 iLink 端点不在白名单：#{@base}")
            end
            if local_token_list.size > LOCAL_TOKEN_LIST_LIMIT
              raise TokenListTooLargeError.new("local_token_list 超过上限 #{LOCAL_TOKEN_LIST_LIMIT}")
            end
            @redirect_host = nil
            @device_code = ""
            @creator = nil
            @bot_id = ""
            @confirmed_api_base = ""
            @credentials = {} of String => String
            @local_token_list = local_token_list.dup
            @platform = host
          end

          def self.host_of(url : String) : String
            URI.parse(url).host || ""
          end

          def verify_capable? : Bool
            true
          end

          def begin_authorization(now : Int64) : BeginResult
            body = request("get_bot_qrcode", {
              "local_token_list" => JSON::Any.new(@local_token_list.map { |token| JSON::Any.new(token) }),
            }, query: "bot_type=3")
            qrcode = body["qrcode"]?.try(&.as_s?).to_s
            url = body["qrcode_img_content"]?.try(&.as_s?).presence
            raise RegistrationError.new("get_bot_qrcode 未返回 qrcode") if qrcode.empty?
            raise RegistrationError.new("get_bot_qrcode 未返回二维码 URL") if url.nil?
            @device_code = qrcode
            # 二维码只编码 qrcode_img_content 返回的 URL（§5.1），不编码裸 hex。
            BeginResult.new(
              verification_url: url,
              expires_in: ATTEMPT_TTL_SECONDS,
              interval: POLL_INTERVAL_SECONDS,
              domain: @base,
            )
          end

          def poll(state : PollState) : PollOutcome
            host = poll_host(state)
            body = request_get("get_qrcode_status",
              "qrcode=#{URI.encode_www_form(state.device_code)}",
              host: host, timeout_s: LONG_POLL_TIMEOUT_S)
            map_status(body)
          end

          # 提交验证码：复用状态端点（`get_qrcode_status?qrcode=...&verify_code=...`）。
          # 受理（平台推进/已确认）回 Waiting；平台判错误或拦截回
          # VerificationRequired（停留待重试，连错计数归状态机）。
          def verify(code : String, state : PollState) : PollOutcome
            host = poll_host(state)
            body = request_get("get_qrcode_status",
              "qrcode=#{URI.encode_www_form(state.device_code)}&verify_code=#{URI.encode_www_form(code)}",
              host: host, timeout_s: LONG_POLL_TIMEOUT_S)
            outcome = map_status(body)
            case outcome.status
            when PollStatus::Authorized, PollStatus::Waiting
              PollOutcome.new(PollStatus::Waiting)
            when PollStatus::Expired, PollStatus::Denied
              outcome
            else
              PollOutcome.new(PollStatus::VerificationRequired)
            end
          end

          def credentials : Hash(String, String)
            raise CredentialMissingError.new("尚未完成授权，无凭据可写") if @credentials.empty?
            @credentials
          end

          # confirmed 平台元数据（非秘密）：bot_id（ilink 身份）与运行期
          # api_base_url——经 Landing account_fields 白名单（WP3 登记两键）落
          # 账号结构字段；bot_token 走 credentials/vault，互不混写。
          def platform_metadata : Hash(String, String)
            meta = {} of String => String
            meta["bot_id"] = @bot_id unless @bot_id.empty?
            meta["api_base_url"] = @confirmed_api_base unless @confirmed_api_base.empty?
            meta
          end

          # 状态映射（§5.1 表）。
          private def map_status(body : JSON::Any) : PollOutcome
            status = body["status"]?.try(&.as_s?).to_s
            case status
            when "wait", "scaned", ""
              # scaned 只表示已扫码，未确认仍不得写凭据——统一继续轮询。
              PollOutcome.new(PollStatus::Waiting)
            when "need_verifycode"
              PollOutcome.new(PollStatus::VerificationRequired)
            when "verify_code_blocked"
              # 失败：可重新 begin，不无限重试。
              raise RegistrationError.new("verify_code_blocked：验证码通道已被拦截，请重新开始扫码")
            when "scaned_but_redirect"
              redirect = body["redirect_host"]?.try(&.as_s?).to_s
              apply_redirect!(redirect)
              PollOutcome.new(PollStatus::Waiting)
            when "binded_redirect"
              raise BindedRedirectError.new("该微信 bot 已绑定账号：请选择已有账号（binded_redirect）")
            when "confirmed"
              confirm!(body)
              PollOutcome.new(PollStatus::Authorized)
            when "expired"
              PollOutcome.new(PollStatus::Expired)
            else
              raise RegistrationError.new("iLink 轮询返回未知状态 #{status}")
            end
          end

          # redirect_host 只改本次扫码轮询主机（不写账号）：白名单外 fail-closed，
          # 校验在任何请求发起之前。
          private def apply_redirect!(redirect : String) : Nil
            host = redirect.strip
            raise EndpointNotAllowedError.new("redirect_host 为空") if host.empty?
            unless @redirect_hosts.includes?(host)
              raise EndpointNotAllowedError.new("redirect_host '#{host}' 不在腾讯域名白名单内")
            end
            @redirect_host = host
          end

          # confirmed：校验 ilink_bot_id / bot_token / baseurl 齐全才算授权成功
          # （缺任一按失败处理，不写半套凭据）；baseurl 才是运行期 api_base_url，
          # 与 redirect_host 分开校验分开存储。
          private def confirm!(body : JSON::Any) : Nil
            bot_id = body["ilink_bot_id"]?.try(&.as_s?).presence
            token = body["bot_token"]?.try(&.as_s?).presence
            baseurl = body["baseurl"]?.try(&.as_s?).presence
            if bot_id.nil? || token.nil? || baseurl.nil?
              raise RegistrationError.new("confirmed 缺少 ilink_bot_id/bot_token/baseurl，拒绝写半套凭据")
            end
            base = baseurl.strip.chomp("/")
            unless ::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS.includes?(Provider.host_of(base))
              raise EndpointNotAllowedError.new("confirmed baseurl '#{baseurl}' 不在 API 白名单内")
            end
            unless base.starts_with?("https://")
              raise EndpointNotAllowedError.new("confirmed baseurl 必须是 HTTPS：#{baseurl}")
            end
            @bot_id = bot_id
            @confirmed_api_base = base
            @credentials = {"bot_token" => token}
            @creator = body["ilink_user_id"]?.try(&.as_s?).presence || @creator
            @base = base
            @platform = Provider.host_of(base)
          end

          # 本次轮询主机：redirect 切换优先，否则 attempt 当前域（白名单校验
          # 照旧——feishu 同款，域越界直接拒绝）。
          private def poll_host(state : PollState) : String
            host = @redirect_host || Provider.host_of(state.domain)
            allowed = ::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS.includes?(host) ||
                      @redirect_hosts.includes?(host)
            raise EndpointNotAllowedError.new("微信轮询域越界：#{state.domain}") unless allowed
            host
          end

          private def request(path : String, body : Hash(String, JSON::Any),
                              host : String = Provider.host_of(@base),
                              timeout_s : Int32 = LONG_POLL_TIMEOUT_S,
                              query : String? = nil) : JSON::Any
            url = base_url(path, host, query)
            result = begin
              @transport.post_json(url, body, timeout_s)
            rescue ex
              raise RegistrationError.new("iLink #{path} 连接失败：#{ex.message}")
            end
            parse_result(path, result)
          end

          private def request_get(path : String, query : String,
                                  host : String = Provider.host_of(@base),
                                  timeout_s : Int32 = LONG_POLL_TIMEOUT_S) : JSON::Any
            url = base_url(path, host, query)
            result = begin
              @transport.get_json(url, timeout_s)
            rescue ex
              raise RegistrationError.new("iLink #{path} 连接失败：#{ex.message}")
            end
            parse_result(path, result)
          end

          private def base_url(path : String, host : String, query : String?) : String
            url = "https://#{host}/ilink/bot/#{path}"
            if query && !query.empty?
              url += "?#{query}"
            end
            url
          end

          private def parse_result(path : String, result : HttpResult) : JSON::Any
            unless result.status >= 200 && result.status < 300
              raise RegistrationError.new("iLink #{path} HTTP #{result.status}")
            end
            json = begin
              JSON.parse(result.body)
            rescue ex
              raise RegistrationError.new("iLink #{path} 返回非 JSON：#{ex.message}")
            end
            if (ret = json["ret"]?.try(&.as_i?)) && ret != 0
              detail = json["err_msg"]?.try(&.as_s?).presence || "ret=#{ret}"
              raise RegistrationError.new("iLink #{path} 失败：#{detail}")
            end
            json
          end
        end
      end
    end
  end
end
