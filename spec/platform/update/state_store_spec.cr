require "spec"
require "file_utils"
require "../../../src/platform/update/state_store"

# E6 静态/单测部分（self-update.md §5.2/§5.3）：闭集类型、原子写、损坏
# fail-closed、单实例锁。跨进程一致性（E6 全量）归 WP3。
def fresh_state_root
  root = Path[Dir.tempdir, "sebas-state-store-spec", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "updates")
  root
end

def sample_current(install_id : String = "aaaaaaaa-1111-4111-8111-111111111111")
  ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: install_id, version: "0.10.0",
    platform: "linux_x86_64", asset_sha256: "b" * 64,
    db_target_schema: 26, confirmed_at: "2027-01-02T00:00:00Z")
end

def sample_pending(phase : String = "staged")
  ::Sebas::Platform::Update::StateStore::PendingState.new(
    schema_version: 1, attempt_id: Random::Secure.hex(8), target_version: "0.11.0",
    target_platform: "linux_x86_64", manifest_sha256: "c" * 64, asset_sha256: "d" * 64,
    db_target_schema: 26, db_rollback_ok_to: [] of Int32, phase: phase,
    attempts: 0, max_attempts: ::Sebas::Platform::Update::StateStore::DEFAULT_MAX_ATTEMPTS,
    error: nil, updated_at: "2027-01-02T00:00:00Z")
end

module Sebas
  module Platform
    module Update
      describe StateStore do
        it "round-trips current/pending/launch through atomic writes" do
          root = fresh_state_root
          current = sample_current
          StateStore.write_current(root, current)
          StateStore.read_current(root).try(&.to_json).should eq(current.to_json)

          pending = sample_pending
          StateStore.write_pending(root, pending)
          StateStore.read_pending(root).try(&.to_json).should eq(pending.to_json)

          launch = StateStore::LaunchState.new(1, Dir.tempdir, ["gateway", "--config", "x.yaml"])
          StateStore.write_launch(root, launch)
          StateStore.read_launch(root).try(&.to_json).should eq(launch.to_json)
        end

        it "treats missing files as absent state" do
          root = fresh_state_root
          StateStore.read_current(root).should be_nil
          StateStore.read_pending(root).should be_nil
          StateStore.read_launch(root).should be_nil
        end

        it "fails closed on invalid JSON" do
          root = fresh_state_root
          File.write(root / "updates" / "current.json", "{ half-written")
          expect_raises(UpdateError, "state_corrupt") do
            StateStore.read_current(root)
          end
        end

        it "fails closed on unknown keys in current.json" do
          root = fresh_state_root
          raw = sample_current.to_json.sub("\"version\"", "\"version_x\"")
          File.write(root / "updates" / "current.json", raw)
          expect_raises(UpdateError, "state_corrupt") do
            StateStore.read_current(root)
          end
        end

        it "fails closed when pending phase is outside the closed set" do
          root = fresh_state_root
          File.write(root / "updates" / "pending.json", sample_pending("active").to_json)
          expect_raises(UpdateError, "state_corrupt") do
            StateStore.read_pending(root)
          end
        end

        it "clears pending to represent the active phase" do
          root = fresh_state_root
          StateStore.write_pending(root, sample_pending)
          StateStore.clear_pending(root)
          StateStore.read_pending(root).should be_nil
          StateStore.clear_pending(root) # 幂等
        end

        it "never exposes a half-written file to readers" do
          # 原子性静态验证：写失败时目标文件保持旧内容。失败注入用只读目录
          # （POSIX）；Windows 不做目录权限注入，跨进程一致性归 WP3 实机。
          root = fresh_state_root
          current = sample_current
          StateStore.write_current(root, current)
          {% if flag?(:unix) %}
            File.chmod(root / "updates", 0o555)
            begin
              expect_raises(UpdateError, "atomic state write failed") do
                StateStore.write_current(root, sample_current(install_id: "changed"))
              end
            ensure
              File.chmod(root / "updates", 0o755)
            end
            StateStore.read_current(root).try(&.to_json).should eq(current.to_json)
          {% end %}
        end

        it "serializes updates through the lock on the same host" do
          root = fresh_state_root
          StateStore.acquire_lock(root, "host-a", pid: Process.pid.to_i32)
          StateStore.acquire_lock(root, "host-a", pid: Process.pid.to_i32) # 同属主重入放行
          expect_raises(UpdateError, "lock_held") do
            # 属主 pid 为本 spec 进程（确定存活）：其它持有者拿不到锁。
            StateStore.acquire_lock(root, "host-a", pid: 5000, now: "2027-01-02T01:00:00Z")
          end
        end

        it "reclaims a stale lock only when the owner pid is dead on the same host" do
          root = fresh_state_root
          # 从一个大概率不存在的 pid 向上探到确认为止，制造崩溃遗留锁（同主机）。
          dead_pid = 99_999
          while Process.exists?(dead_pid) && dead_pid < 4_194_304
            dead_pid += 1
          end
          holder = StateStore::LockRecord.new("host-a", dead_pid, "2027-01-01T00:00:00Z")
          FileUtils.mkdir_p(root / "updates" / "lock")
          File.write(root / "updates" / "lock" / "owner.json", holder.to_json)
          StateStore.acquire_lock(root, "host-a", pid: Process.pid.to_i32)
          record = StateStore.read_lock(root)
          record.should_not be_nil
          record.try(&.pid).should eq(Process.pid)
        end

        it "keeps a foreign-host lock for human handling" do
          root = fresh_state_root
          holder = StateStore::LockRecord.new("other-host", Process.pid.to_i32, "2027-01-01T00:00:00Z")
          # 异机锁：属主 pid 虽在本机存活，异机不可核实——一律不回收。
          FileUtils.mkdir_p(root / "updates" / "lock")
          File.write(root / "updates" / "lock" / "owner.json", holder.to_json)
          expect_raises(UpdateError, "lock_held") do
            StateStore.acquire_lock(root, "this-host", pid: Process.pid.to_i32)
          end
        end

        it "releases the lock only for its owner" do
          root = fresh_state_root
          StateStore.acquire_lock(root, "host-a", pid: 4242)
          StateStore.release_lock(root, "host-a", pid: 9999) # 非属主，不动
          Dir.exists?(root / "updates" / "lock").should be_true
          StateStore.release_lock(root, "host-a", pid: 4242)
          Dir.exists?(root / "updates" / "lock").should be_false
        end
      end
    end
  end
end
