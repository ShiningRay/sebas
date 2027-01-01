# frozen_string_literal: true

# M12.6-WP6 独立验收公共夹具（#1070）：隔离临时目录、真实 Gateway + store/调度、
# 捕获型 Provider、真实 IPC/HTTP 管理面与假时钟；只在临时目录与 127.0.0.1 回环运行，
# 不访问外部网络或真实渠道/provider。
require "spec"
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "random/secure"
require "socket"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/platform/config/loader"
require "../../src/platform/config/reload"
require "../../src/platform/bus/bus"
require "../../src/orchestration/notices/notices"
require "./gateway_spec_helper"

# Linux spec 二进制链接属性（同 M12.2/M12.3/M12.4 验收夹具，避免大 spec 链接导出问题）。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M126NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

class M126CaptureProvider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)
  @cursor = 0

  def initialize(@scripts : Array(String) = [] of String, @fail : Bool = false)
    super("fake/capture")
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    raise "m126 provider unavailable" if @fail
    text = @scripts[@cursor]? || "m126 ack"
    @cursor += 1
    ::Sebas::Providers::Completion.new(text, nil)
  end

  def seen_text : String
    @seen.flatten.map(&.content).join("\n")
  end

  def call_count : Int32
    @seen.size
  end
end

module M126Acc
  extend self

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M126NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m126-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    dir
  end

  def cleanup(dir : Path) : Nil
    FileUtils.rm_rf(dir)
    Fiber.yield
    GC.collect
    sleep 30.milliseconds
  end

  def wait_until(seconds : Time::Span = 10.seconds, &condition : -> Bool) : Bool
    deadline = Time.instant + seconds
    until Time.instant > deadline
      return true if condition.call
      sleep 10.milliseconds
    end
    condition.call
  end

  def notices_yaml(enabled : Bool = true, health_window_ms : Int32 = 30_000,
                   source_cooldown_ms : Int32 = 60_000, max_targets : Int32 = 100,
                   max_body_bytes : Int32 = 4096) : String
    <<-YAML
      notices:
        enabled: #{enabled}
        health_window_ms: #{health_window_ms}
        source_cooldown_ms: #{source_cooldown_ms}
        max_targets: #{max_targets}
        max_body_bytes: #{max_body_bytes}
      YAML
  end

  def config_yaml(agents : Array(Tuple(String, String)) = [
                    {"main", ""},
                    {"work", ""},
                  ],
                  notices : String? = nil,
                  http_token : String? = nil,
                  max_hops : Int32? = nil) : String
    String.build do |io|
      io << "gateway:\n"
      io << "  http: { port: 0"
      io << ", token: " << http_token.inspect if http_token
      io << " }\n"
      io << "  ipc: { port: 0 }\n"
      io << "  collaboration: { max_hops: #{max_hops} }\n" if max_hops
      if section = notices
        io << section
        io << "\n" unless section.ends_with?("\n")
      end
      io << "agents:\n"
      agents.each do |(id, extra)|
        io << "  " << id << ":\n    model: fake/" << id << "\n"
        extra.each_line(chomp: true) do |line|
          next if line.strip.empty?
          io << "    " << line << "\n"
        end
      end
    end
  end

  def build_gateway(dir : Path, yaml : String, config_path : Path? = nil,
                    &factory : (::Sebas::Platform::Config::AgentConfig, String?) -> ::Sebas::Providers::Provider) : ::Sebas::Platform::CLI::Gateway
    path = config_path || (dir / "config.yaml")
    File.write(path, yaml)
    config = ::Sebas::Platform::Config::Loader.from_content(yaml, dir)
    ::Sebas::Platform::CLI::Gateway.new(config, dir, path.to_s) do |agent, key|
      factory.call(agent, key)
    end
  end

  def close_gateway(gateway : ::Sebas::Platform::CLI::Gateway?,
                    dir : Path,
                    previous : ::Sebas::Platform::Config::Config) : Nil
    gateway.try(&.shutdown)
    ::Sebas::Platform::Config::CURRENT.set(previous)
    cleanup(dir)
  end

  def http_headers(token : String?) : HTTP::Headers
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    headers
  end

  def http_get(gateway : ::Sebas::Platform::CLI::Gateway, path : String,
               token : String? = nil) : HTTP::Client::Response
    HTTP::Client.get("http://127.0.0.1:#{gateway.http.port}#{path}",
      headers: http_headers(token))
  end

  def http_post(gateway : ::Sebas::Platform::CLI::Gateway, path : String, body : String,
                token : String? = nil) : HTTP::Client::Response
    HTTP::Client.post("http://127.0.0.1:#{gateway.http.port}#{path}",
      headers: http_headers(token), body: body)
  end

  def ipc_request(gateway : ::Sebas::Platform::CLI::Gateway, command : String,
                  params : Hash(String, ::JSON::Any) = {} of String => ::JSON::Any) : Hash(String, ::JSON::Any)
    client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
    begin
      raise "IPC handshake failed" if client.handshake.nil?
      response = client.request(command, params)
      raise "IPC no response for #{command}" if response.nil?
      response
    ensure
      client.close
    end
  end

  def ipc_raw_no_token(gateway : ::Sebas::Platform::CLI::Gateway,
                       command : String) : ::JSON::Any
    socket = TCPSocket.new("127.0.0.1", gateway.ipc.port)
    socket.sync = true
    socket.read_timeout = 5.seconds
    begin
      hello = {
        "type"     => ::JSON::Any.new("hello"),
        "protocol" => ::JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
        "version"  => ::JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
        "caps"     => ::JSON::Any.new([] of ::JSON::Any),
      }
      socket.puts(::JSON::Any.new(hello).to_json)
      socket.gets || raise "no handshake ack"
      socket.puts({
        "type" => ::JSON::Any.new(command),
        "id"   => ::JSON::Any.new("m126-raw"),
      }.to_json)
      line = socket.gets || raise "no raw response"
      ::JSON.parse(line)
    ensure
      socket.close
    end
  end

  def open_sse(gateway : ::Sebas::Platform::CLI::Gateway, token : String?) : TCPSocket
    socket = TCPSocket.new("127.0.0.1", gateway.http.port)
    socket.sync = true
    socket.read_timeout = 5.seconds
    socket.puts("GET /api/v1/events HTTP/1.1")
    socket.puts("Host: 127.0.0.1")
    if token
      auth_line = "Authorization: Bearer #{token}"
      socket.puts(auth_line)
    end
    socket.puts("Accept: text/event-stream")
    socket.puts("Connection: close")
    socket.puts("")
    connected = false
    20.times do
      line = socket.gets.to_s
      connected = true if line.includes?(": connected")
      break if connected
    end
    raise "SSE not connected" unless connected
    socket
  end

  def read_sse(socket : TCPSocket, needle : String) : String
    socket.read_timeout = 5.seconds
    loop do
      line = socket.gets
      raise "SSE closed before #{needle}" if line.nil?
      return line if line.starts_with?("data: ") && line.includes?(needle)
    end
  end

  def capture_log(*names : String, &)
    backend = ::Log::MemoryBackend.new
    names.each { |name| ::Log.builder.bind(name, ::Log::Severity::Trace, backend) }
    begin
      yield backend
    ensure
      names.each { |name| ::Log.builder.unbind(name, ::Log::Severity::Trace, backend) }
    end
  end

  def notice_key(agent_id : String) : String
    "agent:#{agent_id}:internal:notice:system"
  end

  def delivery(broadcast_id : String, agent_id : String,
               kind : String = "operator", severity : String = "warning",
               title : String? = "升级提醒", body : String = "今晚升级",
               source : String = "operator") : ::Sebas::Orchestration::Notices::Delivery
    broadcast = ::Sebas::Orchestration::Notices::Broadcast.new(
      broadcast_id, kind, severity, title, body, source, ::Time.utc.to_rfc3339, [agent_id]
    )
    ::Sebas::Orchestration::Notices::Delivery.build(broadcast, agent_id)
  end

  def tool_call(agent_id : String, content : String, expect_reply : Bool? = nil,
                hops : Int64? = nil) : String
    args = {"agent" => ::JSON::Any.new(agent_id), "content" => ::JSON::Any.new(content)}
    args["expect_reply"] = ::JSON::Any.new(expect_reply) unless expect_reply.nil?
    args["hops"] = ::JSON::Any.new(hops) unless hops.nil?
    payload = {"tool" => ::JSON::Any.new("message_agent"), "args" => ::JSON::Any.new(args)}
    "```json\n#{::JSON::Any.new(payload).to_json}\n```"
  end

  def account_event(event_id : String, kind : String, account : String = "acc-1",
                    previous : String? = nil) : ::Sebas::Platform::Bus::AccountEvent
    ::Sebas::Platform::Bus::AccountEvent.new(event_id, "email", account, kind, previous)
  end
end
