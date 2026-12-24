require "spec"
require "../../../src/platform/config/agent_manifest_parser"

module Sebas
  describe "AMF compaction.token mapping (M11.6-WP1 #980)" do
    it "maps the token block through the single AgentConfig mapper" do
      manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, filename_id: "writer")
        amf: v1
        id: writer
        model: fake/chat
        compaction:
          token:
            enabled: false
            ratio: 0.5
            context_window: 100000
            threshold_tokens: 50000
            models:
              "fake/chat":
                context_window: 200000
                threshold_tokens: 150000
        YAML
      config = manifest.to_agent_config
      compaction = config.compaction.as(Platform::Config::CompactionConfig)
      token = compaction.token.as(Platform::Config::CompactionTokenConfig)
      token.enabled.should be_false
      token.ratio.should eq(0.5)
      token.context_window.should eq(100000)
      token.threshold_tokens.should eq(50000)
      models = token.models.as(Hash(String, Platform::Config::CompactionTokenModelConfig))
      models["fake/chat"].context_window.should eq(200000)
      models["fake/chat"].threshold_tokens.should eq(150000)
    end

    it "rejects unknown fields under compaction.token" do
      ex = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(<<-YAML, filename_id: "writer")
          amf: v1
          id: writer
          model: fake/chat
          compaction:
            token:
              mystery: true
          YAML
      end
      ex.message.to_s.should contain("compaction.token.mystery: unknown field")
    end
  end
end
