# frozen_string_literal: true

# M12.4-WP5 独立验收公共夹具（#1052）：隔离临时目录、真实 Gateway + store/调度、
# 捕获型 Provider、本地 Fake SMTP 与脚本化 tool-call；不连外部服务。
require "spec"
require "atomic"
require "file_utils"
require "json"
require "random/secure"
require "../../src/sebas"
require "../../src/channels/email/adapter"
require "../../src/platform/cli/gateway"
require "../../src/platform/config/loader"
require "./gateway_spec_helper"
require "./fake_smtp_server"

# Linux spec 二进制链接属性（同 M12.2/M12.3 验收夹具，避免大 spec 导出链接问题）。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M124NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

# 捕获 system prompt / 全部消息的 Provider；支持首轮阻塞模拟 in-flight 热更新。
class M124CaptureProvider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)
  getter entered = Atomic(Bool).new(false)
  @release : Channel(Bool)?
  @released = Atomic(Bool).new(false)

  def initialize(@scripts : Array(String) = [] of String, block_first : Bool = false)
    super("fake/capture")
    @release = block_first ? Channel(Bool).new(1) : nil
  end

  def release : Nil
    if gate = @release
      gate.send(true) if @released.swap(true) == false
    end
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    if (gate = @release) && @seen.size == 1
      @entered.set(true)
      gate.receive
    end
    ::Sebas::Providers::Completion.new(@scripts[@seen.size - 1]? || "done", nil)
  end

  def system_prompt(index : Int32 = 0) : String
    call = @seen[index]? || raise "missing provider call #{index}"
    first = call.first? || raise "empty provider messages"
    first.content
  end

  def seen_text : String
    @seen.flatten.map(&.content).join("\n")
  end
end

module M124Acc
  extend self

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M124NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m124-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    dir
  end

  def cleanup(dir : Path) : Nil
    FileUtils.rm_rf(dir)
    Fiber.yield
    GC.collect
    sleep 30.milliseconds
  end

  def wait_until(seconds : Time::Span = 10.seconds, &condition : -> Bool) : Bool
    deadline = Time.instant + seconds
    until Time.instant > deadline
      return true if condition.call
      sleep 10.milliseconds
    end
    condition.call
  end

  def agent_yaml(id : String, extra : String = "") : String
    lines = ["  #{id}:", "    model: fake/#{id}"]
    extra.each_line(chomp: true) { |line| lines << "    #{line}" unless line.empty? }
    lines.join("\n")
  end

  def config_yaml(agents : Array({String, String}), bind_agent : String = "main",
                  binding_peer : String = "known@example.com", max_hops : Int64? = nil) : String
    String.build do |io|
      io << "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\n"
      if hops = max_hops
        io << "  collaboration: { max_hops: #{hops} }\n"
      end
      io << "channels:\n  email:\n    accounts:\n" \
            "      - id: test-acc\n" \
            "        platform: 127.0.0.1\n" \
            "        receive: imap-idle\n" \
            "        smtp: { port: 2525, tls: none }\n" \
            "        credentials: { user: me@example.com, password: p }\n"
      io << "agents:\n"
      agents.each do |entry|
        io << agent_yaml(entry[0], entry[1]) << "\n"
      end
      io << "bindings:\n  - { channel: email, account: test-acc, peer: #{binding_peer.inspect}, agent: #{bind_agent} }\n"
    end
  end

  def tool_call(agent_id : String, content : String, expect_reply : Bool? = nil, hops : Int64? = nil) : String
    args = {"agent" => JSON::Any.new(agent_id), "content" => JSON::Any.new(content)}
    args["expect_reply"] = JSON::Any.new(expect_reply) unless expect_reply.nil?
    args["hops"] = JSON::Any.new(hops) unless hops.nil?
    payload = {"tool" => JSON::Any.new("message_agent"), "args" => JSON::Any.new(args)}
    "```json\n#{JSON::Any.new(payload).to_json}\n```"
  end

  def build_gateway(dir : Path, yaml : String, config_path : Path? = nil, home : Path? = nil,
                    &factory : (::Sebas::Platform::Config::AgentConfig, String?) -> ::Sebas::Providers::Provider) : ::Sebas::Platform::CLI::Gateway
    path = config_path || (dir / "config.yaml")
    File.write(path, yaml)
    config = ::Sebas::Platform::Config::Loader.from_content(yaml, dir)
    previous_home = ENV["SEBAS_HOME"]?
    begin
      if home
        ENV["SEBAS_HOME"] = home.to_s
      end
      ::Sebas::Platform::CLI::Gateway.new(config, dir, path.to_s) { |agent, key| factory.call(agent, key) }
    ensure
      if home
        if previous_home
          ENV["SEBAS_HOME"] = previous_home
        else
          ENV.delete("SEBAS_HOME")
        end
      end
    end
  end

  def start_gateway(dir : Path, yaml : String, provider : ::Sebas::Providers::Provider,
                    config_path : Path? = nil, home : Path? = nil) : {::Sebas::Platform::CLI::Gateway, FakeSmtpServer}
    gateway = build_gateway(dir, yaml, config_path, home) { |_agent, _key| provider }
    smtp = attach_smtp(gateway)
    {gateway, smtp}
  end

  def running_gateway(dir : Path, yaml : String, provider : ::Sebas::Providers::Provider,
                      config_path : Path? = nil, home : Path? = nil) : {::Sebas::Platform::CLI::Gateway, FakeSmtpServer}
    gateway, smtp = start_gateway(dir, yaml, provider, config_path, home)
    gateway.run
    {gateway, smtp}
  end

  def attach_smtp(gateway : ::Sebas::Platform::CLI::Gateway) : FakeSmtpServer
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
      gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
    smtp
  end

  def trigger(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
              content : String = "acceptance trigger", peer : String = "known@example.com") : Nil
    gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
      event_id, "email", "test-acc", peer, content))
  end

  def publish(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
              peer : String = "known@example.com", content : String = "acceptance event") : Nil
    gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
      event_id, "email", "test-acc", peer, content))
  end

  def wait_intent(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
                  seconds : Time::Span = 10.seconds) : Bool
    wait_until(seconds) { gateway.store.intent_status(event_id) == "done" }
  end

  def write_skill(home : Path, name : String, desc : String) : Nil
    dir = home / "skills" / name
    Dir.mkdir_p(dir)
    File.write(dir / "SKILL.md", "---\nname: #{name}\ndescription: #{desc}\n---\n\nBODY NOT INJECTED\n")
  end

  def dm_intent_count(gateway : ::Sebas::Platform::CLI::Gateway) : Int64
    gateway.store.db.scalar("SELECT COUNT(*) FROM intents WHERE id LIKE 'dm:%'").as(Int64)
  end

  def delivery_id_in(text : String) : String?
    text.match(/queued (dm:[a-f0-9]+) hops=(\d+)/).try(&.[1])
  end

  def session_transcript(gateway : ::Sebas::Platform::CLI::Gateway, session_key : String) : String
    gateway.store.transcripts(session_key).map(&.content).join("\n")
  end
end
