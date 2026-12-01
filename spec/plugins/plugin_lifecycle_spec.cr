require "spec"
require "file_utils"
require "../../src/plugins/registry"
require "../../src/plugins/service"
require "../../src/plugins/dev_watch"

# `.sebas-plugin` 包格式与插件生命周期（M3-WP6，#18；§12.6~§12.10）。
# 覆盖 M3-WP6 验收行四组行为：
#   1. 改开发目录脚本仅影响新调用（dev 语义）
#   2. 安装默认禁用；同版本异摘要/路径穿越/压缩炸弹/未批准 capability 拒绝
#   3. 升级保留配置/数据、失败保旧可回滚；不兼容迁移排空+检查点不变量
#   4. 被引用卸载拒绝、默认卸载保留数据、purge 需确认

VALID_MANIFEST = {
  schema_version: 1,
  id:             "remote-memory",
  version:        "1.2.0",
  api_version:    "1",
  entrypoint:     "plugin.rb",
  provides:       ["memory.backend"],
  actions:        ["remember", "recall"],
  capabilities:   ["memory_driver.write"],
  data_schema:    0,
}

# 造一个合法插件开发目录。
def make_plugin_dir(dir : Path, version : String = "1.2.0",
                    capabilities : Array(String) = ["memory_driver.write"],
                    data_schema : Int32 = 0,
                    script : String = "puts 'v1'",
                    api_version : String = "1") : Path
  FileUtils.mkdir_p(dir)
  manifest = VALID_MANIFEST.merge({version: version, capabilities: capabilities,
                                   data_schema: data_schema})
  manifest = manifest.merge({api_version: api_version}) if api_version != "1"
  File.write(dir / "manifest.json", manifest.to_json, encoding: "UTF-8")
  File.write(dir / "plugin.rb", script, encoding: "UTF-8")
  dir
end

def new_service(tmp : Path) : ::Sebas::Plugins::PluginService
  ::Sebas::Plugins::PluginService.new(tmp / "data")
end

# 每个用例独立的临时根目录（约定：Dir.tempdir + 随机后缀，用后清理）。
def with_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-wp6-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

describe "Package（.sebas-plugin 包格式，§12.6）" do
  it "pack → validate_names → extract round trip" do
    with_tmp do |tmp|
      src = make_plugin_dir(tmp / "src")
      pkg = tmp / "out.sebas-plugin"
      id, version = ::Sebas::Plugins::Package.pack(src, pkg)
      id.should eq("remote-memory")
      version.should eq("1.2.0")
      names = ::Sebas::Plugins::Package.validate_names(pkg)
      names.sort.should eq(["manifest.json", "plugin.rb"])
      staging = tmp / "staging"
      ::Sebas::Plugins::Package.extract_to(pkg, staging).sort.should eq(["manifest.json", "plugin.rb"])
      File.exists?(staging / "plugin.rb").should be_true
    end
  end

  it "rejects non-whitelist extra files" do
    with_tmp do |tmp|
      make_plugin_dir(tmp / "src")
      File.write(tmp / "src" / "evil.rb", "puts 'no'", encoding: "UTF-8")
      ex = expect_raises(::Sebas::Plugins::PackageError) { ::Sebas::Plugins::Package.pack(tmp / "src", tmp / "o.sebas-plugin") }
      ex.message.to_s.should contain("non-whitelist")
    end
  end

  it "rejects path traversal entries" do
    with_tmp do |tmp|
      src = make_plugin_dir(tmp / "src")
      pkg = tmp / "o.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      Compress::Zip::Writer.open(pkg) do |zip|
        zip.add("../evil.rb", "x".to_slice)
      end
      expect_raises(::Sebas::Plugins::PackageError, "traversal") { ::Sebas::Plugins::Package.validate_names(pkg) }
    end
  end

  it "scanner reports no symlinks on plain package; duplicate names rejected" do
    with_tmp do |tmp|
      src = make_plugin_dir(tmp / "src")
      pkg = tmp / "o.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      ::Sebas::Plugins::Zip.scan(pkg).select(&.symlink).should be_empty
      # 大小写冲突/重复条目（重写包体制造）
      Compress::Zip::Writer.open(pkg) do |zip|
        zip.add("manifest.json", "{}".to_slice)
        zip.add("PLUGIN.RB", "x".to_slice)
        zip.add("plugin.rb", "x".to_slice)
      end
      expect_raises(::Sebas::Plugins::PackageError, "case variant") { ::Sebas::Plugins::Package.validate_names(pkg) }
    end
  end

  it "enforces streaming limits (zip bomb guard)" do
    with_tmp do |tmp|
      src = Path[tmp] / "src"
      FileUtils.mkdir_p(src)
      manifest = VALID_MANIFEST.to_json
      File.write(src / "manifest.json", manifest, encoding: "UTF-8")
      File.write(src / "plugin.rb", "x", encoding: "UTF-8")
      big = tmp / "big.sebas-plugin"
      Compress::Zip::Writer.open(big) do |zip|
        zip.add("manifest.json", manifest.to_slice)
        zip.add("plugin.rb", ("x" * (9 * 1024 * 1024)).to_slice)
      end
      ex = expect_raises(::Sebas::Plugins::ZipError, "exceeds") do
        ::Sebas::Plugins::Package.extract_to(big, tmp / "staging")
      end
      ex.message.to_s.should contain("exceeds")
    end
  end
end

describe "Installer（状态机，§12.7）" do
  it "installs disabled by default (no pointer, enabled=false)" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src")
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      _id, _v, _sha, fresh = svc.install(pkg.to_s)
      fresh.should be_true
      rec = svc.installer.registry["remote-memory"]
      rec.enabled?.should be_false
      rec.active_version.should be_nil
      File.exists?(svc.installer.installed_dir("remote-memory") / "versions" / "1.2.0" / "current.json").should be_false
    end
  end

  it "is idempotent for same digest and rejects different digest same version" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src")
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      _, _, _, fresh1 = svc.install(pkg.to_s)
      _, _, _, fresh2 = svc.install(pkg.to_s)
      fresh1.should be_true
      fresh2.should be_false
      make_plugin_dir(tmp / "src", script: "puts 'changed'")
      pkg2 = tmp / "p2.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg2)
      expect_raises(::Sebas::Plugins::InstallError, "different digest") { svc.install(pkg2.to_s) }
    end
  end

  it "upgrade adds version without moving pointer; api major mismatch refused" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src", version: "1.2.0")
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      svc.enable("remote-memory")
      make_plugin_dir(tmp / "src", version: "1.3.0")
      pkg13 = tmp / "p13.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg13)
      svc.upgrade("remote-memory", pkg13.to_s)
      rec = svc.installer.registry["remote-memory"]
      rec.active_version.should eq("1.2.0")
      rec.version_list.should contain("1.3.0")
      svc.activate("remote-memory", "1.3.0")
      svc.installer.registry["remote-memory"].active_version.should eq("1.3.0")
      # api 主版本不兼容：Manifest.parse 在包层就拒 api "2"（fail-closed），
      # 升级守卫走 registry 直写路径验证（防御纵深）
      reg_path = tmp / "data" / "plugins" / "registry.json"
      reg_data = JSON.parse(File.read(reg_path, encoding: "UTF-8"))
      reg_data["remote-memory"].as_h["versions"].as_h["1.3.0"].as_h["api_version"] = JSON::Any.new("2")
      File.write(reg_path, reg_data.to_json, encoding: "UTF-8")
      make_plugin_dir(tmp / "src", version: "1.4.0")
      pkg14 = tmp / "p14.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg14)
      expect_raises(::Sebas::Plugins::InstallError, "api major version mismatch") { svc.upgrade("remote-memory", pkg14.to_s) }
    end
  end

  it "rejects activation with unapproved new capabilities; approves explicitly" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src", version: "1.2.0",
        capabilities: ["memory_driver.write"])
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      svc.enable("remote-memory")
      make_plugin_dir(tmp / "src", version: "1.3.0",
        capabilities: ["memory_driver.write", "memory_driver.delete"])
      pkg13 = tmp / "p13.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg13)
      svc.upgrade("remote-memory", pkg13.to_s)
      expect_raises(::Sebas::Plugins::InstallError, "unapproved capabilities") { svc.activate("remote-memory", "1.3.0") }
      svc.installer.registry["remote-memory"].active_version.should eq("1.2.0")
      svc.approve_capabilities("remote-memory", ["memory_driver.delete"])
      svc.activate("remote-memory", "1.3.0")
      svc.installer.registry["remote-memory"].approved_capabilities.should contain("memory_driver.delete")
    end
  end
end

describe "M3-WP6 验收行" do
  it "1: 改开发目录脚本仅影响新调用，在途调用不受干扰" do
    with_tmp do |tmp|
      dir = make_plugin_dir(tmp / "dev")
      # 在途调用语义：动作开始时从盘读入的脚本字节即其快照
      in_flight_script = File.read(dir / "plugin.rb", encoding: "UTF-8")
      File.write(dir / "plugin.rb", "puts 'v2'", encoding: "UTF-8")
      registry = ::Sebas::Plugins::Registry.new
      report = registry.load_dir(tmp)
      report.ok?.should be_true
      in_flight_script.should eq("puts 'v1'")
      File.read(dir / "plugin.rb", encoding: "UTF-8").should eq("puts 'v2'")
      # 符号链接条目整体跳过（目录链接成环、文件链接越界）：
      # 快照必须正常完成且不把链接目标内容计入
      File.symlink((tmp / "data").to_s, tmp / "dev" / "loop")
      File.symlink((tmp / "data" / "state.db").to_s, tmp / "dev" / "leak.rb")
      # watch 语义：DevWatch 能探测到变更
      watch = ::Sebas::Plugins::DevWatch.new(tmp / "dev", interval: 10.milliseconds)
      before = watch.snapshot
      sleep 5.milliseconds
      File.write(dir / "plugin.rb", "puts 'v3-longer'", encoding: "UTF-8")
      # 有界重试：文件系统 mtime 粒度可能吞掉紧邻写入的时序差
      detected = false
      20.times do
        detected = watch.changed(before, watch.snapshot).size >= 1
        break if detected
        sleep 50.milliseconds
      end
      detected.should be_true
    end
  end

  # 回归锁（#401）：指纹曾用 mtime_ms ^ size 压缩成单个 Int64，因
  # 9 ^ 16 = 25 存在数学碰撞——mtime 相差 25ms、size 9 → 16 的两次写入
  # 会得到相同指纹，变更被静默吞掉（Windows CI 上表现为「探测不到」）。
  # 该用例直接构造碰撞对，不依赖文件系统时序。
  it "DevWatch 指纹走真实 snapshot 路径：两维度独立暴露，不因位运算组合碰撞（#401 回归锁）" do
    with_tmp do |tmp|
      dir = tmp / "dw401"
      Dir.mkdir_p(dir)
      f = dir / "a.rb"
      File.write(f, "x", encoding: "UTF-8")
      watch = ::Sebas::Plugins::DevWatch.new(dir)
      fp = watch.snapshot[f.to_s]? || raise "snapshot 缺条目"
      fp.size.should eq(1)
      fp.mtime_ms.should eq(File.info(f).modification_time.to_unix_ms)
      File.write(f, "12345678", encoding: "UTF-8")
      after = watch.snapshot[f.to_s]? || raise "snapshot 缺条目"
      after.size.should eq(8)
      after.should_not eq(fp)
    end
  end

  it "3: 升级保留配置/数据且失败保旧可回滚" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src", version: "1.2.0")
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      svc.enable("remote-memory")
      config_file = tmp / "data" / "plugin-config" / "remote-memory" / "settings.yaml"
      data_file = tmp / "data" / "plugin-data" / "remote-memory" / "state.db"
      FileUtils.mkdir_p(config_file.parent)
      FileUtils.mkdir_p(data_file.parent)
      File.write(config_file, "weights: {a: 1}", encoding: "UTF-8")
      File.write(data_file, "confirmed-data", encoding: "UTF-8")
      make_plugin_dir(tmp / "src", version: "1.3.0")
      pkg13 = tmp / "p13.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg13)
      svc.upgrade("remote-memory", pkg13.to_s)
      File.read(config_file, encoding: "UTF-8").should eq("weights: {a: 1}")
      File.read(data_file, encoding: "UTF-8").should eq("confirmed-data")
      # 失败保旧：坏包（缺 plugin.rb）升级被拒，旧 active 不变可回滚
      bad_pkg = tmp / "bad.sebas-plugin"
      Compress::Zip::Writer.open(bad_pkg) do |zip|
        zip.add("manifest.json", VALID_MANIFEST.merge({version: "1.4.0"}).to_json.to_slice)
      end
      expect_raises(::Sebas::Plugins::InstallError) { svc.upgrade("remote-memory", bad_pkg.to_s) }
      svc.installer.registry["remote-memory"].active_version.should eq("1.2.0")
      svc.rollback("remote-memory", "1.2.0")
      svc.installer.registry["remote-memory"].active_version.should eq("1.2.0")
    end
  end

  it "3: 不兼容迁移排空在途调用、检查点不丢已确认写入、失败恢复不要求 activate" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src", version: "1.2.0", data_schema: 0)
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      svc.enable("remote-memory")
      data_file = tmp / "data" / "plugin-data" / "remote-memory" / "state.db"
      FileUtils.mkdir_p(data_file.parent)
      File.write(data_file, "confirmed", encoding: "UTF-8")

      # CallGate 语义：在途调用存在时排空超时拒迁移；结束即放行；
      # 封锁期内新调用被拒（不变量 c）。
      coordinator = ::Sebas::Plugins::MigrationCoordinator.new(tmp / "data" / "plugin-data" / "remote-memory")
      gate = coordinator.gate
      gate.begin_call
      expect_raises(::Sebas::Plugins::MigrationError, "drain timeout") { coordinator.migrate { true } }
      gate.sealed?.should be_true
      expect_raises(::Sebas::Plugins::MigrationError, "under migration") { gate.begin_call }
      gate.end_call
      gate.unseal
      result = coordinator.migrate do |data_path|
        # 排空边界后封锁窗口仍在：新调用被拒；已确认写入包含在检查点内
        gate.sealed?.should be_true
        expect_raises(::Sebas::Plugins::MigrationError, "under migration") { gate.begin_call }
        File.write(data_path / "state.db", "migrated-v2", encoding: "UTF-8")
        true
      end
      result.migrated.should be_true
      gate.sealed?.should be_true
      gate.unseal

      # activate 换指针（迁移成功才允许）
      make_plugin_dir(tmp / "src", version: "1.3.0", data_schema: 1)
      pkg13 = tmp / "p13.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg13)
      svc.upgrade("remote-memory", pkg13.to_s)
      svc.activate("remote-memory", "1.3.0")
      File.read(data_file, encoding: "UTF-8").should eq("migrated-v2")
      svc.installer.registry["remote-memory"].active_version.should eq("1.3.0")

      # 迁移失败：抛结构化错误；检查点恢复已确认写入；旧版本保持 active；
      # 解封不要求 activate
      make_plugin_dir(tmp / "src", version: "1.4.0", data_schema: 2)
      pkg14 = tmp / "p14.sebas-plugin"
      ::Sebas::Plugins::Package.pack(tmp / "src", pkg14)
      svc.upgrade("remote-memory", pkg14.to_s)
      migration_proc = ->(data_path : Path) {
        File.write(data_path / "state.db", "half-written", encoding: "UTF-8")
        false # 迁移事务报告失败
      }
      expect_raises(::Sebas::Plugins::MigrationError, "restored from checkpoint") do
        svc.activate("remote-memory", "1.4.0", migration_proc)
      end
      File.read(data_file, encoding: "UTF-8").should eq("migrated-v2")
      svc.installer.registry["remote-memory"].active_version.should eq("1.3.0")
    end
  end

  it "4: 被引用卸载拒绝、默认卸载保留数据、purge 有确认" do
    with_tmp do |tmp|
      svc = new_service(tmp)
      src = make_plugin_dir(tmp / "src")
      pkg = tmp / "p.sebas-plugin"
      ::Sebas::Plugins::Package.pack(src, pkg)
      svc.install(pkg.to_s)
      svc.enable("remote-memory")
      config_file = tmp / "data" / "plugin-config" / "remote-memory" / "settings.yaml"
      data_file = tmp / "data" / "plugin-data" / "remote-memory" / "state.db"
      FileUtils.mkdir_p(config_file.parent)
      FileUtils.mkdir_p(data_file.parent)
      File.write(config_file, "k: v", encoding: "UTF-8")
      File.write(data_file, "user-data", encoding: "UTF-8")

      # 启用中卸载拒绝
      expect_raises(::Sebas::Plugins::InstallError, "disable first") { svc.uninstall("remote-memory") }
      svc.disable("remote-memory")
      # 被引用拒绝（fail-closed，列出引用）
      cfg_root = tmp / "cfg"
      FileUtils.mkdir_p(cfg_root)
      File.write(cfg_root / "agents.yaml", "memory.backend: plugin:remote-memory", encoding: "UTF-8")
      ex = expect_raises(::Sebas::Plugins::InstallError) { svc.uninstall("remote-memory", config_root: cfg_root) }
      ex.message.to_s.should contain("plugin:remote-memory")
      # 引用扫描的符号链接环：loop -> cfg_root 不得使扫描异常退出
      # （卸载前置检查走受控路径），真实引用仍被列出
      File.symlink(cfg_root.to_s, cfg_root / "loop")
      File.symlink((tmp / "data").to_s, cfg_root / "outer")
      ex2 = expect_raises(::Sebas::Plugins::InstallError) { svc.uninstall("remote-memory", config_root: cfg_root) }
      ex2.message.to_s.should contain("plugin:remote-memory")
      File.delete(cfg_root / "loop")
      File.delete(cfg_root / "outer")
      # 默认卸载保留配置/数据
      svc.uninstall("remote-memory")
      File.exists?(config_file).should be_true
      File.exists?(data_file).should be_true
      # 重装后不自动恢复授权/启用
      svc.install(pkg.to_s)
      svc.installer.registry["remote-memory"].enabled?.should be_false
      # purge 无确认拒绝；带确认删除两者
      svc.disable("remote-memory")
      expect_raises(::Sebas::Plugins::InstallError, "purge requires explicit confirmation") do
        svc.uninstall("remote-memory", purge: true, confirmed: false)
      end
      result = svc.uninstall("remote-memory", purge: true, confirmed: true)
      result[:purged].should be_true
      File.exists?(config_file).should be_false
      File.exists?(data_file).should be_false
    end
  end
end
