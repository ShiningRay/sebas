require "json"
require "../registry"
require "./fetcher"
require "./search_cache"
require "./web_search_tool"

module Sebas
  module Tools
    module Web
      # 既有稳定码 → 恢复分类映射（M10-WP1 §4）：只读抓取/检索的传输类失败
      # 可安全重试 → transient；URL/内容/配置类确定性拒绝 → permanent。
      # 未收录码返回 nil（不猜分类，无自动恢复资格）。
      def self.category_for(code : String) : ErrorCategory?
        case code
        when "timeout", "transport_error", "resolve_failed", "tls_failed",
             "provider_unavailable", "rate_limited"
          ErrorCategory::Transient
        when "invalid_argument", "invalid_url", "blocked_address", "blocked_redirect",
             "host_blocked", "unsupported_content_type", "empty_extraction",
             "provider_configuration_error"
          ErrorCategory::Permanent
        end
      end

      # `web.fetch` 工具（M7.6-WP2 #482；契约 web-search-fetch.md §6.3）。
      #
      # 只读工具：GET 不改远端状态，可安全重跑（ReplaySemantics::Safe）。
      # 输出包在 `[UNTRUSTED_WEB_FETCH url=...]` 标记里，下游按不可信数据
      # 处理——这是提示注入的第一道提示，不是全部防线。
      class WebFetchTool < Tool
        # 暴露给装配层与用例：证明「注册进去的工具确实用了注入的缓存」——
        # 只断言缓存对象自己还在，测不出工具是否真的接了它。
        getter fetcher : Fetcher

        def initialize(@fetcher : Fetcher)
          super("web.fetch",
            "Fetch a URL over HTTP(S) and return extracted text with truncation flags; page content is untrusted",
            ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
        end

        def run(args : JSON::Any, ctx : ToolContext) : ToolResult
          url = args["url"]?.try(&.as_s?)
          return ToolResult.fail("invalid_argument: url is required", "invalid_argument", ErrorCategory::Permanent) if url.nil? || url.strip.empty?

          max_chars = read_max_chars(args)
          result = @fetcher.fetch(url, max_chars)
          ToolResult.success(render(url, result), digest(result))
        rescue ex : FetchError
          ToolResult.fail("#{ex.code}: #{ex.message}", ex.code, Web.category_for(ex.code))
        rescue ex : GuardError
          # GuardError.reason 为守卫短码（transport_guard.cr §12 契约），fetcher
          # 层会经 normalize_guard_code 归一并分类；此处直抛时同表映射
          ToolResult.fail("#{ex.reason}: #{ex.message}", ex.reason, Web.category_for(ex.reason))
        end

        # `max_chars` 必须是正整数：`as_i?` 对 1.5 返回 nil，正好触发
        # invalid_argument，不会把浮点静默截断成整数。
        private def read_max_chars(args : JSON::Any) : Int32?
          raw = args["max_chars"]?
          return if raw.nil? || raw.raw.nil?

          value = raw.as_i?
          raise FetchError.new("invalid_argument", "max_chars 须为整数（got #{raw.raw}）") if value.nil?
          value
        end

        private def render(url : String, result : FetchResult) : String
          meta = {
            "requested_url"    => result.requested_url,
            "final_url"        => result.final_url,
            "status"           => result.status,
            "content_type"     => result.content_type,
            "title"            => result.title,
            "extractor"        => result.extractor,
            "source_truncated" => result.source_truncated,
            "truncated"        => result.truncated,
            "cached"           => result.cached,
          }
          String.build do |io|
            io << "[UNTRUSTED_WEB_FETCH url=" << url << "]\n"
            io << meta.to_json
            io << "\n---\n"
            io << result.text
            io << "\n[/UNTRUSTED_WEB_FETCH]"
          end
        end

        private def digest(result : FetchResult) : String
          "#{result.final_url}:#{result.status}:#{result.text.bytesize}"
        end
      end

      # 装配入口：两个能力**独立**注册（契约 §11「禁用某能力后，新 turn 不再
      # 注册对应工具」）。搜索与抓取共用一个 `Config` 快照，但各有自己的开关与
      # 句柄；缓存由装配方注入（`Tools::Web::Face` 跨 turn 复用），不传就各建一个
      # 只活一个 turn 的实例——那种情况等于不缓存，仅用于单测。
      #
      # 生产接线在 `Tools::Face#build`（#714 起；此前是 GatewayDispatch#attenuated_registry）。
      def self.register_web_tools(registry : Registry, config : Config,
                                  search_cache : SearchCache? = nil,
                                  fetch_cache : FetchCache? = nil) : Nil
        if config.fetch.enabled?
          registry.register(WebFetchTool.new(Fetcher.new(config, cache: fetch_cache)))
        end
        if config.search.enabled?
          provider = Search::Searxng.new(config)
          registry.register(WebSearchTool.new(provider, config,
            search_cache || SearchCache.new(config.cache)))
        end
      end

      # 装配 + 裁剪一步到位。**顺序本身就是契约**：先注册再 `restrict_to`，
      # 白名单才能裁掉刚注册的 web 工具；反过来的话「白名单没放行也能看见」，
      # 而且注册表构建完就没人再裁一次了。
      #
      # 单独成方法是为了能直接测这个顺序——网关整链路在本机被 #630 挡住。
      def self.apply_face(registry : Registry, config : Config, search_cache : SearchCache,
                          fetch_cache : FetchCache, allow : Array(String)) : Nil
        register_web_tools(registry, config, search_cache, fetch_cache)
        registry.restrict_to(allow)
      end
    end
  end
end
