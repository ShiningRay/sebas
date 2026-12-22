# 首次启动（配置缺失）：gateway/tui 直接进入 `sebas setup` 同一套向导与事务，
# 而不是只打一条 config not found 错误。覆盖非 TTY 拒绝、setup 成功后的分支，
# 以及 accounts 仍保持 fail-closed（自动 setup 只属于交互式启动入口）。
require "spec"
require "file_utils"
require "../../../src/sebas"

private def first_run_home : Path
  ::Path[Dir.tempdir, "first-run-setup-#{Random::Secure.hex(4)}"].tap { |dir| Dir.mkdir_p(dir) }
end

# 与 cli_spec.cr 的 capture_cli_log 同口径；单文件跑本 spec 时也能用。
private def first_run_capture_log(&)
  original = Sebas::Platform::CLI.log_io
  original_level = ENV["LOG_LEVEL"]?
  io = IO::Memory.new
  Sebas::Platform::CLI.log_io = io
  ENV["LOG_LEVEL"] = "info"
  begin
    yield
  ensure
    Sebas::Platform::CLI.log_io = original
    ENV["LOG_LEVEL"] = original_level || "none"
    Sebas::Platform::CLI.reset_logging
    if original_level
      ENV["LOG_LEVEL"] = original_level
    else
      ENV.delete("LOG_LEVEL")
    end
  end
  io.to_s
end

private def first_run_with_home(&)
  home = first_run_home
  original = ENV["SEBAS_HOME"]?
  ENV["SEBAS_HOME"] = home.to_s
  begin
    yield home
  ensure
    if original
      ENV["SEBAS_HOME"] = original
    else
      ENV.delete("SEBAS_HOME")
    end
  end
end

describe "首次启动缺配置进入 setup" do
  it "gateway 缺默认配置时进入 setup：无 TTY 由 setup 明确拒绝，不再报 config not found" do
    first_run_with_home do |home|
      output = IO::Memory.new
      code = 1
      log = first_run_capture_log do
        # cwd 切到空的 home，隔开仓库根目录的旧布局 ./config.yaml 回退。
        Dir.cd(home.to_s) do
          code = Sebas::Platform::CLI.run(["gateway"], stdin: IO::Memory.new(""), stdout: output)
        end
      end
      code.should eq(1)
      output.to_s.should contain("需要交互终端")
      output.to_s.should_not contain("config not found")
      log.should_not contain("config not found")
      File.exists?(home / "config.yaml").should be_false
    end
  end

  it "gateway --config 指向不存在的文件同样进入 setup" do
    first_run_with_home do |home|
      missing = home / "missing.yaml"
      output = IO::Memory.new
      code = Sebas::Platform::CLI.run(
        ["gateway", "--config", missing.to_s], stdin: IO::Memory.new(""), stdout: output)
      code.should eq(1)
      output.to_s.should contain("需要交互终端")
      File.exists?(missing).should be_false
    end
  end

  it "tui 缺配置也进入 setup：非 TTY 明确失败" do
    first_run_with_home do |home|
      output = IO::Memory.new
      code = 1
      Dir.cd(home.to_s) do
        code = Sebas::Platform::CLI.run(["tui"], stdin: IO::Memory.new(""), stdout: output)
      end
      code.should eq(1)
      output.to_s.should contain("需要交互终端")
    end
  end

  it "gateway：setup 成功后继续加载新配置启动（不再打印下一步）" do
    original = Sebas::Platform::CLI::FirstRunSetup.runner
    seen = [] of Bool
    begin
      Sebas::Platform::CLI::FirstRunSetup.runner =
        ->(ctx : Sebas::Platform::Config::PathContext, _stdin : IO, _stdout : IO, gateway_continues : Bool, _env_file : String?, _no_env_file : Bool) do
          seen << gateway_continues
          File.write(ctx.config_path, "providers: [\n") # 故意非法：证明真的继续到了 Loader
          0
        end
      first_run_with_home do |home|
        output = IO::Memory.new
        code = 1
        log = first_run_capture_log do
          code = Sebas::Platform::CLI.run(
            ["gateway", "--config", (home / "config.yaml").to_s], stdin: IO::Memory.new(""), stdout: output)
        end
        code.should eq(1)
        seen.should eq([true])
        output.to_s.should contain("继续启动 gateway")
        log.should contain("config rejected")
      end
    ensure
      Sebas::Platform::CLI::FirstRunSetup.runner = original
    end
  end

  it "tui：setup 成功后结束，不再要求 discovery（下一步已由 setup 打印）" do
    original = Sebas::Platform::CLI::FirstRunSetup.runner
    seen = [] of Bool
    begin
      Sebas::Platform::CLI::FirstRunSetup.runner =
        ->(ctx : Sebas::Platform::Config::PathContext, _stdin : IO, _stdout : IO, gateway_continues : Bool, _env_file : String?, _no_env_file : Bool) do
          seen << gateway_continues
          File.write(ctx.config_path, "agents:\n  main:\n    model: m\n")
          0
        end
      first_run_with_home do |home|
        output = IO::Memory.new
        code = Sebas::Platform::CLI.run(
          ["tui", "--config", (home / "config.yaml").to_s], stdin: IO::Memory.new(""), stdout: output)
        code.should eq(0)
        seen.should eq([false])
        output.to_s.should_not contain("gateway discovery not found")
      end
    ensure
      Sebas::Platform::CLI::FirstRunSetup.runner = original
    end
  end

  it "accounts 不自动进入 setup：缺配置仍明确报错（管理命令 fail-closed）" do
    original = Sebas::Platform::CLI::FirstRunSetup.runner
    called = false
    begin
      Sebas::Platform::CLI::FirstRunSetup.runner =
        ->(_ctx : Sebas::Platform::Config::PathContext, _stdin : IO, _stdout : IO, _gateway_continues : Bool, _env_file : String?, _no_env_file : Bool) do
          called = true
          0
        end
      first_run_with_home do |home|
        output = IO::Memory.new
        code = 1
        log = first_run_capture_log do
          code = Sebas::Platform::CLI.run(
            ["accounts", "list", "--config", (home / "config.yaml").to_s],
            stdin: IO::Memory.new(""), stdout: output)
        end
        code.should eq(1)
        called.should be_false
        log.should contain("config not found")
      end
    ensure
      Sebas::Platform::CLI::FirstRunSetup.runner = original
    end
  end
end
