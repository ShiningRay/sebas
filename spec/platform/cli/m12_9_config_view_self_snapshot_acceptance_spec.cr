# spec-external-ok: M12.9-WP3 隔离临时目录真实本地 Gateway/FakeProvider/Fake SMTP，不访问外部网络
require "spec"
require "json"
require "file_utils"
require "random/secure"
require "log"
require "../../support/m12_4_acceptance_support"

M129_SNAPSHOT_CONFIG_KEY_MARKER = "m129-snapshot-literal-key-marker"
M129_SNAPSHOT_HOST_MARKER       = "m129-snapshot.invalid"
M129_SNAPSHOT_DISPLAY_MARKER    = "M129-SNAPSHOT-DISPLAY-MARKER"

class M129BlockingProvider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)
  getter blocked = Atomic(Bool).new(false)
  @next = 0
  @released = Atomic(Bool).new(false)

  def initialize(@scripts : Array(String), @block_first : Bool = false)
    super("fake/capture")
    @release_gate = Channel(Nil).new(1)
  end

  def release : Nil
    if @released.swap(true) == false
      @release_gate.send(nil)
    end
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    index = @next
    @next += 1
    if @block_first && index == 0
      @blocked.set(true)
      @release_gate.receive
    end
    ::Sebas::Providers::Completion.new(@scripts[index]? || "done", nil)
  end
end

private def m129_snap_call(args : String = "{}") : String
  "```json\n{\"tool\":\"config.view_self\",\"args\":#{args}}\n```"
end

private def m129_snap_yaml(model : String = "fake/v1",
                           allow : String = "session.read, config.view_self") : String
  String.build do |io|
    io << "providers:\n"
    io << "  fake:\n"
    io << "    base_url: https://#{M129_SNAPSHOT_HOST_MARKER}/v1\n"
    io << "    protocol: openai-compatible\n"
    io << "    api_key: #{M129_SNAPSHOT_CONFIG_KEY_MARKER}\n"
    io << "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\n"
    io << "channels:\n  email:\n    accounts:\n"
    io << "      - id: test-acc\n        platform: 127.0.0.1\n        receive: imap-idle\n"
    io << "        smtp: { port: 2525, tls: none }\n"
    io << "        credentials: { user: me@example.com, password: p }\n"
    io << "agents:\n"
    io << "  main:\n    provider: fake\n    model: #{model}\n"
    io << "    display_name: #{M129_SNAPSHOT_DISPLAY_MARKER}\n"
    io << "    tools:\n      allow: [#{allow}]\n    skills: [alpha]\n"
    io << "  reception:\n    model: fake/reception\n    display_name: Reception\n"
    io << "bindings:\n"
    io << "  - { channel: email, account: test-acc, peer: \"known@example.com\", agent: main }\n"
    io << "  - { channel: email, account: test-acc, peer: \"second@example.com\", agent: main }\n"
  end
end

private def m129_snap_audit(&)
  backend = ::Log::MemoryBackend.new
  begin
    ::Log.builder.bind("sebas.tools.config_view_self", ::Log::Severity::Info, backend)
    yield
  ensure
    ::Log.builder.unbind("sebas.tools.config_view_self", ::Log::Severity::Info, backend)
  end
  backend.entries.dup
end

private def m129_snap_cleanup(gateway : ::Sebas::Platform::CLI::Gateway?,
                              smtp : FakeSmtpServer?, dir : Path,
                              previous : ::Sebas::Platform::Config::Config) : Nil
  gateway.try(&.shutdown)
  smtp.try(&.close)
  ::Sebas::Platform::Config::CURRENT.set(previous)
  M124Acc.cleanup(dir)
end

private def m129_snap_payload(provider : M129BlockingProvider, call_index : Int32) : JSON::Any
  call = provider.seen[call_index]? || raise "missing provider call #{call_index}"
  text = call.map(&.content).find { |content| content.includes?("tool result (config.view_self):") } ||
         raise "missing config.view_self result"
  JSON.parse(text.split("tool result (config.view_self): ", 2)[1].strip)
end

describe "M12.9-WP3 config.view_self 集成与快照验收（#1166，E5–E8 复核）" do
  it "E5/E7 真实 Gateway turn：分区结果、turn 身份、审计字段与无秘密/无跨 agent 读取" do
    previous = ::Sebas::Platform::Config::CURRENT.get
    dir = M124Acc.tmp_dir("m129-e5")
    provider = M129BlockingProvider.new([m129_snap_call(%({"section":"model"})), "done"])
    gateway, smtp = M124Acc.running_gateway(dir, m129_snap_yaml, provider)
    begin
      entries = m129_snap_audit do
        M124Acc.trigger(gateway, "evt-m129-e5")
        M124Acc.wait_intent(gateway, "evt-m129-e5").should be_true
      end
      payload = m129_snap_payload(provider, 1)
      payload.as_h.keys.sort!.should eq(["agent_id", "model", "schema_version"])
      payload["schema_version"].as_i.should eq(1)
      payload["agent_id"].as_s.should eq("main")
      payload["model"]["model"].as_s.should eq("v1")
      raw = payload.to_json
      raw.should_not contain(M129_SNAPSHOT_CONFIG_KEY_MARKER)
      raw.should_not contain(M129_SNAPSHOT_HOST_MARKER)
      raw.should_not contain(M129_SNAPSHOT_DISPLAY_MARKER)
      raw.should_not contain("https://")
      raw.should_not contain("base_url")

      session_key = ::Sebas::Agents.session_key("main", "test-acc", "email", "known@example.com")
      transcript = M124Acc.session_transcript(gateway, session_key)
      transcript.should contain("config.view_self: {\"schema_version\":1")
      transcript.should_not contain(M129_SNAPSHOT_CONFIG_KEY_MARKER)

      audit = entries.select(&.message.includes?("config.view_self audit agent="))
      audit.size.should eq(1)
      audit.first.message.should contain("agent=main")
      audit.first.message.should contain("session=#{session_key}")
      audit.first.message.should contain("turn=turn:evt-m129-e5")
      audit.first.message.should contain("tool=config.view_self")
      audit.first.message.should contain("section=model")
      audit.first.message.should contain("status=ok")
      entries.each do |entry|
        entry.message.should_not contain("schema_version")
        entry.message.should_not contain(M129_SNAPSHOT_CONFIG_KEY_MARKER)
        entry.message.should_not contain(M129_SNAPSHOT_HOST_MARKER)
      end
    ensure
      m129_snap_cleanup(gateway, smtp, dir, previous)
    end
  end

  it "E5/E6 真实 turn 越权与裁剪：agent_id 参数拒绝、未知分区拒绝；allow 未放行时工具不可用且无审计" do
    previous = ::Sebas::Platform::Config::CURRENT.get
    dir = M124Acc.tmp_dir("m129-reject")
    provider = M129BlockingProvider.new([
      m129_snap_call(%({"agent_id":"other"})), "done",
      m129_snap_call(%({"section":"bogus"})), "done",
    ])
    gateway, smtp = M124Acc.running_gateway(dir, m129_snap_yaml, provider)
    begin
      entries = m129_snap_audit do
        M124Acc.trigger(gateway, "evt-m129-reject-id")
        M124Acc.wait_intent(gateway, "evt-m129-reject-id").should be_true
        M124Acc.trigger(gateway, "evt-m129-reject-section")
        M124Acc.wait_intent(gateway, "evt-m129-reject-section").should be_true
      end
      seen = provider.seen.map(&.map(&.content).join("\n"))
      seen[1].should contain("tool result (config.view_self): error: unknown argument: agent_id")
      seen[1].should contain("error:")
      seen[3].should contain("tool result (config.view_self): error: section must be one of model, limits, tools, skills")
      seen[3].should_not contain("\"schema_version\":1")
      audit = entries.select(&.message.includes?("config.view_self audit agent="))
      audit.size.should eq(2)
      audit.each do |entry|
        entry.message.should contain("agent=main")
        entry.message.should contain("tool=config.view_self")
        entry.message.should contain("status=invalid_args")
      end
    ensure
      m129_snap_cleanup(gateway, smtp, dir, previous)
    end

    dir2 = M124Acc.tmp_dir("m129-allow")
    provider2 = M129BlockingProvider.new([m129_snap_call, "done"])
    gateway2, smtp2 = M124Acc.running_gateway(dir2, m129_snap_yaml(allow: "session.read"), provider2)
    begin
      entries2 = m129_snap_audit do
        M124Acc.trigger(gateway2, "evt-m129-allow")
        M124Acc.wait_intent(gateway2, "evt-m129-allow").should be_true
      end
      provider2.seen.last.map(&.content).join("\n").should contain("error: unknown tool: config.view_self")
      entries2.select(&.message.includes?("config.view_self audit agent=")).should be_empty
    ensure
      m129_snap_cleanup(gateway2, smtp2, dir2, previous)
    end
  end

  it "E6 前台真实 turn：reception 保留 config.view_self，工具面仍只读且审计 agent=reception" do
    previous = ::Sebas::Platform::Config::CURRENT.get
    dir = M124Acc.tmp_dir("m129-front")
    provider = M129BlockingProvider.new([m129_snap_call(%({"section":"tools"})), "done"])
    gateway, smtp = M124Acc.running_gateway(dir, m129_snap_yaml, provider)
    begin
      entries = m129_snap_audit do
        M124Acc.publish(gateway, "evt-m129-front", peer: "stranger@example.com")
        M124Acc.wait_intent(gateway, "evt-m129-front").should be_true
      end
      payload = m129_snap_payload(provider, 1)
      payload["agent_id"].as_s.should eq("reception")
      effective = payload["tools"]["effective"].as_a.map(&.as_s)
      effective.should contain("config.view_self")
      effective.should contain("session.read")
      effective.should_not contain("file.write")
      effective.should_not contain("message.send")
      effective.should_not contain("command.exec")

      audit = entries.select(&.message.includes?("config.view_self audit agent="))
      audit.size.should eq(1)
      audit.first.message.should contain("agent=reception")
      audit.first.message.should contain("session=agent:reception:test-acc:email:stranger@example.com")
      audit.first.message.should contain("section=tools")
      audit.first.message.should contain("status=ok")
    ensure
      m129_snap_cleanup(gateway, smtp, dir, previous)
    end
  end

  it "E8 热更新与并发快照隔离：热更新前 turn 保持 v1 快照，下一 turn 取 v2，同 turn 不混用" do
    previous = ::Sebas::Platform::Config::CURRENT.get
    dir = M124Acc.tmp_dir("m129-snapshot")
    path = dir / "config.yaml"
    provider = M129BlockingProvider.new([
      m129_snap_call(%({"section":"model"})), m129_snap_call(%({"section":"model"})), "done", "done",
    ], block_first: true)
    gateway, smtp = M124Acc.running_gateway(dir, m129_snap_yaml("fake/v1"), provider, config_path: path)
    begin
      entries = m129_snap_audit do
        M124Acc.publish(gateway, "evt-m129-snap-a", peer: "known@example.com")
        M124Acc.wait_until(10.seconds) { provider.blocked.get }.should be_true

        manager = gateway.reload_manager || raise "missing reload manager"
        manager.reload_from_content(m129_snap_yaml("fake/v2")).accepted.should be_true
        gateway.config.agents["main"].model.should eq("fake/v2")

        M124Acc.publish(gateway, "evt-m129-snap-b", peer: "second@example.com")
        M124Acc.wait_intent(gateway, "evt-m129-snap-b").should be_true
        session_a = ::Sebas::Agents.session_key("main", "test-acc", "email", "known@example.com")
        session_b = ::Sebas::Agents.session_key("main", "test-acc", "email", "second@example.com")
        transcript_b = M124Acc.session_transcript(gateway, session_b)
        transcript_b.should contain("\"model\":\"v2\"")
        transcript_b.should_not contain("\"model\":\"v1\"")
        gateway.store.intent_status("evt-m129-snap-a").should_not eq("done")

        provider.release
        M124Acc.wait_intent(gateway, "evt-m129-snap-a").should be_true
        transcript_a = M124Acc.session_transcript(gateway, session_a)
        transcript_a.should contain("\"model\":\"v1\"")
        transcript_a.should_not contain("\"model\":\"v2\"")
        transcript_a.should_not contain(M129_SNAPSHOT_CONFIG_KEY_MARKER)
        transcript_b.should_not contain(M129_SNAPSHOT_CONFIG_KEY_MARKER)
      end
      session_a = ::Sebas::Agents.session_key("main", "test-acc", "email", "known@example.com")
      session_b = ::Sebas::Agents.session_key("main", "test-acc", "email", "second@example.com")
      audit = entries.select(&.message.includes?("config.view_self audit agent="))
      audit.size.should eq(2)
      messages = audit.map(&.message)
      messages.any? { |message| message.includes?("session=#{session_a}") && message.includes?("turn=turn:evt-m129-snap-a") && message.includes?("section=model") && message.includes?("status=ok") }.should be_true
      messages.any? { |message| message.includes?("session=#{session_b}") && message.includes?("turn=turn:evt-m129-snap-b") && message.includes?("section=model") && message.includes?("status=ok") }.should be_true
      messages.each do |message|
        message.should_not contain("schema_version")
        message.should_not contain(M129_SNAPSHOT_CONFIG_KEY_MARKER)
        message.should_not contain(M129_SNAPSHOT_HOST_MARKER)
      end
    ensure
      provider.release
      m129_snap_cleanup(gateway, smtp, dir, previous)
    end
  end
end
