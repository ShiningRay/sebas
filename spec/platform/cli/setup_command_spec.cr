# `sebas setup` 入口与两条路径（M4x-Setup-WP2，#558）。
#
# 断言只打行为面：无 TTY 不伪装成功、非交互 answers 能落出可加载的配置、
# answers 里带秘密会被拒、未知参数即失败。
require "spec"
require "json"
require "../../../src/platform/cli/setup_command"

private def setup_cli_dir : Path
  ::Path[Dir.tempdir, "setup-cli-#{Random.rand(1_000_000)}"].tap do |dir|
    Dir.mkdir_p(dir)
  end
end

private def setup_cli_run(args : Array(String), stdin_text : String = "",
                          gateway_continues : Bool = false) : {Int32, String}
  output = IO::Memory.new
  status = Sebas::Platform::CLI::SetupCommand.run_setup(args,
    stdin: IO::Memory.new(stdin_text), stdout: output, keyring: nil, gateway_continues: gateway_continues)
  {status, output.to_s}
end

# 预置 vault 条目：非交互路径不允许把秘密放进 answers.json（§2），
# 密钥只能来自隐藏输入或既有 vault 条目（§3.4）。
private def setup_cli_seed_vault(config_path : Path, data_dir : Path, provider_id : String = "deepseek") : Nil
  session = Sebas::Platform::Setup::Session.open_with_default_vault(config_path, data_dir, keyring: nil)
  begin
    session.vault.set("provider", provider_id, "api_key", "sk-test-value")
  ensure
    session.close
  end
end

private def setup_cli_answers(dir : Path, provider_id : String = "deepseek") : Path
  answers = Sebas::Platform::Setup::Answers.new(
    provider_id: provider_id, model: "deepseek-chat",
    agent_id: "main", agent_display_name: "Sebas",
    channel: "tui", peer: "*")
  path = ::Path[dir, "answers.json"]
  File.write(path, answers.to_json)
  path
end

private def setup_cli_env_config(dir : Path) : {Path, Path}
  config_path = ::Path[dir, "config.yaml"]
  File.write(config_path, <<-YAML)
    providers:
      deepseek:
        api_key: ${LLM_API_KEY}
    agents:
      main:
        provider: deepseek
        model: deepseek-chat
    YAML
  {config_path, ::Path[dir, "data"]}
end

describe Sebas::Platform::CLI::SetupCommand do
  it "stdin 不是 TTY 时明确失败，不写配置" do
    dir = setup_cli_dir
    config_path = ::Path[dir, "config.yaml"]
    status, text = setup_cli_run(["--config", config_path.to_s])
    status.should eq(1)
    text.should contain("需要交互终端")
    File.exists?(config_path).should be_false
  end

  it "非交互 answers 落出可加载的配置" do
    dir = setup_cli_dir
    config_path = ::Path[dir, "config.yaml"]
    data_dir = ::Path[dir, "data"]
    setup_cli_seed_vault(config_path, data_dir)
    status, text = setup_cli_run([
      "--config", config_path.to_s,
      "--data-dir", data_dir.to_s,
      "--non-interactive",
      "--input", setup_cli_answers(dir).to_s,
    ])
    status.should eq(0)
    text.should contain("ready=true")
    text.should contain("完成：")
    File.exists?(config_path).should be_true
    body = File.read(config_path)
    body.should contain("providers:")
    body.should contain("deepseek:")
    body.should contain("model: deepseek-chat")
    body.should contain("channel: tui")
    loaded = Sebas::Platform::Config::Loader.load(config_path)
    loaded.agents.has_key?("main").should be_true
    loaded.providers.has_key?("deepseek").should be_true
  end

  it "answers.json 里出现秘密形状的键会被拒" do
    dir = setup_cli_dir
    bad = ::Path[dir, "answers.json"]
    File.write(bad, %({"schema":1,"provider":{"id":"deepseek","api_key":"sk-x"},"model":"deepseek-chat"}))
    status, text = setup_cli_run([
      "--config", ::Path[dir, "config.yaml"].to_s,
      "--data-dir", ::Path[dir, "data"].to_s,
      "--non-interactive", "--input", bad.to_s,
    ])
    status.should eq(1)
    text.should contain("不合法")
    File.exists?(::Path[dir, "config.yaml"]).should be_false
  end

  it "gateway_continues: true 时不再让用户重跑 gateway，仍提示进入 TUI" do
    dir = setup_cli_dir
    config_path = ::Path[dir, "config.yaml"]
    data_dir = ::Path[dir, "data"]
    setup_cli_seed_vault(config_path, data_dir)
    status, text = setup_cli_run([
      "--config", config_path.to_s,
      "--data-dir", data_dir.to_s,
      "--non-interactive",
      "--input", setup_cli_answers(dir).to_s,
    ], gateway_continues: true)
    status.should eq(0)
    text.should contain("完成：")
    text.should contain("另开一个终端进入 TUI：sebas tui")
    text.should_not contain("启动常驻 gateway：sebas gateway --config")
  end

  it "与 gateway 同口径先读 <home>/.env 再加载现有配置" do
    dir = setup_cli_dir
    config_path, data_dir = setup_cli_env_config(dir)
    File.write(::Path[dir, ".env"], "LLM_API_KEY=sk-from-dotenv\n")

    previous_home = ENV["SEBAS_HOME"]?
    previous_key = ENV["LLM_API_KEY"]?
    ENV["SEBAS_HOME"] = dir.to_s
    ENV.delete("LLM_API_KEY")
    begin
      setup_cli_seed_vault(config_path, data_dir)
      status, text = setup_cli_run([
        "--config", config_path.to_s,
        "--data-dir", data_dir.to_s,
        "--non-interactive",
        "--input", setup_cli_answers(dir).to_s,
      ])
      status.should eq(0)
      text.should contain("ready=true")
      ENV["LLM_API_KEY"].should eq("sk-from-dotenv")
      loaded = Sebas::Platform::Config::Loader.load(config_path, config_dir: dir)
      loaded.providers["deepseek"].api_key.should eq("sk-from-dotenv")
    ensure
      if previous_home
        ENV["SEBAS_HOME"] = previous_home
      else
        ENV.delete("SEBAS_HOME")
      end
      if previous_key
        ENV["LLM_API_KEY"] = previous_key
      else
        ENV.delete("LLM_API_KEY")
      end
    end
  end

  it "--env-file 指定非默认 .env 路径" do
    dir = setup_cli_dir
    config_path, data_dir = setup_cli_env_config(dir)
    env_path = ::Path[dir, "custom.env"]
    File.write(env_path, "LLM_API_KEY=sk-from-custom\n")

    previous_home = ENV["SEBAS_HOME"]?
    previous_key = ENV["LLM_API_KEY"]?
    ENV["SEBAS_HOME"] = dir.to_s
    ENV.delete("LLM_API_KEY")
    begin
      setup_cli_seed_vault(config_path, data_dir)
      status, text = setup_cli_run([
        "--config", config_path.to_s,
        "--data-dir", data_dir.to_s,
        "--env-file", env_path.to_s,
        "--non-interactive",
        "--input", setup_cli_answers(dir).to_s,
      ])
      status.should eq(0)
      text.should contain("ready=true")
      ENV["LLM_API_KEY"].should eq("sk-from-custom")
    ensure
      if previous_home
        ENV["SEBAS_HOME"] = previous_home
      else
        ENV.delete("SEBAS_HOME")
      end
      if previous_key
        ENV["LLM_API_KEY"] = previous_key
      else
        ENV.delete("LLM_API_KEY")
      end
    end
  end

  it "--no-env-file 不注入 .env，未解析占位符仍拒启" do
    dir = setup_cli_dir
    config_path, data_dir = setup_cli_env_config(dir)
    File.write(::Path[dir, ".env"], "LLM_API_KEY=sk-from-dotenv\n")

    previous_home = ENV["SEBAS_HOME"]?
    previous_key = ENV["LLM_API_KEY"]?
    ENV["SEBAS_HOME"] = dir.to_s
    ENV.delete("LLM_API_KEY")
    begin
      setup_cli_seed_vault(config_path, data_dir)
      status, _text = setup_cli_run([
        "--config", config_path.to_s,
        "--data-dir", data_dir.to_s,
        "--no-env-file",
        "--non-interactive",
        "--input", setup_cli_answers(dir).to_s,
      ])
      status.should eq(1)
      ENV["LLM_API_KEY"]?.should be_nil
    ensure
      if previous_home
        ENV["SEBAS_HOME"] = previous_home
      else
        ENV.delete("SEBAS_HOME")
      end
      if previous_key
        ENV["LLM_API_KEY"] = previous_key
      else
        ENV.delete("LLM_API_KEY")
      end
    end
  end

  it "--env-file 与 --no-env-file 互斥" do
    status, text = setup_cli_run(["--env-file", "/tmp/a.env", "--no-env-file"])
    status.should eq(1)
    text.should contain("mutually exclusive")
  end

  it "未知参数直接失败" do
    status, text = setup_cli_run(["--bogus"])
    status.should eq(1)
    text.should contain("未知参数")
  end
end
