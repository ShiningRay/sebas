require "spec"
require "http"
require "log/memory_backend"
require "log/setup"
require "../../../src/platform/cli/gateway"
require "../../../src/channels/lark/callback"
require "../../support/gateway_spec_helper"

# 测试账号显式允许凭据不全且只给 app_id：凭据不齐使 Gateway 不自动装配 Lark
# 适配器，入站适配器由用例显式注入本地 bus，避免 FakeProvider 回复触发真实出站；
# Gateway 仍只负责路由、会话与转录。
private def conversation_gateway_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(gw_random_port_yaml + "\n" + <<-YAML)
    channels:
      lark:
        accounts:
          - id: lark-a
            allow_missing_credentials: true
            platform: feishu.cn
            receive: ws-longconn
            credentials: { app_id: a1 }
          - id: lark-b
            allow_missing_credentials: true
            platform: feishu.cn
            receive: ws-longconn
            credentials: { app_id: a2 }
    agents:
      main: { model: fake/chat }
      group-a: { model: fake/chat }
      group-b: { model: fake/chat }
      shared-a: { model: fake/chat }
      shared-b: { model: fake/chat }
      callback-one: { model: fake/chat }
      callback-two: { model: fake/chat }
    bindings:
      - { channel: lark, account: "*", peer: "*", agent: main }
      - { channel: lark, account: lark-a, peer: "oc_a", agent: group-a }
      - { channel: lark, account: lark-a, peer: "oc_b", agent: group-b }
      - { channel: lark, account: lark-a, peer: "oc_shared", agent: shared-a }
      - { channel: lark, account: lark-b, peer: "oc_shared", agent: shared-b }
      - { channel: lark, account: lark-a, peer: "oc_one", agent: callback-one }
      - { channel: lark, account: lark-a, peer: "oc_two", agent: callback-two }
    YAML
end

private def lark_group_message(event_id : String, account : String, chat_id : String,
                               sender : String, content : String) : ::Sebas::Platform::Bus::InboundMessage
  ::Sebas::Platform::Bus::ConversationTarget.new(
    channel_type: "lark", account_id: account, conversation_type: "group",
    conversation_id: chat_id, sender_id: sender,
  ).to_inbound(event_id, content)
end

private def conversation_log_backend : Log::MemoryBackend
  backend = Log::MemoryBackend.new
  Log.setup do |config|
    config.bind "sebas.gateway", :warn, backend
    config.bind "*", :error, Log::IOBackend.new
  end
  backend
end

# #927 E2/E3/E7/E9：Gateway 会话键取规范化后的对话目标，发送者只进来源元数据。
module Sebas
  describe "ConversationTarget → Gateway 会话隔离" do
    after_each do
      ::Log.setup_from_env(default_level: :none)
    end

    it "E2/E3：同发送者进两群成两个会话；同群两发送者共用一个会话且各自保留 sender_id" do
      dir = gateway_tmp_dir("conversation-session-e2e")
      gateway = ::Sebas::Platform::CLI::Gateway.new(conversation_gateway_config, dir) do |agent, _key|
        ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
      end

      gateway.process_message(lark_group_message("evt-a-1", "lark-a", "oc_a", "ou_alice", "in a"))
      gateway.process_message(lark_group_message("evt-b-1", "lark-a", "oc_b", "ou_alice", "in b"))
      gateway.process_message(lark_group_message("evt-a-2", "lark-a", "oc_a", "ou_bob", "also in a"))

      key_a = Agents.session_key("group-a", "lark-a", "lark", "oc_a")
      key_b = Agents.session_key("group-b", "lark-a", "lark", "oc_b")
      rows_a = gateway.store.transcripts(key_a).select { |row| row.role == "user" }
      rows_b = gateway.store.transcripts(key_b).select { |row| row.role == "user" }

      rows_a.map(&.content).should eq(["in a", "also in a"])
      rows_a.map { |row| row.source.try(&.sender_id) }.should eq(["ou_alice", "ou_bob"])
      rows_a.map { |row| row.source.try(&.peer) }.should eq(["oc_a", "oc_a"])
      rows_b.map(&.content).should eq(["in b"])
      rows_b.first.source.try(&.sender_id).should eq("ou_alice")
      gateway.shutdown
    end

    it "E7/E9：同 conversation_id 跨账号是两个会话；私聊仍用原 open_id 键" do
      dir = gateway_tmp_dir("conversation-session-e7")
      gateway = ::Sebas::Platform::CLI::Gateway.new(conversation_gateway_config, dir) do |agent, _key|
        ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
      end
      gateway.process_message(lark_group_message("evt-same-a", "lark-a", "oc_shared", "ou_alice", "a"))
      gateway.process_message(lark_group_message("evt-same-b", "lark-b", "oc_shared", "ou_alice", "b"))

      key_a = Agents.session_key("shared-a", "lark-a", "lark", "oc_shared")
      key_b = Agents.session_key("shared-b", "lark-b", "lark", "oc_shared")
      key_a.should_not eq(key_b)
      gateway.store.transcripts(key_a).map(&.content).should contain("a")
      gateway.store.transcripts(key_b).map(&.content).should contain("b")

      private_target = ::Sebas::Platform::Bus::ConversationTarget.new(
        channel_type: "lark", account_id: "lark-a", conversation_type: "p2p",
        conversation_id: "ou_legacy", sender_id: "ou_legacy",
      )
      private_message = private_target.to_inbound("evt-private", "hello")
      private_message.peer.should eq("ou_legacy")
      gateway.process_message(private_message)
      gateway.store.transcripts(Agents.session_key("main", "lark-a", "lark", "ou_legacy"))
        .map(&.content).should contain("hello")
      Agents.session_key("main", "lark-a", "lark", "ou_legacy").should eq(
        "agent:main:lark-a:lark:ou_legacy")
      gateway.shutdown
    end

    it "Lark 回调入站经 Gateway：群聊目的地取 chat_id，同发送者跨群仍分开" do
      dir = gateway_tmp_dir("conversation-session-lark-callback")
      gateway = ::Sebas::Platform::CLI::Gateway.new(conversation_gateway_config, dir) do |agent, _key|
        ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
      end
      accounts = (gateway.config.channels.lark || raise "missing lark config").accounts
      adapter = ::Sebas::Channels::Lark::LarkCallbackAdapter.new(accounts.find! { |item| item.id == "lark-a" }, gateway.bus, gateway.store)

      ["one", "two"].each_with_index do |chat_suffix, index|
        body = %({"header":{"event_id":"evt-lark-#{index}","event_type":"im.message.receive_v1"},"event":{"sender":{"sender_id":{"open_id":"ou_alice"}},"message":{"chat_id":"oc_#{chat_suffix}","chat_type":"group","content":"in #{chat_suffix}"}}})
        adapter.handle_callback(HTTP::Request.new("POST", "/lark", body: body)).status.should eq(200)
        event = gateway.bus.receive?(2.seconds).should be_a(::Sebas::Platform::Bus::InboundMessage)
        gateway.process_message(event.as(::Sebas::Platform::Bus::InboundMessage))
      end

      ["one", "two"].each_with_index do |chat_suffix, index|
        agent_name = ["callback-one", "callback-two"][index]
        key = Agents.session_key(agent_name, "lark-a", "lark", "oc_#{chat_suffix}")
        rows = gateway.store.transcripts(key).select { |row| row.role == "user" }
        rows.map(&.content).should eq(["in #{chat_suffix}"])
        rows.first.source.try(&.sender_id).should eq("ou_alice")
        rows.first.source.try(&.peer).should eq("oc_#{chat_suffix}")
      end
      gateway.shutdown
    end

    it "无群显式绑定 fail-closed 丢弃，审计包含会话形态" do
      backend = conversation_log_backend
      dir = gateway_tmp_dir("conversation-session-unbound")
      gateway = ::Sebas::Platform::CLI::Gateway.new(conversation_gateway_config, dir) do |agent, _key|
        ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
      end
      begin
        gateway.process_message(lark_group_message("evt-unbound", "lark-a", "oc_missing", "ou_alice", "lost"))
        line = backend.entries.map(&.message.to_s).join("\n")
        line.should contain("audit: inbound dropped without matching binding")
        line.should contain("peer=oc_missing")
        line.should contain("conversation_type=group")
        gateway.store.intent_status("evt-unbound").should eq("failed")
        key = Agents.session_key("main", "lark-a", "lark", "oc_missing")
        gateway.store.transcripts(key).should be_empty
      ensure
        gateway.shutdown
      end
    end
  end
end
