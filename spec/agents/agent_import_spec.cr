require "spec"
require "file_utils"
require "digest/sha256"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/agents/agents"
require "../../src/agents/agent_admin"
require "../../src/agents/template_library"

module Sebas
  module AgentImportSpecSupport
    CONFIG_YAML = "agents:\n  main:\n    model: test/model\n"

    class Fixture
      getter root : Path
      getter store : Platform::Store::Store
      getter registry : Agents::AgentRegistry
      getter library : Agents::TemplateLibrary
      getter config_path : Path
      getter admin : Agents::AgentAdmin
      getter reloads : Int32 = 0
      property? reject_next : Bool = false

      def initialize
        @root = Path[Dir.tempdir, "sebas-agent-import-spec", Random::Secure.hex(6)]
        FileUtils.mkdir_p(@root)
        @store = ::Sebas::Platform::Store::Store.new(@root / "sebas.db")
        @registry = ::Sebas::Agents::AgentRegistry.new(@root / "agents")
        @library = ::Sebas::Agents::TemplateLibrary.new(@root / "templates", @root / "agents")
        @config_path = @root / "config.yaml"
        File.write(@config_path, CONFIG_YAML)
        @admin = ::Sebas::Agents::AgentAdmin.new(@registry, @store, @config_path, @library) { reload_config }
        load_current
      end

      def close : Nil
        @store.close
      end

      def agents_d : Path
        @root / "agents.d"
      end

      def load_current : Platform::Config::Config
        config = ::Sebas::Platform::Config::Loader.from_content(File.read(@config_path), @config_path.parent)
        ::Sebas::Platform::Config::CURRENT.set(config)
        config
      end

      def add_template(id : String, yaml : String, soul : String) : Path
        dir = @root / "templates" / id
        FileUtils.mkdir_p(dir)
        File.write(dir / "template.yml", yaml)
        File.write(dir / "SOUL.md", soul)
        dir
      end

      private def reload_config : Hash(String, JSON::Any)
        if @reject_next
          @reject_next = false
          return {
            "accepted" => ::JSON::Any.new(false),
            "errors"   => ::JSON::Any.new([::JSON::Any.new("forced rejection")]),
          } of String => ::JSON::Any
        end
        @reloads += 1
        begin
          load_current
          {"accepted" => ::JSON::Any.new(true)} of String => ::JSON::Any
        rescue ex : ::Sebas::Platform::Config::ValidationError
          {
            "accepted" => ::JSON::Any.new(false),
            "errors"   => ::JSON::Any.new(ex.errors.map { |e| ::JSON::Any.new(e) }),
          } of String => ::JSON::Any
        end
      end
    end
  end

  describe "agents.import (M11.2-WP3 #938)" do
    it "form A directory: imports N AMF files atomically, writes agents.d truth and ledger" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        input = fixture.root / "incoming"
        FileUtils.mkdir_p(input)
        writer = "amf: v1\nid: writer\nmodel: test/model\ndisplay_name: Writer\ntags: [draft]\npersona: |\n  inline writer\n"
        helper = "amf: v1\npersona_file: helper.md\n"
        File.write(input / "writer.yml", writer)
        File.write(input / "helper.yaml", helper)
        File.write(input / "helper.md", "helper soul\n")
        File.write(input / "notes.txt", "ignored")

        receipt = fixture.admin.import_path(input.to_s)
        receipt["dry_run"].as_bool.should be_false
        receipt["count"].as_i64.should eq(2)
        receipt["batch_id"].as_s.should_not be_empty
        ids = receipt["imported"].as_a.map(&.["agent_id"].as_s).sort!
        ids.should eq(["helper", "writer"])
        receipt["notice"].as_s.should contain("not bound")
        receipt["notice"].as_s.should contain("尚未绑定渠道")

        File.exists?(fixture.agents_d / "writer.yml").should be_true
        File.exists?(fixture.agents_d / "helper.yml").should be_true
        File.read(fixture.config_path).should_not contain("writer")
        File.read(fixture.config_path).should_not contain("helper")
        File.read(fixture.registry.root / "writer" / "SOUL.md").should eq("inline writer\n")
        File.read(fixture.registry.root / "helper" / "SOUL.md").should eq("helper soul\n")

        config = fixture.load_current
        config.agents.keys.sort!.should eq(["helper", "main", "writer"])
        config.agent_origins["writer"].should eq("agents.d")
        config.agents["writer"].display_name.should eq("Writer")
        config.agents["helper"].model.should eq("test/model")

        rows = fixture.store.ledger_replay("agent-admin:writer")
        rows.size.should eq(1)
        rows[0].kind.should eq("agent.imported")
        payload = JSON.parse(rows[0].payload).as_h
        payload["batch_id"].as_s.should eq(receipt["batch_id"].as_s)
        payload["amf"].as_s.should eq("v1")
        payload["sha256"].as_s.should eq(Digest::SHA256.hexdigest(writer))
        payload["source"].as_s.should contain("writer.yml")
      ensure
        fixture.close
      end
    end

    it "form B inline manifest: imports agents[] with id, sha256 and no channel binding" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        manifest = "amf: v1\nagents:\n  - id: alpha\n    model: test/model\n  - id: beta\n    model: test/model\n    persona: beta soul\n"
        receipt = fixture.admin.import_manifest(manifest)
        receipt["count"].as_i64.should eq(2)
        File.exists?(fixture.agents_d / "alpha.yml").should be_true
        File.exists?(fixture.agents_d / "beta.yml").should be_true
        config = fixture.load_current
        config.agent_origins["alpha"].should eq("agents.d")
        config.agent_origins["beta"].should eq("agents.d")
        File.read(fixture.registry.root / "beta" / "SOUL.md").should eq("beta soul")
        sha = Digest::SHA256.hexdigest(manifest)
        ["alpha", "beta"].each do |id|
          rows = fixture.store.ledger_replay("agent-admin:#{id}")
          rows.size.should eq(1)
          JSON.parse(rows[0].payload)["sha256"].as_s.should eq(sha)
        end
      ensure
        fixture.close
      end
    end

    it "rejects an invalid batch with all errors and zero files/directories/ledger" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        manifest = "amf: v1\nagents:\n  - id: good\n    model: test/model\n  - id: bad\n    model: test/model\n    mystery: nope\n  - id: bad2\n    model: test/model\n    api_key: sk-secret\n"
        ex = expect_raises(Agents::AgentAdminError) do
          fixture.admin.import_manifest(manifest)
        end
        ex.message.to_s.should contain("bad.mystery: unknown field")
        ex.message.to_s.should contain("bad2.api_key: field is not allowed")
        ex.message.to_s.should_not contain("sk-secret")
        File.exists?(fixture.agents_d / "good.yml").should be_false
        Dir.exists?(fixture.registry.root / "good").should be_false
        fixture.store.ledger_replay("agent-admin:good").should be_empty

        input = fixture.root / "bad-dir"
        FileUtils.mkdir_p(input)
        File.write(input / "ok.yml", "amf: v1\nid: ok\nmodel: test/model\n")
        File.write(input / "broken.yml", "amf: v1\nid: broken\nmodel: test/model\nmystery: nope\n")
        ex2 = expect_raises(Agents::AgentAdminError) { fixture.admin.import_path(input.to_s) }
        ex2.message.to_s.should contain("broken.yml#broken.mystery")
        File.exists?(fixture.agents_d / "ok.yml").should be_false
        Dir.exists?(fixture.registry.root / "ok").should be_false
      ensure
        fixture.close
      end
    end

    it "rejects collisions with main config, agents.d, agents_root and template library" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        fixture.add_template("base", "amf: v1\nid: base\nmodel: tpl/model\n", "template soul\n")
        FileUtils.mkdir_p(fixture.registry.root / "ghost")
        File.write(fixture.registry.root / "ghost" / "SOUL.md", "ghost soul\n")
        FileUtils.mkdir_p(fixture.agents_d)
        File.write(fixture.agents_d / "disk.yml", "amf: v1\nid: disk\nmodel: test/model\n")
        fixture.load_current

        ["main", "disk", "ghost", "base"].each do |id|
          manifest = "amf: v1\nagents:\n  - id: #{id}\n    model: test/model\n"
          ex = expect_raises(Agents::AgentAdminError) { fixture.admin.import_manifest(manifest) }
          ex.message.to_s.should contain("agent_id already exists: #{id}")
        end
        File.exists?(fixture.agents_d / "main.yml").should be_false
        File.exists?(fixture.agents_d / "ghost.yml").should be_false
      ensure
        fixture.close
      end
    end

    it "dry-run validates and reports but writes nothing; reload rejection rolls back files and directories" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        manifest = "amf: v1\nagents:\n  - id: dry\n    model: test/model\n"
        receipt = fixture.admin.import_manifest(manifest, dry_run: true)
        receipt["dry_run"].as_bool.should be_true
        receipt["count"].as_i64.should eq(1)
        File.exists?(fixture.agents_d / "dry.yml").should be_false
        Dir.exists?(fixture.registry.root / "dry").should be_false
        fixture.store.ledger_replay("agent-admin:dry").should be_empty

        fixture.reject_next = true
        ex = expect_raises(Agents::AgentAdminError) do
          fixture.admin.import_manifest("amf: v1\nagents:\n  - id: rollback\n    model: test/model\n")
        end
        ex.message.to_s.should contain("forced rejection")
        File.exists?(fixture.agents_d / "rollback.yml").should be_false
        Dir.exists?(fixture.registry.root / "rollback").should be_false
        fixture.store.ledger_replay("agent-admin:rollback").should be_empty
        ::Sebas::Platform::Config::CURRENT.get.agents.has_key?("rollback").should be_false
      ensure
        fixture.close
      end
    end

    it "publishes template clone + patch, inline, persona_file and default SOUL; template model falls back" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        fixture.add_template("base", "amf: v1\nid: base\nmodel: tpl/model\n", "template soul\n")
        input = fixture.root / "persona-input"
        FileUtils.mkdir_p(input)
        File.write(input / "external.md", "external soul\n")
        File.write(input / "clone.yml", "amf: v1\nid: clone\ntemplate: base\npersona_patch: extra patch\n")
        File.write(input / "filed.yml", "amf: v1\nid: filed\npersona_file: external.md\n")
        File.write(input / "plain.yml", "amf: v1\nid: plain\nmodel: test/model\n")
        fixture.admin.import_path(input.to_s)

        clone_soul = File.read(fixture.registry.root / "clone" / "SOUL.md")
        clone_soul.should contain("template soul")
        clone_soul.should contain("extra patch")
        File.exists?(fixture.registry.root / "clone" / "template.yml").should be_false
        File.read(fixture.registry.root / "filed" / "SOUL.md").should eq("external soul\n")
        File.read(fixture.registry.root / "plain" / "SOUL.md").should contain("plain")
        config = fixture.load_current
        config.agents["clone"].model.should eq("tpl/model")
        config.agents["filed"].model.should eq("test/model")
      ensure
        fixture.close
      end
    end

    it "agents.update writes an imported agent back to agents.d, not the main config" do
      fixture = AgentImportSpecSupport::Fixture.new
      begin
        fixture.admin.import_manifest("amf: v1\nagents:\n  - id: writer\n    model: test/model\n    display_name: Writer\n")
        main_before = File.read(fixture.config_path)
        fixture.admin.update("writer", {"display_name" => JSON::Any.new("Renamed")})
        File.read(fixture.config_path).should eq(main_before)
        yaml = File.read(fixture.agents_d / "writer.yml")
        yaml.should contain("display_name: Renamed")
        fixture.load_current.agents["writer"].display_name.should eq("Renamed")
      ensure
        fixture.close
      end
    end
  end
end
