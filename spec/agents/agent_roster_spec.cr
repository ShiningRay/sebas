require "spec"
require "../../src/agents/agent_roster"
require "../../src/platform/config/loader"

private def roster_config(yaml : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

describe "Agents::AgentRoster 配置名册纯投影（M12.4-WP2 #1049 E4）" do
  it "按 id 字典序投影四字段，缺省 display_name/category 为 nil、tags 为 []" do
    config = roster_config(<<-YAML
      agents:
        worker: { model: fake/chat }
        main: { model: fake/chat, display_name: Main Agent, category: general, tags: [assistant, triage] }
        alpha: { model: fake/chat, display_name: Alpha, category: ops, tags: [x] }
      YAML
    )

    entries = ::Sebas::Agents::AgentRoster.entries(config.agents)
    entries.map(&.id).should eq(["alpha", "main", "worker"])

    alpha = entries[0]
    alpha.display_name.should eq("Alpha")
    alpha.category.should eq("ops")
    alpha.tags.should eq(["x"])

    main = entries[1]
    main.display_name.should eq("Main Agent")
    main.category.should eq("general")
    main.tags.should eq(["assistant", "triage"])

    worker = entries[2]
    worker.display_name.should be_nil
    worker.category.should be_nil
    worker.tags.should eq([] of String)
  end

  it "空配置返回空数组；tags 为防御性拷贝，修改输出不污染配置" do
    empty = ::Sebas::Platform::Config::Config.new
    ::Sebas::Agents::AgentRoster.entries(empty.agents).should be_empty

    config = roster_config(<<-YAML
      agents:
        main: { model: fake/chat, tags: [a, b] }
      YAML
    )
    before = config.agents["main"].tags.dup
    entries = ::Sebas::Agents::AgentRoster.entries(config.agents)
    entries.first.tags << "mutated"
    config.agents["main"].tags.should eq(before)
  end

  it "不依赖 AgentRegistry/磁盘：仅凭配置哈希即可投影" do
    config = roster_config(<<-YAML
      agents:
        zeta: { model: fake/chat, display_name: Zeta }
        beta: { model: fake/chat, category: ops }
      YAML
    )
    entries = ::Sebas::Agents::AgentRoster.entries(config.agents)
    entries.map(&.id).should eq(["beta", "zeta"])
    entries.map(&.category).should eq(["ops", nil])
  end
end
