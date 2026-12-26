require "spec"
require "file_utils"
require "http/client"
require "json"
require "socket"
require "../../src/sebas"
require "../../src/admin/ipc/server"
require "../../src/admin/http/server"
require "../../src/admin/service/result"

private def cli1057_admin_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-agents-get-1057", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1057_ipc_raw(port : Int32, token : String?, type : String,
                            params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
  socket = TCPSocket.new("127.0.0.1", port)
  socket.sync = true
  socket.read_timeout = 5.seconds
  begin
    hello = {
      "type"     => JSON::Any.new("hello"),
      "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
      "version"  => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }
    hello["token"] = JSON::Any.new(token) if token
    socket.puts(JSON::Any.new(hello).to_json)
    socket.gets || raise "no handshake ack"
    frame = params.dup
    frame["type"] = JSON::Any.new(type)
    frame["id"] = JSON::Any.new("cli1057-#{type}")
    socket.puts(JSON::Any.new(frame).to_json)
    line = socket.gets || raise "no response for #{type}"
    JSON.parse(line)
  ensure
    socket.close
  end
end

private def cli1057_http_get(port : Int32, path : String, token : String? = nil) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  HTTP::Client.get("http://127.0.0.1:#{port}#{path}", headers: headers)
end

private def cli1057_with_servers(store : ::Sebas::Platform::Store::Store, dir : Path, token : String, &)
  ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: token) { {} of String => JSON::Any }
  ipc.listen
  http = ::Sebas::Admin::HTTP::Server.new(
    ::Sebas::Channels::Registry.new, ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", token) { {} of String => JSON::Any }
  http.commands = ipc.commands
  http.listen
  begin
    yield({ipc: ipc, http: http})
  ensure
    http.close
    ipc.close
  end
end

private def cli1057_agents_config : String
  <<-YAML
    agents:
      main:
        model: fake/chat
        display_name: Main Agent
        category: general
        tags: [assistant, triage]
      worker:
        model: fake/chat
    YAML
end

describe "M12.5-WP3 agents.get 单源命令与错误码（#1057）" do
  it "单条与 agents.list 同形、origin/凭据边界、未知 id not_found、参数校验与 IPC/HTTP 同源" do
    dir = cli1057_admin_dir("get")
    Dir.mkdir_p(dir / "agents.d")
    File.write(dir / "agents.d" / "writer.yml", "amf: v1\nid: writer\nmodel: fake/writer\n")
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    previous = ::Sebas::Platform::Config::CURRENT.get
    token = "tok-agents-1057"
    begin
      config = ::Sebas::Platform::Config::Loader.from_content(cli1057_agents_config, dir)
      ::Sebas::Platform::Config::CURRENT.set(config)
      commands = ::Sebas::Admin::Service::Commands.new(store, dir)
      list = commands.call("agents.list", {} of String => JSON::Any) || raise "agents.list missing"
      list_entries = (list.payload || raise "no list payload")["agents"].as_a
      entries = list_entries.to_h { |entry| {entry["id"].as_s, entry} }

      get = commands.call("agents.get", {"agent_id" => JSON::Any.new("main")}) || raise "agents.get missing"
      get.status.should eq(200)
      get.code.should be_nil
      payload = JSON.parse((get.payload || raise "no get payload").to_json)
      payload.should eq(entries["main"])
      payload.as_h.keys.should eq([
        "id", "origin", "display_name", "model", "category",
        "tags", "avatar", "avatar_kind", "persona", "skills",
      ])
      payload["origin"].as_s.should eq("config")
      payload["persona"].raw.should be_nil
      payload["skills"].raw.should be_nil
      %w[credentials credential_refs api_key password secret token].each do |forbidden|
        payload.as_h.has_key?(forbidden).should be_false
      end

      writer = commands.call("agents.get", {"agent_id" => JSON::Any.new("writer")}) || raise "writer get missing"
      writer_payload = JSON.parse((writer.payload || raise "no writer payload").to_json)
      writer_payload.should eq(entries["writer"])
      writer_payload["origin"].as_s.should eq("agents.d")

      missing = commands.call("agents.get", {"agent_id" => JSON::Any.new("ghost")}) || raise "ghost get missing"
      missing.status.should eq(404)
      missing.code.should eq("not_found")
      missing.error.to_s.should contain("not_found")
      missing.error.to_s.should contain("ghost")

      {"missing" => {} of String => JSON::Any,
       "empty"   => {"agent_id" => JSON::Any.new("")},
       "type"    => {"agent_id" => JSON::Any.new(7_i64)},
       "unknown" => {"agent_id" => JSON::Any.new("main"), "extra" => JSON::Any.new("x")}}.each do |_name, params|
        bad = commands.call("agents.get", params) || raise "bad get missing"
        bad.status.should eq(400)
        bad.code.should eq("invalid_request")
        bad.error.to_s.should_not be_empty
      end

      cli1057_with_servers(store, dir, token) do |servers|
        ipc = servers[:ipc]
        http = servers[:http]
        client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        begin
          ipc_get = client.request("agents.get", {"agent_id" => JSON::Any.new("main")}) || raise "ipc get missing"
          ipc_get["ok"].as_bool.should be_true
          ipc_get["payload"].should eq(payload)
          http_get = cli1057_http_get(http.port, "/api/v1/agents.get?agent_id=main", token)
          http_get.status_code.should eq(200)
          JSON.parse(http_get.body).should eq(payload)

          ipc_missing = client.request("agents.get", {"agent_id" => JSON::Any.new("ghost")}) || raise "ipc ghost missing"
          ipc_missing["ok"].as_bool.should be_false
          ipc_missing["status"].as_i.should eq(404)
          ipc_missing["code"].as_s.should eq("not_found")
          ipc_missing["error"].as_s.should contain("ghost")
          http_missing = cli1057_http_get(http.port, "/api/v1/agents.get?agent_id=ghost", token)
          http_missing.status_code.should eq(404)
          http_missing_body = JSON.parse(http_missing.body).as_h
          http_missing_body.keys.should eq(["error"])
          http_missing_body["error"].as_s.should eq(ipc_missing["error"].as_s)

          ipc_bad = client.request("agents.get", {} of String => JSON::Any) || raise "ipc bad missing"
          ipc_bad["status"].as_i.should eq(400)
          ipc_bad["code"].as_s.should eq("invalid_request")
          http_bad = cli1057_http_get(http.port, "/api/v1/agents.get", token)
          http_bad.status_code.should eq(400)
          http_bad_body = JSON.parse(http_bad.body).as_h
          http_bad_body.keys.should eq(["error"])
          http_bad_body["error"].as_s.should eq(ipc_bad["error"].as_s)

          no_token = cli1057_http_get(http.port, "/api/v1/agents.get?agent_id=main")
          no_token.status_code.should eq(401)
          JSON.parse(no_token.body).as_h.keys.should eq(["error"])
        ensure
          client.close
        end

        no_auth_ipc = cli1057_ipc_raw(ipc.port, nil, "agents.get", {"agent_id" => JSON::Any.new("main")})
        no_auth_ipc["ok"].as_bool.should be_false
        no_auth_ipc["code"].as_s.should eq("unauthorized")
        no_auth_ipc["error"].as_s.should contain("authenticated")

        unknown_ipc = cli1057_ipc_raw(ipc.port, token, "no.such.command")
        unknown_ipc["ok"].as_bool.should be_false
        unknown_ipc.as_h.has_key?("code").should be_false
        unknown_ipc["error"].as_s.should contain("unknown command")
      end
    ensure
      ::Sebas::Platform::Config::CURRENT.set(previous)
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "Result 稳定错误码：确定性工厂与显式 P1 code，旧命令未归类保持无 code 兼容" do
    ::Sebas::Admin::Service::Result.invalid("bad").code.should eq("invalid_request")
    ::Sebas::Admin::Service::Result.unavailable("not wired").code.should eq("unavailable")
    ::Sebas::Admin::Service::Result.failure("missing", 404, code: "not_found").code.should eq("not_found")
    ::Sebas::Admin::Service::Result.failure("boom", 409).code.should be_nil
    ::Sebas::Admin::Service::Result.failure("pre", 412).code.should be_nil
    ::Sebas::Admin::Service::Result.failure("teapot", 418).code.should be_nil
  end
end
