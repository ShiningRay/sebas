require "spec"
require "file_utils"
require "json"
require "../../../src/platform/setup/lock"

# data_dir 级排他锁（M4x-Setup-WP1，#557；proposal §5「并发保护」）。
private def setup_lock_scratch(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-setup-lock", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def setup_lock_seed(lock_dir : Path, pid : Int64, host : String = System.hostname) : Nil
  Dir.mkdir_p(lock_dir)
  owner = ::Sebas::Platform::Setup::Owner.new(pid, host, Time.utc.to_s, lock_dir.parent.to_s)
  File.write(lock_dir / "owner.json", owner.to_json)
end

# 一个几乎肯定不存在的 pid：接管判定只看它是否存活。
SETUP_DEAD_PID = 999_999_i64

describe "setup lock (M4x-Setup-WP1 #557)" do
  it "is exclusive for the same canonical data_dir" do
    root = setup_lock_scratch("exclusive")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"

    first = ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    expect_raises(::Sebas::Platform::Setup::LockHeld) do
      ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    end
    first.release
    second = ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    second.release
    FileUtils.rm_rf(root)
  end

  it "treats equivalent spellings of the same path as one lock" do
    root = setup_lock_scratch("canonical")
    Dir.mkdir_p(root / "data")
    direct = ::Sebas::Platform::Setup::Lock.canonical_path(root / "data")
    dotted = ::Sebas::Platform::Setup::Lock.canonical_path(root / "data" / "." / ".." / "data")
    direct.should eq(dotted)
    FileUtils.rm_rf(root)
  end

  it "takes over a lock whose holder process is gone" do
    root = setup_lock_scratch("stale")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"
    setup_lock_seed(data_dir / ".setup-lock", SETUP_DEAD_PID)

    lock = ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    lock.took_over?.should be_true
    lock.release
    FileUtils.rm_rf(root)
  end

  it "refuses to take over when a commit marker is pending" do
    root = setup_lock_scratch("marker")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"
    Dir.mkdir_p(marker.parent)
    File.write(marker, "{}")
    setup_lock_seed(data_dir / ".setup-lock", SETUP_DEAD_PID)

    error = expect_raises(::Sebas::Platform::Setup::LockHeld) do
      ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    end
    error.recovery_required?.should be_true
    FileUtils.rm_rf(root)
  end

  it "never takes over a lock held by another host" do
    root = setup_lock_scratch("otherhost")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"
    setup_lock_seed(data_dir / ".setup-lock", SETUP_DEAD_PID, host: "some-other-machine")

    error = expect_raises(::Sebas::Platform::Setup::LockHeld) do
      ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    end
    error.recovery_required?.should be_false
    (error.message || "").should contain("some-other-machine")
    FileUtils.rm_rf(root)
  end

  it "does not take over a lock whose holder is still alive" do
    root = setup_lock_scratch("alive")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"
    setup_lock_seed(data_dir / ".setup-lock", Process.pid.to_i64)

    expect_raises(::Sebas::Platform::Setup::LockHeld) do
      ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    end
    FileUtils.rm_rf(root)
  end

  it "prunes directories it created when released with prune" do
    root = setup_lock_scratch("prune")
    nested = root / "deep" / "very" / "data"
    marker = root / "cfg" / "commit.json"

    lock = ::Sebas::Platform::Setup::Lock.acquire(nested, marker, wait: 100.milliseconds)
    Dir.exists?(nested).should be_true
    lock.release(prune: true)
    Dir.exists?(nested).should be_false
    Dir.exists?(root / "deep").should be_false
    FileUtils.rm_rf(root)
  end

  it "lets the explicit recovery path take over a lock directory without an owner file" do
    root = setup_lock_scratch("ownerless")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"
    Dir.mkdir_p(data_dir / ".setup-lock") # 崩在写 owner.json 之前

    expect_raises(::Sebas::Platform::Setup::LockHeld) do
      ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    end
    lock = ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds,
      force_recovery: true)
    lock.took_over?.should be_true
    lock.release
    FileUtils.rm_rf(root)
  end

  it "keeps the data_dir (and lock release) when prune is off" do
    root = setup_lock_scratch("noprune")
    data_dir = root / "data"
    marker = root / "cfg" / "commit.json"
    lock = ::Sebas::Platform::Setup::Lock.acquire(data_dir, marker, wait: 100.milliseconds)
    lock.release(prune: false)
    Dir.exists?(data_dir).should be_true
    Dir.exists?(data_dir / ".setup-lock").should be_false
    FileUtils.rm_rf(root)
  end
end
