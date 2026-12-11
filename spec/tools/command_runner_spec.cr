require "spec"
require "json"
require "../../src/log"
require "../../src/tools/command/runner"

# M8.4-WP2 #497：执行器的行为面（契约 §4/§7）。
private def platform_shell(script : String) : {String, Array(String)}
  {% if flag?(:windows) %}
    {"cmd.exe", ["/c", script]}
  {% else %}
    {"/bin/sh", ["-c", script]}
  {% end %}
end

private def temp_workspace : String
  dir = File.join(Dir.tempdir, "cmd-runner-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  dir
end

private def remove_tree(path : String) : Nil
  Dir.each_child(path) do |child|
    full = File.join(path, child)
    if File.symlink?(full) # symlink 先删，Dir.exists? 会跟随到目标目录
      File.delete?(full)
    elsif Dir.exists?(full)
      remove_tree(full)
    else
      File.delete?(full)
    end
  end
  Dir.delete?(path)
end

describe Sebas::Tools::Command::CommandRunner do
  it "argv 形态收集 stdout 与退出码" do
    runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
    command, args = platform_shell("echo hello")
    result = runner.run(command, args)
    result.stdout.should contain("hello")
    result.exit_code.should eq(0)
    result.timed_out.should be_false
    result.spawn_error.should be_nil
  end

  it "不存在的可执行文件转 spawn_error 而非异常" do
    runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
    result = runner.run("definitely-not-a-real-command-xyz", [] of String)
    result.spawn_error.should_not be_nil
    result.exit_code.should be_nil
  end

  it "非零退出码作为正常结果返回" do
    runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
    command, args = platform_shell("exit 3")
    result = runner.run(command, args)
    result.exit_code.should eq(3)
    result.timed_out.should be_false
  end

  it "stderr 单独收集" do
    runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
    command, args = platform_shell("echo oops 1>&2")
    result = runner.run(command, args)
    result.stderr.should contain("oops")
  end

  {% if flag?(:windows) %}
    it "输出超过上限即截断并标记" do
      runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir, max_output_bytes: 1024)
      result = runner.run("powershell.exe",
        ["-NoProfile", "-Command", "[Console]::Out.Write('a' * 5000)"])
      result.stdout.bytesize.should eq(1024)
      result.truncated.should be_true
    end
  {% else %}
    it "输出超过上限即截断并标记" do
      runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir, max_output_bytes: 1024)
      result = runner.run_shell("yes a | head -c 5000")
      result.stdout.bytesize.should eq(1024)
      result.truncated.should be_true
    end
  {% end %}

  it "到点杀树并标记 timed_out" do
    runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir, max_timeout_ms: 5_000)
    script = {% if flag?(:windows) %}
               "ping -n 10 127.0.0.1 >nul"
             {% else %}
               "sleep 10"
             {% end %}
    started = Time.monotonic
    result = runner.run_shell(script, timeout_ms: 300)
    elapsed = Time.monotonic - started
    result.timed_out.should be_true
    elapsed.should be < 5.seconds
  end

  {% unless flag?(:windows) %}
    it "超时回收孙进程（POSIX 用唯一标记断言）" do
      marker = "cmdrunner-grandchild-#{Random::Secure.hex(4)}"
      runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
      script = "sh -c 'sleep 30 #{marker}' & sleep 30; wait"
      result = runner.run_shell(script, timeout_ms: 400)
      result.timed_out.should be_true
      # 轮询到 3s：杀信号到达 + 内核回收有窗口，单点采样会偶发假失败。
      deadline = Time.monotonic + 3.seconds
      survivors = [] of String
      loop do
        # pgrep -x sleep + ps args 过滤：`pgrep -f marker` 会匹配到执行 pgrep
        # 的 shell 自身（其 cmdline 里就有 marker），形成假幸存者。
        pids = `pgrep -x sleep`.split('\n').reject(&.empty?)
        survivors = pids.select do |pid|
          `ps -o args= -p #{pid} 2>/dev/null`.includes?(marker)
        end
        break if survivors.empty? || Time.monotonic > deadline
        sleep 50.milliseconds
      end
      unless survivors.empty?
        ps = `ps -o pid,ppid,pgid,stat,args -p #{survivors.join(",")} 2>/dev/null`
        fail "survivors: #{survivors.join(",")} / #{ps}"
      end
    end
  {% end %}

  it "cwd 拒绝上跳与绝对路径" do
    root = temp_workspace
    runner = Sebas::Tools::Command::CommandRunner.new(root)
    expect_raises(Sebas::Tools::Command::CwdError) { runner.resolve_cwd("../etc") }
    expect_raises(Sebas::Tools::Command::CwdError) { runner.resolve_cwd("/tmp") }
  ensure
    remove_tree(root) if root
  end

  it "cwd 允许 root 内的子目录" do
    root = temp_workspace
    Dir.mkdir_p(File.join(root, "sub"))
    runner = Sebas::Tools::Command::CommandRunner.new(root)
    runner.resolve_cwd("sub").should eq(File.expand_path("sub", File.real_path(root)))
  ensure
    remove_tree(root) if root
  end

  {% unless flag?(:windows) %}
    it "cwd 拒绝 symlink 逃逸" do
      root = temp_workspace
      outside = temp_workspace
      File.symlink(outside, File.join(root, "escape"))
      runner = Sebas::Tools::Command::CommandRunner.new(root)
      expect_raises(Sebas::Tools::Command::CwdError) { runner.resolve_cwd("escape") }
      remove_tree(root)
      remove_tree(outside)
    end
  {% end %}

  {% unless flag?(:windows) %}
    it "stdin 默认关闭，命令读输入不会挂死" do
      runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
      result = runner.run("/bin/sh", ["-c", "cat; echo done"])
      result.exit_code.should eq(0)
      result.stdout.should contain("done")
    end
  {% end %}

  it "decode 把非法 UTF-8 字节替换为 U+FFFD 而不抛异常（§12-1）" do
    bytes = Bytes[0x68, 0x69, 0xFF, 0xFE]
    decoded = Sebas::Tools::Command::CommandRunner.decode(bytes)
    decoded.should contain("hi")
    decoded.valid_encoding?.should be_true
    decoded.should contain("\uFFFD")
  end

  it "shell kind 归一：大小写与空白不敏感（§12-1）" do
    runner = Sebas::Tools::Command::CommandRunner.new(Dir.tempdir)
    runner.normalize_shell_kind(" PwSh ").should eq("pwsh")
    runner.normalize_shell_kind("CMD").should eq("cmd")
  end
end
