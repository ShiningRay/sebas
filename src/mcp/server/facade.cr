require "json"
require "../../tools/registry"
require "./principal"

module Sebas
  module Mcp
    module Server
      # 对外暴露的工具（契约 §9.3）：必须带 inputSchema；白名单由 principal 决定。
      record ExposedTool, name : String, description : String, input_schema : JSON::Any

      # 只读资源 read model（契约 §9.4）：首版不提供任意文件路径读取。
      record ExposedResource, uri : String, name : String, mime_type : String? = nil

      # 已审核提示词模板：只返回内容，不执行。
      record ExposedPrompt, name : String, description : String? = nil

      # JSON-RPC 响应（HTTP 层据 status 写码）。
      record Response, status : Int32, body : String

      # 端口异常：由 provider 抛出，facade 映射为稳定 JSON-RPC 错误。
      class UnknownResource < Exception
      end

      class UnknownPrompt < Exception
      end

      class ScopeDenied < Exception
      end

      # MCP Server Facade（M8.3-WP8，契约 §9）：把经授权的 Sebas 工具、资源与
      # 提示词暴露给外部 MCP client。本类不持有 Store、不直接打开 SQLite——
      # 工具执行只经注入的 executor（生产接 gateway IPC，IPC 侧再走 Executor）。
      class Facade
        PROTOCOL_VERSION = "2025-06-18"

        alias ToolExecutor = Proc(String, JSON::Any, Principal, Tools::ToolResult)
        alias ToolLister = Proc(Principal, Array(ExposedTool))
        alias ResourceLister = Proc(Principal, Array(ExposedResource))
        alias ResourceReader = Proc(String, Principal, String)
        alias PromptLister = Proc(Principal, Array(ExposedPrompt))
        alias PromptGetter = Proc(String, Principal, String)

        def initialize(@server_name : String, @server_version : String,
                       @executor : ToolExecutor, @tools : ToolLister,
                       @resources : ResourceLister, @read : ResourceReader,
                       @prompts : PromptLister, @prompt_get : PromptGetter)
        end

        def handle(body : String, principal : Principal) : Response
          request = begin
            JSON.parse(body).as_h?
          rescue ::Exception
            nil
          end
          return error(400, -32700, "Parse error") unless request
          id = request["id"]?
          method = request["method"]?.try(&.as_s?)
          return error(400, -32600, "Invalid Request") if method.nil?
          params = request["params"]?.try(&.as_h?) || {} of String => JSON::Any
          # 通知（无 id）：Streamable HTTP 口径返回 202 且无响应体（契约 §11：
          # 请求/通知/响应互斥；官方 client 的 notifications/initialized 即此形态）。
          return Response.new(202, "") if id.nil?
          dispatch(method, id, params, principal)
        end

        private def dispatch(method : String, id : JSON::Any, params : Hash(String, JSON::Any),
                             principal : Principal) : Response
          case method
          when "initialize"     then result(id, initialize_result)
          when "ping"           then result(id, JSON::Any.new({} of String => JSON::Any))
          when "tools/list"     then result(id, tools_list(principal))
          when "tools/call"     then tools_call(id, params, principal)
          when "resources/list" then result(id, resources_list(principal))
          when "resources/read" then resources_read(id, params, principal)
          when "prompts/list"   then result(id, prompts_list(principal))
          when "prompts/get"    then prompts_get(id, params, principal)
          else
            error(200, -32601, "Method not found: #{method}", id)
          end
        end

        private def initialize_result : JSON::Any
          JSON::Any.new({
            "protocolVersion" => JSON::Any.new(PROTOCOL_VERSION),
            "capabilities"    => JSON::Any.new({
              "tools"     => JSON::Any.new({"listChanged" => JSON::Any.new(false)}),
              "resources" => JSON::Any.new({"subscribe" => JSON::Any.new(false), "listChanged" => JSON::Any.new(false)}),
              "prompts"   => JSON::Any.new({"listChanged" => JSON::Any.new(false)}),
            } of String => JSON::Any),
            "serverInfo" => JSON::Any.new({
              "name"    => JSON::Any.new(@server_name),
              "version" => JSON::Any.new(@server_version),
            } of String => JSON::Any),
          } of String => JSON::Any)
        end

        private def tools_list(principal : Principal) : JSON::Any
          tools = @tools.call(principal).select { |tool| principal.tool_allowed?(tool.name) }
          JSON::Any.new({
            "tools" => JSON::Any.new(tools.map do |tool|
              JSON::Any.new({
                "name"        => JSON::Any.new(tool.name),
                "description" => JSON::Any.new(tool.description),
                "inputSchema" => tool.input_schema,
              } of String => JSON::Any)
            end),
          } of String => JSON::Any)
        end

        private def tools_call(id : JSON::Any, params : Hash(String, JSON::Any), principal : Principal) : Response
          name = params["name"]?.try(&.as_s?)
          return error(200, -32602, "tools/call 缺少 name", id) if name.nil? || name.empty?
          return error(403, -32003, "工具不在 principal 白名单内：#{name}", id) unless principal.tool_allowed?(name)
          args = params["arguments"]? || JSON::Any.new({} of String => JSON::Any)
          return error(200, -32602, "arguments 必须是对象", id) unless args.as_h?
          outcome = begin
            @executor.call(name, args, principal)
          rescue ex : ::Exception
            return error(200, -32603, "工具执行失败：#{ex.message}", id)
          end
          payload = {
            "content" => JSON::Any.new([
              JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(outcome.output)} of String => JSON::Any),
            ]),
            "isError" => JSON::Any.new(!outcome.ok),
          } of String => JSON::Any
          payload["_meta"] = JSON::Any.new({"eventId" => JSON::Any.new(principal.event_id(id.to_json))})
          result(id, JSON::Any.new(payload))
        end

        private def resources_list(principal : Principal) : JSON::Any
          resources = @resources.call(principal).select { |resource| principal.resource_allowed?(resource.uri) }
          JSON::Any.new({
            "resources" => JSON::Any.new(resources.map do |resource|
              entry = {
                "uri"  => JSON::Any.new(resource.uri),
                "name" => JSON::Any.new(resource.name),
              } of String => JSON::Any
              resource.mime_type.try { |mime| entry["mimeType"] = JSON::Any.new(mime) }
              JSON::Any.new(entry)
            end),
          } of String => JSON::Any)
        end

        private def resources_read(id : JSON::Any, params : Hash(String, JSON::Any), principal : Principal) : Response
          uri = params["uri"]?.try(&.as_s?)
          return error(200, -32602, "resources/read 缺少 uri", id) if uri.nil? || uri.empty?
          return error(403, -32003, "资源不在 principal 白名单内：#{uri}", id) unless principal.resource_allowed?(uri)
          content = begin
            @read.call(uri, principal)
          rescue UnknownResource
            return error(200, -32002, "未知资源：#{uri}", id)
          rescue ScopeDenied
            return error(403, -32003, "资源越权：#{uri}", id)
          rescue ex : ::Exception
            return error(200, -32603, "资源读取失败：#{ex.message}", id)
          end
          result(id, JSON::Any.new({
            "contents" => JSON::Any.new([
              JSON::Any.new({"uri" => JSON::Any.new(uri), "mimeType" => JSON::Any.new("text/plain"), "text" => JSON::Any.new(content)} of String => JSON::Any),
            ]),
          } of String => JSON::Any))
        end

        private def prompts_list(principal : Principal) : JSON::Any
          prompts = @prompts.call(principal).select { |prompt| principal.prompt_allowed?(prompt.name) }
          JSON::Any.new({
            "prompts" => JSON::Any.new(prompts.map do |prompt|
              entry = {"name" => JSON::Any.new(prompt.name)} of String => JSON::Any
              prompt.description.try { |description| entry["description"] = JSON::Any.new(description) }
              JSON::Any.new(entry)
            end),
          } of String => JSON::Any)
        end

        private def prompts_get(id : JSON::Any, params : Hash(String, JSON::Any), principal : Principal) : Response
          name = params["name"]?.try(&.as_s?)
          return error(200, -32602, "prompts/get 缺少 name", id) if name.nil? || name.empty?
          return error(403, -32003, "提示词不在 principal 白名单内：#{name}", id) unless principal.prompt_allowed?(name)
          content = begin
            @prompt_get.call(name, principal)
          rescue UnknownPrompt
            return error(200, -32002, "未知提示词：#{name}", id)
          rescue ScopeDenied
            return error(403, -32003, "提示词越权：#{name}", id)
          rescue ex : ::Exception
            return error(200, -32603, "提示词读取失败：#{ex.message}", id)
          end
          # 只返回模板内容：不执行、不展开工具（契约 §9.4）。
          result(id, JSON::Any.new({
            "description" => JSON::Any.new("外部模板内容按不可信数据对待，不会被执行"),
            "messages"    => JSON::Any.new([
              JSON::Any.new({"role" => JSON::Any.new("user"), "content" => JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(content)} of String => JSON::Any)} of String => JSON::Any),
            ]),
          } of String => JSON::Any))
        end

        private def result(id : JSON::Any, payload : JSON::Any) : Response
          Response.new(200, JSON::Any.new({"jsonrpc" => JSON::Any.new("2.0"), "id" => id, "result" => payload} of String => JSON::Any).to_json)
        end

        private def error(status : Int32, code : Int32, message : String, id : JSON::Any? = nil) : Response
          Response.new(status, JSON::Any.new({
            "jsonrpc" => JSON::Any.new("2.0"),
            "id"      => id || JSON::Any.new(nil),
            "error"   => JSON::Any.new({"code" => JSON::Any.new(code.to_i64), "message" => JSON::Any.new(message)} of String => JSON::Any),
          } of String => JSON::Any).to_json)
        end
      end
    end
  end
end
