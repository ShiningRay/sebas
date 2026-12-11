require "spec"
require "json"
require "yaml"

require "../../src/log"
require "../../src/tools/command/command_tool"

# M8.4-WP4 #499：命令工具的端到端口径（契约 §13）。与 WP2 的执行器 spec 互补：
# 这里走 `CommandTool#run`（规则闸 → 并发闸 → 执行），覆盖「工具层拒绝路径」。
module Sebas::Tools::CommandE2ESupport
  @@workspace : String?
  @@store : Sebas::Platform::Store::Store?

  def self.workspace : String
    @@workspace ||= begin
      path = Path[Dir.tempdir].join("sebas-command-e2e-#{Random::Secure.hex(4)}").to_s
      Dir.mkdir_p(path)
      path
    end
  end

  def self.config(**values) : Sebas::Platform::Config::CommandConfig
    Sebas::Platform::Config::CommandConfig.from_yaml(values.to_yaml)
  end

  def self.tool(config : Sebas::Platform::Config::CommandConfig,
                root : String = workspace) : Tools::Command::CommandTool
    Tools::Command::CommandTool.new(config, root)
  end

  # argv 形态的跨平台 echo：Windows 走 cmd.exe /c，POSIX 走 /bin/echo。
  def self.echo : {String, Array(String)}
    {% if flag?(:windows) %}
      {"cmd.exe", ["/c", "echo", "hi"]}
    {% else %}
      {"/bin/echo", ["hi"]}
    {% end %}
  end

  def self.store : Sebas::Platform::Store::Store
    @@store ||= begin
      dir = Path[Dir.tempdir, "sebas-command-e2e-store", Random::Secure.hex(4)]
      Sebas::Platform::Store::Store.new(dir / "sebas.db")
    end
  end

  def self.ctx : Sebas::Tools::ToolContext
    Sebas::Tools::ToolContext.new("agent:main:acc1:email:peer", "acc1", "evt-1", store)
  end

  def self.shell_name : String
    {% if flag?(:windows) %}
      "cmd.exe"
    {% else %}
      "sh"
    {% end %}
  end
end

describe "command.exec 工具端到端（M8.4-WP4 #499）" do
  it "并发闸：达到上限即拒绝，释放后重新可占" do
    gate = Sebas::Tools::Command::ConcurrencyGate.new(1)
    gate.try_acquire.should be_true
    gate.try_acquire.should be_false
    gate.active.should eq(1)
    gate.release
    gate.try_acquire.should be_true
    gate.release
    gate.active.should eq(0)
  end

  it "非法 UTF-8 字节解码为替换字符而不抛错" do
    decoded = Sebas::Tools::Command::CommandRunner.decode(Bytes[0xff_u8, 0x41_u8])
    decoded.should contain("A")
    decoded.valid_encoding?.should be_true
  end

  it "argv 形态成功路径" do
    command, argv = Sebas::Tools::CommandE2ESupport.echo
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true))
    result = tool.run(JSON.parse({"command" => command, "args" => argv}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    result.ok?.should be_true
    result.output.should contain("exit_code: 0")
    result.output.should contain("hi")
  end

  it "shell 形态成功路径（auto kind）" do
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true,
        shell: {enabled: true, kind: "auto"}))
    result = tool.run(JSON.parse({"command" => "echo hi", "shell" => true}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    result.ok?.should be_true
    result.output.should contain("exit_code: 0")
    result.output.should contain("hi")
  end

  it "shell 形态 hardline 拒绝：rm -rf . 不进入执行" do
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true,
        shell: {enabled: true, kind: "auto"}))
    result = tool.run(JSON.parse({"command" => "rm -rf .", "shell" => true}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    result.ok?.should be_false
    (result.error || "").should contain("denied")
  end

  it "shell 形态放行相对目标：rm -rf ./build 不触发 hardline（与 rm -rf . 对照）" do
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true,
        shell: {enabled: true, kind: "auto"}))
    result = tool.run(JSON.parse({"command" => "rm -rf ./build", "shell" => true}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    # Windows 的 auto 落 cmd.exe，`rm` 不存在 → 非零退出，但规则闸不得判它 dangerous。
    (result.error || "").should_not contain("hardline")
    (result.error || "").should_not contain("denied")
  end

  it "白名单外命令拒绝，白名单内放行" do
    command, argv = Sebas::Tools::CommandE2ESupport.echo
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true,
        allowed_commands: [File.basename(command)]))
    denied = tool.run(JSON.parse({"command" => "definitely-not-in-allowlist"}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    denied.ok?.should be_false
    (denied.error || "").should contain("not allowed")

    allowed = tool.run(JSON.parse({"command" => command, "args" => argv}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    allowed.ok?.should be_true
    allowed.output.should contain("exit_code: 0")
  end

  it "超时返回 timed_out 标记" do
    payload = {% if flag?(:windows) %}
                {"command" => "ping", "args" => ["-n", "10", "127.0.0.1"], "timeout_ms" => 300}
              {% else %}
                {"command" => "/bin/sleep", "args" => ["10"], "timeout_ms" => 300}
              {% end %}
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true))
    result = tool.run(JSON.parse(payload.to_json), Sebas::Tools::CommandE2ESupport.ctx)
    result.ok?.should be_true
    result.output.should contain("timed_out")
  end

  it "并发超限立即拒绝：第二个调用拿不到槽位，返回 command_busy" do
    tool = Sebas::Tools::CommandE2ESupport.tool(
      Sebas::Tools::CommandE2ESupport.config(enabled: true, max_concurrent: 1,
        shell: {enabled: true, kind: "auto"}))
    marker = File.join(Sebas::Tools::CommandE2ESupport.workspace, "started")
    File.delete?(marker)
    script = {% if flag?(:windows) %}
               "echo x > started && ping -n 4 127.0.0.1 >NUL"
             {% else %}
               "echo x > started && sleep 3"
             {% end %}
    done = Channel(Exception?).new
    spawn do
      tool.run(JSON.parse({"command" => script, "shell" => true}.to_json),
        Sebas::Tools::CommandE2ESupport.ctx)
      done.send nil
    rescue error
      done.send error
    end
    deadline = Time.monotonic + 10.seconds
    until File.exists?(marker)
      raise "first command did not start" if Time.monotonic > deadline
      sleep 20.milliseconds
    end
    result = tool.run(JSON.parse({"command" => "echo second", "shell" => true}.to_json),
      Sebas::Tools::CommandE2ESupport.ctx)
    (result.error || "").should contain("command_busy")
    done.receive.should be_nil
  end
end
