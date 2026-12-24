require "json"
require "../protocol/types"
require "../../tools/registry"

module Sebas
  module Mcp
    module Client
      # 资源与提示词目录（契约 §8.4）：每 server 只暴露四个通用工具，
      # 目录负责 URI 解析、scope 检查与字节上限；正文一律按外部不可信文本处理。
      class Catalog
        MAX_BYTES = 262_144_i32

        class UnknownUri < Exception
        end

        class ScopeDenied < Exception
        end

        class ByteLimitExceeded < Exception
        end

        getter server_id : String
        getter resources : Array(Protocol::Types::Resource)
        getter templates : Array(Protocol::Types::ResourceTemplate)
        getter prompts : Array(Protocol::Types::Prompt)
        getter max_bytes : Int32

        def initialize(@server_id : String,
                       @resources : Array(Protocol::Types::Resource) = [] of Protocol::Types::Resource,
                       @templates : Array(Protocol::Types::ResourceTemplate) = [] of Protocol::Types::ResourceTemplate,
                       @prompts : Array(Protocol::Types::Prompt) = [] of Protocol::Types::Prompt,
                       @scope : Proc(String, Bool)? = nil,
                       @context_scope : Proc(String, Tools::ToolContext, Bool)? = nil,
                       @max_bytes : Int32 = MAX_BYTES)
        end

        # 具体 URI 或模板展开后的 URI 都可读；未知 URI 直接拒绝。
        def resolve(uri : String, ctx : Tools::ToolContext? = nil) : String
          known = @resources.any? { |resource| resource.uri == uri } ||
                  @templates.any? { |template| Template.matches?(template.uri_template, uri) }
          raise UnknownUri.new("未知资源 URI：#{uri}") unless known
          raise ScopeDenied.new("资源 URI 超出 session/account scope：#{uri}") unless permitted?(uri, ctx)
          uri
        end

        # M12-WP2 #1017：scope 缺失 fail-closed；context_scope 存在时必须结合
        # ToolContext 判定（ResourceReadTool 不得忽略 ctx 放行）。
        def permitted?(uri : String, ctx : Tools::ToolContext? = nil) : Bool
          scope = @scope
          context_scope = @context_scope
          return false if scope.nil? && context_scope.nil?
          if context_scope
            return false if ctx.nil? || !context_scope.call(uri, ctx)
          end
          return false if scope && !scope.call(uri)
          true
        end

        # 读取正文：先解析（含 scope），再经 reader 取内容并施加字节上限；
        # 超限拒绝而不是静默截断——资源语义要求调用方知道拿到的是完整正文。
        def read(uri : String, ctx : Tools::ToolContext? = nil, &reader : String -> String) : String
          resolve(uri, ctx)
          body = reader.call(uri)
          if body.bytesize > @max_bytes
            raise ByteLimitExceeded.new("资源正文超过上限 #{@max_bytes} 字节：#{uri}")
          end
          body
        end

        def prompt(name : String) : Protocol::Types::Prompt
          @prompts.find { |prompt| prompt.name == name } || raise UnknownUri.new("未知 prompt：#{name}")
        end
      end

      # RFC 6570 简单 `{var}` 展开（只支持简单占位符；操作符表达式不在此列）。
      module Template
        PLACEHOLDER = /\{([A-Za-z0-9_]+)\}/

        def self.variables(template : String) : Array(String)
          template.scan(PLACEHOLDER).map(&.[1])
        end

        def self.expand(template : String, values : Hash(String, String)) : String
          out = String::Builder.new
          cursor = 0
          template.scan(PLACEHOLDER) do |match|
            out << template[cursor, match.begin(0) - cursor]
            out << (values[match[1]]? || match[0])
            cursor = match.end(0)
          end
          out << template[cursor, template.size - cursor]
          out.to_s
        end

        # 模板能否覆盖给定 URI（占位符按单段 `[^/?#]+` 匹配）。
        def self.matches?(template : String, uri : String) : Bool
          return template == uri unless template.matches?(PLACEHOLDER)

          pattern = String.build do |io|
            io << "\\A"
            cursor = 0
            template.scan(PLACEHOLDER) do |match|
              io << Regex.escape(template[cursor, match.begin(0) - cursor])
              io << "([^/?#]+)"
              cursor = match.end(0)
            end
            io << Regex.escape(template[cursor, template.size - cursor])
            io << "\\z"
          end
          Regex.new(pattern).matches?(uri)
        end
      end
    end
  end
end
