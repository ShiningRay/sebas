# frozen_string_literal: true

# spec-external-ok: M12.8-WP3 独立验收，仅临时目录、真实本地 Gateway、Fake SMTP 与 FakeProvider；
# 不访问外部网络、真实邮箱或真实 provider。
require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

def m128_new_seal_config : ::Sebas::Platform::Config::Config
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
  describe "M12.8-WP3 /new 真实 Gateway 日志验收（#1162 E2/E7）" do
    it "/new 只打一条 Store 统一 info（source=new + event_id），旧独立行不存在、回执不变、无摘要正文" do
      dir = gateway_tmp_dir("m128-new-seal-log")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["M128_SUMMARY_SECRET_MARKER 摘要"])
      provider.stream_script = [["M128_REPLY_SECRET_OK"]]
      gateway = ::Sebas::Platform::CLI::Gateway.new(m128_new_seal_config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      backend = ::Log::MemoryBackend.new
      session = "agent:main:test-acc:email:m128newobs@example.com"
      begin
        gateway.run
        gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
          "evt-m128-new-1", "email", "test-acc", "m128newobs@example.com", "M128_BODY_SECRET_MARKER hello"))
        wait_for(20.seconds) { gateway.store.task_status?("turn:evt-m128-new-1") == "done" }.should be_true
        gateway.store.open_topic_segment(session).should_not be_nil

        ::Log.builder.bind("sebas.platform.store.topic_segment", :info, backend)
        ::Log.builder.bind("sebas.gateway.commands", :info, backend)
        gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
          "evt-m128-new-2", "email", "test-acc", "m128newobs@example.com", "/new"))
        wait_for(20.seconds) do
          smtp.mails.any?(&.[:payload].includes?("sealed segment "))
        end.should be_true
        sleep 50.milliseconds
        entries = backend.entries.dup
        entries.size.should eq(1)
        entry = entries.first
        entry.source.should eq("sebas.platform.store.topic_segment")
        entry.severity.should eq(::Log::Severity::Info)
        seg = gateway.store.sealed_topic_segments(session, 1).first
        msg = entry.message
        msg.should contain("topic segment sealed:")
        msg.should contain("session_key=#{session}")
        msg.should contain("segment_id=#{seg.segment_id}")
        msg.should contain("seq=1")
        msg.should contain("anchor=#{seg.last_transcript_id}")
        msg.should contain("summary_tokens=")
        msg.should contain("sealed_at=#{seg.sealed_at}")
        msg.should contain("source=new")
        msg.should contain("event_id=evt-m128-new-2")
        msg.should_not contain("M128_SUMMARY_SECRET_MARKER")
        msg.should_not contain("M128_BODY_SECRET_MARKER")
        entries.any?(&.message.includes?("new command sealed segment")).should be_false
        smtp.mails.any? do |mail|
          payload = mail[:payload].as(String)
          payload.includes?("sealed segment #{seg.segment_id}")
        end.should be_true
      ensure
        ::Log.builder.unbind("sebas.platform.store.topic_segment", :info, backend)
        ::Log.builder.unbind("sebas.gateway.commands", :info, backend)
        gateway.shutdown
        smtp.close
      end
      FileUtils.rm_rf(dir)
    end
  end
end
