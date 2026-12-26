# spec-external-ok: 纯状态机假时钟用例，无外部网络/磁盘
require "spec"
require "json"
require "../../src/orchestration/notices/notices"
require "../../src/platform/bus/bus"

WP4_MERGER_T0 = Time.utc(2026, 12, 26, 1, 0, 0)

private def health_event(kind : String, previous : String? = nil,
                         channel : String = "email", account : String = "acc-1") : Sebas::Platform::Bus::AccountEvent
  Sebas::Platform::Bus::AccountEvent.new("evt-#{kind}-#{account}", channel, account, kind, previous)
end

module Sebas
  describe "健康合并器 HealthMerger（M12.6-WP4 #1068 E11/E12）" do
    it "只收 health.* 的 CONNECT_OK/CONNECT_FAILED，中间态与非 health 事件忽略" do
      merger = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      ignored = [
        "disconnected", "connected", "account.online", "health.backoff",
        "health.starting", "health.connecting", "health.parked", "health.", "health.bogus",
      ]
      ignored.each do |kind|
        merger.observe(health_event(kind), WP4_MERGER_T0).should be_false
      end
      merger.pending_count.should eq(0)
      merger.flush_due(WP4_MERGER_T0 + 1000.milliseconds).should be_empty

      ok_statuses = Orchestration::Notices::HealthMerger::CONNECT_OK
      failed_statuses = Orchestration::Notices::HealthMerger::CONNECT_FAILED
      ok_statuses.each do |status|
        merger.observe(health_event("health.#{status}", account: "ok-#{status}"), WP4_MERGER_T0).should be_true
      end
      failed_statuses.each do |status|
        merger.observe(health_event("health.#{status}", account: "fail-#{status}"), WP4_MERGER_T0).should be_true
      end
      windows = merger.flush_due(WP4_MERGER_T0 + 1000.milliseconds)
      windows.size.should eq(ok_statuses.size + failed_statuses.size)
      ok_ids = windows.select(&.account_id.starts_with?("ok-"))
      fail_ids = windows.select(&.account_id.starts_with?("fail-"))
      ok_ids.each(&.severity.should(eq("info")))
      fail_ids.each(&.severity.should(eq("warning")))
    end

    it "窗口内多条转换合并为一条广播（首条 previous/末条状态/transitions/末条时间），中间态不计数" do
      merger = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      merger.observe(health_event("health.online"), WP4_MERGER_T0).should be_true
      merger.observe(health_event("health.backoff", previous: "online"), WP4_MERGER_T0 + 100.milliseconds).should be_false
      merger.observe(health_event("health.offline", previous: "online"), WP4_MERGER_T0 + 300.milliseconds).should be_true
      merger.observe(health_event("health.starting", previous: "offline"), WP4_MERGER_T0 + 400.milliseconds).should be_false
      merger.observe(health_event("health.online", previous: "offline"), WP4_MERGER_T0 + 700.milliseconds).should be_true

      merger.flush_due(WP4_MERGER_T0 + 999.milliseconds).should be_empty
      windows = merger.flush_due(WP4_MERGER_T0 + 1000.milliseconds)
      windows.size.should eq(1)
      window = windows.first
      window.channel_type.should eq("email")
      window.account_id.should eq("acc-1")
      window.old_health.should eq("unknown")
      window.new_health.should eq("online")
      window.transitions.should eq(3)
      window.started_at.should eq(WP4_MERGER_T0)
      window.deadline_at.should eq(WP4_MERGER_T0 + 1000.milliseconds)
      window.last_time.should eq(WP4_MERGER_T0 + 700.milliseconds)
      window.time.should eq(WP4_MERGER_T0 + 700.milliseconds)
      window.severity.should eq("info")
      window.kind.should eq("account.health")
      window.source.should eq("account.health")
      window.title.should be_nil
      merger.flush_due(WP4_MERGER_T0 + 5000.milliseconds).should be_empty
      merger.pending_count.should eq(0)

      json = JSON.parse(window.body)
      json["channel"].as_s.should eq("email")
      json["account_id"].as_s.should eq("acc-1")
      json["old"].as_s.should eq("unknown")
      json["new"].as_s.should eq("online")
      json["old_health"].as_s.should eq("unknown")
      json["new_health"].as_s.should eq("online")
      json["transitions"].as_i.should eq(3)
      json["time"].as_s.should eq((WP4_MERGER_T0 + 700.milliseconds).to_rfc3339)
      window.body.should_not contain("token")
      window.body.should_not contain("secret")
      window.body.should_not contain("password")
      window.body.should_not contain("api_key")
    end

    it "末状态决定 severity：CONNECT_OK→info，CONNECT_FAILED→warning；首条 previous 可显式传入并归一化" do
      merger = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      merger.observe(health_event("health.offline", previous: "online"), WP4_MERGER_T0).should be_true
      merger.observe(health_event("health.online", previous: "health.offline"), WP4_MERGER_T0 + 200.milliseconds).should be_true
      window = merger.flush_due(WP4_MERGER_T0 + 1000.milliseconds).first
      window.old_health.should eq("online")
      window.new_health.should eq("online")
      window.transitions.should eq(2)
      window.severity.should eq("info")

      other = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      other.observe(health_event("health.online", previous: "health.degraded"), WP4_MERGER_T0).should be_true
      other.observe(health_event("health.kicked", previous: "online"), WP4_MERGER_T0 + 100.milliseconds).should be_true
      failed = other.flush_due(WP4_MERGER_T0 + 1000.milliseconds).first
      failed.old_health.should eq("degraded")
      failed.new_health.should eq("kicked")
      failed.severity.should eq("warning")
      JSON.parse(failed.body)["new"].as_s.should eq("kicked")
    end

    it "key 隔离：不同 channel/account 各自成窗；broadcast_id 对同 key+窗口确定性且合法" do
      merger = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      merger.observe(health_event("health.online", channel: "email", account: "main"), WP4_MERGER_T0)
      merger.observe(health_event("health.offline", channel: "lark", account: "main"), WP4_MERGER_T0 + 100.milliseconds)
      merger.observe(health_event("health.online", channel: "email", account: "other"), WP4_MERGER_T0 + 200.milliseconds)

      replayed = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      replayed.observe(health_event("health.online", channel: "email", account: "main"), WP4_MERGER_T0)
      replayed.observe(health_event("health.offline", channel: "lark", account: "main"), WP4_MERGER_T0 + 100.milliseconds)
      replayed.observe(health_event("health.online", channel: "email", account: "other"), WP4_MERGER_T0 + 200.milliseconds)

      first = merger.flush_due(WP4_MERGER_T0 + 1200.milliseconds)
      second = replayed.flush_due(WP4_MERGER_T0 + 1200.milliseconds)
      first.size.should eq(3)
      second.size.should eq(3)
      first.map(&.broadcast_id).should eq(second.map(&.broadcast_id))
      ids = first.map(&.broadcast_id)
      ids.uniq!
      ids.size.should eq(3)
      first.each do |window|
        Orchestration::Notices::Validation.valid_broadcast_id?(window.broadcast_id).should be_true
        window.broadcast_id.should start_with("bcast:health:")
      end
      first.map(&.account_id).sort!.should eq(["main", "main", "other"])
    end

    it "冷却：距上次同 key 发射不足 source_cooldown_ms 顺延；不同 key 互不阻塞" do
      merger = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 3000)
      merger.observe(health_event("health.online", account: "a"), WP4_MERGER_T0)
      first = merger.flush_due(WP4_MERGER_T0 + 1000.milliseconds)
      first.size.should eq(1)
      first.first.account_id.should eq("a")

      merger.observe(health_event("health.offline", account: "a"), WP4_MERGER_T0 + 2000.milliseconds)
      merger.observe(health_event("health.online", account: "b"), WP4_MERGER_T0 + 2000.milliseconds)
      held = merger.flush_due(WP4_MERGER_T0 + 3000.milliseconds)
      held.size.should eq(1)
      held.first.account_id.should eq("b")
      held.first.severity.should eq("info")
      merger.ready_count.should eq(1)

      merger.flush_due(WP4_MERGER_T0 + 3999.milliseconds).should be_empty
      released = merger.flush_due(WP4_MERGER_T0 + 4000.milliseconds)
      released.size.should eq(1)
      released.first.account_id.should eq("a")
      released.first.severity.should eq("warning")
      released.first.last_time.should eq(WP4_MERGER_T0 + 2000.milliseconds)
      merger.pending_count.should eq(0)
    end

    it "同窗口重放幂等：相同 key+窗口确定性 id 与内容；过期后新事件开新窗" do
      merger = Orchestration::Notices::HealthMerger.new(window_ms: 1000, cooldown_ms: 0)
      merger.observe(health_event("health.online"), WP4_MERGER_T0)
      first = merger.flush_due(WP4_MERGER_T0 + 1000.milliseconds).first
      merger.observe(health_event("health.offline", previous: "online"), WP4_MERGER_T0 + 1000.milliseconds)
      merger.observe(health_event("health.online", previous: "offline"), WP4_MERGER_T0 + 1200.milliseconds)
      second = merger.flush_due(WP4_MERGER_T0 + 2000.milliseconds).first
      first.broadcast_id.should_not eq(second.broadcast_id)
      second.started_at.should eq(WP4_MERGER_T0 + 1000.milliseconds)
      second.transitions.should eq(2)
      second.last_time.should eq(WP4_MERGER_T0 + 1200.milliseconds)
      second.old_health.should eq("online")
    end

    it "可注入时钟 + 热更新窗口/冷却：已有窗口保持旧 deadline，下一窗口用新值，冷却按当前配置" do
      fake_now = WP4_MERGER_T0
      merger = Orchestration::Notices::HealthMerger.new(
        window_ms: 1000, cooldown_ms: 0, clock: -> { fake_now }
      )
      merger.observe(health_event("health.online")).should be_true
      merger.window_ms = 5000
      merger.health_window_ms.should eq(5000)
      fake_now = WP4_MERGER_T0 + 300.milliseconds
      merger.observe(health_event("health.offline", previous: "online")).should be_true
      fake_now = WP4_MERGER_T0 + 1000.milliseconds
      old_window = merger.flush_due.first
      old_window.deadline_at.should eq(WP4_MERGER_T0 + 1000.milliseconds)
      old_window.transitions.should eq(2)

      merger.observe(health_event("health.online", previous: "offline"), WP4_MERGER_T0 + 1100.milliseconds)
      merger.cooldown_ms = 5000
      merger.source_cooldown_ms.should eq(5000)
      fake_now = WP4_MERGER_T0 + 1200.milliseconds
      merger.flush_due.should be_empty
      fake_now = WP4_MERGER_T0 + 6099.milliseconds
      merger.flush_due.should be_empty
      fake_now = WP4_MERGER_T0 + 6100.milliseconds
      next_window = merger.flush_due.first
      next_window.started_at.should eq(WP4_MERGER_T0 + 1100.milliseconds)
      next_window.deadline_at.should eq(WP4_MERGER_T0 + 6100.milliseconds)

      merger.cooldown_ms = 10_000
      merger.observe(health_event("health.offline", previous: "online"), WP4_MERGER_T0 + 7000.milliseconds)
      fake_now = WP4_MERGER_T0 + 12000.milliseconds
      merger.flush_due.should be_empty
      merger.cooldown_ms = 0
      released = merger.flush_due
      released.size.should eq(1)
      released.first.account_id.should eq("acc-1")
    end
  end
end
