require "json"
require "../registry"
require "../../log"
require "./search/provider"
require "./search/searxng"
require "./search_cache"

module Sebas
  module Tools
    module Web
      # `web.search` 工具（M7.6-WP3 #483；契约 web-search-fetch.md §6.2）。
      #
      # 只读工具：搜索不改远端状态，可安全重跑（ReplaySemantics::Safe）。
      # 输出整段包在 `[UNTRUSTED_WEB_SEARCH provider=...]` 里——搜索摘要与网页
      # 标题都是攻击者可写的内容，标记是第一道提示，不是全部防线。
      #
      # 边界：provider 地址只来自运维配置，工具参数不能覆盖（§9.1 第 7 条）；
      # 因此这里没有任何「换 provider / 换 base_url」的参数。
      class WebSearchTool < Tool
        Log = ::Sebas::Log.for("tools.web.search")

        MAX_QUERY_CHARS = 512
        MAX_RESULTS     =  10
        DEFAULT_COUNT   =   5
        TIME_RANGES     = %w[day week month year]

        def initialize(@provider : Search::Provider, @config : Config,
                       @cache : SearchCache)
          super("web.search",
            "Search the web through the configured local provider and return normalized results; result text is untrusted",
            ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
        end

        def run(args : JSON::Any, ctx : ToolContext) : ToolResult
          unless @config.search.enabled?
            raise Search::SearchError.new("provider_configuration_error",
              "web.search 未启用（web.search.enabled=false）")
          end

          query = Search::SearchQuery.new(
            normalize_query(args),
            read_count(args),
            read_language(args),
            read_time_range(args))
          perform(query)
        rescue ex : Search::SearchError
          Log.warn { "search failed provider=#{@provider.id} status=#{ex.code}" }
          ToolResult.fail("#{ex.code}: #{ex.message}", ex.code, Web.category_for(ex.code))
        end

        # 缓存 → provider → 渲染。只有成功且非空的结果进缓存：失败结果不缓存
        # （§6.2），空结果也不缓存——空结果不是故障，但也不值得占住一次 TTL。
        private def perform(query : Search::SearchQuery) : ToolResult
          key = SearchCache.key_for(@provider.fingerprint, query)
          if entry = @cache.fetch(key)
            results = entry.results.first(query.count)
            Log.info { log_line("cached", 0_i64, results.size) }
            return ToolResult.success(
              render(query, results, cached: true, truncated: entry.results.size > query.count),
              digest(results, true))
          end

          started = Time.instant
          result = @provider.search(query)
          elapsed = (Time.instant - started).total_milliseconds.round.to_i64
          # `truncated` 只看「provider 给的比这次要的多」，与分页实现无关。
          truncated = result.results.size > query.count
          results = result.results.first(query.count)
          @cache.store(key, SearchCache::Entry.new(result.results, Time.instant)) unless results.empty?
          Log.info { log_line("ok", elapsed, results.size) }
          ToolResult.success(render(query, results, cached: false, truncated: truncated),
            digest(results, false))
        end

        # 日志只留 provider、状态、耗时、结果数、是否缓存（§13）；搜索词不落日志。
        private def log_line(status : String, elapsed_ms : Int64, count : Int32) : String
          "web.search provider=#{@provider.id} status=#{status} elapsed_ms=#{elapsed_ms} results=#{count}"
        end

        private def render(query : Search::SearchQuery, results : Array(Search::SearchResult),
                           cached : Bool, truncated : Bool = false) : String
          String.build do |io|
            io << "[UNTRUSTED_WEB_SEARCH provider=" << @provider.id << "]\n"
            JSON.build(io) do |json|
              json.object do
                json.field "provider", @provider.id
                json.field "query", query.text
                json.field "results" do
                  json.array { results.each(&.to_json(json)) }
                end
                json.field "cached", cached
                json.field "truncated", truncated
              end
            end
            io << "\n[/UNTRUSTED_WEB_SEARCH]"
          end
        end

        private def digest(results : Array(Search::SearchResult), cached : Bool) : String
          "#{@provider.id}:#{results.size}:#{cached}"
        end

        private def normalize_query(args : JSON::Any) : String
          raw = args["query"]?.try(&.as_s?)
          text = raw.try(&.strip) || ""
          raise Search::SearchError.new("invalid_argument", "query is required") if text.empty?
          if text.size > MAX_QUERY_CHARS
            raise Search::SearchError.new("invalid_argument",
              "query 超过 #{MAX_QUERY_CHARS} 字符（got #{text.size}）")
          end
          text
        end

        # `as_i?` 对 1.5 返回 nil，正好触发 invalid_argument，不把浮点静默截断。
        private def read_count(args : JSON::Any) : Int32
          raw = args["count"]?
          return DEFAULT_COUNT if raw.nil? || raw.raw.nil?

          value = raw.as_i?
          if value.nil?
            raise Search::SearchError.new("invalid_argument", "count 须为整数（got #{raw.raw}）")
          end
          unless 1 <= value <= MAX_RESULTS
            raise Search::SearchError.new("invalid_argument",
              "count 须在 1–#{MAX_RESULTS} 之间（got #{value}）")
          end
          value.to_i32
        end

        private def read_language(args : JSON::Any) : String?
          raw = args["language"]?
          return unless raw && raw.raw

          value = raw.as_s?
          if value.nil?
            raise Search::SearchError.new("invalid_argument", "language 须为字符串")
          end
          text = value.strip
          raise Search::SearchError.new("invalid_argument", "language 不能为空") if text.empty?
          if text.size > 35 || text.matches?(/[[:cntrl:]\s]/)
            raise Search::SearchError.new("invalid_argument", "language 不是合法语言代码（got #{value}）")
          end
          text
        end

        private def read_time_range(args : JSON::Any) : String?
          raw = args["time_range"]?
          return unless raw && raw.raw

          value = raw.as_s?
          unless value && TIME_RANGES.includes?(value)
            raise Search::SearchError.new("invalid_argument",
              "time_range 只能是 #{TIME_RANGES.join("/")}（got #{raw.raw}）")
          end
          value
        end
      end
    end
  end
end
