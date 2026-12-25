require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

class SoloReloadRecordingAdapter < ::Sebas::Channels::ChannelAdapter
  def initialize
    super("email", "acc-a")
  end

  def start : Nil
  end

  def stop : Nil
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    ::Sebas::Channels::SendResult.success("msg-#{peer}")
  end
end

class SoloReloadProbeGateway < ::Sebas::Platform::CLI::Gateway
  property before_prepare : (-> Nil)? = nil

  @fail_in_prepare = false
  @fail_after_mcp = false

  def trigger_fail_in_prepare! : Nil
    @fail_in_prepare = true
  end

  def trigger_fail_after_mcp! : Nil
    @fail_after_mcp = true
  end

  private def prepare_mcp_candidate(new_config : ::Sebas::Platform::Config::Config) : ::Sebas::Mcp::Client::RuntimeSnapshot
    if hook = before_prepare
      self.before_prepare = nil
      hook.call
    end
    if @fail_in_prepare
      @fail_in_prepare = false
      raise "injected mcp prepare failure"
    end
    super(new_config)
  end

  private def update_email_inbound_raw(snapshot : ::Sebas::Platform::Config::InboundRawConfig) : Nil
    if @fail_after_mcp
      @fail_after_mcp = false
      raise "injected post-mcp apply failure"
    end
    super(snapshot)
  end
end

private def solo_reload_multi_yaml : String
  <<-YAML
    gateway:
      http: { port: 0, auth: token }
      ipc: { port: 0 }
    channels:
      email:
        accounts:
          - id: acc-a
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: a@example.com }
            allow_missing_credentials: true
    agents:
      main: { model: fake/chat }
      helper: { model: fake/helper }
    bindings:
      - { channel: email, account: acc-a, peer: "bound@example.com", agent: main }
    YAML
end

private def solo_reload_solo_yaml : String
  <<-YAML
    mode: solo
    gateway:
      http: { port: 0, auth: token }
      ipc: { port: 0 }
    channels:
      email:
        accounts:
          - id: acc-a
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: a@example.com }
            allow_missing_credentials: true
    agents:
      assistant: { model: fake/assistant }
    YAML
end

private def solo_reload_gateway(dir : Path, config_path : Path,
                                multi_yaml : String) : {SoloReloadProbeGateway, ::Sebas::Platform::Config::Config}
  config = ::Sebas::Platform::Config::Loader.from_content(multi_yaml, dir)
  previous = ::Sebas::Platform::Config::CURRENT.get
  providers = {} of String => ::Sebas::Providers::FakeProvider
  gateway = SoloReloadProbeGateway.new(config, dir, config_path.to_s) do |agent, _key|
    providers[agent.model] ||= begin
      p = ::Sebas::Providers::FakeProvider.new(agent.model, [] of String)
      p.stream_script = Array.new(64) { ["reply:#{agent.model}"] }
      p
    end
  end
  gateway.channels.register(SoloReloadRecordingAdapter.new)
  {gateway, previous}
end

private def solo_reload_probe_wf : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(
    "wf-reload-check", "reload check", true,
    ::Sebas::Orchestration::DSL::Trigger.new("cron", "* * * * *", ""),
    [] of ::Sebas::Orchestration::DSL::Action, nil, nil)
end

module Sebas
  describe "solo <-> multi hot reload routing snapshot consistency" do
    it "commits @config and @rules together after fallible steps and restores non-solo fail-closed routing" do
      dir = gateway_tmp_dir("solo-reload-switch")
      config_path = dir / "config.yaml"
      multi_yaml = solo_reload_multi_yaml
      File.write(config_path, multi_yaml)
      gateway, previous = solo_reload_gateway(dir, config_path, multi_yaml)
      manager = gateway.reload_manager || raise "reload manager missing"
      begin
        window_solo : Bool? = nil
        window_rules : Int32? = nil
        window_reply : String? = nil
        gateway.before_prepare = -> do
          window_solo = gateway.config.solo?
          window_rules = gateway.rules.size
          gateway.process_message(Platform::Bus::InboundMessage.new(
            "evt-during-prepare", "email", "acc-a", "bound@example.com", "during prepare"))
          rows = gateway.store.transcripts("agent:main:acc-a:email:bound@example.com")
          window_reply = rows.last?.try(&.content)
          nil
        end

        res = manager.reload_from_content(solo_reload_solo_yaml)
        res.accepted.should be_true
        window_solo.should be_false
        window_rules.should eq(1)
        window_reply.should eq("reply:fake/chat")

        gateway.config.solo_agent_id.should eq("assistant")
        gateway.rules.should be_empty
        Platform::Config::CURRENT.get.solo_agent_id.should eq("assistant")
        gateway.engine.ctx_session_for(solo_reload_probe_wf).should eq("agent:assistant:engine:orchestration")

        gateway.process_message(Platform::Bus::InboundMessage.new(
          "evt-after-solo", "email", "acc-a", "fresh@example.com", "after solo"))
        gateway.store.transcripts("agent:assistant:acc-a:email:fresh@example.com").map(&.content).last.should eq("reply:fake/assistant")

        back = manager.reload_from_content(multi_yaml)
        back.accepted.should be_true
        gateway.config.solo?.should be_false
        gateway.rules.size.should eq(1)

        gateway.process_message(Platform::Bus::InboundMessage.new(
          "evt-back-unbound", "email", "acc-a", "stranger@example.com", "must drop"))
        gateway.store.intent_status("evt-back-unbound").should eq("failed")
        gateway.store.transcripts("agent:assistant:acc-a:email:stranger@example.com").should be_empty

        gateway.process_message(Platform::Bus::InboundMessage.new(
          "evt-back-bound", "email", "acc-a", "bound@example.com", "bound again"))
        gateway.store.transcripts("agent:main:acc-a:email:bound@example.com").map(&.content).last.should eq("reply:fake/chat")
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end

    it "keeps old routing rules and config on both prepare-stage and post-MCP apply failures" do
      dir = gateway_tmp_dir("solo-reload-fail")
      config_path = dir / "config.yaml"
      multi_yaml = solo_reload_multi_yaml
      File.write(config_path, multi_yaml)
      gateway, previous = solo_reload_gateway(dir, config_path, multi_yaml)
      manager = gateway.reload_manager || raise "reload manager missing"
      old_config = Platform::Config::CURRENT.get
      begin
        gateway.trigger_fail_in_prepare!
        r1 = manager.reload_from_content(solo_reload_solo_yaml)
        r1.accepted.should be_false
        r1.errors.join("\n").should contain("injected mcp prepare failure")

        gateway.trigger_fail_after_mcp!
        r2 = manager.reload_from_content(solo_reload_solo_yaml)
        r2.accepted.should be_false
        r2.errors.join("\n").should contain("injected post-mcp apply failure")

        Platform::Config::CURRENT.get.same?(old_config).should be_true
        gateway.config.same?(old_config).should be_true
        gateway.config.solo?.should be_false
        gateway.rules.size.should eq(1)

        gateway.process_message(Platform::Bus::InboundMessage.new(
          "evt-fail-bound", "email", "acc-a", "bound@example.com", "still bound"))
        gateway.store.transcripts("agent:main:acc-a:email:bound@example.com").map(&.content).last.should eq("reply:fake/chat")

        gateway.process_message(Platform::Bus::InboundMessage.new(
          "evt-fail-unbound", "email", "acc-a", "stranger2@example.com", "still dropped"))
        gateway.store.intent_status("evt-fail-unbound").should eq("failed")
        gateway.store.transcripts("agent:assistant:acc-a:email:stranger2@example.com").should be_empty
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end
  end
end
