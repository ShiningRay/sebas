# frozen_string_literal: true

# M11.6 独立验收（#984）公共夹具：隔离临时目录、临时 SQLite、确定性 provider/压缩器桩、
# Gateway 装载实例、本地回环假 SMTP 与 IPC。仅在临时目录与本地回环运行，不访问外部网络。

require "file_utils"
require "json"
require "random/secure"
require "log/spec"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/platform/config/loader"
require "../../src/providers/fake_provider"
require "../../src/providers/resilience"
require "../../src/sessions/compaction/idle_sealer"
require "../../src/sessions/compaction/llm_compactor"
require "../../src/sessions/compaction/segment_sealer"
require "../../src/sessions/compaction/token_estimate"
require "../../src/sessions/compaction/token_trigger"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/platform/cli/usage_calibration"
require "./gateway_spec_helper"
require "./fake_smtp_server"

# Linux spec 二进制链接属性：同 M11.3/M11.4/M11.5/M11.7 验收夹具，取消默认 -rdynamic
# 导出，避免验收 spec 增长后 ld.so 版本表越界报 xmlFree 假性链接错误。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M116NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

# 确定性 provider：同时服务 chat turn（流式带 usage）与压缩请求（complete）。
class M116Provider < ::Sebas::Providers::Provider
  getter turns = [] of Array(::Sebas::Providers::Message)
  getter stream_requests = [] of Array(::Sebas::Providers::Message)
  getter stream_started_at = [] of ::Time::Instant
  getter compaction_requests = [] of Array(::Sebas::Providers::Message)
  property usage_mode : Symbol = :none
  property custom_usage : Int64? = nil
  property script : Array(String)? = nil
  property? fail_next = false
  property? always_fail = false
  property? fail_compaction = false
  property? empty_summary = false
  property summary_text = "token 摘要"
  property compaction_delay : ::Time::Span = ::Time::Span.zero
  property on_compaction : Proc(Nil)? = nil
  @first_estimate : Int64? = nil
  @mutex = Mutex.new

  def initialize(@model : String = "fake/chat")
    super(@model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    if M116Provider.compaction_request?(messages)
      delay = @compaction_delay
      sleep delay if delay > ::Time::Span.zero
      result = @mutex.synchronize do
        @compaction_requests << messages
        if @fail_compaction
          ::Sebas::Providers::Completion.error("compactor down")
        elsif @empty_summary
          ::Sebas::Providers::Completion.new("   ", nil)
        else
          ::Sebas::Providers::Completion.new(@summary_text, nil)
        end
      end
      if cb = @on_compaction
        cb.call
      end
      result
    else
      @mutex.synchronize do
        @turns << messages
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
      @stream_started_at << ::Time.instant
      call_no = @stream_requests.size + 1
      @stream_requests << messages
      if @always_fail || @fail_next
        @fail_next = false if @fail_next
        fail_call = true
      else
        if script = @script
          text = script[call_no - 1]? || "script exhausted"
        end
        usage = usage_for(messages)
      end
    end
    now = ::Time.instant
    block.call(::Sebas::Providers::StreamStarted.new(now))
    if fail_call
      block.call(::Sebas::Providers::StreamFailed.new(code: "fake_stream_failure",
        message: "injected stream failure", first_text_at: nil, retryable: true))
      return
    end
    block.call(::Sebas::Providers::StreamTextDelta.new(text, now)) unless text.empty?
    block.call(::Sebas::Providers::StreamCompleted.new(usage, text.empty? ? nil : now))
  end

  def self.compaction_request?(messages : Array(::Sebas::Providers::Message)) : Bool
    messages.first?.try(&.content).to_s.includes?("你是会话压缩器")
  end

  private def usage_for(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Usage?
    case @usage_mode
    when :x3_each
      est = ::Sebas::Sessions::Compaction::TokenEstimate.estimate_messages(messages)
      total = (est * 3).to_i64
      ::Sebas::Providers::Usage.new(input_tokens: total, output_tokens: 5_i64, total_input_tokens: total)
    when :x3_first
      est = (@first_estimate ||= ::Sebas::Sessions::Compaction::TokenEstimate.estimate_messages(messages))
      total = (est * 3).to_i64
      ::Sebas::Providers::Usage.new(input_tokens: total, output_tokens: 5_i64, total_input_tokens: total)
    when :custom
      if total = @custom_usage
        ::Sebas::Providers::Usage.new(input_tokens: total, output_tokens: 5_i64, total_input_tokens: total)
      end
    end
  end
end

class M116FixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  getter transcripts = [] of Array(String)

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @transcripts << transcript
    ::Sebas::Sessions::Compaction::CompactionResult.new("控制摘要 #{transcript.size} 条", 21, 0)
  end
end

class M116BlockingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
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

class M116FailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise ::Sebas::Sessions::Compaction::CompactionError.new("compactor down")
  end
end

class M116RecordingHookDispatch < ::Sebas::Plugins::Dispatch
  getter hooks_seen = [] of String

  def initialize
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    @hooks_seen << hook
    ::Sebas::Plugins::CallOutcome.success(nil, 0)
  end
end

record M116Env,
  gateway : ::Sebas::Platform::CLI::Gateway,
  provider : ::Sebas::Providers::Provider,
  smtp : FakeSmtpServer,
  dir : Path,
  config_path : Path

module M116Acc
  extend self

  TOKEN = "tok-m116"

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M116NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m116-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.mkdir_p(dir)
    dir
  end

  def unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
    raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
    value
  end

  def wait_until(seconds : ::Time::Span = 5.seconds, &condition : -> Bool) : Bool
    deadline = ::Time.instant + seconds
    until ::Time.instant > deadline
      return true if condition.call
      sleep 20.milliseconds
    end
    condition.call
  end

  def with_store(tag : String, &block : ::Sebas::Platform::Store::Store -> Nil) : Nil
    dir = tmp_dir(tag)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    begin
      block.call(store)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  def config_yaml(agent_compaction : String = "{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}",
                  gateway_compaction : String? = nil,
                  agent_model : String = "fake/chat") : String
    lines = [
      "gateway:",
      "  http: { port: 0 }",
      "  ipc: { port: 0 }",
    ]
    lines << "  compaction: #{gateway_compaction}" if gateway_compaction
    lines += [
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
      "    compaction: #{agent_compaction}",
      "bindings:",
      "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
    ]
    lines.join('\n')
  end

  def config(agent_compaction : String = "{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}",
             gateway_compaction : String? = nil,
             agent_model : String = "fake/chat") : ::Sebas::Platform::Config::Config
    ::Sebas::Platform::Config::Loader.from_content(
      config_yaml(agent_compaction, gateway_compaction, agent_model))
  end

  def with_gateway(tag : String, provider : ::Sebas::Providers::Provider,
                   config : ::Sebas::Platform::Config::Config,
                   config_yaml : String? = nil, soul : String? = nil,
                   &block : M116Env -> Nil) : Nil
    dir = tmp_dir(tag)
    if soul
      FileUtils.mkdir_p(dir / "agents" / "main")
      File.write(dir / "agents" / "main" / "SOUL.md", soul)
    end
    config_path = dir / "config.yaml"
    File.write(config_path, config_yaml) if config_yaml
    previous = ::Sebas::Platform::Config::CURRENT.get
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_yaml ? config_path.to_s : "") do |_agent, _key|
      provider.as(::Sebas::Providers::Provider)
    end
    gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
      gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
    begin
      block.call(M116Env.new(gateway, provider, smtp, dir, config_path))
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
      ::Sebas::Platform::Config::CURRENT.set(previous.as(::Sebas::Platform::Config::Config))
    end
  end

  def send_message(gateway : ::Sebas::Platform::CLI::Gateway, peer : String,
                   event_id : String, content : String,
                   admitted_session : String? = nil) : String
    key = admitted_session || ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
    if admitted_session.nil?
      gateway.lifecycle_store.touch(key, "main", "user")
    end
    gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
      event_id, "email", "test-acc", peer, content), admitted_session: admitted_session)
    key
  end

  def normalized_turns(provider : M116Provider) : Array(Array({String, String}))
    provider.turns.map do |messages|
      messages.map { |message| {message.role, message.content.gsub(/time=[^\]]+/, "time=T")} }
    end
  end

  def normalized_stream_turns(provider : M116Provider) : Array(Array({String, String}))
    provider.stream_requests.map do |messages|
      messages.map { |message| {message.role, message.content.gsub(/time=[^\]]+/, "time=T")} }
    end
  end

  def backdate_session(store : ::Sebas::Platform::Store::Store, key : String,
                       idle : ::Time::Span) : Nil
    at = (::Time.utc - idle).to_rfc3339(fraction_digits: 9)
    store.db.exec("UPDATE sessions SET last_active_at = ? WHERE session_key = ?", at, key)
  end

  def ipc_request(port : Int32, token : String?, type : String,
                  params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
    socket = TCPSocket.new("127.0.0.1", port)
    socket.sync = true
    socket.read_timeout = 5.seconds
    begin
      hello = {"type" => JSON::Any.new("hello"), "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
               "version" => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
               "caps" => JSON::Any.new([] of JSON::Any)}
      hello["token"] = JSON::Any.new(token) if token
      socket.puts(JSON::Any.new(hello).to_json)
      socket.gets || raise "no handshake ack"
      frame = params.dup
      frame["type"] = JSON::Any.new(type)
      frame["id"] = JSON::Any.new("req-#{type}")
      socket.puts(JSON::Any.new(frame).to_json)
      line = socket.gets || raise "no response line for #{type}"
      JSON.parse(line)
    ensure
      socket.close
    end
  end
end
