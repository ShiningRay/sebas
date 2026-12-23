require "spec"
require "file_utils"
require "../../../src/platform/config/reload"
require "../../../src/platform/config/loader"

private def agents_d_tmp_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-agents-d-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def agents_d_write(dir : Path, file : String, content : String) : Nil
  FileUtils.mkdir_p(dir / "agents.d")
  File.write(dir / "agents.d" / file, content)
end

private def agents_d_wait_for(seconds : Time::Span = 8.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 30.milliseconds
  end
  condition.call
end

AGENTS_D_BASE = "agents:\n  main: { model: fake/chat }\n"

module Sebas
  describe "agents.d loading (M11.2-WP2 #937)" do
    it "loads yml/yaml files by filename, ignores non-YAML and subdirectories, and keeps no-directory behavior" do
      dir = agents_d_tmp_dir("load")
      plain = Platform::Config::Loader.from_content(AGENTS_D_BASE, dir)
      plain.agents.keys.should eq(["main"])

      agents_d_write(dir, "writer.yml", "amf: v1\nid: writer\nmodel: fake/writer\n")
      agents_d_write(dir, "other.yaml", "amf: v1\nmodel: fake/other\n")
      File.write(dir / "agents.d" / "notes.txt", "not yaml")
      Dir.mkdir_p(dir / "agents.d" / "nested")
      File.write(dir / "agents.d" / "nested" / "ignored.yml", "amf: v1\nmodel: fake/ignored\n")

      config = Platform::Config::Loader.from_content(AGENTS_D_BASE, dir)
      config.agents.keys.sort!.should eq(["main", "other", "writer"])
      config.agents["writer"].model.should eq("fake/writer")
      config.agents["other"].model.should eq("fake/other")
      config.agent_origins["writer"].should eq("agents.d")
      config.agent_origins["other"].should eq("agents.d")
      config.agent_sources["writer"].should eq("agents.d/writer.yml")
      config.agents.has_key?("ignored").should be_false
    end

    it "lets a main config node override the whole agents.d entry and logs info" do
      dir = agents_d_tmp_dir("override")
      agents_d_write(dir, "writer.yml", "amf: v1\nid: writer\nmodel: fake/disk\ndisplay_name: disk-writer\n")
      yaml = "agents:\n  main: { model: fake/chat }\n  writer: { model: fake/main, display_name: main-writer }\n"
      config : Platform::Config::Config? = nil
      ::Log.capture("*", :info) do |logs|
        config = Platform::Config::Loader.from_content(yaml, dir)
        logs.check(:info, /agents\.d\/writer\.yml/)
      end
      loaded = config || raise "agents.d config was not loaded"
      loaded.agents["writer"].model.should eq("fake/main")
      loaded.agents["writer"].display_name.should eq("main-writer")
      loaded.agent_origins["writer"].should eq("config")
      loaded.agent_sources.has_key?("writer").should be_false
    end

    it "reports agents.d validation errors with file/id/field and rejects invalid AMF" do
      dir = agents_d_tmp_dir("errors")
      agents_d_write(dir, "broken.yml", "amf: v1\nid: broken\nmodel: fake/chat\nprovider: ghost\n")
      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(AGENTS_D_BASE, dir)
      end
      ex.message.to_s.should contain("agents.d/broken.yml#broken.provider 'ghost' references an undefined providers entry")

      agents_d_write(dir, "bad.yml", "amf: v1\nid: bad\nmodel: fake/chat\nmystery: nope\n")
      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(AGENTS_D_BASE, dir)
      end
      ex.message.to_s.should contain("agents.d/bad.yml#bad.mystery: unknown field")

      agents_d_write(dir, "bad.yml", "amf: v1\nid: wrong\nmodel: fake/chat\n")
      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(AGENTS_D_BASE, dir)
      end
      ex.message.to_s.should contain("agents.d/bad.yml#wrong.id: must match filename id 'bad'")
    end

    it "rejects duplicate ids from two agents.d files" do
      dir = agents_d_tmp_dir("duplicate")
      agents_d_write(dir, "dup.yml", "amf: v1\nmodel: fake/chat\n")
      agents_d_write(dir, "dup.yaml", "amf: v1\nmodel: fake/chat\n")
      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(AGENTS_D_BASE, dir)
      end
      ex.message.to_s.should contain("duplicates an earlier agent id in agents.d")
      ex.message.to_s.should contain("agents.d/dup")
    end

    it "reloads agents.d additions, edits and deletions; rejects invalid content and keeps the old config" do
      dir = agents_d_tmp_dir("watch")
      path = dir / "config.yaml"
      File.write(path, AGENTS_D_BASE)
      applied = [] of String
      manager = Platform::Config::ReloadManager.new(path.to_s) do |config|
        applied << config.agents.keys.sort!.join(",")
        Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      manager.reload_from_file.accepted.should be_true
      manager.start_watching(poll_interval: 100.milliseconds)
      begin
        agents_d_write(dir, "writer.yml", "amf: v1\nid: writer\nmodel: fake/writer\n")
        agents_d_wait_for { Platform::Config::CURRENT.get.agents.has_key?("writer") }.should be_true
        Platform::Config::CURRENT.get.agents["writer"].model.should eq("fake/writer")

        agents_d_write(dir, "writer.yml", "amf: v1\nid: writer\nmodel: fake/writer2\n")
        agents_d_wait_for { Platform::Config::CURRENT.get.agents["writer"]?.try(&.model) == "fake/writer2" }.should be_true

        agents_d_write(dir, "writer.yml", "amf: v1\nid: writer\nmodel: fake/writer3\nmystery: nope\n")
        agents_d_wait_for { Platform::Config::CURRENT.get.agents["writer"]?.try(&.model) == "fake/writer2" }.should be_true
        sleep 300.milliseconds
        Platform::Config::CURRENT.get.agents["writer"]?.try(&.model).should eq("fake/writer2")

        File.delete(dir / "agents.d" / "writer.yml")
        agents_d_wait_for { !Platform::Config::CURRENT.get.agents.has_key?("writer") }.should be_true
      ensure
        manager.stop_watching
      end
    end
  end
end
