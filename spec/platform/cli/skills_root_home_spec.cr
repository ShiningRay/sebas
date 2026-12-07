require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/env"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 记录 system prompt 的 provider（与 skills_wiring_spec 同形，但本 spec 自带一份，
# 避免跨 spec 文件共享状态）。
class HomeSkillsProvider < ::Sebas::Providers::Provider
  @@seen = [] of String

  def self.reset : Nil
    @@seen = [] of String
  end

  def self.seen : Array(String)
    @@seen
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @@seen << messages.first.content
    ::Sebas::Providers::Completion.new("final answer", nil)
  end
end

def home_skills_dir : Path
  dir = Path[Dir.tempdir, "sebas-skills-home-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def write_home_skill(home : Path, name : String, body : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\nname: #{name}\ndescription: #{name} desc\n---\n\n#{body}")
end

# 只带 email 渠道与一个 agent 的最小配置（技能 allowlist 为 nil = 全集）。
def home_skills_config : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: p }
    agents:
      main:
        model: fake/chat
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

# 复制 CLI 的启动期时序（`cli.cr#run_gateway`）：
#   PathContext.resolve → Env.load_path（.env 注入）→ Gateway.new → use_default_skills_root(ctx.home)
# 前两步与第三、四步之间正是 #607 的时序二义性来源；本用例把四步按序复现，
# 断言技能根取启动期结论而非 `.env` 注入后的进程 ENV。
module Sebas
  describe "技能库根与 PathContext.home 同源（#607）" do
    it ".env 里只写 SEBAS_HOME 时技能根跟随 PathContext.home，不跟 .env" do
      platform_home = home_skills_dir # 进程 ENV 未设 SEBAS_HOME 时的应用根
      dotenv_home = home_skills_dir   # .env 指向的另一套根
      cwd = home_skills_dir
      write_home_skill(dotenv_home, "from-dotenv", "DOTENV SKILL BODY")
      dotenv = cwd / ".env"
      File.write(dotenv, "SEBAS_HOME=#{dotenv_home}\n")

      previous = ENV["SEBAS_HOME"]?
      ENV.delete("SEBAS_HOME") # 现场：用户只在 .env 里写了 SEBAS_HOME
      smtp = FakeSmtpServer.new
      begin
        ctx = ::Sebas::Platform::Config::PathContext.resolve(nil, cwd: cwd,
          home_dir: platform_home.to_s, env_file: dotenv.to_s)
        # home_dir 是「平台 home」，HomeResolver 在其下追加 `.sebas`。
        ctx.home.should eq(platform_home / ".sebas") # 启动期结论：.env 尚未注入
        write_home_skill(ctx.home, "from-ctx-home", "CTX HOME SKILL BODY")

        ::Sebas::Platform::Config::Env.load_path(ctx.env_file) # CLI 的注入时序
        ENV["SEBAS_HOME"].should eq(dotenv_home.to_s)          # 注入后进程 ENV 已被改写

        config = home_skills_config
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, ctx.data_dir, ctx.config_path.to_s,
          env_file: ctx.env_file.try(&.to_s)) do |agent, _key|
          HomeSkillsProvider.new(agent.model)
        end
        # 构造期技能根取的是注入后的进程 ENV（= dotenv_home）；CLI 用启动期结论覆盖。
        gateway.use_default_skills_root(ctx.home)

        smtp.serve
        gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
          gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
        ))
        gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
          "evt-skills-home", "email", "test-acc", "alice@example.com", "run with skills"
        ))
        gateway.run
        wait_for(30.seconds) { gateway.store.intent_status("evt-skills-home") == "done" }.should be_true
        gateway.shutdown

        prompt = HomeSkillsProvider.seen.first
        prompt.should contain("CTX HOME SKILL BODY")
        prompt.should_not contain("DOTENV SKILL BODY")
      ensure
        ENV.delete("SEBAS_HOME") unless previous
        ENV["SEBAS_HOME"] = previous if previous
        FileUtils.rm_rf(platform_home)
        FileUtils.rm_rf(platform_home / ".sebas")
        FileUtils.rm_rf(dotenv_home)
        FileUtils.rm_rf(cwd)
        HomeSkillsProvider.reset
      end
    end
  end
end
