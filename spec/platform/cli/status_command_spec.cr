require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# /status 只读聚合 e2e（M8.6-WP2 #654）：字段与 §6 契约一致——lifecycle、
# batch_mode/steer、在途 turn + stop 标记、pending 队列负载、queued steer；
# 归档会话上只读放行（不写 transcript），/stop 仍在归档上被拒。

# 阻塞 provider：complete 停在通道上，测试可确定性地观察在途 turn 与 stop 标记，
# 不靠 sleep 猜窗口（10s 超时兜底，避免用例挂死）。
class StatusBlockingProvider < ::Sebas::Providers::Provider
  @count = 0
  @started = Channel(Nil).new
  @release = Channel(Nil).new

  def initialize(model : String, @scripts : Array(String))
    super(model)
  end

  def started : Channel(Nil)
    @started
  end

  def release : Channel(Nil)
    @release
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    idx = @count
    @count += 1
    @started.send(nil) if idx == 0
    select
    when @release.receive
    when timeout(10.seconds)
    end
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end

def status_gateway_config(steer_enabled : Bool = true, batch_mode : String = "queue",
                          debounce_idle_ms : Int64 = 8000) : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: p }
    agents:
      main:
        model: fake/chat
        session:
          batch_mode: #{batch_mode}
          debounce: { idle_ms: #{debounce_idle_ms}, max_wait_ms: 60000 }
          steer:
            enabled: #{steer_enabled}
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

def status_email_gateway(dir : Path, provider : ::Sebas::Providers::Provider,
                         steer_enabled : Bool = true, batch_mode : String = "queue",
                         debounce_idle_ms : Int64 = 8000) : ::Sebas::Platform::CLI::Gateway
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway = ::Sebas::Platform::CLI::Gateway.new(
    status_gateway_config(steer_enabled, batch_mode, debounce_idle_ms), dir) do |_agent, _key|
    provider
  end
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  ))
  gateway
end

def status_publish(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
                   peer : String, content : String) : Nil
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, content
  ))
end

def status_receipt(gateway : ::Sebas::Platform::CLI::Gateway, session : String) : String
  gateway.store.transcripts(session).map(&.content).join("\n")
end

module Sebas
  describe "状态命令 /status（M8.6-WP2 #654）" do
    it "/status 空闲：lifecycle/batch_mode/steer/turn/pending/queued 字段齐全且取值可核对" do
      dir = gateway_tmp_dir("status-idle")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      gateway = status_email_gateway(dir, provider)
      session = "agent:main:test-acc:email:kim@example.com"
      ::Sebas::Sessions::Lifecycle::Store.new(gateway.store).touch(session, "main", "user")
      gateway.run
      status_publish(gateway, "evt-status-idle", "kim@example.com", "/status")
      done = wait_for(10.seconds) { gateway.store.intent_status("evt-status-idle") == "done" }
      gateway.shutdown
      done.should be_true
      receipt = status_receipt(gateway, session)
      receipt.should contain("status session=#{session}")
      receipt.should contain("lifecycle=active")
      receipt.should contain("batch_mode=queue steer=on")
      receipt.should contain("turn=none stop_requested=n/a")
      receipt.should contain("pending_batches=0 pending_bytes=0 in_flight=none")
      receipt.should contain("queued_steers=0")
      # 只读命令不占 turn
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:evt-status-idle") }
    end

    it "/status 活跃 turn：turn id 与 stop_requested 标记可核对；steer 关闭时显示 off" do
      dir = gateway_tmp_dir("status-active")
      provider = StatusBlockingProvider.new("fake/chat", ["checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"st\", \"body\": \"r\"}}\n```", "done"])
      gateway = status_email_gateway(dir, provider, steer_enabled: false)
      session = "agent:main:test-acc:email:lee@example.com"
      status_publish(gateway, "evt-status-turn", "lee@example.com", "run")
      gateway.run
      provider.started.receive # 模型调用已进入，turn 在途且不会被推进
      lease = gateway.steer_registry.lease(session)
      lease.should_not be_nil
      status_publish(gateway, "evt-status-stop", "lee@example.com", "/stop")
      stopped = wait_for(10.seconds) do
        gateway.steer_registry.lease(session).try do |active|
          gateway.steer_registry.stop_requested?(session, active.turn_id)
        end || false
      end
      stopped.should be_true
      status_publish(gateway, "evt-status-live", "lee@example.com", "/status")
      done = wait_for(10.seconds) { gateway.store.intent_status("evt-status-live") == "done" }
      done.should be_true
      receipt = status_receipt(gateway, session)
      receipt.should contain("steer=off")
      receipt.should contain("stop_requested=yes")
      receipt.should contain("turn=turn:evt-status-turn")
      provider.release.send(nil) # 放行 turn，走停止边界
      gateway.shutdown
    end

    it "/status pending 负载：debounce 聚合中的批次计入 pending_batches/pending_bytes" do
      dir = gateway_tmp_dir("status-pending")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      gateway = status_email_gateway(dir, provider, batch_mode: "debounce", debounce_idle_ms: 8000_i64)
      session = "agent:main:test-acc:email:mia@example.com"
      gateway.run
      status_publish(gateway, "evt-status-msg", "mia@example.com", "hello pending")
      wait_for(10.seconds) { gateway.store.collecting_batches(session).size == 1 }.should be_true
      status_publish(gateway, "evt-status-pending", "mia@example.com", "/status")
      done = wait_for(10.seconds) { gateway.store.intent_status("evt-status-pending") == "done" }
      gateway.shutdown
      done.should be_true
      receipt = status_receipt(gateway, session)
      receipt.should contain("batch_mode=debounce")
      receipt.should match(/pending_batches=1 pending_bytes=[1-9]\d* in_flight=none/)
    end

    it "归档会话：/status 只读放行且不写 transcript；/stop 仍被拒（failed）" do
      dir = gateway_tmp_dir("status-archived")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      gateway = status_email_gateway(dir, provider)
      session = "agent:main:test-acc:email:ned@example.com"
      gateway.store.append_transcript(session, "user", "seed")
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(gateway.store)
      lifecycle.touch(session, "main", "user")
      gateway.store.db.exec("UPDATE sessions SET status = 'archived' WHERE session_key = ?", session)
      gateway.run
      status_publish(gateway, "evt-status-archived", "ned@example.com", "/status")
      done = wait_for(10.seconds) { gateway.store.intent_status("evt-status-archived") == "done" }
      done.should be_true
      # 归档只读：回执不写 transcript（仍只有 seed 一条）
      gateway.store.transcripts(session).size.should eq(1)

      status_publish(gateway, "evt-status-archived-stop", "ned@example.com", "/stop")
      failed = wait_for(10.seconds) { gateway.store.intent_status("evt-status-archived-stop") == "failed" }
      gateway.shutdown
      failed.should be_true
      gateway.store.transcripts(session).size.should eq(1)
      gateway.steer_registry.lease(session).should be_nil
    end
  end
end
