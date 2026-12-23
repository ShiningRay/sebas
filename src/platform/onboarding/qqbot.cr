# QQ（qqbot）扫码绑定已有机器人的协议适配器（issue #1124）。
#
# 与微信不同：QQ 扫码不是「新建 Bot」，而是手机 QQ 扫码确认后由开放平台回传
# 已有机器人的 AppID / 加密 AppSecret / 扫码者 user_openid（不在 Sebas 内新建 Bot）。
#
# 许可与来源（2026-12-23 Maintainer 指令接入，调整 #871 Q2=A 本期只交付手工凭据口径）：
# - 官方 npm 包 `@tencent-connect/qqbot-connector` 为 UNLICENSED——本实现不引入、
#   不打包、不复制其任何代码（含反混淆），只使用平台公开 HTTP 接口与独立 Crystal 代码。
# - 协议接口与密文格式依据 MIT 许可的开源实现交叉核对（独立实现）：
#   · deepseek-ai/deepseek-harness（MIT, Copyright (c) 2026 DeepSeek）
#     packages/experimental/im-connector-qq/src/binding.ts
#   · tencent-connect/dsh-qqbot（MIT, Copyright (c) 2026 Tencent Connect）状态机参考
# - 契约：docs/design/proposals/weixin-qqbot-telegram-channel-onboarding.md §6.2 修订注、
#   docs/design/research/qq-qr-binding-protocol.md
#
# 安全口径：
# - 每次 begin 生成独立 32 字节随机 key，只驻进程内存，不进日志/回执/配置；
# - AppSecret 解密只进 `@credentials`，经 Landing 写 vault 与 `credential_refs`；
# - 请求 URL 只用固定常量 BIND_BASE + 固定路径，不拼接外部传入主机（SSRF fail-closed）；
# - `source` 缺省为空串（扫码页显示「第三方机器人」），不冒用其他接入方品牌标识。
require "json"
require "uri"
require "base64"
require "openssl"
require "random/secure"
require "http/client"
require "./provider"

module Sebas
  module Platform
    module Onboarding
      module Qqbot
        BIND_BASE          = "https://q.qq.com"
        BIND_ALLOWED_HOSTS = %w[q.qq.com]
        CREATE_TASK_PATH   = "/lite/create_bind_task"
        POLL_RESULT_PATH   = "/lite/poll_bind_result"
        BIND_PAGE_PATH     = "/qqbot/openclaw/connect.html"

        # 本地策略（契约 §6.2：不是平台承诺）：单二维码 10 分钟、2 秒轮询、
        # 到期刷新次数沿用 Attempt::MAX_REFRESHES（3 次）。
        ATTEMPT_TTL_SECONDS   = 600
        POLL_INTERVAL_SECONDS =   2
        HTTP_TIMEOUT_S        =  10

        # data.status 语义（平台客户端协议）：1 等待中 / 2 已绑定 / 3 已过期。
        STATUS_PENDING = 1
        STATUS_BOUND   = 2
        STATUS_EXPIRED = 3

        # 扫码页固定展示路径与来源参数约束：source 只放可打印 ASCII 标识，
        # 缺省空串 = 平台展示「第三方机器人」。
        SOURCE_PATTERN = /\A[A-Za-z0-9_-]{0,32}\z/

        class EndpointNotAllowedError < Error
        end

        class RegistrationError < Error
        end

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
              resp = client.post(url,
                headers: HTTP::Headers{"Content-Type" => "application/json"},
                body: body.to_json)
              HttpResult.new(resp.status_code, resp.body)
            ensure
              client.close
            end
          end
        end

        # 绑定页 URL（编码后编码进二维码）：task_id + source + _wv=2。
        def self.bind_page_url(task_id : String, source : String = "") : String
          unless source.matches?(SOURCE_PATTERN)
            raise EndpointNotAllowedError.new("QQ source 参数含非法字符")
          end
          "#{BIND_BASE}#{BIND_PAGE_PATH}?task_id=#{URI.encode_www_form(task_id)}&source=#{URI.encode_www_form(source)}&_wv=2"
        end

        # AES-256-GCM 解密 AppSecret：base64(12B IV || 密文 || 16B tag)。
        # 任何截断、密钥长度错误、认证失败都抛 RegistrationError，不泄露密文/明文。
        def self.decrypt_secret(encrypted_b64 : String, key : Bytes) : String
          if key.size != 32
            raise RegistrationError.new("QQ 扫码会话密钥长度不合法")
          end
          raw = begin
            Base64.decode(encrypted_b64)
          rescue
            raise RegistrationError.new("QQ 扫码回执密文 base64 不合法")
          end
          if raw.size < 28
            raise RegistrationError.new("QQ 扫码回执密文长度不足")
          end
          iv = raw[0, 12]
          tag = raw[(raw.size - 16), 16]
          ct = raw[12, raw.size - 28]
          plain_bytes = begin
            cipher = OpenSSL::Cipher.new("aes-256-gcm")
            cipher.decrypt
            cipher.key = key
            cipher.iv = iv
            cipher.gcm_tag = tag
            cipher.update(ct) + cipher.final
          rescue
            raise RegistrationError.new("QQ 扫码 AppSecret 解密认证失败")
          end
          plain = String.new(plain_bytes)
          if !plain.valid_encoding? || plain.empty?
            raise RegistrationError.new("QQ 扫码 AppSecret 明文无效")
          end
          plain
        end

        class Provider < Onboarding::Provider
          getter platform : String = "q.qq.com"
          getter device_code : String = ""
          getter creator : String? = nil

          @transport : Transport
          @source : String
          @key : Bytes = Bytes.new(0)
          @credentials : Hash(String, String) = {} of String => String

          def initialize(@transport : Transport = HttpTransport.new, @source : String = "")
            unless @source.matches?(SOURCE_PATTERN)
              raise EndpointNotAllowedError.new("QQ source 参数含非法字符")
            end
          end

          def begin_authorization(now : Int64) : BeginResult
            key = Random::Secure.random_bytes(32)
            body = post_json_checked(CREATE_TASK_PATH, {"key" => JSON::Any.new(Base64.strict_encode(key))})
            retcode = body["retcode"]?.try(&.as_i?)
            task_id = body["data"]?.try(&.["task_id"]?).try(&.as_s?).to_s
            if retcode != 0 || task_id.empty?
              raise RegistrationError.new("QQ 创建扫码绑定任务失败（retcode=#{retcode}）")
            end

            # 新二维码意味着新任务与密钥：清掉上一轮凭据与扫码者，防跨轮串号。
            @key = key
            @device_code = task_id
            @credentials = {} of String => String
            @creator = nil

            BeginResult.new(
              verification_url: Qqbot.bind_page_url(task_id, @source),
              expires_in: ATTEMPT_TTL_SECONDS,
              interval: POLL_INTERVAL_SECONDS,
              domain: BIND_BASE,
            )
          end

          def poll(state : PollState) : PollOutcome
            # 防御性域校验：实际请求 URL 恒由 BIND_BASE 常量拼接，不随 state.domain 漂移。
            domain_host = URI.parse(state.domain.presence || BIND_BASE).host.to_s
            unless BIND_ALLOWED_HOSTS.includes?(domain_host)
              raise EndpointNotAllowedError.new("QQ 轮询域不在白名单：#{domain_host}")
            end
            task_id = state.device_code.presence || @device_code
            if task_id.empty? || @key.size != 32
              raise RegistrationError.new("QQ 扫码会话未初始化，请先 begin")
            end

            result = begin
              @transport.post_json("#{BIND_BASE}#{POLL_RESULT_PATH}",
                {"task_id" => JSON::Any.new(task_id)}, HTTP_TIMEOUT_S)
            rescue
              # 网络瞬时错误按平台客户端口径同间隔重试；不无限吞错——
              # 会话本地 expires_at（10 分钟）与刷新上限兜底收口。
              return PollOutcome.new(PollStatus::Waiting)
            end

            json = begin
              JSON.parse(result.body)
            rescue
              return PollOutcome.new(PollStatus::Waiting)
            end
            # 非 0 retcode / 不可读响应体视为瞬时失败，同 2s 间隔重试。
            return PollOutcome.new(PollStatus::Waiting) unless json["retcode"]?.try(&.as_i?) == 0

            data = json["data"]?
            status = data.try(&.["status"]?).try(&.as_i?)
            case status
            when STATUS_BOUND
              data ? handle_bound(data) : PollOutcome.new(PollStatus::Waiting)
            when STATUS_EXPIRED
              PollOutcome.new(PollStatus::Expired)
            else
              PollOutcome.new(PollStatus::Waiting)
            end
          end

          def credentials : Hash(String, String)
            if @credentials.empty?
              raise CredentialMissingError.new("QQ 扫码尚未完成绑定，无凭据可写")
            end
            @credentials.dup
          end

          private def handle_bound(data : JSON::Any) : PollOutcome
            raw_app_id = data["bot_appid"]?
            app_id = case v = raw_app_id.try(&.raw)
                     when String     then v.strip
                     when Int, Float then v.to_s
                     else                 ""
                     end
            encrypted = data["bot_encrypt_secret"]?.try(&.as_s?).to_s
            if app_id.empty? || encrypted.empty?
              raise RegistrationError.new("QQ 绑定回执缺少 bot_appid 或 bot_encrypt_secret，拒绝写半套凭据")
            end

            secret = Qqbot.decrypt_secret(encrypted, @key)
            if secret.strip.empty?
              raise RegistrationError.new("QQ 扫码解出的 AppSecret 为空，拒绝写入")
            end

            openid = data["user_openid"]?.try(&.as_s?).to_s.strip
            # 运行期 Qqbot 入站 InboundMessage.peer 编码为 c2c:<user_openid>；
            # Landing 以 creator 原样写 bindings[].peer——必须带 c2c: 前缀
            # 才与 owner-only 绑定路由一致（平台未返回 openid 则不建绑定，fail-closed）。
            @creator = openid.empty? ? nil : "c2c:#{openid}"
            @credentials = {"app_id" => app_id, "app_secret" => secret}
            PollOutcome.new(PollStatus::Authorized)
          end

          private def post_json_checked(path : String, payload : Hash(String, JSON::Any)) : JSON::Any
            result = begin
              @transport.post_json("#{BIND_BASE}#{path}", payload, HTTP_TIMEOUT_S)
            rescue ex
              raise RegistrationError.new("QQ #{path} 连接失败：#{ex.class.name}")
            end
            unless result.status >= 200 && result.status < 300
              raise RegistrationError.new("QQ #{path} HTTP #{result.status}")
            end
            begin
              JSON.parse(result.body)
            rescue
              raise RegistrationError.new("QQ #{path} 返回非 JSON")
            end
          end
        end
      end
    end
  end
end
