require "spec"
require "file_utils"
require "../../../src/sebas"
require "../../support/gateway_spec_helper"
require "../../support/tui_screen_helper"

# `sebas tui` 接线（M6.5-WP7 #270）：CLI 按与 gateway 相同的路径上下文解析
# discovery，把终端交给 TUI::App。spec 用管道模拟终端，走真实 gateway + IPC，
# 覆盖「列表可见 → 发送 → agent 回复 → q 退出」的端到端链路。
class TuiCliProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls += 1
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

# data_dir 写进配置：cli 从配置推导 discovery 位置，spec 因此与生产同一条路径。
# 端口必须与 data_dir 合并进同一个 `gateway:` 键——分成两个顶层 `gateway:`
# 会被 YAML 后者整体覆盖，`port: 0` 丢失后退回默认 18791，撞上开发机常驻的
# gateway（Address already in use）。
def tui_cli_config_yaml(data_dir : Path) : String
  <<-YAML
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
      data_dir: #{data_dir.to_s.inspect}
    channels:
      tui:
        accounts:
          - id: local
    agents:
      main:
        model: fake/chat
    bindings:
      - { channel: tui, account: local, peer: operator, agent: main }
    YAML
end

# #571 零配置多 agent 配置：不声明 channels.tui、不写 bindings，只有 gateway 与 agents。
def tui_zero_config_yaml(data_dir : Path, ids : Array(String)) : String
  agents = ids.map { |id| "  #{id}:\n    model: fake/chat\n" }.join
  <<-YAML
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
      data_dir: #{data_dir.to_s.inspect}
    agents:
    #{agents}
    YAML
end

module Sebas
  describe "sebas tui 接线（M6.5-WP7 #270）" do
    it "连上运行中的 gateway：会话列表、发送、agent 回复、q 退出" do
      dir = gateway_tmp_dir("tui-cli")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_cli_config_yaml(dir))
      config = ::Sebas::Platform::Config::Loader.load(config_path, config_dir: dir)
      provider = TuiCliProvider.new("fake/chat", "CLI 回复")
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.run

      session = "agent:main:local:tui:operator"
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      ensure_reply = client.request("sessions.ensure", {
        "session_key" => ::JSON::Any.new(session),
      } of String => ::JSON::Any)
      reply = ensure_reply.should_not be_nil
      reply["ok"].as_bool.should be_true

      stdin_reader, stdin_writer = IO.pipe
      stdout = TuiScreenRecorder.new(columns: 100, rows: 30)
      exit_code = Channel(Int32).new(1)
      spawn do
        exit_code.send(::Sebas::Platform::CLI.run_tui(["--config", config_path.to_s], stdin_reader, stdout))
      end

      # 无头后端是差量渲染：断言必须基于回放出来的屏面，而不是字节流拼接
      # 左栏自 #430 起是 Agent 列表，会话键在主区标题与对话流里
      wait_for(15.seconds) { stdout.current.includes?("Agents") }.should be_true
      stdout.current.should contain(session)
      stdout.current.should contain("> ")

      stdin_writer.print("你好 CLI\r")
      stdin_writer.flush
      wait_for(15.seconds) { stdout.seen?("[agent] CLI 回复") }.should be_true
      output = stdout.current
      output.should contain("[user] 你好 CLI")
      output.should contain("[agent] CLI 回复")
      provider.calls.should eq(1)

      stdin_writer.print("q")
      stdin_writer.flush
      select
      when code = exit_code.receive
        code.should eq(0)
      when timeout(15.seconds)
        fail "TUI 未在 q 之后退出"
      end
      gateway.store.transcripts(session).map(&.role).should contain("agent")
      gateway.shutdown
    end

    it "gateway 未启动时明确报错而不是等一个不存在的 socket" do
      dir = gateway_tmp_dir("tui-cli-missing")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_cli_config_yaml(dir))
      log = Sebas.capture_cli_log do
        ::Sebas::Platform::CLI.run(["tui", "--config", config_path.to_s]).should eq(1)
      end
      log.should contain("gateway discovery not found")
      log.should contain("start `sebas gateway` first")
    end

    it "config 缺值时报 requires a value" do
      log = Sebas.capture_cli_log do
        ::Sebas::Platform::CLI.run(["tui", "--config"]).should eq(1)
      end
      log.should contain("option --config requires a value")
    end

    # discovery 文件存在 ≠ gateway 可达：gateway 被强杀后文件残留，此时必须降级成
    # 可操作提示，而不是把 Crystal 堆栈抛给用户。
    it "残留 discovery 指向已停端口时报 gateway not reachable" do
      dir = gateway_tmp_dir("tui-cli-stale")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_cli_config_yaml(dir))
      ipc_dir = dir / "ipc"
      Dir.mkdir_p(ipc_dir)
      File.write(ipc_dir / "discovery.json", {
        protocol:  "sebas.ipc",
        version:   1,
        transport: "tcp",
        host:      "127.0.0.1",
        port:      65_534,
        token:     "stale",
      }.to_json)

      log = Sebas.capture_cli_log do
        ::Sebas::Platform::CLI.run(["tui", "--config", config_path.to_s]).should eq(1)
      end
      log.should contain("gateway not reachable")
      log.should contain("start `sebas gateway` first")
    end

    it "discovery 缺字段时同样降级为可操作提示" do
      dir = gateway_tmp_dir("tui-cli-broken")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_cli_config_yaml(dir))
      ipc_dir = dir / "ipc"
      Dir.mkdir_p(ipc_dir)
      File.write(ipc_dir / "discovery.json", %({"host": "127.0.0.1", "port": 1}))

      log = Sebas.capture_cli_log do
        ::Sebas::Platform::CLI.run(["tui", "--config", config_path.to_s]).should eq(1)
      end
      log.should contain("gateway not reachable")
    end
  end

  # M7.3-WP0 #571：零配置默认化。不写 channels.tui / bindings 也能打开并对话全部 agent。
  describe "TUI 零配置默认化（M7.3-WP0 #571）" do
    it "零配置多 agent：左栏预登记三条会话，可分别对话" do
      dir = gateway_tmp_dir("tui-cli-zero-multi")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_zero_config_yaml(dir, ["main", "ops", "zoe"]))
      config = ::Sebas::Platform::Config::Loader.load(config_path, config_dir: dir)
      provider = TuiCliProvider.new("fake/chat", "multi reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.run

      stdin_reader, stdin_writer = IO.pipe
      stdout = TuiScreenRecorder.new(columns: 100, rows: 30)
      exit_code = Channel(Int32).new(1)
      spawn do
        exit_code.send(::Sebas::Platform::CLI.run_tui(["--config", config_path.to_s], stdin_reader, stdout))
      end

      # 左栏自 #430 起按 Agent 列（不再平铺 Session），三个 agent 都要在列表里
      wait_for(15.seconds) { stdout.current.includes?("Agents") }.should be_true
      wait_for(15.seconds) { stdout.current.includes?("zoe") }.should be_true
      panel = stdout.current
      ["main", "ops", "zoe"].each { |name| panel.should contain(name) }

      stdin_writer.print("q")
      stdin_writer.flush
      select
      when code = exit_code.receive
        code.should eq(0)
      when timeout(15.seconds)
        fail "TUI 未在 q 之后退出"
      end

      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      listed = client.request("sessions.list", {"status" => ::JSON::Any.new("active")})
      keys = listed.try(&.["payload"]?).try(&.["sessions"]?).try(&.as_a?) || [] of ::JSON::Any
      client.close
      gateway.shutdown
      keys.map(&.as_s).should contain "agent:ops:local:tui:operator"
      keys.map(&.as_s).should contain "agent:zoe:local:tui:operator"
    end

    it "无 main 且多 agent 时报错列候选与 --agent 用法，退出码 1" do
      dir = gateway_tmp_dir("tui-cli-zero-ambiguous")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_zero_config_yaml(dir, ["alpha", "beta"]))
      config = ::Sebas::Platform::Config::Loader.load(config_path, config_dir: dir)
      provider = TuiCliProvider.new("fake/chat", "never")
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.run

      log = Sebas.capture_cli_log do
        ::Sebas::Platform::CLI.run(["tui", "--config", config_path.to_s]).should eq(1)
      end
      log.should contain "alpha, beta"
      log.should contain "--agent"
      gateway.shutdown
    end

    it "--agent 限定只预登记该 agent 的会话" do
      dir = gateway_tmp_dir("tui-cli-zero-agent")
      config_path = dir / "config.yaml"
      File.write(config_path, tui_zero_config_yaml(dir, ["main", "ops"]))
      config = ::Sebas::Platform::Config::Loader.load(config_path, config_dir: dir)
      provider = TuiCliProvider.new("fake/chat", "ops reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.run

      stdin_reader, stdin_writer = IO.pipe
      stdout = TuiScreenRecorder.new(columns: 100, rows: 30)
      exit_code = Channel(Int32).new(1)
      spawn do
        exit_code.send(::Sebas::Platform::CLI.run_tui(["--config", config_path.to_s, "--agent", "ops"], stdin_reader, stdout))
      end

      # 只打开了 ops 的会话：主区标题是 ops 的五段键，且没有 main 的会话
      wait_for(15.seconds) { stdout.current.includes?("agent:ops:local:tui:operator") }.should be_true
      panel = stdout.current
      panel.should contain("agent:ops:local:tui:operator")
      panel.should_not contain("agent:main:local:tui:operator")

      stdin_writer.print("q")
      stdin_writer.flush
      select
      when code = exit_code.receive
        code.should eq(0)
      when timeout(15.seconds)
        fail "TUI 未在 q 之后退出"
      end
      gateway.shutdown
    end
  end
end
