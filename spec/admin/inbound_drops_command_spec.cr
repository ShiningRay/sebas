# spec-external-ok: 本机回环 IPC/HTTP，无外部网络
require "spec"
require "file_utils"
require "http/client"
require "json"
require "socket"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/ipc/server"
require "../../src/admin/http/server"
require "../../src/admin/tui/client"

private def drops_cmd_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-inbound-drops-cmd", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def drops_http(server : Sebas::Admin::HTTP::Server, path : String,
                       token : String? = nil) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  HTTP::Client.get("http://127.0.0.1:#{server.port}#{path}", headers: headers)
end

private def drops_ipc_raw(port : Int32, token : String?) : JSON::Any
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
    socket.puts({
      "type" => JSON::Any.new("inbound.drops.list"),
      "id"   => JSON::Any.new("drops-1"),
      "data" => JSON::Any.new({} of String => JSON::Any),
    }.to_json)
    line = socket.gets || raise "no drops response"
    JSON.parse(line)
  ensure
    socket.close
  end
end

module Sebas
  describe "inbound.drops.list 管理命令（M12.3-WP3 #1040）" do
    it "注册/认证/路由/limit 校验/session_key 过滤/字段闭集；无正文或凭据" do
      dir = drops_cmd_dir("service")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        store.record_inbound_drop("evt-a", "agent:main:acc:email:a@example.com", "email", "acc",
          "a@example.com", "no_binding", 5, "2026-12-25T01:00:00Z")
        store.record_inbound_drop("evt-b", "agent:main:acc:email:b@example.com", "email", "acc",
          "b@example.com", "admission_rejected", 7, "2026-12-25T02:00:00Z")
        store.record_inbound_drop("evt-c", "agent:main:acc:email:a@example.com", "email", "acc",
          "a@example.com", "admission_rejected", 9, "2026-12-25T03:00:00Z")
        commands = Admin::Service::Commands.new(store, dir)

        Admin::Service::Commands.known?("inbound.drops.list").should be_true
        Admin::Service::Commands.auth_required?("inbound.drops.list").should be_true
        Admin::Service::Commands.auth_required?("sessions.list").should be_false
        Admin::Service::Commands::REGISTRY.route_table["inbound.drops.list"].should eq(
          ["GET", "/api/v1/inbound.drops.list"])
        Admin::IPC::CAPABILITIES.should contain("inbound.drops.list")

        all = commands.call("inbound.drops.list", {} of String => JSON::Any).should_not be_nil
        all.status.should eq(200)
        payload = all.payload || raise "missing payload"
        drops = payload["drops"].as_a
        drops.map(&.["event_id"].as_s).should eq(["evt-c", "evt-b", "evt-a"])
        item = drops[0].as_h
        item.keys.sort!.should eq(["account_id", "bytes", "channel_type", "created_at",
                                   "event_id", "id", "notified_at", "peer", "reason", "session_key"])
        item["reason"].as_s.should eq("admission_rejected")
        item["bytes"].as_i64.should eq(9_i64)
        item["peer"].as_s.should eq("a@example.com")
        item["created_at"].as_s.should eq("2026-12-25T03:00:00Z")
        item["notified_at"].raw.should be_nil
        payload.to_json.should_not contain("content")
        payload.to_json.should_not contain("body")
        payload.to_json.should_not contain("secret")

        filtered = commands.call("inbound.drops.list", {
          "session_key" => JSON::Any.new("agent:main:acc:email:a@example.com"),
          "limit"       => JSON::Any.new(1_i64),
        }).should_not be_nil
        filtered.status.should eq(200)
        filtered.payload.try(&.["drops"].as_a.map(&.["event_id"].as_s)).should eq(["evt-c"])

        [0_i64, 201_i64, "abc"].each do |bad|
          res = commands.call("inbound.drops.list", {"limit" => JSON::Any.new(bad)}).should_not be_nil
          res.status.should eq(400)
          res.error.to_s.should contain("limit must be an integer between 1 and 200")
        end
        bad_key = commands.call("inbound.drops.list", {"session_key" => JSON::Any.new(123_i64)}).should_not be_nil
        bad_key.status.should eq(400)
        bad_key.error.to_s.should contain("session_key must be a string")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "IPC 与 HTTP 同源返回同一 JSON；HTTP 无 token 401、IPC 无 token 拒绝；非法参数错误一致" do
      dir = drops_cmd_dir("transport")
      store = Platform::Store::Store.new(dir / "sebas.db")
      store.record_inbound_drop("evt-t", "agent:main:acc:email:a@example.com", "email", "acc",
        "a@example.com", "no_binding", 11, "2026-12-25T01:00:00Z")
      ipc = Admin::IPC::Server.new(store, dir, port: 0, token: "tok-drops") { {} of String => JSON::Any }
      channels = Channels::Registry.new
      http = Admin::HTTP::Server.new(channels, Admin::IPC::EventTap.new, "127.0.0.1", 0, "token", "tok-drops") do
        {} of String => JSON::Any
      end
      http.commands = ipc.commands
      ipc.listen
      http.listen
      begin
        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        begin
          ipc_res = client.request("inbound.drops.list", {
            "session_key" => JSON::Any.new("agent:main:acc:email:a@example.com"),
            "limit"       => JSON::Any.new(10_i64),
          }).should_not be_nil
          ipc_res["ok"].as_bool.should be_true
          http_res = drops_http(http, "/api/v1/inbound.drops.list?limit=10&session_key=agent:main:acc:email:a@example.com",
            token: "tok-drops")
          http_res.status_code.should eq(200)
          JSON.parse(http_res.body).should eq(ipc_res["payload"])
          JSON.parse(http_res.body)["drops"].as_a.size.should eq(1)

          drops_http(http, "/api/v1/inbound.drops.list").status_code.should eq(401)
          drops_http(http, "/api/v1/inbound.drops.list", token: "wrong").status_code.should eq(401)
          unauth_ipc = drops_ipc_raw(ipc.port, nil)
          unauth_ipc["ok"].as_bool.should be_false
          unauth_ipc["error"].as_s.should contain("authenticated")

          bad_http = drops_http(http, "/api/v1/inbound.drops.list?limit=0", token: "tok-drops")
          bad_http.status_code.should eq(400)
          bad_ipc = client.request("inbound.drops.list", {"limit" => JSON::Any.new(0_i64)}).should_not be_nil
          bad_ipc["ok"].as_bool.should be_false
          bad_ipc["status"].as_i.should eq(400)
          JSON.parse(bad_http.body)["error"].as_s.should eq(bad_ipc["error"].as_s)
        ensure
          client.close
        end
      ensure
        http.close
        ipc.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
