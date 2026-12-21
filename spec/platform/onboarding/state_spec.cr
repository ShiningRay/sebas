# spec-external-ok: onboarding 协议固定端点 open.feishu.cn（verification_url 形状断言），零请求（#855）
require "spec"
require "../../../src/platform/onboarding/state"

alias OB = Sebas::Platform::Onboarding

private def begin_result(seconds : Int32 = 60, interval : Int32 = 5, domain : String = "open.feishu.cn")
  OB::BeginResult.new(
    verification_url: "https://open.feishu.cn/scan/abc",
    expires_in: seconds,
    interval: interval,
    domain: domain,
  )
end

private def vr_attempt(now : Int64 = 1000_i64) : OB::Attempt
  attempt = OB::Attempt.new("v1", begin_result, now)
  attempt.start_polling(now)
  attempt.apply(OB::PollOutcome.new(OB::PollStatus::VerificationRequired), now)
  attempt
end

describe Sebas::Platform::Onboarding do
  describe "Attempt 状态迁移" do
    it "begin 后停在 qr_ready，未过期前不轮询" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      attempt.phase.should eq(OB::Phase::QrReady)
      attempt.poll_due?(1000_i64).should be_true
      attempt.poll_due?(1001_i64).should be_true
      attempt.terminal?.should be_false
    end

    it "qr_ready → polling，未到下一次时刻不重复轮询" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      attempt.start_polling(1000_i64)
      attempt.phase.should eq(OB::Phase::Polling)
      attempt.apply(OB::PollOutcome.new(OB::PollStatus::Waiting), 1000_i64)
      attempt.poll_due?(1004_i64).should be_false
      attempt.poll_due?(1005_i64).should be_true
    end

    it "slow_down 按平台增量加大间隔，不退回固定 1 秒" do
      attempt = OB::Attempt.new("a1", begin_result(interval: 5), 1000_i64)
      attempt.start_polling(1000_i64)
      attempt.apply(OB::PollOutcome.new(OB::PollStatus::SlowDown, interval_delta: 5), 1000_i64)
      attempt.interval.should eq(10)
      attempt.next_poll_at.should eq(1010_i64)

      # 平台未给增量时兜底 5 秒，而不是原地硬轮询。
      attempt.apply(OB::PollOutcome.new(OB::PollStatus::SlowDown), 1010_i64)
      attempt.interval.should eq(15)
    end

    it "域切换只允许一次" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      attempt.start_polling(1000_i64)
      attempt.apply(
        OB::PollOutcome.new(OB::PollStatus::DomainSwitch, domain: "accounts.larksuite.com"), 1000_i64)
      attempt.domain.should eq("accounts.larksuite.com")
      attempt.domain_switched?.should be_true

      expect_raises(OB::InvalidTransitionError) do
        attempt.apply(
          OB::PollOutcome.new(OB::PollStatus::DomainSwitch, domain: "accounts.larksuite.com"), 1001_i64)
      end
    end

    it "域切换缺少目标域即报错，不静默留在旧域" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      attempt.start_polling(1000_i64)
      expect_raises(OB::InvalidTransitionError) do
        attempt.apply(OB::PollOutcome.new(OB::PollStatus::DomainSwitch), 1000_i64)
      end
    end

    it "authorized 后按 credential_store → config_commit → probe → done 逐步推进" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      attempt.start_polling(1000_i64)
      attempt.apply(OB::PollOutcome.new(OB::PollStatus::Authorized), 1010_i64)
      attempt.phase.should eq(OB::Phase::Authorized)

      attempt.advance(1010_i64)
      attempt.phase.should eq(OB::Phase::CredentialStore)
      attempt.advance(1011_i64)
      attempt.phase.should eq(OB::Phase::ConfigCommit)
      attempt.advance(1012_i64)
      attempt.phase.should eq(OB::Phase::Probe)
      attempt.advance(1013_i64)
      attempt.phase.should eq(OB::Phase::Done)
      attempt.terminal?.should be_true
    end

    it "未授权前不得推进落地链" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      expect_raises(OB::InvalidTransitionError) { attempt.advance(1000_i64) }
    end

    it "落地链中途失败即停，不继续写" do
      attempt = OB::Attempt.new("a1", begin_result, 1000_i64)
      attempt.start_polling(1000_i64)
      attempt.apply(OB::PollOutcome.new(OB::PollStatus::Authorized), 1010_i64)
      attempt.advance(1010_i64)
      attempt.fail!("vault 写入失败")
      attempt.phase.should eq(OB::Phase::Failed)
      attempt.detail.should eq("vault 写入失败")
      expect_raises(OB::InvalidTransitionError) { attempt.advance(1011_i64) }
    end

    it "平台返回 expired / denied 落到对应终态" do
      expired = OB::Attempt.new("a1", begin_result, 1000_i64)
      expired.start_polling(1000_i64)
      expired.apply(OB::PollOutcome.new(OB::PollStatus::Expired), 1001_i64)
      expired.phase.should eq(OB::Phase::Expired)

      denied = OB::Attempt.new("a2", begin_result, 1000_i64)
      denied.start_polling(1000_i64)
      denied.apply(OB::PollOutcome.new(OB::PollStatus::Denied), 1001_i64)
      denied.phase.should eq(OB::Phase::Denied)
    end
  end

  describe "过期与刷新" do
    it "到期前刷新换新二维码并计数" do
      attempt = OB::Attempt.new("a1", begin_result(seconds: 60), 1000_i64)
      attempt.start_polling(1000_i64)
      attempt.refresh!(begin_result(seconds: 60), 1060_i64)
      attempt.refresh_count.should eq(1)
      attempt.phase.should eq(OB::Phase::QrReady)
      attempt.expires_at.should eq(1120_i64)
    end

    it "刷新达 3 次上限后转 expired" do
      attempt = OB::Attempt.new("a1", begin_result(seconds: 10), 1000_i64)
      3.times do |i|
        now = 1011_i64 + i * 11
        attempt.refresh!(begin_result(seconds: 10), now)
      end
      attempt.refresh_count.should eq(OB::MAX_REFRESHES)
      expect_raises(OB::RefreshLimitError) do
        attempt.refresh!(begin_result(seconds: 10), 1100_i64)
      end

      attempt.expire_if_exhausted!(2000_i64).should be_true
      attempt.phase.should eq(OB::Phase::Expired)
    end

    it "未到期时不判定过期" do
      attempt = OB::Attempt.new("a1", begin_result(seconds: 60), 1000_i64)
      attempt.expire_if_exhausted!(1030_i64).should be_false
      attempt.phase.should eq(OB::Phase::QrReady)
    end

    it "已过期的二维码不得进入轮询" do
      attempt = OB::Attempt.new("a1", begin_result(seconds: 60), 1000_i64)
      expect_raises(OB::RefreshLimitError) { attempt.start_polling(1061_i64) }
    end
  end

  describe "Session 单活与 attempt 身份" do
    it "新 attempt 开始即取消旧的" do
      session = OB::Session.new
      first = session.begin_attempt(begin_result, 1000_i64)
      second = session.begin_attempt(begin_result, 1001_i64)

      first.cancelled?.should be_true
      second.phase.should eq(OB::Phase::QrReady)
      session.current.should be(second)
      session.history.size.should eq(2)
    end

    it "旧 attempt 的 poll 被拒（并发 setup 不互相吃结果）" do
      session = OB::Session.new
      first = session.begin_attempt(begin_result, 1000_i64)
      session.begin_attempt(begin_result, 1001_i64)

      expect_raises(OB::StaleAttemptError) do
        session.poll(first.id, OB::PollOutcome.new(OB::PollStatus::Authorized), 1002_i64)
      end
    end

    it "旧 attempt 的 cancel 同样被拒" do
      session = OB::Session.new
      first = session.begin_attempt(begin_result, 1000_i64)
      session.begin_attempt(begin_result, 1001_i64)

      expect_raises(OB::StaleAttemptError) { session.cancel(first.id) }
    end

    it "没有进行中的 attempt 时 poll 报错而非静默" do
      session = OB::Session.new
      expect_raises(OB::StaleAttemptError) do
        session.poll("nope", OB::PollOutcome.new(OB::PollStatus::Waiting), 1000_i64)
      end
    end

    it "cancel 幂等：重复取消状态不变且不抛错" do
      session = OB::Session.new
      attempt = session.begin_attempt(begin_result, 1000_i64)
      session.cancel(attempt.id)
      attempt.phase.should eq(OB::Phase::Cancelled)

      session.cancel(attempt.id)
      attempt.phase.should eq(OB::Phase::Cancelled)
      attempt.detail.should eq("用户取消")
    end

    it "取消后不得再推进落地链（不产生任何写入）" do
      session = OB::Session.new
      attempt = session.begin_attempt(begin_result, 1000_i64)
      session.start_polling(attempt.id, 1000_i64)
      session.poll(attempt.id, OB::PollOutcome.new(OB::PollStatus::Authorized), 1005_i64)
      session.cancel(attempt.id)
      expect_raises(OB::InvalidTransitionError) { attempt.advance(1006_i64) }
    end

    it "attempt id 每次开始都不同" do
      session = OB::Session.new
      ids = Array.new(5) { session.begin_attempt(begin_result, 1000_i64).id }
      ids.uniq.size.should eq(5)
    end
  end

  describe "非交互降级" do
    it "只有 TTY 且非 --non-interactive 才渲染二维码" do
      OB.interactive_output?(true, false).should be_true
      OB.interactive_output?(true, true).should be_false
      OB.interactive_output?(false, false).should be_false
      OB.interactive_output?(false, true).should be_false
    end

    it "非交互回执给 URL 并说明需人工扫码，不静默卡住" do
      text = OB.non_interactive_notice("https://open.feishu.cn/scan/abc", "飞书")
      text.should contain("https://open.feishu.cn/scan/abc")
      text.should contain("未渲染二维码")
      text.should contain("飞书")
    end
  end

  describe "二次验证码（M10.2-WP1 #875）" do
    it "poll 回 VerificationRequired：相位迁移、暂停自动轮询" do
      attempt = vr_attempt
      attempt.phase.should eq(OB::Phase::VerificationRequired)
      attempt.poll_due?(1005_i64).should be_false
      attempt.needs_refresh?(2000_i64).should be_false
      attempt.detail.to_s.should contain("二次验证码")
    end

    it "受理：回 polling 并复位连错计数；再次 verification_required 从零计" do
      attempt = vr_attempt
      attempt.apply_verify!(false, 1000_i64, "平台拒绝该验证码")
      attempt.verify_failures.should eq(1)
      attempt.apply_verify!(true, 1010_i64)
      attempt.phase.should eq(OB::Phase::Polling)
      attempt.verify_failures.should eq(0)
      attempt.next_poll_at.should eq(1010_i64)
      attempt.poll_due?(1010_i64).should be_true
    end

    it "错误验证码复位停留，连错达上限转 failed 且记录文案" do
      attempt = vr_attempt
      attempt.apply_verify!(false, 1000_i64, "wrong-1")
      attempt.apply_verify!(false, 1010_i64, "wrong-2")
      attempt.phase.should eq(OB::Phase::VerificationRequired)
      attempt.verify_failures.should eq(2)
      attempt.apply_verify!(false, 1020_i64, "wrong-3")
      attempt.phase.should eq(OB::Phase::Failed)
      attempt.detail.to_s.should contain("上限 3 次")
    end

    it "限速窗口：提交后窗口内 verify_rate_limited? 为真，过后为假" do
      attempt = vr_attempt
      attempt.verify_rate_limited?(1000_i64).should be_false
      attempt.apply_verify!(false, 1000_i64)
      attempt.verify_rate_limited?(1004_i64).should be_true
      attempt.verify_rate_limited?(1005_i64).should be_false
    end

    it "Session.verify：跨 attempt 提交被 StaleAttempt 拒绝" do
      session = OB::Session.new
      a = session.begin_attempt(begin_result, 1000_i64)
      session.start_polling(a.id, 1000_i64)
      session.poll(a.id, OB::PollOutcome.new(OB::PollStatus::VerificationRequired), 1000_i64)
      b = session.begin_attempt(begin_result, 1100_i64) # 新 begin 顶掉旧 attempt
      expect_raises(OB::StaleAttemptError, /verify 被拒/) do
        session.verify(a.id, true, 1200_i64)
      end
      b.id.should eq(session.current.as(OB::Attempt).id)
    end

    it "非 verification_required 相位拒绝 apply_verify（状态机守闸）" do
      attempt = OB::Attempt.new("v2", begin_result, 1000_i64)
      expect_raises(OB::InvalidTransitionError) do
        attempt.apply_verify!(true, 1000_i64)
      end
    end
  end
end
