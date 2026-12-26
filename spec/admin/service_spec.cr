require "spec"
require "http/client"
require "file_utils"
# 全量 require（与 accounts_service_spec 同口径）：本文件依赖链碎
# （OnboardingService/Fork::Executor/Agents::Semaphore…），逐个补 require
# 是无底洞；单跑本文件时全量才能独立编译。
require "../../src/sebas"

# 同一命令、两种传输（M9.1-WP1 #677，契约 web-agent-console.md §3.1/§4.2）。
#
# 本文件刻意在**一个用例里同时起 IPC 与 HTTP**：验收要求「同一份 spec 断言两种
# 传输」，若分文件写，形状漂移只会在生产上暴露。两侧共用一个
# `Service::Commands` 实例（gateway 装配同款），比较的是同一语义的两种编码。
# 真实 IPC TCP socket 请求辅助：hello（可选 token）后发送一条平铺参数业务帧并读响应（#1136）。
def ipc_socket_request(port : Int32, token : String?, type : String,
                       params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
  socket = TCPSocket.new("127.0.0.1", port)
  socket.sync = true
  socket.read_timeout = 5.seconds
  begin
    hello = {"type" => JSON::Any.new("hello"), "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
             "version" => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
             "caps" => JSON::Any.new([] of JSON::Any)}
    hello["token"] = JSON::Any.new(token) if token
    socket.puts(JSON::Any.new(hello).to_json)
    socket.gets || raise "no handshake ack"
    frame = params.dup
    frame["type"] = JSON::Any.new(type)
    frame["id"] = JSON::Any.new("req-#{type}")
    socket.puts(JSON::Any.new(frame).to_json)
    line = socket.gets || raise "no response line for #{type}"
    JSON.parse(line)
  ensure
    socket.close
  end
end

describe "sessions source / sender 双传输同形（M11-WP3 #929）" do
  it "E11/E12 IPC 与 HTTP 的 sessions.list / sessions.read 载荷一致" do
    with_dual_transports do |ipc, http, store, _dir|
      key = "agent:main:work:lark:oc_group"
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store)
      lifecycle.touch(key, "main", "user", nil, "group")
      store.append_transcript(key, "user", "文件已上传",
        ::Sebas::Platform::Bus::MessageSource.new("lark", "work", "oc_group", "group", "ou_9", "th-1"))
      store.append_transcript(key, "agent", "收到")
      internal = "agent:main:internal:fork:fork:abc:1"
      lifecycle.touch(internal, "main", "fork_child", "fork:abc")

      client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
      client.handshake.should_not be_nil
      ipc_list = client.request("sessions.list") || raise "no sessions.list reply"
      http_list = http_json(http, "GET", "/api/v1/sessions.list")
      http_list.status_code.should eq(200)
      JSON.parse(http_list.body).should eq(ipc_list["payload"])

      entries = ipc_list["payload"]["entries"].as_a
      entry = entries.find { |item| item["session_key"].as_s == key } || raise "missing external entry"
      entry["source"]["channel_type"].as_s.should eq("lark")
      entry["source"]["conversation_type"].as_s.should eq("group")
      entry["last_message"]["preview"].as_s.should eq("收到")
      internal_entry = entries.find { |item| item["session_key"].as_s == internal } || raise "missing internal entry"
      internal_entry["source"].raw.should be_nil

      ipc_read = client.request("sessions.read", {"session_key" => JSON::Any.new(key)}) ||
                 raise "no sessions.read reply"
      http_read = http_json(http, "GET", "/api/v1/sessions.read?session_key=#{key}", token: "tok-svc")
      http_read.status_code.should eq(200)
      JSON.parse(http_read.body).should eq(ipc_read["payload"])
      first = JSON.parse(ipc_read["payload"]["entries"].as_a.first.as_s)
      first["sender"]["id"].as_s.should eq("ou_9")
      first["sender"]["display_name"].raw.should be_nil

      client.close
    end
  end

  it "sessions.list entries 暴露 sealed_segment_count/last_sealed_at，IPC 与 HTTP 同形且 fork_id 不变" do
    with_dual_transports do |ipc, http, store, _dir|
      sealed_key = "agent:main:acc-sealed:email:p1"
      plain_key = "agent:main:acc-plain:email:p2"
      fork_key = "agent:main:internal:fork:fork:abc123:1"
      store.db.exec(
        "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
        "VALUES (?, 'main', 'user', 'active', '2026-12-26T01:00:00Z', '2026-12-26T01:00:00Z')",
        sealed_key)
      store.db.exec(
        "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
        "VALUES (?, 'main', 'user', 'active', '2026-12-26T01:00:00Z', '2026-12-26T01:00:00Z')",
        plain_key)
      store.db.exec(
        "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
        "VALUES (?, 'main', 'fork_child', 'fork:abc123', 'active', '2026-12-26T01:00:00Z', '2026-12-26T01:00:00Z')",
        fork_key)
      [
        {"seg:svc:1", sealed_key, 1, "sealed", 1_i64, 1_i64, "2026-12-26T01:01:00Z"},
        {"seg:svc:2", sealed_key, 2, "sealed", 2_i64, 2_i64, "2026-12-26T01:02:00Z"},
        {"seg:svc:3", sealed_key, 3, "open", 3_i64, 0_i64, nil},
        {"seg:svc:4", fork_key, 1, "sealed", 1_i64, 1_i64, "2026-12-26T01:03:00Z"},
      ].each do |(seg_id, session_key, seq, status, first_id, last_id, sealed_at)|
        store.db.exec(
          "INSERT INTO session_topic_segments " \
          "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          seg_id, session_key, seq, status, first_id, last_id, "2026-12-26T01:00:00Z", sealed_at)
      end
      store.append_transcript("agent:main:acc-only:email:p3", "user", "only transcript")

      client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
      client.handshake.should_not be_nil
      ipc_payload = (client.request("sessions.list") || raise "no sessions.list reply")["payload"]
      http_response = http_json(http, "GET", "/api/v1/sessions.list")
      http_response.status_code.should eq(200)
      JSON.parse(http_response.body).should eq(ipc_payload)

      entries = ipc_payload["entries"].as_a
      sealed = entries.find { |entry| entry["session_key"].as_s == sealed_key } || raise "missing sealed entry"
      sealed["sealed_segment_count"].as_i.should eq(2)
      sealed["last_sealed_at"].as_s.should eq("2026-12-26T01:02:00Z")
      plain = entries.find { |entry| entry["session_key"].as_s == plain_key } || raise "missing plain entry"
      plain["sealed_segment_count"].as_i.should eq(0)
      plain["last_sealed_at"].raw.should be_nil
      plain.as_h.has_key?("last_sealed_at").should be_true
      fork = entries.find { |entry| entry["session_key"].as_s == fork_key } || raise "missing fork entry"
      fork["fork_id"].as_s.should eq("fork:abc123")
      fork["sealed_segment_count"].as_i.should eq(1)
      fork["last_sealed_at"].as_s.should eq("2026-12-26T01:03:00Z")
      implicit = entries.find { |entry| entry["session_key"].as_s == "agent:main:acc-only:email:p3" } ||
                 raise "missing implicit active entry"
      implicit["sealed_segment_count"].as_i.should eq(0)
      implicit["last_sealed_at"].raw.should be_nil
      implicit["fork_id"].raw.should be_nil
      client.close
    end
  end
end

def with_dual_transports(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-service-spec", Random::Secure.hex(4)]
  Dir.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-svc") { {} of String => JSON::Any }
  channels = ::Sebas::Channels::Registry.new
  http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", "tok-svc") { {} of String => JSON::Any }
  http.commands = ipc.commands
  ipc.listen
  http.listen
  begin
    block.call(ipc, http, store, dir)
  ensure
    http.close
    ipc.close
    store.close
  end
end

def http_json(server : ::Sebas::Admin::HTTP::Server, method : String, path : String,
              body : String? = nil, token : String? = nil) : ::HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  url = "http://127.0.0.1:#{server.port}#{path}"
  case method
  when "GET"  then HTTP::Client.get(url, headers: headers)
  when "POST" then HTTP::Client.post(url, headers: headers, body: body)
  else             raise "unsupported method #{method}"
  end
end

module Sebas
  describe "admin command service over IPC + HTTP (M9.1-WP1)" do
    it "returns the same agents.list payload on both transports" do
      with_dual_transports do |ipc, http, _store, _dir|
        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        ipc_payload = (client.request("agents.list") || raise "no agents.list reply")["payload"]

        response = http_json(http, "GET", "/api/v1/agents.list", token: "tok-svc")
        response.status_code.should eq(200)
        JSON.parse(response.body).should eq(ipc_payload)

        client.close
      end
    end

    it "returns the same sessions.list payload on both transports" do
      with_dual_transports do |ipc, http, store, _dir|
        store.append_transcript("agent:main:acc1:email:p1", "user", "hello")
        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        ipc_payload = (client.request("sessions.list") || raise "no sessions.list reply")["payload"]

        response = http_json(http, "GET", "/api/v1/sessions.list")
        response.status_code.should eq(200)
        JSON.parse(response.body).should eq(ipc_payload)

        client.close
      end
    end

    it "returns the same workflows.list payload on both transports (M9.2-WP1 #708)" do
      with_dual_transports do |ipc, http, _store, dir|
        workflows_dir = dir / "workflows"
        Dir.mkdir_p(workflows_dir)
        File.write(workflows_dir / "ok.yaml", <<-HEREDOC)
          id: spec-flow
          trigger:
            type: event
            source: email.work-account.message.received
          actions:
            - id: notify
              tool: message.send
              args: { channel: email, peer: "me@example.com", content: "x" }
              idempotency_key: "notify:${trigger.event_id}"
          HEREDOC
        previous = ::Sebas::Platform::Config::CURRENT.get
        begin
          config = ::Sebas::Platform::Config::Loader.from_content("agents:\n  main:\n    model: \"test/model\"\n", dir)
          ::Sebas::Platform::Config::CURRENT.set(config)

          client = Admin::TUI::Client.new(ipc.discovery_path)
          client.handshake.should_not be_nil
          ipc_payload = (client.request("workflows.list") || raise "no workflows.list reply")["payload"]

          response = http_json(http, "GET", "/api/v1/workflows.list", token: "tok-svc")
          response.status_code.should eq(200)
          JSON.parse(response.body).should eq(ipc_payload)
          JSON.parse(response.body)["directory"]["loaded"].as_a.map(&.as_s).should eq(["spec-flow"])
          client.close
        ensure
          ::Sebas::Platform::Config::CURRENT.set(previous)
        end
      end
    end

    # 认证口径收紧（2026-12-16）：非白名单读命令无 token → 401；探针白名单匿名。
    it "requires a token for data-plane read commands; only sessions.list stays anonymous" do
      with_dual_transports do |_ipc, http, _store, _dir|
        response = http_json(http, "GET", "/api/v1/agents.list")
        response.status_code.should eq(401)

        probe = http_json(http, "GET", "/api/v1/sessions.list")
        probe.status_code.should eq(200)
      end
    end

    it "rejects write commands without a token on both transports" do
      with_dual_transports do |ipc, http, _store, _dir|
        response = http_json(http, "POST", "/api/v1/approvals.approve", %({"id":"a-1"}))
        response.status_code.should eq(401)

        # IPC：未带 token 的 hello 之后发送写命令 → 与既有用语一致
        raw = TCPSocket.new("127.0.0.1", ipc.port)
        raw.sync = true
        raw.read_timeout = 3.seconds
        raw.puts({type: "hello", protocol: Admin::IPC::PROTOCOL, version: Admin::IPC::VERSION,
                  caps: [] of String}.to_json)
        raw.gets.should_not be_nil
        raw.puts({id: "r1", type: "approvals.approve", data: {"id" => "a-1"}}.to_json)
        reply = JSON.parse(raw.gets || raise "no reply")
        reply["error"].as_s.should contain("requires an authenticated hello handshake")
        raw.close
      end
    end

    it "accounts 域双传输同形：读命令需 token（收紧裁决）、未装配 501（M8.8-WP1 #846 + #853 收紧）" do
      with_dual_transports do |ipc, http, _store, _dir|
        # 2026-12-16 收紧裁决（#853）：除 sessions.list 外全部命令要 token——
        # accounts 读命令不再匿名，HTTP 无 token 401（fail-closed）
        anon_http = http_json(http, "GET", "/api/v1/accounts.list")
        anon_http.status_code.should eq(401)
        ::Sebas::Admin::Service::Commands.auth_required?("accounts.list").should be_true

        # 无 token 的 IPC socket：认证闸在 socket 层拒绝（#1136 起读命令不再绕过 socket 认证）
        anon_ipc = ipc_socket_request(ipc.port, nil, "accounts.list")
        anon_ipc["ok"].as_bool.should be_false
        anon_ipc["error"].as_s.should contain("requires an authenticated hello handshake")

        # 带 token 的 IPC socket：未装配实现时两侧都回 501 且文案一致（走真实 socket，
        # 不直调 ipc.commands.call——#1136 前直调绕过 socket 分发导致 IPC 缺口漏检）
        auth_http = http_json(http, "GET", "/api/v1/accounts.list", nil, "tok-svc")
        auth_http.status_code.should eq(501)
        ipc_reply = ipc_socket_request(ipc.port, "tok-svc", "accounts.list")
        ipc_reply["ok"].as_bool.should be_false
        ipc_reply["status"].as_i.should eq(501)
        ipc_reply["error"].as_s.should eq(JSON.parse(auth_http.body)["error"].as_s)

        # status 已注册但未装配（M8.8-WP2 #847），同样 501 且双传输同文案
        status_http = http_json(http, "GET", "/api/v1/accounts.status", %({"channel":"email","account_id":"a"}), "tok-svc")
        status_http.status_code.should eq(501)
        ipc_status = ipc_socket_request(ipc.port, "tok-svc", "accounts.status",
          ::JSON.parse(%({"channel":"email","account_id":"a"})).as_h)
        ipc_status["ok"].as_bool.should be_false
        ipc_status["status"].as_i.should eq(501)
        ipc_status["error"].as_s.should eq(JSON.parse(status_http.body)["error"].as_s)

        # 写命令无 token：HTTP 401（CWE-306 闸）；认证口径单源在 AUTH_REQUIRED
        unauth = http_json(http, "POST", "/api/v1/accounts.create", %({"channel":"email","account_id":"x"}))
        unauth.status_code.should eq(401)
        ::Sebas::Admin::Service::Commands.auth_required?("accounts.create").should be_true
        ::Sebas::Admin::Service::Commands.auth_required?("accounts.rotate-credential").should be_true
      end
    end

    it "rejects a non-integer after_cursor identically on both transports" do
      with_dual_transports do |ipc, http, store, _dir|
        store.append_transcript("agent:main:acc1:email:p1", "user", "hello")
        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        ipc_reply = (client.request("sessions.read", {
          "session_key"  => JSON::Any.new("agent:main:acc1:email:p1"),
          "after_cursor" => JSON::Any.new("abc"),
        }) || raise "no sessions.read reply")
        ipc_error = ipc_reply["error"].as_s

        response = http_json(http, "GET", "/api/v1/sessions.read?session_key=agent:main:acc1:email:p1&after_cursor=abc", token: "tok-svc")
        response.status_code.should eq(400)
        JSON.parse(response.body)["error"].as_s.should eq(ipc_error)
        ipc_error.should contain("after_cursor must be a non-negative integer")

        client.close
      end
    end

    it "sessions.read 的 limit 经 HTTP query 收敛为整数（两种传输同语义）" do
      with_dual_transports do |ipc, http, store, _dir|
        key = "agent:main:acc1:email:p1"
        3.times { store.append_transcript(key, "user", "hello") }
        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil

        # HTTP query 里的 limit 是字符串；传输层必须转成 JSON 整数再交服务层，
        # 否则服务层按「非整数」一律 400，limit 在 HTTP 上永远不可用
        # （web_console_views_spec 只覆盖服务层直调的整数口径，此处补传输层）。
        response = http_json(http, "GET", "/api/v1/sessions.read?session_key=#{key}&limit=2", token: "tok-svc")
        response.status_code.should eq(200)
        payload = JSON.parse(response.body)
        payload["entries"].as_a.size.should eq(2)
        payload["has_more"].as_bool.should be_true

        ipc_reply = (client.request("sessions.read", {
          "session_key" => JSON::Any.new(key),
          "limit"       => JSON::Any.new(2_i64),
        }) || raise "no sessions.read reply")
        payload.should eq(ipc_reply["payload"])

        # 非法 limit 与 IPC 同文案（不静默退化全量）。
        bad = http_json(http, "GET", "/api/v1/sessions.read?session_key=#{key}&limit=0", token: "tok-svc")
        bad.status_code.should eq(400)
        JSON.parse(bad.body)["error"].as_s.should contain("limit must be an integer between 1 and 1000")

        client.close
      end
    end

    it "maps client_submission_conflict from the shared tui handler on both transports" do
      with_dual_transports do |ipc, http, _store, _dir|
        ipc.commands.tui_handler = ->(_command : String, _params : JSON::Any) {
          raise ::Sebas::Platform::Store::StoreError.new("client_submission_conflict: same client_submission_id with different payload")
        }
        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        ipc_reply = (client.request("tui.input", {
          "client_submission_id" => JSON::Any.new("s-1"),
          "text"                 => JSON::Any.new("hi"),
        }) || raise "no tui.input reply")
        ipc_error = ipc_reply["error"].as_s
        ipc_error.should contain("client_submission_conflict")

        response = http_json(http, "POST", "/api/v1/tui.input",
          %({"client_submission_id":"s-1","text":"hi"}), token: "tok-svc")
        response.status_code.should eq(400)
        JSON.parse(response.body)["error"].as_s.should eq(ipc_error)

        client.close
      end
    end

    # 非法 JSON body → 400 invalid_argument（#897）：之前 command_params 的
    # JSON.parse 裸抛 ParseException，客户端收 Crystal 默认 500 页且无访问日志。
    # 文案对齐 templates.clone 的既有 400 口径（「根非对象 → 400」同款）。
    it "rejects a malformed or non-object JSON body with 400, not 500 (#897)" do
      with_dual_transports do |_ipc, http, _store, _dir|
        [
          %({"channel": "email",}), # 语法错误（尾逗号）
          "not json at all",        # 非 JSON 文本
          %([1, 2, 3]),             # 根为数组
          %("just a string"),       # 根为标量
        ].each do |body|
          response = http_json(http, "POST", "/api/v1/accounts.create", body, token: "tok-svc")
          response.status_code.should eq(400),
            "body #{body.inspect} 应回 400 而非 500：#{response.status_code} #{response.body[0, 120]}"
          JSON.parse(response.body)["error"].as_s.should contain("JSON object")
        end

        # 合法空 body（GET 语义、query 传参）不受影响：命令照常进入服务层
        response = http_json(http, "POST", "/api/v1/accounts.create", "", token: "tok-svc")
        response.status_code.should_not eq(500)
      end
    end
  end
end
