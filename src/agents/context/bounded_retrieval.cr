require "digest"
require "./contract"
require "../../log"

# 有界 capability/记忆检索宿主闸（M12.7-WP2 #1155，契约 §6 / §11 E6）：
# - 调用次数上限、等待超时、结果条数/查询字节上限、缓存条目/字节上限由宿主统一约束；
# - 缓存键用 SHA-256(query)，缓存逐项拷贝且带字节上界；失败/超时不缓存；
# - 失败默认 fail-closed（ok?=false + 稳定错误码），显式 on_error=builtin 时由
#   FailurePolicy 触发有界回退并在 diagnostics.fallback_used/error_code 可见；
# - 日志/诊断只含错误码/计数/耗时，绝不写查询、异常 message 或正文内容。
module Sebas
  module Context
    RETRIEVAL_STATUS_OK       = "ok"
    RETRIEVAL_STATUS_CACHED   = "cached"
    RETRIEVAL_STATUS_FALLBACK = "fallback"
    RETRIEVAL_STATUS_FAILED   = "failed"

    struct RetrievalLimits
      getter max_calls : Int32
      getter timeout : Time::Span
      getter max_cache_entries : Int32
      getter max_cache_bytes : Int32
      getter max_result_entries : Int32
      getter max_query_bytes : Int32

      def initialize(@max_calls : Int32 = 8,
                     @timeout : Time::Span = 250.milliseconds,
                     @max_cache_entries : Int32 = 64,
                     @max_cache_bytes : Int32 = 65_536,
                     @max_result_entries : Int32 = 20,
                     @max_query_bytes : Int32 = 512)
        validate!
      end

      def validate! : Nil
        if @max_calls < 0
          raise ContractError.new(ERROR_INVALID_INPUT, "retrieval max_calls must not be negative")
        end
        if @timeout <= Time::Span.zero
          raise ContractError.new(ERROR_INVALID_INPUT, "retrieval timeout must be positive")
        end
        if @max_cache_entries < 0 || @max_cache_bytes < 0
          raise ContractError.new(ERROR_INVALID_INPUT, "retrieval cache limits must not be negative")
        end
        if @max_result_entries <= 0
          raise ContractError.new(ERROR_INVALID_INPUT, "retrieval max_result_entries must be positive")
        end
        if @max_query_bytes <= 0
          raise ContractError.new(ERROR_INVALID_INPUT, "retrieval max_query_bytes must be positive")
        end
      end
    end

    struct RetrievalDiagnostics
      getter calls_used : Int32
      getter call_limit : Int32
      getter? cache_hit : Bool
      getter result_count : Int32
      getter? truncated : Bool
      getter error_code : String?
      getter? fallback_used : Bool
      getter fallback_reason : String?
      getter elapsed_ms : Int64
      getter cache_entries : Int32
      getter cache_bytes : Int32

      def initialize(@calls_used : Int32, @call_limit : Int32, @cache_hit : Bool,
                     @result_count : Int32, @truncated : Bool, @error_code : String?,
                     @fallback_used : Bool, @fallback_reason : String?,
                     @elapsed_ms : Int64, @cache_entries : Int32, @cache_bytes : Int32)
      end
    end

    module RetrievalValues
      extend self

      def copy_entry(entry : MemoryEntryView) : MemoryEntryView
        MemoryEntryView.new(entry.id, entry.kind, entry.content, entry.source, entry.tags)
      end

      def copy_entries(entries : Array(MemoryEntryView)) : Array(MemoryEntryView)
        entries.map { |entry| copy_entry(entry) }
      end

      def bytes(entries : Array(MemoryEntryView)) : Int32
        total = 0_i64
        entries.each do |entry|
          total += entry.id.bytesize.to_i64 + entry.kind.bytesize.to_i64 + entry.content.bytesize.to_i64
          if source = entry.source
            total += source.bytesize.to_i64
          end
          entry.tags.each { |tag| total += tag.bytesize.to_i64 }
          return Int32::MAX if total > Int32::MAX
        end
        total.to_i32
      end
    end

    class RetrievalOutcome
      getter status : String
      getter error_code : String?
      getter diagnostics : RetrievalDiagnostics

      def initialize(@status : String, entries : Array(MemoryEntryView),
                     @error_code : String?, @ok : Bool,
                     @diagnostics : RetrievalDiagnostics)
        @entries = RetrievalValues.copy_entries(entries)
      end

      def ok? : Bool
        @ok
      end

      def entries : Array(MemoryEntryView)
        RetrievalValues.copy_entries(@entries)
      end

      def cached? : Bool
        @diagnostics.cache_hit?
      end

      def truncated? : Bool
        @diagnostics.truncated?
      end

      def fallback_used? : Bool
        @diagnostics.fallback_used?
      end

      def calls_used : Int32
        @diagnostics.calls_used
      end

      # 避免误把结果对象整体写日志时泄露查询/正文；只输出状态、计数与安全诊断。
      def inspect(io : IO) : Nil
        io << "#<Sebas::Context::RetrievalOutcome status=" << @status
        io << " ok=" << @ok
        io << " error_code=" << @error_code.inspect
        io << " entries=" << @entries.size
        io << " diagnostics=" << @diagnostics.inspect << ">"
      end

      def self.success(entries : Array(MemoryEntryView), limits : RetrievalLimits,
                       calls_used : Int32, elapsed_ms : Int64,
                       cached : Bool, truncated : Bool,
                       cache_entries : Int32, cache_bytes : Int32) : RetrievalOutcome
        diagnostics = RetrievalDiagnostics.new(
          calls_used: calls_used,
          call_limit: limits.max_calls,
          cache_hit: cached,
          result_count: entries.size,
          truncated: truncated,
          error_code: nil,
          fallback_used: false,
          fallback_reason: nil,
          elapsed_ms: elapsed_ms,
          cache_entries: cache_entries,
          cache_bytes: cache_bytes,
        )
        status = cached ? RETRIEVAL_STATUS_CACHED : RETRIEVAL_STATUS_OK
        new(status, entries, nil, true, diagnostics)
      end

      def self.failure(code : String, limits : RetrievalLimits,
                       calls_used : Int32, elapsed_ms : Int64,
                       cache_entries : Int32, cache_bytes : Int32,
                       fallback_used : Bool = false,
                       fallback_reason : String? = nil,
                       original_code : String? = nil) : RetrievalOutcome
        effective = original_code || code
        diagnostics = RetrievalDiagnostics.new(
          calls_used: calls_used,
          call_limit: limits.max_calls,
          cache_hit: false,
          result_count: 0,
          truncated: false,
          error_code: effective,
          fallback_used: fallback_used,
          fallback_reason: fallback_reason,
          elapsed_ms: elapsed_ms,
          cache_entries: cache_entries,
          cache_bytes: cache_bytes,
        )
        new(RETRIEVAL_STATUS_FAILED, [] of MemoryEntryView, effective, false, diagnostics)
      end

      # 显式 builtin 回退：保留原错误码用于审计，fallback_used 置真；
      # 回退失败则错误码为 fallback_failed 并把原错误码放 fallback_reason。
      def with_fallback(fallback : RetrievalOutcome) : RetrievalOutcome
        original_code = @error_code
        if fallback.ok?
          diagnostics = RetrievalDiagnostics.new(
            calls_used: @diagnostics.calls_used + fallback.diagnostics.calls_used,
            call_limit: @diagnostics.call_limit,
            cache_hit: false,
            result_count: fallback.diagnostics.result_count,
            truncated: fallback.diagnostics.truncated?,
            error_code: original_code,
            fallback_used: true,
            fallback_reason: nil,
            elapsed_ms: @diagnostics.elapsed_ms + fallback.diagnostics.elapsed_ms,
            cache_entries: @diagnostics.cache_entries,
            cache_bytes: @diagnostics.cache_bytes,
          )
          RetrievalOutcome.new(RETRIEVAL_STATUS_FALLBACK, fallback.entries, original_code, true, diagnostics)
        else
          code = fallback.error_code || ERROR_RETRIEVAL_FALLBACK_FAILED
          diagnostics = RetrievalDiagnostics.new(
            calls_used: @diagnostics.calls_used + fallback.diagnostics.calls_used,
            call_limit: @diagnostics.call_limit,
            cache_hit: false,
            result_count: 0,
            truncated: false,
            error_code: code,
            fallback_used: true,
            fallback_reason: original_code,
            elapsed_ms: @diagnostics.elapsed_ms + fallback.diagnostics.elapsed_ms,
            cache_entries: @diagnostics.cache_entries,
            cache_bytes: @diagnostics.cache_bytes,
          )
          RetrievalOutcome.new(RETRIEVAL_STATUS_FAILED, [] of MemoryEntryView, code, false, diagnostics)
        end
      end
    end

    alias RetrievalBackend = Proc(String, Array(MemoryEntryView))

    class BoundedRetrieval
      Log = ::Sebas::Log.for("agents.context.retrieval")
      record CacheEntry, entries : Array(MemoryEntryView), bytes : Int32, truncated : Bool

      getter limits : RetrievalLimits

      def initialize(@limits : RetrievalLimits = RetrievalLimits.new,
                     @backend : RetrievalBackend? = nil)
        @limits.validate!
        @cache = {} of String => CacheEntry
        @cache_bytes = 0
        @calls = 0
        @mutex = Mutex.new
      end

      def initialize(limits : RetrievalLimits, &backend : String -> Array(MemoryEntryView))
        @limits = limits
        @limits.validate!
        @cache = {} of String => CacheEntry
        @cache_bytes = 0
        @calls = 0
        @mutex = Mutex.new
        @backend = ->(query : String) { backend.call(query) }
      end

      def search(query : String) : RetrievalOutcome
        backend = @backend
        if backend.nil?
          return RetrievalOutcome.failure(ERROR_RETRIEVAL_UNAVAILABLE, @limits,
            calls_used: calls_used, elapsed_ms: 0_i64,
            cache_entries: cache_entries, cache_bytes: cache_bytes)
        end
        run_search(query) { |value| backend.call(value) }
      end

      def search(query : String, &block : String -> Array(MemoryEntryView)) : RetrievalOutcome
        run_search(query) { |value| block.call(value) }
      end

      def calls_used : Int32
        @mutex.synchronize { @calls }
      end

      def cache_entries : Int32
        @mutex.synchronize { @cache.size }
      end

      def cache_bytes : Int32
        @mutex.synchronize { @cache_bytes }
      end

      def clear_cache : Nil
        @mutex.synchronize do
          @cache.clear
          @cache_bytes = 0
        end
      end

      private def run_search(query : String, &block : String -> Array(MemoryEntryView)) : RetrievalOutcome
        started = Time.instant
        if query.strip.empty? || query.bytesize > @limits.max_query_bytes
          return RetrievalOutcome.failure(ERROR_RETRIEVAL_INVALID_QUERY, @limits,
            calls_used: calls_used, elapsed_ms: elapsed(started),
            cache_entries: cache_entries, cache_bytes: cache_bytes)
        end
        cache_key = Digest::SHA256.hexdigest(query)
        cached = cache_lookup(cache_key)
        if cached
          return RetrievalOutcome.success(cached.entries, @limits,
            calls_used: calls_used, elapsed_ms: elapsed(started),
            cached: true, truncated: cached.truncated,
            cache_entries: cache_entries, cache_bytes: cache_bytes)
        end
        unless reserve_call
          return RetrievalOutcome.failure(ERROR_RETRIEVAL_CALL_LIMIT, @limits,
            calls_used: calls_used, elapsed_ms: elapsed(started),
            cache_entries: cache_entries, cache_bytes: cache_bytes)
        end
        entries, error_code = execute_backend(query, &block)
        elapsed_ms = elapsed(started)
        if error_code
          Log.warn { "bounded retrieval failed code=#{error_code} calls=#{calls_used}" }
          return RetrievalOutcome.failure(error_code, @limits,
            calls_used: calls_used, elapsed_ms: elapsed_ms,
            cache_entries: cache_entries, cache_bytes: cache_bytes)
        end
        raw_entries = entries || [] of MemoryEntryView
        truncated = raw_entries.size > @limits.max_result_entries
        result_entries = truncated ? raw_entries[0, @limits.max_result_entries] : raw_entries
        cache_store(cache_key, result_entries, truncated)
        RetrievalOutcome.success(result_entries, @limits,
          calls_used: calls_used, elapsed_ms: elapsed_ms,
          cached: false, truncated: truncated,
          cache_entries: cache_entries, cache_bytes: cache_bytes)
      end

      # 真正等待上限：后端在 fiber 中执行，宿主 select 到 timeout 即返回失败，
      # 不等待阻塞后端；晚到的结果丢弃（不缓存、不改变计数）。
      private def execute_backend(query : String, &block : String -> Array(MemoryEntryView)) : Tuple(Array(MemoryEntryView)?, String?)
        channel = Channel(Tuple(Array(MemoryEntryView)?, String?)).new(1)
        spawn do
          channel.send(call_backend(query) { |value| block.call(value) })
        end
        select
        when result = channel.receive
          result
        when timeout(@limits.timeout)
          {nil, ERROR_RETRIEVAL_TIMEOUT}
        end
      end

      private def call_backend(query : String, &block : String -> Array(MemoryEntryView)) : Tuple(Array(MemoryEntryView)?, String?)
        {block.call(query), nil}
      rescue
        {nil, ERROR_RETRIEVAL_FAILED}
      end

      private def cache_lookup(key : String) : CacheEntry?
        @mutex.synchronize do
          entry = @cache.delete(key)
          if entry
            @cache[key] = entry
          end
          entry
        end
      end

      private def reserve_call : Bool
        @mutex.synchronize do
          if @calls >= @limits.max_calls
            false
          else
            @calls += 1
            true
          end
        end
      end

      private def cache_store(key : String, entries : Array(MemoryEntryView),
                              truncated : Bool) : Nil
        return if @limits.max_cache_entries <= 0 || @limits.max_cache_bytes <= 0
        copies = RetrievalValues.copy_entries(entries)
        bytes = RetrievalValues.bytes(copies)
        return if bytes > @limits.max_cache_bytes
        @mutex.synchronize do
          if existing = @cache.delete(key)
            @cache_bytes -= existing.bytes
          end
          while !@cache.empty? &&
                (@cache.size >= @limits.max_cache_entries || @cache_bytes + bytes > @limits.max_cache_bytes)
            removed = @cache.delete(@cache.keys.first)
            @cache_bytes -= removed.bytes if removed
          end
          @cache[key] = CacheEntry.new(copies, bytes, truncated)
          @cache_bytes += bytes
        end
      end

      private def elapsed(started : Time::Instant) : Int64
        (Time.instant - started).total_milliseconds.to_i64
      end
    end

    # Q3 语义：检索失败默认 fail-closed（原失败结果返回，不静默当空成功）；
    # 显式 on_error=builtin 时才执行宿主有界 fallback，且 fallback_used/原错误码可见。
    module FailurePolicy
      extend self

      def apply(outcome : RetrievalOutcome, on_error : String,
                limits : RetrievalLimits, &fallback : -> RetrievalOutcome) : RetrievalOutcome
        unless ON_ERROR_MODES.includes?(on_error)
          raise ContractError.new(ERROR_INVALID_INPUT,
            "on_error must be fail_closed or builtin (got '#{on_error}')")
        end
        return outcome if outcome.ok? || on_error == ON_ERROR_FAIL_CLOSED
        begin
          outcome.with_fallback(fallback.call)
        rescue
          original = outcome.error_code
          RetrievalOutcome.failure(ERROR_RETRIEVAL_FALLBACK_FAILED, limits,
            calls_used: outcome.diagnostics.calls_used,
            elapsed_ms: outcome.diagnostics.elapsed_ms,
            cache_entries: outcome.diagnostics.cache_entries,
            cache_bytes: outcome.diagnostics.cache_bytes,
            fallback_used: true, fallback_reason: original)
        end
      end
    end
  end
end
