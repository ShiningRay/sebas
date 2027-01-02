require "spec"
require "file_utils"
require "../../../src/platform/update/auto_policy"
require "../../../src/platform/update/auto_updater"
require "../../../src/platform/update/state_store"

WP4_POLICY = ::Sebas::Platform::Update::AutoPolicy
WP4_UPD    = ::Sebas::Platform::Update::AutoUpdater
WP4_CFG    = ::Sebas::Platform::Config::UpdateConfig
WP4_WIN    = ::Sebas::Platform::Config::UpdateMaintenanceWindow
WP4_STORE  = ::Sebas::Platform::Update::StateStore
WP4_ERR    = ::Sebas::Platform::Update::UpdateError

class WP4FakeChecker < ::Sebas::Platform::Update::Checker
  def initialize(@result : ::Sebas::Platform::Update::Checker::Outcome | Exception)
    super()
  end

  def check(current_version : String, channel : String = "stable") : ::Sebas::Platform::Update::Checker::Outcome
    result = @result
    raise result if result.is_a?(Exception)
    result
  end
end

def wp4_cfg(auto_apply : Bool = true, allow_major : Bool = false, allow_prerelease : Bool = false,
            window : ::Sebas::Platform::Config::UpdateMaintenanceWindow? = nil) : ::Sebas::Platform::Config::UpdateConfig
  WP4_CFG.new(auto_apply: auto_apply, allow_major: allow_major,
    allow_prerelease: allow_prerelease, maintenance_window: window)
end

def wp4_root(current : String = "0.10.0") : Path
  root = Path[Dir.tempdir, "sebas-wp4-auto", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "updates")
  WP4_STORE.write_current(root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: current,
    platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: 26,
    confirmed_at: "2027-01-02T00:00:00Z"))
  root
end

module Sebas
  module Platform
    module Update
      describe "auto update policy (M13-WP4 #1144, §9 / E15)" do
        it "defaults to auto_apply disabled; nil config rejects" do
          decision = WP4_POLICY.evaluate(nil, "0.10.0", "0.11.0", "stable", true)
          decision.allowed.should be_false
          decision.reason.should eq("auto_apply_disabled")
          d2 = WP4_POLICY.evaluate(wp4_cfg(auto_apply: false), "0.10.0", "0.11.0", "stable", true)
          d2.allowed.should be_false
          d2.reason.should eq("auto_apply_disabled")
        end

        it "allows only when stable, newer, non-major, non-prerelease, idle and inside window" do
          decision = WP4_POLICY.evaluate(wp4_cfg, "0.10.0", "0.11.0", "stable", true)
          decision.allowed.should be_true
          decision.reason.should be_nil
        end

        it "rejects channel not stable, not newer, busy" do
          WP4_POLICY.evaluate(wp4_cfg, "0.10.0", "0.11.0", "beta", true).reason.should eq("channel_not_stable")
          WP4_POLICY.evaluate(wp4_cfg, "0.11.0", "0.11.0", "stable", true).reason.should eq("not_newer")
          WP4_POLICY.evaluate(wp4_cfg, "0.10.0", "0.9.0", "stable", true).reason.should eq("not_newer")
          WP4_POLICY.evaluate(wp4_cfg, "0.10.0", "0.11.0", "stable", false).reason.should eq("busy")
        end

        it "gates prerelease and major behind explicit switches" do
          pre = WP4_POLICY.evaluate(wp4_cfg, "0.10.0", "0.11.0-rc1", "stable", true)
          pre.allowed.should be_false
          pre.reason.should eq("prerelease_not_allowed")
          WP4_POLICY.evaluate(wp4_cfg(allow_prerelease: true), "0.10.0", "0.11.0-rc1", "stable", true)
            .allowed.should be_true

          major = WP4_POLICY.evaluate(wp4_cfg, "0.10.0", "1.0.0", "stable", true)
          major.allowed.should be_false
          major.reason.should eq("major_not_allowed")
          WP4_POLICY.evaluate(wp4_cfg(allow_major: true), "0.10.0", "1.0.0", "stable", true)
            .allowed.should be_true
        end

        it "maintenance window: inside/outside, overnight wrap, equal start/end all-day" do
          day = Time.utc(2027, 1, 2, 3, 0, 0)
          inside = wp4_cfg(window: WP4_WIN.new("02:00", "04:00"))
          WP4_POLICY.evaluate(inside, "0.10.0", "0.11.0", "stable", true, day).allowed.should be_true
          outside_day = Time.utc(2027, 1, 2, 5, 0, 0)
          d = WP4_POLICY.evaluate(inside, "0.10.0", "0.11.0", "stable", true, outside_day)
          d.allowed.should be_false
          d.reason.should eq("outside_maintenance_window")

          overnight = wp4_cfg(window: WP4_WIN.new("23:00", "01:00"))
          WP4_POLICY.evaluate(overnight, "0.10.0", "0.11.0", "stable", true, Time.utc(2027, 1, 2, 23, 30, 0)).allowed.should be_true
          WP4_POLICY.evaluate(overnight, "0.10.0", "0.11.0", "stable", true, Time.utc(2027, 1, 2, 0, 30, 0)).allowed.should be_true
          WP4_POLICY.evaluate(overnight, "0.10.0", "0.11.0", "stable", true, Time.utc(2027, 1, 2, 12, 0, 0)).allowed.should be_false

          all_day = wp4_cfg(window: WP4_WIN.new("00:00", "00:00"))
          WP4_POLICY.evaluate(all_day, "0.10.0", "0.11.0", "stable", true, Time.utc(2027, 1, 2, 12, 0, 0)).allowed.should be_true
        end

        it "maintenance window uses local wall-clock time (fixed-offset zone)" do
          zone = Time::Location.fixed(8 * 3600)
          inside = Time.local(2027, 1, 2, 3, 0, 0, location: zone)
          outside = Time.local(2027, 1, 2, 5, 0, 0, location: zone)
          cfg = wp4_cfg(window: WP4_WIN.new("02:00", "04:00"))
          WP4_POLICY.evaluate(cfg, "0.10.0", "0.11.0", "stable", true, inside).allowed.should be_true
          WP4_POLICY.evaluate(cfg, "0.10.0", "0.11.0", "stable", true, outside).allowed.should be_false
        end

        it "AutoUpdater writes last_check and applies only when all gates pass" do
          root = wp4_root("0.10.0")
          begin
            now = -> { Time.utc(2027, 1, 2, 12, 0, 0) }
            outcome = Checker::Outcome.new("0.10.0", "0.11.0", "stable", true)
            checker = WP4FakeChecker.new(outcome)

            applied = [] of {Bool, Bool}
            updater_off = WP4_UPD.new(root, wp4_cfg(auto_apply: false), checker,
              -> { true }, ->(maj : Bool, pre : Bool) { applied << {maj, pre}; nil }, now)
            updater_off.check_once.should eq(::Sebas::Platform::Update::AutoUpdater::Result::Skipped)
            applied.should be_empty
            last = WP4_STORE.read_last_check(root).should_not be_nil
            last.latest_version.should eq("0.11.0")
            last.available?.should be_true
            last.channel.should eq("stable")

            updater_on = WP4_UPD.new(root, wp4_cfg(auto_apply: true, allow_major: true), checker,
              -> { true }, ->(maj : Bool, pre : Bool) { applied << {maj, pre}; nil }, now)
            updater_on.check_once.should eq(::Sebas::Platform::Update::AutoUpdater::Result::Applied)
            applied.should eq([{true, false}])

            busy = WP4_UPD.new(root, wp4_cfg(auto_apply: true), checker,
              -> { false }, ->(maj : Bool, pre : Bool) { applied << {maj, pre}; nil }, now)
            busy.check_once.should eq(::Sebas::Platform::Update::AutoUpdater::Result::Skipped)
            applied.size.should eq(1)
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "AutoUpdater: up-to-date and checker failure paths do not apply" do
          root = wp4_root("0.10.0")
          begin
            calls = 0
            apply = ->(_maj : Bool, _pre : Bool) { calls += 1; nil }
            up = WP4FakeChecker.new(Checker::Outcome.new("0.10.0", "0.10.0", "stable", false))
            WP4_UPD.new(root, wp4_cfg, up, -> { true }, apply).check_once.should eq(::Sebas::Platform::Update::AutoUpdater::Result::UpToDate)
            calls.should eq(0)

            bad = WP4FakeChecker.new(UpdateError.new("bad_signature", "tampered"))
            WP4_UPD.new(root, wp4_cfg, bad, -> { true }, apply).check_once.should eq(::Sebas::Platform::Update::AutoUpdater::Result::Failed)
            calls.should eq(0)
            # 失败不改写 last_check（仍是 UpToDate 那次的结果）
            last = WP4_STORE.read_last_check(root).should_not be_nil
            last.latest_version.should eq("0.10.0")
            last.available?.should be_false

            WP4_UPD.new(nil, wp4_cfg, up, -> { true }, apply).check_once.should eq(::Sebas::Platform::Update::AutoUpdater::Result::Noop)
          ensure
            FileUtils.rm_rf(root)
          end
        end
      end
    end
  end
end
