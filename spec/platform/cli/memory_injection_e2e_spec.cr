# spec-external-ok: 仅在临时目录读写本地记忆文件与配置，外部渠道用本地假 SMTP
require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 记录每次 provider 调用的消息数组（主 turn 一次调用一条脚本）。
class MemoryInjectionProvider < ::Sebas::Providers::Provider
  getter seen : Array(Array(::Sebas::Providers::Message))

  def initialize(@scripts : Array(String) = ["ok"] of String)
    super("fake/memory-injection")
    @seen = [] of Array(::Sebas::Providers::Message)
    @index = 0
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    script = @scripts[@index]? || "ok"
    @index += 1
    ::Sebas::Providers::Completion.new(script, nil)
  end
end

def mi_config(memory_lines : Array(String) = [] of String) : ::Sebas::Platform::Config::Config
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
  ]
  lines.concat(memory_lines)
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
    "    model: fake/chat",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def mi_write_memory(dir : Path, soul : String? = nil, memory : String? = nil,
                    user : String? = nil) : Nil
  base = dir / "agents" / "main"
  Dir.mkdir_p(base)
  File.write(base / "SOUL.md", soul) if soul
  File.write(base / "MEMORY.md", memory) if memory
  File.write(base / "USER.md", user) if user
end

def mi_write_skill(home : Path, name : String, description : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\nname: #{name}\ndescription: #{description}\n---\n\nBODY NOT INJECTED\n")
end

def mi_home(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-memory-injection-e2e", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def mi_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
               provider : MemoryInjectionProvider, home : Path? = nil) : {::Sebas::Platform::CLI::Gateway, FakeSmtpServer}
  previous = ENV["SEBAS_HOME"]?
  ENV["SEBAS_HOME"] = home.to_s if home
  gateway = begin
    ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider.as(::Sebas::Providers::Provider) }
  ensure
    if previous
      ENV["SEBAS_HOME"] = previous
    else
      ENV.delete("SEBAS_HOME")
    end
  end
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway.run
  {gateway, smtp}
end

def mi_turn(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
            text : String = "hello", peer : String = "alice@example.com") : Nil
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, text))
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
end

module Sebas
  describe "三层记忆启动注入端到端（M11.3-WP2 #957，契约 §6 E2/E3/E4/E5/E6）" do
    it "E2 注入：system 依次含 SOUL → MEMORY → USER，其后为技能索引与工具协议，且不写 transcript" do
      home = mi_home("e2")
      mi_write_skill(home, "triage", "邮件分诊")
      dir = gateway_tmp_dir("memory-inject-e2")
      mi_write_memory(dir, soul: "soul-e2-content", memory: "memory-e2-content",
        user: "user-e2-content")
      provider = MemoryInjectionProvider.new(["final"])
      gateway, smtp = mi_gateway(mi_config, dir, provider, home)
      mi_turn(gateway, "evt-mi-e2", "run", "alice@example.com")
      # 注入文本不写 transcript（只落 user/agent 消息，system 不进转录）。
      session_key = ::Sebas::Agents.session_key("main", "test-acc", "email", "alice@example.com")
      transcript = gateway.store.transcripts(session_key).map(&.content).join("\n")
      gateway.shutdown
      smtp.close

      provider.seen.size.should eq(1)
      system = provider.seen.first.first
      system.role.should eq("system")
      content = system.content
      soul_i = content.index!("## SOUL")
      memory_i = content.index!("## MEMORY")
      user_i = content.index!("## USER")
      skills_i = content.index!("## Skills index")
      tools_i = content.index!("You can call tools")
      soul_i.should be < memory_i
      memory_i.should be < user_i
      user_i.should be < skills_i
      skills_i.should be < tools_i
      content.should contain("soul-e2-content")
      content.should contain("memory-e2-content")
      content.should contain("user-e2-content")
      content.should contain("- triage: 邮件分诊")
      content.should_not contain("BODY NOT INJECTED")

      # 注入文本不写 transcript（只落 user/agent 消息，system 不进转录）。
      transcript.should_not contain("## SOUL")
      transcript.should_not contain("soul-e2-content")
      transcript.should_not contain("memory-e2-content")
      transcript.should_not contain("user-e2-content")

      FileUtils.rm_rf(home)
      FileUtils.rm_rf(dir)
    end

    it "E3 缺失层：只有 SOUL.md 的存量 agent，MEMORY 与 USER 段不出现、不报错" do
      home = mi_home("e3")
      dir = gateway_tmp_dir("memory-inject-e3")
      mi_write_memory(dir, soul: "only-soul-content")
      provider = MemoryInjectionProvider.new(["final"])
      gateway, smtp = mi_gateway(mi_config, dir, provider, home)
      mi_turn(gateway, "evt-mi-e3", "run", "bob@example.com")
      gateway.shutdown
      smtp.close

      provider.seen.size.should eq(1)
      content = provider.seen.first.first.content
      content.should contain("## SOUL")
      content.should contain("only-soul-content")
      content.should_not contain("## MEMORY")
      content.should_not contain("## USER")
      content.should contain("You can call tools")

      FileUtils.rm_rf(home)
      FileUtils.rm_rf(dir)
    end

    it "E4 预算与截断：超限层保留头部并标注截断，预算 0 不截断" do
      home = mi_home("e4")
      dir = gateway_tmp_dir("memory-inject-e4")
      mi_write_memory(dir, soul: "一二三四五六", memory: "memory-full-content",
        user: "user-full-content")
      memory_lines = [
        "  memory:",
        "    inject: { soul: 3, memory: 0, user: 0 }",
      ]
      provider = MemoryInjectionProvider.new(["final"])
      gateway, smtp = mi_gateway(mi_config(memory_lines), dir, provider, home)
      mi_turn(gateway, "evt-mi-e4", "run", "carol@example.com")
      gateway.shutdown
      smtp.close

      content = provider.seen.first.first.content
      content.should contain("## SOUL\n\n一二三\n[truncated: 3 estimated tokens omitted]")
      content.should_not contain("一二三四五六")
      content.should contain("## MEMORY\n\nmemory-full-content")
      content.should contain("## USER\n\nuser-full-content")
      content.scan("[truncated:").size.should eq(1)

      FileUtils.rm_rf(home)
      FileUtils.rm_rf(dir)
    end

    it "E5 关闭对照：inject.enabled=false 时 system 消息与无记忆文件的此前输出逐字节一致" do
      home = mi_home("e5")
      mi_write_skill(home, "triage", "邮件分诊")

      disabled_dir = gateway_tmp_dir("memory-inject-e5-off")
      mi_write_memory(disabled_dir, soul: "soul-off", memory: "memory-off", user: "user-off")
      off_lines = [
        "  memory:",
        "    inject:",
        "      enabled: false",
      ]
      off_provider = MemoryInjectionProvider.new(["final"])
      off_gateway, off_smtp = mi_gateway(mi_config(off_lines), disabled_dir, off_provider, home)
      mi_turn(off_gateway, "evt-mi-e5-off", "run", "dave@example.com")
      off_gateway.shutdown
      off_smtp.close

      baseline_dir = gateway_tmp_dir("memory-inject-e5-base")
      base_provider = MemoryInjectionProvider.new(["final"])
      base_gateway, base_smtp = mi_gateway(mi_config, baseline_dir, base_provider, home)
      mi_turn(base_gateway, "evt-mi-e5-base", "run", "dave@example.com")
      base_gateway.shutdown
      base_smtp.close

      off_content = off_provider.seen.first.first.content
      base_content = base_provider.seen.first.first.content
      off_content.should eq(base_content)
      off_content.should_not contain("## SOUL")
      off_content.should_not contain("soul-off")
      off_content.should_not contain("memory-off")
      off_content.should_not contain("user-off")
      off_content.should contain("- triage: 邮件分诊")
      off_content.should contain("You can call tools")

      FileUtils.rm_rf(home)
      FileUtils.rm_rf(disabled_dir)
      FileUtils.rm_rf(baseline_dir)
    end

    it "E6 手改生效：修改 MEMORY.md 后下一 turn 读到新内容，无需重启" do
      home = mi_home("e6")
      dir = gateway_tmp_dir("memory-inject-e6")
      mi_write_memory(dir, soul: "soul-e6", memory: "memory-old-content")
      provider = MemoryInjectionProvider.new(["first", "second"])
      gateway, smtp = mi_gateway(mi_config, dir, provider, home)

      mi_turn(gateway, "evt-mi-e6-1", "turn one", "erin@example.com")
      File.write(dir / "agents" / "main" / "MEMORY.md", "memory-new-content")
      mi_turn(gateway, "evt-mi-e6-2", "turn two", "erin@example.com")
      gateway.shutdown
      smtp.close

      provider.seen.size.should eq(2)
      first = provider.seen[0].first.content
      second = provider.seen[1].first.content
      first.should contain("memory-old-content")
      first.should_not contain("memory-new-content")
      second.should contain("memory-new-content")
      second.should_not contain("memory-old-content")
      second.should contain("soul-e6")

      FileUtils.rm_rf(home)
      FileUtils.rm_rf(dir)
    end

    it "E7 gateway fork 快照：system_prompt 段带三层注入，成员共用冻结文本" do
      home = mi_home("e7")
      dir = gateway_tmp_dir("memory-inject-e7")
      mi_write_memory(dir, soul: "soul-fork-e7", memory: "memory-fork-e7", user: "user-fork-e7")
      provider = MemoryInjectionProvider.new(["member done"])
      gateway, smtp = mi_gateway(mi_config, dir, provider, home)
      payload = JSON.parse({
        "task"           => "fork with memory",
        "count"          => 1,
        "mode"           => "allSettled",
        "parent_session" => "agent:main:internal:main:fork-memory-e7",
      }.to_json)
      gateway.handle_fork_command(payload)
      gateway.shutdown
      smtp.close

      provider.seen.size.should eq(1)
      system = provider.seen.first.first
      system.role.should eq("system")
      content = system.content
      soul_i = content.index!("## SOUL")
      memory_i = content.index!("## MEMORY")
      user_i = content.index!("## USER")
      soul_i.should be < memory_i
      memory_i.should be < user_i
      content.should contain("soul-fork-e7")
      content.should contain("memory-fork-e7")
      content.should contain("user-fork-e7")

      FileUtils.rm_rf(home)
      FileUtils.rm_rf(dir)
    end

    it "E8 gateway turn 收尾追加 HISTORY：渠道/目标/user/agent，工具行不记" do
      home = mi_home("e8")
      dir = gateway_tmp_dir("memory-history-e8")
      provider = MemoryInjectionProvider.new(["agent history reply"])
      gateway, smtp = mi_gateway(mi_config, dir, provider, home)
      begin
        mi_turn(gateway, "evt-mi-e8", "user history input")
        history = dir / "agents" / "main" / "HISTORY.md"
        wait_for(5.seconds) { File.exists?(history) && File.read(history).includes?("user history input") }.should be_true
        lines = File.read(history).lines
        lines.size.should eq(1)
        lines[0].should contain("channel=email")
        lines[0].should contain("peer=alice@example.com")
        lines[0].should contain("user history input")
        lines[0].should contain("agent history reply")
        lines[0].should_not contain("tool")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
      end
    end

    it "E9 gateway 启动回填与运行期笔记目录 watch 增改删同步索引" do
      home = mi_home("e9")
      dir = gateway_tmp_dir("memory-notes-e9")
      memory_dir = dir / "agents" / "main" / "memory"
      Dir.mkdir_p(memory_dir)
      File.write(memory_dir / "2026-12-24.md", "startup alpha note")
      provider = MemoryInjectionProvider.new(["ok"])
      gateway, smtp = mi_gateway(mi_config, dir, provider, home)
      begin
        gateway.store.search_memory("startup", kind: "note").size.should eq(1)
        File.write(memory_dir / "2026-12-23.md", "runtime beta note")
        wait_for(8.seconds) { gateway.store.search_memory("runtime", kind: "note").size == 1 }.should be_true
        File.write(memory_dir / "2026-12-23.md", "runtime gamma note")
        wait_for(8.seconds) { gateway.store.search_memory("gamma", kind: "note").size == 1 }.should be_true
        gateway.store.search_memory("beta", kind: "note").should be_empty
        File.delete(memory_dir / "2026-12-23.md")
        wait_for(8.seconds) { gateway.store.search_memory("gamma", kind: "note").empty? }.should be_true
        gateway.store.search_memory("startup", kind: "note").size.should eq(1)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
      end
    end
  end
end
