require "yaml"
require "uri"

module Sebas
  module Tools
    module Web
      # `web.*` 配置值对象与校验（M7.6-WP1 #481；契约 web-search-fetch.md §7）。
      #
      # 分层约定：本文件只依赖 stdlib（yaml/uri），不 require
      # `src/platform/config/`，避免工具面反向依赖平台配置层。YAML 宏只用于
      # 反序列化字段，校验一律是纯函数（`Config.validate`），因此可以在不构造
      # YAML 的前提下对值对象直接断言。
      #
      # 两个能力（search / fetch）独立启用且默认关闭：默认关闭是安全边界本身，
      # 不是「等实现了再打开」的占位。
      class Config
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter search : SearchConfig = SearchConfig.new
        getter fetch : FetchConfig = FetchConfig.new
        getter limits : LimitsConfig = LimitsConfig.new
        getter cache : CacheConfig = CacheConfig.new

        def initialize
        end

        # 纯函数校验：返回错误列表，空数组 = 合法。加载期与热更新「先验后换」
        # 共用，不在本方法内 raise（拒启由 Loader 负责）。
        def validate : Array(String)
          errors = [] of String
          search.validate(errors)
          fetch.validate(errors)
          limits.validate(errors)
          cache.validate(errors)
          errors
        end
      end

      # `web.search`：SearXNG 地址属运维配置，允许私网；但仍必须是绝对
      # http(s) URL，禁止 userinfo/query/fragment。
      class SearchConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter? enabled : Bool = false
        getter provider : String = "searxng"
        getter searxng : SearxngConfig = SearxngConfig.new

        def initialize
        end

        def validate(errors : Array(String)) : Nil
          unless provider == "searxng"
            errors << "web.search.provider 目前只支持 searxng（got '#{provider}'）"
          end
          searxng.validate(errors, required: enabled?)
        end
      end

      class SearxngConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter base_url : String?
        getter categories : String = "general"
        getter language : String = "zh-CN"
        getter timeout_ms : Int32 = 8_000

        def initialize
        end

        def validate(errors : Array(String), required : Bool) : Nil
          url = base_url
          if url.nil? || url.strip.empty?
            errors << "web.search.searxng.base_url 缺失（web.search.enabled=true 时必填）" if required
          else
            UrlRules.validate_absolute(url, "web.search.searxng.base_url", errors)
          end
          RangeRules.within(errors, "web.search.searxng.timeout_ms", timeout_ms, 100, 600_000)
        end
      end

      # `web.fetch`：模型给的 URL 是不可信输入，这里的每个字段最终都会被
      # TransportGuard 当作硬限制使用，因此必须有上界而不是「正整数即可」。
      class FetchConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter? enabled : Bool = false
        getter timeout_ms : Int32 = 10_000
        getter max_response_bytes : Int32 = 1_048_576
        getter max_chars : Int32 = 20_000
        getter max_redirects : Int32 = 3
        getter user_agent : String = "Sebas/0.2"
        getter accept_language : String = "zh-CN,zh;q=0.9,en;q=0.8"
        getter allowed_hosts : Array(String) = [] of String
        getter blocked_hosts : Array(String) = [] of String

        def initialize
        end

        def validate(errors : Array(String)) : Nil
          RangeRules.within(errors, "web.fetch.timeout_ms", timeout_ms, 100, 600_000)
          # 1 KiB ~ 64 MiB：低于 1 KiB 抓不到任何真实页面，高于 64 MiB 已超出
          # 「抓正文」的用途，属配置事故而非合法需求。
          RangeRules.within(errors, "web.fetch.max_response_bytes", max_response_bytes, 1_024, 67_108_864)
          RangeRules.within(errors, "web.fetch.max_chars", max_chars, 100, 1_000_000)
          RangeRules.within(errors, "web.fetch.max_redirects", max_redirects, 0, 10)
          TextRules.header_value(errors, "web.fetch.user_agent", user_agent, required: true)
          TextRules.header_value(errors, "web.fetch.accept_language", accept_language, required: false)
          HostListRules.validate(errors, "web.fetch.allowed_hosts", allowed_hosts)
          HostListRules.validate(errors, "web.fetch.blocked_hosts", blocked_hosts)
        end
      end

      class LimitsConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter max_concurrent : Int32 = 4
        getter requests_per_minute : Int32 = 30

        def initialize
        end

        def validate(errors : Array(String)) : Nil
          RangeRules.within(errors, "web.limits.max_concurrent", max_concurrent, 1, 32)
          RangeRules.within(errors, "web.limits.requests_per_minute", requests_per_minute, 1, 600)
        end
      end

      class CacheConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter? enabled : Bool = true
        getter ttl_minutes : Int32 = 15
        getter max_entries : Int32 = 256
        getter max_total_bytes : Int32 = 33_554_432

        def initialize
        end

        # 缓存配置指纹（M7.6-WP4 #484）：装配方用它判断「要不要重建缓存实例」。
        # 每 turn 新建一个缓存等于永远不命中，所以缓存要跨 turn 复用——但配置
        # 改了就必须换新实例，否则旧上限/TTL 会继续生效。
        def fingerprint : String
          "#{enabled?}|#{ttl_minutes}|#{max_entries}|#{max_total_bytes}"
        end

        def validate(errors : Array(String)) : Nil
          RangeRules.within(errors, "web.cache.ttl_minutes", ttl_minutes, 1, 1_440)
          RangeRules.within(errors, "web.cache.max_entries", max_entries, 1, 10_000)
          RangeRules.within(errors, "web.cache.max_total_bytes", max_total_bytes, 1_048_576, 1_073_741_824)
        end
      end

      # 数值上界校验：只在值对象上判「正数且有上界」，不猜业务语义。
      module RangeRules
        extend self

        def within(errors : Array(String), name : String, value : Int32,
                   low : Int32, high : Int32) : Nil
          return if low <= value <= high

          errors << "#{name} 必须在 #{low}..#{high} 之间（got #{value}）"
        end
      end

      module TextRules
        extend self

        # 请求头值：非空（按需）、无控制字符、长度有上界。CR/LF 必须在加载期
        # 就被拦掉，否则配置一个换行就等于允许头注入。
        def header_value(errors : Array(String), name : String, value : String,
                         required : Bool) : Nil
          if value.strip.empty?
            errors << "#{name} 不能为空" if required
            return
          end
          if value.matches?(/[[:cntrl:]]/)
            errors << "#{name} 不能包含控制字符（含 CR/LF）"
          end
          errors << "#{name} 长度不能超过 256（got #{value.size}）" if value.size > 256
        end
      end

      module UrlRules
        extend self

        # 绝对 http(s) URL，禁止 userinfo、query、fragment。
        # 私网地址在这里不判——SearXNG 允许运维部署在内网，私网禁令只针对
        # 模型给的 URL（见 TransportGuard）。
        def validate_absolute(raw : String, name : String, errors : Array(String)) : Nil
          uri = URI.parse(raw)
          unless uri.scheme.in?("http", "https")
            errors << "#{name} 必须是绝对 http(s) URL（got '#{raw}'）"
            return
          end
          errors << "#{name} 不能包含 userinfo" unless uri.userinfo.nil?
          errors << "#{name} 不能包含 query" unless uri.query.nil?
          errors << "#{name} 不能包含 fragment" unless uri.fragment.nil?

          host = uri.host
          if host.nil? || host.strip.empty?
            errors << "#{name} 缺少 host"
          elsif !HostRules.valid?(host)
            errors << "#{name} 的 host 不是合法主机名或 IP 字面量（got '#{host}'）"
          end
        rescue URI::Error
          errors << "#{name} 不是合法 URL（got '#{raw}'）"
        end
      end

      module HostRules
        extend self

        # 精确 host：小写字母数字、`-`/`.` 分隔、不以 `-` 或 `.` 起止；
        # 或 IP 字面量。不接受通配符、端口、路径与尾随点。
        def valid?(host : String) : Bool
          return false if host.empty? || host.size > 253
          return true if IpLiteral.parse(host) != nil

          return false if host.ends_with?('.') || host.starts_with?('.')
          return false if host.includes?(':') || host.includes?('/')

          host.matches?(/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z/)
        end
      end

      # host 列表：只做精确匹配，因此加载期就拒绝通配符与后缀写法，
      # 避免「写 `example.com` 以为放行子域」的误会。
      module HostListRules
        extend self

        def validate(errors : Array(String), name : String, hosts : Array(String)) : Nil
          seen = Set(String).new
          hosts.each do |raw|
            host = raw.strip.downcase
            if host.empty?
              errors << "#{name} 不能包含空 host"
              next
            end
            if raw != host
              errors << "#{name} 的 host 必须是小写且无首尾空白（got '#{raw}'）"
            end
            if host.starts_with?('.') || host.starts_with?('*') || host.includes?('*')
              errors << "#{name} 只接受精确 host，不支持通配或后缀（got '#{raw}'）"
              next
            end
            errors << "#{name} 的 host 非法（got '#{raw}'）" unless HostRules.valid?(host)
            errors << "#{name} 重复声明 '#{host}'" unless seen.add?(host)
          end
        end
      end
    end
  end
end

require "./ip_literal"
