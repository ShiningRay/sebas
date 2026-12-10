require "../../tools/registry"
require "../protocol/errors"
require "../protocol/types"

module Sebas
  module Mcp
    module Bridge
      # 结果映射（契约 §8.3）：文本合并 + 结构化 JSON 文本；非文本块只给
      # MIME/字节摘要；按上限截断并标记；isError 映射为业务错误。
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

        # 传输/协议失败：稳定类别，不自动重试（副作用状态未知时 fail-closed）。
        def self.failure(kind : Symbol, message : String) : Tools::ToolResult
          Tools::ToolResult.error("mcp #{kind}: #{message}")
        end

        def self.kind_for(error : ::Exception) : Symbol
          case error
          when Sebas::Mcp::Protocol::Error
            :invalid_arguments
          else
            :outcome_unknown
          end
        end
      end
    end
  end
end
