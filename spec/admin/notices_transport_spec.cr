# spec-external-ok: 本机回环 IPC/HTTP，无外部网络
require "spec"
require "file_utils"
require "http/client"
require "json"
require "socket"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/service/notices"
require "../../src/admin/ipc/server"
require "../../src/admin/http/server"
require "../../src/admin/tui/client"
require "../../src/platform/store/store"
require "../../src/platform/config/reload"
require "../../src/channels/registry"

private def notices_transport_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-notices-transport", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def notices_http_headers(token : String?) : HTTP::Headers
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  headers
end

private def notices_http_post(port : Int32, path : String, body : String,
                              token : String?) : HTTP::Client::Response
  HTTP::Client.post("http://127.0.0.1:#{port}#{path}",
    headers: notices_http_headers(token), body: body)
end

private def notices_http_get(port : Int32, path : String,
                             token : String?) : HTTP::Client::Response
  HTTP::Client.get("http://127.0.0.1:#{port}#{path}",
    headers: notices_http_headers(token))
end

private def notices_ipc_raw(port : Int32, command : String, token : String?) : JSON::Any
  socket = TCPSocket.new("127.0.0.1", port)
  socket.sync = true
  socket.read_timeout = 5.seconds
  begin
    hello = {
      "type"     => JSON::Any.new("hello"),
      "protocol" => JSON::Any.new(Sebas::Admin::IPC::PROTOCOL),
      "version"  => JSON::Any.new(Sebas::Admin::IPC::VERSION.to_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }
    hello["token"] = JSON::Any.new(token) if token
    socket.puts(JSON::Any.new(hello).to_json)
    socket.gets || raise "no handshake ack"
    socket.puts({
      "type" => JSON::Any.new(command),
      "id"   => JSON::Any.new("notices-raw-1"),
    }.to_json)
    line = socket.gets || raise "no notices response"
    JSON.parse(line)
  ensure
    socket.close
  end
end

module Sebas
  describe "notices.broadcast / notices.list IPC/HTTP 同源（M12.6-WP3 #1067 E8/E9）" do
    it "双传输同形、token 必需、参数错误/409/404 一致、CAPABILITIES 注册" do
      dir = notices_transport_dir("same")
      store = Platform::Store::Store.new(dir / "sebas.db")
      ipc = Admin::IPC::Server.new(store, dir, port: 0, token: "tok-notices") do
        {} of String => JSON::Any
      end
      cfg = Platform::Config::NoticesConfig.new(max_targets: 10, max_body_bytes: 4096)
      seen = [] of Orchestration::Notices::Delivery
      service = Admin::Service::NoticesService.new(
        store,
        -> { ["main", "work"] },
        -> { cfg },
        ->(delivery : Orchestration::Notices::Delivery) do
          seen << delivery
          delivery.agent_id == "work" ? Orchestration::Notices::AdmissionOutcome.skipped("session_archived") : Orchestration::Notices::AdmissionOutcome.accepted("batch:#{delivery.agent_id}")
        end
      )
      ipc.commands.notices_service = service
      channels = Channels::Registry.new
      http = Admin::HTTP::Server.new(channels, Admin::IPC::EventTap.new,
        "127.0.0.1", 0, "token", "tok-notices") do
        {} of String => JSON::Any
      end
      http.commands = ipc.commands
      ipc.listen
      http.listen
      begin
        client = Admin::TUI::Client.new(ipc.discovery_path, token: "tok-notices")
        client.handshake.should_not be_nil
        begin
          # 两个传输各发一条新广播，回执形状一致（accepted/skipped/... 键闭集）。
          ipc_params = {
            "body"         => JSON::Any.new("ipc-body"),
            "title"        => JSON::Any.new("IPC 标题"),
            "severity"     => JSON::Any.new("warning"),
            "broadcast_id" => JSON::Any.new("bcast:transport:ipc"),
          }
          ipc_res = client.request("notices.broadcast", ipc_params).should_not be_nil
          ipc_res["ok"].as_bool.should be_true
          ipc_receipt = ipc_res["payload"].as_h
          ipc_receipt.keys.sort!.should eq(
            ["accepted", "broadcast_id", "duplicate", "rejected", "skipped", "total"])
          ipc_receipt["broadcast_id"].as_s.should eq("bcast:transport:ipc")
          ipc_receipt["total"].as_i.should eq(2)
          ipc_receipt["accepted"].as_i.should eq(1)
          ipc_receipt["skipped"].as_a.map(&.["agent"].as_s).should eq(["work"])

          http_body = {
            "body"         => "http-body",
            "title"        => "HTTP 标题",
            "severity"     => "critical",
            "broadcast_id" => "bcast:transport:http",
          }.to_json
          http_res = notices_http_post(http.port, "/api/v1/notices.broadcast", http_body, "tok-notices")
          http_res.status_code.should eq(200)
          http_receipt = JSON.parse(http_res.body).as_h
          http_receipt.keys.sort!.should eq(ipc_receipt.keys.sort!)
          http_receipt["broadcast_id"].as_s.should eq("bcast:transport:http")
          http_receipt["total"].as_i.should eq(2)
          http_receipt["accepted"].as_i.should eq(1)
          http_receipt["skipped"].as_a.map(&.["agent"].as_s).should eq(["work"])

          # list 摘要与详情：IPC payload 与 HTTP body JSON 完全相等（同源同形）。
          list_ipc = client.request("notices.list", {} of String => JSON::Any).should_not be_nil
          list_ipc["ok"].as_bool.should be_true
          list_http = notices_http_get(http.port, "/api/v1/notices.list", "tok-notices")
          list_http.status_code.should eq(200)
          JSON.parse(list_http.body).should eq(list_ipc["payload"])
          summaries = list_ipc["payload"]["broadcasts"].as_a
          summaries.size.should eq(2)
          # 同秒创建按 created_at DESC、同刻 broadcast_id DESC 稳定排序。
          summaries.map(&.["broadcast_id"].as_s).should eq(["bcast:transport:ipc", "bcast:transport:http"])

          detail_ipc = client.request("notices.list", {
            "broadcast_id" => JSON::Any.new("bcast:transport:ipc"),
          }).should_not be_nil
          detail_ipc["ok"].as_bool.should be_true
          detail_http = notices_http_get(http.port,
            "/api/v1/notices.list?broadcast_id=bcast:transport:ipc", "tok-notices")
          detail_http.status_code.should eq(200)
          JSON.parse(detail_http.body).should eq(detail_ipc["payload"])
          detail_json = detail_ipc["payload"]
          detail_json["body"].as_s.should eq("ipc-body")
          detail_json["deliveries"].as_a.size.should eq(2)

          # 参数错误：IPC/HTTP 同为 400，error 文案一致。
          bad_ipc = client.request("notices.broadcast", {} of String => JSON::Any).should_not be_nil
          bad_ipc["ok"].as_bool.should be_false
          bad_ipc["status"].as_i.should eq(400)
          bad_http = notices_http_post(http.port, "/api/v1/notices.broadcast", "{}", "tok-notices")
          bad_http.status_code.should eq(400)
          JSON.parse(bad_http.body)["error"].as_s.should eq(bad_ipc["error"].as_s)

          conflict_ipc = client.request("notices.broadcast", {
            "broadcast_id" => JSON::Any.new("bcast:transport:http"),
            "body"         => JSON::Any.new("different"),
          }).should_not be_nil
          conflict_ipc["ok"].as_bool.should be_false
          conflict_ipc["status"].as_i.should eq(409)
          conflict_ipc["code"].as_s.should eq("broadcast_id_conflict")
          conflict_http = notices_http_post(http.port, "/api/v1/notices.broadcast",
            {"broadcast_id" => "bcast:transport:http", "body" => "different"}.to_json, "tok-notices")
          conflict_http.status_code.should eq(409)
          JSON.parse(conflict_http.body)["error"].as_s.should contain("broadcast_id_conflict")

          missing_ipc = client.request("notices.list", {
            "broadcast_id" => JSON::Any.new("missing"),
          }).should_not be_nil
          missing_ipc["ok"].as_bool.should be_false
          missing_ipc["status"].as_i.should eq(404)
          missing_http = notices_http_get(http.port,
            "/api/v1/notices.list?broadcast_id=missing", "tok-notices")
          missing_http.status_code.should eq(404)
          JSON.parse(missing_http.body)["error"].as_s.should eq(missing_ipc["error"].as_s)

          # 认证：HTTP 无/错 token 401；IPC 无 token 拒绝（读命令也需 token，sessions.list 例外不变）。
          notices_http_get(http.port, "/api/v1/notices.list", nil).status_code.should eq(401)
          notices_http_get(http.port, "/api/v1/notices.list", "wrong").status_code.should eq(401)
          notices_http_post(http.port, "/api/v1/notices.broadcast", http_body, nil).status_code.should eq(401)
          notices_http_post(http.port, "/api/v1/notices.broadcast", http_body, "wrong").status_code.should eq(401)
          raw_list = notices_ipc_raw(ipc.port, "notices.list", nil)
          raw_list["ok"].as_bool.should be_false
          raw_list["error"].as_s.should contain("authenticated")
          raw_broadcast = notices_ipc_raw(ipc.port, "notices.broadcast", nil)
          raw_broadcast["ok"].as_bool.should be_false
          raw_broadcast["error"].as_s.should contain("authenticated")

          # 未注入 NoticesService 的 Commands：HTTP 两路由回 501 unavailable。
          http.commands = Admin::Service::Commands.new(store, dir)
          unwired_post = notices_http_post(http.port, "/api/v1/notices.broadcast",
            {"body" => "ok"}.to_json, "tok-notices")
          unwired_post.status_code.should eq(501)
          unwired_get = notices_http_get(http.port, "/api/v1/notices.list", "tok-notices")
          unwired_get.status_code.should eq(501)
          JSON.parse(unwired_get.body)["error"].as_s.should contain("not wired")

          Admin::Service::Commands.auth_required?("notices.broadcast").should be_true
          Admin::Service::Commands.auth_required?("notices.list").should be_true
          Admin::IPC::CAPABILITIES.should contain("notices.broadcast")
          Admin::IPC::CAPABILITIES.should contain("notices.list")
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
