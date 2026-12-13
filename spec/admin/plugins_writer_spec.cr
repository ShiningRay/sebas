require "spec"
require "file_utils"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/platform/store/store"

# 插件状态机写命令（M9.7-WP3 #745，契约 plugins-admin.md §4 / §6 / §7）。
#
# 断言落四件事：① install 回执字段与「只落版本不启用」；② 确认清单不匹配
# → 409 且 registry 无变化；③ enable/disable/activate/rollback 的状态迁移与
# 回执（disable 引用只提示、rollback 低 schema → not_compatible）；④ 认证
# 口径（五个写命令都要 token）与未注入 501。
private def pw_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-plugins-writer-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

private def pw_manifest(id : String, version : String, capabilities : Array(String),
                        data_schema : Int32? = nil) : String
  hash = {
    "schema_version" => 1,
    "id"             => id,
    "version"        => version,
    "api_version"    => "1",
    "entrypoint"     => "plugin.rb",
    "provides"       => ["state.gate"],
    "actions"        => [] of String,
    "capabilities"   => capabilities,
    "hooks"          => [] of String,
    "timeout_ms"     => 5000,
  }
  hash["data_schema"] = data_schema if data_schema
  hash.to_json
end

private def pw_package(tmp : Path, version : String, capabilities : Array(String),
                       data_schema : Int32? = nil, id : String = "state-gate") : Path
  src = tmp / "src-#{version}"
  FileUtils.mkdir_p(src)
  File.write(src / "manifest.json", pw_manifest(id, version, capabilities, data_schema))
  File.write(src / "plugin.rb", "# state gate")
  pkg = tmp / "#{id}-#{version}.sebas-plugin"
  ::Sebas::Plugins::Package.pack(src, pkg)
  pkg
end

private def pw_json(result : Sebas::Admin::Service::Result) : JSON::Any
  JSON::Any.new(result.payload || raise "expected payload (status #{result.status}: #{result.error})")
end

private def pw_params(hash : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
  hash
end

private def pw_writer(tmp : Path, config_root : Path? = nil) : Sebas::Admin::Service::PluginsWriter
  service = ::Sebas::Plugins::PluginService.new(tmp / "data")
  Sebas::Admin::Service::PluginsWriter.new(service, config_root)
end

describe "插件状态机写命令 PluginsWriter（M9.7-WP3 #745）" do
  it "install：回执字段齐，只落版本不启用；重复安装幂等 installed true" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      payload = pw_json(writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      })))
      payload["id"].as_s.should eq("state-gate")
      payload["version"].as_s.should eq("1.0.0")
      payload["enabled"].as_bool.should be_false
      payload["installed"].as_bool.should be_true
      payload["new_capabilities"].as_a.map(&.as_s).should eq(["cache_store.get"])
      payload["already_approved"].as_a.should be_empty

      again = pw_json(writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      })))
      again["installed"].as_bool.should be_true
      again["new_capabilities"].as_a.map(&.as_s).should eq(["cache_store.get"])
    end
  end

  it "install：确认清单不匹配 → 409 且 registry 无记录" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get", "hooks.timer"])
      result = writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      result.status.should eq(409)
      payload = pw_json(result)
      payload["code"].as_s.should eq("capability_confirmation_mismatch")
      payload["missing"].as_a.map(&.as_s).should eq(["hooks.timer"])
      payload["unexpected"].as_a.should be_empty
      ::Sebas::Plugins::PluginService.new(tmp / "data").installer.registry["state-gate"]?.should be_nil
    end
  end

  it "enable：确认通过后 active/approved 落 registry；缺确认 → 409" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))

      missing = writer.enable(pw_params({"id" => JSON::Any.new("state-gate")}))
      missing.status.should eq(409)
      pw_json(missing)["missing"].as_a.map(&.as_s).should eq(["cache_store.get"])

      payload = pw_json(writer.enable(pw_params({
        "id"                       => JSON::Any.new("state-gate"),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      })))
      payload["enabled"].as_bool.should be_true
      payload["active_version"].as_s.should eq("1.0.0")
      payload["approved_capabilities"].as_a.map(&.as_s).should eq(["cache_store.get"])
    end
  end

  it "disable：回引用提示（不阻断），enabled false" do
    pw_tmp do |tmp|
      config_root = tmp / "config"
      FileUtils.mkdir_p(config_root)
      File.write(config_root / "agents.yaml", "agents:\n  main:\n    backend: plugin:state-gate\n")
      writer = pw_writer(tmp, config_root)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      writer.enable(pw_params({
        "id"                       => JSON::Any.new("state-gate"),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))

      payload = pw_json(writer.disable(pw_params({"id" => JSON::Any.new("state-gate")})))
      payload["enabled"].as_bool.should be_false
      references = payload["references"].as_a.map(&.as_s)
      references.should_not be_empty
      references.first.should contain("plugin:state-gate")
    end
  end

  it "activate：data_schema 升高走迁移，回执 migrated true；rollback 低 schema → not_compatible" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      v1 = pw_package(tmp, "1.0.0", ["cache_store.get"], data_schema: 0)
      writer.install(pw_params({
        "path"                     => JSON::Any.new(v1.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      writer.enable(pw_params({
        "id"                       => JSON::Any.new("state-gate"),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      v2 = pw_package(tmp, "1.1.0", ["cache_store.get"], data_schema: 1)
      writer.install(pw_params({"path" => JSON::Any.new(v2.to_s)}))

      activated = pw_json(writer.activate(pw_params({
        "id"      => JSON::Any.new("state-gate"),
        "version" => JSON::Any.new("1.1.0"),
      })))
      activated["active_version"].as_s.should eq("1.1.0")
      activated["migrated"].as_bool.should be_true

      rollback = writer.rollback(pw_params({
        "id"      => JSON::Any.new("state-gate"),
        "version" => JSON::Any.new("1.0.0"),
      }))
      rollback.status.should eq(409)
      pw_json(rollback)["code"].as_s.should eq("not_compatible")
    end
  end

  it "未安装 id → 404 not_found" do
    pw_tmp do |tmp|
      result = pw_writer(tmp).enable(pw_params({"id" => JSON::Any.new("nope")}))
      result.status.should eq(404)
      pw_json(result)["code"].as_s.should eq("not_found")
    end
  end

  it "认证口径：五个写命令都要 token；未注入 writer → 501" do
    Sebas::Admin::Service::Commands.auth_required?("plugins.install").should be_true
    Sebas::Admin::Service::Commands.auth_required?("plugins.enable").should be_true
    Sebas::Admin::Service::Commands.auth_required?("plugins.disable").should be_true
    Sebas::Admin::Service::Commands.auth_required?("plugins.activate").should be_true
    Sebas::Admin::Service::Commands.auth_required?("plugins.rollback").should be_true
    Sebas::Admin::Service::Commands.known?("plugins.install").should be_true

    store_dir = Path[Dir.tempdir, "sebas-plugins-writer-commands-#{Random::Secure.hex(4)}"]
    store = Sebas::Platform::Store::Store.new(store_dir / "store.db")
    commands = Sebas::Admin::Service::Commands.new(store, store_dir)
    result = commands.call("plugins.install", {"path" => JSON::Any.new("/tmp/x")})
    (result || raise "expected result").status.should eq(501)
  end

  it "uninstall：被引用 → referenced 409，registry/版本目录/config/data 全部未动" do
    pw_tmp do |tmp|
      config_root = tmp / "config"
      FileUtils.mkdir_p(config_root)
      File.write(config_root / "workflows.yaml", "workflows:\n  - action: plugin:state-gate\n")
      writer = pw_writer(tmp, config_root)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      data_dir = tmp / "data"
      FileUtils.mkdir_p(data_dir / "plugin-config" / "state-gate")
      FileUtils.mkdir_p(data_dir / "plugin-data" / "state-gate")

      result = writer.uninstall(pw_params({"id" => JSON::Any.new("state-gate")}))
      result.status.should eq(409)
      payload = pw_json(result)
      payload["code"].as_s.should eq("referenced")
      payload["references"].as_a.map(&.as_s).first.should contain("plugin:state-gate")
      ::Sebas::Plugins::PluginService.new(data_dir).installer.registry["state-gate"]?.should_not be_nil
      Dir.exists?(data_dir / "plugins" / "installed" / "state-gate").should be_true
      Dir.exists?(data_dir / "plugin-config" / "state-gate").should be_true
      Dir.exists?(data_dir / "plugin-data" / "state-gate").should be_true
    end
  end

  it "uninstall：仍 enabled → enabled 409" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      writer.enable(pw_params({
        "id"                       => JSON::Any.new("state-gate"),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))

      result = writer.uninstall(pw_params({"id" => JSON::Any.new("state-gate")}))
      result.status.should eq(409)
      pw_json(result)["code"].as_s.should eq("enabled")
    end
  end

  it "uninstall：purge 缺 confirm_purge → purge_confirmation_required，目录仍在" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      data_dir = tmp / "data"
      FileUtils.mkdir_p(data_dir / "plugin-config" / "state-gate")
      FileUtils.mkdir_p(data_dir / "plugin-data" / "state-gate")

      result = writer.uninstall(pw_params({
        "id"    => JSON::Any.new("state-gate"),
        "purge" => JSON::Any.new(true),
      }))
      result.status.should eq(409)
      payload = pw_json(result)
      payload["code"].as_s.should eq("purge_confirmation_required")
      payload["scope"].as_a.size.should eq(2)
      Dir.exists?(data_dir / "plugin-config" / "state-gate").should be_true
      Dir.exists?(data_dir / "plugin-data" / "state-gate").should be_true
    end
  end

  it "uninstall：正常卸载移除代码与注册项，保留 config/data" do
    pw_tmp do |tmp|
      writer = pw_writer(tmp)
      pkg = pw_package(tmp, "1.0.0", ["cache_store.get"])
      writer.install(pw_params({
        "path"                     => JSON::Any.new(pkg.to_s),
        "confirm_new_capabilities" => JSON::Any.new([JSON::Any.new("cache_store.get")]),
      }))
      data_dir = tmp / "data"
      FileUtils.mkdir_p(data_dir / "plugin-config" / "state-gate")
      FileUtils.mkdir_p(data_dir / "plugin-data" / "state-gate")

      payload = pw_json(writer.uninstall(pw_params({"id" => JSON::Any.new("state-gate")})))
      payload["removed_code"].as_bool.should be_true
      payload["purged"].as_bool.should be_false
      payload["references"].as_a.should be_empty
      ::Sebas::Plugins::PluginService.new(data_dir).installer.registry["state-gate"]?.should be_nil
      Dir.exists?(data_dir / "plugins" / "installed" / "state-gate").should be_false
      Dir.exists?(data_dir / "plugin-config" / "state-gate").should be_true
      Dir.exists?(data_dir / "plugin-data" / "state-gate").should be_true
    end
  end
end
