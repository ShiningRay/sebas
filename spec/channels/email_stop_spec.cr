require "spec"
require "../../src/platform/bus"
require "../../src/platform/config/schema"
require "../../src/channels/email/imap_client"
require "../../src/channels/email/adapter"
require "../support/fake_imap_server"

# #367：adapter.stop 必须显式关闭在途 IMAP 连接。
#
# 只置 @running=false 唤不醒阻塞在 socket read 上的 receive_loop fiber：stop
# 返回后它仍持有连接继续 I/O，在下一个 spec 的网络调用处炸成
# 「Process terminated abnormally」。这里用服务端侧会话数作可观测证据。
describe Sebas::Channels::Email::EmailChannelAdapter do
  it "closes the in-flight IMAP session on stop" do
    server = FakeImapServer.new
    server.serve
    bus = Sebas::Platform::Bus::Bus.new(8)
    adapter = build_stop_adapter(server, bus)
    begin
      adapter.start
      wait_session_count(server, 1).should be_true
      adapter.stop
      wait_session_count(server, 0).should be_true
      adapter.stop # 幂等
    ensure
      bus.close
      server.close
    end
  end

  it "can start again after stop" do
    server = FakeImapServer.new
    server.serve
    bus = Sebas::Platform::Bus::Bus.new(8)
    adapter = build_stop_adapter(server, bus)
    begin
      adapter.start
      wait_session_count(server, 1).should be_true
      adapter.stop
      wait_session_count(server, 0).should be_true
      adapter.start
      wait_session_count(server, 1).should be_true
      adapter.stop
    ensure
      bus.close
      server.close
    end
  end
end

private def build_stop_adapter(server : FakeImapServer, bus : Sebas::Platform::Bus::Bus) : Sebas::Channels::Email::EmailChannelAdapter
  account = Sebas::Platform::Config::EmailAccount.from_yaml(
    "id: stop-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
  )
  Sebas::Channels::Email::EmailChannelAdapter.new(
    account, bus, idle_poll: 29.minutes,
    imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
    smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
    backoff: 50.milliseconds, enable_poll: false
  )
end

private def wait_session_count(server : FakeImapServer, expected : Int32) : Bool
  deadline = Time.instant + 4.seconds
  until Time.instant > deadline
    return true if server.session_count == expected
    sleep 20.milliseconds
  end
  false
end
