require "spec"
require "file_utils"
require "http/client"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/service/workflow_run_writer"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

# 本机 HTTP 代理环境变量不能劫持 127.0.0.1 回调
["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].each do |key|
  ENV.delete(key)
end

class SoloGatewayRecordingAdapter < ::Sebas::Channels::ChannelAdapter
  getter sends = [] of String
  @mutex = Mutex.new

  def initialize(channel_type : String, account_id : String)
    super(channel_type, account_id)
  end

  def start : Nil
  end

  def stop : Nil
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    @mutex.synchronize { @sends << "#{peer}|#{content}" }
    ::Sebas::Channels::SendResult.success("msg-#{@account_id}")
  end

  def recorded : Array(String)
    @mutex.synchronize { @sends.dup }
  end
end

private def solo_gateway_yaml : String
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
          - id: acc-b
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: b@example.com }
            allow_missing_credentials: true
    agents:
      assistant:
        model: fake/chat
    YAML
end

module Sebas
  describe "solo mode gateway integration" do
    it "routes unbound multi-account, group and owner-only messages to the sole custom agent and replies to source accounts" do
      dir = gateway_tmp_dir("solo-gateway")
      config = Platform::Config::Loader.from_content(solo_gateway_yaml)
      provider = Providers::FakeProvider.new("fake/chat", [] of String)
      provider.stream_script = Array.new(32) { ["solo-ok"] }
      previous_current = Platform::Config::CURRENT.get
      gateway = Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        provider
      end

      email_a = SoloGatewayRecordingAdapter.new("email", "acc-a")
      email_b = SoloGatewayRecordingAdapter.new("email", "acc-b")
      lark = SoloGatewayRecordingAdapter.new("lark", "lark-1")
      weixin = SoloGatewayRecordingAdapter.new("weixin", "wx-1")
      qqbot = SoloGatewayRecordingAdapter.new("qqbot", "qq-1")
      [email_a, email_b, lark, weixin, qqbot].each { |adapter| gateway.channels.register(adapter) }

      begin
        gateway.run
        messages = [
          {"evt-solo-mail-a", "email", "acc-a", "alice@example.com"},
          {"evt-solo-mail-b", "email", "acc-b", "bob@example.com"},
          {"evt-solo-group", "lark", "lark-1", "oc_group_room"},
          {"evt-solo-wx", "weixin", "wx-1", "wx_stranger"},
          {"evt-solo-qq", "qqbot", "qq-1", "c2c_qq_stranger"},
        ]
        messages.each do |tuple|
          eid, channel, account, peer = tuple
          gateway.bus.publish(Platform::Bus::InboundMessage.new(eid, channel, account, peer, "hello from #{eid}"))
        end

        ok = wait_for(15.seconds) do
          messages.all? { |tuple| gateway.store.intent_status(tuple[0]) == "done" }
        end
        ok.should be_true

        messages.each do |tuple|
          _eid, channel, account, peer = tuple
          session = ::Sebas::Agents.session_key("assistant", account, channel, peer)
          contents = gateway.store.transcripts(session).map(&.content)
          contents.should contain("hello from #{_eid}")
          contents.last.should eq("solo-ok")
        end

        email_a.recorded.size.should eq(1)
        email_a.recorded.first.should start_with("alice@example.com|")
        email_b.recorded.size.should eq(1)
        email_b.recorded.first.should start_with("bob@example.com|")
        lark.recorded.size.should eq(1)
        lark.recorded.first.should start_with("oc_group_room|")
        weixin.recorded.size.should eq(1)
        weixin.recorded.first.should start_with("wx_stranger|")
        qqbot.recorded.size.should eq(1)
        qqbot.recorded.first.should start_with("c2c_qq_stranger|")

        # 不经 scheduler admission 的直连 process_message 路径也走同一 solo 路由
        direct = Platform::Bus::InboundMessage.new("evt-solo-direct", "lark", "lark-1", "ou_direct_user", "direct hello")
        gateway.process_message(direct)
        direct_session = ::Sebas::Agents.session_key("assistant", "lark-1", "lark", "ou_direct_user")
        gateway.store.transcripts(direct_session).map(&.content).last.should eq("solo-ok")
        lark.recorded.any?(&.starts_with?("ou_direct_user|")).should be_true
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous_current)
      end
    end

    it "runs webhook and manual workflows under solo owner and skips explicit foreign workflow.agent" do
      dir = gateway_tmp_dir("solo-hook-wf")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "solo-hook.yaml", <<-YAML)
        id: solo-hook
        description: omitted agent defaults to solo
        enabled: true
        trigger: { type: webhook, source: solo-deploy }
        actions:
          - id: remember
            tool: memory.save
            args:
              key: "solo-${trigger.event_id}"
              body: "ok"
        YAML
      File.write(dir / "workflows" / "explicit-solo.yaml", <<-YAML)
        id: explicit-solo
        description: explicit solo agent accepted
        enabled: true
        agent: assistant
        trigger: { type: cron, schedule: "0 9 * * *" }
        actions: []
        YAML
      File.write(dir / "workflows" / "foreign-agent.yaml", <<-YAML)
        id: foreign-agent
        description: explicit other agent rejected in solo
        enabled: true
        agent: other
        trigger: { type: webhook, source: foreign-hook }
        actions: []
        YAML

      token = "tok-solo-hooks"
      previous_current = Platform::Config::CURRENT.get
      old_token = ENV["SEBAS_HTTP_TOKEN"]?
      ENV["SEBAS_HTTP_TOKEN"] = token
      config = Platform::Config::Loader.from_content(solo_gateway_yaml)
      provider = Providers::FakeProvider.new("fake/chat", [] of String)
      gateway = Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        provider
      end
      begin
        gateway.engine.workflows.has_key?("solo-hook").should be_true
        gateway.engine.workflows.has_key?("explicit-solo").should be_true
        gateway.engine.workflows.has_key?("foreign-agent").should be_false
        gateway.triggers.webhook?("foreign-hook").should be_false

        gateway.run
        base = "http://127.0.0.1:#{gateway.http.port}"
        response = HTTP::Client.post("#{base}/hooks/solo-deploy", headers: HTTP::Headers{
          "Authorization"   => "Bearer #{token}",
          "Idempotency-Key" => "hk1",
        }, body: %({"hello":"world"}))
        response.status_code.should eq(202)

        hook_run_id = "run:solo-hook:webhook:solo-deploy:hk1"
        wait_for(10.seconds) { gateway.store.task_status?(hook_run_id) == "done" }.should be_true
        payload = JSON.parse(gateway.store.task_payload(hook_run_id).to_s)
        payload["session"].as_s.should eq("agent:assistant:hooks:webhook:solo-deploy")

        writer = ::Sebas::Admin::Service::WorkflowRunWriter.new(gateway.store, gateway.engine, dir)
        manual = writer.run("solo-hook", "solo-spec")
        manual.ok?.should be_true
        manual_payload_body = manual.payload || raise "expected manual run payload"
        manual_run_id = manual_payload_body["run_id"].as_s
        wait_for(10.seconds) { gateway.store.task_status?(manual_run_id) == "done" }.should be_true
        manual_payload = JSON.parse(gateway.store.task_payload(manual_run_id).to_s)
        manual_payload["session"].as_s.should eq("agent:assistant:engine:orchestration")
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous_current)
        if old_token
          ENV["SEBAS_HTTP_TOKEN"] = old_token
        else
          ENV.delete("SEBAS_HTTP_TOKEN")
        end
      end
    end
  end
end
