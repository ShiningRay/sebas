# spec-external-ok: 隔离临时目录真实本地 Gateway/FakeProvider/Fake SMTP，不访问外部网络
require "spec"
require "json"
require "file_utils"
require "random/secure"
require "log"
require "../../support/m12_4_acceptance_support"

private def config_view_turn_call(args : String = "{}") : String
  "```json\n{\"tool\":\"config.view_self\",\"args\":#{args}}\n```"
end

private def config_view_turn_yaml(allow : String = "session.read, config.view_self",
                                  with_reception : Bool = false) : String
  String.build do |io|
    io << "providers:\n"
    io << "  fake:\n"
    io << "    base_url: https://relay.config-view.invalid/v1\n"
    io << "    protocol: openai-compatible\n"
    io << "    api_key: config-view-literal-key\n"
    io << "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\n"
    io << "channels:\n  email:\n    accounts:\n"
    io << "      - id: test-acc\n        platform: 127.0.0.1\n        receive: imap-idle\n"
    io << "        smtp: { port: 2525, tls: none }\n"
    io << "        credentials: { user: me@example.com, password: p }\n"
    io << "agents:\n"
    io << "  main:\n    provider: fake\n    model: fake/main\n    display_name: Main Agent\n"
    io << "    category: main-private-category\n"
    io << "    tools:\n      allow: [#{allow}]\n    skills: [zeta]\n"
    io << "  work:\n    provider: fake\n    model: fake/work\n    display_name: Work Agent\n"
    io << "    category: work-private-category\n    tools:\n      allow: [config.view_self]\n"
    if with_reception
      io << "  reception:\n    model: fake/reception\n    display_name: Reception\n"
    end
    io << "bindings:\n  - { channel: email, account: test-acc, peer: \"known@example.com\", agent: main }\n"
  end
end

private def config_view_turn_audit(&)
  backend = ::Log::MemoryBackend.new
  begin
    ::Log.builder.bind("sebas.tools.config_view_self", ::Log::Severity::Info, backend)
    yield
  ensure
    ::Log.builder.unbind("sebas.tools.config_view_self", ::Log::Severity::Info, backend)
  end
  backend.entries.dup
end

private def config_view_turn_run(provider : M124CaptureProvider,
                                 yaml : String) : Tuple(Sebas::Platform::CLI::Gateway, FakeSmtpServer, Path)
  dir = M124Acc.tmp_dir("config-view")
  gateway, smtp = M124Acc.running_gateway(dir, yaml, provider)
  {gateway, smtp, dir}
end

private def config_view_turn_cleanup(gateway : Sebas::Platform::CLI::Gateway, smtp : FakeSmtpServer,
                                     dir : Path, previous : Sebas::Platform::Config::Config) : Nil
  gateway.shutdown rescue nil
  smtp.close rescue nil
  Sebas::Platform::Config::CURRENT.set(previous)
  M124Acc.cleanup(dir)
end

private def config_view_turn_payload(provider : M124CaptureProvider,
                                     call_index : Int32) : JSON::Any
  call = provider.seen[call_index]? || raise "missing provider call #{call_index}"
  text = call.map(&.content).find { |content| content.includes?("tool result (config.view_self):") } ||
         raise "missing config.view_self tool result"
  json = text.split("tool result (config.view_self): ", 2)[1]
  JSON.parse(json.strip)
end

describe "config.view_self Gateway turn 接线（M12.9-WP2 #1165，E5–E7）" do
  it "E5/E7 真实 turn 默认摘要：身份来自当前 turn、返回投影 JSON、审计含字段且无秘密" do
    previous = Sebas::Platform::Config::CURRENT.get
    provider = M124CaptureProvider.new([config_view_turn_call, "done"])
    gateway, smtp, dir = config_view_turn_run(provider, config_view_turn_yaml)
    begin
      entries = config_view_turn_audit do
        M124Acc.trigger(gateway, "evt-config-view-e5")
        M124Acc.wait_intent(gateway, "evt-config-view-e5").should be_true
      end

      provider.seen.size.should be >= 2
      payload = config_view_turn_payload(provider, 1)
      payload["schema_version"].as_i.should eq(1)
      payload["agent_id"].as_s.should eq("main")
      payload.as_h.keys.sort!.should eq(["agent_id", "limits", "model", "schema_version", "skills", "tools"])
      raw = payload.to_json
      raw.should_not contain("relay.config-view.invalid")
      raw.should_not contain("config-view-literal-key")
      raw.should_not contain("Work Agent")
      raw.should_not contain("work-private-category")
      raw.should_not contain("main-private-category")

      session_key = ::Sebas::Agents.session_key("main", "test-acc", "email", "known@example.com")
      transcript = M124Acc.session_transcript(gateway, session_key)
      transcript.should contain("config.view_self: {\"schema_version\":1")

      audit = entries.select { |entry| entry.message.includes?("config.view_self audit agent=") }
      audit.size.should eq(1)
      audit.first.message.should contain("agent=main")
      audit.first.message.should contain("session=#{session_key}")
      audit.first.message.should contain("turn=turn:evt-config-view-e5")
      audit.first.message.should contain("tool=config.view_self")
      audit.first.message.should contain("section=default")
      audit.first.message.should contain("status=ok")
      entries.each do |entry|
        entry.message.should_not contain("config-view-literal-key")
        entry.message.should_not contain("relay.config-view.invalid")
      end
    ensure
      config_view_turn_cleanup(gateway, smtp, dir, previous)
    end
  end

  it "E5 真实 turn 分区与越权：section=model 返回单分区；agent_id 参数被拒且无跨 agent 读取" do
    previous = Sebas::Platform::Config::CURRENT.get
    provider = M124CaptureProvider.new([
      config_view_turn_call(%({"section":"model"})), "done",
      config_view_turn_call(%({"agent_id":"work"})), "done",
    ])
    gateway, smtp, dir = config_view_turn_run(provider, config_view_turn_yaml)
    begin
      M124Acc.trigger(gateway, "evt-config-view-section")
      M124Acc.wait_intent(gateway, "evt-config-view-section").should be_true
      first = config_view_turn_payload(provider, 1)
      first.as_h.keys.sort!.should eq(["agent_id", "model", "schema_version"])
      first["agent_id"].as_s.should eq("main")
      first["model"]["model"].as_s.should eq("main")

      entries = config_view_turn_audit do
        M124Acc.trigger(gateway, "evt-config-view-reject")
        M124Acc.wait_intent(gateway, "evt-config-view-reject").should be_true
      end
      last_call = provider.seen.last.map(&.content).join("\n")
      last_call.should contain("tool result (config.view_self): error: unknown argument: agent_id")
      last_call.should_not contain("Work Agent")
      last_call.should_not contain("work-private-category")

      audit = entries.select { |entry| entry.message.includes?("config.view_self audit agent=") }
      audit.size.should eq(1)
      audit.first.message.should contain("agent=main")
      audit.first.message.should contain("turn=turn:evt-config-view-reject")
      audit.first.message.should contain("section=default")
      audit.first.message.should contain("status=invalid_args")
    ensure
      config_view_turn_cleanup(gateway, smtp, dir, previous)
    end
  end

  it "E6 真实 turn tools.allow 裁剪：未放行时工具不存在且无视图/审计" do
    previous = Sebas::Platform::Config::CURRENT.get
    provider = M124CaptureProvider.new([config_view_turn_call, "done"])
    gateway, smtp, dir = config_view_turn_run(provider, config_view_turn_yaml(allow: "session.read"))
    begin
      entries = config_view_turn_audit do
        M124Acc.trigger(gateway, "evt-config-view-allow")
        M124Acc.wait_intent(gateway, "evt-config-view-allow").should be_true
      end
      result_text = provider.seen_text
      result_text.should contain("error: unknown tool: config.view_self")
      result_text.should_not contain("\"schema_version\":1")
      result_text.should_not contain("relay.config-view.invalid")
      entries.select { |entry| entry.message.includes?("config.view_self audit agent=") }.should be_empty
    ensure
      config_view_turn_cleanup(gateway, smtp, dir, previous)
    end
  end

  it "E6 前台真实 turn 保留 config.view_self：agent 身份为 reception，仍只读且记录审计" do
    previous = Sebas::Platform::Config::CURRENT.get
    provider = M124CaptureProvider.new([config_view_turn_call(%({"section":"tools"})), "done"])
    gateway, smtp, dir = config_view_turn_run(provider, config_view_turn_yaml(with_reception: true))
    begin
      entries = config_view_turn_audit do
        M124Acc.publish(gateway, "evt-config-view-front", peer: "stranger@example.com")
        M124Acc.wait_intent(gateway, "evt-config-view-front").should be_true
      end
      payload = config_view_turn_payload(provider, 1)
      payload["agent_id"].as_s.should eq("reception")
      effective = payload["tools"]["effective"].as_a.map(&.as_s)
      effective.should contain("config.view_self")
      effective.should contain("session.read")
      effective.should_not contain("file.write")
      effective.should_not contain("message.send")
      effective.should_not contain("command.exec")

      audit = entries.select { |entry| entry.message.includes?("config.view_self audit agent=") }
      audit.size.should eq(1)
      audit.first.message.should contain("agent=reception")
      audit.first.message.should contain("section=tools")
      audit.first.message.should contain("status=ok")
    ensure
      config_view_turn_cleanup(gateway, smtp, dir, previous)
    end
  end
end
