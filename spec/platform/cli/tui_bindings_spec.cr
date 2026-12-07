require "spec"
require "../../../src/platform/config/loader"
require "../../../src/platform/cli/tui_bindings"

# TUI 缺省 agent 解析矩阵（M7.3-WP0 #571；提案 tui-conversational-console.md §2）。
# 纯函数级：不启 gateway，只验「显式 binding > main > 唯一 agent > 报错」与受理判定。
private def tui_bindings_config(yaml : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

private def agents_yaml(ids : Array(String)) : String
  ids.map { |id| "  #{id}:\n    model: fake/chat\n" }.join
end

describe "TUI 缺省 agent 解析（#571）" do
  it "显式 binding 优先于 main 与唯一 agent" do
    config = tui_bindings_config(<<-YAML)
      channels:
        tui:
          accounts:
            - id: local
      agents:
      #{agents_yaml(["main", "ops"])}
      bindings:
        - { channel: tui, account: local, peer: operator, agent: ops }
      YAML
    ::Sebas::Platform::CLI::TuiBindings.resolve(config).should eq("ops")
    ::Sebas::Platform::CLI::TuiBindings.explicit_agent(config).should eq("ops")
  end

  it "无 binding 时优先 main" do
    config = tui_bindings_config(<<-YAML)
      agents:
      #{agents_yaml(["ops", "main", "zoe"])}
      YAML
    ::Sebas::Platform::CLI::TuiBindings.resolve(config).should eq("main")
  end

  it "无 binding 且无 main 时取唯一 agent" do
    config = tui_bindings_config(<<-YAML)
      agents:
      #{agents_yaml(["solo"])}
      YAML
    ::Sebas::Platform::CLI::TuiBindings.resolve(config).should eq("solo")
  end

  it "多 agent 且无 main 时列出候选与 --agent 用法，不静默挑一个" do
    config = tui_bindings_config(<<-YAML)
      agents:
      #{agents_yaml(["alpha", "beta"])}
      YAML
    error = expect_raises(::Sebas::Platform::CLI::TuiBindings::ResolveError) do
      ::Sebas::Platform::CLI::TuiBindings.resolve(config, "operator")
    end
    error.candidates.should eq(["alpha", "beta"])
    error.message.to_s.should contain "alpha, beta"
    error.message.to_s.should contain "--agent"
  end

  it "受理判定：agent 属于配置即可，不再要求 binding" do
    config = tui_bindings_config(<<-YAML)
      agents:
      #{agents_yaml(["main", "ops"])}
      YAML
    bindings = ::Sebas::Platform::CLI::TuiBindings
    bindings.accepts?(config, "operator", "main").should be_true
    bindings.accepts?(config, "operator", "ops").should be_true
    bindings.accepts?(config, "operator", "ghost").should be_false
  end

  it "受理判定：显式 binding 存在时 agent 必须一致（热换防误投）" do
    config = tui_bindings_config(<<-YAML)
      channels:
        tui:
          accounts:
            - id: local
      agents:
      #{agents_yaml(["main", "ops"])}
      bindings:
        - { channel: tui, account: local, peer: operator, agent: main }
      YAML
    bindings = ::Sebas::Platform::CLI::TuiBindings
    bindings.accepts?(config, "operator", "main").should be_true
    bindings.accepts?(config, "operator", "ops").should be_false
  end

  it "会话键集合：默认全部 agent，--agent 时只该条" do
    config = tui_bindings_config(<<-YAML)
      agents:
      #{agents_yaml(["main", "ops"])}
      YAML
    bindings = ::Sebas::Platform::CLI::TuiBindings
    bindings.session_keys(config, "operator").should eq([
      "agent:main:local:tui:operator",
      "agent:ops:local:tui:operator",
    ])
    bindings.session_keys(config, "operator", "ops").should eq(["agent:ops:local:tui:operator"])
  end
end
