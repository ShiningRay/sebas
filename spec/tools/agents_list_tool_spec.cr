require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

private module AgentsListSpecSupport
  def self.config(yaml : String) : ::Sebas::Platform::Config::Config
    ::Sebas::Platform::Config::Loader.from_content(yaml)
  end

  def self.with_current(config : ::Sebas::Platform::Config::Config, &)
    previous = ::Sebas::Platform::Config::CURRENT.get
    ::Sebas::Platform::Config::CURRENT.set(config)
    begin
      yield
    ensure
      ::Sebas::Platform::Config::CURRENT.set(previous)
    end
  end

  def self.ctx(store : ::Sebas::Platform::Store::Store,
               ledger : ::Sebas::Tools::EffectsLedger? = nil) : ::Sebas::Tools::ToolContext
    ::Sebas::Tools::ToolContext.new("agent:main:test:email:peer", "test-acc", "evt-roster", store, ledger)
  end

  def self.tmp_store(name : String) : ::Sebas::Platform::Store::Store
    dir = Path[Dir.tempdir, "sebas-agents-list-spec", "#{name}-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(dir)
    Dir.mkdir_p(dir)
    ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  end
end

describe "agents.list 只读名册工具（M12.4-WP2 #1049 E4–E5）" do
  it "E4 结果字段闭集四字段、按 id 升序、缺省 null/[]，无 model/avatar/persona" do
    config = AgentsListSpecSupport.config(<<-YAML
      agents:
        worker: { model: fake/chat }
        main: { model: fake/chat, display_name: Main Agent, category: general, tags: [assistant, triage] }
        alpha: { model: fake/chat, display_name: Alpha, category: ops, tags: [x] }
      YAML
    )
    store = AgentsListSpecSupport.tmp_store("fields")
    begin
      AgentsListSpecSupport.with_current(config) do
        channels = ::Sebas::Channels::Registry.new
        registry = ::Sebas::Tools.default_registry(channels)
        executor = ::Sebas::Tools::Executor.new(registry, channels)
        result = executor.run("agents.list", JSON.parse("{}"), AgentsListSpecSupport.ctx(store))
        result.ok?.should be_true
        parsed = JSON.parse(result.output.to_s)
        parsed.as_h.keys.should eq(["agents"])
        agents = parsed["agents"].as_a
        agents.map(&.["id"].as_s).should eq(["alpha", "main", "worker"])

        agents.each do |item|
          item.as_h.keys.should eq(["id", "display_name", "category", "tags"])
          item.as_h.keys.should_not contain("model")
          item.as_h.keys.should_not contain("avatar")
          item.as_h.keys.should_not contain("avatar_kind")
          item.as_h.keys.should_not contain("persona")
          item.as_h.keys.should_not contain("skills")
        end

        main = agents[1]
        main["display_name"].as_s.should eq("Main Agent")
        main["category"].as_s.should eq("general")
        main["tags"].as_a.map(&.as_s).should eq(["assistant", "triage"])

        worker = agents[2]
        worker["display_name"].raw.should be_nil
        worker["category"].raw.should be_nil
        worker["tags"].as_a.should be_empty
        result.output.to_s.should_not contain("fake/chat")
      end
    ensure
      store.close
      FileUtils.rm_rf(Path[Dir.tempdir, "sebas-agents-list-spec"])
    end
  end

  it "E4 空配置返回精确 {\"agents\":[]}" do
    store = AgentsListSpecSupport.tmp_store("empty")
    begin
      AgentsListSpecSupport.with_current(::Sebas::Platform::Config::Config.new) do
        registry = ::Sebas::Tools.default_registry(::Sebas::Channels::Registry.new)
        tool = registry.find("agents.list") || raise "agents.list not registered"
        result = tool.run(JSON.parse("{}"), AgentsListSpecSupport.ctx(store))
        result.ok?.should be_true
        result.output.to_s.should eq("{\"agents\":[]}")
      end
    ensure
      store.close
      FileUtils.rm_rf(Path[Dir.tempdir, "sebas-agents-list-spec"])
    end
  end

  it "E5 非空/非对象 args → invalid_args / Permanent" do
    store = AgentsListSpecSupport.tmp_store("args")
    begin
      config = AgentsListSpecSupport.config("agents:\n  main: { model: fake/chat }\n")
      AgentsListSpecSupport.with_current(config) do
        channels = ::Sebas::Channels::Registry.new
        registry = ::Sebas::Tools.default_registry(channels)
        executor = ::Sebas::Tools::Executor.new(registry, channels)
        ctx = AgentsListSpecSupport.ctx(store)

        {"agent" => JSON::Any.new("main")}.each do |_, value|
          result = executor.run("agents.list", JSON::Any.new({"agent" => value}), ctx)
          result.ok?.should be_false
          result.code.should eq("invalid_args")
          result.category.should eq(::Sebas::Tools::ErrorCategory::Permanent)
        end

        unknown = executor.run("agents.list", JSON.parse("{\"foo\":1}"), ctx)
        unknown.ok?.should be_false
        unknown.code.should eq("invalid_args")
        unknown.category.should eq(::Sebas::Tools::ErrorCategory::Permanent)

        array = executor.run("agents.list", JSON.parse("[]"), ctx)
        array.ok?.should be_false
        array.code.should eq("invalid_args")
        array.category.should eq(::Sebas::Tools::ErrorCategory::Permanent)
      end
    ensure
      store.close
      FileUtils.rm_rf(Path[Dir.tempdir, "sebas-agents-list-spec"])
    end
  end

  it "E5 元数据：Safe/Low/ReadOnly、source=base、描述含 message_agent；tools.list 标注正确" do
    channels = ::Sebas::Channels::Registry.new
    registry = ::Sebas::Tools.default_registry(channels)
    tool = registry.find("agents.list") || raise "agents.list not registered"
    tool.replay.should eq(::Sebas::Tools::ReplaySemantics::Safe)
    tool.risk.should eq(::Sebas::Tools::Risk::Low)
    tool.side_effect.should eq(::Sebas::Tools::SideEffect::ReadOnly)
    tool.description.should contain("message_agent")
    ::Sebas::Tools::Face.source_of("agents.list").should eq("base")
    registry.describe.should contain("agents.list")

    config = AgentsListSpecSupport.config("agents:\n  main:\n    model: test\n")
    view = ::Sebas::Admin::Service::ToolsView.new(channels, nil, config_provider: -> { config })
    result = view.list({} of String => JSON::Any)
    result.status.should eq(200)
    payload = JSON.parse((result.payload || raise "missing payload").to_json)
    entry = payload["tools"].as_a.find { |item| item["name"].as_s == "agents.list" } || raise "agents.list missing in tools.list"
    entry["included"].as_bool.should be_true
    entry["source"].as_s.should eq("builtin")
    entry["side_effect"].as_s.should eq("read_only")
    entry["risk"].as_s.should eq("low")
    entry["excluded_by"]?.should be_nil
  end

  it "E5 allow 裁剪与前台收窄：default 可见、allow 不含时裁掉、front desk 仅保留只读工具" do
    channels = ::Sebas::Channels::Registry.new
    config = AgentsListSpecSupport.config("agents:\n  main:\n    model: test\n  reception:\n    model: test\n")
    default_face = ::Sebas::Tools::Face.build(channels, nil, config.agents["main"], false, config: config)
    default_face.names.should contain("agents.list")
    default_face.excluded.map(&.name).should_not contain("agents.list")

    allowed_agent = ::Sebas::Platform::Config::AgentConfig.from_yaml(
      "model: test\ntools:\n  allow:\n    - session.read\n")
    restricted = ::Sebas::Tools::Face.build(channels, nil, allowed_agent, false, config: config)
    restricted.names.should eq(["session.read"])
    restricted.excluded.map { |e| {e.name, e.source, e.reason} }.should contain({"agents.list", "base", "tools.allow"})

    only_roster = ::Sebas::Platform::Config::AgentConfig.from_yaml(
      "model: test\ntools:\n  allow:\n    - agents.list\n")
    roster_face = ::Sebas::Tools::Face.build(channels, nil, only_roster, false, config: config)
    roster_face.names.should eq(["agents.list"])

    front = ::Sebas::Tools::Face.build(channels, nil, config.agents["main"], true, config: config)
    front.names.should eq(["session.read", "config.view_self"])
    front.excluded.map { |e| {e.name, e.source, e.reason} }.should contain({"agents.list", "base", "front_desk_narrowed"})

    ::Sebas::Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
    ::Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("agents.list").should be_false
    ::Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY.should eq(["memory.search", "session.read"])
    ::Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY.includes?("agents.list").should be_false
  end

  it "E5 只读无副作用：EffectsLedger 不记账" do
    config = AgentsListSpecSupport.config("agents:\n  main: { model: fake/chat, display_name: Main }\n")
    store = AgentsListSpecSupport.tmp_store("ledger")
    begin
      AgentsListSpecSupport.with_current(config) do
        channels = ::Sebas::Channels::Registry.new
        executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
        ledger = ::Sebas::Tools::EffectsLedger.new
        result = executor.run("agents.list", JSON.parse("{}"), AgentsListSpecSupport.ctx(store, ledger))
        result.ok?.should be_true
        ledger.entries.should be_empty
      end
    ensure
      store.close
      FileUtils.rm_rf(Path[Dir.tempdir, "sebas-agents-list-spec"])
    end
  end
end
