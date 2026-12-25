# spec-external-ok: 本机 FakeSmtpServer + Gateway/Provider 捕获，无外部网络
require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

private class DropsCaptureProvider < ::Sebas::Providers::Provider
  getter seen_messages = [] of Array(::Sebas::Providers::Message)

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen_messages << messages
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

private def drops_gateway_yaml(reception : Bool = false, session_yaml : String = "") : String
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
  ]
  unless session_yaml.empty?
    lines << "  session:"
    session_yaml.each_line(chomp: true) { |line| lines << "    #{line}" }
  end
  lines.concat([
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        smtp: { port: 2525, tls: none }",
    "        credentials: { user: me@example.com, password: p }",
    "agents:",
    "  main: { model: fake/chat }",
  ])
  lines << "  reception: { model: fake/reception }" if reception
  lines.concat([
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"known@example.com\", agent: main }",
  ])
  lines.join("\n") + "\n"
end

private def drops_gateway_email_adapter(gateway : ::Sebas::Platform::CLI::Gateway,
                                        smtp : FakeSmtpServer) : ::Sebas::Channels::Email::EmailChannelAdapter
  ::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  )
end

private def drops_invalid(prefix : String, suffix : String = "") : String
  bytes = Bytes.new(prefix.bytesize + 2 + suffix.bytesize)
  prefix.to_slice.copy_to(bytes)
  bytes[prefix.bytesize] = 0xFF_u8
  bytes[prefix.bytesize + 1] = 0xFE_u8
  suffix.to_slice.copy_to(bytes[prefix.bytesize + 2, suffix.bytesize])
  String.new(bytes)
end

module Sebas
  describe "email 丢弃可观测与入站 scrub（M12.3-WP3 #1040，E12/E13）" do
    it "仅 email 无 binding 写 no_binding；accepted/duplicate/其它渠道不写。E12 非法 UTF-8 经 Gateway 不抛且写库/Provider 合法" do
      dir = gateway_tmp_dir("drops-no-binding")
      config = Platform::Config::Loader.from_content(drops_gateway_yaml, dir)
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = DropsCaptureProvider.new("fake/capture", "ack")
      gateway = Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      begin
        gateway.channels.register(drops_gateway_email_adapter(gateway, smtp))

        dropped = Platform::Bus::InboundMessage.new(
          "evt-nobind", "email", "test-acc", "stranger@example.com", "unbound body"
        )
        accepted = Platform::Bus::InboundMessage.new(
          "evt-accepted", "email", "test-acc", "known@example.com", "hello accepted"
        )
        other_channel = Platform::Bus::InboundMessage.new(
          "evt-lark-unbound", "lark", "lark-acc", "ou_nobody", "other channel"
        )
        bad_content = drops_invalid("invalid-body-", "-end")
        invalid = Platform::Bus::InboundMessage.new(
          "evt-invalid", "email", "test-acc", "known@example.com", bad_content,
          source: Platform::Bus::SourceContext.new(
            "p2p", "known@example.com", nil,
            drops_invalid("bad-subject-", "-x"), drops_invalid("bad-sender-", "-y")
          )
        )
        gateway.bus.publish(dropped)
        gateway.bus.publish(accepted)
        gateway.bus.publish(accepted)
        gateway.bus.publish(other_channel)
        gateway.bus.publish(invalid)
        gateway.run
        wait_for(15.seconds) do
          gateway.store.intent_status("evt-accepted") == "done" &&
            gateway.store.intent_status("evt-invalid") == "done"
        end.should be_true

        rows = gateway.store.inbound_drops(50)
        rows.size.should eq(1)
        no_bind = rows.find { |row| row.event_id == "evt-nobind" } || raise "missing no_binding drop"
        no_bind.reason.should eq("no_binding")
        no_bind.session_key.should be_nil
        no_bind.channel_type.should eq("email")
        no_bind.account_id.should eq("test-acc")
        no_bind.peer.should eq("stranger@example.com")
        no_bind.bytes.should eq("unbound body".bytesize)
        no_bind.notified_at.should be_nil
        rows.any? { |row| row.event_id == "evt-accepted" }.should be_false
        rows.any? { |row| row.event_id == "evt-lark-unbound" }.should be_false

        # E12：Provider 收到的 user/system 文本合法 UTF-8；transcript 写库合法且无原文非法字节。
        provider.seen_messages.should_not be_empty
        provider.seen_messages.flatten.each do |message|
          message.content.valid_encoding?.should be_true
        end
        user_contents = provider.seen_messages.flatten.select(&.role.==("user")).map(&.content)
        user_contents.any?(&.includes?("invalid-body-")).should be_true
        user_contents.any?(&.includes?("\uFFFD")).should be_true
        user_contents.any?(&.includes?("bad-subject-")).should be_true
        gateway.store.transcripts("agent:main:test-acc:email:known@example.com").each do |row|
          row.content.valid_encoding?.should be_true
          row.source.try(&.subject.to_s).to_s.valid_encoding?.should be_true if row.source
          row.source.try(&.sender_name.to_s).to_s.valid_encoding?.should be_true if row.source
        end
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
      end
    end

    it "普通 admission rejected（容量）与前台 rejected 均写 admission_rejected；不使用 no_binding" do
      dir = gateway_tmp_dir("drops-rejected")
      session = "batch_mode: queue\nqueue: { max_pending_bytes: 1 }"
      config = Platform::Config::Loader.from_content(drops_gateway_yaml(session_yaml: session), dir)
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        DropsCaptureProvider.new("fake/chat", "never")
      end
      front_dir = gateway_tmp_dir("drops-front-rejected")
      front_config = Platform::Config::Loader.from_content(
        drops_gateway_yaml(reception: true, session_yaml: session), front_dir)
      front_gateway = Platform::CLI::Gateway.new(front_config, front_dir) do |_agent, _key|
        DropsCaptureProvider.new("fake/chat", "never")
      end
      begin
        gateway.channels.register(drops_gateway_email_adapter(gateway, smtp))
        gateway.bus.publish(Platform::Bus::InboundMessage.new(
          "evt-rej", "email", "test-acc", "known@example.com", "payload larger than one byte"
        ))
        gateway.run
        session_key = Agents.session_key("main", "test-acc", "email", "known@example.com")
        wait_for(10.seconds) do
          gateway.store.inbound_drops(10).any? { |row| row.event_id == "evt-rej" }
        end.should be_true
        rej = gateway.store.inbound_drops(10).find! { |row| row.event_id == "evt-rej" }
        rej.reason.should eq("admission_rejected")
        rej.session_key.should eq(session_key)
        rej.peer.should eq("known@example.com")
        rej.bytes.should eq("payload larger than one byte".bytesize)
        gateway.store.inbound_drops(10).any? { |row| row.reason == "no_binding" }.should be_false

        front_gateway.bus.publish(Platform::Bus::InboundMessage.new(
          "evt-front-rej", "email", "test-acc", "stranger@example.com", "front payload too large"
        ))
        front_gateway.run
        front_key = ::Sebas::Agents::Reception.session_key_for("email", "test-acc", "stranger@example.com")
        wait_for(10.seconds) do
          front_gateway.store.inbound_drops(10).any? { |row| row.event_id == "evt-front-rej" }
        end.should be_true
        front_rej = front_gateway.store.inbound_drops(10).find! { |row| row.event_id == "evt-front-rej" }
        front_rej.reason.should eq("admission_rejected")
        front_rej.session_key.should eq(front_key)
        front_rej.peer.should eq("stranger@example.com")
        front_gateway.store.inbound_drops(10).any? { |row| row.reason == "no_binding" }.should be_false
      ensure
        gateway.shutdown
        front_gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(front_dir)
      end
    end

    it "下一轮系统提示出现一次：只本会话可见、不进 transcript、notified_at 置位后下一轮不再出现" do
      dir = gateway_tmp_dir("drops-prompt")
      config = Platform::Config::Loader.from_content(drops_gateway_yaml, dir)
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = DropsCaptureProvider.new("fake/capture", "ack")
      gateway = Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      begin
        gateway.channels.register(drops_gateway_email_adapter(gateway, smtp))
        main_session = Agents.session_key("main", "test-acc", "email", "known@example.com")
        other_session = Agents.session_key("main", "test-acc", "email", "other@example.com")
        drop_main = gateway.store.record_inbound_drop(
          "drop-main", main_session, "email", "test-acc", "known@example.com",
          "admission_rejected", 12, "2026-12-25T01:00:00Z"
        )
        drop_other = gateway.store.record_inbound_drop(
          "drop-other", other_session, "email", "test-acc", "other@example.com",
          "no_binding", 7, "2026-12-25T02:00:00Z"
        )

        first = Platform::Bus::InboundMessage.new(
          "evt-turn-1", "email", "test-acc", "known@example.com", "turn one"
        )
        gateway.bus.publish(first)
        gateway.run
        wait_for(10.seconds) do
          gateway.store.intent_status("evt-turn-1") == "done" && provider.seen_messages.size >= 1
        end.should be_true
        first_system = provider.seen_messages.first.find { |message| message.role == "system" }.try(&.content).to_s
        first_system.should contain("drop-main")
        first_system.should contain("admission_rejected")
        first_system.should contain("bytes=12")
        first_system.should contain("peer=known@example.com")
        first_system.should contain("2026-12-25T01:00:00Z")
        first_system.should_not contain("drop-other")
        gateway.store.inbound_drop(drop_main).try(&.notified_at).should_not be_nil
        gateway.store.inbound_drop(drop_other).try(&.notified_at).should be_nil
        gateway.store.transcripts(main_session).each do |row|
          row.content.should_not contain("drop-main")
        end

        second = Platform::Bus::InboundMessage.new(
          "evt-turn-2", "email", "test-acc", "known@example.com", "turn two"
        )
        gateway.bus.publish(second)
        wait_for(10.seconds) do
          gateway.store.intent_status("evt-turn-2") == "done" && provider.seen_messages.size >= 2
        end.should be_true
        second_system = provider.seen_messages[1].find { |message| message.role == "system" }.try(&.content).to_s
        second_system.should_not contain("drop-main")
        gateway.store.inbound_drop(drop_other).try(&.notified_at).should be_nil
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
      end
    end

    it "Gateway 启动同步 sweep 与周期 sweep 清理到期原件；停机退出周期协程" do
      dir = gateway_tmp_dir("drops-sweep")
      config = Platform::Config::Loader.from_content(drops_gateway_yaml, dir)
      gateway = Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        DropsCaptureProvider.new("fake/chat", "never")
      end
      begin
        old = (Time.utc - 31.days).to_rfc3339
        gateway.store.write_inbound_raw_file("evt-startup-old", "From: a@example.com\r\n\r\nold\r\n")
        gateway.store.record_inbound_raw("evt-startup-old", "agent:main:test-acc:email:a@example.com",
          "email", "test-acc", "a@example.com", old).should be_true
        gateway.inbound_raw_sweep_interval = 50.milliseconds
        gateway.run
        gateway.store.inbound_raw?("evt-startup-old").should be_nil
        File.exists?(gateway.store.inbound_raw_file_path("evt-startup-old")).should be_false

        gateway.store.write_inbound_raw_file("evt-periodic-old", "From: b@example.com\r\n\r\nold\r\n")
        gateway.store.record_inbound_raw("evt-periodic-old", "agent:main:test-acc:email:b@example.com",
          "email", "test-acc", "b@example.com", old).should be_true
        wait_for(3.seconds) do
          gateway.store.inbound_raw?("evt-periodic-old").nil?
        end.should be_true
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end
  end
end
