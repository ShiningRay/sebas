require "spec"
require "file_utils"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/platform/store/store"

# plugins 只读视图（M9.7-WP1 #743，契约 plugins-admin.md §4）。
#
# 断言落四件事：① `plugins.list` 形状与 `PluginService#list` 一一对应（按 id
# 升序、字段齐）；② `plugins.get` 附每版本 manifest 摘要，未安装 404；③
# `plugins.validate` 合法/非法三态（缺 manifest、非法 manifest、非白名单条目），
# 不写盘；④ 认证口径——`plugins.validate` token，`list`/`get` 匿名；未注入视图
# 501，注入后与直调同形。
private def plugins_view_dir : Path
  Path[Dir.tempdir].join("sebas-plugins-view-#{Random::Secure.hex(6)}")
end

private def plugins_view_manifest(id : String = "echo", version : String = "1.0.0",
                                  capabilities : Array(String) = ["test.echo", "test.fail"],
                                  hooks : Array(String) = [] of String) : String
  {
    "schema_version" => 1,
    "id"             => id,
    "version"        => version,
    "api_version"    => "1",
    "actions"        => ["ping"],
    "capabilities"   => capabilities,
    "hooks"          => hooks,
    "timeout_ms"     => 5000,
  }.to_json
end

# 直接铺 registry + 版本目录：只读视图不关心安装过程，绕开包/zip 管线。
private def plugins_view_install(data_dir : Path, id : String = "echo", version : String = "1.0.0",
                                 manifest : String = plugins_view_manifest) : Nil
  version_dir = data_dir / "plugins" / "installed" / id / "versions" / version
  FileUtils.mkdir_p(version_dir)
  File.write(version_dir / "manifest.json", manifest)
  registry = {
    "schema_version" => 1,
    id               => {
      "schema_version" => 1,
      "versions"       => {
        version => {
          "sha256"          => "a" * 64,
          "manifest_sha256" => "b" * 64,
          "api_version"     => "1",
          "capabilities"    => ["test.echo", "test.fail"],
          "installed_at"    => "2026-12-13T00:00:00Z",
        },
      },
      "active_version"        => nil,
      "enabled"               => false,
      "approved_capabilities" => ["test.echo"],
    },
  }
  FileUtils.mkdir_p(data_dir / "plugins")
  File.write(data_dir / "plugins" / "registry.json", registry.to_json)
end

private def plugins_view_json(result : Sebas::Admin::Service::Result) : JSON::Any
  JSON::Any.new(result.payload || raise "expected payload (status #{result.status}: #{result.error})")
end

private def plugins_view_commands(view : Sebas::Admin::Service::PluginsView?) : Sebas::Admin::Service::Commands
  store_dir = plugins_view_dir
  store = Sebas::Platform::Store::Store.new(store_dir / "store.db")
  commands = Sebas::Admin::Service::Commands.new(store, store_dir)
  commands.plugins_view = view
  commands
end

describe "plugins 只读视图 PluginsView（M9.7-WP1 #743）" do
  it "list 按 id 升序，字段与 PluginService#list 一一对应" do
    data_dir = plugins_view_dir
    plugins_view_install(data_dir)
    service = Sebas::Plugins::PluginService.new(data_dir)
    view = Sebas::Admin::Service::PluginsView.new(service)

    payload = plugins_view_json(view.list({} of String => JSON::Any))
    plugins = payload["plugins"].as_a
    plugins.size.should eq(1)
    entry = plugins[0]
    entry["id"].as_s.should eq("echo")
    entry["versions"].as_a.map(&.as_s).should eq(["1.0.0"])
    entry["active"].raw.should be_nil
    entry["enabled"].as_bool.should be_false
    entry["approved_capabilities"].as_a.map(&.as_s).should eq(["test.echo"])
  end

  it "get 附每版本 manifest 摘要；未安装 id 404" do
    data_dir = plugins_view_dir
    plugins_view_install(data_dir, manifest: plugins_view_manifest(hooks: ["gateway.start"]))
    view = Sebas::Admin::Service::PluginsView.new(Sebas::Plugins::PluginService.new(data_dir))

    payload = plugins_view_json(view.get({"id" => JSON::Any.new("echo")}))
    detail = payload["version_details"].as_a[0]
    detail["version"].as_s.should eq("1.0.0")
    detail["api_version"].as_s.should eq("1")
    detail["capabilities"].as_a.map(&.as_s).should eq(["test.echo", "test.fail"])
    detail["hooks"].as_a.map(&.as_s).should eq(["gateway.start"])
    detail["entry"].raw.should be_nil
    detail["sha256"].as_s.should eq("a" * 64)

    missing = view.get({"id" => JSON::Any.new("nope")})
    missing.status.should eq(404)
    (missing.error || raise "expected error").should contain("not_found")
  end

  it "validate 合法包：valid true 且不写盘" do
    dir = plugins_view_dir
    FileUtils.mkdir_p(dir)
    File.write(dir / "manifest.json", plugins_view_manifest)
    File.write(dir / "plugin.rb", "# echo")
    view = Sebas::Admin::Service::PluginsView.new(Sebas::Plugins::PluginService.new(plugins_view_dir))

    payload = plugins_view_json(view.validate({"path" => JSON::Any.new(dir.to_s)}))
    payload["valid"].as_bool.should be_true
    payload["id"].as_s.should eq("echo")
    payload["version"].as_s.should eq("1.0.0")
    payload["errors"].as_a.should be_empty
    Dir.children(dir.to_s).sort.should eq(["manifest.json", "plugin.rb"])
  end

  it "validate 非法包三态：缺 manifest、非法 manifest、非白名单条目" do
    view = Sebas::Admin::Service::PluginsView.new(Sebas::Plugins::PluginService.new(plugins_view_dir))

    no_manifest = plugins_view_dir
    FileUtils.mkdir_p(no_manifest)
    missing = plugins_view_json(view.validate({"path" => JSON::Any.new(no_manifest.to_s)}))
    missing["valid"].as_bool.should be_false
    missing["errors"].as_a.map(&.as_s).first.should contain("manifest.json not found")

    bad_manifest = plugins_view_dir
    FileUtils.mkdir_p(bad_manifest)
    File.write(bad_manifest / "manifest.json", %({"schema_version":1,"id":"Bad ID","version":"1.0.0","api_version":"1"}))
    invalid = plugins_view_json(view.validate({"path" => JSON::Any.new(bad_manifest.to_s)}))
    invalid["valid"].as_bool.should be_false
    invalid["errors"].as_a.map(&.as_s).first.should contain("manifest id")

    extra = plugins_view_dir
    FileUtils.mkdir_p(extra)
    File.write(extra / "manifest.json", plugins_view_manifest)
    File.write(extra / "notes.txt", "x")
    polluted = plugins_view_json(view.validate({"path" => JSON::Any.new(extra.to_s)}))
    polluted["valid"].as_bool.should be_false
    polluted["errors"].as_a.map(&.as_s).first.should contain("non-whitelist entries: notes.txt")
  end

  it "validate 缺 path → 400；未注入视图 → 501" do
    commands = plugins_view_commands(nil)
    (commands.call("plugins.validate", {} of String => JSON::Any) || raise "expected result").status.should eq(501)

    data_dir = plugins_view_dir
    plugins_view_install(data_dir)
    view = Sebas::Admin::Service::PluginsView.new(Sebas::Plugins::PluginService.new(data_dir))
    commands = plugins_view_commands(view)
    (commands.call("plugins.validate", {} of String => JSON::Any) || raise "expected result").status.should eq(400)
  end

  it "Commands 注入后与直调同形" do
    data_dir = plugins_view_dir
    plugins_view_install(data_dir)
    view = Sebas::Admin::Service::PluginsView.new(Sebas::Plugins::PluginService.new(data_dir))
    commands = plugins_view_commands(view)

    direct = plugins_view_json(view.list({} of String => JSON::Any))
    via = commands.call("plugins.list", {} of String => JSON::Any) || raise "expected result"
    via.status.should eq(200)
    JSON::Any.new(via.payload || raise "expected payload").should eq(direct)
  end

  it "认证口径：非白名单命令一律要 token（读收紧，仅 sessions.list 匿名）" do
    Sebas::Admin::Service::Commands.auth_required?("plugins.validate").should be_true
    Sebas::Admin::Service::Commands.auth_required?("plugins.list").should be_true
    Sebas::Admin::Service::Commands.auth_required?("plugins.get").should be_true
    Sebas::Admin::Service::Commands.auth_required?("sessions.list").should be_false
    Sebas::Admin::Service::Commands.known?("plugins.list").should be_true
    Sebas::Admin::Service::Commands.known?("plugins.get").should be_true
  end
end
