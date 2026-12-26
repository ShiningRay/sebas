require "./bounded_retrieval"
require "../../platform/store/store"

# 受控记忆 FTS5 检索适配（M12.7-WP2 #1155，契约 §6）：
# 把 Store 的只读记忆检索放到 BoundedRetrieval 之后；查询/结果内容不进诊断，
# 结果标识 `kind:key` 可用于 ContextBuilderOutput.referenced_memory_ids。
module Sebas
  module Context
    class MemoryRetrieval
      getter limits : RetrievalLimits

      def initialize(@store : ::Sebas::Platform::Store::Store,
                     @limits : RetrievalLimits = RetrievalLimits.new,
                     @kind : String? = nil,
                     @owner_agent : String? = nil)
        @retrieval = BoundedRetrieval.new(@limits)
      end

      def search(query : String) : RetrievalOutcome
        @retrieval.search(query) do |value|
          rows = @store.search_memory(value, limit: @limits.max_result_entries,
            kind: @kind, owner_agent: @owner_agent)
          rows.map do |row|
            MemoryEntryView.new(
              id: "#{row.kind}:#{row.key}",
              kind: row.kind,
              content: row.body,
              source: "fts5",
            )
          end
        end
      end

      def calls_used : Int32
        @retrieval.calls_used
      end

      def cache_entries : Int32
        @retrieval.cache_entries
      end

      def cache_bytes : Int32
        @retrieval.cache_bytes
      end
    end
  end
end
