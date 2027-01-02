require "spec"
require "file_utils"
require "../../../src/platform/update/supervisor_runtime"
require "../../../src/platform/update/supervisor_state"

WP3R_RUNTIME = ::Sebas::Platform::Update::SupervisorRuntime
WP3R_STATE   = ::Sebas::Platform::Update::StateStore
WP3R_SUP     = ::Sebas::Platform::Update::SupervisorState
WP3R_ERR     = ::Sebas::Platform::Update::UpdateError

class WP3ScriptedChild < ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle
  def initialize(@code : Int32)
  end

  def wait : Int32
    @code
  end

  def signal(sig : ::Signal) : Nil
  end
end

class WP3BlockingChild < ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle
  getter signals = [] of ::Signal
  @channel = Channel(Int32).new(1)

  def wait : Int32
    @channel.receive
  end

  def send_code(code : Int32) : Nil
    @channel.send(code)
  end

  def signal(sig : ::Signal) : Nil
    @signals << sig
  end
end

def wp3r_wait(seconds : Time::Span = 3.seconds, &cond : -> Bool) : Bool
  deadline = Time.instant + seconds
  until cond.call
    return false if Time.instant >= deadline
    sleep 5.milliseconds
  end
  true
end

def wp3r_root(current_version : String = "0.10.0", db_schema : Int32 = 26) : Path
  root = Path[Dir.tempdir, "sebas-wp3-runtime", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "updates")
  WP3R_STATE.write_current(root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: current_version,
    platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: db_schema,
    confirmed_at: "2027-01-02T00:00:00Z"))
  root
end

def wp3r_pending(root : Path, phase : String = "staged", attempts : Int32 = 0,
                 max_attempts : Int32 = 2, target : String = "0.11.0",
                 rollback_ok_to : Array(Int32) = [] of Int32) : Nil
  WP3R_STATE.write_pending(root, ::Sebas::Platform::Update::StateStore::PendingState.new(
    schema_version: 1, attempt_id: "att-1", target_version: target, target_platform: "linux_x86_64",
    manifest_sha256: "m" * 64, asset_sha256: "a" * 64, db_target_schema: 26,
    db_rollback_ok_to: rollback_ok_to, phase: phase, attempts: attempts,
    max_attempts: max_attempts, error: nil, updated_at: "2027-01-02T00:00:00Z"))
end

def wp3r_exe(version : String) : String
  "/managed/versions/#{version}/sebas"
end

def wp3r_exe_for : Proc(String, String)
  ->(version : String) { wp3r_exe(version) }
end

module Sebas
  module Platform
    module Update
      describe "supervisor runtime (M13-WP3 #1143, E7/E8/E11–E14)" do
        it "E7/E8: starts current, switches to target only on exit 75 with staged pending; args/cwd/env preserved" do
          root = wp3r_root
          begin
            starts = [] of NamedTuple(exe: String, args: Array(String), cwd: String, env: Hash(String, String))
            blocking = WP3BlockingChild.new
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, args, cwd, env|
              starts << {exe: exe, args: args, cwd: cwd, env: env}
              if starts.size == 1
                blocking.as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
              else
                WP3ScriptedChild.new(0).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
              end
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv/sebas", ["--config", "/etc/sebas.yaml"],
              wp3r_exe_for, spawner)
            done = Channel(Int32).new(1)
            spawn { done.send(runtime.run) }
            wp3r_wait { starts.size == 1 }.should be_true
            starts[0][:exe].should eq("/managed/versions/0.10.0/sebas")
            starts[0][:args].should eq(["gateway", "--config", "/etc/sebas.yaml"])
            starts[0][:cwd].should eq("/srv/sebas")
            starts[0][:env].should eq({"SEBAS_SUPERVISED" => "1"})

            wp3r_pending(root, phase: "staged")
            blocking.send_code(75)
            done.receive.should eq(0)
            starts.size.should eq(2)
            starts[1][:exe].should eq("/managed/versions/0.11.0/sebas")
            starts[1][:args].should eq(["gateway", "--config", "/etc/sebas.yaml"])
            starts[1][:cwd].should eq("/srv/sebas")
            starts[1][:env].should eq({"SEBAS_SUPERVISED" => "1"})
            pending = WP3R_STATE.read_pending(root).should_not be_nil
            pending.phase.should eq("restarting")
            pending.attempts.should eq(1)
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E8: non-75 non-zero exit of current does not switch (exit code passes through)" do
          root = wp3r_root
          begin
            starts = [] of String
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts << exe
              WP3ScriptedChild.new(7).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.run.should eq(7)
            starts.should eq(["/managed/versions/0.10.0/sebas"])
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E8: exit 75 without staged/draining pending passes through 75 and does not switch" do
          root = wp3r_root
          begin
            starts = [] of String
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts << exe
              WP3ScriptedChild.new(75).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.run.should eq(75)
            starts.should eq(["/managed/versions/0.10.0/sebas"])
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E11: untouched failure retries the target bounded by max_attempts then returns to old version (phase=failed)" do
          root = wp3r_root
          begin
            wp3r_pending(root, phase: "staged", attempts: 0)
            starts = [] of String
            codes = [1, 1, 0]
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts << exe
              WP3ScriptedChild.new(codes.shift).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.run.should eq(0)
            starts.should eq([
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.10.0/sebas",
            ])
            pending = WP3R_STATE.read_pending(root).should_not be_nil
            pending.phase.should eq("failed")
            pending.attempts.should eq(2)
            (WP3R_STATE.read_current(root).should_not be_nil).version.should eq("0.10.0")
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E12: verifying failure with rollback_ok_to including old schema rolls back to old binary" do
          root = wp3r_root(db_schema: 26)
          begin
            wp3r_pending(root, phase: "staged", attempts: 0, rollback_ok_to: [26])
            starts = [] of String
            codes = [1, 1, 0]
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts << exe
              # 模拟目标 gateway 已打开 DB 迁移并置 verifying 后失败
              if starts.size == 1
                WP3R_SUP.mark_verifying(root, "host")
              end
              WP3ScriptedChild.new(codes.shift).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.run.should eq(0)
            starts.should eq([
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.10.0/sebas",
            ])
            pending = WP3R_STATE.read_pending(root).should_not be_nil
            pending.phase.should eq("rolled_back")
            (WP3R_STATE.read_current(root).should_not be_nil).version.should eq("0.10.0")
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E13: verifying failure without rollback declaration stops with blocked_schema_incompatible and alerts" do
          root = wp3r_root(db_schema: 26)
          begin
            wp3r_pending(root, phase: "staged", attempts: 0, rollback_ok_to: [25])
            starts = [] of String
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts << exe
              WP3R_SUP.mark_verifying(root, "host") if starts.size == 1
              WP3ScriptedChild.new(1).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            alerts = [] of String
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.alert = ->(message : String) { alerts << message; nil }
            runtime.run.should eq(1)
            starts.should eq([
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.11.0/sebas",
            ])
            pending = WP3R_STATE.read_pending(root).should_not be_nil
            pending.phase.should eq("blocked_schema_incompatible")
            alerts.size.should eq(1)
            alerts.first.should contain("blocked")
            # 再次启动仍停机告警、不启动任何版本
            runtime2 = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime2.alert = ->(message : String) { alerts << message; nil }
            runtime2.run.should eq(1)
            starts.size.should eq(2)
            alerts.size.should eq(2)
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E14: spawn failure counts as attempt failure and converges (bounded retries)" do
          root = wp3r_root
          begin
            wp3r_pending(root, phase: "staged", attempts: 0)
            attempts = [] of String
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              attempts << exe
              if exe.includes?("0.11.0")
                raise "exec format error"
              end
              WP3ScriptedChild.new(0).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.run.should eq(0)
            attempts.should eq([
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.11.0/sebas",
              "/managed/versions/0.10.0/sebas",
            ])
            (WP3R_STATE.read_pending(root).should_not be_nil).phase.should eq("failed")
          ensure
            FileUtils.rm_rf(root)
          end
        end

        it "E6/E14: restarting crash recovery retries target (no old start) and commit-then-crash window finishes cleanup" do
          root = wp3r_root
          begin
            wp3r_pending(root, phase: "restarting", attempts: 1)
            starts = [] of String
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts << exe
              WP3ScriptedChild.new(0).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            runtime.run.should eq(0)
            starts.should eq(["/managed/versions/0.11.0/sebas"])
            (WP3R_STATE.read_pending(root).should_not be_nil).attempts.should eq(2)
          ensure
            FileUtils.rm_rf(root)
          end

          root2 = wp3r_root(current_version: "0.11.0")
          begin
            wp3r_pending(root2, phase: "verifying", attempts: 1, target: "0.11.0")
            starts2 = [] of String
            spawner2 = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |exe, _, _, _|
              starts2 << exe
              WP3ScriptedChild.new(0).as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime2 = WP3R_RUNTIME.new(root2, "host", "/srv", [] of String,
              wp3r_exe_for, spawner2)
            runtime2.run.should eq(0)
            starts2.should eq(["/managed/versions/0.11.0/sebas"])
            WP3R_STATE.read_pending(root2).should be_nil
          ensure
            FileUtils.rm_rf(root2)
          end
        end

        it "forwards INT/TERM signals to the current child without changing exit classification" do
          root = wp3r_root
          begin
            blocking = WP3BlockingChild.new
            spawner = Proc(String, Array(String), String, Hash(String, String), ::Sebas::Platform::Update::SupervisorRuntime::ChildHandle).new do |_, _, _, _|
              blocking.as(::Sebas::Platform::Update::SupervisorRuntime::ChildHandle)
            end
            runtime = WP3R_RUNTIME.new(root, "host", "/srv", [] of String,
              wp3r_exe_for, spawner)
            done = Channel(Int32).new(1)
            spawn { done.send(runtime.run) }
            (1..200).each do |_|
              runtime.forward_signal(::Signal::TERM)
              break if blocking.signals.size > 0
              sleep 5.milliseconds
            end
            blocking.signals.should eq([::Signal::TERM])
            blocking.send_code(0)
            done.receive.should eq(0)
          ensure
            FileUtils.rm_rf(root)
          end
        end
      end
    end
  end
end
