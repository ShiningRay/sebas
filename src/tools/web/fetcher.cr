require "http"
require "uri"
require "../../log"
require "./config"
require "./cache"
require "./extractor"
require "./transport_guard"

module Sebas
  module Tools
    module Web
      FetchLog = ::Sebas::Log.for("tools.web.fetch")

      # 抓取失败：`code` 是契约 §12 失败矩阵里的稳定短码（进工具输出与日志），
      # `message` 面向人读。两者分开，调用方才能按码分流而不是匹配中文。
      class FetchError < ::Exception
        getter code : String

        def initialize(@code : String, message : String)
          super(message)
        end
      end

      # 一次抓取的结果。`truncated` 与 `source_truncated` 独立：前者是本次
      # `max_chars` 切片造成，后者是响应本身超过 `max_response_bytes`（尾巴
      # 从未被读过，后续更大的 `max_chars` 也补不回来）。
      record FetchResult,
        requested_url : String,
        final_url : String,
        status : Int32,
        content_type : String,
        title : String?,
        extractor : String,
        source_truncated : Bool,
        truncated : Bool,
        cached : Bool,
        text : String

      # HTTP 抓取 + 提取 + 缓存（M7.6-WP2 #482；契约 §6.3、§9.2、§9.3）。
      #
      # 连接必须走 TransportGuard#connect：它连的是**已校验**的地址，HTTP 层
      # 不得再解析一次域名（否则检查与连接落在不同解析结果上，DNS rebinding
      # 就绕过去了）。重定向逐跳复检，复用同一个 guard。
      class Fetcher
        TEXT_PLAIN       = "text/plain"
        TEXT_HTML        = "text/html"
        APPLICATION_JSON = "application/json"
        SUPPORTED        = [TEXT_HTML, TEXT_PLAIN, APPLICATION_JSON]

        # 模型给的 max_chars 上界（契约 §6.3）；配置文件里的上限另有一套，
        # 两者取小——配置是运维能收紧的天花板。
        MAX_CHARS_FLOOR = 50_000

        # 逐跳循环里的占位值：真值由 `from_io` 块写入。用具名常量而不是
        # `nil` + `not_nil!`，避免 Lint/NotNil 与类型收窄两处麻烦。
        EMPTY_OUTCOME     = {0, ::HTTP::Headers.new, "", false, nil.as(String?)}
        MAX_CHARS_CEILING = 1

        # 连接函数可注入：与 TransportGuard 的 resolver 注入同一条理由——
        # 单测要能在「目标判定为公网」的同时连到本机桩服务，否则缓存命中
        # 这种路径只能靠真外网才测得到。生产默认走 guard 的钉扎连接。
        alias Opener = Proc(Target, IO)

        getter guard : TransportGuard
        getter cache : FetchCache

        def initialize(@config : Config, guard : TransportGuard? = nil, cache : FetchCache? = nil,
                       opener : Opener? = nil)
          @guard = guard || TransportGuard.new(@config.fetch)
          @cache = cache || FetchCache.new(@config.cache)
          @opener = opener
        end

        # `max_chars` 为 nil 时取配置值；显式传入则校验 1–50000 且不超过
        # 配置上限，越界一律 `invalid_argument`（不静默夹紧：夹紧会让模型
        # 以为自己拿到了完整的更大片段）。
        def fetch(url : String, max_chars : Int32? = nil) : FetchResult
          started = Time.instant
          fetch_inner(url, max_chars, started)
        rescue ex : FetchError
          # 失败也留一行（状态=短码），但只带 host：URL 的 path/query 属敏感内容
          # （契约 §13），失败现场同样不写。
          FetchLog.warn { "web.fetch host=#{log_host(url)} status=#{ex.code}" }
          raise ex
        end

        private def fetch_inner(url : String, max_chars : Int32?, started : Time::Instant) : FetchResult
          limit = resolve_limit(max_chars)
          target = resolve_target(url)
          cache_key = FetchCache.key_for(normalized_url(target), Extractor::VERSION)

          if hit = @cache.fetch(cache_key)
            return log_and_return(build_result(target, target.url, 200, hit.content_type, hit.title,
              hit.extractor, hit.source_truncated, hit.text, limit, cached: true), started)
          end

          status, headers, body, source_truncated, final_target = perform(target)
          content_type = media_type(headers["Content-Type"]?)
          unless SUPPORTED.includes?(content_type)
            raise FetchError.new("unsupported_content_type",
              "不支持的 Content-Type：#{content_type.empty? ? "(缺失)" : content_type}")
          end

          title, text, extractor = transform(content_type, body)
          # 非 2xx 走透明回传（例如无 Location 的 302），空正文不算提取失败；
          # 只有成功响应提取不出正文时才按契约 §9.2 报 `empty_extraction`。
          if text.strip.empty? && status >= 200 && status < 300
            raise FetchError.new("empty_extraction", "正文提取为空，可能需要 JavaScript 渲染")
          end

          store(cache_key, target, content_type, title, extractor, source_truncated, text)
          log_and_return(build_result(target, final_target.url, status, content_type, title,
            extractor, source_truncated, text, limit, cached: false), started)
        end

        # 契约 §13 只许记 host/状态/耗时/字节数/双截断标志/是否缓存——不记
        # URL 的 path 与 query、不记正文、不记响应头。
        private def log_and_return(result : FetchResult, started : Time::Instant) : FetchResult
          elapsed = (Time.instant - started).total_milliseconds.round.to_i64
          FetchLog.info do
            "web.fetch host=#{host_of(result.requested_url)} status=#{result.status} " \
            "elapsed_ms=#{elapsed} bytes=#{result.text.bytesize} " \
            "source_truncated=#{result.source_truncated} truncated=#{result.truncated} " \
            "cached=#{result.cached}"
          end
          result
        end

        private def log_host(url : String) : String
          URI.parse(url).host || "(unknown)"
        rescue
          "(unknown)"
        end

        private def host_of(url : String) : String
          log_host(url)
        end

        private def resolve_limit(raw : Int32?) : Int32
          limit = raw || @config.fetch.max_chars
          if limit < 1 || limit > MAX_CHARS_FLOOR
            raise FetchError.new("invalid_argument", "max_chars 须在 1–#{MAX_CHARS_FLOOR} 之间（got #{limit}）")
          end
          ceiling = @config.fetch.max_chars
          if limit > ceiling
            raise FetchError.new("invalid_argument", "max_chars 超出 web.fetch.max_chars=#{ceiling}")
          end
          limit
        end

        private def resolve_target(url : String) : Target
          @guard.resolve(url)
        rescue ex : GuardError
          raise FetchError.new(normalize_guard_code(ex.reason), ex.message || ex.reason)
        end

        # 逐跳重定向：每跳都用 guard 重新解析并校验（换 host 必须重新判定），
        # 最多 max_redirects 跳。
        #
        # 不用 `HTTP::Client#exec`：它走连接池并接管 IO 生命周期，拿到的
        # `Response#body_io` 是 nil。这里自己写请求行，并用 `from_io` 的**块形式**
        # 读响应——无块形式会先 `consume_body_io` 把正文读空。
        private def perform(start : Target) : Tuple(Int32, HTTP::Headers, String, Bool, Target)
          target = start
          hops = 0
          loop do
            io = open_safely(target)
            outcome = EMPTY_OUTCOME
            begin
              write_request(io, target)
              ::HTTP::Client::Response.from_io(io) do |response|
                location = response.headers["Location"]?
                if redirect_status?(response.status_code) && location
                  outcome = {response.status_code, response.headers, "", false, location}
                else
                  body, source_truncated = read_body(response, io)
                  outcome = {response.status_code, response.headers, body, source_truncated, nil}
                end
              end
            rescue ex
              raise translate_transport_error(ex, target)
            ensure
              io.close rescue nil
            end

            status, headers, body, source_truncated, location = outcome
            return {status, headers, body, source_truncated, target} unless location
            hops += 1
            target = redirect_target(target, location, hops)
          end
        end

        private def write_request(io : IO, target : Target) : Nil
          io << "GET " << (target.path.empty? ? "/" : target.path) << " HTTP/1.1\r\n"
          io << "Host: " << target.authority << "\r\n"
          headers.each { |name, value| io << name << ": " << value << "\r\n" }
          io << "Connection: close\r\n\r\n"
          io.flush
        end

        private def translate_transport_error(ex : Exception, target : Target) : Exception
          case ex
          when ::IO::TimeoutError    then FetchError.new("timeout", "请求超时（#{target.host}）")
          when ::Socket::Error       then FetchError.new("transport_error", "连接失败（#{target.host}）：#{ex.message}")
          when ::OpenSSL::SSL::Error then FetchError.new("transport_error", "TLS 错误（#{target.host}）：#{ex.message}")
          else                            ex
          end
        end

        private def redirect_status?(status : Int32) : Bool
          status == 301 || status == 302 || status == 303 || status == 307 || status == 308
        end

        private def redirect_target(target : Target, location : String, hops : Int32) : Target
          @guard.redirect!(target, location, hops)
        rescue ex : GuardError
          raise FetchError.new(normalize_guard_code(ex.reason), ex.message || ex.reason)
        end

        # 连接与请求期的异常在此统一翻译成契约 §12 的短码；IO 泄漏由调用方
        # 的 ensure 收口。
        private def open_safely(target : Target) : IO
          open(target)
        rescue ex : GuardError
          raise FetchError.new(normalize_guard_code(ex.reason), ex.message || ex.reason)
        rescue ::IO::TimeoutError
          raise FetchError.new("timeout", "请求超时（#{target.host}）")
        rescue ex : ::Socket::Error
          raise FetchError.new("transport_error", "连接失败（#{target.host}）：#{ex.message}")
        rescue ex : ::OpenSSL::SSL::Error
          raise FetchError.new("transport_error", "TLS 错误（#{target.host}）：#{ex.message}")
        end

        private def open(target : Target) : IO
          opener = @opener
          opener.nil? ? @guard.connect(target) : opener.call(target)
        end

        private def headers : HTTP::Headers
          headers = HTTP::Headers{
            "User-Agent"      => @config.fetch.user_agent,
            "Accept-Language" => @config.fetch.accept_language,
            "Accept"          => "#{TEXT_HTML},#{TEXT_PLAIN};q=0.9,#{APPLICATION_JSON};q=0.8",
          }
          headers
        end

        # 有 `Content-Length`/`Transfer-Encoding` 时 Crystal 会把响应体包成
        # `body_io`；两者都缺（`Connection: close` 的裸响应）就只能直接从
        # 连接读到 EOF。两条路径都按 `max_response_bytes` 硬截断。
        private def read_body(response : HTTP::Client::Response, io : IO) : Tuple(String, Bool)
          cap = @config.fetch.max_response_bytes
          buffer = Bytes.new(cap + 1)
          read = 0
          source = response.body_io? || io
          while read < buffer.size
            chunk = source.read(buffer[read, buffer.size - read])
            break if chunk.zero?
            read += chunk
          end
          truncated = read > cap
          # 不解码时 `String.new(slice)` 不做校验；`invalid: :skip` 那条重载
          # 会丢掉末尾未配对的多字节字符（400 个汉字读成 399 个），因此这里
          # 先原样构造再 `scrub` 掉非法字节。
          raw = String.new(buffer[0, truncated ? cap : read])
          raw = raw.scrub unless raw.valid_encoding?
          {raw, truncated}
        end

        private def transform(content_type : String, body : String) : Tuple(String?, String, String)
          case content_type
          when TEXT_HTML
            result = Extractor.extract_html(body)
            {result.title, result.text, Extractor::VERSION}
          when APPLICATION_JSON
            {nil, Extractor.normalize_json(body), Extractor::VERSION}
          else
            {nil, Extractor.normalize_text(body), Extractor::VERSION}
          end
        end

        private def build_result(target : Target, final_url : String, status : Int32,
                                 content_type : String, title : String?, extractor : String,
                                 source_truncated : Bool, text : String, limit : Int32,
                                 cached : Bool) : FetchResult
          truncated = text.size > limit
          FetchResult.new(
            requested_url: target.url,
            final_url: final_url,
            status: status,
            content_type: content_type,
            title: title,
            extractor: extractor,
            source_truncated: source_truncated,
            truncated: truncated,
            cached: cached,
            text: truncated ? text[0, limit] : text
          )
        end

        private def store(key : String, target : Target, content_type : String, title : String?,
                          extractor : String, source_truncated : Bool, text : String) : Nil
          return unless @config.cache.enabled?
          return if private_target?(target)

          @cache.store(key, FetchCache::Entry.new(text, content_type, title, extractor,
            source_truncated, Time.instant))
        end

        # 本机/私网/链路本地目标不缓存：这些地址指向内网服务，把内容留在
        # 进程里既无收益也不符合契约 §9.3。
        private def private_target?(target : Target) : Bool
          target.addrs.any? do |addr|
            literal = IpLiteral.parse(addr.address)
            literal.nil? ? true : IpLiteral.private?(literal)
          end
        end

        private def normalized_url(target : Target) : String
          "#{target.scheme}://#{target.authority}#{target.path}"
        end

        private def media_type(raw : String?) : String
          return "" if raw.nil?

          raw.split(';', 2).first.strip.downcase
        end

        private def target_timeout : Time::Span
          @config.fetch.timeout_ms.milliseconds
        end

        private def connect_timeout(target : Target) : Time::Span
          timeout = target_timeout
          timeout > 5.seconds ? 5.seconds : timeout
        end

        # GuardError 的短码原样透出，只有少数需要按契约改名。
        private def normalize_guard_code(reason : String) : String
          case reason
          when "address_private", "address_unparsable"                      then "blocked_address"
          when "too_many_redirects", "invalid_redirect"                     then "blocked_redirect"
          when "scheme_downgrade"                                           then "blocked_redirect"
          when "scheme_not_allowed", "host_missing", "userinfo_not_allowed" then "invalid_url"
          else                                                                   reason
          end
        end
      end
    end
  end
end
