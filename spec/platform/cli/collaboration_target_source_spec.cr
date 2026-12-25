# spec-external-ok: 本机 FakeSmtpServer + Gateway/Provider 脚本，无外部网络
require "spec"
require "file_utils"
require "json"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/orchestration/collaboration/collaboration"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

private class Wp1QueueProvider < ::Sebas::Providers::Provider
  getter seen = [] of ::Sebas::Providers::Message
  @cursor = 0

  def initialize(model : String, @responses : Array(String))
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen.concat(messages)
    text = @responses[@cursor]? || "idle"
    @cursor += 1
    ::Sebas::Providers::Completion.new(text, nil)
  end

  def seen_text : String
    @seen.map(&.content).join("\n")
  end
end

private def wp1_config_yaml(agents : Array(String)) : String
  String.build do |io|
    io << "channels:\n"
    io << "  email:\n"
    io << "    accounts:\n"
    io << "      - id: test-acc\n"
    io << "        platform: 127.0.0.1\n"
    io << "        receive: imap-idle\n"
    io << "        smtp: { port: 2525, tls: none }\n"
    io << "        credentials: { user: u, password: p }\n"
    io << "agents:\n"
    agents.each { |id| io << "  #{id}: { model: fake/#{id} }\n" }
    io << "bindings:\n"
    io << "  - { channel: email, account: test-acc, peer: \"*\", agent: main }\n"
    io << "gateway:\n"
    io << "  collaboration: { max_hops: 4 }\n"
    io << "  ipc: { port: 0 }\n"
    io << "  http: { port: 0 }\n"
  end
end

private def wp1_tool_call(agent : String, content : String = "hello") : String
  "```json\n{\"tool\": \"message_agent\", \"args\": {\"agent\": \"#{agent}\", \"content\": \"#{content}\"}}\n```"
end

private def wp1_register_email(gateway : ::Sebas::Platform::CLI::Gateway, smtp : FakeSmtpServer) : Nil
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  ))
end

private def wp1_trigger(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String) : Nil
  gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", "peer@x", "trigger #{event_id}"
  ))
end

private def wp1_dm_count(gateway : ::Sebas::Platform::CLI::Gateway) : Int64
  gateway.store.db.scalar("SELECT COUNT(*) FROM intents WHERE id LIKE 'dm:%'").as(Int64)
end

module Sebas
  describe "collaboration target source（M12.4-WP1 #1048，E1–E3）" do
    it "E1 Gateway.new(config) 不手动 get_or_create 即可直投配置内目标（queued + admission accepted），无目录/SOUL" do
      dir = gateway_tmp_dir("wp1-direct")
      path = dir / "config.yaml"
      yaml = wp1_config_yaml(["main", "work"])
      File.write(path, yaml)
      config = Platform::Config::Loader.from_content(yaml, dir)
      smtp = FakeSmtpServer.new
      smtp.serve
      main_provider = Wp1QueueProvider.new("fake/main", [wp1_tool_call("work", "hello from main"), "idle"])
      work_provider = Wp1QueueProvider.new("fake/work", ["ack from work"])
      gateway = Platform::CLI::Gateway.new(config, dir, path.to_s) do |agent, _key|
        agent.model == "fake/main" ? main_provider : work_provider
      end
      begin
        wp1_register_email(gateway, smtp)
        gateway.agent_registry.get("main").should be_nil
        gateway.agent_registry.get("work").should be_nil
        Dir.exists?(dir / "agents" / "main").should be_false
        Dir.exists?(dir / "agents" / "work").should be_false

        wp1_trigger(gateway, "evt-wp1-direct")
        wait_for(10.seconds) { gateway.store.intent_status("evt-wp1-direct") == "done" }.should be_true
        work_session = Agents.session_key("work", "internal", "collaboration", "main")
        wait_for(10.seconds) do
          rows = gateway.store.transcripts(work_session)
          rows.any? { |row| row.role == "user" && row.content.includes?("Message from 🤖 main") } &&
            rows.any? { |row| row.role == "agent" && row.content == "ack from work" }
        end.should be_true

        main_provider.seen_text.should contain("queued dm:")
        if matched = main_provider.seen_text.match(/queued (dm:[a-f0-9]+) hops=1/)
          gateway.store.intent_status(matched[1]).should eq("done")
        else
          raise "missing queued delivery id in provider prompt"
        end
        File.exists?(dir / "agents" / "work" / "SOUL.md").should be_false
        File.exists?(dir / "agents" / "main" / "SOUL.md").should be_false
        gateway.agent_registry.get("work").should be_nil
        gateway.agent_registry.get("main").should be_nil
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E1/E2 热删后拒投、热增后可投；registry-only 与未建目录未知目标均 unknown_agent 且不写 intent/目录" do
      dir = gateway_tmp_dir("wp1-hot")
      path = dir / "config.yaml"
      yaml = wp1_config_yaml(["main", "work"])
      File.write(path, yaml)
      config = Platform::Config::Loader.from_content(yaml, dir)
      smtp = FakeSmtpServer.new
      smtp.serve
      main_provider = Wp1QueueProvider.new("fake/main", [
        wp1_tool_call("work", "before reload"), "idle",
        wp1_tool_call("work", "after delete"), "idle",
        wp1_tool_call("late", "after add"), "idle",
        wp1_tool_call("ghost", "registry only"), "idle",
        wp1_tool_call("phantom", "never created"), "idle",
      ])
      work_provider = Wp1QueueProvider.new("fake/work", ["ack from work"])
      late_provider = Wp1QueueProvider.new("fake/late", ["ack from late"])
      gateway = Platform::CLI::Gateway.new(config, dir, path.to_s) do |agent, _key|
        case agent.model
        when "fake/main" then main_provider
        when "fake/work" then work_provider
        else                  late_provider
        end
      end
      begin
        wp1_register_email(gateway, smtp)
        work_session = Agents.session_key("work", "internal", "collaboration", "main")
        late_session = Agents.session_key("late", "internal", "collaboration", "main")
        ghost_session = Agents.session_key("ghost", "internal", "collaboration", "main")

        # reload 前：配置内 work 可投且不建实例/目录
        wp1_trigger(gateway, "evt-wp1-before")
        wait_for(10.seconds) { gateway.store.intent_status("evt-wp1-before") == "done" }.should be_true
        wait_for(10.seconds) { gateway.store.transcripts(work_session).any? { |row| row.role == "agent" } }.should be_true
        wp1_dm_count(gateway).should eq(1)
        File.exists?(dir / "agents" / "work" / "SOUL.md").should be_false
        gateway.agent_registry.get("work").should be_nil

        # 热重载：删 work、增 late
        updated = wp1_config_yaml(["main", "late"])
        File.write(path, updated)
        manager = gateway.reload_manager || raise "missing reload manager"
        manager.reload_from_content(updated).accepted.should be_true
        gateway.config.agents.has_key?("work").should be_false
        gateway.config.agents.has_key?("late").should be_true

        # 已删目标：unknown_agent，不写新 intent/transcript
        before_work_rows = gateway.store.transcripts(work_session).size
        wp1_trigger(gateway, "evt-wp1-deleted")
        wait_for(10.seconds) { gateway.store.intent_status("evt-wp1-deleted") == "done" }.should be_true
        main_provider.seen_text.should contain("unknown target agent 'work'")
        main_provider.seen_text.should contain("agents.list")
        wp1_dm_count(gateway).should eq(1)
        gateway.store.transcripts(work_session).size.should eq(before_work_rows)

        # 热增目标：可投并消费
        wp1_trigger(gateway, "evt-wp1-added")
        wait_for(10.seconds) { gateway.store.intent_status("evt-wp1-added") == "done" }.should be_true
        wait_for(10.seconds) do
          gateway.store.transcripts(late_session).any? { |row| row.role == "agent" && row.content == "ack from late" }
        end.should be_true
        wp1_dm_count(gateway).should eq(2)
        File.exists?(dir / "agents" / "late" / "SOUL.md").should be_false
        gateway.agent_registry.get("late").should be_nil

        # registry-only：registry 有 ghost 但 config 无 → 仍 unknown_agent
        ghost = gateway.agent_registry.get_or_create("ghost")
        ghost.id.should eq("ghost")
        wp1_trigger(gateway, "evt-wp1-registry")
        wait_for(10.seconds) { gateway.store.intent_status("evt-wp1-registry") == "done" }.should be_true
        main_provider.seen_text.should contain("unknown target agent 'ghost'")
        main_provider.seen_text.should contain("agents.list")
        wp1_dm_count(gateway).should eq(2)
        gateway.store.transcripts(ghost_session).should be_empty

        # 完全未知的 phantom：校验路径不得创建目录/SOUL
        wp1_trigger(gateway, "evt-wp1-phantom")
        wait_for(10.seconds) { gateway.store.intent_status("evt-wp1-phantom") == "done" }.should be_true
        main_provider.seen_text.should contain("unknown target agent 'phantom'")
        wp1_dm_count(gateway).should eq(2)
        Dir.exists?(dir / "agents" / "phantom").should be_false
        File.exists?(dir / "agents" / "phantom" / "SOUL.md").should be_false

        # 合法投递的 intent 全为 done；拒投无 intent
        gateway.store.db.scalar("SELECT COUNT(*) FROM intents WHERE id LIKE 'dm:%' AND status != 'done'").as(Int64).should eq(0)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
