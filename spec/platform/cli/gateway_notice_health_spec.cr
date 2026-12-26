# spec-external-ok: 本机临时目录 Gateway/假 provider/回环 HTTP IPC，无外部网络
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "socket"
require "log"
require "../../../src/sebas"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"
require "../../../src/platform/bus/bus"
require "../../../src/orchestration/notices/notices"

WP4_GW_T0 = Time.utc(2026, 12, 26, 1, 0, 0)

private def notices_health_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-gateway-notice-health", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def notices_health_yaml(enabled : String = "true", window_ms : Int32 = 1000,
                                cooldown_ms : Int32 = 0, max_targets : Int32 = 10,
                                max_body_bytes : Int32 = 4096,
                                http_token : String? = nil) : String
  http = http_token ? "{ port: 0, token: #{http_token} }" : "{ port: 0 }"
  <<-YAML
    notices:
      enabled: #{enabled}
      health_window_ms: #{window_ms}
      source_cooldown_ms: #{cooldown_ms}
      max_targets: #{max_targets}
      max_body_bytes: #{max_body_bytes}
    agents:
      main:
        model: fake/chat
      work:
        model: fake/chat
    gateway:
      ipc: { port: 0 }
      http: #{http}
    YAML
end

private def notices_health_event(kind : String, account : String = "acc-1",
                                 previous : String? = nil, id : String = "evt") : Sebas::Platform::Bus::AccountEvent
  Sebas::Platform::Bus::AccountEvent.new(id, "email", account, kind, previous)
end

private def notices_health_wait(seconds : Int32 = 10, &block : -> Bool) : Bool
  deadline = Time.instant + seconds.seconds
  until Time.instant > deadline
    return true if block.call
    sleep 10.milliseconds
  end
  block.call
end

private def notices_health_read_sse(socket : TCPSocket, needle : String) : String
  socket.read_timeout = 5.seconds
  loop do
    line = socket.gets
    raise "SSE closed before #{needle}" if line.nil?
    return line if line.starts_with?("data: ") && line.includes?(needle)
  end
end

module Sebas
  describe "账号健康自动源 Gateway 接线（M12.6-WP4 #1068 E11/E12）" do
    it "健康事件窗口合并→自动广播→admit_notice 入链路；正文结构化/无凭据；notices.list 可查" do
      dir = notices_health_dir("auto")
      config = Platform::Config::Loader.from_content(notices_health_yaml)
      previous = Platform::Config::CURRENT.get
      gateway = Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ack"]).as(Providers::Provider)
      end
      begin
        fake_now = WP4_GW_T0
        gateway.notice_health_clock = -> { fake_now }

        gateway.observe_account_health_event(notices_health_event("health.online")).should be_true
        gateway.observe_account_health_event(
          notices_health_event("health.backoff", previous: "online")
        ).should be_false
        fake_now = WP4_GW_T0 + 300.milliseconds
        gateway.observe_account_health_event(
          notices_health_event("health.offline", previous: "online")
        ).should be_true
        gateway.flush_notice_health.should be_empty
        gateway.store.broadcast_count.should eq(0_i64)

        fake_now = WP4_GW_T0 + 1000.milliseconds
        receipts = gateway.flush_notice_health
        receipts.size.should eq(1)
        receipt = receipts.first
        receipt.total.should eq(2)
        receipt.accepted.should eq(2)
        receipt.duplicate.should eq(0)
        receipt.rejected.should be_empty
        receipt.skipped.should be_empty
        gateway.store.broadcast_count.should eq(1_i64)

        row = gateway.store.broadcast(receipt.broadcast_id)
        row.kind.should eq("account.health")
        row.severity.should eq("warning")
        row.source.should eq("account.health")
        row.title.should be_nil
        row.targets_snapshot.should eq(["main", "work"])
        row.created_at.should eq((WP4_GW_T0 + 300.milliseconds).to_rfc3339)
        body = JSON.parse(row.body)
        body["channel"].as_s.should eq("email")
        body["account_id"].as_s.should eq("acc-1")
        body["old"].as_s.should eq("unknown")
        body["new"].as_s.should eq("offline")
        body["old_health"].as_s.should eq("unknown")
        body["new_health"].as_s.should eq("offline")
        body["transitions"].as_i.should eq(2)
        body["time"].as_s.should eq((WP4_GW_T0 + 300.milliseconds).to_rfc3339)
        row.body.should_not contain("token")
        row.body.should_not contain("secret")
        row.body.should_not contain("password")
        row.body.should_not contain("api_key")

        deliveries = gateway.store.deliveries(receipt.broadcast_id)
        deliveries.map(&.agent_id).should eq(["main", "work"])
        deliveries.all?(&.status.==("accepted")).should be_true

        commands = gateway.ipc.commands
        listed = commands.call("notices.list", {
          "broadcast_id" => JSON::Any.new(receipt.broadcast_id),
        }).should_not be_nil
        listed.status.should eq(200)
        detail = listed.payload || raise "missing notices.list detail"
        detail["kind"].as_s.should eq("account.health")
        detail["body"].as_s.should eq(row.body)
        detail["deliveries"].as_a.size.should eq(2)

        wait = notices_health_wait do
          gateway.store.transcripts("agent:main:internal:notice:system").any? do |transcript|
            transcript.role == "user" && transcript.content.includes?(receipt.broadcast_id)
          end
        end
        wait.should be_true
        notice_user = gateway.store.transcripts("agent:main:internal:notice:system")
          .find { |transcript| transcript.role == "user" } || raise "missing notice user transcript"
        notice_user.content.should_not contain("from_agent")
        notice_user.content.should_not contain("expect_reply")
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end

    it "notices.enabled=false 不收集/不发射自动源，管理员 notices.broadcast 仍可用" do
      dir = notices_health_dir("disabled")
      config = Platform::Config::Loader.from_content(notices_health_yaml(enabled: "false"))
      previous = Platform::Config::CURRENT.get
      gateway = Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ack"]).as(Providers::Provider)
      end
      begin
        fake_now = WP4_GW_T0
        gateway.notice_health_clock = -> { fake_now }
        gateway.observe_account_health_event(notices_health_event("health.online")).should be_false
        fake_now = WP4_GW_T0 + 1000.milliseconds
        gateway.flush_notice_health.should be_empty
        gateway.store.broadcast_count.should eq(0_i64)

        admin = gateway.ipc.commands.call("notices.broadcast", {
          "body"         => JSON::Any.new("管理员广播仍可用"),
          "broadcast_id" => JSON::Any.new("bcast:wp4:admin"),
        }).should_not be_nil
        admin.status.should eq(200)
        gateway.store.broadcast_count.should eq(1_i64)
        gateway.store.broadcast("bcast:wp4:admin").kind.should eq("operator")
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end

    it "热更新 health_window_ms/source_cooldown_ms：已有窗口保旧 deadline，下一窗口用新值" do
      dir = notices_health_dir("reload")
      config_path = dir / "config.yaml"
      initial = notices_health_yaml(window_ms: 1000, cooldown_ms: 0)
      File.write(config_path, initial)
      config = Platform::Config::Loader.from_content(initial)
      previous = Platform::Config::CURRENT.get
      gateway = Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ack"]).as(Providers::Provider)
      end
      begin
        fake_now = WP4_GW_T0
        gateway.notice_health_clock = -> { fake_now }
        gateway.observe_account_health_event(notices_health_event("health.online")).should be_true

        updated = initial
          .sub("health_window_ms: 1000", "health_window_ms: 2000")
          .sub("source_cooldown_ms: 0", "source_cooldown_ms: 3000")
        manager = gateway.reload_manager
        manager.should_not be_nil
        if reloader = manager
          reloader.reload_from_content(updated).accepted.should be_true
        end
        gateway.config.notices.health_window_ms.should eq(2000)
        gateway.config.notices.source_cooldown_ms.should eq(3000)

        fake_now = WP4_GW_T0 + 300.milliseconds
        gateway.observe_account_health_event(
          notices_health_event("health.offline", previous: "online")
        ).should be_true
        fake_now = WP4_GW_T0 + 1000.milliseconds
        first = gateway.flush_notice_health
        first.size.should eq(1)
        first.first.broadcast_id.should_not be_empty

        fake_now = WP4_GW_T0 + 1100.milliseconds
        gateway.observe_account_health_event(
          notices_health_event("health.online", previous: "offline")
        ).should be_true
        fake_now = WP4_GW_T0 + 3100.milliseconds
        gateway.flush_notice_health.should be_empty
        fake_now = WP4_GW_T0 + 4000.milliseconds
        second = gateway.flush_notice_health
        second.size.should eq(1)
        second.first.broadcast_id.should_not eq(first.first.broadcast_id)
        gateway.store.broadcast(second.first.broadcast_id).created_at.should eq(
          (WP4_GW_T0 + 1100.milliseconds).to_rfc3339)

        bad = updated.sub("health_window_ms: 2000", "health_window_ms: 999")
        if reloader = gateway.reload_manager
          reloader.reload_from_content(bad).accepted.should be_false
        end
        gateway.config.notices.health_window_ms.should eq(2000)
        gateway.config.notices.source_cooldown_ms.should eq(3000)
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end

    it "超 max_targets / max_body_bytes 拒绝且记 WARN，不静默截断、不落广播" do
      dir = notices_health_dir("limits")
      config = Platform::Config::Loader.from_content(
        notices_health_yaml(max_targets: 1, max_body_bytes: 256)
      )
      previous = Platform::Config::CURRENT.get
      gateway = Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ack"]).as(Providers::Provider)
      end
      backend = ::Log::MemoryBackend.new
      ::Log.builder.bind("sebas.gateway", ::Log::Severity::Trace, backend)
      begin
        fake_now = WP4_GW_T0
        gateway.notice_health_clock = -> { fake_now }
        gateway.observe_account_health_event(notices_health_event("health.online")).should be_true
        fake_now = WP4_GW_T0 + 1000.milliseconds
        gateway.flush_notice_health.should be_empty
        gateway.store.broadcast_count.should eq(0_i64)

        long_account = "acc-" + ("x" * 300)
        long_body = Orchestration::Notices::HealthMerger.body_for(
          "email", long_account, "unknown", "online", 1, (WP4_GW_T0 + 1000.milliseconds).to_rfc3339
        )
        long_body.bytesize.should be > 256
        gateway.observe_account_health_event(
          notices_health_event("health.online", account: long_account, id: "evt-long"),
          WP4_GW_T0 + 1000.milliseconds
        ).should be_true
        gateway.flush_notice_health(WP4_GW_T0 + 2000.milliseconds).should be_empty
        gateway.store.broadcast_count.should eq(0_i64)

        messages = backend.entries.map(&.message)
        joined = messages.join("\n")
        joined.should contain("account health notice rejected")
        joined.should contain("too_many_targets")
        joined.should contain("body_too_large")
        joined.should_not contain("old_health")
        joined.should_not contain("new_health")
      ensure
        ::Log.builder.unbind("sebas.gateway", ::Log::Severity::Trace, backend)
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end

    it "consume_bus 保留 admin tap 与 account trigger；notice 拒绝不影响既有路径且后台 fiber 自动 flush" do
      dir = notices_health_dir("bus")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "wp4-account.yaml", <<-YAML)
        id: wp4-account
        trigger:
          type: account
          source: health.online
        actions:
          - id: save
            tool: memory.save
            args: { key: wp4-account-hit, body: hit }
        enabled: true
        YAML
      config = Platform::Config::Loader.from_content(
        notices_health_yaml(max_body_bytes: 256, http_token: "tok-wp4")
      )
      previous = Platform::Config::CURRENT.get
      gateway = Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ack"]).as(Providers::Provider)
      end
      fake_now = WP4_GW_T0
      gateway.notice_health_clock = -> { fake_now }
      gateway.notice_health_flush_interval = 10.milliseconds
      socket = nil
      begin
        gateway.run
        socket = TCPSocket.new("127.0.0.1", gateway.http.port)
        socket.sync = true
        socket.read_timeout = 5.seconds
        socket.puts("GET /api/v1/events HTTP/1.1")
        socket.puts("Host: 127.0.0.1")
        socket.puts("Authorization: Bearer tok-wp4")
        socket.puts("Accept: text/event-stream")
        socket.puts("Connection: close")
        socket.puts("")
        connected = false
        20.times do
          line = socket.gets.to_s
          connected = true if line.includes?(": connected")
          break if connected
        end
        connected.should be_true

        gateway.bus.publish(notices_health_event("health.online", id: "evt-bus-1"))
        tap_line = notices_health_read_sse(socket, "event.account.health.online")
        tap_line.should contain("event.account.health.online")
        notices_health_wait { gateway.notice_health_merger.pending_count > 0 }.should be_true
        run1 = notices_health_wait(10) do
          gateway.store.intent_status("run:wp4-account:evt-bus-1") == "done"
        end
        run1.should be_true
        gateway.store.memo_get("memory:memory:wp4-account-hit").should eq("hit")

        fake_now = WP4_GW_T0 + 1000.milliseconds
        notices_health_wait { gateway.store.broadcast_count == 1 }.should be_true
        gateway.store.broadcast_count.should eq(1_i64)

        long_account = "acc-" + ("x" * 300)
        gateway.bus.publish(notices_health_event("health.online", account: long_account, id: "evt-bus-2"))
        tap_line2 = notices_health_read_sse(socket, "event.account.health.online")
        tap_line2.should contain("event.account.health.online")
        notices_health_wait { gateway.notice_health_merger.pending_count > 0 }.should be_true
        run2 = notices_health_wait(10) do
          gateway.store.intent_status("run:wp4-account:evt-bus-2") == "done"
        end
        run2.should be_true
        fake_now = WP4_GW_T0 + 2000.milliseconds
        notices_health_wait { gateway.notice_health_merger.pending_count == 0 }.should be_true
        sleep 50.milliseconds
        gateway.store.broadcast_count.should eq(1_i64)

        # notice observe 抛异常时只 WARN 隔离，既有 admin tap 与 account trigger 仍照常运行。
        # 先停后台 flush fiber，避免注入时钟异常后周期告警刷屏。
        gateway.stop_notice_health
        sleep 20.milliseconds
        gateway.notice_health_clock = -> { raise "injected observe failure" }
        gateway.bus.publish(notices_health_event("health.online", account: "acc-3", id: "evt-bus-3"))
        tap_line3 = notices_health_read_sse(socket, "event.account.health.online")
        tap_line3.should contain("event.account.health.online")
        run3 = notices_health_wait(10) do
          gateway.store.intent_status("run:wp4-account:evt-bus-3") == "done"
        end
        run3.should be_true
        sleep 50.milliseconds
        gateway.store.broadcast_count.should eq(1_i64)
      ensure
        if sock = socket
          sock.close rescue nil
        end
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end
  end
end
