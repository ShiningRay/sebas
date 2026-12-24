# spec-external-ok: 仅连接本机 FakeImapServer，不访问外部网络
require "spec"
require "../../src/channels/email/imap_client"
require "../../src/channels/email/adapter"
require "../../src/platform/bus/bus"
require "../support/fake_imap_server"

private def wait_for_email_mime(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

module Sebas
  describe "email adapter MIME 接线（M12.3-WP1 #1038，E4/E6）" do
    it "ImapClient#parse_message 返回 ParsedMail（解码后的正文/主题/显示名，不返回 MailSummary）" do
      raw = "From: =?UTF-8?Q?Alice_=E5=BC=A0?= <alice@example.com>\r\n" \
            "Subject: =?UTF-8?B?5Lya6K6u6YCa55+l?=\r\n" \
            "MIME-Version: 1.0\r\n" \
            "Content-Type: multipart/alternative; boundary=\"b\"\r\n\r\n" \
            "--b\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" \
            "5L2g5aW977yM5rWL6K+V\r\n" \
            "--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<p>HTML</p>\r\n--b--\r\n"
      client = Channels::Email::ImapClient.allocate
      parsed = client.parse_message(raw, "42")
      parsed.from.should eq("alice@example.com")
      parsed.from_display.should eq("Alice 张")
      parsed.subject.should eq("会议通知")
      parsed.text.should eq("你好，测试")
      parsed.attachments.should be_empty
    end

    it "Gateway 适配器经解析器发布可读正文与 sender_name（纯文本回归 + RFC2047 主题）" do
      server = FakeImapServer.new
      server.serve
      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\n" \
        "credentials: { user: me@example.com, password: p }"
      )
      bus = Platform::Bus::Bus.new(8)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none"
      )
      adapter.start
      begin
        wait_for_email_mime(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("1", "Alice <alice@example.com>", "=?UTF-8?B?5Lya6K6u6YCa55+l?=", "你好，测试")
        event = bus.receive?(5.seconds)
        msg = event.should be_a(Platform::Bus::InboundMessage)
        msg.content.should eq("你好，测试")
        msg.peer.should eq("alice@example.com")
        source = msg.source.should_not be_nil
        source.conversation_type.should eq("p2p")
        source.sender_id.should eq("alice@example.com")
        source.thread_id.should be_nil
        source.subject.should eq("会议通知")
        source.sender_name.should eq("Alice")
        msg.event_id.should eq("email:test-mailbox:1:1")
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end
  end
end
