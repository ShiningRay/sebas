# frozen_string_literal: true

# spec-external-ok: messages.send CLI 映射用例（M12.5-WP4 #1058）：echo IPC
# 服务对照 flag→payload、--input 合并/冲突、必参缺失与错误码映射（本地
# socket，无外部网络）。装配范本同 cli_p1_spec.cr（WP3 #1057）。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "socket"
require "../../../src/sebas"

private class MsgWp4EchoIpcServer
  getter port : Int32
  getter requests = [] of Hash(String, JSON::Any)
  property responses : Array(Hash(String, JSON::Any))? = nil

  @mutex = Mutex.new

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { accept_loop }
  end

  def close : Nil
    @server.close
  rescue
    nil
  end

  def last_request : Hash(String, JSON::Any)?
    @mutex.synchronize { @requests.last? }
  end

  def request_count : Int32
    @mutex.synchronize { @requests.size }
  end

  def clear : Nil
    @mutex.synchronize do
      @requests.clear
      @responses = nil
    end
  end

  private def accept_loop : Nil
    loop do
      io = @server.accept
      spawn handle(io)
    rescue
      break
    end
  end

  private def handle(io : TCPSocket) : Nil
    io.sync = true
    hello = io.gets
    return if hello.nil?
    io.puts JSON::Any.new({
      "type"     => JSON::Any.new("hello_ack"),
      "protocol" => JSON::Any.new("sebas.ipc"),
      "version"  => JSON::Any.new(1_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }).to_json
    line = io.gets
    return if line.nil?
    request = JSON.parse(line).as_h
    @mutex.synchronize { @requests << request }
    id = request["id"]? || JSON::Any.new("")
    scripted = @mutex.synchronize { @responses.try(&.shift?) }
    frame = scripted || JSON::Any.new({
      "type"    => JSON::Any.new("response"),
      "ok"      => JSON::Any.new(true),
      "payload" => JSON::Any.new({} of String => JSON::Any),
    }).as_h
    frame["id"] = id
    io.puts JSON::Any.new(frame).to_json
  ensure
    io.close rescue nil
  end
end

private def msg_wp4_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-msg-wp4-cli", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def msg_wp4_run(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def msg_wp4_with_server(name : String, &)
  root = msg_wp4_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  File.write(home / "config.yaml", "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\nagents:\n  main: { model: fake/chat }\n")
  server = MsgWp4EchoIpcServer.new
  discovery = home / "data" / "ipc" / "discovery.json"
  Dir.mkdir_p(discovery.parent)
  File.write(discovery, JSON::Any.new({
    "protocol"  => JSON::Any.new("sebas.ipc"),
    "version"   => JSON::Any.new(1_i64),
    "transport" => JSON::Any.new("tcp"),
    "host"      => JSON::Any.new("127.0.0.1"),
    "port"      => JSON::Any.new(server.port.to_i64),
    "token"     => JSON::Any.new("echo-token"),
  }).to_json)
  previous_home = ENV["SEBAS_HOME"]?
  previous_token = ENV["SEBAS_TOKEN"]?
  previous_discovery = ENV["SEBAS_DISCOVERY"]?
  ENV["SEBAS_HOME"] = home.to_s
  ENV.delete("SEBAS_TOKEN")
  ENV.delete("SEBAS_DISCOVERY")
  begin
    yield({server: server, root: root, home: home})
  ensure
    server.close
    if previous_home
      ENV["SEBAS_HOME"] = previous_home
    else
      ENV.delete("SEBAS_HOME")
    end
    if previous_token
      ENV["SEBAS_TOKEN"] = previous_token
    else
      ENV.delete("SEBAS_TOKEN")
    end
    if previous_discovery
      ENV["SEBAS_DISCOVERY"] = previous_discovery
    else
      ENV.delete("SEBAS_DISCOVERY")
    end
    FileUtils.rm_rf(root)
  end
end

private def msg_wp4_map_ok(server : MsgWp4EchoIpcServer, args : Array(String),
                           stdin : String = "") : Hash(String, JSON::Any)
  server.clear
  code, output, error_text = msg_wp4_run(args, stdin)
  code.should eq(0), "expected exit 0 for #{args.inspect}, stderr=#{error_text}"
  error_text.should eq("")
  output.should_not eq("")
  server.last_request || raise "missing IPC request for #{args.inspect}"
end

private def msg_wp4_map_error(server : MsgWp4EchoIpcServer, args : Array(String),
                              stdin : String = "", expected_exit : Int32 = 2) : JSON::Any
  server.clear
  code, output, error_text = msg_wp4_run(args, stdin)
  code.should eq(expected_exit), "expected exit #{expected_exit} for #{args.inspect}, got #{code}: #{error_text}"
  output.should eq("")
  server.request_count.should eq(0)
  JSON.parse(error_text)
end

module Sebas
  module Platform
    module CLI
      describe "messages.send CLI 映射（M12.5-WP4 #1058）" do
        it "注册：message 组 + send 子命令；P0Catalog.commands 仍为 §4.1 P0 39 条闭集" do
          P1Catalog.message_commands.size.should eq(1)
          command = P1Catalog.message_commands.first
          command.group.should eq("message")
          command.words.should eq(%w[send])
          command.ipc.should eq("messages.send")
          command.required_keys.should eq(["agent_id", "text"])
          P0Catalog.commands.size.should eq(39)
        end

        it "flag→payload 对照：positional/--agent-id/--session-key/--idempotency-key/--input" do
          msg_wp4_with_server("map") do |env|
            server = env[:server]

            request = msg_wp4_map_ok(server, ["message", "send", "main", "--text", "hello world",
                                              "--session-key", "agent:main:acc1:email:peer1", "--idempotency-key", "k1"])
            request["type"].as_s.should eq("messages.send")
            JSON.parse(request.reject("type").reject("id").to_json).should eq(JSON.parse(<<-JSON
              {
                "agent_id":"main",
                "text":"hello world",
                "session_key":"agent:main:acc1:email:peer1",
                "idempotency_key":"k1"
              }
              JSON
            ))

            flag_req = msg_wp4_map_ok(server, ["message", "send", "--agent-id", "main", "--text", "hi"])
            flag_req["type"].as_s.should eq("messages.send")
            JSON.parse(flag_req.reject("type").reject("id").to_json).should eq(
              JSON.parse(%({"agent_id":"main","text":"hi"})))

            body = env[:root] / "send.json"
            File.write(body, %({"agent_id":"from-input","text":"via input"}))
            input_req = msg_wp4_map_ok(server, ["message", "send", "--input", body.to_s, "--idempotency-key", "k9"])
            JSON.parse(input_req.reject("type").reject("id").to_json).should eq(JSON.parse(<<-JSON
              {
                "agent_id":"from-input",
                "text":"via input",
                "idempotency_key":"k9"
              }
              JSON
            ))

            stdin_req = msg_wp4_map_ok(server, ["message", "send", "--input", "-"], %({"agent_id":"s","text":"stdin"}))
            JSON.parse(stdin_req.reject("type").reject("id").to_json).should eq(
              JSON.parse(%({"agent_id":"s","text":"stdin"})))
          end
        end

        it "参数错误与 --input 冲突退 2 且不发请求；错误帧 code 映射退出码（404→5）" do
          msg_wp4_with_server("errors") do |env|
            server = env[:server]
            body = env[:root] / "conflict.json"
            File.write(body, %({"agent_id":"x","text":"dup"}))

            msg_wp4_map_error(server, ["message", "send", "main"])                                       # 缺 --text
            msg_wp4_map_error(server, ["message", "send"])                                               # 缺 agent_id/text
            msg_wp4_map_error(server, ["message", "send", "main", "--text", "hi", "--input", body.to_s]) # input 冲突
            msg_wp4_map_error(server, ["message", "send", "--input", "-"], %({"agent_id":"x","text":"y","type":"hijack"}))
            msg_wp4_map_error(server, ["message", "send", "main", "--text", "hi", "--nope", "x"]) # 未知选项
            msg_wp4_map_error(server, ["message", "nope"])                                        # 未知子命令

            server.clear
            server.responses = [{
              "type"   => JSON::Any.new("response"),
              "id"     => JSON::Any.new(""),
              "ok"     => JSON::Any.new(false),
              "error"  => JSON::Any.new("not_found: session x"),
              "code"   => JSON::Any.new("not_found"),
              "status" => JSON::Any.new(404_i64),
            } of String => JSON::Any]
            code, output, _ = msg_wp4_run(["message", "send", "main", "--text", "hi"])
            code.should eq(5)
            output.should eq("")
          end
        end
      end
    end
  end
end
