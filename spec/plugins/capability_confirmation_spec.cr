require "spec"
require "file_utils"
require "../../src/plugins/registry"
require "../../src/plugins/service"

# §9.2 capability 差集与确认闸门（M9.7-WP2，#744）：
# 目标集取目标版本 manifest 的 capabilities_list，已授权集取 registry 的
# approved_capabilities；管理面 install/enable 的确认清单排序后逐项比对，
# 不等即拒，拒绝路径 registry 完全不变。

CONFIRM_MANIFEST = {
  schema_version: 1,
  id:             "confirm-gate",
  version:        "1.0.0",
  api_version:    "1",
  entrypoint:     "plugin.rb",
  provides:       ["confirm.gate"],
  actions:        [] of String,
  capabilities:   ["cache_store.get"],
  data_schema:    0,
}

def make_confirm_plugin(dir : Path, version : String,
                        capabilities : Array(String)) : Path
  FileUtils.mkdir_p(dir)
  File.write(dir / "manifest.json",
    CONFIRM_MANIFEST.merge({version: version, capabilities: capabilities}).to_json,
    encoding: "UTF-8")
  File.write(dir / "plugin.rb", "puts 'confirm'", encoding: "UTF-8")
  dir
end

def pack_confirm_package(tmp : Path, version : String,
                         capabilities : Array(String)) : Path
  src = make_confirm_plugin(tmp / "src-#{version}", version, capabilities)
  pkg = tmp / "confirm-#{version}.sebas-plugin"
  ::Sebas::Plugins::Package.pack(src, pkg)
  pkg
end

def confirm_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-confirm-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

describe "PluginService capability 确认闸门（§9.2，#744）" do
  it "首装缺确认清单拒绝且 registry 与版本目录不变" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      pkg = pack_confirm_package(tmp, "1.0.0", ["cache_store.get"])
      ex = expect_raises(::Sebas::Plugins::CapabilityConfirmationMismatch) do
        service.install_with_confirmation(pkg)
      end
      ex.missing.should eq(["cache_store.get"])
      ex.unexpected.should be_empty
      service.installer.registry["confirm-gate"]?.should be_nil
    end
  end

  it "首装确认清单正确 → 落盘 but 仍 disabled" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      pkg = pack_confirm_package(tmp, "1.0.0", ["cache_store.get"])
      id, version, _sha, fresh = service.install_with_confirmation(pkg, ["cache_store.get"])
      {id, version, fresh}.should eq({"confirm-gate", "1.0.0", true})
      rec = service.installer.registry["confirm-gate"]? || raise "registry missing confirm-gate"
      rec.enabled?.should be_false
      rec.approved_capabilities.should be_empty
    end
  end

  it "CLI enable 未批准时错误消息逐项列出能力名" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      v1 = pack_confirm_package(tmp, "1.0.0", ["cache_store.get"])
      service.install_with_confirmation(v1, ["cache_store.get"])
      service.enable_with_confirmation("confirm-gate", ["cache_store.get"])
      service.disable("confirm-gate")
      v2 = pack_confirm_package(tmp, "1.1.0", ["cache_store.get", "hooks.timer"])
      service.install_with_confirmation(v2, ["hooks.timer"])
      ex = expect_raises(::Sebas::Plugins::InstallError) { service.enable("confirm-gate") }
      ex.message.to_s.should contain("  - hooks.timer")
      ex.message.to_s.should_not contain("  - cache_store.get")
      rec = service.installer.registry["confirm-gate"]? || raise "registry missing confirm-gate"
      rec.enabled?.should be_false
      rec.approved_capabilities.sort.should eq(["cache_store.get"])
    end
  end

  it "enable_with_confirmation 乱序清单通过并登记全部能力" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      pkg = pack_confirm_package(tmp, "1.0.0", ["cache_store.get", "hooks.timer"])
      service.install_with_confirmation(pkg, ["cache_store.get", "hooks.timer"])
      service.enable_with_confirmation("confirm-gate", ["hooks.timer", "cache_store.get"])
      rec = service.installer.registry["confirm-gate"]? || raise "registry missing confirm-gate"
      rec.enabled?.should be_true
      rec.approved_capabilities.sort.should eq(["cache_store.get", "hooks.timer"])
      service.capability_diff("confirm-gate")[:new].should be_empty
    end
  end

  it "capability_diff 按版本取差集" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      v1 = pack_confirm_package(tmp, "1.0.0", ["cache_store.get"])
      service.install_with_confirmation(v1, ["cache_store.get"])
      service.enable_with_confirmation("confirm-gate", ["cache_store.get"])
      v2 = pack_confirm_package(tmp, "1.1.0", ["cache_store.get", "hooks.timer"])
      service.install_with_confirmation(v2, ["hooks.timer"])
      diff = service.capability_diff("confirm-gate", "1.1.0")
      diff[:new].should eq(["hooks.timer"])
      diff[:already].should eq(["cache_store.get"])
    end
  end

  it "确认清单缺项 → missing 精确且 registry 不变" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      pkg = pack_confirm_package(tmp, "1.0.0", ["cache_store.get", "hooks.timer"])
      service.install_with_confirmation(pkg, ["cache_store.get", "hooks.timer"])
      ex = expect_raises(::Sebas::Plugins::CapabilityConfirmationMismatch) do
        service.enable_with_confirmation("confirm-gate", ["cache_store.get"])
      end
      ex.missing.should eq(["hooks.timer"])
      ex.unexpected.should be_empty
      rec = service.installer.registry["confirm-gate"]? || raise "registry missing confirm-gate"
      rec.enabled?.should be_false
      rec.approved_capabilities.should be_empty
    end
  end

  it "差集为空却传非空清单 → unexpected 拒绝（防盲发全量）" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      pkg = pack_confirm_package(tmp, "1.0.0", ["cache_store.get"])
      service.install_with_confirmation(pkg, ["cache_store.get"])
      service.enable_with_confirmation("confirm-gate", ["cache_store.get"])
      ex = expect_raises(::Sebas::Plugins::CapabilityConfirmationMismatch) do
        service.enable_with_confirmation("confirm-gate", ["cache_store.get", "hooks.timer"])
      end
      ex.missing.should be_empty
      # 差集为空时任何清单项都属盲发（含已批准项），全部进 unexpected
      ex.unexpected.should eq(["cache_store.get", "hooks.timer"])
    end
  end

  it "差集为空且省略清单 → 幂等放行" do
    confirm_tmp do |tmp|
      service = ::Sebas::Plugins::PluginService.new(tmp / "data")
      pkg = pack_confirm_package(tmp, "1.0.0", ["cache_store.get"])
      service.install_with_confirmation(pkg, ["cache_store.get"])
      service.enable_with_confirmation("confirm-gate", ["cache_store.get"])
      service.enable_with_confirmation("confirm-gate")
      (service.installer.registry["confirm-gate"]? || raise "registry missing confirm-gate").enabled?.should be_true
    end
  end
end
