require "spec"
require "file_utils"
require "json"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/agents/agents"
require "../../src/agents/agent_admin"
require "../../src/agents/template_library"

module Sebas
  describe "agents.import command service (M11.2-WP3 #938)" do
    it "accepts inline manifest or IPC path through the same service and reports invalid input" do
      dir = Path[Dir.tempdir, "sebas-agents-import-command-spec", Random::Secure.hex(6)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      registry = ::Sebas::Agents::AgentRegistry.new(dir / "agents")
      library = ::Sebas::Agents::TemplateLibrary.new(dir / "templates", dir / "agents")
      config_path = dir / "config.yaml"
      File.write(config_path, "agents:\n  main:\n    model: test/model\n")
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        config = ::Sebas::Platform::Config::Loader.from_content(File.read(config_path), dir)
        ::Sebas::Platform::Config::CURRENT.set(config)
        admin = ::Sebas::Agents::AgentAdmin.new(registry, store, config_path, library) do
          loaded = ::Sebas::Platform::Config::Loader.from_content(File.read(config_path), dir)
          ::Sebas::Platform::Config::CURRENT.set(loaded)
          {"accepted" => JSON::Any.new(true)} of String => JSON::Any
        end
        commands = Admin::Service::Commands.new(store, dir)
        commands.agent_admin = admin

        manifest = "amf: v1\nagents:\n  - id: inline\n    model: test/model\n"
        result = commands.call("agents.import", {
          "manifest" => JSON::Any.new(manifest),
          "dry_run"  => JSON::Any.new(false),
        } of String => JSON::Any).should_not be_nil
        result.status.should eq(200)
        payload = result.payload || raise "missing payload"
        payload["count"].as_i64.should eq(1)
        File.exists?(dir / "agents.d" / "inline.yml").should be_true

        incoming = dir / "incoming"
        FileUtils.mkdir_p(incoming)
        File.write(incoming / "frompath.yml", "amf: v1\nid: frompath\nmodel: test/model\n")
        result2 = commands.call("agents.import", {
          "path"    => JSON::Any.new(incoming.to_s),
          "dry_run" => JSON::Any.new(false),
        } of String => JSON::Any).should_not be_nil
        result2.status.should eq(200)
        File.exists?(dir / "agents.d" / "frompath.yml").should be_true

        missing = commands.call("agents.import", {} of String => JSON::Any).should_not be_nil
        missing.status.should eq(400)
        missing.error.to_s.should contain("requires manifest")

        both = commands.call("agents.import", {
          "manifest" => JSON::Any.new(manifest),
          "path"     => JSON::Any.new(incoming.to_s),
        } of String => JSON::Any).should_not be_nil
        both.status.should eq(400)
        both.error.to_s.should contain("exactly one")
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
