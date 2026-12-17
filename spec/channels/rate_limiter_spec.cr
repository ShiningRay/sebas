require "spec"
require "../../src/channels/common/rate_limiter"
require "../../src/channels/lark/outbound"

module Sebas
  describe "rate limiter (M1-WP6)" do
    it "allows the burst then backs off the next send (限流桶触发退避)" do
      limiter = Channels::Common::RateLimiter.new(2.0, 2) # 2/s, burst 2
      limiter.acquire("acc", "peer-a", 50.milliseconds).should be_true
      limiter.acquire("acc", "peer-a", 50.milliseconds).should be_true
      # 第 3 个令牌需等待 ~0.5s（退避排队可观测）
      start = Time.instant
      limiter.acquire("acc", "peer-a", 2.seconds).should be_true
      (Time.instant - start).should be > 200.milliseconds
    end

    it "isolates buckets per (account, target)" do
      limiter = Channels::Common::RateLimiter.new(2.0, 1)
      limiter.acquire("acc", "peer-a", 10.milliseconds).should be_true
      limiter.acquire("acc", "peer-b", 10.milliseconds).should be_true # 不同 target 独立建桶
      limiter.acquire("acc2", "peer-a", 10.milliseconds).should be_true
      limiter.acquire("acc", "peer-a", 50.milliseconds).should be_false # 同桶耗尽
    end

    it "queues during cooldown after upstream rate-limit errors (45009/429 口径)" do
      limiter = Channels::Common::RateLimiter.new(100.0, 10)
      limiter.cool_down("acc", "peer", 300.milliseconds)
      start = Time.instant
      limiter.acquire("acc", "peer", 2.seconds).should be_true
      (Time.instant - start).should be > 200.milliseconds # 冷却期间排队等待
    end

    it "gives up when the cooldown exceeds the timeout" do
      limiter = Channels::Common::RateLimiter.new(100.0, 10)
      limiter.cool_down("acc", "peer", 5.seconds)
      limiter.acquire("acc", "peer", 300.milliseconds).should be_false
    end

    it "provides channel presets" do
      Channels::Common::RateLimiter.wecom_member.rate.should eq(30 / 60.0)
      Channels::Common::RateLimiter.lark_peer.rate.should eq(5.0)
    end

    # ---- 只读桶快照（M8.8-WP2 #847，accounts.status §4.1）----

    it "snapshot returns empty buckets before any acquire (尚未建桶返回空数组)" do
      limiter = Channels::Common::RateLimiter.new(5.0, 5)
      snapshot = limiter.snapshot("acc")
      snapshot.rate.should eq(5.0)
      snapshot.burst.should eq(5)
      snapshot.buckets.should be_empty
    end

    it "snapshot reports bucket tokens per target without consuming tokens" do
      limiter = Channels::Common::RateLimiter.new(2.0, 2)
      2.times { limiter.acquire("acc", "peer-a", 10.milliseconds).should be_true } # peer-a 桶耗尽
      limiter.acquire("acc", "peer-b", 10.milliseconds).should be_true             # peer-b 剩 1

      snapshot = limiter.snapshot("acc")
      peer_a = snapshot.buckets.find(&.target.==("peer-a")) || raise "peer-a bucket missing"
      peer_a.tokens.should be_close(0.0, 0.2) # 重补按 elapsed 纯计算，耗尽桶近似 0
      peer_b = snapshot.buckets.find(&.target.==("peer-b")) || raise "peer-b bucket missing"
      peer_b.tokens.should be_close(1.0, 0.2)
      snapshot.buckets.map(&.target).sort!.should eq(["peer-a", "peer-b"])

      # 查询不消耗令牌：快照后 peer-b 的存量令牌仍在（短超时内立即取到）
      limiter.acquire("acc", "peer-b", 10.milliseconds).should be_true
      # 快照也不改变等待：peer-a 仍需等重补，短超时放弃
      limiter.acquire("acc", "peer-a", 30.milliseconds).should be_false
    end

    it "snapshot filters by account and maps cooling_until to wall clock" do
      limiter = Channels::Common::RateLimiter.new(100.0, 10)
      limiter.acquire("acc-1", "peer", 10.milliseconds)
      limiter.acquire("acc-2", "peer", 10.milliseconds)
      limiter.cool_down("acc-1", "peer", 5.seconds)

      only_acc2 = limiter.snapshot("acc-2")
      only_acc2.buckets.size.should eq(1)
      only_acc2.buckets.first.cooling_until.should be_nil

      acc1 = limiter.snapshot("acc-1")
      bucket = acc1.buckets.first
      cooling = bucket.cooling_until || raise("cooling_until missing while cooling")
      cooling.should be > Time.utc # 冷却截止映射为墙钟 UTC
    end

    it "lark window limiter snapshot reports tokens and cooling without reserving" do
      limiter = Channels::Lark::LarkRateLimiter.new(limit: 2, window: 400.milliseconds)
      limiter.snapshot("acc-a").buckets.should be_empty
      limiter.reserve("lark:acc-a:chat-1")
      limiter.reserve("lark:acc-a:chat-2")

      snapshot = limiter.snapshot("acc-a")
      snapshot.rate.should eq(2.0 / 0.4) # limit / window
      snapshot.burst.should eq(2)
      snapshot.buckets.map(&.target).sort!.should eq(["chat-1", "chat-2"])
      snapshot.buckets.all?(&.tokens.==(1.0)).should be_true # 各剩 1 个窗口名额

      limiter.reserve("lark:acc-a:chat-1") # chat-1 满 → cooling_until 给出滑出窗口时刻
      fresh = limiter.snapshot("acc-a")
      chat1 = fresh.buckets.find(&.target.==("chat-1")) || raise("chat-1 bucket missing")
      chat1.cooling_until.should_not be_nil
      chat1.tokens.should eq(0.0)
      # 查询不消耗：快照前后 reserve 的等待行为一致（窗口内第 2 次立即放行）
      limiter.reserve("lark:acc-a:chat-2").should eq(Time::Span.zero)
    end
  end
end
