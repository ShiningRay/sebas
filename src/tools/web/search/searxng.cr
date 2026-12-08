require "http/client"
require "json"
require "uri"
require "./provider"
require "../config"

module Sebas
  module Tools
    module Web
      module Search
        # 一次 GET 的原始结果：只保留状态码与正文，provider 负责解释。
        record TransportResponse, status : Int32, body : String

        # HTTP 语义的最小注入面。测试用它把 fixture 正文喂进来，生产用
        # `HttpTransport`。不让 provider 直接持有 `HTTP::Client` 是为了让
        # 「超时 / 连不上 / 非法 JSON」这几条失败分支可确定性复现。
        abstract class Transport
          abstract def get(url : URI, timeout : Time::Span) : TransportResponse
        end

        class HttpTransport < Transport
          def get(url : URI, timeout : Time::Span) : TransportResponse
            client = ::HTTP::Client.new(url)
            client.connect_timeout = timeout
            client.read_timeout = timeout
            begin
              response = client.get(url.request_target,
                headers: ::HTTP::Headers{"Accept" => "application/json"})
              TransportResponse.new(response.status_code, response.body)
            ensure
              client.close
            end
          end
        end

        # SearXNG JSON API provider（契约 §8）。
        #
        # 错误码只取契约 §12 的闭集：不可达 → provider_unavailable；未开 JSON
        # 或响应不是 JSON → provider_configuration_error；429 → rate_limited；
        # 超时 → timeout。**不自动重试**（§12 明写限流不重试；其余错误同样交给
        # 上一层决定，工具层不自行重试）。
        #
        # 错误信息里不带搜索词、也不带完整 URL：契约 §13 禁止把 query 写进日志，
        # 错误文本会进日志与 tool result，同样按敏感处理。
        class Searxng < Provider
          ID = "searxng"
          # 契约 §6.2：count 上限 10；provider 侧也按这个上界切片。
          MAX_RESULTS = 10

          def initialize(@config : Config, @transport : Transport = HttpTransport.new)
          end

          def id : String
            ID
          end

          # 有效配置指纹（§9.3）：base_url / categories / language 变了就必须换
          # 缓存键，否则新配置会读到旧实例的结果。
          def fingerprint : String
            cfg = @config.search.searxng
            "#{ID}|#{cfg.base_url}|#{cfg.categories}|#{cfg.language}"
          end

          def search(query : SearchQuery) : NormalizedSearchResult
            base = @config.search.searxng.base_url
            if base.nil? || base.strip.empty?
              raise SearchError.new("provider_configuration_error",
                "web.search.searxng.base_url 未配置")
            end

            response = request(build_uri(base, query))
            interpret(response, query.count)
          end

          private def request(url : URI) : TransportResponse
            @transport.get(url, @config.search.searxng.timeout_ms.milliseconds)
          rescue ::IO::TimeoutError
            raise SearchError.new("timeout", "SearXNG 请求超时")
          rescue ::Socket::Error | ::OpenSSL::SSL::Error | ::IO::Error
            raise SearchError.new("provider_unavailable", "SearXNG 不可达")
          end

          private def build_uri(base : String, query : SearchQuery) : URI
            uri = URI.parse(base.rstrip("/") + "/search")
            params = URI::Params.new
            params["q"] = query.text
            params["format"] = "json"
            params["categories"] = @config.search.searxng.categories
            language = query.language || @config.search.searxng.language
            params["language"] = language unless language.empty?
            if range = query.time_range
              params["time_range"] = range
            end
            uri.query = params.to_s
            uri
          end

          private def interpret(response : TransportResponse, count : Int32) : NormalizedSearchResult
            case response.status
            when 200
              NormalizedSearchResult.new(parse_results(response.body, count))
            when 403
              raise SearchError.new("provider_configuration_error",
                "SearXNG 拒绝了请求（403）：实例未开启 JSON 输出，检查 searxng 配置 search.formats 是否包含 json")
            when 429
              raise SearchError.new("rate_limited", "SearXNG 限流（429），不自动重试")
            when 400..499
              raise SearchError.new("provider_configuration_error",
                "SearXNG 返回 #{response.status}：请求参数被拒绝")
            else
              raise SearchError.new("provider_unavailable",
                "SearXNG 返回 #{response.status}")
            end
          end

          private def parse_results(body : String, count : Int32) : Array(SearchResult)
            parsed = begin
              JSON.parse(body)
            rescue JSON::ParseException
              raise SearchError.new("provider_configuration_error",
                "SearXNG 返回体不是 JSON：确认实例已开启 json 格式")
            end
            raw = parsed["results"]?
            unless raw && (items = raw.as_a?)
              raise SearchError.new("provider_configuration_error", "SearXNG 响应缺少 results 数组")
            end

            # 多要的结果在这里切掉；「有没有被切」由工具层用原始条数判定 truncated。
            items.first(count).map do |item|
              hash = item.as_h?
              next SearchResult.new("", "", "", "") unless hash

              SearchResult.new(
                text(hash["title"]?),
                text(hash["url"]?),
                text(hash["content"]?),
                text(hash["engine"]?),
              )
            end
          end

          # 缺字段 / null / 非字符串一律留空串，不编造（§8）。
          private def text(node : JSON::Any?) : String
            return "" if node.nil?

            node.as_s? || ""
          end
        end
      end
    end
  end
end
