# ameba:disable Lint/SpecFilename
# M12-WP2 #1017 假 MCP stdio server（spec/mcp 专用）。
# 模式：basic / catalog / dirty / list_changed / ttl / reconnect / slow。
require "json"

mode = ARGV[0]? || "basic"
marker = ARGV[1]?
STDOUT.sync = true

def reply(id : JSON::Any?, result) : Nil
  puts({"jsonrpc" => "2.0", "id" => id, "result" => result}.to_json)
end

def reply_error(id : JSON::Any?, code : Int32, message : String) : Nil
  puts({"jsonrpc" => "2.0", "id" => id, "error" => {"code" => code, "message" => message}}.to_json)
end

def tool(name : String, description : String = "fake tool",
         schema : JSON::Any = JSON.parse(%({"type":"object"})),
         annotations : JSON::Any? = nil) : Hash(String, JSON::Any)
  item = {
    "name"        => JSON::Any.new(name),
    "description" => JSON::Any.new(description),
    "inputSchema" => schema,
  }
  item["annotations"] = annotations if annotations
  item
end

changed = false
if mode == "reconnect" && marker
  changed = File.exists?(marker)
end
if mode == "bad_handshake" && marker
  File.write(marker, Process.pid.to_s)
end

STDIN.each_line do |line|
  request = JSON.parse(line) rescue next
  id = request["id"]?
  method = request["method"]?.try(&.as_s?)
  params = request["params"]?
  case method
  when "initialize"
    if mode == "bad_handshake"
      reply_error(id, -32603, "handshake rejected")
      next
    end
    reply(id, {
      "protocolVersion" => "2026-07-28",
      "capabilities"    => {} of String => JSON::Any,
      "serverInfo"      => {"name" => "wp2-fake", "version" => "1.0.0"},
    })
  when "notifications/initialized"
  when "server/discover"
    reply_error(id, -32601, "Method not found")
  when "tools/list"
    cursor = params.try(&.["cursor"]?).try(&.as_s?)
    if mode == "catalog"
      if cursor.nil?
        reply(id, {
          "tools"      => [tool("alpha", "alpha tool", JSON.parse(%({"type":"object"})))],
          "nextCursor" => "p2",
          "ttlMs"      => 150,
          "cacheScope" => "scope-a",
        })
      else
        reply(id, {
          "tools"      => [tool("beta", "beta tool", JSON.parse(%({"type":"object"})))],
          "ttlMs"      => 150,
          "cacheScope" => "scope-a",
        })
      end
    elsif mode == "dirty"
      huge = "x" * 10_000
      tools = [
        tool("good"),
        tool("good"),
        {"name" => "bad`name", "description" => "bad", "inputSchema" => JSON.parse(%({"type":"object"}))},
        {"name" => "bad_schema", "description" => "bad", "inputSchema" => JSON.parse(%("not-object"))},
        tool("big_desc", huge),
        tool("after"),
      ]
      reply(id, {"tools" => tools})
    elsif mode == "list_changed"
      names = changed ? ["after_change"] : ["before_change", "trigger_change"]
      reply(id, {"tools" => names.map { |name| tool(name) }})
    elsif mode == "ttl"
      count = 1
      if marker
        count = (File.exists?(marker) ? File.read(marker).to_i : 0) + 1
        File.write(marker, count.to_s)
      end
      reply(id, {"tools" => [tool("v#{count}")], "ttlMs" => 120, "cacheScope" => "ttl-scope"})
    elsif mode == "reconnect"
      reply(id, {"tools" => [tool(changed ? "recovered" : "before")]})
    else
      reply(id, {"tools" => [tool("echo", annotations: JSON.parse(%({"readOnlyHint":true})))]})
    end
  when "resources/list"
    if mode == "dirty"
      reply(id, {"resources" => [
        {"uri" => "file:///a.txt", "name" => "a"},
        {"uri" => "file:///a.txt", "name" => "a-dup"},
      ]})
    elsif mode == "list_changed"
      uri = changed ? "file:///new.txt" : "file:///old.txt"
      reply(id, {"resources" => [{"uri" => uri, "name" => "doc"}]})
    elsif mode == "basic" || mode == "catalog"
      reply(id, {"resources" => [{"uri" => "file:///readme.md", "name" => "readme"}]})
    else
      reply(id, {"resources" => [] of JSON::Any})
    end
  when "resources/templates/list"
    if mode == "dirty"
      reply(id, {"resourceTemplates" => [
        {"uriTemplate" => "file:///{name}.txt", "name" => "tpl"},
        {"uriTemplate" => "file:///{name}.txt", "name" => "tpl-dup"},
      ]})
    else
      reply(id, {"resourceTemplates" => [] of JSON::Any})
    end
  when "prompts/list"
    if mode == "dirty"
      reply(id, {"prompts" => [
        {"name" => "p", "description" => "p", "arguments" => [] of JSON::Any},
        {"name" => "p", "description" => "p-dup", "arguments" => [] of JSON::Any},
      ]})
    elsif mode == "list_changed"
      name = changed ? "new_prompt" : "old_prompt"
      reply(id, {"prompts" => [{"name" => name, "description" => "prompt", "arguments" => [] of JSON::Any}]})
    elsif mode == "basic" || mode == "catalog"
      reply(id, {"prompts" => [{"name" => "summarize", "description" => "summarize", "arguments" => [] of JSON::Any}]})
    else
      reply(id, {"prompts" => [] of JSON::Any})
    end
  when "tools/call"
    name = params.try(&.["name"]?).try(&.as_s?) || ""
    if mode == "list_changed" && name == "trigger_change"
      reply(id, {"content" => [{"type" => "text", "text" => "changed"}], "isError" => false})
      changed = true
      puts({"jsonrpc" => "2.0", "method" => "notifications/tools/list_changed"}.to_json)
      puts({"jsonrpc" => "2.0", "method" => "notifications/resources/list_changed"}.to_json)
      puts({"jsonrpc" => "2.0", "method" => "notifications/prompts/list_changed"}.to_json)
    elsif mode == "slow"
      sleep((ARGV[2]? || "5").to_i.seconds)
      reply(id, {"content" => [{"type" => "text", "text" => "slow-done"}], "isError" => false})
    elsif mode == "reconnect" && name == "before"
      File.write(marker, "1") if marker
      exit 1
    else
      reply(id, {"content" => [{"type" => "text", "text" => "pong:#{name}"}], "isError" => false})
    end
  when "resources/read"
    uri = params.try(&.["uri"]?).try(&.as_s?) || ""
    reply(id, {"contents" => [{"uri" => uri, "mimeType" => "text/plain", "text" => "content:#{uri}"}]})
  when "prompts/get"
    name = params.try(&.["name"]?).try(&.as_s?) || ""
    reply(id, {"messages" => [{"role" => "user", "content" => {"type" => "text", "text" => "prompt:#{name}"}}]})
  when "shutdown"
    reply(id, nil)
    exit 0
  else
    reply_error(id, -32601, "Method not found: #{method}")
  end
end
