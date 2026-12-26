require "spec"
require "file_utils"
require "random/secure"
require "atomic"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 捕获 system prompt 的 provider；支持在首轮 complete 阻塞以模拟 in-flight 热更新。
class RosterCaptureProvider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)
  getter entered = Atomic(Bool).new(false)
  @release : Channel(Bool)?

  def initialize(@scripts : Array(String) = [] of String, block_first : Bool = false)
    super("fake/roster")
    @release = block_first ? Channel(Bool).new(1) : nil
  end

  def release : Nil
    @release.try(&.send(true))
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    if (gate = @release) && @seen.size == 1
      @entered.set(true)
      gate.receive
    end
    ::Sebas::Providers::Completion.new(@scripts[@seen.size - 1]? || "roster done", nil)
  end
end

private def rp_config_yaml(agents_yaml : String, bind_agent : String = "main") : String
  String.build do |io|
    io << "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\n"
    io << "channels:\n  email:\n    accounts:\n      - id: test-acc\n        platform: 127.0.0.1\n        receive: imap-idle\n        smtp: { port: 2525, tls: none }\n        credentials: { user: me@example.com, password: p }\n"
    io << "agents:\n" << agents_yaml << "\n"
    io << "bindings:\n  - { channel: email, account: test-acc, peer: \"known@example.com\", agent: #{bind_agent} }\n"
  end
end

private def rp_agent(id : String, extra : String = "") : String
  lines = ["  #{id}:", "    model: fake/chat"]
  extra.each_line { |line| lines << "    #{line}" unless line.empty? }
  lines.join("\n")
end

private def rp_agents(entries : Array({String, String})) : String
  entries.map { |id, extra| rp_agent(id, extra) }.join("\n")
end

private def rp_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-roster-prompt", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def rp_home(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-roster-home", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def rp_write_skill(home : Path, name : String, desc : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\nname: #{name}\ndescription: #{desc}\n---\n\nBODY NOT INJECTED\n")
end

private def rp_settle : Nil
  Fiber.yield
  GC.collect
  sleep 40.milliseconds
end

private def rp_start_gateway(yaml : String, dir : Path, provider : RosterCaptureProvider,
                             path : String = "", home : Path? = nil) : {::Sebas::Platform::CLI::Gateway, FakeSmtpServer}
  config_path = path.empty? ? dir / "config.yaml" : Path[path]
  File.write(config_path, yaml)
  config = ::Sebas::Platform::Config::Loader.from_content(yaml, dir)
  previous = ENV["SEBAS_HOME"]?
  gateway = if home
              ENV["SEBAS_HOME"] = home.to_s
              begin
                ::Sebas::Platform::CLI::Gateway.new(config, dir, path) { |_agent, _key| provider.as(::Sebas::Providers::Provider) }
              ensure
                if previous
                  ENV["SEBAS_HOME"] = previous
                else
                  ENV.delete("SEBAS_HOME")
                end
              end
            else
              ::Sebas::Platform::CLI::Gateway.new(config, dir, path) { |_agent, _key| provider.as(::Sebas::Providers::Provider) }
            end
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway.run
  {gateway, smtp}
end

private def rp_publish(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String, peer : String = "known@example.com") : Nil
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(event_id, "email", "test-acc", peer, "hello roster"))
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
end

module Sebas
  describe "system prompt 紧凑名册端到端（M12.4-WP3 #1050 E6–E8）" do
    it "E6 默认 allow '*' 名册含全部配置 agent（含自身）、按 id 排序且只含四字段；位于技能索引/工具协议之后" do
      dir = rp_dir("allow-all")
      home = rp_home("allow-all")
      rp_write_skill(home, "roster-skill", "roster test skill")
      yaml = rp_config_yaml(rp_agents([
        {"main", "display_name: Main Agent\ncategory: general\ntags: [assistant, triage]"},
        {"alpha", "display_name: Alpha\ncategory: ops\ntags: [x]"},
        {"worker", ""},
      ]))
      provider = RosterCaptureProvider.new
      gateway, smtp = rp_start_gateway(yaml, dir, provider, home: home)
      begin
        rp_publish(gateway, "evt-roster-allow")
        provider.seen.size.should eq(1)
        system = provider.seen.first.first
        system.role.should eq("system")
        content = system.content
        skills_i = content.index!("- roster-skill: roster test skill")
        tools_i = content.index!("You can call tools.")
        roster_i = content.index!("## Agent roster")
        skills_i.should be < tools_i
        tools_i.should be < roster_i
        roster_lines = content.lines.select(&.starts_with?("- id="))
        roster_lines.should eq([
          "- id=alpha display_name=Alpha category=ops tags=x",
          "- id=main display_name=Main Agent category=general tags=assistant,triage",
          "- id=worker display_name=worker",
        ])
        roster_lines.each do |line|
          line.should_not contain("model=")
          line.should_not contain("persona")
          line.should_not contain("api_key")
          line.should_not contain("avatar")
        end
        content.should_not contain("BODY NOT INJECTED")
      ensure
        provider.release
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(home)
        rp_settle
      end
    end

    it "E6 allow 不含 agents.list 不注入；只 allow agents.list 仍注入完整配置名册；front desk 不注入且保留转介" do
      # 1) allow 排除 agents.list：名册段不出现
      dir1 = rp_dir("allow-exclude")
      yaml1 = rp_config_yaml(rp_agents([
        {"main", "tools:\n  allow: [session.read]"},
        {"alpha", "display_name: Alpha"},
      ]))
      provider1 = RosterCaptureProvider.new
      gateway1, smtp1 = rp_start_gateway(yaml1, dir1, provider1)
      begin
        rp_publish(gateway1, "evt-roster-excluded")
        content1 = provider1.seen.first.first.content
        content1.should contain("session.read")
        content1.should_not contain("## Agent roster")
        content1.should_not contain("- id=main")
        content1.should_not contain("- id=alpha")
      ensure
        gateway1.shutdown
        smtp1.close
        FileUtils.rm_rf(dir1)
        rp_settle
      end

      # 2) allow 仅 agents.list：生效面含 agents.list，因此注入完整配置名册
      dir2 = rp_dir("allow-only-roster")
      yaml2 = rp_config_yaml(rp_agents([
        {"main", "tools:\n  allow: [agents.list]\ndisplay_name: Main Agent"},
        {"alpha", "display_name: Alpha"},
      ]))
      provider2 = RosterCaptureProvider.new
      gateway2, smtp2 = rp_start_gateway(yaml2, dir2, provider2)
      begin
        rp_publish(gateway2, "evt-roster-only")
        content2 = provider2.seen.first.first.content
        content2.should contain("## Agent roster")
        content2.lines.select(&.starts_with?("- id=")).should eq([
          "- id=alpha display_name=Alpha",
          "- id=main display_name=Main Agent",
        ])
        content2.should contain("agents.list")
        content2.should_not contain("session.read")
      ensure
        gateway2.shutdown
        smtp2.close
        FileUtils.rm_rf(dir2)
        rp_settle
      end

      # 3) front desk：无 binding 路由 reception，收窄工具面不含 agents.list → 不注入
      dir3 = rp_dir("front-desk")
      yaml3 = rp_config_yaml(rp_agents([
        {"main", "display_name: Main Agent"},
        {"reception", "display_name: Front Desk"},
      ]))
      provider3 = RosterCaptureProvider.new
      gateway3, smtp3 = rp_start_gateway(yaml3, dir3, provider3)
      begin
        rp_publish(gateway3, "evt-roster-front", peer: "stranger@example.com")
        content3 = provider3.seen.first.first.content
        content3.should contain(Agents::Reception.referral_prompt)
        content3.should_not contain("## Agent roster")
        content3.should_not contain("- id=main")
        content3.should_not contain("- id=reception")
        content3.should_not contain("agents.list")
      ensure
        gateway3.shutdown
        smtp3.close
        FileUtils.rm_rf(dir3)
        rp_settle
      end
    end

    it "E7 Gateway 提示超量 32 条上限并附 (+N more; call agents.list)" do
      dir = rp_dir("limit-32")
      pairs = [] of {String, String}
      32.times { |i| pairs << {"a%02d" % i, ""} }
      pairs << {"main", "display_name: Main Agent"}
      yaml = rp_config_yaml(rp_agents(pairs), bind_agent: "a00")
      provider = RosterCaptureProvider.new
      gateway, smtp = rp_start_gateway(yaml, dir, provider)
      begin
        rp_publish(gateway, "evt-roster-limit")
        content = provider.seen.first.first.content
        content.lines.count(&.starts_with?("- id=")).should eq(32)
        content.should contain("- id=a00 display_name=a00")
        content.should contain("- id=a31 display_name=a31")
        content.should_not contain("- id=main")
        content.should contain("(+1 more; call agents.list)")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        rp_settle
      end
    end

    it "E8 同快照/同生效面跨 turn 字节相同；reload 后下一 turn 按新快照" do
      dir = rp_dir("stable-reload")
      path = dir / "config.yaml"
      initial = rp_config_yaml(rp_agents([
        {"main", "display_name: Main Agent"},
        {"work", "display_name: Work Agent\ncategory: ops\ntags: [a]"},
      ]))
      updated = rp_config_yaml(rp_agents([
        {"main", "display_name: Main Agent"},
        {"late", "display_name: Late Agent\ncategory: ops\ntags: [b]"},
      ]))
      provider = RosterCaptureProvider.new
      gateway, smtp = rp_start_gateway(initial, dir, provider, path: path.to_s)
      previous = Platform::Config::CURRENT.get
      begin
        rp_publish(gateway, "evt-roster-stable-1")
        rp_publish(gateway, "evt-roster-stable-2")
        prompt1 = provider.seen[0].first.content
        prompt2 = provider.seen[1].first.content
        prompt1.should eq(prompt2)
        prompt1.should contain("- id=work display_name=Work Agent category=ops tags=a")
        prompt1.should_not contain("- id=late")

        manager = gateway.reload_manager || raise "missing reload manager"
        manager.reload_from_content(updated).accepted.should be_true
        rp_publish(gateway, "evt-roster-stable-3")
        prompt3 = provider.seen[2].first.content
        prompt3.should contain("- id=late display_name=Late Agent category=ops tags=b")
        prompt3.should_not contain("- id=work")
        prompt1.should_not eq(prompt3)
      ensure
        gateway.shutdown
        smtp.close
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
        rp_settle
      end
    end

    it "E8 in-flight turn 快照不变：provider 阻塞期间 reload，首 turn 仍用旧名册，下一 turn 用新名册" do
      dir = rp_dir("inflight")
      path = dir / "config.yaml"
      initial = rp_config_yaml(rp_agents([
        {"main", "display_name: Main Agent"},
        {"work", "display_name: Work Agent"},
      ]))
      updated = rp_config_yaml(rp_agents([
        {"main", "display_name: Main Agent"},
        {"late", "display_name: Late Agent"},
      ]))
      provider = RosterCaptureProvider.new(block_first: true)
      gateway, smtp = rp_start_gateway(initial, dir, provider, path: path.to_s)
      previous = Platform::Config::CURRENT.get
      begin
        gateway.bus.publish(Platform::Bus::InboundMessage.new(
          "evt-roster-inflight-1", "email", "test-acc", "known@example.com", "in flight"))
        wait_for(10.seconds) { provider.entered.get }.should be_true
        old_prompt = provider.seen.first.first.content
        old_prompt.should contain("- id=work display_name=Work Agent")
        old_prompt.should_not contain("- id=late")

        manager = gateway.reload_manager || raise "missing reload manager"
        manager.reload_from_content(updated).accepted.should be_true
        provider.release
        wait_for(30.seconds) { gateway.store.intent_status("evt-roster-inflight-1") == "done" }.should be_true
        provider.seen.first.first.content.should eq(old_prompt)

        rp_publish(gateway, "evt-roster-inflight-2")
        new_prompt = provider.seen.last.first.content
        new_prompt.should contain("- id=late display_name=Late Agent")
        new_prompt.should_not contain("- id=work")
      ensure
        provider.release
        gateway.shutdown
        smtp.close
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
        rp_settle
      end
    end
  end
end
