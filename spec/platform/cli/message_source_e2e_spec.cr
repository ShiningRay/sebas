require "spec"
require "http"
require "../../../src/platform/cli/gateway"
require "../../../src/channels/email/adapter"
require "../../../src/orchestration/fork/snapshot_builder"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 来源元数据端到端（来源标记进 LLM 消息）：记录每次请求消息数组的 Provider。
class SourceCaptureProvider < ::Sebas::Providers::Provider
  getter seen_messages = [] of Array(::Sebas::Providers::Message)

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen_messages << messages
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def source_email_adapter(gateway : ::Sebas::Platform::CLI::Gateway,
                         smtp : FakeSmtpServer) : ::Sebas::Channels::Email::EmailChannelAdapter
  ::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  )
end

module Sebas
  describe "消息来源元数据（来源标记进 LLM 消息）" do
    it "渠道入站 → 调度批次 → 转录 → provider：首条 user 消息带首行来源标记，正文列不改" do
      dir = gateway_tmp_dir("message-source-e2e")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = SourceCaptureProvider.new("fake/capture", "got it")
      gateway = ::Sebas::Platform::CLI::Gateway.new(gw_test_config, dir) do |_agent, _key|
        provider
      end
      gateway.channels.register(source_email_adapter(gateway, smtp))

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-source-1", "email", "test-acc", "alice@example.com", "what is the budget?",
        source: ::Sebas::Platform::Bus::SourceContext.new(subject: "Re: budget")
      ))
      gateway.run
      wait_for { gateway.store.intent_status("evt-source-1") == "done" }.should be_true
      gateway.shutdown
      smtp.close

      key = "agent:main:test-acc:email:alice@example.com"
      # 转录：正文列仍是用户原话，来源在旁列
      row = gateway.store.transcripts(key).find { |candidate| candidate.role == "user" }.should_not be_nil
      row.content.should eq("what is the budget?")
      row.source.try(&.channel).should eq("email")
      row.source.try(&.account).should eq("test-acc")
      row.source.try(&.peer).should eq("alice@example.com")
      row.source.try(&.subject).should eq("Re: budget")

      # provider：system 之后的首条 user 消息 = 首行来源标记 + 原文
      provider.seen_messages.size.should eq(1)
      messages = provider.seen_messages.first
      messages.first.role.should eq("system")
      first_user = messages[1]
      first_user.role.should eq("user")
      first_user.content.should eq(
        "[source channel=email account=test-acc peer=alice@example.com subject=\"Re: budget\" " \
        "time=#{row.created_at}]\nwhat is the budget?"
      )
    end

    it "重放路径（intent 载荷整记录反序列化）：来源上下文随重放保真" do
      smtp = FakeSmtpServer.new
      smtp.serve
      dir = gateway_tmp_dir("message-source-replay")
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      payload = ::Sebas::Platform::Bus::InboundMessage.new(
        "evt-source-replay", "email", "test-acc", "dan@example.com", "resume this",
        source: ::Sebas::Platform::Bus::SourceContext.new(sender_id: "dan+list@example.com", subject: "Resume")
      ).to_json
      store.record_intent("evt-source-replay", "message", payload)
      store.finish_intent("evt-source-replay", "dispatched")
      store.close

      provider = SourceCaptureProvider.new("fake/capture", "recovered reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(gw_test_config, dir) do |_agent, _key|
        provider
      end
      gateway.channels.register(source_email_adapter(gateway, smtp))
      gateway.run
      gateway.replay_unfinished
      wait_for { gateway.store.intent_status("evt-source-replay") == "done" }.should be_true
      gateway.shutdown
      smtp.close

      row = gateway.store.transcripts("agent:main:test-acc:email:dan@example.com")[0]
      row.content.should eq("resume this")
      row.source.try(&.subject).should eq("Resume")
      first_user = provider.seen_messages.first[1]
      first_user.content.starts_with?(
        "[source channel=email account=test-acc peer=dan@example.com sender=dan+list@example.com " \
        "subject=\"Resume\" time="
      ).should be_true
      first_user.content.ends_with?("]\nresume this").should be_true
    end

    it "控制命令回执路径：命令原文同样带来源落库" do
      smtp = FakeSmtpServer.new
      smtp.serve
      dir = gateway_tmp_dir("message-source-receipt")
      gateway = ::Sebas::Platform::CLI::Gateway.new(gw_test_config, dir) do |agent, _key|
        ::Sebas::Providers::FakeProvider.new(agent.model, ["unused"])
      end
      gateway.channels.register(source_email_adapter(gateway, smtp))
      gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-source-stop", "email", "test-acc", "erin@example.com", "/stop",
        source: ::Sebas::Platform::Bus::SourceContext.new(subject: "stop me")
      ))
      rows = gateway.store.transcripts("agent:main:test-acc:email:erin@example.com")
      rows[0].role.should eq("user")
      rows[0].content.should eq("/stop")
      rows[0].source.try(&.subject).should eq("stop me")
      rows[1].role.should eq("agent") # 回执行不带来源
      rows[1].source.should be_nil
      gateway.shutdown
      smtp.close
    end

    it "fork 快照与主 turn 历史同一映射：带来源的父会话行带标记，tool 行转 user" do
      key = "agent:main:work:lark:ou_1"
      rows = [
        ::Sebas::Platform::Store::TranscriptRow.new(1_i64, key, "user", "check the plan", "2026-12-19T09:00:00Z",
          source: ::Sebas::Platform::Bus::MessageSource.new("lark", "work", "ou_1", "group", "ou_9")),
        ::Sebas::Platform::Store::TranscriptRow.new(2_i64, key, "tool", "memory.search: hit", "2026-12-19T09:00:05Z"),
        ::Sebas::Platform::Store::TranscriptRow.new(3_i64, key, "agent", "looks fine", "2026-12-19T09:00:09Z"),
      ]
      input = ::Sebas::Orchestration::Fork::SnapshotBuilder::Input.new(
        task: "research it", count: 1, window: nil, include: nil, tools: nil, role: nil,
        mode: "allSettled", deadline: 60
      )
      messages = ::Sebas::Orchestration::Fork::SnapshotBuilder.build(rows, "persona", "", input, 1)
      messages[0].role.should eq("system")
      messages[1..3].map(&.role).should eq(["user", "user", "assistant"])
      messages[1].content.should eq(
        "[source channel=lark account=work peer=ou_1 chat=group sender=ou_9 time=2026-12-19T09:00:00Z]\ncheck the plan"
      )
      messages[2].content.should eq("memory.search: hit")
      messages[3].content.should eq("looks fine")
      messages.last.content.should eq("research it")
    end

    it "真实 HttpProvider 线上载荷：OpenAI 兼容请求体的 user 消息即「首行标记 + 原文」" do
      bodies = Channel(String).new(4)
      wire = HTTP::Server.new do |context|
        bodies.send(context.request.body.try(&.gets_to_end) || "")
        context.response.content_type = "application/json"
        context.response.print %({"choices": [{"message": {"role": "assistant", "content": "wire reply"}}]})
      end
      address = wire.bind_tcp("127.0.0.1", 0)
      spawn { wire.listen }

      dir = gateway_tmp_dir("message-source-wire")
      smtp = FakeSmtpServer.new
      smtp.serve
      stub = ::Sebas::Providers::Spec.new("stub", "http://#{address.address}:#{address.port}", "openai")
      gateway = ::Sebas::Platform::CLI::Gateway.new(gw_test_config, dir) do |_agent, _key|
        ::Sebas::Providers::HttpProvider.new(stub, "stub-model", "test-key")
      end
      gateway.channels.register(source_email_adapter(gateway, smtp))
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-wire-1", "email", "test-acc", "wire@example.com", "ping over the wire",
        source: ::Sebas::Platform::Bus::SourceContext.new(subject: "Wire check")
      ))
      gateway.run
      wait_for { gateway.store.intent_status("evt-wire-1") == "done" }.should be_true
      gateway.shutdown
      smtp.close
      wire.close

      # 模型侧实际收到的请求体：system + user；user 的 content = 首行来源标记 + 原文
      request = JSON.parse(bodies.receive)
      request["model"].as_s.should eq("stub-model")
      messages = request["messages"].as_a
      messages[0]["role"].as_s.should eq("system")
      messages[0]["content"].as_s.should_not contain("[source")
      user = messages[1]
      user["role"].as_s.should eq("user")
      content = user["content"].as_s
      content.starts_with?(
        "[source channel=email account=test-acc peer=wire@example.com subject=\"Wire check\" time="
      ).should be_true
      content.ends_with?("]\nping over the wire").should be_true
      content.lines.size.should eq(2)
    end
  end
end
