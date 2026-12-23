require "spec"
require "../../../src/platform/config/agent_manifest_mapper"

module Sebas
  describe "AgentManifestMapper (M11.2-WP1 #936)" do
    it "maps validated AMF fields to AgentConfig and supports a resolved fallback model" do
      fields = {
        "model"   => YAML::Any.new("fake/chat"),
        "retry"   => YAML.parse("{max_attempts: 2, max_delay_ms: 500}"),
        "tags"    => YAML.parse("[docs, review]"),
        "session" => YAML.parse("{batch_mode: debounce, debounce: {idle_ms: 50}}"),
      }
      config = Platform::Config::AgentManifestMapper.to_agent_config(fields)
      config.model.should eq("fake/chat")
      config.retry.max_attempts.should eq(2)
      config.retry.max_delay_ms.should eq(500)
      config.tags.should eq(["docs", "review"])
      session = config.session.as(Sessions::Scheduling::SessionPolicyConfig)
      session.debounce.as(Sessions::Scheduling::DebouncePolicy).idle_ms.should eq(50_i64)

      without_model = {
        "display_name" => YAML::Any.new("Inherited"),
      }
      unresolved, errors = Platform::Config::AgentManifestMapper.map_fields(without_model)
      unresolved.should be_nil
      errors.should be_empty

      resolved, resolved_errors = Platform::Config::AgentManifestMapper.map_fields(
        without_model, "fake/main")
      resolved_errors.should be_empty
      resolved_config = resolved.as(Platform::Config::AgentConfig)
      resolved_config.model.should eq("fake/main")
      resolved_config.display_name.should eq("Inherited")
      Platform::Config::AgentManifestMapper.to_agent_config(
        without_model, "fake/main").model.should eq("fake/main")
    end

    it "raises located errors for unresolved model and direct unknown fields" do
      unresolved = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestMapper.to_agent_config({
          "display_name" => YAML::Any.new("Inherited"),
        })
      end
      unresolved.message.as(String).should contain("model: is required")

      unknown = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestMapper.to_agent_config({
          "model" => YAML::Any.new("fake/chat"),
          "bogus" => YAML::Any.new(true),
        })
      end
      unknown.message.as(String).should contain("bogus: unknown AgentConfig field")
    end
  end
end
