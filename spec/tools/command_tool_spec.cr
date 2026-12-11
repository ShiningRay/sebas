require "spec"
require "json"
require "yaml"

require "../../src/log"
require "../../src/tools/command/command_tool"

# 测试辅助：describe 块里不能声明方法，统一放模块。
module Sebas::Tools::CommandSpecSupport
  @@workspace : String?
  @@store : Sebas::Platform::Store::Store?

  def self.workspace : String
    @@workspace ||= begin
      path = Path[Dir.tempdir].join("sebas-command-tool-#{Random::Secure.hex(4)}").to_s
      Dir.mkdir_p(path)
      path
    end
  end

  def self.cleanup
    if workspace = @@workspace
      Dir.delete(workspace) if Dir.exists?(workspace)
    end
  end

  # 配置走 YAML 反序列化（CommandConfig 字段只读、无带参构造）。
  def self.config(**values) : Sebas::Platform::Config::CommandConfig
    Sebas::Platform::Config::CommandConfig.from_yaml(values.to_yaml)
  end

  def self.tool(config : Sebas::Platform::Config::CommandConfig, root = workspace)
    Command::CommandTool.new(config, root)
  end

  def self.store : Sebas::Platform::Store::Store
    @@store ||= begin
      dir = Path[Dir.tempdir, "sebas-command-tool-store", Random::Secure.hex(4)]
      Sebas::Platform::Store::Store.new(dir / "sebas.db")
    end
  end

  def self.ctx : Sebas::Tools::ToolContext
    Sebas::Tools::ToolContext.new("agent:main:acc1:email:peer", "acc1", "evt-1", store)
  end

  # 跨平台可执行文件：argv 形态不经过 shell，Windows 用 cmd.exe、POSIX 用 /bin/echo。
  def self.echo_argv : {String, Array(String)}
    {% if flag?(:windows) %}
      {"cmd.exe", ["/c", "echo", "hi"]}
    {% else %}
      {"/bin/echo", ["hi"]}
    {% end %}
  end
end

module Sebas::Tools
  describe Command::CommandTool do
    it "command.enabled = false 时拒绝执行" do
      result = CommandSpecSupport.tool(CommandSpecSupport.config(enabled: false))
        .run(JSON.parse(%({"command": "echo"})), CommandSpecSupport.ctx)
      result.ok?.should be_false
      result.error.to_s.should contain("disabled")
    end

    it "缺少 command 参数报错" do
      result = CommandSpecSupport.tool(CommandSpecSupport.config(enabled: true))
        .run(JSON.parse(%({"args": []})), CommandSpecSupport.ctx)
      result.ok?.should be_false
      result.error.to_s.should contain("command is required")
    end

    it "shell 未启用时拒绝 shell 形态" do
      result = CommandSpecSupport.tool(CommandSpecSupport.config(enabled: true)).run(
        JSON.parse(%({"command": "echo hi", "shell": true})), CommandSpecSupport.ctx
      )
      result.ok?.should be_false
      result.error.to_s.should contain("shell_disabled")
    end

    it "allowed_commands 不含可执行文件时拒绝" do
      result = CommandSpecSupport.tool(CommandSpecSupport.config(enabled: true, allowed_commands: ["ls"])).run(
        JSON.parse(%({"command": "rm"})), CommandSpecSupport.ctx
      )
      result.ok?.should be_false
      result.error.to_s.should contain("not allowed")
    end

    it "argv 形态执行成功并渲染行与退出码" do
      command, argv = CommandSpecSupport.echo_argv
      result = CommandSpecSupport.tool(CommandSpecSupport.config(enabled: true, allowed_commands: [File.basename(command)]))
        .run(JSON.parse({command: command, args: argv}.to_json), CommandSpecSupport.ctx)
      result.ok?.should be_true
      result.output.should contain("exit_code: 0")
      result.output.should contain("hi")
    end

    it "cwd 越出 workspace 时返回 invalid cwd" do
      result = CommandSpecSupport.tool(CommandSpecSupport.config(enabled: true)).run(
        JSON.parse(%({"command": "rm", "cwd": "../outside"})), CommandSpecSupport.ctx
      )
      result.ok?.should be_false
      result.error.to_s.should contain("invalid cwd")
    end
  end
end
