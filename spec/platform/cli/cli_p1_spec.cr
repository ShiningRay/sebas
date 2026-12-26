# frozen_string_literal: true

require "spec"
require "file_utils"
require "json"
require "random/secure"
require "socket"
require "../../../src/sebas"

private def cli1057_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1057-unit", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1057_run(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def cli1057_map_payload(request : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
  payload = request.dup
  payload.delete("type")
  payload.delete("id")
  payload
end

private class Cli1057EchoIpcServer
  getter port : Int32
  getter requests = [] of Hash(String, JSON::Any)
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

  def clear : Nil
    @mutex.synchronize { @requests.clear }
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
    io.puts JSON::Any.new({
      "type"    => JSON::Any.new("response"),
      "id"      => id,
      "ok"      => JSON::Any.new(true),
      "payload" => JSON::Any.new({} of String => JSON::Any),
    }).to_json
  ensure
    io.close rescue nil
  end
end

private def cli1057_with_server(name : String, &)
  root = cli1057_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  File.write(home / "config.yaml", "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\nagents:\n  main: { model: fake/chat }\n")
  server = Cli1057EchoIpcServer.new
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
    yield({server: server, root: root, home: home, discovery: discovery})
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
    begin
      FileUtils.rm_rf(root)
    rescue
      nil
    end
  end
end

private def cli1057_map_ok(server : Cli1057EchoIpcServer, args : Array(String),
                           stdin : String = "") : Hash(String, JSON::Any)
  server.clear
  code, _, error_text = cli1057_run(args, stdin)
  code.should eq(0)
  error_text.should eq("")
  server.last_request || raise "missing IPC request for #{args.inspect}"
end

private def cli1057_map_error(server : Cli1057EchoIpcServer, args : Array(String),
                              stdin : String = "") : JSON::Any
  server.clear
  code, output, error_text = cli1057_run(args, stdin)
  code.should eq(2)
  output.should eq("")
  server.requests.size.should eq(0)
  payload = JSON.parse(error_text)
  payload["exit"].as_i.should eq(2)
  payload
end

private def cli1057_error_frame(message : String, code : String? = nil,
                                status : Int32? = nil) : Hash(String, JSON::Any)
  hash = {"error" => JSON::Any.new(message)} of String => JSON::Any
  hash["code"] = JSON::Any.new(code) if code
  hash["status"] = JSON::Any.new(status.to_i64) if status
  hash
end

module Sebas
  module Platform
    module CLI
      describe "M12.5-WP3 P1 agents CLI 与错误码（#1057）" do
        it "P1Catalog/help：agents.get/create 注册且 P0Catalog.commands 保持 39 条；P1/P2 不升格" do
          P0Catalog.commands.size.should eq(39)
          P1Catalog.agent_commands.map(&.ipc).should eq(["agents.get", "agents.create"])
          P0Catalog.commands.map(&.ipc).should_not contain("agents.get")
          P0Catalog.commands.map(&.ipc).should_not contain("agents.create")

          code, output, error_text = cli1057_run(["help", "agents"])
          code.should eq(0)
          error_text.should eq("")
          output.should contain("agents get")
          output.should contain("agents create")
          output.should contain("agents.list")
          output.should contain("--tags")
          output.should contain("--tools-allow")
          output.should contain("--persona-patch")

          code, help_out, help_err = cli1057_run(["agents", "create", "--help"])
          code.should eq(0)
          help_err.should eq("")
          help_out.should contain("sebas agents create <id>")
          help_out.should_not contain("--persona-file")

          code, top_out, _ = cli1057_run(["help"])
          code.should eq(0)
          top_out.should contain("sebas agents list [options]")
          top_out.should contain("sebas agents get [options]")
          top_out.should contain("sebas agents create [options]")
        end

        it "agents get/create flag→payload 对照、--input 冲突与参数错误不发请求" do
          cli1057_with_server("map") do |env|
            server = env[:server]

            get_req = cli1057_map_ok(server, ["agents", "get", "main"])
            get_req["type"].as_s.should eq("agents.get")
            JSON.parse(cli1057_map_payload(get_req).to_json).should eq(
              JSON.parse(%({"agent_id":"main"})))

            flag_get = cli1057_map_ok(server, ["--json", "agents", "get", "--agent-id", "worker"])
            flag_get["type"].as_s.should eq("agents.get")
            JSON.parse(cli1057_map_payload(flag_get).to_json).should eq(
              JSON.parse(%({"agent_id":"worker"})))

            list_req = cli1057_map_ok(server, ["agents", "list"])
            list_req["type"].as_s.should eq("agents.list")
            JSON.parse(cli1057_map_payload(list_req).to_json).should eq(JSON.parse("{}"))

            create_req = cli1057_map_ok(server, [
              "agents", "create", "fresh",
              "--template", "tpl",
              "--display-name", "New One",
              "--model", "fake/chat",
              "--tags", "ops",
              "--tags", "cli,test",
              "--persona-patch", "patch text",
              "--avatar", "🤖",
              "--provider", "fake",
              "--memory-window", "12",
              "--tools-allow", "read",
              "--tools-allow", "write,edit",
              "--category", "ops",
            ])
            create_req["type"].as_s.should eq("agents.create")
            expected = JSON.parse(<<-JSON
              {
                "agent_id":"fresh",
                "template":"tpl",
                "display_name":"New One",
                "model":"fake/chat",
                "tags":["ops","cli","test"],
                "persona_patch":"patch text",
                "avatar":"🤖",
                "provider":"fake",
                "memory_window":12,
                "tools_allow":["read","write","edit"],
                "category":"ops"
              }
              JSON
            )
            JSON.parse(cli1057_map_payload(create_req).to_json).should eq(expected)

            body = env[:root] / "create.json"
            File.write(body, %({"agent_id":"from-input","template":"tpl"}))
            from_input = cli1057_map_ok(server, ["agents", "create", "--input", body.to_s, "--model", "fake/chat"])
            JSON.parse(cli1057_map_payload(from_input).to_json).should eq(
              JSON.parse(%({"agent_id":"from-input","template":"tpl","model":"fake/chat"})))

            stdin_create = cli1057_map_ok(server, ["agents", "create", "--input", "-"], %({"agent_id":"stdin-id"}))
            JSON.parse(cli1057_map_payload(stdin_create).to_json).should eq(
              JSON.parse(%({"agent_id":"stdin-id"})))

            cli1057_map_error(server, ["agents", "create", "fresh", "--input", body.to_s])
            cli1057_map_error(server, ["agents", "get"])
            cli1057_map_error(server, ["agents", "get", "main", "extra"])
            cli1057_map_error(server, ["agents", "get", "--agent-id", "main", "extra"])
            cli1057_map_error(server, ["agents", "create", "--persona-file", "persona.md", "fresh"])
            cli1057_map_error(server, ["agents", "create", "--api-key", "x", "fresh"])
            cli1057_map_error(server, ["agents", "create", "fresh", "--memory-window", "abc"])
            cli1057_map_error(server, ["agents", "create", "--input", "-"], %({"agent_id":"x","type":"hijack"}))
            cli1057_map_error(server, ["agents", "create", "--json", "--pretty", "fresh"])
            cli1057_map_error(server, ["agents", "nope"])
          end
        end

        it "ExitMapper 只读 code/显式登记，不做旧命令文案启发式；accounts list 命令识别" do
          ExitMapper.classify_error("agents.get", cli1057_error_frame("x", code: "not_found"))[0].should eq(ExitCodes::NOT_FOUND)
          ExitMapper.classify_error("agents.get", cli1057_error_frame("x", code: "unauthorized"))[0].should eq(ExitCodes::AUTH)
          ExitMapper.classify_error("agents.get", cli1057_error_frame("x", status: 401))[0].should eq(ExitCodes::AUTH)
          ExitMapper.classify_error("agents.get", cli1057_error_frame("x", code: "invalid_request"))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("agents.get", cli1057_error_frame("not_found: agent 'ghost'"))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("agents.get", cli1057_error_frame("x"))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("runs.get", cli1057_error_frame("run not found"))[0].should eq(ExitCodes::NOT_FOUND)
          ExitMapper.classify_error("sessions.list", cli1057_error_frame("sessions.list requires an authenticated hello handshake"))[0].should eq(ExitCodes::AUTH)

          AccountsCommand.list_command?([] of String).should be_true
          AccountsCommand.list_command?(["list"]).should be_true
          AccountsCommand.list_command?(["--json", "list"]).should be_true
          AccountsCommand.list_command?(["list", "--pretty"]).should be_true
          AccountsCommand.list_command?(["--jq", ".accounts", "list"]).should be_true
          AccountsCommand.list_command?(["--json"]).should be_false
          AccountsCommand.list_command?(["--help"]).should be_false
          AccountsCommand.list_command?(["probe"]).should be_false
          AccountsCommand.list_command?(["status", "email/mail"]).should be_false
          AccountsCommand.list_command?(["--bogus", "list"]).should be_false

          help_code, help_out, help_err = cli1057_run(["accounts", "list", "--help"])
          help_code.should eq(0)
          help_err.should eq("")
          help_out.should contain("sebas accounts list")
        end
      end
    end
  end
end
