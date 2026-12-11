require "spec"
require "json"
require "../../src/log"
require "../../src/tools/command/runner"
require "../../src/platform/process_registry"

# M8.5-WP2 #588：command.exec 来源接入统一进程登记表。
private def registry_spec_runner(registry : Sebas::Platform::ProcessRegistry,
                                 max_output_bytes : Int32 = 65_536) : Sebas::Tools::Command::CommandRunner
  Sebas::Tools::Command::CommandRunner.new(Dir.tempdir, 600_000, 30_000,
    max_output_bytes, registry)
end

# 长跑但可被终止的脚本（POSIX sleep / Windows ping）。
private def registry_spec_long_running : {String, Array(String)}
  {% if flag?(:windows) %}
    {"cmd.exe", ["/c", "ping 127.0.0.1 -n 30 >NUL"]}
  {% else %}
    {"/bin/sh", ["-c", "sleep 30"]}
  {% end %}
end

# 先产出固定字符串再长跑，用于在运行中观察 bytes_out。
private def registry_spec_output_then_sleep(text : String) : {String, Array(String)}
  {% if flag?(:windows) %}
    {"cmd.exe", ["/c", "echo #{text} & ping 127.0.0.1 -n 30 >NUL"]}
  {% else %}
    {"/bin/sh", ["-c", "printf #{text}; sleep 30"]}
  {% end %}
end

private def wait_until(timeout = 10.seconds, &block : -> Bool) : Bool
  deadline = Time.instant + timeout
  while Time.instant < deadline
    return true if block.call
    sleep 20.milliseconds
  end
  false
end

describe Sebas::Tools::Command::CommandRunner do
  describe "进程登记表接线（#588）" do
    it "正常退出：登记字段与渲染命令行同源，退出后严格注销" do
      registry = Sebas::Platform::ProcessRegistry.new
      runner = registry_spec_runner(registry)
      command, args = {% if flag?(:windows) %}
                        {"cmd.exe", ["/c", "echo hi"]}
                      {% else %}
                        {"/bin/sh", ["-c", "printf hi"]}
                      {% end %}
      result = runner.run(command, args, nil, nil, "session:s1/account:a1")
      result.exit_code.should eq(0)

      # 注销严格配对：活跃表空、终态环形缓冲有且仅有这一条。
      registry.size.should eq(0)
      finished = registry.finished_list
      finished.size.should eq(1)
      finished.first.reason.should eq("exited")
      finished.first.exit_code.should eq(0)
      # command 与审批卡同源：argv 渲染。
      finished.first.command.should eq(Sebas::Tools::Command::Render.argv_line(command, args))
      finished.first.source.should eq("command.exec")
    end

    it "运行中可见：source / owner_ref / cwd / 钳制后的 timeout 都落表" do
      registry = Sebas::Platform::ProcessRegistry.new
      runner = registry_spec_runner(registry)
      command, args = registry_spec_long_running
      done = Channel(Nil).new(1)
      spawn do
        runner.run(command, args, nil, 1_000, "session:s1/account:a1")
        done.send(nil)
      end

      entry = nil
      wait_until { !(entry = registry.list.first?).nil? }.should be_true
      entry.should_not be_nil
      actual = entry.as(Sebas::Platform::ProcessRegistry::Entry)
      actual.source.should eq("command.exec")
      actual.owner_ref.should eq("session:s1/account:a1")
      # cwd 是三层校验后的实际目录：root 经 realpath 消解（macOS 的
      # /var 是 /private/var 的 symlink）。
      actual.cwd.should eq(File.realpath(Dir.tempdir))
      # 请求 1_000ms 与 max_timeout 600_000ms 取小 → 1_000。
      actual.timeout_ms.should eq(1_000)
      actual.command.should eq(Sebas::Tools::Command::Render.argv_line(command, args))

      registry.terminate(actual.id, 5).status.should eq("exited")
      done.receive
      registry.size.should eq(0)
    end

    it "watchdog 超时：终态原因 timeout" do
      registry = Sebas::Platform::ProcessRegistry.new
      runner = registry_spec_runner(registry)
      command, args = {% if flag?(:windows) %}
                        {"cmd.exe", ["/c", "ping 127.0.0.1 -n 20 >NUL"]}
                      {% else %}
                        {"/bin/sh", ["-c", "sleep 20"]}
                      {% end %}
      result = runner.run(command, args, nil, 50)
      result.timed_out.should be_true
      registry.size.should eq(0)
      registry.finished_list.first.reason.should eq("timeout")
    end

    it "经 processes.terminate 终止：终态原因 terminated，terminate 等到退出确认" do
      registry = Sebas::Platform::ProcessRegistry.new
      runner = registry_spec_runner(registry)
      command, args = registry_spec_long_running
      done = Channel(Nil).new(1)
      spawn do
        runner.run(command, args, nil, nil, "session:s2/account:a2")
        done.send(nil)
      end

      entry = nil
      wait_until { !(entry = registry.list.first?).nil? }.should be_true
      outcome = registry.terminate(entry.as(Sebas::Platform::ProcessRegistry::Entry).id, 5)
      outcome.status.should eq("exited")
      done.receive

      registry.size.should eq(0)
      registry.finished_list.first.reason.should eq("terminated")
    end

    it "bytes_out 按实际读取计：截断后继续计数，且不保存输出内容" do
      registry = Sebas::Platform::ProcessRegistry.new
      # 上限 4 字节：输出 8 字节必须被截断，但 bytes_out 仍应涨到 8。
      runner = registry_spec_runner(registry, max_output_bytes: 4)
      command, args = registry_spec_output_then_sleep("12345678")
      result = Channel(Sebas::Tools::Command::Result).new(1)
      spawn do
        result.send(runner.run(command, args, nil, nil, "session:s3/account:a3"))
      end

      entry = nil
      wait_until { !(entry = registry.list.first?).nil? }.should be_true
      id = entry.as(Sebas::Platform::ProcessRegistry::Entry).id
      wait_until { (registry.find(id).try(&.bytes_out) || 0_i64) >= 8 }.should be_true

      # 登记表只存元数据：Entry 没有输出字段，活跃条目里拿不到内容。
      registry.find(id).as(Sebas::Platform::ProcessRegistry::Entry).bytes_out.should be >= 8

      registry.terminate(id, 5).status.should eq("exited")
      executed = result.receive
      executed.truncated.should be_true
      executed.stdout.bytesize.should eq(4)
    end

    it "spawn 失败不登记" do
      registry = Sebas::Platform::ProcessRegistry.new
      runner = registry_spec_runner(registry)
      result = runner.run("definitely-not-a-real-command-xyz", [] of String)
      result.spawn_error.should_not be_nil
      registry.size.should eq(0)
      registry.finished_list.should be_empty
    end
  end
end
