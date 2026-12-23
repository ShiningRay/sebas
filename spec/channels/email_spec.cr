# spec-external-ok: 只解析/校验邮件里的图片链接与 MIME part，不发请求
require "spec"
require "../../src/channels/email/imap_client"
require "../../src/channels/email/smtp_client"
require "../../src/channels/email/adapter"
require "../support/fake_imap_server"
require "../support/fake_smtp_server"

def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

module Sebas
  describe "email channel (M0-WP4)" do
    it "markdown_to_text strips emphasis and keeps link URLs (A8)" do
      md = "# Title\n**bold** and *italic* and [link](https://x.y/a)\n![alt](https://x.y/i.png)"
      text = Channels::Common.markdown_to_text(md)
      text.should contain("Title")
      text.should contain("bold")
      text.should contain("link (https://x.y/a)")
      text.should contain("alt (https://x.y/i.png)")
      text.should_not contain("**")
    end

    it "TokenProvider caches with refresh buffer and invalidates (M1-WP3 前置语义)" do
      calls = 0
      provider = Channels::Common::CachedTokenProvider.new(refresh_buffer: 30.minutes) do
        calls += 1
        Channels::Common::Token.new("t#{calls}", Time.utc + 2.hours)
      end
      provider.token.value.should eq("t1")
      provider.token.value.should eq("t1") # 缓存命中
      calls.should eq(1)
      provider.invalidate
      provider.token.value.should eq("t2") # 失效重取
      calls.should eq(2)
    end

    it "sends IMAP commands with CRLF line endings (RFC 3501)" do
      # 回归：IO#puts 只写 "\n"，Gmail/QQ/Outlook 对 LF 命令行不响应（读超时）
      server = FakeImapServer.new
      server.add_mail("1", "alice@example.com", "hi", "body")
      server.serve
      begin
        client = Channels::Email::ImapClient.new("127.0.0.1", server.port, "u", "p", tls: false)
        client.login
        client.select
        client.logout
        client.close
        raw = server.raw_commands
        raw.should_not be_empty
        raw.each(&.should(end_with("\r\n")))
      ensure
        server.close
      end
    end

    it "logout never raises so callers can always close (回归：收尾中断泄漏连接)" do
      # 回归：logout 原只 rescue ImapError。死 socket 上的写失败是 IO::Error /
      # Socket::Error（RST、半关、对端重置），它会在 close 之前从 ensure 逃出，
      # 每次会话失败泄漏一条连接（Gmail 每账号 15 连接上限）。
      # 这里直接把底层 io 关掉制造写失败——不依赖 RST 时序，确定性复现同一类异常。
      server = FakeImapServer.new
      server.serve
      begin
        client = Channels::Email::ImapClient.new("127.0.0.1", server.port, "u", "p", tls: false)
        client.login
        client.select
        client.close # 底层 io 已关闭：后续写抛 IO::Error（非 ImapError）
        client.logout.should be_nil
      ensure
        server.close
      end
    end

    it "sends SMTP commands and DATA frames with CRLF line endings (RFC 5321)" do
      # 回归：QQ SMTP 对 LF 的 EHLO 直接 502；DATA 段也须按 CRLF 分帧
      server = FakeSmtpServer.new
      server.serve
      begin
        client = Channels::Email::SmtpClient.new("127.0.0.1", server.port, "u", "p", tls_mode: "none")
        client.send_mail("me@example.com", "you@example.com", "hi", "line1\nline2")
        client.close
        raw = server.raw_lines
        raw.should_not be_empty
        raw.each(&.should(end_with("\r\n")))
        # DATA 正文单独断言：只查命令行检不出正文用裸 LF 的回归
        # （fake 服务端读 DATA 时会统一补 CRLF，payload 本身看不出行尾）
        data = server.raw_data_lines
        data.should_not be_empty
        data.each(&.should(end_with("\r\n")))
        data.last.should eq(".\r\n")
        server.mails.first[:payload].should contain("line1\r\nline2")
      ensure
        server.close
      end
    end

    it "dot-stuffs a body line that starts with a dot" do
      server = FakeSmtpServer.new
      server.serve
      begin
        client = Channels::Email::SmtpClient.new("127.0.0.1", server.port, "u", "p", tls_mode: "none")
        client.send_mail("me@example.com", "you@example.com", "hi", ".hidden\n..double")
        client.close
        # fake 服务端按 RFC 逆点填充：往返后正文应与原文一致；
        # 客户端若漏做点填充，".hidden" 会被服务端剥成 "hidden"
        payload = server.mails.first[:payload]
        payload.should contain("\r\n.hidden\r\n")
        payload.should contain("\r\n..double\r\n")
      ensure
        server.close
      end
    end

    it "fetches messages over IMAP against the fake server" do
      server = FakeImapServer.new
      server.add_mail("1", "alice@example.com", "hi", "first body")
      server.add_mail("2", "bob@example.com", "yo", "second body")
      server.serve
      begin
        client = Channels::Email::ImapClient.new("127.0.0.1", server.port, "u", "p", tls: false)
        client.login
        client.select
        client.last_uidvalidity.should eq("1")
        mails = client.fetch_since("0")
        mails.size.should eq(2)
        mails[0].from.should eq("alice@example.com")
        mails[0].body.should eq("first body")
        mails[1].uid.should eq("2")
        client.logout
        client.close
      ensure
        server.close
      end
    end

    it "publishes inbound messages to the bus on EXISTS (收信入总线)" do
      server = FakeImapServer.new
      # 历史先入 1 封，连接建立后才到新邮件——新邮件才是要投总线的
      server.add_mail("1", "old@example.com", "old", "history should not be replayed")
      server.serve

      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(8)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none"
      )
      adapter.start
      begin
        # 等 adapter 登录并进入 IDLE 后再投递新邮件，模拟真实到达时序
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("2", "carol@example.com", "PR merged", "looks good to me")
        event = bus.receive?(5.seconds)
        msg = event.should be_a(Platform::Bus::InboundMessage)
        msg.account_id.should eq("test-mailbox")
        msg.peer.should eq("carol@example.com")
        msg.content.should eq("looks good to me")
        msg.event_id.should eq("email:test-mailbox:1:2")
        msg.source.try(&.subject).should eq("PR merged") # 来源上下文：邮件主题
        msg.source.try(&.conversation_type).should eq("p2p")
        msg.source.try(&.sender_id).should eq("carol@example.com")
        msg.conversation_target.conversation_id.should eq("carol@example.com")
        msg.conversation_target.thread_id.should be_nil
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "skips pre-existing mail on first connect (不重放历史)" do
      # 回归：last_uid 曾硬编码 "0"，332 封历史会被逐封重放进总线并触发回信
      server = FakeImapServer.new
      30.times { |i| server.add_mail((i + 1).to_s, "bulk#{i}@example.com", "old #{i}", "history #{i}") }
      server.serve

      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(64)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none"
      )
      adapter.start
      begin
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        # 新邮件到达：只应看到这一封，历史 30 封不得出现
        server.add_mail("31", "fresh@example.com", "new", "just arrived")
        event = bus.receive?(5.seconds)
        msg = event.should be_a(Platform::Bus::InboundMessage)
        msg.event_id.should eq("email:test-mailbox:1:31")
        bus.receive?(200.milliseconds).should be_nil
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "ignores mail sent by its own account (不与自己循环对话)" do
      # 回归：出站回信会以副本形式回到 INBOX，若并入站会被当新消息处理，
      # 进而再回信、再入站 —— 真机实测出现 337→338→339 的自对聊累积。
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
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true

        # 自己的回信进 INBOX（显示名 + 角括号形式），随后才是真正的外部来信
        server.add_mail("1", "Me <ME@example.com>", "Sebas", "my own reply")
        server.add_mail("2", "friend@example.com", "hi", "real inbound")
        event = bus.receive?(5.seconds)
        msg = event.should be_a(Platform::Bus::InboundMessage)
        msg.event_id.should eq("email:test-mailbox:1:2")
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "backfills mail that arrived while disconnected (断线窗口补收)" do
      # 回归：只在收到 EXISTS 时才取信，会让「断线期间到信、重连后无新信」
      # 永久漏收——IDLE 不保证重发 SELECT 已通报的状态（RFC 2177）
      server = FakeImapServer.new
      server.add_mail("1", "old@example.com", "old", "history")
      server.serve

      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(16)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
        backoff: 50.milliseconds
      )
      adapter.start
      begin
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true

        # 掐断在途连接制造重连；新邮件在断开之后才写入，重连后收不到任何 EXISTS
        server.drop_connections
        server.add_mail("2", "late@example.com", "late", "arrived while offline")
        first = bus.receive?(8.seconds)
        msg = first.should be_a(Platform::Bus::InboundMessage)
        msg.event_id.should eq("email:test-mailbox:1:2")
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "rebuilds the cursor when uidvalidity changes (换命名空间不沿用旧游标)" do
      # 回归：UID 只在同一 UIDVALIDITY 下可比（RFC 3501 §2.3.1.1）。服务端换
      # 命名空间后 UID 从头编号，沿用旧游标会把新邮件全部过滤掉。
      server = FakeImapServer.new
      server.add_mail("100", "old@example.com", "old", "history in namespace 1")
      server.serve

      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(16)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
        backoff: 50.milliseconds
      )
      adapter.start
      begin
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true

        # 换命名空间（UIDVALIDITY 2）：新空间 UID 从头编号，旧空间的 100 已不存在。
        # 若沿用旧游标 100，之后的 UID 6 永远小于游标而被过滤；修好后基线重置为
        # UIDNEXT - 1 = 2，于是 UID 3 能投出来。
        server.reset_namespace("2")
        server.add_mail("2", "ns2-old@example.com", "ns2", "ns2 history")
        server.drop_connections
        wait_for(3.seconds) { server.seen_commands.count(&.includes?("SELECT")) >= 2 }.should be_true
        server.add_mail("3", "ns2-new@example.com", "ns2 new", "arrived after reconnect")
        event = bus.receive?(8.seconds)
        msg = event.should be_a(Platform::Bus::InboundMessage)
        msg.event_id.should eq("email:test-mailbox:2:3")
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "avoids event_id collision when uidvalidity changes (换命名空间 UID 复用不撞主键)" do
      # 回归：event_id 只由「账号 + UID」组成时，换 UIDVALIDITY 后 UID 复用会撞
      # intents.id / session_inputs.event_id 主键，新邮件被当重复投递静默丢弃。
      server = FakeImapServer.new
      server.add_mail("1", "ns1@example.com", "ns1", "namespace 1 mail")
      server.serve

      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(16)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
        backoff: 50.milliseconds
      )
      adapter.start
      begin
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("2", "ns1@example.com", "ns1 second", "uid 2 in namespace 1")
        first = bus.receive?(5.seconds)

        # 换命名空间后复用 UID 2：event_id 必须与上面那条不同
        server.reset_namespace("2")
        server.add_mail("1", "ns2@example.com", "ns2", "ns2 history")
        server.drop_connections
        wait_for(3.seconds) { server.seen_commands.count(&.includes?("SELECT")) >= 2 }.should be_true
        server.add_mail("2", "ns2@example.com", "ns2 reused", "uid 2 reused in namespace 2")
        second = bus.receive?(8.seconds)
        a = first.should be_a(Platform::Bus::InboundMessage)
        b = second.should be_a(Platform::Bus::InboundMessage)
        a.event_id.should eq("email:test-mailbox:1:2")
        b.event_id.should eq("email:test-mailbox:2:2")
        a.event_id.should_not eq(b.event_id)
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "does not replay history when SELECT omits UIDNEXT (缺 UIDNEXT 不退回 UID 0)" do
      # 回归：UIDNEXT 缺失时基线为 nil，若退回 UID 0 会发 UID SEARCH UID 0:*，
      # 把整个历史当新邮件重放。正确行为是本次会话不投递。
      server = FakeImapServer.new
      server.send_uidnext = false
      5.times { |i| server.add_mail((i + 1).to_s, "hist#{i}@example.com", "old #{i}", "history #{i}") }
      server.serve

      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(16)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
        backoff: 50.milliseconds
      )
      adapter.start
      begin
        wait_for(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("6", "new@example.com", "new", "arrived later")
        # 不得发出 UID SEARCH UID 0:*（那会把历史捞出来），也不得投递任何事件
        server.seen_commands.none?(&.includes?("UID SEARCH UID 0:*")).should be_true
        bus.receive?(200.milliseconds).should be_nil
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end

    it "delivers outbound mail through SMTP (发信出站投递)" do
      server = FakeSmtpServer.new
      server.serve
      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\nsmtp: { port: 0, tls: none }\ncredentials: { user: me@example.com, password: p }"
      )
      bus = Platform::Bus::Bus.new(4)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, imap_host: "127.0.0.1", imap_port: 1, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: server.port, smtp_tls: "none"
      )
      result = adapter.send("friend@example.com", "**hi** there", idempotency_key: "send:acc1:m1")
      result.ok?.should be_true
      wait_for { server.mails.size == 1 }.should be_true
      mail = server.mails.first
      mail[:from].should eq("me@example.com")
      mail[:to].should eq("friend@example.com")
      mail[:payload].should contain("Subject: Sebas")
      mail[:payload].should contain("hi there") # markdown 转纯文本
      mail[:payload].should_not contain("**")
      bus.close
      server.close
    end

    it "reports failed outbound sends as values" do
      account = Platform::Config::EmailAccount.from_yaml(
        "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\nsmtp: { port: 0, tls: none }\ncredentials: { user: me@example.com, password: p }"
      )
      bus = Platform::Bus::Bus.new(4)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, imap_host: "127.0.0.1", imap_port: 1, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none" # 端口 1 无服务 → 连接失败
      )
      result = adapter.send("x@example.com", "hello")
      result.ok?.should be_false
      result.error.should_not be_nil
      bus.close
    end
  end
end
