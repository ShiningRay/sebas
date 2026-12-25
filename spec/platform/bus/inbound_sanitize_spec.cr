require "spec"
require "../../../src/platform/bus/bus"
require "../../../src/platform/cli/command_registry"

private def invalid_utf8(prefix : String = "", suffix : String = "") : String
  bytes = Bytes.new(prefix.bytesize + 2 + suffix.bytesize)
  prefix.to_slice.copy_to(bytes)
  bytes[prefix.bytesize] = 0xFF_u8
  bytes[prefix.bytesize + 1] = 0xFE_u8
  suffix.to_slice.copy_to(bytes[prefix.bytesize + 2, suffix.bytesize])
  String.new(bytes)
end

module Sebas
  describe "入站 scrub 纵深防御（M12.3-WP3 #1040，E12）" do
    it "InboundSanitize 对 content/source.subject/source.sender_name 非法字节替换为 U+FFFD，合法内容逐字节不变" do
      valid = Platform::Bus::InboundMessage.new(
        "evt-valid", "email", "acc", "peer@example.com", "你好，合法",
        source: Platform::Bus::SourceContext.new("p2p", "peer@example.com", nil, "主题", "Alice 张")
      )
      unchanged = Platform::Bus::InboundSanitize.message(valid)
      unchanged.should eq(valid)
      unchanged.content.to_slice.should eq("你好，合法".to_slice)
      unchanged.source.try(&.subject).to_s.to_slice.should eq("主题".to_slice)

      bad_content = invalid_utf8("hello-", "-tail")
      bad_subject = invalid_utf8("subj-", "-end")
      bad_sender = invalid_utf8("sender-", "-end")
      msg = Platform::Bus::InboundMessage.new(
        "evt-bad", "email", "acc", "peer@example.com", bad_content,
        source: Platform::Bus::SourceContext.new("p2p", "peer@example.com", nil, bad_subject, bad_sender)
      )
      clean = Platform::Bus::InboundSanitize.message(msg)
      clean.content.valid_encoding?.should be_true
      clean.content.should contain("\uFFFD")
      clean.content.should start_with("hello-")
      clean.content.should end_with("-tail")
      clean.source.try(&.subject.to_s).to_s.valid_encoding?.should be_true
      clean.source.try(&.sender_name.to_s).to_s.valid_encoding?.should be_true
      clean.source.try(&.sender_name.to_s).to_s.should contain("\uFFFD")
      clean.event_id.should eq("evt-bad")
      clean.peer.should eq("peer@example.com")

      clean_text = Platform::Bus::InboundSanitize.text("plain")
      clean_text.to_slice.should eq("plain".to_slice)
    end

    it "Bus#publish 入站统一 scrub：非法内容到总线接收端已合法 UTF-8，合法输入零变化" do
      bus = Platform::Bus::Bus.new(4)
      begin
        bad = Platform::Bus::InboundMessage.new(
          "evt-bus-bad", "email", "acc", "peer@example.com", invalid_utf8("body-", "-x"),
          source: Platform::Bus::SourceContext.new("p2p", "peer@example.com", nil, invalid_utf8("s-"), "Alice")
        )
        bus.publish(bad)
        received = bus.receive?.should be_a(Platform::Bus::InboundMessage)
        received.content.valid_encoding?.should be_true
        received.source.try(&.subject.to_s).to_s.valid_encoding?.should be_true
        received.source.try(&.sender_name).should eq("Alice")

        good = Platform::Bus::InboundMessage.new("evt-bus-good", "lark", "acc", "ou_1", "合法内容")
        bus.publish(good)
        got = bus.receive?.should be_a(Platform::Bus::InboundMessage)
        got.should eq(good)
      ensure
        bus.close
      end
    end

    it "strip_email_quote_junk 对非法 UTF-8 不抛且合法输入判定不变；parse 对非法字节不抛" do
      bad = invalid_utf8("line1\n> quoted\n", "")
      stripped = Platform::CLI::CommandRegistry.strip_email_quote_junk(bad)
      stripped.valid_encoding?.should be_true
      stripped.should start_with("line1")
      stripped.should_not contain("quoted")

      legal = "hello\n> old quote\nOn Mon, Alice wrote:\n> more\nbody\n-- \nsig"
      Platform::CLI::CommandRegistry.strip_email_quote_junk(legal).should eq("hello")

      lookup = Platform::CLI::CommandRegistry.parse(invalid_utf8("/", ""))
      lookup.kind.unknown?.should be_true
      lookup.kind.not_a_command?.should be_false
      Platform::CLI::CommandRegistry.parse("/help").kind.matched?.should be_true
      Platform::CLI::CommandRegistry.parse("hello").kind.not_a_command?.should be_true

      lookup_invalid = Platform::CLI::CommandRegistry.parse("/help")
      lookup_invalid.kind.matched?.should be_true
    end
  end
end
