# spec-external-ok: 本机 FakeSmtpServer + Gateway/provider 捕获，无外部网络
require "spec"
require "base64"
require "../../src/platform/cli/gateway"
require "../../src/channels/email/adapter"
require "../../src/channels/email/mime"
require "../support/gateway_spec_helper"
require "../support/fake_smtp_server"

private class EmailMimeCaptureProvider < ::Sebas::Providers::Provider
  getter seen_messages = [] of Array(::Sebas::Providers::Message)

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen_messages << messages
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

private def email_mime_gateway_adapter(gateway : ::Sebas::Platform::CLI::Gateway,
                                       smtp : FakeSmtpServer) : ::Sebas::Channels::Email::EmailChannelAdapter
  ::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  )
end

private def email_mime_raw(headers : String, body : String | Bytes) : String
  io = IO::Memory.new
  io << headers << "\r\n\r\n"
  case body
  when String then io << body
  when Bytes  then io.write(body)
  end
  String.new(io.to_slice)
end

private def email_mime_event(event_id : String, raw : String) : ::Sebas::Platform::Bus::InboundMessage
  parsed = ::Sebas::Channels::Email::Mime.parse(raw)
  ::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", parsed.from,
    ::Sebas::Channels::Email::Mime.render_body(parsed),
    source: ::Sebas::Platform::Bus::SourceContext.new(
      conversation_type: "p2p", sender_id: parsed.from,
      subject: parsed.subject, sender_name: parsed.from_display,
    ),
  )
end

module Sebas
  describe "email 入站规范化经 Gateway→Provider（M12.3-WP1 #1038，E6）" do
    it ">32KB 图、GB2312、base64 alternative 与纯文本样本到达模型的是解码后可读文本且不被丢弃" do
      dir = gateway_tmp_dir("email-mime-gateway")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = EmailMimeCaptureProvider.new("fake/capture", "got it")
      gateway = ::Sebas::Platform::CLI::Gateway.new(gw_test_config, dir) do |_agent, _key|
        provider
      end
      gateway.channels.register(email_mime_gateway_adapter(gateway, smtp))

      image = Bytes.new(40 * 1024) { |i| (i % 251).to_u8 }
      big_raw = email_mime_raw(
        "From: big@example.com\r\nSubject: Big image\r\nMIME-Version: 1.0\r\n" \
        "Content-Type: multipart/related; boundary=\"big\"",
        "--big\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" \
        "<html><body><p>Big image body</p></body></html>\r\n" \
        "--big\r\nContent-Type: image/png\r\nContent-Transfer-Encoding: base64\r\n" \
        "Content-Disposition: inline; filename=\"big.png\"\r\n\r\n" \
        "#{Base64.strict_encode(image)}\r\n--big--\r\n")
      gb_raw = email_mime_raw(
        "From: gb@example.com\r\nSubject: GB2312\r\nContent-Type: text/plain; charset=gb2312",
        Bytes[0xC4_u8, 0xE3_u8, 0xBA_u8, 0xC3_u8])
      alt_raw = email_mime_raw(
        "From: =?UTF-8?Q?Alice_=E5=BC=A0?= <alice@example.com>\r\n" \
        "Subject: =?UTF-8?B?5Lya6K6u6YCa55+l?=\r\nMIME-Version: 1.0\r\n" \
        "Content-Type: multipart/alternative; boundary=\"b\"",
        "--b\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" \
        "5L2g5aW977yM5rWL6K+V\r\n" \
        "--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>HTML</p>\r\n--b--\r\n")
      plain_raw = email_mime_raw(
        "From: plain@example.com\r\nSubject: plain\r\nContent-Type: text/plain; charset=utf-8",
        "plain regression")

      events = [
        email_mime_event("evt-big", big_raw),
        email_mime_event("evt-gb", gb_raw),
        email_mime_event("evt-alt", alt_raw),
        email_mime_event("evt-plain", plain_raw),
      ]
      events.each { |event| gateway.bus.publish(event) }
      gateway.run
      wait_for(10.seconds) do
        events.all? { |event| gateway.store.intent_status(event.event_id) == "done" }
      end.should be_true
      gateway.shutdown
      smtp.close

      provider.seen_messages.should_not be_empty
      user_contents = provider.seen_messages.flatten.select { |message| message.role == "user" }.map(&.content)
      user_contents.any?(&.includes?("Big image body")).should be_true
      user_contents.any?(&.includes?("你好")).should be_true
      user_contents.any?(&.includes?("你好，测试")).should be_true
      user_contents.any?(&.includes?("plain regression")).should be_true
      user_contents.any?(&.includes?("sender_name=\"Alice 张\"")).should be_true
      user_contents.any?(&.includes?("subject=\"会议通知\"")).should be_true
      user_contents.any?(&.includes?("big.png")).should be_true
      user_contents.any?(&.includes?("iVBOR")).should be_false
      user_contents.any?(&.includes?("<p>Big image body</p>")).should be_false
      user_contents.any?(&.includes?("Content-Transfer-Encoding")).should be_false
    end
  end
end
