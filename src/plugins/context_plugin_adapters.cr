require "./context_protocol"
require "./runner"
require "../agents/context/contract"

# ContextBuilder / SessionCompactor 的 §12 插件适配器（M12.7-WP5 #1158）。
# 适配器绑定解析时的 LoadedPlugin 快照（id/version/目录）与批准能力快照；
# 每次构建/压缩调用经 runner 起独立进程（受 manifest/global 超时、watchdog
# 与 MAX_CAPABILITY_CALLS 约束），失败统一映射为契约稳定错误码，不泄漏
# 插件错误文本/正文/查询。
module Sebas
  module Plugins
    module ContextErrors
      extend self

      KNOWN_CODES = ::Sebas::Context::ERROR_CODES + [
        ::Sebas::Context::ERROR_COMPACTION_FAILED,
        ::Sebas::Context::ERROR_COMPACTION_TIMEOUT,
      ]

      def from_outcome(kind : Symbol, outcome : CallOutcome) : ::Sebas::Context::ContractError
        original = outcome.error_code || "dispatch_failed"
        mapped = map_code(kind, original)
        ::Sebas::Context::ContractError.new(mapped,
          "context plugin #{kind} failed (code=#{mapped})")
      end

      private def map_code(kind : Symbol, code : String) : String
        return code if KNOWN_CODES.includes?(code)
        case code
        when "capability_not_authorized"
          ::Sebas::Context::ERROR_AUTHORITY_VIOLATION
        when "capability_call_overflow"
          ::Sebas::Context::ERROR_BUDGET_EXCEEDED
        when "timeout"
          kind == :compactor ? ::Sebas::Context::ERROR_COMPACTION_TIMEOUT : ::Sebas::Context::ERROR_CONTRACT_UNAVAILABLE
        else
          kind == :compactor ? ::Sebas::Context::ERROR_COMPACTION_FAILED : ::Sebas::Context::ERROR_CONTRACT_UNAVAILABLE
        end
      end
    end

    class PluginContextBuilder < ::Sebas::Context::ContextBuilder
      getter plugin_id : String
      getter plugin_version : String
      getter approved_capabilities : Array(String)

      def initialize(@bridge : ContextBridge, @plugin : LoadedPlugin,
                     approved_capabilities : Array(String))
        @approved_capabilities = approved_capabilities.dup
        @plugin_id = @plugin.id
        @plugin_version = @plugin.manifest.version
      end

      def build(input : ::Sebas::Context::ContextBuilderInput) : ::Sebas::Context::ContextBuilderOutput
        payload = ContextProtocol.builder_payload(input)
        outcome = @bridge.invoke(@plugin, ContextProtocol::BUILDER_ACTION, payload,
          input.scope, @approved_capabilities)
        unless outcome.ok
          raise ContextErrors.from_outcome(:builder, outcome)
        end
        ContextProtocol.decode_builder_output(outcome.value)
      end
    end

    class PluginSessionCompactor < ::Sebas::Context::SessionCompactor
      getter plugin_id : String
      getter plugin_version : String
      getter approved_capabilities : Array(String)

      def initialize(@bridge : ContextBridge, @plugin : LoadedPlugin,
                     approved_capabilities : Array(String))
        @approved_capabilities = approved_capabilities.dup
        @plugin_id = @plugin.id
        @plugin_version = @plugin.manifest.version
      end

      def compact(input : ::Sebas::Context::SessionCompactorInput) : ::Sebas::Context::SessionCompactorOutput
        payload = ContextProtocol.compactor_payload(input)
        outcome = @bridge.invoke(@plugin, ContextProtocol::COMPACTOR_ACTION, payload,
          input.scope, @approved_capabilities)
        unless outcome.ok
          raise ContextErrors.from_outcome(:compactor, outcome)
        end
        ContextProtocol.decode_compactor_output(outcome.value, @plugin.id, @plugin.manifest.version)
      end
    end
  end
end
