# spec-external-ok: deepseek 端点是 setup 生成的配置文本，e2e 用桩 provider，不发请求
# 首次启动的端到端验收（M4x-Setup-WP3，#559）。
#
# 断言 user story 的四步：空目录 → `sebas setup` 落出配置 → 真实 `gateway` 初始化
# 且本地 binding 能路由 → setup 只提示下一步命令（不自己起常驻服务）。真实 provider
# 不参与（假 provider 计数为 0），所以按卡面要求标"未实测"。
require "spec"
require "json"
require "../../../src/platform/cli/setup_command"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"

private def setup_e2e_dir : Path
  ::Path[Dir.tempdir, "setup-e2e-#{Random.rand(1_000_000)}"].tap do |dir|
    Dir.mkdir_p(dir)
  end
end

# vault 必须与 gateway 用同一个主密钥来源（非 Windows 走文件，Windows 走 Credential
# Manager）；否则 setup 写的密文 gateway 解不开（键来源漂移的假失败）。
private def setup_e2e_seed_vault(config_path : Path, data_dir : Path, provider_id : String = "deepseek") : Nil
  session = ::Sebas::Platform::Setup::Session.open_with_default_vault(config_path, data_dir)
  begin
    session.vault.set("provider", provider_id, "api_key", "sk-test-value")
  ensure
    session.close
  end
end

private def setup_e2e_answers(dir : Path, **overrides) : Path
  defaults = {
    provider_id:        "deepseek",
    model:              "deepseek-chat",
    agent_id:           "main",
    agent_display_name: "Sebas",
    channel:            "tui",
    peer:               "*",
  }
  merged = defaults.merge(overrides)
  answers = ::Sebas::Platform::Setup::Answers.new(**merged)
  path = ::Path[dir, "answers.json"]
  File.write(path, answers.to_json)
  path
end

private def setup_e2e_run(args : Array(String)) : {Int32, String}
  output = IO::Memory.new
  status = ::Sebas::Platform::CLI::SetupCommand.run_setup(args,
    stdin: IO::Memory.new(""), stdout: output)
  {status, output.to_s}
end

# 假 provider：只计调用次数，证明"没跑过真实模型"。
class SetupE2eProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String = "fake/setup")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls += 1
    ::Sebas::Providers::Completion.new("ok", nil, false, nil)
  end
end

describe "首次启动端到端（#559）" do
  it "setup 的产物能被真实 gateway 初始化，且本地 binding 路由到所选 agent" do
    dir = setup_e2e_dir
    config_path = ::Path[dir, "config.yaml"]
    data_dir = ::Path[dir, "data"]
    setup_e2e_seed_vault(config_path, data_dir)
    answers = setup_e2e_answers(dir)

    status, text = setup_e2e_run([
      "--config", config_path.to_s,
      "--data-dir", data_dir.to_s,
      "--non-interactive", "--input", answers.to_s,
    ])
    status.should eq(0)
    text.should contain("完成：")
    File.exists?(config_path).should be_true

    config = ::Sebas::Platform::Config::Loader.load(config_path, config_path.parent)
    config.agents.has_key?("main").should be_true
    config.channels.tui.should_not be_nil

    provider = SetupE2eProvider.new
    gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir, config_path.to_s) { |_agent, _key| provider }
    begin
      # 本地 tui binding 可路由（user story 的"能进 TUI"这一步）
      ::Sebas::Routing::Table.resolve(gateway.rules, "tui", "local", "operator").should eq("main")
      # 没有跑过 turn，所以没有调用 provider：卡面要求的"未实测"是诚实的
      provider.calls.should eq(0)
    ensure
      gateway.shutdown
    end
  end

  it "只提示下一步命令，不起常驻服务、不写 discovery 文件" do
    dir = setup_e2e_dir
    config_path = ::Path[dir, "config.yaml"]
    data_dir = ::Path[dir, "data"]
    setup_e2e_seed_vault(config_path, data_dir)
    answers = setup_e2e_answers(dir)

    status, text = setup_e2e_run([
      "--config", config_path.to_s,
      "--data-dir", data_dir.to_s,
      "--non-interactive", "--input", answers.to_s,
    ])
    status.should eq(0)
    text.should contain("下一步：启动常驻 gateway：sebas gateway --config")
    text.should contain("下一步：另开一个终端进入 TUI：sebas tui")
    text.should contain("未实测")
    # gateway 起来才会写 discovery.json；setup 不应替用户启动进程
    File.exists?(::Path[data_dir, "ipc", "discovery.json"]).should be_false
  end

  it "配置未就绪时不给下一步（避免把半配置当可用）" do
    dir = setup_e2e_dir
    config_path = ::Path[dir, "config.yaml"]
    data_dir = ::Path[dir, "data"]
    setup_e2e_seed_vault(config_path, data_dir)
    # 既有配置的 base_url 与 answers 冲突 → 事务拒绝，setup 以 1 退出且不打印下一步
    File.write(config_path, <<-YAML)
      providers:
        deepseek:
          protocol: openai-compatible
          base_url: "https://other.example"
      YAML
    answers = setup_e2e_answers(dir, base_url: "https://api.deepseek.com")

    status, text = setup_e2e_run([
      "--config", config_path.to_s,
      "--data-dir", data_dir.to_s,
      "--non-interactive", "--input", answers.to_s,
    ])
    status.should eq(1)
    text.should_not contain("下一步：")
  end
end
