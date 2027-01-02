require "spec"
require "file_utils"
require "../../../src/platform/update/supervisor_state"
require "../../../src/platform/update/supervisor_contract"

WP3S_STATE = ::Sebas::Platform::Update::SupervisorState
WP3S_UPD   = ::Sebas::Platform::Update
WP3S_STORE = ::Sebas::Platform::Update::StateStore

def wp3s_root(current_version : String = "0.10.0", db_schema : Int32 = 26) : Path
  root = Path[Dir.tempdir, "sebas-wp3-state", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "updates")
  WP3S_STORE.write_current(root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: current_version,
    platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: db_schema,
    confirmed_at: "2027-01-02T00:00:00Z"))
  root
end

def wp3s_pending(root : Path, phase : String = "staged", attempts : Int32 = 0,
                 max_attempts : Int32 = 2, target : String = "0.11.0",
                 rollback_ok_to : Array(Int32) = [] of Int32) : Nil
  WP3S_STORE.write_pending(root, ::Sebas::Platform::Update::StateStore::PendingState.new(
    schema_version: 1, attempt_id: "att-1", target_version: target, target_platform: "linux_x86_64",
    manifest_sha256: "m" * 64, asset_sha256: "a" * 64, db_target_schema: 26,
    db_rollback_ok_to: rollback_ok_to, phase: phase, attempts: attempts,
    max_attempts: max_attempts, error: nil, updated_at: "2027-01-02T00:00:00Z"))
end

module Sebas
  module Platform
    module Update
      describe "supervisor contract & state (M13-WP3 #1143, E6–E14)" do
        it "parses whitelisted supervisor args; rejects unknown/missing/conflicting args" do
          SupervisorContract.parse_args(["--config", "/etc/sebas.yaml", "-c", "x.yaml",
                                         "--env-file", ".env"]).should eq(["--config", "/etc/sebas.yaml", "-c", "x.yaml", "--env-file", ".env"])
          SupervisorContract.parse_args(["--no-env-file"]).should eq(["--no-env-file"])
          SupervisorContract.parse_args([] of String).should eq([] of String)
          [["--bogus"], ["--config"], ["--env-file"], ["-c"], ["gateway"],
           ["--config", "--env-file"], ["--env-file", "a", "--no-env-file"]].each do |bad|
            expect_raises(UpdateError, "unsupported_arguments") do
              SupervisorContract.parse_args(bad)
            end
          end
        end

        it "writes launch.json with absolute cwd and whitelisted args; rejects relative cwd" do
          root = wp3s_root
          begin
            abs_cwd = Path[Dir.tempdir].expand.to_s
            SupervisorContract.write_launch(root, abs_cwd, ["--config", "/etc/sebas.yaml"])
            launch = WP3S_STORE.read_launch(root).should_not be_nil
            launch.cwd.should eq(abs_cwd)
            launch.args.should eq(["--config", "/etc/sebas.yaml"])
            expect_raises(UpdateError, "unsupported_arguments") do
              SupervisorContract.write_launch(root, "relative/dir", [] of String)
            end
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "plan_start: no pending / failed / rolled_back → current" do
          root = wp3s_root
          begin
            WP3S_STATE.plan_start(root, "host").should eq(::Sebas::Platform::Update::SupervisorState::StartPlan.new("0.10.0"))
            {"failed", "rolled_back"}.each do |phase|
              wp3s_pending(root, phase: phase)
              WP3S_STATE.plan_start(root, "host").should eq(::Sebas::Platform::Update::SupervisorState::StartPlan.new("0.10.0"))
            end
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "plan_start: staged → restarting with attempts+1 and target version; corrupted/missing current fail-closed" do
          root = wp3s_root
          begin
            wp3s_pending(root, phase: "staged", attempts: 0)
            plan = WP3S_STATE.plan_start(root, "host")
            plan.version.should eq("0.11.0")
            plan.target.should be_true
            pending = WP3S_STORE.read_pending(root).should_not be_nil
            pending.phase.should eq("restarting")
            pending.attempts.should eq(1)
          ensure
            FileUtils.rm_rf(root)
          end
          empty = Path[Dir.tempdir, "sebas-wp3-empty", Random::Secure.hex(4)]
          FileUtils.mkdir_p(empty / "updates")
          begin
            expect_raises(UpdateError, "state_corrupt") { WP3S_STATE.plan_start(empty, "host") }
            File.write(empty / "updates" / "current.json", "{bad json")
            expect_raises(UpdateError, "state_corrupt") { WP3S_STATE.plan_start(empty, "host") }
          ensure
            FileUtils.rm_rf(empty)
          end
        end

        it "plan_start: blocked_schema_incompatible stops with alert" do
          root = wp3s_root
          begin
            wp3s_pending(root, phase: "blocked_schema_incompatible", attempts: 2)
            plan = WP3S_STATE.plan_start(root, "host")
            plan.stop.should be_true
            plan.version.should be_nil
            (plan.alert.should_not be_nil).should contain("blocked")
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "plan_start: restarting/verifying crash recovery retries within max_attempts, then exhausts" do
          root = wp3s_root
          begin
            wp3s_pending(root, phase: "restarting", attempts: 1)
            plan = WP3S_STATE.plan_start(root, "host")
            plan.version.should eq("0.11.0")
            plan.target.should be_true
            (WP3S_STORE.read_pending(root).should_not be_nil).attempts.should eq(2)

            wp3s_pending(root, phase: "restarting", attempts: 2)
            plan = WP3S_STATE.plan_start(root, "host")
            plan.version.should eq("0.10.0")
            plan.target.should be_false
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("failed")
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "plan_start: verifying exhausted rolls back only when rollback_ok_to includes old schema" do
          root = wp3s_root(db_schema: 26)
          begin
            wp3s_pending(root, phase: "verifying", attempts: 2, rollback_ok_to: [26])
            plan = WP3S_STATE.plan_start(root, "host")
            plan.version.should eq("0.10.0")
            plan.stop.should be_false
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("rolled_back")

            wp3s_pending(root, phase: "verifying", attempts: 2, rollback_ok_to: [25])
            plan = WP3S_STATE.plan_start(root, "host")
            plan.stop.should be_true
            plan.version.should be_nil
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("blocked_schema_incompatible")
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "plan_start: current already at target with leftover pending → clear pending (commit crash window)" do
          root = wp3s_root(current_version: "0.11.0")
          begin
            wp3s_pending(root, phase: "verifying", attempts: 1, target: "0.11.0")
            plan = WP3S_STATE.plan_start(root, "host")
            plan.version.should eq("0.11.0")
            plan.target.should be_false
            WP3S_STORE.read_pending(root).should be_nil
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "accept_exit_restart: only staged/draining switch; others return nil" do
          root = wp3s_root
          begin
            wp3s_pending(root, phase: "staged")
            plan = WP3S_STATE.accept_exit_restart(root, "host").should_not be_nil
            plan.target.should be_true
            plan.version.should eq("0.11.0")
            pending = WP3S_STORE.read_pending(root).should_not be_nil
            pending.phase.should eq("restarting")
            pending.attempts.should eq(1)

            wp3s_pending(root, phase: "draining", attempts: 0)
            WP3S_STATE.accept_exit_restart(root, "host").should_not be_nil
            pending = WP3S_STORE.read_pending(root).should_not be_nil
            pending.phase.should eq("restarting")
            pending.attempts.should eq(1)

            {"failed", "rolled_back", "blocked_schema_incompatible", "restarting", "verifying"}.each do |phase|
              wp3s_pending(root, phase: phase, attempts: 1)
              WP3S_STATE.accept_exit_restart(root, "host").should be_nil
            end
            WP3S_STORE.clear_pending(root)
            WP3S_STATE.accept_exit_restart(root, "host").should be_nil
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "record_attempt_failure: retries bounded, then failed / rolled_back / blocked" do
          root = wp3s_root(db_schema: 26)
          begin
            wp3s_pending(root, phase: "restarting", attempts: 1)
            plan = WP3S_STATE.record_attempt_failure(root, "host", "boom").should_not be_nil
            plan.target.should be_true
            pending = WP3S_STORE.read_pending(root).should_not be_nil
            pending.attempts.should eq(2)
            pending.error.should eq("boom")

            plan = WP3S_STATE.record_attempt_failure(root, "host", "boom2").should_not be_nil
            plan.version.should eq("0.10.0")
            plan.target.should be_false
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("failed")

            wp3s_pending(root, phase: "verifying", attempts: 2, rollback_ok_to: [26])
            plan = WP3S_STATE.record_attempt_failure(root, "host", "ready fail").should_not be_nil
            plan.version.should eq("0.10.0")
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("rolled_back")

            wp3s_pending(root, phase: "verifying", attempts: 2, rollback_ok_to: [] of Int32)
            plan = WP3S_STATE.record_attempt_failure(root, "host", "ready fail").should_not be_nil
            plan.stop.should be_true
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("blocked_schema_incompatible")

            WP3S_STORE.clear_pending(root)
            WP3S_STATE.record_attempt_failure(root, "host", "noop").should be_nil
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "mark_verifying / mark_draining / commit_active transitions are lock-guarded and idempotent" do
          root = wp3s_root(current_version: "0.10.0", db_schema: 25)
          begin
            WP3S_STATE.mark_verifying(root, "host") # no pending → noop
            WP3S_STORE.read_pending(root).should be_nil

            wp3s_pending(root, phase: "restarting", attempts: 1)
            WP3S_STATE.mark_verifying(root, "host")
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("verifying")
            WP3S_STATE.mark_verifying(root, "host") # idempotent
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("verifying")

            wp3s_pending(root, phase: "staged")
            WP3S_STATE.mark_draining(root, "host").should_not be_nil
            (WP3S_STORE.read_pending(root).should_not be_nil).phase.should eq("draining")
            WP3S_STATE.mark_draining(root, "host").should be_nil # 非 staged 不再受理

            wp3s_pending(root, phase: "verifying", attempts: 1, target: "0.11.0")
            WP3S_STATE.commit_active(root, "host", "0.11.0")
            WP3S_STORE.read_pending(root).should be_nil
            current = WP3S_STORE.read_current(root).should_not be_nil
            current.version.should eq("0.11.0")
            current.install_id.should eq("11111111-1111-4111-8111-111111111111")
            current.db_target_schema.should eq(26)
            current.asset_sha256.should eq("a" * 64)
            # 无 pending 时 commit 是 noop
            WP3S_STATE.commit_active(root, "host", "0.11.0")
            (WP3S_STORE.read_current(root).should_not be_nil).version.should eq("0.11.0")
            Dir.exists?(root / "updates" / "lock").should be_false
          ensure
            FileUtils.rm_rf(root)
          end
        end
      end
    end
  end
end
