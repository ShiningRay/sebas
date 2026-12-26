require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# M12.8-WP1 #1160：/new 只留 Store 统一成功日志、旧独立 info 已删除、回执不变（E2）。
def obs_new_seal_config : ::Sebas::Platform::Config::Config
  lines = [
    gw_random_port_yaml,
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        smtp: { port: 2525, tls: none }",
    "        credentials: { user: me@example.com, password: p }",
    "agents:",
    "  main:",
    "    model: fake/chat",
    "    session:",
    "      batch_mode: queue",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

module Sebas
  describe "/new 命令封口日志（M12.8-WP1 #1160 E2）" do
    it "/new 成功只打一条 Store 统一 info（source=new + event_id），无旧独立行，回执不变" do
      dir = gateway_tmp_dir("new-seal-log")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["topic summary"])
      provider.stream_script = [["hello reply"]]
      gateway = ::Sebas::Platform::CLI::Gateway.new(obs_new_seal_config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      backend = ::Log::MemoryBackend.new
      session = "agent:main:test-acc:email:obsnew@example.com"
      begin
        gateway.run
        gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
          "obs-new-1", "email", "test-acc", "obsnew@example.com", "hello"))
        wait_for(20.seconds) { gateway.store.task_status?("turn:obs-new-1") == "done" }.should be_true
        gateway.store.open_topic_segment(session).should_not be_nil

        ::Log.builder.bind("sebas.platform.store.topic_segment", :info, backend)
        ::Log.builder.bind("sebas.gateway.commands", :info, backend)
        gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
          "obs-new-2", "email", "test-acc", "obsnew@example.com", "/new"))
        sealed_mail = wait_for(20.seconds) { smtp.mails.any?(&.[:payload].includes?("sealed segment ")) }
        sleep 50.milliseconds
        sealed_mail.should be_true
      ensure
        ::Log.builder.unbind("sebas.platform.store.topic_segment", :info, backend)
        ::Log.builder.unbind("sebas.gateway.commands", :info, backend)
        gateway.shutdown
        smtp.close
      end

      entries = backend.entries.dup
      seg = gateway.store.sealed_topic_segments(session, 1).first
      entries.size.should eq(1)
      entry = entries.first
      entry.source.should eq("sebas.platform.store.topic_segment")
      entry.severity.should eq(::Log::Severity::Info)
      msg = entry.message
      msg.should contain("session_key=#{session}")
      msg.should contain("segment_id=#{seg.segment_id}")
      msg.should contain("seq=1")
      msg.should contain("anchor=")
      msg.should contain("summary_tokens=")
      msg.should contain("sealed_at=#{seg.sealed_at}")
      msg.should contain("source=new")
      msg.should contain("event_id=obs-new-2")
      msg.should_not contain("topic summary")
      entries.any? { |e| e.message.includes?("new command sealed segment") }.should be_false
      smtp.mails.any?(&.[:payload].includes?("sealed segment #{seg.segment_id}")).should be_true
      FileUtils.rm_rf(dir)
    end
  end
end
