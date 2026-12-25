require "spec"
require "file_utils"
require "json"
require "../../src/admin/service/commands"
require "../../src/platform/store/store"
require "../../src/platform/config/loader"
require "../../src/agents/agent_roster"

describe "admin agents.list 复用 AgentRoster 纯投影（M12.4-WP2 #1049 E4–E5）" do
  it "回执字段、顺序与形状不变；四公共字段与 AgentRoster.entries 同值" do
    dir = Path[Dir.tempdir, "sebas-admin-roster-spec", "agent-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(dir)
    Dir.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    previous = ::Sebas::Platform::Config::CURRENT.get
    begin
      config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML
        agents:
          worker: { model: fake/chat }
          main: { model: fake/chat, display_name: Main Agent, category: general, tags: [assistant, triage] }
          alpha: { model: fake/chat, display_name: Alpha, category: ops, tags: [x] }
        YAML
      )
      ::Sebas::Platform::Config::CURRENT.set(config)
      commands = ::Sebas::Admin::Service::Commands.new(store, dir)
      result = commands.call("agents.list", {} of String => JSON::Any) || raise "agents.list missing"
      result.status.should eq(200)
      payload = JSON.parse((result.payload || raise "missing payload").to_json)
      agents = payload["agents"].as_a
      roster = ::Sebas::Agents::AgentRoster.entries(config.agents)

      agents.map(&.["id"].as_s).should eq(roster.map(&.id))
      agents.map(&.["id"].as_s).should eq(["alpha", "main", "worker"])
      agents.each_with_index do |entry, index|
        entry.as_h.keys.should eq([
          "id", "origin", "display_name", "model", "category",
          "tags", "avatar", "avatar_kind", "persona", "skills",
        ])
        expected = roster[index]
        entry["id"].as_s.should eq(expected.id)
        entry["display_name"].raw.should eq(expected.display_name)
        entry["category"].raw.should eq(expected.category)
        entry["tags"].as_a.map(&.as_s).should eq(expected.tags)
        entry["origin"].as_s.should eq("config")
        entry["model"].as_s.should eq("fake/chat")
        entry["avatar"]?.try(&.raw).should be_nil
        entry["avatar_kind"]?.try(&.raw).should be_nil
        entry["persona"].raw.should be_nil
        entry["skills"].raw.should be_nil
      end

      alpha = agents[0]
      alpha["display_name"].as_s.should eq("Alpha")
      alpha["category"].as_s.should eq("ops")
      alpha["tags"].as_a.map(&.as_s).should eq(["x"])

      worker = agents[2]
      worker["display_name"].raw.should be_nil
      worker["category"].raw.should be_nil
      worker["tags"].as_a.should be_empty
    ensure
      ::Sebas::Platform::Config::CURRENT.set(previous)
      store.close
      FileUtils.rm_rf(Path[Dir.tempdir, "sebas-admin-roster-spec"])
    end
  end
end
