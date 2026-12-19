require "json"

module Sebas
  module Tools
    module Web
      # 搜索 provider 抽象与规范化值对象（M7.6-WP3 #483；契约 web-search-fetch.md §8）。
      #
      # 分层的理由：provider 负责「把某个后端的响应翻译成统一形状 + 统一错误码」，
      # 工具负责「参数校验、缓存、不可信标记、日志」。这样接 Brave/Tavily/Exa
      # 时只加一个 provider 实现，工具、缓存键、失败语义都不用动。
      #
      # 首版只实现 SearXNG。契约里的扩展位是**这层抽象**，不是几个空桩类——
      # 没有实现就写明没有，不假装存在。
      module Search
        # provider 统一错误。`code` 取契约 §12 的短码
        # （provider_unavailable / provider_configuration_error / rate_limited /
        # timeout），由工具层原样转成 `ToolResult.fail("#{code}: ...", code, category)`（M10-WP1）。
        class SearchError < ::Exception
          getter code : String

          def initialize(@code : String, message : String)
            super(message)
          end
        end

        # 一次搜索的规范化参数。`text` 由调用方去过首尾空白并做过长度校验；
        # `language` 为 nil 表示用 provider 配置里的默认值。
        record SearchQuery, text : String, count : Int32, language : String?, time_range : String?

        # 结果条目：四个字段都保持字符串，缺字段留空串。
        # 「缺字段留空不编造」（§8）是硬约束：摘要缺失就空着，不拿标题拼一段
        # 假摘要——那会让模型把编出来的话当检索证据。
        record SearchResult, title : String, url : String, snippet : String, engine : String do
          def to_json(json : JSON::Builder) : Nil
            json.object do
              json.field "title", title
              json.field "url", url
              json.field "snippet", snippet
              json.field "engine", engine
            end
          end
        end

        # provider 返回的规范化结果。`truncated` 由工具层按 count 判定，不进这里。
        record NormalizedSearchResult, results : Array(SearchResult)

        # provider 健康度（§8 的 `health?`）：首版不做网络探测，只报告配置是否
        # 具备发起搜索的条件。真正的可达性由失败矩阵在现场给出。
        record ProviderHealth, ok : Bool, detail : String?

        # 搜索 provider 接口。`id` 参与缓存键与输出标记，必须稳定。
        abstract class Provider
          abstract def id : String
          abstract def search(query : SearchQuery) : NormalizedSearchResult

          # 有效 provider 配置指纹：参与缓存键，配置变了就必须换键（§9.3）。
          # 由各 provider 决定「哪些字段会影响结果」——这是 provider 的知识，
          # 不该让工具层猜。
          abstract def fingerprint : String

          def health : ProviderHealth
            ProviderHealth.new(true, nil)
          end
        end
      end
    end
  end
end
