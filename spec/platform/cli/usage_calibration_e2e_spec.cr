require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/sessions/compaction/token_estimate"
require "../../../src/providers/resilience"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

UCE_TOOL_CALL = "```json\n{\"tool\": \"session.read\", \"args\": {}}\n```"

# 确定性 usage provider：turn 请求走 stream（可按模式回报 usage），压缩请求走 complete。
class UceProvider < ::Sebas::Providers::Provider
  getter stream_requests = [] of Array(::Sebas::Providers::Message)
  getter compaction_requests = [] of Array(::Sebas::Providers::Message)
  property usage_mode : Symbol = :none
  property script : Array(String)? = nil
  property? fail_next = false
  property? always_fail = false
  property summary_text = "token 摘要"
  @first_estimate = nil.as(Int64?)
  @mutex = Mutex.new

  def initialize(@model : String = "fake/chat")
    super(@model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @mutex.synchronize do
      if messages.first?.try(&.content).to_s.includes?("你是会话压缩器")
        @compaction_requests << messages
        ::Sebas::Providers::Completion.new(@summary_text, nil)
      else
        ::Sebas::Providers::Completion.new("complete-reply", nil)
      end
    end
  end

  def stream(messages : Array(::Sebas::Providers::Message),
             &block : ::Sebas::Providers::StreamEvent -> Nil) : Nil
    fail_call = false
    text = "turn-reply"
    usage = nil.as(::Sebas::Providers::Usage?)
    @mutex.synchronize do
      call_no = @stream_requests.size + 1
      @stream_requests << messages
      if @always_fail || @fail_next
        @fail_next = false if @fail_next
        fail_call = true
      else
        if script = @script
          text = script[call_no - 1]? || "script exhausted"
        end
        usage = case @usage_mode
                when :x3_each
                  est = ::Sebas::Sessions::Compaction::TokenEstimate.estimate_messages(messages)
                  total = (est * 3).to_i64
                  ::Sebas::Providers::Usage.new(input_tokens: total, output_tokens: 5_i64,
                    total_input_tokens: total)
                when :x3_first
                  est = (@first_estimate ||= ::Sebas::Sessions::Compaction::TokenEstimate.estimate_messages(messages))
                  total = (est * 3).to_i64
                  ::Sebas::Providers::Usage.new(input_tokens: total, output_tokens: 5_i64,
                    total_input_tokens: total)
                end
      end
    end
    now = Time.instant
    block.call(::Sebas::Providers::StreamStarted.new(now))
    if fail_call
      block.call(::Sebas::Providers::StreamFailed.new(code: "fake_stream_failure",
        message: "injected stream failure", first_text_at: nil, retryable: true))
      return
    end
    block.call(::Sebas::Providers::StreamTextDelta.new(text, now)) unless text.empty?
    block.call(::Sebas::Providers::StreamCompleted.new(usage, text.empty? ? nil : now))
  end
end

def uce_config(compaction_yaml : String, agent_model : String = "fake/chat") : ::Sebas::Platform::Config::Config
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
    "    model: #{agent_model}",
    "    compaction: #{compaction_yaml}",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def uce_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                provider : ::Sebas::Providers::Provider,
                smtp : FakeSmtpServer) : ::Sebas::Platform::CLI::Gateway
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
    provider
  end
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway
end

def uce_send(gateway : ::Sebas::Platform::CLI::Gateway, peer : String,
             event_id : String, content : String) : Nil
  session = ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
  gateway.lifecycle_store.touch(session, "main", "user")
  gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, content))
end

def uce_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

module Sebas
  describe "usage 校准接线（M11.6-WP3 #982，契约 §4.4/E9–E12）" do
    it "E9 首轮 ×3 校准让下一 turn 达到阈值触发封口；无样本对照组不触发" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      high = "{token: {threshold_tokens: 100000}, idle: {enabled: false, min_tokens: 1}}"
      high_config = uce_config(high)
      peer = "uce-e9@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)

      dir_learn = gateway_tmp_dir("uce-e9-learn")
      smtp_learn = FakeSmtpServer.new
      smtp_learn.serve
      provider_learn = UceProvider.new
      provider_learn.usage_mode = :none
      gateway_learn = uce_gateway(high_config, dir_learn, provider_learn, smtp_learn)

      dir_a = gateway_tmp_dir("uce-e9-a")
      smtp_a = FakeSmtpServer.new
      smtp_a.serve
      provider_a = UceProvider.new
      provider_a.usage_mode = :x3_each
      gateway_a = uce_gateway(high_config, dir_a, provider_a, smtp_a)

      dir_c = gateway_tmp_dir("uce-e9-c")
      smtp_c = FakeSmtpServer.new
      smtp_c.serve
      provider_c = UceProvider.new
      provider_c.usage_mode = :none
      gateway_c = uce_gateway(high_config, dir_c, provider_c, smtp_c)

      begin
        # 学习第二 turn 边界前缀估算：高阈值下两轮都不封口，第二轮首轮请求即边界 messages
        uce_send(gateway_learn, peer, "uce-e9-learn1", "hello one")
        uce_send(gateway_learn, peer, "uce-e9-learn2", "second message")
        gateway_learn.store.sealed_topic_segments(session, 10).should be_empty
        provider_learn.stream_requests.size.should eq(2)
        boundary_estimate = Sessions::Compaction::TokenEstimate.estimate_messages(provider_learn.stream_requests[1])
        boundary_estimate.should be > 0
        target = (boundary_estimate * 2).to_i32
        calibrated_config = uce_config(
          "{token: {threshold_tokens: #{target}}, idle: {enabled: false, min_tokens: 1}}")

        # 校准组：turn1 首轮 usage = 3 × estimate，样本 ratio=3；turn2 阈值 = 2 × boundary_estimate
        ::Sebas::Platform::Config::CURRENT.set(high_config)
        uce_send(gateway_a, peer, "uce-e9-a1", "hello one")
        sample = uce_unwrap(gateway_a.usage_samples.get(session, "fake/chat"))
        sample.ratio.should be_close(3.0, 1e-9)
        sample.model.should eq("fake/chat")
        gateway_a.store.sealed_topic_segments(session, 10).should be_empty

        ::Sebas::Platform::Config::CURRENT.set(calibrated_config)
        trigger_id = uce_unwrap(gateway_a.store.last_transcript_id(session)) + 1
        uce_send(gateway_a, peer, "uce-e9-a2", "second message")

        gateway_a.store.sealed_topic_segments(session, 10).size.should eq(1)
        provider_a.compaction_requests.size.should eq(1)
        open = uce_unwrap(gateway_a.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        gateway_a.store.task_status?("turn:uce-e9-a2").should eq("done")

        # 对照组：无样本按 ratio=1，同阈值不触发
        ::Sebas::Platform::Config::CURRENT.set(high_config)
        uce_send(gateway_c, peer, "uce-e9-c1", "hello one")
        gateway_c.usage_samples.get(session, "fake/chat").should be_nil
        ::Sebas::Platform::Config::CURRENT.set(calibrated_config)
        uce_send(gateway_c, peer, "uce-e9-c2", "second message")
        provider_c.stream_requests.size.should eq(2)
        Sessions::Compaction::TokenEstimate.estimate_messages(
          provider_c.stream_requests[1]).should eq(boundary_estimate)
        gateway_c.store.sealed_topic_segments(session, 10).should be_empty
        provider_c.compaction_requests.size.should eq(0)
        gateway_c.store.task_status?("turn:uce-e9-c2").should eq("done")
      ensure
        gateway_learn.shutdown
        smtp_learn.close
        gateway_a.shutdown
        smtp_a.close
        gateway_c.shutdown
        smtp_c.close
        FileUtils.rm_rf(dir_learn)
        FileUtils.rm_rf(dir_a)
        FileUtils.rm_rf(dir_c)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E10 首轮失败与 usage 缺失不更新已有样本" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      high = "{token: {threshold_tokens: 100000}, idle: {enabled: false, min_tokens: 1}}"
      peer = "uce-e10@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      dir = gateway_tmp_dir("uce-e10")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = UceProvider.new
      provider.usage_mode = :x3_each
      gateway = uce_gateway(uce_config(high), dir, provider, smtp)

      begin
        uce_send(gateway, peer, "uce-e10-1", "hello one")
        uce_unwrap(gateway.usage_samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)

        # 首轮请求失败：不更新样本（保留原 3.0 样本）
        provider.fail_next = true
        uce_send(gateway, peer, "uce-e10-2", "second message")
        uce_unwrap(gateway.usage_samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)
        provider.stream_requests.size.should eq(2)

        # 首轮无 usage：不更新样本
        provider.usage_mode = :none
        uce_send(gateway, peer, "uce-e10-3", "third message")
        uce_unwrap(gateway.usage_samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)
        provider.stream_requests.size.should eq(3)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E10 备用模型接棒（fallback_count > 0）即使成功模型同名也不写入样本" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      high = "{token: {threshold_tokens: 100000}, idle: {enabled: false, min_tokens: 1}}"
      peer = "uce-e10-fb@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      dir = gateway_tmp_dir("uce-e10-fb")
      smtp = FakeSmtpServer.new
      smtp.serve
      primary = UceProvider.new("fake/chat")
      primary.always_fail = true
      secondary = UceProvider.new("fake/chat")
      secondary.usage_mode = :x3_each
      resilient = ::Sebas::Providers::ResilientProvider.new(
        [primary.as(::Sebas::Providers::Provider), secondary.as(::Sebas::Providers::Provider)],
        ::Sebas::Providers::RetryPolicy.new(1, 1.millisecond, 2.milliseconds),
        ->(_delay : Time::Span) { nil }
      )
      gateway = uce_gateway(uce_config(high), dir, resilient, smtp)

      begin
        uce_send(gateway, peer, "uce-e10-fb1", "hello one")
        primary.stream_requests.size.should eq(1)
        secondary.stream_requests.size.should eq(1)
        gateway.usage_samples.get(session, "fake/chat").should be_nil
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E12 含 3 轮工具调用的 turn 只保留首轮样本（后续轮 usage 不覆盖）" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      high = "{token: {threshold_tokens: 100000}, idle: {enabled: false, min_tokens: 1}}"
      peer = "uce-e12@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      dir = gateway_tmp_dir("uce-e12")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = UceProvider.new
      provider.usage_mode = :x3_first
      provider.script = [UCE_TOOL_CALL, UCE_TOOL_CALL, UCE_TOOL_CALL, "final answer"]
      gateway = uce_gateway(uce_config(high), dir, provider, smtp)

      begin
        uce_send(gateway, peer, "uce-e12-1", "hello one")
        gateway.store.task_status?("turn:uce-e12-1").should eq("done")
        provider.stream_requests.size.should eq(4)
        sample = uce_unwrap(gateway.usage_samples.get(session, "fake/chat"))
        sample.ratio.should be_close(3.0, 1e-9)
        gateway.store.sealed_topic_segments(session, 10).should be_empty
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end
  end
end
