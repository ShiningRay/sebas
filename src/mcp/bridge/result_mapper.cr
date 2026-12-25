require "io/error"
require "../../tools/registry"
require "../protocol/errors"
require "../protocol/types"
require "../client/errors"
require "../client/stdio_client"
require "../transport/streamable_http_client"
require "../auth/errors"

module Sebas
  module Mcp
    module Bridge
      # 结果映射（契约 §8.3；M12-WP2 #1017 稳定 code/category）：文本合并 +
      # 结构化 JSON 文本；非文本块只给 MIME/字节摘要；按上限截断并标记；
      # isError 映射为业务错误；timeout/cancelled/outcome_unknown 等分类明确。
      module ResultMapper
        DEFAULT_MAX_BYTES = 262_144_i64
        TRUNCATED         = "\n…[truncated by host]"

        def self.map(result : Protocol::Types::CallToolResult,
                     max_bytes : Int64 = DEFAULT_MAX_BYTES) : Tools::ToolResult
          text, truncated = result.render_text(max_bytes)
          text += TRUNCATED if truncated
          if result.is_error?
            Tools::ToolResult.error(text.empty? ? "MCP 工具返回 isError=true" : text)
          else
            Tools::ToolResult.success(text)
          end
        end

        # 传输/协议失败：稳定 code 与 ErrorCategory，不自动重试（副作用状态未知时 fail-closed）。
        def self.failure(kind : Symbol, message : String) : Tools::ToolResult
          Tools::ToolResult.fail("mcp #{kind}: #{message}", "mcp_#{kind}", category_for(kind))
        end

        def self.category_for(kind : Symbol) : Tools::ErrorCategory?
          case kind
          when :invalid_arguments then Tools::ErrorCategory::Permanent
          when :timeout           then Tools::ErrorCategory::Transient
          when :cancelled         then Tools::ErrorCategory::Permanent
          when :auth_failed       then Tools::ErrorCategory::Permanent
          when :busy              then Tools::ErrorCategory::Transient
          when :unavailable       then Tools::ErrorCategory::Transient
          else                         Tools::ErrorCategory::OutcomeUnknown
          end
        end

        def self.kind_for(error : ::Exception) : Symbol
          case error
          when Sebas::Mcp::Protocol::Error
            :invalid_arguments
          when Sebas::Mcp::Client::CallTimeoutError, Sebas::Mcp::Client::TimeoutError, IO::TimeoutError
            :timeout
          when Sebas::Mcp::Client::CallCancelledError
            :cancelled
          when Sebas::Mcp::Client::CallAuthError, Sebas::Mcp::Transport::Unauthorized, Sebas::Mcp::Auth::AuthError
            :auth_failed
          when Sebas::Mcp::Client::CallBusyError
            :busy
          when Sebas::Mcp::Client::CallUnavailableError
            :unavailable
          when Sebas::Mcp::Transport::GuardError
            :unavailable
          else
            :outcome_unknown
          end
        end
      end
    end
  end
end
