require "spec"
require "../../../src/platform/config/agent_manifest_parser"
require "../../../src/agents/agent_admin"

module Sebas
  describe "AMF v1 parser (M11.2-WP1 #936)" do
    it "strict import parses the closed AgentConfig set and preserves metadata" do
      yaml = <<-YAML
        amf: v1
        id: writer
        source: community
        model: fake/chat
        provider: fake
        fallbacks:
          - model: fake/backup
            provider: fake
        retry:
          max_attempts: 4
          initial_delay_ms: 250
          max_delay_ms: 2000
        display_name: Writer
        avatar: "https://example.test/avatar.png"
        memory:
          window: 12
        tools:
          allow: [read_file, write_file]
        skills: [code-review]
        session:
          batch_mode: debounce
          debounce:
            idle_ms: 1200
            flush_on_turn_end: false
            group_by: chat
          queue:
            max_pending_batches: 8
          steer:
            enabled: true
            max_pending_messages: 4
        category: writing
        tags: [docs, review]
        compaction:
          prefix_segments: 4
          idle:
            enabled: true
            idle_after: 30m
            min_tokens: 2000
        persona: |
          You write clear docs.
        YAML

      manifest = Platform::Config::AgentManifestParser.parse(yaml,
        source: "agents.d/writer.yml")
      manifest.id.should eq("writer")
      manifest.amf.should eq("v1")
      manifest.origin.should eq("agents.d/writer.yml")
      manifest.source.should eq("community")
      manifest.persona.kind.should eq(Platform::Config::AgentManifest::Persona::Kind::Inline)
      manifest.persona.persona.should eq("You write clear docs.")

      config = manifest.config.as(Platform::Config::AgentConfig)
      config.model.should eq("fake/chat")
      config.provider.should eq("fake")
      config.fallbacks.first.model.should eq("fake/backup")
      config.fallbacks.first.provider.should eq("fake")
      config.retry.max_attempts.should eq(4)
      config.retry.initial_delay_ms.should eq(250)
      config.retry.max_delay_ms.should eq(2000)
      config.display_name.should eq("Writer")
      config.memory.as(Platform::Config::MemoryConfig).window.should eq(12)
      config.tools.as(Platform::Config::ToolsConfig).allow.should eq(["read_file", "write_file"])
      config.skills.should eq(["code-review"])
      session = config.session.as(Sessions::Scheduling::SessionPolicyConfig)
      debounce = session.debounce.as(Sessions::Scheduling::DebouncePolicy)
      session.batch_mode.should eq("debounce")
      debounce.idle_ms.should eq(1200_i64)
      debounce.flush_on_turn_end.should be_false
      session.queue.as(Sessions::Scheduling::QueuePolicy).max_pending_batches.should eq(8_i64)
      session.steer.as(Sessions::Scheduling::SteerPolicy).enabled.should be_true
      config.category.should eq("writing")
      config.tags.should eq(["docs", "review"])
      compaction = config.compaction.as(Platform::Config::CompactionConfig)
      idle = compaction.idle.as(Platform::Config::CompactionIdleConfig)
      compaction.prefix_segments.should eq(4)
      idle.idle_after.should eq("30m")
      idle.min_tokens.should eq(2000)
      manifest.to_agent_config.model.should eq("fake/chat")

      normalized = YAML.parse(manifest.to_normalized_yaml)
      normalized["amf"].as_s.should eq("v1")
      normalized["id"].as_s.should eq("writer")
      normalized["source"].as_s.should eq("community")
      normalized["model"].as_s.should eq("fake/chat")
      normalized["display_name"].as_s.should eq("Writer")
      normalized.as_h.has_key?(YAML::Any.new("persona")).should be_false
    end

    it "requires amf v1 in strict import mode and rejects governance fields there" do
      missing = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse("id: writer\nmodel: fake/chat\n",
          source: "agents.d/writer.yml")
      end
      missing.message.as(String).should contain("agents.d/writer.yml#writer.amf: is required")

      v2 = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse("amf: v2\nid: writer\nmodel: fake/chat\n",
          source: "agents.d/writer.yml")
      end
      v2.message.as(String).should contain("agents.d/writer.yml#writer.amf: must be v1")

      governance = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(
          "amf: v1\nid: writer\nmodel: fake/chat\ntemplate_version: v1\n",
          source: "agents.d/writer.yml")
      end
      governance.message.as(String).should contain("#writer.template_version: unknown field")
    end

    it "rejects credential fields, unknown top-level keys, and unknown nested keys" do
      yaml = <<-YAML
        amf: v1
        id: writer
        model: fake/chat
        api_key: secret
        provider_ref: other
        mystery: true
        memory:
          window: 10
          extra: 1
        tools:
          allow: [read]
          hidden: true
        retry:
          max_attempts: 2
          mystery: 1
        session:
          debounce:
            idle_ms: 100
            bogus: 1
        fallbacks:
          - model: fake/backup
            temperature: 0.2
        compaction:
          idle:
            bogus: true
        YAML
      error = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(yaml, source: "agents.d/writer.yml")
      end
      message = error.message.as(String)
      message.should contain("#writer.api_key: field is not allowed in AMF")
      message.should contain("#writer.provider_ref: field is not allowed in AMF")
      message.should contain("#writer.mystery: unknown field")
      message.should contain("#writer.memory.extra: unknown field")
      message.should contain("#writer.tools.hidden: unknown field")
      message.should contain("#writer.retry.mystery: unknown field")
      message.should contain("#writer.session.debounce.bogus: unknown field")
      message.should contain("#writer.fallbacks[0].temperature: unknown field")
      message.should contain("#writer.compaction.idle.bogus: unknown field")
    end

    it "enforces persona four-way exclusivity and locates conflicting fields" do
      conflict = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
          amf: v1
          id: writer
          model: fake/chat
          template: base
          persona: inline
          persona_file: SOUL.md
          persona_patch: extra
          YAML
      end
      message = conflict.message.as(String)
      message.should contain("#writer.template: conflicts with persona, persona_file")
      message.should contain("#writer.persona: conflicts with template, persona_file")
      message.should contain("#writer.persona_file: conflicts with template, persona")

      patch_only = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
          amf: v1
          id: writer
          model: fake/chat
          persona_patch: extra
          YAML
      end
      patch_only.message.as(String).should contain("#writer.persona_patch: requires template")

      template_manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        template: base
        persona_patch: extra
        YAML
      template_manifest.persona.kind.should eq(Platform::Config::AgentManifest::Persona::Kind::Template)
      template_manifest.persona.template.should eq("base")
      template_manifest.persona.persona_patch.should eq("extra")

      file_manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        persona_file: SOUL.md
        YAML
      file_manifest.persona.kind.should eq(Platform::Config::AgentManifest::Persona::Kind::File)
      file_manifest.persona.persona_file.should eq("SOUL.md")

      default_manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        YAML
      default_manifest.persona.kind.should eq(Platform::Config::AgentManifest::Persona::Kind::Default)
    end

    it "validates id syntax, length, filename id match, and shared AgentAdmin constants" do
      manifest = Platform::Config::AgentManifestParser.parse("amf: v1\nmodel: fake/chat\n",
        source: "agents.d/writer.yml", filename_id: "writer")
      manifest.id.should eq("writer")

      mismatch = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse("amf: v1\nid: other\nmodel: fake/chat\n",
          filename_id: "writer")
      end
      mismatch.message.as(String).should contain("#other.id: must match filename id 'writer'")

      ["Bad", "-bad", "bad id", "a" * 65].each do |bad_id|
        error = expect_raises(Platform::Config::AgentManifestError) do
          Platform::Config::AgentManifestParser.parse(
            "amf: v1\nid: #{bad_id}\nmodel: fake/chat\n", source: "agents.d/bad.yml")
        end
        error.message.as(String).should contain(".id: must match")
      end

      Platform::Config::AgentManifestParser::ID_PATTERN.source.should eq(
        Agents::AgentAdmin::ID_PATTERN.source)
      Platform::Config::AgentManifestParser::ID_MAX_SIZE.should eq(
        Agents::AgentAdmin::ID_MAX_SIZE)
    end

    it "parses shape B batches with shared version and rejects duplicate or missing ids" do
      manifests = Platform::Config::AgentManifestParser.parse_batch(<<-YAML,
        amf: v1
        agents:
          - id: alpha
            model: fake/a
          - id: beta
            amf: v1
            persona: beta soul
        YAML
        source: "agents.d/manifest.yml")
      manifests.map(&.id).should eq(["alpha", "beta"])
      manifests[0].amf.should eq("v1")
      manifests[1].config.should be_nil
      manifests[1].persona.kind.should eq(Platform::Config::AgentManifest::Persona::Kind::Inline)

      missing_id = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse_batch(<<-YAML, source: "agents.d/manifest.yml")
          amf: v1
          agents:
            - model: fake/a
          YAML
      end
      missing_id.message.as(String).should contain("#agents[0].id: is required")

      duplicate = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse_batch(<<-YAML, source: "agents.d/manifest.yml")
          amf: v1
          agents:
            - id: alpha
              model: fake/a
            - id: alpha
              model: fake/b
          YAML
      end
      duplicate.message.as(String).should contain("#alpha.id: duplicates an earlier agent id")

      missing_version = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse_batch(<<-YAML, source: "agents.d/manifest.yml")
          agents:
            - id: alpha
              model: fake/a
          YAML
      end
      missing_version.message.as(String).should contain("#<manifest>.amf: is required")

      unknown_top = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse_batch(<<-YAML, source: "agents.d/manifest.yml")
          amf: v1
          api_key: secret
          agents: []
          YAML
      end
      unknown_top.message.as(String).should contain("#<manifest>.api_key: field is not allowed")
    end

    it "reports nested type errors with their field paths" do
      yaml = <<-YAML
        amf: v1
        id: broken
        model: 42
        provider: [fake]
        fallbacks:
          - provider: fake
          - model: 7
        retry:
          max_attempts: many
        memory:
          window: 999999999999999999999
        tools:
          allow: read
        skills: [ok, 3]
        session:
          debounce:
            idle_ms: soon
          steer:
            enabled: "yes"
        tags: [ok, false]
        compaction:
          prefix_segments: "three"
        YAML
      error = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(yaml, source: "agents.d/broken.yml")
      end
      message = error.message.as(String)
      message.should contain("#broken.model: must be a string")
      message.should contain("#broken.provider: must be a string")
      message.should contain("#broken.fallbacks[0].model: is required")
      message.should contain("#broken.fallbacks[1].model: must be a string")
      message.should contain("#broken.retry.max_attempts: must be a 32-bit integer")
      message.should contain("#broken.memory.window: must be a 32-bit integer")
      message.should contain("#broken.tools.allow: must be an array of strings")
      message.should contain("#broken.skills[1]: must be a string")
      message.should contain("#broken.session.debounce.idle_ms: must be an integer")
      message.should contain("#broken.session.steer.enabled: must be a boolean")
      message.should contain("#broken.tags[1]: must be a string")
      message.should contain("#broken.compaction.prefix_segments: must be a 32-bit integer")
    end

    it "template mode tolerates omitted version/model and keeps governance fields" do
      yaml = <<-YAML
        template_version: v1
        description: Base template
        deprecated: false
        display_name: Base
        YAML
      manifest = Platform::Config::AgentManifestParser.parse(yaml,
        source: "templates/base/template.yml", filename_id: "base",
        strictness: Platform::Config::AgentManifest::Strictness::Template)
      manifest.amf.should eq("v1")
      manifest.template?.should be_true
      manifest.template_version.should eq("v1")
      manifest.description.should eq("Base template")
      manifest.deprecated.should be_false
      manifest.model.should be_nil
      manifest.config.should be_nil
      manifest.to_agent_config("fake/main").model.should eq("fake/main")

      unresolved = expect_raises(Platform::Config::AgentManifestError) do
        manifest.to_agent_config
      end
      unresolved.message.as(String).should contain(
        "templates/base/template.yml#base.model: is required")

      normalized = YAML.parse(manifest.to_normalized_yaml)
      normalized["template_version"].as_s.should eq("v1")
      normalized["description"].as_s.should eq("Base template")
      normalized["deprecated"].as_bool.should be_false
      normalized["display_name"].as_s.should eq("Base")
      normalized.as_h.has_key?(YAML::Any.new("model")).should be_false

      invalid = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(
          "amf: v2\ntemplate_version: v1\n", filename_id: "base",
          strictness: Platform::Config::AgentManifest::Strictness::Template)
      end
      invalid.message.as(String).should contain("#base.amf: must be v1")
    end

    it "normalization drops all persona creation inputs but keeps config" do
      manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        template: base
        persona_patch: extra
        display_name: Writer
        YAML
      normalized = YAML.parse(manifest.to_normalized_yaml)
      keys = normalized.as_h.keys.map(&.as_s)
      keys.should_not contain("template")
      keys.should_not contain("persona_patch")
      keys.should_not contain("persona")
      keys.should_not contain("persona_file")
      normalized["display_name"].as_s.should eq("Writer")
    end
  end
end
