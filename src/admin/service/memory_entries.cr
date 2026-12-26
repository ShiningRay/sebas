# frozen_string_literal: true

# 管理面 memory.entries.list（记忆索引条目）的唯一语义实现：
# 与模型侧 memory.search 同用 Store#search_memory 的 FTS 口径；无 query 时
# 列出索引中的非会话条目（memory.save / note）。供 Web 记忆 tab 展示与搜索
# memory.save 写进 FTS 的内容——五层 Markdown 由 memory.list/read 管。
# IPC 与 HTTP 复用同一服务层与 Commands 执行体，传输层只做编解码。
require "json"
require "../../platform/config/reload"
require "../../platform/store/store"
require "./command_params"
require "./memory"
require "./result"

module Sebas
  module Admin
    module Service
      class MemoryEntriesService
        include CommandParams

        DEFAULT_LIMIT   =  50
        MAX_LIMIT       = 100
        MAX_QUERY_CHARS = 200

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @config_provider : Proc(::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get })
        end

        # GET memory.entries.list {agent_id, query?, kind?, limit?, offset?}
        # → {agent_id, query, kind, limit, offset, total, truncated, entries[]}。
        def list(params : Params) : Result
          agent_id = resolve_agent(params)
          return agent_id if agent_id.is_a?(Result)
          query = query_param(params)
          return query if query.is_a?(Result)
          kind = kind_param(params)
          return kind if kind.is_a?(Result)
          limit = limit_param(params)
          return limit if limit.is_a?(Result)
          offset = offset_param(params)
          return offset if offset.is_a?(Result)
          execute(agent_id.as(String), query.as(String?), kind.as(String?), limit.as(Int32), offset.as(Int32))
        end

        private def execute(agent_id : String, query : String?, kind : String?,
                            limit : Int32, offset : Int32) : Result
          rows, total = if q = query
                          {
                            @store.search_memory(q, limit + 1, kind: kind, owner_agent: agent_id, offset: offset),
                            @store.search_memory_count(q, kind: kind, owner_agent: agent_id),
                          }
                        else
                          {
                            @store.memory_entries(kind: kind, owner_agent: agent_id, limit: limit + 1, offset: offset),
                            @store.memory_entries_count(kind: kind, owner_agent: agent_id),
                          }
                        end
          truncated = rows.size > limit
          visible = truncated ? rows.first(limit) : rows
          Result.ok({
            "agent_id"  => JSON::Any.new(agent_id),
            "query"     => query ? JSON::Any.new(query) : JSON::Any.new(nil),
            "kind"      => kind ? JSON::Any.new(kind) : JSON::Any.new(nil),
            "limit"     => JSON::Any.new(limit),
            "offset"    => JSON::Any.new(offset),
            "total"     => JSON::Any.new(total),
            "truncated" => JSON::Any.new(truncated),
            "entries"   => JSON::Any.new(visible.map do |row|
              JSON::Any.new({
                "kind" => JSON::Any.new(row.kind),
                "key"  => JSON::Any.new(row.key),
                "body" => JSON::Any.new(row.body),
              } of String => JSON::Any)
            end),
          })
        end

        private def resolve_agent(params : Params) : String | Result
          raw = params["agent_id"]?
          return Result.invalid("agent_id is required") if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("agent_id must be a string") if value.nil?
          agent_id = value.strip
          return Result.invalid("agent_id is required") if agent_id.empty?
          unless agent_id.size <= MemoryService::AGENT_ID_MAX && MemoryService::AGENT_ID_RE.matches?(agent_id)
            return Result.invalid(
              "invalid agent_id: #{agent_id.inspect} (expected #{MemoryService::AGENT_ID_RE.source}, max #{MemoryService::AGENT_ID_MAX} chars)")
          end
          config = @config_provider.call
          return Result.failure("not_found: agent '#{agent_id}'", 404) unless config.agents.has_key?(agent_id)
          agent_id
        end

        private def query_param(params : Params) : String? | Result
          raw = params["query"]?
          return if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("query must be a string") if value.nil?
          query = value.strip
          return if query.empty?
          if query.size > MAX_QUERY_CHARS
            return Result.invalid("query must be at most #{MAX_QUERY_CHARS} characters")
          end
          query
        end

        private def kind_param(params : Params) : String? | Result
          raw = params["kind"]?
          return if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("kind must be a string") if value.nil?
          kind = value.strip
          return if kind.empty?
          return Result.invalid("memory.entries.list 不支持保留 kind=session") if kind == "session"
          kind
        end

        private def limit_param(params : Params) : Int32 | Result
          raw = params["limit"]?
          return DEFAULT_LIMIT if raw.nil? || raw.raw.nil?
          value = integer_value(raw)
          unless value && value >= 1 && value <= MAX_LIMIT
            return Result.invalid("limit must be an integer between 1 and #{MAX_LIMIT}")
          end
          value.to_i32
        end

        private def offset_param(params : Params) : Int32 | Result
          raw = params["offset"]?
          return 0 if raw.nil? || raw.raw.nil?
          value = integer_value(raw)
          unless value && value >= 0 && value <= Int32::MAX
            return Result.invalid("offset must be a non-negative integer")
          end
          value.to_i32
        end

        private def integer_value(raw : JSON::Any) : Int64?
          raw.raw.as?(Int64) || raw.raw.as?(Int32).try(&.to_i64)
        end
      end
    end
  end
end
