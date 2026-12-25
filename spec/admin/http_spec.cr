require "spec"
require "file_utils"
require "http/client"
require "../../src/admin/http/server"
require "../../src/agents/template_library"
require "../../src/channels/base"
require "../../src/channels/registry"
require "../../src/platform/bus/bus"
require "../../src/admin/ipc/server"
require "../../src/platform/store/store"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/sessions/scheduling/steer"
require "../../src/agents/agents"

# 回调测试适配器：验签口令头不匹配 → 401（fail-closed）
class CallbackAdapter < ::Sebas::Channels::ChannelAdapter
  getter started = Channel(Nil).new(1)
  property secret : String = "s3cret"

  def initialize(account_id : String)
    super("email", account_id)
  end

  def start : Nil
    started.send(nil)
  end

  def stop : Nil; end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    ::Sebas::Channels::SendResult.success
  end

  def handle_callback(request : HTTP::Request) : ::Sebas::Channels::CallbackResult
    return ::Sebas::Channels::CallbackResult.json(401, %({"error": "bad signature"})) unless request.headers["X-Signature"]? == @secret
    ::Sebas::Channels::CallbackResult.json(200, %({"received": true}))
  end
end

def http_wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

def bus_tap(bus) : ::Sebas::Admin::IPC::EventTap
  tap = ::Sebas::Admin::IPC::EventTap.new
  spawn do
    loop do
      event = bus.receive?
      break if event.nil?
      case event
      when ::Sebas::Platform::Bus::AccountEvent
        tap.publish(::Sebas::Admin::IPC.event_line("account.#{event.kind}", {
          "account_id" => JSON::Any.new(event.account_id),
        }))
      end
    end
  rescue ::Exception
    nil
  end
  tap
end

def started_server(token : String? = "tok-1")
  bus = ::Sebas::Platform::Bus::Bus.new(32)
  channels = ::Sebas::Channels::Registry.new
  server = ::Sebas::Admin::HTTP::Server.new(channels, bus_tap(bus), "127.0.0.1", 0, "token", token) do
    {"accepted" => JSON::Any.new(true)} of String => JSON::Any
  end
  server.listen
  {server, channels, bus}
end

module Sebas
  describe "HTTP admin server (M1-WP9)" do
    it "updates admin token at runtime and fails closed when cleared" do
      server, _channels, bus = started_server("tok-old")
      begin
        old_headers = HTTP::Headers{"Authorization" => "Bearer tok-old"}
        new_headers = HTTP::Headers{"Authorization" => "Bearer tok-new"}
        HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health", headers: old_headers).status_code.should eq(200)

        server.update_token("tok-new")
        HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health", headers: old_headers).status_code.should eq(401)
        HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health", headers: new_headers).status_code.should eq(200)

        server.update_token(nil)
        HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health", headers: new_headers).status_code.should eq(401)
      ensure
        server.close
        bus.close
      end
    end

    it "rejects requests without a bearer token with 401 (未带 token 401)" do
      server, channels, bus = started_server("tok-1")
      channels.register(CallbackAdapter.new("acc-1"))
      begin
        response = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health")
        response.status_code.should eq(401)
      ensure
        server.close
        bus.close
      end
    end

    it "serves health/accounts/reload with a valid token" do
      server, channels, bus = started_server("tok-1")
      channels.register(CallbackAdapter.new("acc-1"))
      begin
        headers = HTTP::Headers{"Authorization" => "Bearer tok-1"}
        health = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health", headers: headers)
        health.status_code.should eq(200)
        JSON.parse(health.body)["status"].as_s.should eq("ok")

        # accounts.list 走命令服务（M8.8-WP1 #846）：Commands 未装配时统一 501，
        # 不再退化为注册表只读投影（accounts-admin-write.md §5 未装配口径）。
        accounts = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/accounts.list", headers: headers)
        accounts.status_code.should eq(501)
        JSON.parse(accounts.body)["error"].as_s.should contain("accounts.list not available")

        # accounts.get 是 GET 查询串路由（web 账号详情抽屉在用）；漏登记会
        # 404 unknown api route（2026-12-18 真机实证），此处闸住路由表行。
        detail = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/accounts.get?channel=lark&account_id=team", headers: headers)
        detail.status_code.should eq(501)
        JSON.parse(detail.body)["error"].as_s.should contain("accounts.get not available")

        reload = HTTP::Client.post("http://127.0.0.1:#{server.port}/api/v1/config.reload", headers: headers)
        JSON.parse(reload.body)["accepted"].as_bool.should be_true

        wrong = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/system.health",
          headers: HTTP::Headers{"Authorization" => "Bearer nope"})
        wrong.status_code.should eq(401)
      ensure
        server.close
        bus.close
      end
    end

    it "rotate 的 stdin 来源经 HTTP 拒绝（值不进 HTTP body，#848 契约 §4.3）" do
      server, _channels, bus = started_server("tok-1")
      begin
        dir = Path[Dir.tempdir, "sebas-http-rotate-spec", Random::Secure.hex(4)]
        FileUtils.mkdir_p(dir)
        store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
        server.commands = ::Sebas::Admin::Service::Commands.new(store, dir)
        headers = HTTP::Headers{"Authorization" => "Bearer tok-1"}
        base = "http://127.0.0.1:#{server.port}"

        by_kind = HTTP::Client.post("#{base}/api/v1/accounts.rotate-credential", headers: headers,
          body: %({"channel":"email","account_id":"a","name":"password","source":{"kind":"stdin"}}))
        by_kind.status_code.should eq(400)
        JSON.parse(by_kind.body)["error"].as_s.should contain("local-CLI only")

        by_value = HTTP::Client.post("#{base}/api/v1/accounts.rotate-credential", headers: headers,
          body: %({"channel":"email","account_id":"a","name":"password","source":{"kind":"file","path":"/x"},"stdin_value":"v"}))
        by_value.status_code.should eq(400)
        JSON.parse(by_value.body)["error"].as_s.should contain("local-CLI only")
      ensure
        server.close
        bus.close
        store.try(&.close)
        FileUtils.rm_rf(dir) unless dir.nil?
      end
    end

    it "agents.import 经 HTTP 只接受内联 manifest，拒绝服务器路径（M11.2-WP3 #938）" do
      server, _channels, bus = started_server("tok-1")
      begin
        dir = Path[Dir.tempdir, "sebas-http-import-spec", Random::Secure.hex(4)]
        FileUtils.mkdir_p(dir)
        store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
        server.commands = ::Sebas::Admin::Service::Commands.new(store, dir)
        headers = HTTP::Headers{"Authorization" => "Bearer tok-1"}
        response = HTTP::Client.post("http://127.0.0.1:#{server.port}/api/v1/agents.import",
          headers: headers, body: %({"path":"/tmp/incoming"}))
        response.status_code.should eq(400)
        JSON.parse(response.body)["error"].as_s.should contain("only accepts inline manifest")
      ensure
        server.close
        bus.close
        store.try(&.close)
        FileUtils.rm_rf(dir) unless dir.nil?
      end
    end

    it "serves callbacks and API on the same port; 404 without adapter (同端口共存)" do
      server, channels, bus = started_server(nil) # 回调面在 token 模式下仍必须可用
      adapter = CallbackAdapter.new("acc-1")
      channels.register(adapter)
      begin
        # 回调不受 bearer 门控（各平台验签自担）
        good = HTTP::Client.post("http://127.0.0.1:#{server.port}/cb/email/acc-1/msg",
          headers: HTTP::Headers{"X-Signature" => "s3cret"}, body: "payload")
        good.status_code.should eq(200)
        JSON.parse(good.body)["received"].as_bool.should be_true

        bad_sig = HTTP::Client.post("http://127.0.0.1:#{server.port}/cb/email/acc-1/msg",
          headers: HTTP::Headers{"X-Signature" => "wrong"}, body: "x")
        bad_sig.status_code.should eq(401) # 验签失败 fail-closed

        missing = HTTP::Client.post("http://127.0.0.1:#{server.port}/cb/email/ghost/msg", body: "x")
        missing.status_code.should eq(404) # 无对应 adapter
      ensure
        server.close
        bus.close
      end
    end

    it "streams SSE events to subscribed clients" do
      server, _channels, bus = started_server("tok-1")
      begin
        # 原始 socket 读 SSE（HTTP::Client body_io 无读超时，避免挂起）
        sock = TCPSocket.new("127.0.0.1", server.port)
        sock.read_timeout = 5.seconds
        sock.sync = true
        sock.puts("GET /api/v1/events HTTP/1.1")
        sock.puts("Host: 127.0.0.1")
        sock.puts("Authorization: Bearer tok-1")
        sock.puts("Accept: text/event-stream")
        sock.puts("Connection: close")
        sock.puts("")

        header = sock.gets.should_not be_nil
        header.to_s.should contain("200")
        connected = false
        16.times do # 跳过响应头直到心跳帧
          line = sock.gets.to_s
          connected = true if line.includes?(": connected")
          break if connected
        end
        connected.should be_true # 订阅建立（心跳首帧）

        bus.publish(Platform::Bus::AccountEvent.new("evt-sse-1", "email", "acc-1", "health.online"))
        event_line = ""
        10.times do
          line = sock.gets
          line = line.nil? ? "" : line
          next unless line.starts_with?("data: ")
          event_line = line
          break
        end
        event_line.should contain("event.account.health.online")
        sock.close
      ensure
        server.close
        bus.close
      end
    end

    it "sessions lifecycle 与 templates 管理面（M4.4-WP4）：注入后可查可操作，非法体 400" do
      server, _channels, bus = started_server("tok-1")
      begin
        dir = Path[Dir.tempdir, "sebas-http-wp4-spec", Random::Secure.hex(4)]
        FileUtils.mkdir_p(dir / "agents")
        store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
        registry = ::Sebas::Agents::AgentRegistry.new(dir / "agents")
        registry.get_or_create("tpl-one")
        # M10.5-WP2 #917（E1）：templates.list 只列模板库根，agents_root 实例不混列
        FileUtils.mkdir_p(dir / "templates" / "tpl-lib")
        File.write(dir / "templates" / "tpl-lib" / "SOUL.md", "# tpl-lib" + "\n")
        library = ::Sebas::Agents::TemplateLibrary.new(dir / "templates", dir / "agents")
        server.lifecycle = lifecycle
        server.templates = registry
        server.template_library = library
        headers = HTTP::Headers{"Authorization" => "Bearer tok-1"}
        base = "http://127.0.0.1:#{server.port}"

        lifecycle.touch("agent:main:acc:email:wp4@example.com", "main", "user")
        listed = HTTP::Client.get("#{base}/api/v1/sessions.lifecycle?status=active", headers: headers)
        listed.status_code.should eq(200)
        JSON.parse(listed.body)["sessions"].as_a.size.should eq(1)

        # dormant：与 IPC 同口径——负数 400，older_than_days=0 真实休眠转换（先于 archive）
        neg = HTTP::Client.post("#{base}/api/v1/sessions.dormant?older_than_days=-1", headers: headers)
        neg.status_code.should eq(400)
        # Int32::MAX 天使 cutoff 计算溢出 Time 下界——业务上限拒收（CodeRabbit 五轮）
        huge = HTTP::Client.post("#{base}/api/v1/sessions.dormant?older_than_days=2147483647", headers: headers)
        huge.status_code.should eq(400)
        zero = HTTP::Client.post("#{base}/api/v1/sessions.dormant?older_than_days=0", headers: headers)
        JSON.parse(zero.body)["dormant"].as_a.should eq(["agent:main:acc:email:wp4@example.com"])

        archived = HTTP::Client.post(
          "#{base}/api/v1/sessions.archive?session_key=agent:main:acc:email:wp4@example.com", headers: headers)
        JSON.parse(archived.body)["archived"].as_s.should eq("agent:main:acc:email:wp4@example.com")

        gc = HTTP::Client.post("#{base}/api/v1/sessions.gc", headers: headers)
        JSON.parse(gc.body)["collected"].as_i.should eq(0) # confirm 闸缺省不放行

        list = HTTP::Client.get("#{base}/api/v1/templates.list", headers: headers)
        payload = JSON.parse(list.body)
        payload["templates"].as_a.should eq(["tpl-lib"]) # 模板库根；tpl-one 不混列
        entry = payload["entries"].as_a.first
        entry["id"].as_s.should eq("tpl-lib")
        entry["template_version"].as_s.should eq("v0") # template.yml 缺省容错
        entry["deprecated"].as_bool.should be_false

        bad_json = HTTP::Client.post("#{base}/api/v1/templates.clone", headers: headers, body: "[1,2]")
        bad_json.status_code.should eq(400) # 根非对象 → 400 不再 500

        missing = HTTP::Client.post("#{base}/api/v1/templates.clone", headers: headers, body: "{}")
        missing.status_code.should eq(400)

        cloned = HTTP::Client.post("#{base}/api/v1/templates.clone", headers: headers,
          body: %({"template": "tpl-one", "new_id": "tpl-clone"}))
        JSON.parse(cloned.body)["id"].as_s.should eq("tpl-clone")

        # sessions.steer（M4.5-WP4）：缺 payload 400；提交回执 queued（无活跃 turn）
        server.steer_center = ::Sebas::Sessions::Scheduling::SteerCenter.new(store,
          ::Sebas::Sessions::Scheduling::TurnRegistry.new,
          ->(_session : String) { ::Sebas::Sessions::Scheduling::PolicySnapshot.new(
            "queue", 0_i64, 5000_i64, 20_i64, 65536_i64, true, "session", 8_i64, 32_i64, 1_048_576_i64,
            true, 300_i64, 16_i64, 30_000_i64) })
        no_payload = HTTP::Client.post("#{base}/api/v1/sessions.steer?session_key=agent:main:acc:email:wp4@example.com",
          headers: headers, body: "{}")
        no_payload.status_code.should eq(400)
        steer = HTTP::Client.post("#{base}/api/v1/sessions.steer?session_key=agent:main:acc:email:wp4@example.com",
          headers: headers, body: %({"payload": "换成查 API"}))
        JSON.parse(steer.body)["status"].as_s.should eq("queued")
        JSON.parse(steer.body)["reason"].as_s.should eq("no_active_turn")
      ensure
        server.close
        bus.close
        store.try(&.close)
        FileUtils.rm_rf(dir) unless dir.nil?
      end
    end
  end
end
