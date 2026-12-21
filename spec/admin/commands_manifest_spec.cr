# spec-external-ok: Admin 命令 67 条表征基线，全部零网络（M10.1-WP1 #1020；
# admin-command-auto-registry.md §Acceptance）。
#
# 门面口径：一律经 Commands#call / known? / auth_required? 断言，不直调
# writer/service——直调测不到 known/call 断链（#1010 实证的 bindings.* 与
# onboarding.verify 两处漂移正因此漏网）。
require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/http/server"

# method+path 基线（从 COMMAND_ROUTES 现状快照锁定；三条 POST 例外
# models.list / models.refresh / plugins.validate 在列——契约禁止按读写
# 语义推断方法）。
MANIFEST = [
  {"accounts.create", "POST", "accounts.create"},
  {"accounts.delete", "POST", "accounts.delete"},
  {"accounts.disable", "POST", "accounts.disable"},
  {"accounts.enable", "POST", "accounts.enable"},
  {"accounts.get", "GET", "accounts.get"},
  {"accounts.list", "GET", "accounts.list"},
  {"accounts.rotate-credential", "POST", "accounts.rotate-credential"},
  {"accounts.status", "GET", "accounts.status"},
  {"accounts.update", "POST", "accounts.update"},
  {"agents.create", "POST", "agents.create"},
  {"agents.list", "GET", "agents.list"},
  {"agents.update", "POST", "agents.update"},
  {"approvals.approve", "POST", "approvals.approve"},
  {"approvals.deny", "POST", "approvals.deny"},
  {"approvals.pending", "GET", "approvals.pending"},
  {"bindings.create", "POST", "bindings.create"},
  {"bindings.list", "GET", "bindings.list"},
  {"bindings.remove", "POST", "bindings.remove"},
  {"channels.probe", "GET", "channels.probe"},
  {"fork", "POST", "fork"},
  {"join", "POST", "join"},
  {"llm.metrics.snapshot", "GET", "llm.metrics.snapshot"},
  {"models.add", "POST", "models.add"},
  {"models.enable", "POST", "models.enable"},
  {"models.list", "POST", "models.list"},
  {"models.refresh", "POST", "models.refresh"},
  {"models.remove", "POST", "models.remove"},
  {"onboarding.begin", "POST", "onboarding.begin"},
  {"onboarding.cancel", "POST", "onboarding.cancel"},
  {"onboarding.poll", "POST", "onboarding.poll"},
  {"onboarding.verify", "POST", "onboarding.verify"},
  {"plugins.activate", "POST", "plugins.activate"},
  {"plugins.disable", "POST", "plugins.disable"},
  {"plugins.enable", "POST", "plugins.enable"},
  {"plugins.get", "GET", "plugins.get"},
  {"plugins.install", "POST", "plugins.install"},
  {"plugins.list", "GET", "plugins.list"},
  {"plugins.rollback", "POST", "plugins.rollback"},
  {"plugins.uninstall", "POST", "plugins.uninstall"},
  {"plugins.validate", "POST", "plugins.validate"},
  {"providers.create", "POST", "providers.create"},
  {"providers.delete", "POST", "providers.delete"},
  {"providers.get", "GET", "providers.get"},
  {"providers.list", "GET", "providers.list"},
  {"providers.rotate-key", "POST", "providers.rotate-key"},
  {"providers.update", "POST", "providers.update"},
  {"recoveries.cancel", "POST", "recoveries.cancel"},
  {"recoveries.resume", "POST", "recoveries.resume"},
  {"recoveries.retry", "POST", "recoveries.retry"},
  {"recoveries.skip", "POST", "recoveries.skip"},
  {"runs.cancel", "POST", "runs.cancel"},
  {"runs.replay", "POST", "runs.replay"},
  {"sessions.ensure", "POST", "sessions.ensure"},
  {"sessions.list", "GET", "sessions.list"},
  {"sessions.read", "GET", "sessions.read"},
  {"skills.list", "GET", "skills.list"},
  {"skills.view", "GET", "skills.view"},
  {"tools.list", "GET", "tools.list"},
  {"tui.input", "POST", "tui.input"},
  {"tui.submissions.get", "GET", "tui.submissions.get"},
  {"workflows.create", "POST", "workflows.create"},
  {"workflows.delete", "POST", "workflows.delete"},
  {"workflows.enable", "POST", "workflows.enable"},
  {"workflows.get", "GET", "workflows.get"},
  {"workflows.list", "GET", "workflows.list"},
  {"workflows.run", "POST", "workflows.run"},
  {"workflows.update", "POST", "workflows.update"},
]

describe Sebas::Admin::Service::Commands do
  it "REGISTRY 恰 67 条且与 name/{method,path} 双索引双向完备（M10.1-WP2 #1021）" do
    registry = Sebas::Admin::Service::Commands::REGISTRY
    registry.size.should eq(67)
    registry.names.uniq.size.should eq(67)
    # 双向完备：name 索引与 {method, path} 路由索引一一对应（HTTP 单源）。
    route_table = registry.route_table
    route_table.size.should eq(67)
    registry.names.each { |cmd| route_table.keys.should contain(cmd) }
    route_table.each_key { |cmd| registry.names.should contain(cmd) }
  end

  it "known? 全集为真；auth_required? 仅 sessions.list 匿名（fail-closed）" do
    Sebas::Admin::Service::Commands::COMMANDS.each do |cmd|
      Sebas::Admin::Service::Commands.known?(cmd).should be_true
      expected = cmd == "sessions.list" ? false : true
      Sebas::Admin::Service::Commands.auth_required?(cmd).should eq(expected)
    end
    Sebas::Admin::Service::Commands.known?("nonexistent.command").should be_false
    Sebas::Admin::Service::Commands.auth_required?("nonexistent.command").should be_true
  end

  it "method+path 基线：67 条逐一与快照一致（POST 例外三条在列）" do
    table = Sebas::Admin::Service::Commands::REGISTRY.route_table
    MANIFEST.each do |cmd, method, _command|
      entry = table[cmd]?
      entry.should_not be_nil
      entry.try(&.[0]).should eq(method)
      entry.try(&.[1]).should eq("/api/v1/#{cmd}")
    end
    table["models.list"].try(&.[0]).should eq("POST")
    table["models.refresh"].try(&.[0]).should eq("POST")
    table["plugins.validate"].try(&.[0]).should eq("POST")
  end

  it "门面 call：未知命令 nil；未装配 bindings.list / onboarding.verify 返回 501（known/call 一致性修复证据）" do
    dir = Path[Dir.tempdir, "sebas-cmds-manifest-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(dir)
    store = Sebas::Platform::Store::Store.new(dir / "store.db")
    commands = Sebas::Admin::Service::Commands.new(store, dir)

    commands.call("nonexistent.command", {} of String => JSON::Any).should be_nil
    # 修复前：known?("bindings.list") == false 但 call 可达 501——known/call 断链。
    # 修复后：known 为真且未装配仍 501（命令存在、依赖未装配不得退化 unknown）。
    # M10.1-WP2 #1021：known/auth/call 只读同一 REGISTRY（修复后口径复验）。
    Sebas::Admin::Service::Commands.known?("bindings.list").should be_true
    result = commands.call("bindings.list", {} of String => JSON::Any)
    result.should_not be_nil
    result.try(&.status).should eq(501)

    Sebas::Admin::Service::Commands.known?("onboarding.verify").should be_true
    # 修复前：dispatch 落 else 报 400 unknown onboarding command——verify 断链。
    # 修复后：未装配 service 仍 501（而非 400 unknown）。
    unwired = Sebas::Admin::Service::Commands.new(store, dir)
    verify_result = unwired.call("onboarding.verify", {"attempt_id" => JSON::Any.new("a"), "code" => JSON::Any.new("1234")})
    verify_result.should_not be_nil
    verify_result.try(&.status).should eq(501)
    FileUtils.rm_rf(dir)
  end

  it "门面 call 参数错误：形状校验走 invalid（不因传输分叉）" do
    dir = Path[Dir.tempdir, "sebas-cmds-manifest-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(dir)
    store = Sebas::Platform::Store::Store.new(dir / "store.db")
    commands = Sebas::Admin::Service::Commands.new(store, dir)
    result = commands.call("channels.probe", {} of String => JSON::Any)
    result.should_not be_nil
    [400, 501].should contain(result.try(&.status))
    FileUtils.rm_rf(dir)
  end
end

describe Sebas::Admin::Service::Commands do
  describe "只读域直调迁移（M10.1-WP3 #1022）" do
    it "已迁只读命令不再走 call_legacy（分支删除 → call_legacy 返回 nil）" do
      dir = Path[Dir.tempdir, "sebas-cmds-readonly-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      # 行为差异断言：call 正常（registry 直调），call_legacy 分支已删（nil）。
      ["agents.list", "sessions.list", "approvals.pending", "workflows.list",
       "tools.list", "skills.list", "providers.list", "models.list",
       "plugins.list", "accounts.list", "accounts.get", "accounts.status",
       "bindings.list"].each do |cmd|
        Sebas::Admin::Service::Commands::COMMANDS.should contain(cmd)
        # registry 直调路径仍在（未装配 501 或正常载荷）
        via_registry = commands.call(cmd, {} of String => JSON::Any)
        via_registry.should_not be_nil
        # legacy 分支已删（读命令不再有字符串二次分派入口）
        via_legacy = commands.call_legacy(cmd, {} of String => JSON::Any)
        via_legacy.should be_nil
      end
      FileUtils.rm_rf(dir)
    end

    it "sessions.list 与 models.list 代表性双传输形状不漂移" do
      dir = Path[Dir.tempdir, "sebas-cmds-readonly-shape-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      # sessions.list：匿名读（未装配上下文返回空列表形状，不 404/unknown）
      sessions = commands.call("sessions.list", {} of String => JSON::Any)
      sessions.should_not be_nil
      sessions.try(&.status).should eq(200)
      # models.list：POST 例外只读（未装配 provider service → 501，不退化）
      models = commands.call("models.list", {} of String => JSON::Any)
      models.should_not be_nil
      [200, 501].should contain(models.try(&.status))
      FileUtils.rm_rf(dir)
    end
  end
end
