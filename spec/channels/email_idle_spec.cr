require "spec"
require "../../src/platform/bus"
require "../../src/platform/config/schema"
require "../../src/channels/email/imap_client"
require "../../src/channels/email/smtp_client"
require "../../src/channels/email/adapter"
require "../support/fake_imap_server"

# M8.1-WP6（#239）：IMAP IDLE 的 deadline / 收尾期限 / 假活判定 / 兜底轮询。
# 契约见 docs/design/spec/05-multi-account.md §5.4 差距表第 1–4 项。
describe "email IMAP IDLE robustness (M8.1-WP6)" do
  it "exits each IDLE window within the configured poll span and re-issues IDLE" do
    # 差距表第 1 项：整体 deadline 由 idle_poll 决定，静默连接不得把窗口拖到
    # 30 分钟（旧实现 read_timeout = idle_poll + 1min 实际按后者收尾）。
    server = FakeImapServer.new
    server.serve
    account = idle_account
    bus = Sebas::Platform::Bus::Bus.new(8)
    adapter = idle_adapter(account, bus, server, idle_poll: 800.milliseconds,
      idle_finish_timeout: 150.milliseconds, enable_poll: false)
    adapter.start
    begin
      wait_until(5.seconds) { server.seen_commands.count(&.includes?("IDLE")) >= 3 }.should be_true
      # 同一连接内重发：不应靠重连来结束窗口
      server.seen_commands.count(&.includes?("LOGIN")).should eq(1)
    ensure
      adapter.stop
      bus.close
      server.close
    end
  end

  it "reconnects instead of re-idling when DONE gets no tagged response" do
    # 差距表第 2 项：收尾期限到点必须重连；旧实现 abort_idle 静默吞异常后
    # 仍在原连接重发 IDLE。
    server = FakeImapServer.new
    server.ignore_done = true
    server.serve
    account = idle_account
    bus = Sebas::Platform::Bus::Bus.new(8)
    adapter = idle_adapter(account, bus, server, idle_poll: 900.milliseconds,
      idle_finish_timeout: 150.milliseconds, enable_poll: false)
    adapter.start
    begin
      wait_until(4.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
      # 造一个 EXISTS 让客户端进入收尾路径（否则窗口自然到点）
      server.add_mail("2", "new@example.com", "ping", "hi")
      wait_until(5.seconds) { server.seen_commands.count(&.includes?("LOGIN")) >= 2 }.should be_true
    ensure
      adapter.stop
      bus.close
      server.close
    end
  end

  it "treats a fully silent IDLE window as fake-alive and reconnects" do
    # 差距表第 3 项：TCP 通、协议装死（Gmail 已知形态）→ 主动断开重连，
    # 不等 TCP 层超时。
    server = FakeImapServer.new
    server.mangle_idle = true
    server.serve
    account = idle_account
    bus = Sebas::Platform::Bus::Bus.new(8)
    adapter = idle_adapter(account, bus, server, idle_poll: 600.milliseconds,
      idle_finish_timeout: 150.milliseconds, enable_poll: false)
    adapter.start
    begin
      wait_until(5.seconds) { server.seen_commands.count(&.includes?("LOGIN")) >= 2 }.should be_true
    ensure
      adapter.stop
      bus.close
      server.close
    end
  end

  it "polls with a short connection and delivers once when IDLE is silent" do
    # 差距表第 4 项：IDLE 静默失效时，watchdog 用短连接比对 UIDNEXT 并补收，
    # 且同一封只入总线一次（游标由互斥锁保护）。
    server = FakeImapServer.new
    server.mangle_idle = true
    server.serve
    account = idle_account
    bus = Sebas::Platform::Bus::Bus.new(8)
    adapter = idle_adapter(account, bus, server, idle_poll: 2.seconds,
      idle_finish_timeout: 150.milliseconds, enable_poll: true,
      poll_interval: 250.milliseconds)
    adapter.start
    begin
      wait_until(4.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
      server.add_mail("2", "poll@example.com", "polled", "arrived while idle was silent")
      event = bus.receive?(4.seconds)
      msg = event.should be_a(Sebas::Platform::Bus::InboundMessage)
      msg.event_id.should eq("email:poll-mailbox:1:2")
      # 不重复：轮询与 IDLE 两路都在跑，同一封只能投一次
      bus.receive?(700.milliseconds).should be_nil
    ensure
      adapter.stop
      bus.close
      server.close
    end
  end
end

private def wait_until(seconds : Time::Span, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  false
end

private def idle_account : Sebas::Platform::Config::EmailAccount
  Sebas::Platform::Config::EmailAccount.from_yaml(
    "id: poll-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
  )
end

private def idle_adapter(account : Sebas::Platform::Config::EmailAccount, bus : Sebas::Platform::Bus::Bus,
                         server : FakeImapServer, idle_poll : Time::Span,
                         idle_finish_timeout : Time::Span, enable_poll : Bool,
                         poll_interval : Time::Span = 5.minutes) : Sebas::Channels::Email::EmailChannelAdapter
  Sebas::Channels::Email::EmailChannelAdapter.new(
    account, bus, idle_poll: idle_poll,
    imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
    smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
    backoff: 50.milliseconds,
    idle_finish_timeout: idle_finish_timeout,
    poll_interval: poll_interval,
    enable_poll: enable_poll
  )
end
