# frozen_string_literal: true

require "spec"
require "file_utils"
require "json"
require "random/secure"
require "socket"
require "../../../src/sebas"

private def cli1056_map_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1056-map", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1056_map_run(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def cli1056_map_payload(request : Hash(String, JSON::Any), keep_id : Bool = false) : Hash(String, JSON::Any)
  payload = request.dup
  payload.delete("type")
  payload.delete("id") unless keep_id
  payload
end

private class Cli1056EchoIpcServer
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

private def cli1056_map_with_server(name : String, &)
  root = cli1056_map_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  File.write(home / "config.yaml", "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\nagents:\n  main: { model: fake/chat }\n")
  discovery_dir = home / "data" / "ipc"
  Dir.mkdir_p(discovery_dir)
  server = Cli1056EchoIpcServer.new
  discovery = discovery_dir / "discovery.json"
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

private def cli1056_map_ok(server : Cli1056EchoIpcServer, args : Array(String),
                           stdin : String = "") : Hash(String, JSON::Any)
  server.clear
  code, _, error_text = cli1056_map_run(args, stdin)
  code.should eq(0)
  error_text.should eq("")
  server.last_request || raise "missing IPC request for #{args.inspect}"
end

private def cli1056_map_error(server : Cli1056EchoIpcServer, args : Array(String),
                              stdin : String = "") : JSON::Any
  server.clear
  code, output, error_text = cli1056_map_run(args, stdin)
  code.should eq(2)
  output.should eq("")
  server.requests.size.should eq(0)
  payload = JSON.parse(error_text)
  payload["exit"].as_i.should eq(2)
  payload
end

private def cli1056_map_assert(server : Cli1056EchoIpcServer, args : Array(String),
                               ipc : String, expected_json : String,
                               keep_id : Bool = false) : Nil
  request = cli1056_map_ok(server, args)
  request["type"].as_s.should eq(ipc)
  JSON.parse(cli1056_map_payload(request, keep_id).to_json).should eq(JSON.parse(expected_json))
end

module Sebas
  module Platform
    module CLI
      describe "M12.5-WP2 P0 flag→payload 对照与必填/冲突（#1056）" do
        it "E5 §4.1 每个命令的 flag/位置参数映射为真实 IPC frame；必填缺失/未知参数退 2 不发请求" do
          cli1056_map_with_server("map") do |env|
            server = env[:server]
            root = env[:root]

            cli1056_map_assert(server, ["agents", "list"], "agents.list", "{}")
            cli1056_map_assert(server, ["templates", "list"], "templates.list", "{}")
            cli1056_map_assert(server,
              ["templates", "clone", "tpl", "new-id", "--persona-patch", "patch text"],
              "templates.clone", %({"template":"tpl","new_id":"new-id","persona_patch":"patch text"}))
            cli1056_map_assert(server,
              ["sessions", "list", "--status", "active", "--kind", "user", "--agent-id", "main"],
              "sessions.list", %({"status":"active","kind":"user","agent_id":"main"}))
            cli1056_map_assert(server,
              ["sessions", "read", "sk-1", "--after-cursor", "5", "--limit", "3"],
              "sessions.read", %({"session_key":"sk-1","after_cursor":5,"limit":3}))
            cli1056_map_assert(server,
              ["sessions", "read", "--session-key", "sk-2"],
              "sessions.read", %({"session_key":"sk-2"}))
            cli1056_map_assert(server,
              ["sessions", "steer", "sk-1", "--payload", "fix", "--turn-id", "t1", "--generation", "4"],
              "sessions.steer", %({"session_key":"sk-1","payload":"fix","target_turn_id":"t1","target_generation":4}))
            cli1056_map_assert(server, ["sessions", "steer", "get", "sk-1"],
              "sessions.steer.get", %({"session_key":"sk-1"}))
            cli1056_map_assert(server, ["sessions", "lifecycle", "--status", "active"],
              "sessions.lifecycle", %({"status":"active"}))
            cli1056_map_assert(server, ["sessions", "dormant", "--older-than-days", "7"],
              "sessions.dormant", %({"older_than_days":7}))
            cli1056_map_assert(server, ["sessions", "archive", "sk-1"],
              "sessions.archive", %({"session_key":"sk-1"}))
            cli1056_map_assert(server, ["sessions", "gc", "--archive-dir", "arch", "--confirm"],
              "sessions.gc", %({"archive_dir":"arch","confirm":true}))
            cli1056_map_assert(server, ["sessions", "queue", "get", "sk-1"],
              "sessions.queue.get", %({"session_key":"sk-1"}))
            cli1056_map_assert(server, ["sessions", "queue", "flush", "sk-1"],
              "sessions.queue.flush", %({"session_key":"sk-1"}))
            cli1056_map_assert(server, ["runs", "list", "--state", "all"],
              "runs.list", %({"state":"all"}))
            cli1056_map_assert(server, ["runs", "get", "r1"], "runs.get", %({"run_id":"r1"}))
            cli1056_map_assert(server, ["runs", "get", "--run-id", "r2"], "runs.get", %({"run_id":"r2"}))
            cli1056_map_assert(server, ["approvals", "list"], "approvals.pending", "{}")
            cli1056_map_assert(server, ["approvals", "approve", "ap1", "--by", "alice"],
              "approvals.approve", %({"id":"ap1","by":"alice"}), keep_id: true)
            cli1056_map_assert(server, ["approvals", "deny", "--id", "ap2", "--by", "bob"],
              "approvals.deny", %({"id":"ap2","by":"bob"}), keep_id: true)
            cli1056_map_assert(server, ["commitments", "list", "--state", "ready"],
              "commitments.list", %({"state":"ready"}))
            cli1056_map_assert(server, ["commitments", "get", "c1"],
              "commitments.get", %({"id":"c1"}), keep_id: true)
            cli1056_map_assert(server,
              ["commitments", "create", "--outcome", "write report", "--owner", "alice", "--state", "ready"],
              "commitments.create", %({"outcome":"write report","owner":"alice","state":"ready"}))
            cli1056_map_assert(server,
              ["commitments", "create", "positional outcome", "--missing-fields", "a", "--missing-fields", "b"],
              "commitments.create", %({"outcome":"positional outcome","missing_fields":["a","b"]}))
            cli1056_map_assert(server,
              ["commitments", "update", "c1", "--outcome", "new", "--paused", "false"],
              "commitments.update", %({"id":"c1","outcome":"new","paused":false}), keep_id: true)
            cli1056_map_assert(server, ["commitments", "pause", "c1"],
              "commitments.pause", %({"id":"c1"}), keep_id: true)
            cli1056_map_assert(server,
              ["commitments", "snooze", "c1", "--condition", "wait", "--next-wake-at", "2026-12-26T00:00:00Z"],
              "commitments.snooze", %({"id":"c1","next_wake_at":"2026-12-26T00:00:00Z","condition":"wait"}), keep_id: true)
            cli1056_map_assert(server, ["commitments", "complete", "c1"],
              "commitments.complete", %({"id":"c1"}), keep_id: true)
            cli1056_map_assert(server, ["commitments", "cancel", "c1"],
              "commitments.cancel", %({"id":"c1"}), keep_id: true)
            cli1056_map_assert(server, ["today", "view", "--owner", "alice", "--capacity", "4"],
              "today.view", %({"owner":"alice","capacity":4}))
            cli1056_map_assert(server,
              ["today", "dayend", "c1", "--op", "complete", "--new-planned-at", "2026-12-27T00:00:00Z", "--reason", "done"],
              "today.dayend", %({"id":"c1","op":"complete","new_planned_at":"2026-12-27T00:00:00Z","reason":"done"}), keep_id: true)
            cli1056_map_assert(server, ["checkpoints", "list", "c1"],
              "checkpoints.list", %({"commitment_id":"c1"}))
            cli1056_map_assert(server, ["deliveries", "list", "--commitment-id", "c1"],
              "deliveries.list", %({"commitment_id":"c1"}))
            cli1056_map_assert(server, ["health"], "system.health", "{}")
            cli1056_map_assert(server, ["config", "status"], "config.status", "{}")
            cli1056_map_assert(server, ["config", "reload"], "config.reload", "{}")
            cli1056_map_assert(server, ["config", "scheduling", "get"], "config.scheduling.get", "{}")
            cli1056_map_assert(server,
              ["config", "scheduling", "validate", "--scope", "gateway", "--yaml", "batch_mode: queue\n"],
              "config.scheduling.validate", %({"scope":"gateway","yaml":"batch_mode: queue\\n"}))
            cli1056_map_assert(server,
              ["config", "scheduling", "update", "--scope", "gateway", "--yaml", "batch_mode: debounce\n",
               "--operator", "cli", "--expected-revision", "2", "--flush-on-policy-change"],
              "config.scheduling.update",
              %({"scope":"gateway","yaml":"batch_mode: debounce\\n","operator":"cli","expected_revision":2,"flush_on_policy_change":true}))
            cli1056_map_assert(server,
              ["config", "scheduling", "reset", "--scope", "gateway", "--expected-revision", "3"],
              "config.scheduling.reset", %({"scope":"gateway","expected_revision":3}))
            cli1056_map_assert(server, ["metrics", "scheduling"], "metrics.scheduling", "{}")

            cli1056_map_error(server, ["sessions", "list", "--payload", "x"])["error"].as_s.should contain("unknown option")
            cli1056_map_error(server, ["sessions", "steer", "key"])["error"].as_s.should contain("missing required argument")
            cli1056_map_error(server, ["sessions", "gc", "--archive-dir", "arch"])["error"].as_s.should contain("--confirm")
            cli1056_map_error(server, ["templates", "clone", "tpl"])["error"].as_s.should contain("missing required argument")
            cli1056_map_error(server, ["sessions", "steer", "get"])["error"].as_s.should contain("missing required argument")
            cli1056_map_error(server, ["approvals", "approve"])["error"].as_s.should contain("missing required argument")
            cli1056_map_error(server, ["commitments", "create"])["error"].as_s.should contain("missing required argument")
            cli1056_map_error(server, ["today", "dayend", "--id", "c1"])["error"].as_s.should contain("--op")
            cli1056_map_error(server, ["config", "scheduling", "validate"])["error"].as_s.should contain("--yaml")
            cli1056_map_error(server, ["config", "scheduling", "update"])["error"].as_s.should contain("--yaml")
            cli1056_map_error(server, ["sessions", "steer", "key", "--payload", "x", "--generation", "abc"])["error"].as_s.should contain("integer")
            cli1056_map_error(server, ["commitments", "update", "c1", "--paused", "maybe"])["error"].as_s.should contain("true or false")
            cli1056_map_error(server, ["sessions", "--bogus"])["error"].as_s.should contain("unknown option")
            cli1056_map_error(server, ["agents", "list", "--session-key", "x"])["error"].as_s.should contain("unknown option")

            P0Catalog.commands.reject(&.required_keys.empty?).each do |command|
              cli1056_map_error(server, [command.group] + command.words)
            end

            input_file = root / "body.json"
            File.write(input_file, %({"outcome":"from input","state":"ready"}))
            from_file = cli1056_map_ok(server, ["commitments", "create", "--input", input_file.to_s, "--owner", "alice"])
            JSON.parse(cli1056_map_payload(from_file).to_json).should eq(
              JSON.parse(%({"outcome":"from input","state":"ready","owner":"alice"})))
            from_stdin = cli1056_map_ok(server, ["sessions", "read", "--input", "-"], %({"session_key":"stdin-key"}))
            JSON.parse(cli1056_map_payload(from_stdin).to_json).should eq(
              JSON.parse(%({"session_key":"stdin-key"})))
            cli1056_map_error(server, ["commitments", "create", "--input", input_file.to_s, "--outcome", "x"])
            cli1056_map_error(server, ["sessions", "read", "pos-key", "--input", "-"], %({"session_key":"stdin-key"}))
            cli1056_map_error(server, ["commitments", "create", "--input", "-"], %({"type":"hijack","outcome":"x"}))
          end
        end
      end
    end
  end
end
