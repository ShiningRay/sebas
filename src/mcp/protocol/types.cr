require "json"
require "./errors"
require "./schema"
require "./version"

module Sebas
  module Mcp
    module Protocol
      # MCP 类型。全部按「字段闭集」解析：出现未列出的字段直接拒绝，
      # 避免远端悄悄换语义而本地当作没看见（Proposal §16-7 同源口径）。
      module Types
        DEFAULT_MAX_RESPONSE_BYTES = 1_048_576_i64
        MAX_LIST_ITEMS             =         1_000
        MAX_DESCRIPTION_BYTES      =     4_096_i64
        MAX_CAPABILITIES_BYTES     =    65_536_i64

        # 服务器身份。
        struct ServerInfo
          getter name : String
          getter version : String
          getter title : String?

          def initialize(@name : String, @version : String, @title : String? = nil)
          end

          def self.parse(raw : JSON::Any) : ServerInfo
            table = Types.object(raw, "serverInfo", %w[name version title])
            new(name: Types.required_string(table, "name", "serverInfo"),
              version: Types.required_string(table, "version", "serverInfo"),
              title: table["title"]?.try(&.as_s?))
          end

          def to_json_object : Hash(String, JSON::Any)
            object = {
              "name"    => JSON::Any.new(name),
              "version" => JSON::Any.new(version),
            }
            title.try { |value| object["title"] = JSON::Any.new(value) }
            object
          end
        end

        # 工具描述。`inputSchema` 只校验结构，实例校验交给 Schema.validate。
        struct Tool
          getter name : String
          getter description : String?
          getter input_schema : JSON::Any
          getter title : String?
          # 远端 annotations（M12-WP2 #1017）：原样保留供 Bridge 的 HostOverride
          # 判定；不因当前工具数组重建而丢失。
          getter annotations : JSON::Any?

          def initialize(@name : String, @input_schema : JSON::Any,
                         @description : String? = nil, @title : String? = nil,
                         @annotations : JSON::Any? = nil)
          end

          def self.parse(raw : JSON::Any) : Tool
            table = Types.object(raw, "tool",
              %w[name title description inputSchema outputSchema annotations _meta])
            name = Types.required_string(table, "name", "tool")
            Types.validate_identifier(name, "tool.name")
            schema = table["inputSchema"]? ||
                     raise Protocol.invalid_params("tool.inputSchema 缺失")
            unless schema.as_h?
              raise Protocol.invalid_params("tool.inputSchema 必须是对象")
            end
            Schema.check_schema(schema)
            table["outputSchema"]?.try { |value| Schema.check_schema(value) }

            new(name: name, input_schema: schema,
              description: Types.bounded(table["description"]?.try(&.as_s?), "tool.description"),
              title: table["title"]?.try(&.as_s?),
              annotations: table["annotations"]?)
          end

          def prompt_description : String
            text = description || ""
            text.size > MAX_DESCRIPTION_BYTES ? text[0, MAX_DESCRIPTION_BYTES.to_i] : text
          end

          def to_json_object : Hash(String, JSON::Any)
            object = {
              "name"        => JSON::Any.new(name),
              "inputSchema" => input_schema,
            }
            description.try { |value| object["description"] = JSON::Any.new(value) }
            title.try { |value| object["title"] = JSON::Any.new(value) }
            annotations.try { |value| object["annotations"] = value }
            object
          end
        end

        # 资源与资源模板。
        struct Resource
          getter uri : String
          getter name : String
          getter mime_type : String?
          getter description : String?

          def initialize(@uri : String, @name : String, @mime_type : String? = nil,
                         @description : String? = nil)
          end

          def self.parse(raw : JSON::Any) : Resource
            table = Types.object(raw, "resource",
              %w[uri name title mimeType description size _meta])
            new(uri: Types.required_string(table, "uri", "resource"),
              name: Types.required_string(table, "name", "resource"),
              mime_type: table["mimeType"]?.try(&.as_s?),
              description: Types.bounded(table["description"]?.try(&.as_s?), "resource.description"))
          end
        end

        struct ResourceTemplate
          getter uri_template : String
          getter name : String
          getter mime_type : String?

          def initialize(@uri_template : String, @name : String, @mime_type : String? = nil)
          end

          def self.parse(raw : JSON::Any) : ResourceTemplate
            table = Types.object(raw, "resourceTemplate",
              %w[uriTemplate name title description mimeType _meta])
            new(uri_template: Types.required_string(table, "uriTemplate", "resourceTemplate"),
              name: Types.required_string(table, "name", "resourceTemplate"),
              mime_type: table["mimeType"]?.try(&.as_s?))
          end
        end

        # 提示词模板。
        struct Prompt
          getter name : String
          getter description : String?
          getter arguments : Array(String)

          def initialize(@name : String, @description : String? = nil,
                         @arguments : Array(String) = [] of String)
          end

          def self.parse(raw : JSON::Any) : Prompt
            table = Types.object(raw, "prompt", %w[name title description arguments _meta])
            arguments = [] of String
            table["arguments"]?.try(&.as_a?).try do |entries|
              entries.each do |entry|
                arg = Types.object(entry, "prompt.argument", %w[name description required title])
                arguments << Types.required_string(arg, "name", "prompt.argument")
              end
            end
            new(name: Types.required_string(table, "name", "prompt"),
              description: Types.bounded(table["description"]?.try(&.as_s?), "prompt.description"),
              arguments: arguments)
          end
        end

        # 列表响应。解析时按版本裁决 `ttlMs` / `cacheScope`：
        # 旧版本出现这两个字段视为协议违规（Proposal §16-8）。
        struct ListEnvelope
          getter items : Array(JSON::Any)
          getter next_cursor : String?
          getter ttl_ms : Int64?
          getter cache_scope : String?

          def initialize(@items : Array(JSON::Any), @next_cursor : String? = nil,
                         @ttl_ms : Int64? = nil, @cache_scope : String? = nil)
          end

          def self.parse(raw : JSON::Any, version : String, what : String = "list",
                         items_key : String = "items") : ListEnvelope
            table = raw.as_h? || raise Protocol.invalid_params("#{what} 必须是对象")
            items = table[items_key]?.try(&.as_a?) ||
                    raise Protocol.invalid_params("#{what}.#{items_key} 缺失")
            if items.size > MAX_LIST_ITEMS
              raise Protocol.invalid_params("#{what}.items 超过 #{MAX_LIST_ITEMS} 条")
            end

            ttl = table["ttlMs"]?.try(&.as_i64?)
            scope = table["cacheScope"]?.try(&.as_s?)
            if version != Protocol::LATEST && (ttl || scope)
              raise Protocol.invalid_params("#{what} 在 #{version} 上不得出现 ttlMs/cacheScope")
            end

            new(items: items.to_a, next_cursor: table["nextCursor"]?.try(&.as_s?),
              ttl_ms: ttl, cache_scope: scope)
          end

          def to_json_object(version : String) : Hash(String, JSON::Any)
            object = {"items" => JSON::Any.new(@items)}
            @next_cursor.try { |cursor| object["nextCursor"] = JSON::Any.new(cursor) }
            if version == Protocol::LATEST
              @ttl_ms.try { |ttl| object["ttlMs"] = JSON::Any.new(ttl) }
              @cache_scope.try { |scope| object["cacheScope"] = JSON::Any.new(scope) }
            end
            object
          end
        end

        # 内容块：文本合并进 prompt，二进制只给 MIME/字节数摘要（Proposal §8.3）。
        struct ContentBlock
          getter type : String
          getter text : String?
          getter mime_type : String?
          getter bytes : Int64?

          def initialize(@type : String, @text : String? = nil,
                         @mime_type : String? = nil, @bytes : Int64? = nil)
          end

          def self.parse(raw : JSON::Any) : ContentBlock
            table = Types.object(raw, "content", %w[type text mimeType data uri])
            case type = Types.required_string(table, "type", "content")
            when "text"
              text = table["text"]?.try(&.as_s?) ||
                     raise Protocol.invalid_params("content.text 缺失")
              new(type, text: text)
            when "image", "audio"
              mime = table["mimeType"]?.try(&.as_s?) ||
                     raise Protocol.invalid_params("content.mimeType 缺失")
              data = table["data"]?.try(&.as_s?) || ""
              new(type, mime_type: mime, bytes: data.bytesize.to_i64)
            when "resource"
              new(type, bytes: 0_i64)
            else
              raise Protocol.invalid_params("未知 content.type：#{type}")
            end
          end

          def text? : Bool
            @type == "text"
          end

          def summary : String
            "#{@type} #{@mime_type || "unknown"} #{@bytes || 0} bytes"
          end
        end

        # tools/call 结果。
        struct CallToolResult
          getter blocks : Array(ContentBlock)
          getter? is_error : Bool
          getter structured : JSON::Any?
          getter? truncated : Bool

          def initialize(@blocks : Array(ContentBlock), @is_error : Bool = false,
                         @structured : JSON::Any? = nil, @truncated : Bool = false)
          end

          def self.parse(raw : JSON::Any) : CallToolResult
            table = Types.object(raw, "callToolResult", %w[content structuredContent isError _meta])
            blocks = [] of ContentBlock
            table["content"]?.try(&.as_a?).try do |entries|
              entries.each { |entry| blocks << ContentBlock.parse(entry) }
            end
            new(blocks, table["isError"]?.try(&.as_bool?) || false, table["structuredContent"]?)
          end

          # 文本合并 + 非文本摘要；总长受 `max_bytes` 截断并标记。
          def render_text(max_bytes : Int64 = DEFAULT_MAX_RESPONSE_BYTES) : {String, Bool}
            parts = [] of String
            blocks.each { |block| parts << (block.text? ? block.text.to_s : block.summary) }
            structured.try { |value| parts << value.to_json }
            text = parts.join("\n").rstrip
            return {text, false} if text.bytesize <= max_bytes

            {text[0, max_bytes.to_i].rstrip, true}
          end
        end

        # initialize 请求参数。版本必须在客户端支持范围内，否则结构化报错。
        struct InitializeParams
          getter protocol_version : String
          getter client_info : ServerInfo
          getter capabilities : Hash(String, JSON::Any)

          def initialize(@protocol_version : String, @client_info : ServerInfo,
                         @capabilities : Hash(String, JSON::Any) = {} of String => JSON::Any)
          end

          def self.parse(raw : JSON::Any) : InitializeParams
            table = Types.object(raw, "initialize.params",
              %w[protocolVersion capabilities clientInfo _meta])
            version = Types.required_string(table, "protocolVersion", "initialize.params")
            Protocol.known?(version) || raise Protocol.unsupported_version(version)

            capabilities = table["capabilities"]?.try(&.as_h?) || {} of String => JSON::Any
            if capabilities.to_json.bytesize > MAX_CAPABILITIES_BYTES
              raise Protocol.invalid_params("initialize.capabilities 超过 #{MAX_CAPABILITIES_BYTES} 字节")
            end

            client_info = ServerInfo.parse(table["clientInfo"]? ||
                                           raise Protocol.invalid_params("initialize.clientInfo 缺失"))
            new(protocol_version: version, client_info: client_info,
              capabilities: capabilities)
          end
        end

        # server/discover 结果。
        struct DiscoverResult
          getter protocol_versions : Array(String)
          getter server_info : ServerInfo
          getter capabilities : Hash(String, JSON::Any)

          def initialize(@protocol_versions : Array(String), @server_info : ServerInfo,
                         @capabilities : Hash(String, JSON::Any) = {} of String => JSON::Any)
          end

          def self.parse(raw : JSON::Any) : DiscoverResult
            table = Types.object(raw, "discover",
              %w[protocolVersions serverInfo capabilities instructions _meta])
            versions = table["protocolVersions"]?.try(&.as_a?) ||
                       raise Protocol.invalid_params("discover.protocolVersions 缺失")
            names = versions.compact_map(&.as_s?)
            if names.size != versions.size
              raise Protocol.invalid_params("discover.protocolVersions 含非字符串")
            end

            capabilities = table["capabilities"]?.try(&.as_h?) || {} of String => JSON::Any
            if capabilities.to_json.bytesize > MAX_CAPABILITIES_BYTES
              raise Protocol.invalid_params("discover.capabilities 超过 #{MAX_CAPABILITIES_BYTES} 字节")
            end

            server_info = ServerInfo.parse(table["serverInfo"]? ||
                                           raise Protocol.invalid_params("discover.serverInfo 缺失"))
            new(protocol_versions: names, server_info: server_info, capabilities: capabilities)
          end
        end

        # —— 解析辅助 ——

        def self.object(raw : JSON::Any, what : String,
                        allowed : Array(String)) : Hash(String, JSON::Any)
          table = raw.as_h? || raise Protocol.invalid_params("#{what} 必须是对象")
          unknown = table.keys - allowed
          unless unknown.empty?
            raise Protocol.invalid_params("#{what} 含未知字段：#{unknown.join(",")}")
          end
          table
        end

        def self.required_string(table : Hash(String, JSON::Any), key : String,
                                 what : String) : String
          value = table[key]?.try(&.as_s?)
          value || raise Protocol.invalid_params("#{what}.#{key} 缺失或不是字符串")
        end

        def self.bounded(value : String?, what : String) : String?
          return value unless value

          if value.bytesize > MAX_DESCRIPTION_BYTES
            raise Protocol.invalid_params("#{what} 超过 #{MAX_DESCRIPTION_BYTES} 字节")
          end
          value
        end

        # 工具名只接受稳定标识：无空白、无控制字符、无反引号（Proposal §8.1）。
        def self.validate_identifier(name : String, what : String) : Nil
          invalid = name.empty? || name.bytesize > 128 ||
                    name.each_char.any? { |char| char.whitespace? || char.control? || char == '`' }
          raise Protocol.invalid_params("#{what} 不是稳定标识：#{name.inspect}") if invalid
        end
      end
    end
  end
end
