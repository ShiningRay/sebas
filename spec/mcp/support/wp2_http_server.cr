# ameba:disable Lint/SpecFilename
require "http/server"
require "json"
require "uri"
require "set"
require "../../../src/mcp/auth/metadata"

# M12-WP2 #1017：本地环回 Streamable HTTP MCP + OAuth metadata/token 假服务。
# 仅用于 spec；生产配置没有 allow_private，测试通过显式选项注入环回例外。
class Wp2HttpMcpServer
  getter port : Int32
  getter valid_tokens : Set(String)
  getter? auth_required : Bool
  getter token_requests : Int32 = 0
  getter unauthorized_requests : Int32 = 0
  getter missing_auth_requests : Int32 = 0
  getter total_requests : Int32 = 0
  getter tool_calls : Int32 = 0
  getter seen_auth_headers = [] of String?
  getter token_forms = [] of String
  property? rotate_on_tool_call : Bool = false
  property? token_endpoint_failure : Bool = false
  property slow_tool_seconds : Int32 = 0
  @rotated = false

  def initialize(@auth_required : Bool = true, @valid_tokens : Set(String) = Set{"initial-token"})
    @server = HTTP::Server.new { |ctx| handle(ctx) }
    socket = @server.bind_tcp("127.0.0.1", 0)
    @port = socket.port
    spawn { @server.listen rescue nil }
  end

  def origin : String
    "http://127.0.0.1:#{@port}"
  end

  def mcp_endpoint : String
    "#{origin}/mcp"
  end

  def token_endpoint_url : String
    "#{origin}/token"
  end

  def issuer : String
    origin
  end

  def close : Nil
    @server.close rescue nil
  end

  def protected_resource_metadata : Sebas::Mcp::Auth::ProtectedResourceMetadata
    Sebas::Mcp::Auth::ProtectedResourceMetadata.new(
      resource: mcp_endpoint,
      authorization_servers: [issuer],
      scopes_supported: ["mcp:read"])
  end

  def auth_server_metadata : Sebas::Mcp::Auth::AuthorizationServerMetadata
    Sebas::Mcp::Auth::AuthorizationServerMetadata.new(
      issuer: issuer,
      authorization_endpoint: "#{origin}/authorize",
      token_endpoint: token_endpoint_url,
      code_challenge_methods_supported: ["S256"])
  end

  private def handle(context : HTTP::Server::Context) : Nil
    @total_requests += 1
    request = context.request
    case request.path
    when "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"
      json(context, protected_resource_metadata.to_json)
    when "/.well-known/oauth-authorization-server"
      json(context, auth_server_metadata.to_json)
    when "/token"
      handle_token(context)
    when "/mcp"
      handle_mcp(context)
    else
      context.response.status_code = 404
    end
  end

  private def handle_token(context : HTTP::Server::Context) : Nil
    @token_requests += 1
    form = context.request.body.try(&.gets_to_end) || ""
    @token_forms << form
    if @token_endpoint_failure
      context.response.status_code = 400
      json(context, %({"error":"invalid_grant"}))
      return
    end
    new_token = "refreshed-token-#{@token_requests}"
    @valid_tokens = Set{new_token}
    @rotated = true
    body = {
      "access_token"  => new_token,
      "token_type"    => "Bearer",
      "expires_in"    => 3600,
      "refresh_token" => "refresh-#{@token_requests}",
    }
    json(context, body.to_json)
  end

  # ameba:disable Metrics/CyclomaticComplexity — 测试用 mock 的协议分派，分支即语义
  private def handle_mcp(context : HTTP::Server::Context) : Nil
    request = context.request
    auth = request.headers["Authorization"]?
    @seen_auth_headers << auth
    if @auth_required
      if auth.nil? || auth.empty?
        @missing_auth_requests += 1
        @unauthorized_requests += 1
        context.response.status_code = 401
        return
      end
      expected = "Bearer #{@valid_tokens.first?}"
      if @valid_tokens.empty? || auth != expected
        @unauthorized_requests += 1
        context.response.status_code = 401
        return
      end
    end
    body = request.body.try(&.gets_to_end) || "{}"
    message = JSON.parse(body) rescue (context.response.status_code = 400; return)
    id = message["id"]?
    method = message["method"]?.try(&.as_s?)
    if id.nil?
      context.response.status_code = 202
      return
    end
    case method
    when "server/discover"
      result(context, id, {
        "protocolVersions" => ["2026-07-28"],
        "serverInfo"       => {"name" => "wp2-http", "version" => "1.0.0"},
        "capabilities"     => {} of String => String,
      })
    when "initialize"
      result(context, id, {
        "protocolVersion" => "2026-07-28",
        "capabilities"    => {} of String => String,
        "serverInfo"      => {"name" => "wp2-http", "version" => "1.0.0"},
      })
    when "tools/list"
      result(context, id, {
        "tools" => [{
          "name"        => "echo",
          "description" => "http echo",
          "inputSchema" => {"type" => "object"},
        }],
      })
    when "resources/list"
      result(context, id, {"resources" => [{"uri" => "file:///http.txt", "name" => "http"}]})
    when "resources/templates/list"
      result(context, id, {"resourceTemplates" => [] of String})
    when "prompts/list"
      result(context, id, {"prompts" => [{"name" => "brief", "description" => "brief", "arguments" => [] of String}]})
    when "tools/call"
      sleep(@slow_tool_seconds.seconds) if @slow_tool_seconds > 0
      if @rotate_on_tool_call && !@rotated
        @rotated = true
        @valid_tokens = Set(String).new
        @unauthorized_requests += 1
        context.response.status_code = 401
        return
      end
      @tool_calls += 1
      name = message["params"]?.try(&.["name"]?).try(&.as_s?) || ""
      result(context, id, {
        "content" => [{"type" => "text", "text" => "pong:#{name}"}],
        "isError" => false,
      })
    when "resources/read"
      uri = message["params"]?.try(&.["uri"]?).try(&.as_s?) || ""
      result(context, id, {"contents" => [{"uri" => uri, "text" => "http-content:#{uri}"}]})
    when "prompts/get"
      name = message["params"]?.try(&.["name"]?).try(&.as_s?) || ""
      result(context, id, {"messages" => [{"role" => "user", "content" => {"type" => "text", "text" => "http-prompt:#{name}"}}]})
    else
      error(context, id, -32601, "Method not found")
    end
  end

  private def result(context, id : JSON::Any, result : T) : Nil forall T
    json(context, %({"jsonrpc":"2.0","id":#{id.to_json},"result":#{result.to_json}}))
  end

  private def error(context, id : JSON::Any, code : Int32, message : String) : Nil
    json(context, %({"jsonrpc":"2.0","id":#{id.to_json},"error":{"code":#{code},"message":#{message.to_json}}}))
  end

  private def json(context : HTTP::Server::Context, body : String) : Nil
    context.response.content_type = "application/json"
    context.response.print(body)
  end
end
