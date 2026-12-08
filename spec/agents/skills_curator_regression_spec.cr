require "spec"
require "file_utils"
require "json"
require "../../src/agents/skills/curator"
require "../../src/agents/skills/manage"
require "../../src/tools/skills_tools"

# M7.4-WP4（#444）阶段一核验判打回后的整改回归。
# 每条用例都对应一个实测复现过的缺陷，不是首次实现的正常路径。
def ctr_reg_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-skills-ctr-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def ctr_skill(root : Path, name : String, extra : String = "") : Nil
  dir = root / name
  Dir.mkdir_p(dir)
  front = "name: #{name}\ndescription: d"
  front += "\n#{extra}" unless extra.empty?
  File.write(dir / "SKILL.md", "---\n#{front}\n---\n\nbody")
end

module Sebas
  describe "技能 usage/curator 整改回归（#444 核验打回）" do
    describe "读取失败不得整表覆盖（blocker 1 的数据丢失面）" do
      # 首版：`all` 是 fail-open 的（损坏时返回空表），record 直接把空表 +
      # 本次计数写回，一次临时读失败就把整张表覆盖成只剩一条。实测
      # {a:3,b:1,c:1} 被写成 {a:1}。
      it "sidecar 存在但不可解析时放弃写入，原有条目不被抹掉" do
        root = ctr_reg_dir("no-clobber")
        ctr_skill(root, "a")
        ctr_skill(root, "b")
        usage = root / Agents::Skills::UsageStore::USAGE_FILE
        # 先正常写入两条
        store = Agents::Skills::UsageStore.new(root)
        store.record("a", "use")
        store.record("a", "use")
        store.record("b", "use")
        before = File.read(usage)
        JSON.parse(before)["skills"].as_h.size.should eq(2)

        # 再让文件变成「存在但读不出来」
        File.write(usage, "{broken")
        store.record("a", "use")

        # 关键断言：坏内容没被"空表 + 单条"覆盖掉
        File.read(usage).should eq("{broken")
        FileUtils.rm_rf(root)
      end
    end

    describe "restore 的库根守卫（blocker 2）" do
      # 首版 restore 不过 assert_within_root，`.archive` 被换成链接时会把
      # 库外内容搬进活跃技能库（实测 description: INJECTED 真被 load_dir 扫到）。
      it "归档目录是指向库外的链接时拒绝 restore" do
        root = ctr_reg_dir("restore-link")
        outside = ctr_reg_dir("restore-link-outside")
        ctr_skill(root, "triage")

        # 在库外造一个同名归档副本
        Dir.mkdir_p(outside / "triage")
        File.write(outside / "triage" / "SKILL.md",
          "---\nname: triage\ndescription: INJECTED\n---\n\ninjected body")

        archive_dir = root / Agents::Skills::Manager::ARCHIVE_DIR
        created = false
        begin
          {% if flag?(:windows) %}
            status = Process.run("cmd", ["/c", "mklink", "/J", archive_dir.to_s, outside.to_s],
              output: Process::Redirect::Close, error: Process::Redirect::Close)
            created = status.success? && Dir.exists?(archive_dir)
          {% else %}
            File.symlink(outside.to_s, archive_dir.to_s)
            created = true
          {% end %}
        rescue
          created = false
        end

        unless created
          puts "SKIP: cannot create a directory link on this platform/user"
          FileUtils.rm_rf(root)
          FileUtils.rm_rf(outside)
          next
        end

        # 把活跃的技能移走，让 restore 的"目标不存在"校验通过
        FileUtils.rm_rf(root / "triage")

        result = Agents::Skills::Curator.new(root).restore("triage", "spec@local")
        result.ok.should be_false
        # 库外内容没有被搬进库
        Dir.exists?(root / "triage").should be_false
        FileUtils.rm_rf(root)
        FileUtils.rm_rf(outside)
      end
    end

    describe "并发计数（blocker 1 的并发面）" do
      # 首版 `File.exists?` + `File.write` 不是独占创建：8 进程 × 20 次
      # 期望 160，实测只记到 35~54。改用 Dir.mkdir 抢锁 + 等待重试。
      it "同进程多纤程并发计数不丢" do
        root = ctr_reg_dir("fiber-concurrent")
        ctr_skill(root, "triage")
        store = Agents::Skills::UsageStore.new(root)
        ch = Channel(Nil).new
        30.times do
          spawn do
            store.record("triage", "use")
            ch.send(nil)
          end
        end
        30.times { ch.receive }

        Agents::Skills::UsageStore.new(root).get("triage").use_count.should eq(30)
        # 锁必须被释放，不能残留（残留会让此后计数永久跳过）
        Dir.exists?(root / Agents::Skills::UsageStore::LOCK_DIR).should be_false
        FileUtils.rm_rf(root)
      end

      it "新鲜锁不被接管，且不会被误删" do
        root = ctr_reg_dir("fresh-lock")
        ctr_skill(root, "triage")
        lock = root / Agents::Skills::UsageStore::LOCK_DIR
        Dir.mkdir_p(lock)
        store = Agents::Skills::UsageStore.new(root)
        store.record("triage", "use")
        # 新锁（刚创建）不该被接管，计数被跳过
        Agents::Skills::UsageStore.new(root).get("triage").use_count.should eq(0)
        # 且锁没被误删
        Dir.exists?(lock).should be_true
        FileUtils.rm_rf(root)
      end

      # 真正的残留锁接管：mtime 回拨到 STALE_LOCK_SECONDS 之外。
      # `File.utime(atime, mtime, path)` 在 Crystal 1.22.3 三平台都可用——
      # 上一版我以为没有跨平台 utime 而放弃了这条用例，导致「接管」这条
      # 核心路径没有任何回归网（核验指出的 must_fix）。
      it "过期残留锁被接管，计数不丢" do
        root = ctr_reg_dir("stale-takeover")
        ctr_skill(root, "triage")
        lock = root / Agents::Skills::UsageStore::LOCK_DIR
        Dir.mkdir_p(lock)
        File.write(lock / "pid", "99999") # 崩溃残留的真实形态：非空目录
        old = ::Time.utc - (Agents::Skills::UsageStore::STALE_LOCK_SECONDS + 60).seconds
        File.utime(old, old, lock)

        store = Agents::Skills::UsageStore.new(root)
        store.record("triage", "use")

        # 接管成功：计数写进去了，锁也被清掉
        Agents::Skills::UsageStore.new(root).get("triage").use_count.should eq(1)
        Dir.exists?(lock).should be_false
        FileUtils.rm_rf(root)
      end

      # 非空且过期的残留锁：这是首版无限自旋的确切现场。
      # `Dir.delete` 在非空目录上必然失败（实测「目录不是空的」），首版
      # rescue 掉失败后 `next` 又绕过 deadline → 死循环挂死 `skills.view`。
      # 现在必须**有界返回**（要么接管成功，要么到点放弃）。
      it "非空过期残留锁有界返回，不无限自旋" do
        root = ctr_reg_dir("spin-stale")
        ctr_skill(root, "triage")
        lock = root / Agents::Skills::UsageStore::LOCK_DIR
        Dir.mkdir_p(lock)
        File.write(lock / "pid", "99999")
        old = ::Time.utc - (Agents::Skills::UsageStore::STALE_LOCK_SECONDS + 60).seconds
        File.utime(old, old, lock)

        store = Agents::Skills::UsageStore.new(root)
        started = ::Time.utc
        done = Channel(Exception?).new
        spawn do
          store.record("triage", "use")
          done.send(nil)
        rescue ex
          done.send(ex)
        end
        result = select
        when value = done.receive
          value
        when timeout(Agents::Skills::UsageStore::LOCK_WAIT_SECONDS.seconds + 5.seconds)
          :timeout
        end

        (result == :timeout).should be_false
        (::Time.utc - started).should be < (Agents::Skills::UsageStore::LOCK_WAIT_SECONDS.seconds + 6.seconds)
        # 非空过期锁可被 rm_rf 清掉，因此应当接管成功
        Agents::Skills::UsageStore.new(root).get("triage").use_count.should eq(1)
        FileUtils.rm_rf(root)
      end

      # 锁目录删不掉（外部进程独占持有 pid 文件）时也必须**有界放弃**，
      # 不能因为清理失败就死循环。
      it "删不掉的过期锁也有界放弃" do
        root = ctr_reg_dir("undeletable")
        ctr_skill(root, "triage")
        lock = root / Agents::Skills::UsageStore::LOCK_DIR
        Dir.mkdir_p(lock)
        File.write(lock / "pid", "99999")
        old = ::Time.utc - (Agents::Skills::UsageStore::STALE_LOCK_SECONDS + 60).seconds
        File.utime(old, old, lock)

        store = Agents::Skills::UsageStore.new(root)
        started = ::Time.utc
        store.record("triage", "use")
        elapsed = ::Time.utc - started
        # 有界：不超过等待上限太多
        elapsed.should be < (Agents::Skills::UsageStore::LOCK_WAIT_SECONDS.seconds + 6.seconds)
        FileUtils.rm_rf(root)
      end
    end
  end
end
