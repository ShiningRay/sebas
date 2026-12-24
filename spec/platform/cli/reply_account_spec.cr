require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

# 记录型假适配器（#876 双账号回归）：同渠道两账号各自记录出站，互不串号的观测面。
class RecordingReplyAdapter < ::Sebas::Channels::ChannelAdapter
  getter sends = [] of String
  @mutex = Mutex.new
  @run_guard = Atomic(Bool).new(false)

  def initialize(account_id : String)
    super("email", account_id)
  end

  def start : Nil
    return if @run_guard.swap(true)
  end

  def stop : Nil
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    @mutex.synchronize { @sends << "#{peer}:#{content}" }
    ::Sebas::Channels::SendResult.success("msg-#{@account_id}")
  end

  def recorded : Array(String)
    @mutex.synchronize { @sends.dup }
  end
end

def reply_wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

module Sebas
  describe "回复来源账号（M10.2-WP2 #876，契约 §7）" do
    it "同渠道双账号各自收到自己的回复，不串号" do
      dir = gateway_tmp_dir("reply-account")
      config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML
        gateway:
          http: { port: 0 }
          ipc: { port: 0 }
        channels:
          email:
            accounts:
              # 凭据不齐：spawn_adapters 不装配真实 email 适配器（Q4 #846），
              # 出站由本 spec 的记录型适配器承接
              - id: acc-a
                platform: 127.0.0.1
                receive: imap-idle
                smtp: { port: 2525, tls: none }
                credentials: { user: a@example.com }
                allow_missing_credentials: true
              - id: acc-b
                platform: 127.0.0.1
                receive: imap-idle
                smtp: { port: 2525, tls: none }
                credentials: { user: b@example.com }
                allow_missing_credentials: true
        agents:
          main: { model: fake/chat }
        bindings:
          - { channel: email, account: acc-a, peer: "alice@example.com", agent: main }
          - { channel: email, account: acc-b, peer: "bob@example.com", agent: main }
        YAML
      )
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        provider = ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
        provider.stream_script = [["ok"], ["hi b"]]
        provider
      end
      adapter_a = RecordingReplyAdapter.new("acc-a")
      adapter_b = RecordingReplyAdapter.new("acc-b")
      gateway.channels.register(adapter_a)
      gateway.channels.register(adapter_b)

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-ra-1", "email", "acc-a", "alice@example.com", "hi a"
      ))
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-ra-2", "email", "acc-b", "bob@example.com", "hi b"
      ))
      gateway.run
      ok = reply_wait_for do
        gateway.store.intent_status("evt-ra-1") == "done" &&
          gateway.store.intent_status("evt-ra-2") == "done"
      end
      gateway.shutdown
      ok.should be_true

      # 各账号恰一次自己的回复、发给自己的 peer——若 send 缺 account，解析会
      # 落到同渠道首个 adapter：两个回复都进 acc-a（2/0 分布），串号即失败。
      # 内容含 #924 来源标记前缀，按 peer+正文包含断言
      adapter_a.recorded.size.should eq(1)
      adapter_a.recorded.first.should contain("alice@example.com")
      adapter_a.recorded.first.should contain("ok")
      adapter_b.recorded.size.should eq(1)
      adapter_b.recorded.first.should contain("bob@example.com")
      adapter_b.recorded.first.should contain("hi b")
    end
  end
end
