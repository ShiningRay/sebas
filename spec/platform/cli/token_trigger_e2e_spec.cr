require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/sessions/compaction/idle_sealer"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# spec 助手（顶层，tte_ 前缀避免与其它 spec 文件撞名）
def tte_config(compaction_yaml : String = "{token: {threshold_tokens: 20}, idle: {min_tokens: 1}}") : ::Sebas::Platform::Config::Config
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
    "    compaction: #{compaction_yaml}",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def tte_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                provider : TteProvider, smtp : FakeSmtpServer) : ::Sebas::Platform::CLI::Gateway
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
    provider.as(::Sebas::Providers::Provider)
  end
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway
end

def tte_send(gateway : ::Sebas::Platform::CLI::Gateway, peer : String,
             event_id : String, content : String) : Nil
  session = ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
  gateway.lifecycle_store.touch(session, "main", "user")
  gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, content))
end

def tte_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def tte_normalized_turns(provider : TteProvider) : Array(Array({String, String}))
  provider.turns.map do |messages|
    messages.map do |message|
      {message.role, message.content.gsub(/time=[^\]]+/, "time=T")}
    end
  end
end

def tte_run_turns(config : ::Sebas::Platform::Config::Config, name : String,
                  peer : String, inputs : Array(String)) : NamedTuple(turns: Array(Array({String, String})), compactions: Int32, sealed: Int32)
  dir = gateway_tmp_dir(name)
  smtp = FakeSmtpServer.new
  smtp.serve
  provider = TteProvider.new
  gateway = tte_gateway(config, dir, provider, smtp)
  session = ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
  begin
    inputs.each_with_index do |content, index|
      tte_send(gateway, peer, "#{name}-#{index}", content)
    end
    {turns: tte_normalized_turns(provider), compactions: provider.compaction_requests.size,
     sealed: gateway.store.sealed_topic_segments(session, 10).size}
  ensure
    gateway.shutdown
    smtp.close
    FileUtils.rm_rf(dir)
  end
end

# 同时服务 chat 与压缩请求的确定性 provider：压缩请求按 LLMCompactor 系统提示词识别
class TteProvider < ::Sebas::Providers::Provider
  getter turns = [] of Array(::Sebas::Providers::Message)
  getter compaction_requests = [] of Array(::Sebas::Providers::Message)
  property? fail_compaction = false
  property summary_text = "token 摘要"

  def initialize
    super("fake/chat")
    @mutex = Mutex.new
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @mutex.synchronize do
      if messages.first?.try(&.content).to_s.includes?("你是会话压缩器")
        @compaction_requests << messages
        if @fail_compaction
          ::Sebas::Providers::Completion.error("compactor down")
        else
          ::Sebas::Providers::Completion.new(@summary_text, nil)
        end
      else
        @turns << messages
        ::Sebas::Providers::Completion.new("turn-reply", nil)
      end
    end
  end
end

# 闲置封口在途阻塞桩（E6 竞态注入用）
class TteBlockingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  getter started = Channel(Nil).new(1)
  getter release = Channel(Nil).new(1)

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @started.send(nil)
    @release.receive
    ::Sebas::Sessions::Compaction::CompactionResult.new("idle 摘要", 7, 0)
  end
end

module Sebas
  describe "turn 边界 token 触发与封口（M11.6-WP2 #981，契约 §6 E1–E7、E13）" do
    it "E1/E2 触发封口并保留触发消息：锚点取倒数第二条，摘要含新段、open 段首条为触发消息" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      dir = gateway_tmp_dir("tte-e1")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = TteProvider.new
      gateway = tte_gateway(tte_config, dir, provider, smtp)
      peer = "e1@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      begin
        tte_send(gateway, peer, "tte-e1-1", "hello one")
        gateway.store.sealed_topic_segments(session, 10).should be_empty
        provider.compaction_requests.size.should eq(0)
        trigger_id = tte_unwrap(gateway.store.last_transcript_id(session)) + 1

        tte_send(gateway, peer, "tte-e1-2", "trigger message")

        gateway.store.task_status?("turn:tte-e1-2").should eq("done")
        # 压缩输入：只含 [open.first, 锚点] 的原文，触发消息不进摘要
        provider.compaction_requests.size.should eq(1)
        prompt = provider.compaction_requests[0].last.content
        prompt.should contain("会话共 2 条转写")
        prompt.should contain("hello one")
        prompt.should contain("turn-reply")
        prompt.should_not contain("trigger message")

        sealed = gateway.store.sealed_topic_segments(session, 10)
        sealed.size.should eq(1)
        sealed.first.status.should eq("sealed")
        sealed.first.summary_text.should eq("token 摘要")
        sealed.first.last_transcript_id.should eq(trigger_id - 1)
        open = tte_unwrap(gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")

        # E2：该 turn 首轮请求 = 摘要列表（含新段）+ open 段触发消息
        provider.turns.size.should eq(2)
        second = provider.turns[1]
        second[0].role.should eq("system")
        second[1].role.should eq("system")
        second[1].content.should contain("token 摘要")
        open_messages = second[2..]
        open_messages.size.should eq(1)
        open_messages.first.content.should contain("trigger message")
        open_messages.any?(&.content.includes?("hello one")).should be_false
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E3 不触发四情形：不封口、不调压缩器，首轮消息与对照组一致" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        control_off = tte_run_turns(
          tte_config("{token: {enabled: false, threshold_tokens: 20}, idle: {min_tokens: 1}}"),
          "tte-ctl-off", "e3@example.com", ["hello one", "second"])
        control_high = tte_run_turns(
          tte_config("{token: {threshold_tokens: 100000}, idle: {min_tokens: 1}}"),
          "tte-ctl-high", "e3@example.com", ["hello one", "second"])
        control_single = tte_run_turns(
          tte_config("{token: {enabled: false, threshold_tokens: 20}, idle: {min_tokens: 1}}"),
          "tte-ctl-single", "e3-single@example.com", ["only one"])

        # 1) 估算低于阈值
        below = tte_run_turns(
          tte_config("{token: {threshold_tokens: 100000}, idle: {min_tokens: 1}}"),
          "tte-below", "e3@example.com", ["hello one", "second"])
        below[:compactions].should eq(0)
        below[:sealed].should eq(0)
        below[:turns].should eq(control_high[:turns])

        # 2) enabled=false
        disabled = tte_run_turns(
          tte_config("{token: {enabled: false, threshold_tokens: 20}, idle: {min_tokens: 1}}"),
          "tte-disabled", "e3@example.com", ["hello one", "second"])
        disabled[:compactions].should eq(0)
        disabled[:sealed].should eq(0)
        disabled[:turns].should eq(control_high[:turns])

        # 3) open 段只有一条原文（首 turn 边界）
        single = tte_run_turns(
          tte_config("{token: {threshold_tokens: 20}, idle: {min_tokens: 1}}"),
          "tte-single", "e3-single@example.com", ["only one"])
        single[:compactions].should eq(0)
        single[:sealed].should eq(0)
        single[:turns].should eq(control_single[:turns])

        # 4) 可封部分 < min_tokens
        min_blocked = tte_run_turns(
          tte_config("{token: {threshold_tokens: 20}, idle: {min_tokens: 100000}}"),
          "tte-min", "e3@example.com", ["hello one", "second"])
        min_blocked[:compactions].should eq(0)
        min_blocked[:sealed].should eq(0)
        min_blocked[:turns].should eq(control_high[:turns])
        control_off[:compactions].should eq(0)
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E4 fork_child 不触发" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      dir = gateway_tmp_dir("tte-fork")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = TteProvider.new
      gateway = tte_gateway(tte_config, dir, provider, smtp)
      fork_key = "agent:main:test-acc:email:parent@example.com:internal:fork:f1"
      begin
        gateway.lifecycle_store.touch(fork_key, "main", "fork_child", "f1")
        gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
          "tte-fork-1", "email", "test-acc", "fork@example.com", "hello fork"),
          admitted_session: fork_key)

        provider.compaction_requests.size.should eq(0)
        gateway.store.sealed_topic_segments(fork_key, 10).should be_empty
        gateway.store.open_topic_segment(fork_key).should be_nil
        provider.turns.size.should eq(1)
        provider.turns[0].size.should eq(2) # system + 唯一 user 原文，无摘要消息
        gateway.store.task_status?("turn:tte-fork-1").should eq("done")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E5 压缩器失败不阻塞：段保持 open，turn 按未封口前缀完成、回复不变" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      dir = gateway_tmp_dir("tte-fail")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = TteProvider.new
      provider.fail_compaction = true
      gateway = tte_gateway(tte_config, dir, provider, smtp)
      peer = "e5@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      begin
        tte_send(gateway, peer, "tte-e5-1", "hello one")
        tte_send(gateway, peer, "tte-e5-2", "second message")

        gateway.store.task_status?("turn:tte-e5-2").should eq("done")
        provider.compaction_requests.size.should eq(1)
        gateway.store.sealed_topic_segments(session, 10).should be_empty
        open = tte_unwrap(gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(1_i64)
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")

        # 本 turn 首轮消息仍是未封口前缀：system + 原文行，无摘要消息
        provider.turns.size.should eq(2)
        second = provider.turns[1]
        second.size.should eq(4)
        second.none?(&.content.includes?("话题摘要")).should be_true
        second[3].content.should contain("second message")
        smtp.mails.last[:payload].should contain("turn-reply")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E6 锚点竞态：闲置压缩在途时新消息命中 token 路径，只落一条摘要且段首尾相接" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      dir = gateway_tmp_dir("tte-race")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = TteProvider.new
      gateway = tte_gateway(tte_config, dir, provider, smtp)
      peer = "e6@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      begin
        tte_send(gateway, peer, "tte-e6-1", "first message")
        trigger_id = tte_unwrap(gateway.store.last_transcript_id(session)) + 1
        at = (::Time.utc - 40.minutes).to_rfc3339(fraction_digits: 9)
        gateway.store.db.exec("UPDATE sessions SET last_active_at = ? WHERE session_key = ?", at, session)

        compactor = TteBlockingCompactor.new
        sealer = Sessions::Compaction::IdleSealer.new(gateway.store, gateway.lifecycle_store,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { gateway.config })
        idle_result = Channel(Int32).new(1)
        spawn do
          idle_result.send(sealer.scan_once)
        end
        compactor.started.receive # 闲置压缩调用在途

        # 新消息到达并命中 token 路径（先提交）
        tte_send(gateway, peer, "tte-e6-2", "trigger during idle")
        gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        gateway.store.sealed_topic_segments(session, 10).first.summary_text.should eq("token 摘要")

        # 放行闲置压缩：提交前复核发现 open 段已变更 → SealConflict，不落第二条摘要
        compactor.release.send(nil)
        idle_count = idle_result.receive
        idle_count.should eq(0)
        compactor.calls.should eq(1)
        provider.compaction_requests.size.should eq(1)

        sealed = gateway.store.sealed_topic_segments(session, 10)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("token 摘要")
        sealed.first.last_transcript_id.should eq(trigger_id - 1)
        open = tte_unwrap(gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        open.first_transcript_id.should eq(sealed.first.last_transcript_id + 1)
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E7 每轮至多一次：封口后前缀仍超阈值只记 warn，不二次封口" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      dir = gateway_tmp_dir("tte-e7")
      agent_dir = Path[dir, "agents", "main"]
      FileUtils.mkdir_p(agent_dir)
      File.write(agent_dir / "SOUL.md", "人格" * 3000) # 注入 system 消息，封口后仍超阈值
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = TteProvider.new
      gateway = tte_gateway(tte_config("{token: {threshold_tokens: 50}, idle: {min_tokens: 1}}"),
        dir, provider, smtp)
      peer = "e7@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      begin
        tte_send(gateway, peer, "tte-e7-1", "hello one")
        trigger_id = tte_unwrap(gateway.store.last_transcript_id(session)) + 1

        ::Log.capture("sebas.gateway", :warn) do |logs|
          tte_send(gateway, peer, "tte-e7-2", "trigger huge system")
          logs.check(:warn, /prefix still over threshold after seal/)
        end

        provider.compaction_requests.size.should eq(1)
        gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        open = tte_unwrap(gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E13 热更新：改 ratio 后下一个 turn 用新阈值触发，无需重启" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      config_a = tte_config("{token: {context_window: 100000, ratio: 0.9}, idle: {min_tokens: 1}}")
      config_b = tte_config("{token: {context_window: 100000, ratio: 0.0001}, idle: {min_tokens: 1}}")
      Sessions::Compaction::Settings.resolve(config_a, "main").token_threshold_tokens.should eq(90000)
      Sessions::Compaction::Settings.resolve(config_b, "main").token_threshold_tokens.should eq(10)

      dir = gateway_tmp_dir("tte-e13")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = TteProvider.new
      gateway = tte_gateway(config_a, dir, provider, smtp)
      peer = "e13@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      begin
        tte_send(gateway, peer, "tte-e13-1", "hello one")
        gateway.store.sealed_topic_segments(session, 10).should be_empty
        provider.compaction_requests.size.should eq(0)
        trigger_id = tte_unwrap(gateway.store.last_transcript_id(session)) + 1

        ::Sebas::Platform::Config::CURRENT.set(config_b) # 模拟热更新换配置快照
        tte_send(gateway, peer, "tte-e13-2", "trigger after reload")

        provider.compaction_requests.size.should eq(1)
        gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        open = tte_unwrap(gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end
  end
end
