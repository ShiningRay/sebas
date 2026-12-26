require "json"
require "./dispatch"
require "./context_extensions"
require "./context_protocol"
require "./context_plugin_adapters"
require "./capabilities"
require "../agents/context/contract"
require "../agents/context/bounded_retrieval"
require "../agents/context/memory_retrieval"
require "../agents/context/turn_runtime"
require "../sessions/compaction/context_compactor_support"
require "../platform/store/store"

# 上下文扩展点派发桥（M12.7-WP5 #1158）：
# - 把配置解析出的 plugin:<id> 绑定到 active 版本快照（Selection.source_dir +
#   manifest/version/approved capabilities），同一 turn 的 builder/compactor
#   实例始终使用快照目录；热更新在下一轮/下一次 resolver 才生效；
# - 经 Dispatch#call_plugin_action -> Runner 起独立进程并传 approved_capabilities
#   快照做 §12 双重授权；未声明 action/capability 不 spawn；
# - 插件检索只经宿主 capability `context.retrieval`：每次调用独立
#   MemoryRetrieval（BoundedRetrieval 调用次数/超时/缓存/结果上界），失败以
#   结构化 error_code 返回并由插件失败传播到宿主的 Q3 fail-closed/builtin 回退；
# - 与 gateway/runner 现有 capability handler 链式组合，非检索 capability 原样
#   转发，不修改 CLI 装配文件（通过既有 resolver seam 注入）。
module Sebas
  module Plugins
    class ContextBridge
      getter dispatch : Dispatch
      property catalog : ContextExtensions::Catalog
      getter retrieval_limits : ::Sebas::Context::RetrievalLimits

      @sessions = Hash(String, ::Sebas::Context::MemoryRetrieval).new
      @mutex = Mutex.new

      def initialize(@dispatch : Dispatch, @catalog : ContextExtensions::Catalog,
                     @store : ::Sebas::Platform::Store::Store? = nil,
                     @retrieval_limits : ::Sebas::Context::RetrievalLimits = ::Sebas::Context::RetrievalLimits.new)
        install_retrieval_handler!
      end

      def builder_snapshot(plugin_id : String) : ::Sebas::Context::BuilderSnapshot
        selection = resolve_selection("builder", plugin_id)
        plugin = snapshot_plugin(selection)
        builder = PluginContextBuilder.new(self, plugin, selection.approved_capabilities)
        ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder, selection.version)
      rescue ex : ContextExtensions::SelectionError
        ::Sebas::Context::BuilderSnapshot.unavailable(plugin_id, selection_message(ex))
      rescue ::Exception
        ::Sebas::Context::BuilderSnapshot.unavailable(plugin_id,
          "context builder plugin snapshot unavailable")
      end

      def compactor_snapshot(plugin_id : String) : ::Sebas::Context::CompactorSnapshot
        selection = resolve_selection("compactor", plugin_id)
        plugin = snapshot_plugin(selection)
        compactor = PluginSessionCompactor.new(self, plugin, selection.approved_capabilities)
        ::Sebas::Context::CompactorSnapshot.plugin(plugin_id, compactor, selection.version)
      rescue ex : ContextExtensions::SelectionError
        ::Sebas::Context::CompactorSnapshot.unavailable(plugin_id, selection_message(ex))
      rescue ::Exception
        ::Sebas::Context::CompactorSnapshot.unavailable(plugin_id,
          "session compactor plugin snapshot unavailable")
      end

      def builder_resolver : Proc(String, ::Sebas::Context::BuilderSnapshot)
        ->(plugin_id : String) { builder_snapshot(plugin_id) }
      end

      def compactor_resolver : Proc(String, ::Sebas::Context::CompactorSnapshot)
        ->(plugin_id : String) { compactor_snapshot(plugin_id) }
      end

      def invoke(plugin : LoadedPlugin, action : String, payload : JSON::Any,
                 scope : ::Sebas::Context::TrustedScope?,
                 approved_capabilities : Array(String)) : CallOutcome
        token = Random::Secure.hex(16)
        if store = @store
          owner_agent = scope ? scope.agent_id : nil
          retrieval = ::Sebas::Context::MemoryRetrieval.new(store, @retrieval_limits,
            owner_agent: owner_agent)
          @mutex.synchronize { @sessions[token] = retrieval }
        end
        base = if scope
                 ContextProtocol.context_json(scope, plugin.id).as_h? ||
                   {} of String => JSON::Any
               else
                 {"plugin_id" => JSON::Any.new(plugin.id)} of String => JSON::Any
               end
        base["context_invocation"] = JSON::Any.new(token)
        @dispatch.call_plugin_action(plugin, action, JSON::Any.new(base), payload,
          nil, approved_capabilities)
      rescue RunnerError
        CallOutcome.error("dispatch_unavailable", "plugin runner unavailable", 0)
      ensure
        @mutex.synchronize { @sessions.delete(token) }
      end

      # runner capability handler 回调（只处理 context.retrieval；其余 capability
      # 链式转发给装配前已有 handler）。返回结构化 JSON 而不是抛异常，保留
      # 契约稳定 retrieval_* 错误码供插件传播到宿主 Q3 失败语义。
      def retrieval_capability(plugin : LoadedPlugin, params : JSON::Any,
                               req_ctx : JSON::Any) : JSON::Any
        token = request_invocation_token(req_ctx)
        retrieval = token ? @mutex.synchronize { @sessions[token]? } : nil
        return retrieval_failure(::Sebas::Context::ERROR_RETRIEVAL_UNAVAILABLE) unless retrieval
        parsed = parse_retrieval_params(params)
        parse_error = parsed[1]
        return retrieval_failure(parse_error) if parse_error
        query = parsed[0]
        limit = parsed[2]
        outcome = retrieval.search(query)
        unless outcome.ok?
          code = outcome.error_code || ::Sebas::Context::ERROR_RETRIEVAL_FAILED
          return retrieval_failure(code)
        end
        retrieval_success(outcome, limit)
      rescue ::Exception
        Log.warn { "context retrieval capability failed: plugin=#{plugin.id} code=#{::Sebas::Context::ERROR_RETRIEVAL_FAILED}" }
        retrieval_failure(::Sebas::Context::ERROR_RETRIEVAL_FAILED)
      end

      private def resolve_selection(slot : String, plugin_id : String) : ContextExtensions::Selection
        selection = ContextExtensions.resolve_selection(@catalog, slot, "#{ContextExtensions::PLUGIN_PREFIX}#{plugin_id}")
        selection || raise ContextExtensions::SelectionError.new(
          ContextExtensions::ERROR_INVALID_SELECTION,
          "invalid context #{slot} selection for '#{plugin_id}'")
      end

      private def snapshot_plugin(selection : ContextExtensions::Selection) : LoadedPlugin
        dir = selection.source_dir
        if dir.nil?
          loaded = @dispatch.registry.plugin(selection.id)
          unless loaded
            raise ContextExtensions::SelectionError.new(
              ContextExtensions::ERROR_UNKNOWN_PLUGIN,
              "plugin '#{selection.id}' is not loaded in dispatch registry")
          end
          dir = loaded.dir.to_s
        end
        plugin = LoadedPlugin.new(Path[dir], selection.manifest)
        unless File.exists?(plugin.entry_file)
          raise ContextExtensions::SelectionError.new(
            ContextExtensions::ERROR_PLUGIN_STATE,
            "plugin '#{selection.id}' entrypoint missing")
        end
        plugin
      end

      private def selection_message(ex : ContextExtensions::SelectionError) : String
        "context plugin selection rejected (#{ex.code})"
      end

      private def install_retrieval_handler! : Nil
        runner = @dispatch.runner
        previous = runner.context_capability_handler
        bridge = self
        runner.context_capability_handler = ->(plugin : LoadedPlugin, capability : String, params : JSON::Any, req_ctx : JSON::Any, replay_key : String?) do
          if capability == ContextProtocol::RETRIEVAL_CAPABILITY
            bridge.retrieval_capability(plugin, params, req_ctx)
          elsif prev = previous
            prev.call(plugin, capability, params, req_ctx, replay_key)
          else
            raise CapabilityDispatcher::CapabilityError.new("capability_driver_missing",
              "no capability driver assembled for '#{capability}'")
          end
        end
      end

      private def request_invocation_token(req_ctx : JSON::Any) : String?
        hash = req_ctx.as_h?
        return unless hash
        raw = hash["context_invocation"]?
        raw ? raw.as_s? : nil
      end

      # 返回 {query, error_code?, limit}
      private def parse_retrieval_params(params : JSON::Any) : Tuple(String, String?, Int32)
        hash = params.as_h?
        invalid = ::Sebas::Context::ERROR_RETRIEVAL_INVALID_QUERY
        return {"", invalid, 0} unless hash
        raw_query = hash["query"]?
        query = raw_query ? raw_query.as_s? : nil
        return {"", invalid, 0} unless query
        limit = @retrieval_limits.max_result_entries
        if raw_limit = hash["limit"]?
          parsed = raw_limit.as_i64?
          return {"", invalid, 0} unless parsed && parsed > 0
          clamped = parsed > Int32::MAX ? Int32::MAX : parsed.to_i32
          limit = Math.min(limit, clamped)
        end
        {query, nil, limit}
      end

      private def retrieval_success(outcome : ::Sebas::Context::RetrievalOutcome,
                                    limit : Int32) : JSON::Any
        entries = outcome.entries
        truncated = outcome.truncated? || entries.size > limit
        selected = entries.size > limit ? entries[0, limit] : entries
        items = selected.map do |entry|
          JSON::Any.new({
            "id"      => JSON::Any.new(entry.id),
            "kind"    => JSON::Any.new(entry.kind),
            "content" => JSON::Any.new(truncate_bytes(entry.content, CONTENT_CAP)),
            "source"  => entry.source ? JSON::Any.new(entry.source) : JSON::Any.new(nil),
          } of String => JSON::Any)
        end
        JSON::Any.new({
          "ok"         => JSON::Any.new(true),
          "items"      => JSON::Any.new(items),
          "truncated"  => JSON::Any.new(truncated),
          "calls_used" => JSON::Any.new(outcome.calls_used.to_i64),
          "cached"     => JSON::Any.new(outcome.cached?),
        } of String => JSON::Any)
      end

      private def retrieval_failure(code : String) : JSON::Any
        JSON::Any.new({
          "ok"         => JSON::Any.new(false),
          "error_code" => JSON::Any.new(code),
        } of String => JSON::Any)
      end

      private def truncate_bytes(text : String, max_bytes : Int32) : String
        return text if text.bytesize <= max_bytes
        builder = String::Builder.new
        bytes = 0
        text.each_char do |char|
          char_bytes = char.bytesize
          break if bytes + char_bytes > max_bytes
          builder << char
          bytes += char_bytes
        end
        builder.to_s
      end

      CONTENT_CAP = 2_048
    end
  end
end
