require "spec"
require "../../src/channels/email/reconnect_backoff"
require "../../src/channels/email/adapter"
require "../support/fake_imap_server"

# email IMAP 重连退避（§5.4）：5s→10s→20s→40s→60s 封顶、±20% 抖动、成功 SELECT 后重置。
module Sebas
  describe "email reconnect backoff (M8.1-WP6 退避部分)" do
    it "doubles each failure and caps at max without jitter" do
      backoff = Channels::Email::ReconnectBackoff.new(
        initial: 5.seconds, max: 60.seconds, jitter: 0.0)
      delays = Array.new(6) { backoff.next_delay }
      delays.should eq([5.seconds, 10.seconds, 20.seconds, 40.seconds, 60.seconds, 60.seconds])
      backoff.failures.should eq(6)
    end

    it "applies ±20% jitter and caps at max" do
      low = Channels::Email::ReconnectBackoff.new(
        initial: 5.seconds, max: 60.seconds, jitter: 0.2, random: -> { 0.0 })
      low_delays = Array.new(5) { low.next_delay }
      low_delays.should eq([4.seconds, 8.seconds, 16.seconds, 32.seconds, 48.seconds])

      high = Channels::Email::ReconnectBackoff.new(
        initial: 5.seconds, max: 60.seconds, jitter: 0.2, random: -> { 1.0 })
      high_delays = Array.new(5) { high.next_delay }
      high_delays.should eq([6.seconds, 12.seconds, 24.seconds, 48.seconds, 60.seconds])
    end

    it "resets to the initial delay after a successful connection" do
      backoff = Channels::Email::ReconnectBackoff.new(initial: 5.seconds, max: 60.seconds, jitter: 0.0)
      3.times { backoff.next_delay }
      backoff.reset
      backoff.failures.should eq(0)
      backoff.next_delay.should eq(5.seconds)
    end

    it "rejects invalid policy values" do
      expect_raises(ArgumentError) do
        Channels::Email::ReconnectBackoff.new(initial: 0.seconds)
      end
      expect_raises(ArgumentError) do
        Channels::Email::ReconnectBackoff.new(initial: 61.seconds, max: 60.seconds)
      end
      expect_raises(ArgumentError) do
        Channels::Email::ReconnectBackoff.new(jitter: 1.5)
      end
    end

    it "backs off exponentially on login rejection and does not leak connections" do
      # 回归：AUTHENTICATIONFAILED 曾固定 5 秒重试且不关半开连接，
      # 日志每 5 秒一条、服务端连接数逐轮累积。
      server = FakeImapServer.new
      server.reject_logins = true
      server.serve
      delays = [] of Time::Span
      # 记录适配器实际算出的退避值，但只睡极短时间让 spec 快速收敛
      sleeper = ->(delay : Time::Span) do
        delays << delay
        sleep 5.milliseconds
      end

      account = Platform::Config::EmailAccount.from_yaml(
        "id: bad-creds\nplatform: 127.0.0.1\nreceive: imap-idle\ncredentials: { user: u, password: p }"
      )
      bus = Platform::Bus::Bus.new(4)
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
        backoff: 5.seconds, max_backoff: 60.seconds, backoff_jitter: 0.0,
        sleeper: sleeper
      )
      adapter.start
      begin
        deadline = Time.instant + 5.seconds
        until delays.size >= 5 || Time.instant > deadline
          sleep 10.milliseconds
        end
        delays.first(5).should eq([5.seconds, 10.seconds, 20.seconds, 40.seconds, 60.seconds])
        # 登录被拒后若不关半开连接，服务端会看到连接逐轮累积（Gmail 15 连接上限）。
        # 允许交接瞬间的 1 条重叠（关闭与重连之间的调度窗口），但不许累积。
        server.peak_session_count.should be <= 2
        deadline = Time.instant + 1.second
        until server.session_count == 0 || Time.instant > deadline
          sleep 10.milliseconds
        end
        server.session_count.should eq(0)
        adapter.health.should eq("backoff")
      ensure
        adapter.stop
        bus.close
        server.close
      end
    end
  end
end
