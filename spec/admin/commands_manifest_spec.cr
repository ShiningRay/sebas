# spec-external-ok: Admin 命令 85 条表征基线，全部零网络（M10.1-WP1 #1020；
# admin-command-auto-registry.md §Acceptance）。
#
# 门面口径：一律经 Commands#call / known? / auth_required? 断言，不直调
# writer/service——直调测不到 known/call 断链（#1010 实证的 bindings.* 与
# onboarding.verify 两处漂移正因此漏网）。
require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/sebas"
require "../../src/orchestration/recovery_dispatcher"
require "../../src/tools/executor"
require "../../src/channels/registry"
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
  {"agents.get", "GET", "agents.get"},
  {"agents.import", "POST", "agents.import"},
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
  {"inbound.drops.list", "GET", "inbound.drops.list"},
  {"join", "POST", "join"},
  {"llm.metrics.snapshot", "GET", "llm.metrics.snapshot"},
  {"mcp.bridge.tools.list", "GET", "mcp.bridge.tools.list"},
  {"mcp.calls.get", "GET", "mcp.calls.get"},
  {"mcp.servers.get", "GET", "mcp.servers.get"},
  {"mcp.servers.list", "GET", "mcp.servers.list"},
  {"memory.entries.list", "GET", "memory.entries.list"},
  {"memory.list", "GET", "memory.list"},
  {"memory.read", "GET", "memory.read"},
  {"memory.status", "GET", "memory.status"},
  {"memory.write", "POST", "memory.write"},
  {"messages.send", "POST", "messages.send"},
  {"metrics.hooks", "GET", "metrics.hooks"},
  {"models.add", "POST", "models.add"},
  {"models.enable", "POST", "models.enable"},
  {"models.list", "POST", "models.list"},
  {"models.refresh", "POST", "models.refresh"},
  {"models.remove", "POST", "models.remove"},
  {"notices.broadcast", "POST", "notices.broadcast"},
  {"notices.list", "GET", "notices.list"},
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
  {"sessions.search", "GET", "sessions.search"},
  {"sessions.segments", "GET", "sessions.segments"},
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
  it "REGISTRY 恰 85 条且与 name/{method,path} 双索引双向完备（M10.1-WP2 #1021；M12.2-WP3 #1028 并入 metrics.hooks；M12.3-WP3 #1040 并入 inbound.drops.list；#1057 并入 agents.get；#1259 并入 memory.entries.list；M12.6-WP3 #1067 并入 notices.broadcast/notices.list；M12.10-WP1 #1168 并入 sessions.segments；M12.5-WP4 #1058 并入 messages.send）" do
    registry = Sebas::Admin::Service::Commands::REGISTRY
    registry.size.should eq(85)
    registry.names.uniq.size.should eq(85)
    # 双向完备：name 索引与 {method, path} 路由索引一一对应（HTTP 单源）。
    route_table = registry.route_table
    route_table.size.should eq(85)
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

  it "method+path 基线：85 条逐一与快照一致（POST 例外三条在列）" do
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
    it "已迁只读命令 registry 直调唯一路径（M10.1-WP3；WP4 后 call_legacy 已删除）" do
      dir = Path[Dir.tempdir, "sebas-cmds-readonly-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      # 13 条已迁只读命令：registry 直调路径正常（未装配 501 或正常载荷）。
      ["agents.list", "sessions.list", "approvals.pending", "workflows.list",
       "tools.list", "skills.list", "providers.list", "models.list",
       "plugins.list", "accounts.list", "accounts.get", "accounts.status",
       "bindings.list"].each do |cmd|
        Sebas::Admin::Service::Commands::COMMANDS.should contain(cmd)
        via_registry = commands.call(cmd, {} of String => JSON::Any)
        via_registry.should_not be_nil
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

describe Sebas::Admin::Service::Commands do
  describe "写域直调迁移与破坏性 fallback 修复（M10.1-WP4 #1023）" do
    it "plugins.uninstall 真样例：writer 被调且路径经 handler 直调" do
      dir = Path[Dir.tempdir, "sebas-cmds-wp4-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      spy = SpyPluginsWriter.new
      commands.plugins_writer = spy
      result = commands.call("plugins.uninstall", {} of String => JSON::Any)
      result.should_not be_nil
      spy.calls.should eq(["uninstall"])
      FileUtils.rm_rf(dir)
    end

    it "plugins 未知 action 不触发破坏性 writer（else 默认 uninstall 已修复）" do
      dir = Path[Dir.tempdir, "sebas-cmds-wp4-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      spy = SpyPluginsWriter.new
      commands.plugins_writer = spy
      # 未知 action 经 handler 显式绑定进 dispatch（registry 只收合法命令名，
      # 未知整命令 call 返回 nil）——dispatch 层 else invalid 拦截。
      result = commands.plugins_write("plugins.unknown-action", {} of String => JSON::Any)
      result.should_not be_nil
      result.try(&.status).should eq(400)
      (result.try(&.error) || "").should contain("unknown plugins command")
      spy.calls.size.should eq(0) # 未触发任何 writer 方法（含 uninstall）
      FileUtils.rm_rf(dir)
    end

    it "recoveries 四 action 真样例：resume/retry/skip/cancel 各达 writer" do
      dir = Path[Dir.tempdir, "sebas-cmds-wp4-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      spy = SpyRecoveryWriter.new
      commands.recovery_writer = spy
      params = {"recovery_id" => JSON::Any.new("rec-1"), "operator" => JSON::Any.new("tester")}
      ["resume", "retry", "skip", "cancel"].each do |action|
        commands.call("recoveries.#{action}", params)
      end
      spy.calls.should eq(["resume", "retry", "skip", "cancel"])
      FileUtils.rm_rf(dir)
    end

    it "recoveries 未知 action 不触发破坏性 writer（else 默认 cancel 已修复）" do
      dir = Path[Dir.tempdir, "sebas-cmds-wp4-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      spy = SpyRecoveryWriter.new
      commands.recovery_writer = spy
      params = {"recovery_id" => JSON::Any.new("rec-1"), "operator" => JSON::Any.new("tester")}
      result = commands.recoveries_write("unknown-action", params)
      result.should_not be_nil
      result.try(&.status).should eq(400)
      (result.try(&.error) || "").should contain("unknown recoveries action")
      spy.calls.size.should eq(0) # 四个 action 均未触发
      FileUtils.rm_rf(dir)
    end
  end
end

# spy writer：记录被调方法名（构造不调 super——只满足继承形状）。
class SpyPluginsWriter < Sebas::Admin::Service::PluginsWriter
  getter calls = [] of String

  def initialize
    super(Sebas::Plugins::PluginService.new(Path[Dir.tempdir, "sebas-spy-plugins-8f08c060"]))
  end

  {% for m in %w[install enable disable activate rollback uninstall] %}
    def {{ m.id }}(params : Hash(String, JSON::Any)) : Sebas::Admin::Service::Result
      calls << {{ m }}
      Sebas::Admin::Service::Result.ok
    end
  {% end %}
end

class SpyRecoveryWriter < Sebas::Admin::Service::RecoveryWriteService
  getter calls = [] of String

  def initialize
    # spy 覆盖全部四方法，父类状态（engine/dispatcher）不会被动用；
    # 构造传轻量真对象以满足非空 ivar（借用 recovery_writer_spec 同款形状）。
    store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-spy-rec-#{Random::Secure.hex(4)}"] / "store.db")
    engine = ::Sebas::Orchestration::Engine.new(store,
      ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new),
      ledger: ::Sebas::Orchestration::Ledger.new(store))
    dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine,
      ::Sebas::Orchestration::Ledger.new(store), clock: -> { Time.utc }, jitter: -> { 0.0 })
    super(store, engine, dispatcher)
  end

  {% for m in %w[resume retry skip cancel] %}
    def {{ m.id }}(recovery_id : String, operator : String) : Sebas::Admin::Service::Result
      calls << {{ m }}
      Sebas::Admin::Service::Result.ok
    end
  {% end %}
end

describe Sebas::Admin::Service::Commands do
  describe "执行体拆域（M10.1-WP5 #1024）" do
    it "三执行体 module 经 include 生效：读/写/流程代表方法在 Commands 实例可见" do
      dir = Path[Dir.tempdir, "sebas-cmds-split-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      store = Sebas::Platform::Store::Store.new(dir / "store.db")
      commands = Sebas::Admin::Service::Commands.new(store, dir)
      # 读域（command_executors）与写域（writes/flows）代表方法抽样断言——
      # 拆域后 Commands 组合根 164 行，方法经 include mixin 仍全部可达。
      commands.responds_to?(:sessions_list).should be_true
      commands.responds_to?(:accounts_status).should be_true
      commands.responds_to?(:accounts_dispatch).should be_true
      commands.responds_to?(:providers_write).should be_true
      commands.responds_to?(:workflows_run).should be_true
      commands.responds_to?(:agents_create).should be_true
      commands.responds_to?(:approvals_decide).should be_true
      commands.responds_to?(:tui_dispatch).should be_true
      commands.responds_to?(:fork_join).should be_true
      commands.responds_to?(:metrics_snapshot).should be_true
      FileUtils.rm_rf(dir)
    end
  end
end
