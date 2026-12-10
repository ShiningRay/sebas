# 供 `spec/mcp/stdio_client_spec.cr` 编译的假 MCP server。
#
# 用 Crystal 源码而不是脚本，保证三平台行为一致（不依赖 bash/python）。
# 模式由 ARGV[0] 选择：
# - ok：正常握手与 tools/call 回显
# - noisy：启动即向 stdout 打非 JSON 行（协议污染）
# - crash：启动即退出（连接失败）
# - crash_once：首次连接正常，tools/call 时退出；二次连接（marker 已存在）返回 recovered 工具
# - hang：tools/call 永不返回（超时路径）
# - grandchild：tools/call 时派生一个共享 stdout 的子进程并回传其 pid（孤儿回收）
# - polluted：tools/call 时先打一行垃圾再回响应
# - sleep：只睡（供 grandchild 派生的子进程使用）
require "json"

mode = ARGV[0]? || "ok"
marker = ARGV[1]?

STDOUT.sync = true

if mode == "sleep"
  sleep 1.hour
  exit 0
end

def reply(id : JSON::Any?, result) : Nil
  body = {"jsonrpc" => "2.0", "id" => id, "result" => result}
  puts(body.to_json)
end

def reply_error(id : JSON::Any?, code : Int32, message : String) : Nil
  puts({"jsonrpc" => "2.0", "id" => id, "error" => {"code" => code, "message" => message}}.to_json)
end

def tool_list(name : String) : Hash(String, JSON::Any)
  {
    "tools" => JSON.parse([{
      "name"        => name,
      "description" => "fake tool",
      "inputSchema" => {"type" => "object"},
    }].to_json),
  }
end

if mode == "noisy"
  puts "this line is not json-rpc"
end

exit 1 if mode == "crash"

recovered = false
if mode == "crash_once" && (path = marker)
  if File.exists?(path)
    recovered = true
  else
    File.write(path, "1")
  end
end

STDIN.each_line do |line|
  request = JSON.parse(line) rescue next
  id = request["id"]?
  method = request["method"]?.try(&.as_s?)
  case method
  when "initialize"
    reply(id, {
      "protocolVersion" => "2025-11-25",
      "capabilities"    => {} of String => JSON::Any,
      "serverInfo"      => {"name" => "fake", "version" => "1.0.0"},
    })
  when "notifications/initialized"
    # 通知无响应
  when "server/discover"
    reply_error(id, -32601, "Method not found")
  when "tools/list"
    reply(id, tool_list(recovered ? "recovered" : "echo"))
  when "resources/list"
    reply(id, {"resources" => [] of JSON::Any})
  when "resources/templates/list"
    reply(id, {"resourceTemplates" => [] of JSON::Any})
  when "prompts/list"
    reply(id, {"prompts" => [] of JSON::Any})
  when "tools/call"
    case mode
    when "crash_once"
      exit 1
    when "hang"
      sleep 1.hour
    when "grandchild"
      child = Process.new(Process.executable_path.as(String), ["sleep"])
      reply(id, {"content" => [{"type" => "text", "text" => child.pid.to_s}], "isError" => false})
    when "polluted"
      puts "garbage before response"
      reply(id, {"content" => [{"type" => "text", "text" => "ok"}], "isError" => false})
    else
      name = request["params"]["name"].as_s
      reply(id, {"content" => [{"type" => "text", "text" => "pong:#{name}"}], "isError" => false})
    end
  when "shutdown"
    reply(id, nil)
    exit 0
  else
    reply_error(id, -32601, "Method not found: #{method}")
  end
end
