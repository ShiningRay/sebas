require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/admin/tui/client"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 命令统一入口 e2e（M8.6-WP1 #653）：TUI 分支 admission 前的 /stop、/flush，
# 未知命令与 /help 回执，多行/路径文本不触发命令，commands.list 与 /help 同源。
class CommandDispatchProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @scripts : Array(String), @delay_ms : Int32 = 0)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    sleep @delay_ms.milliseconds if @delay_ms > 0
    idx = @calls
    @calls += 1
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end

def cmd_dispatch_tui_config : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      tui:
        accounts:
          - id: local
    agents:
      main:
        model: fake/chat
        session:
          batch_mode: debounce
          debounce: { idle_ms: 8000, max_wait_ms: 60000 }
    bindings:
      - { channel: tui, account: local, peer: a, agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

def cmd_dispatch_email_config : ::Sebas::Platform::Config::Config
  lines = [
    gw_random_port_yaml,
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        smtp: { port: 2525, tls: none }",
    "        credentials: { user: me@example.com, password: p }",
    "agents:",
    "  main:",
    "    model: fake/chat",
    "    session:",
    "      batch_mode: queue",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def cmd_dispatch_payload(id : String, session : String, peer : String,
                         content : String) : Hash(String, ::JSON::Any)
  {
    "client_submission_id" => ::JSON::Any.new(id),
    "session_key"          => ::JSON::Any.new(session),
    "peer"                 => ::JSON::Any.new(peer),
    "content"              => ::JSON::Any.new(content),
  }
end

module Sebas
  describe "对话层命令统一入口（M8.6-WP1 #653）" do
    it "TUI 活跃 turn 中 /stop 在 admission 前处理，turn 落 stopped 终态" do
      dir = gateway_tmp_dir("cmd-stop-active")
      provider = CommandDispatchProvider.new("fake/chat", [
        "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"st\", \"body\": \"r1\"}}\n```",
        "never reached",
      ], delay_ms: 800)
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_tui_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:a"

      client.request("tui.input", cmd_dispatch_payload("s-1", session, "a", "run tool round"))
      wait_for(10.seconds) { !gateway.steer_registry.lease(session).nil? }.should be_true

      stop = client.request("tui.input", cmd_dispatch_payload("s-2", session, "a", "/stop"))
      stop = stop.should_not be_nil
      stop["ok"].as_bool.should be_true
      stopped = wait_for(20.seconds) { gateway.store.task_status?("turn:tui:a:s-1") == "stopped" }
      handled = wait_for(10.seconds) { gateway.store.tui_submission("tui:a:s-2").try(&.status) == "handled" }
      client.close
      gateway.shutdown

      stopped.should be_true
      handled.should be_true
      # 停止标记在轮边界生效：模型只被调一次；命令自身不占 turn
      provider.calls.should eq(1)
      expect_raises(DB::NoResultsError) { gateway.store.task("tui:s-2") }
      gateway.store.transcripts(session).map(&.content).should contain("stop requested for turn turn:tui:a:s-1")
    end

    it "TUI 的 /flush 不被 admit 进它要封存的 collecting 桶" do
      dir = gateway_tmp_dir("cmd-flush-tui")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_tui_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:a"

      client.request("tui.input", cmd_dispatch_payload("f-1", session, "a", "first input"))
      collecting = wait_for(10.seconds) { gateway.store.collecting_batches(session).size == 1 }
      collecting.should be_true
      batch_id = gateway.store.collecting_batches(session).first.batch_id

      client.request("tui.input", cmd_dispatch_payload("f-2", session, "a", "/flush"))
      sealed = wait_for(20.seconds) { gateway.store.collecting_batches(session).empty? }
      handled = wait_for(10.seconds) { gateway.store.tui_submission("tui:a:f-2").try(&.status) == "handled" }
      client.close
      gateway.shutdown

      sealed.should be_true
      handled.should be_true
      # /flush 自身从未进入调度面（否则会把自己 admit 进待封存的桶）
      gateway.store.session_input?("tui:f-2").should be_false
      gateway.store.session_batch(batch_id).try(&.seal_reason).should eq("flush")
    end

    it "未知命令回执且不写 transcript、不进批次；/help 由注册表渲染" do
      dir = gateway_tmp_dir("cmd-unknown-help")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_email_config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:zoe@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-unknown", "email", "test-acc", "zoe@example.com", "/bogus"))
      unknown_sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("unknown command: /bogus（可用 /help 查看）")) }
      unknown_sent.should be_true
      # 不写 transcript、不建 turn、不占调度面
      gateway.store.transcripts(session).map(&.content).should_not contain("/bogus")
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:cmd-unknown") }
      gateway.store.session_input?("cmd-unknown").should be_false

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-help", "email", "test-acc", "zoe@example.com", "/help"))
      help_sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("/steer <text> — ")) }
      help_sent.should be_true
      gateway.shutdown
      smtp.close
      provider.calls.should eq(0)
    end

    it "多行正文与路径文本照常走聊天，不被当成命令" do
      dir = gateway_tmp_dir("cmd-chat-fallthrough")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok", "ok"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_email_config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-multiline", "email", "test-acc", "kate@example.com", "/stop\nnext line"))
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-path", "email", "test-acc", "kate@example.com", "/etc/hosts"))
      multiline = wait_for(20.seconds) { gateway.store.task_status?("turn:cmd-multiline") == "done" }
      path = wait_for(20.seconds) { gateway.store.task_status?("turn:cmd-path") == "done" }
      gateway.shutdown
      smtp.close

      multiline.should be_true
      path.should be_true
      provider.calls.should eq(2)
      gateway.store.transcripts("agent:main:test-acc:email:kate@example.com").map(&.content).should contain("/etc/hosts")
    end

    it "email 剥离引用与签名后命中的命令立即执行，不再按原文漏回 LLM" do
      dir = gateway_tmp_dir("cmd-email-signature")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_email_config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:zoe@example.com"
      body = ["/stop", "", "-- ", "Zoe"].join('\n')

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-email-signature", "email", "test-acc", "zoe@example.com", body))
      sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("no active turn")) }
      done = wait_for(10.seconds) { gateway.store.intent_status("cmd-email-signature") == "done" }
      gateway.shutdown
      smtp.close

      sent.should be_true
      done.should be_true
      provider.calls.should eq(0)
      gateway.store.transcripts(session).map(&.content).should contain(body)
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:cmd-email-signature") }
    end

    it "非法命令立即回错误回执，不写 transcript、不进批次、不送 LLM" do
      dir = gateway_tmp_dir("cmd-invalid-immediate")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_email_config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:zoe@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-bad-arity", "email", "test-acc", "zoe@example.com", "/stop now"))
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-bad-name", "email", "test-acc", "zoe@example.com", "/Help"))
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-empty-name", "email", "test-acc", "zoe@example.com", "/ stop"))

      arity_sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("error: /stop does not accept arguments（usage: /stop）")) }
      name_sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("unknown command: /Help（可用 /help 查看）")) }
      empty_sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("error: missing command name（可用 /help 查看）")) }
      done = wait_for(10.seconds) do
        %w[cmd-bad-arity cmd-bad-name cmd-empty-name].all? { |id| gateway.store.intent_status(id) == "done" }
      end
      gateway.shutdown
      smtp.close

      arity_sent.should be_true
      name_sent.should be_true
      empty_sent.should be_true
      done.should be_true
      provider.calls.should eq(0)
      gateway.store.transcripts(session).should be_empty
      %w[cmd-bad-arity cmd-bad-name cmd-empty-name].each do |id|
        gateway.store.session_input?(id).should be_false
        expect_raises(DB::NoResultsError) { gateway.store.task("turn:#{id}") }
      end
    end

    it "commands.list 匿名返回与 /help 同源的元数据" do
      dir = gateway_tmp_dir("cmd-list")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(cmd_dispatch_tui_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil

      response = client.request("commands.list", {} of String => ::JSON::Any).should_not be_nil
      client.close
      gateway.shutdown
      response["ok"].as_bool.should be_true
      entries = response["payload"].as_h["commands"].as_a
      entries.map(&.["name"].as_s).should eq(["help", "status", "new", "stop", "flush", "steer", "approve", "deny", "fork"])
      entries.map(&.["usage"].as_s).should eq(
        ::Sebas::Platform::CLI::CommandRegistry.all.map(&.usage))
      elevated = entries.select(&.["elevated"].as_bool).map(&.["name"].as_s)
      elevated.should eq(["approve", "deny", "fork"])
      read_only = entries.select(&.["read_only"].as_bool).map(&.["name"].as_s)
      read_only.should eq(["help", "status"])
    end
  end
end
