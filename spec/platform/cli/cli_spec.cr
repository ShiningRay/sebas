require "spec"
require "file_utils"
require "../../../src/sebas"

module Sebas
  # 捕获 CLI 日志输出：日志后端默认写 STDERR，测试期间换成内存 IO 才能断言文案。
  # `CLI.run` 在 setup_logging 里把当时的 log_io 注册为全局后端，因此恢复时必须
  # 重新执行一次绑定（reset_logging），否则后续测试的日志会写进没人读的
  # IO::Memory，诊断输出丢失。捕获期间提回 info；恢复原环境变量后以 none
  # 重建绑定（若调用方原本设了 LOG_LEVEL 则照设），否则捕获后的默认 info
  # 会继续把日志刷到 STDERR。
  def self.capture_cli_log(&) : String
    original = Platform::CLI.log_io
    original_level = ENV["LOG_LEVEL"]?
    io = IO::Memory.new
    Platform::CLI.log_io = io
    ENV["LOG_LEVEL"] = "info"
    begin
      yield
    ensure
      Platform::CLI.log_io = original
      ENV["LOG_LEVEL"] = original_level || "none"
      Platform::CLI.reset_logging
      if original_level
        ENV["LOG_LEVEL"] = original_level
      else
        ENV.delete("LOG_LEVEL")
      end
    end
    io.to_s
  end

  describe "CLI 日志绑定与 config 参数" do
    # 回归（gateway 启动即静默退出）：Log::Builder#matches 按整段前缀匹配，
    # 只绑 "sebas" 会丢弃全部 "sebas.<layer>" 子源——拒启原因与运行期日志全无输出。
    it "覆盖 sebas 根源与全部派生子源" do
      sources = [
        Platform::CLI::Log.source,
        Platform::CLI::Gateway::Log.source,
        Platform::Config::Loader::Log.source,
        Channels::Log.source,
      ]
      patterns = Platform::CLI::DEFAULT_LOG_SOURCES.split(',')
      sources.each do |source|
        source.starts_with?("sebas").should be_true
        # 子模块直接在 sebas 下派生，不得出现 sebas.sebas.* 双前缀
        source.should_not start_with("sebas.sebas.")
        patterns.any? { |pattern| ::Log::Builder.matches(source, pattern) }.should be_true
      end
    end

    # 只断言退出码不足以区分「缺值报错」与「回退默认配置后没找到文件」，
    # 必须核对诊断文案。
    it "config 参数缺值时报出 requires a value，不静默回退默认 config.yaml" do
      {"-c", "--config"}.each do |flag|
        log = Sebas.capture_cli_log { Platform::CLI.run(["gateway", flag]).should eq(1) }
        log.should contain("option #{flag} requires a value")
      end
    end

    # `--config valid.yaml -c`：先命中的别名不得掩盖后一个缺值选项
    it "先命中合法别名也不放过后续缺值选项" do
      path = Path[Dir.tempdir, "sebas-cli-spec-#{Random::Secure.hex(4)}.yaml"]
      File.write(path, "agents:\n  main:\n    model: m\n")
      begin
        log = Sebas.capture_cli_log do
          Platform::CLI.run(["gateway", "--config", path.to_s, "-c"]).should eq(1)
        end
        log.should contain("option -c requires a value")
      ensure
        File.delete(path) if File.exists?(path)
      end
    end

    # M5.0-WP3（sebas-home.md §2.1②）：空白 SEBAS_HOME 拒启——在检查配置文件
    # 之前失败，不回退默认目录或工作目录。临时设 SEBAS_HOME 并在 ensure 恢复；
    # 全仓 spec 无其他 SEBAS_HOME 读写点（已核实），按 sebas-home.md §5
    # 「串行或隔离子进程」约定视同串行。该用例不启动 gateway、不触文件系统。
    it "空白 SEBAS_HOME 拒启退出码 1，文案含变量名" do
      original = ENV["SEBAS_HOME"]?
      ENV["SEBAS_HOME"] = "   "
      begin
        log = Sebas.capture_cli_log { Platform::CLI.run(["gateway"]).should eq(1) }
        log.should contain("SEBAS_HOME is set but blank")
      ensure
        if original
          ENV["SEBAS_HOME"] = original
        else
          ENV.delete("SEBAS_HOME")
        end
      end
    end

    it "全局 --config / -c 位于子命令前时对所有子命令生效" do
      dir = Path[Dir.tempdir, "sebas-cli-global-config-#{Random::Secure.hex(4)}"]
      home = dir / "home"
      Dir.mkdir_p(home)
      config_path = dir / "config.yaml"
      File.write(config_path, <<-YAML)
        gateway:
          data_dir: #{dir / "data"}
        channels:
          slack:
            accounts:
              - id: team-a
                credentials: { app_token: xapp-1, bot_token: xoxb-1 }
        providers:
          fake:
            protocol: openai-compatible
            base_url: http://127.0.0.1:1/v1
            api_key: test
        agents:
          main: { model: chat, provider: fake }
        YAML
      original = ENV["SEBAS_HOME"]?
      ENV["SEBAS_HOME"] = home.to_s
      begin
        # accounts：若全局配置未生效会去查空的 SEBAS_HOME/config.yaml 并退出 1。
        {"--config", "-c"}.each do |flag|
          Platform::CLI.run([flag, config_path.to_s, "accounts", "list"],
            stdin: IO::Memory.new(""), stdout: IO::Memory.new).should eq(0)
        end

        # tui：全局配置被使用时会走到 discovery 检查，而不是报 config not found。
        log = Sebas.capture_cli_log do
          Platform::CLI.run(["--config", config_path.to_s, "tui"],
            stdin: IO::Memory.new(""), stdout: IO::Memory.new).should eq(1)
        end
        log.should contain("gateway discovery not found")
        log.should_not contain("config not found")
      ensure
        if original
          ENV["SEBAS_HOME"] = original
        else
          ENV.delete("SEBAS_HOME")
        end
        FileUtils.rm_rf(dir)
      end
    end

    it "全局 --config / -c 缺值时报错，不回退默认配置" do
      {"--config", "-c"}.each do |flag|
        log = Sebas.capture_cli_log { Platform::CLI.run([flag]).should eq(1) }
        log.should contain("option #{flag} requires a value")
      end
    end

    it "命令内 --config / -c 优先于全局 --config" do
      dir = Path[Dir.tempdir, "sebas-cli-config-precedence-#{Random::Secure.hex(4)}"]
      home = dir / "home"
      Dir.mkdir_p(home)
      global_data = dir / "global-data"
      local_data = dir / "local-data"
      {global_data, local_data}.each do |data_dir|
        File.write(dir / "#{data_dir.basename}.yaml", <<-YAML)
          gateway:
            data_dir: #{data_dir}
          agents:
            main: { model: chat, provider: fake }
          providers:
            fake:
              protocol: openai-compatible
              base_url: http://127.0.0.1:1/v1
              api_key: test
          YAML
      end
      global_config = dir / "global-data.yaml"
      local_config = dir / "local-data.yaml"
      original = ENV["SEBAS_HOME"]?
      ENV["SEBAS_HOME"] = home.to_s
      begin
        {"--config", "-c"}.each do |local_flag|
          log = Sebas.capture_cli_log do
            Platform::CLI.run(["--config", global_config.to_s, "tui", local_flag, local_config.to_s],
              stdin: IO::Memory.new(""), stdout: IO::Memory.new).should eq(1)
          end
          log.should contain("gateway discovery not found: #{local_data / "ipc" / "discovery.json"}")
          log.should_not contain(global_data.to_s)
        end
      ensure
        if original
          ENV["SEBAS_HOME"] = original
        else
          ENV.delete("SEBAS_HOME")
        end
        FileUtils.rm_rf(dir)
      end
    end

    it "gateway 命令内 --config / -c 优先于全局 --config" do
      dir = Path[Dir.tempdir, "sebas-cli-gateway-precedence-#{Random::Secure.hex(4)}"]
      missing_global = dir / "missing-global.yaml"
      missing_local = dir / "missing-local.yaml"
      original_runner = Platform::CLI::FirstRunSetup.runner
      begin
        {"--config", "-c"}.each do |local_flag|
          selected = ""
          Platform::CLI::FirstRunSetup.runner =
            ->(ctx : Platform::Config::PathContext, _stdin : IO, _stdout : IO, _continues : Bool, _env_file : String?, _no_env_file : Bool) : Int32 do
              selected = ctx.config_path.to_s
              1
            end
          Platform::CLI.run(["--config", missing_global.to_s, "gateway", local_flag, missing_local.to_s],
            stdin: IO::Memory.new(""), stdout: IO::Memory.new).should eq(1)
          selected.should eq(missing_local.to_s)
        end
      ensure
        Platform::CLI::FirstRunSetup.runner = original_runner
      end
    end
  end
end
