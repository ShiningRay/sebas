require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 控制命令 e2e（M6.5-WP3 #266）：/stop 标记当前 turn 终态 stopped、/flush
# 封存当前发送者的 collecting 桶。脚本化 provider 让 turn 停在工具轮边界，
# 便于断言「停止标记在轮边界生效」而不是靠时序竞猜。
class ControlCommandProvider < ::Sebas::Providers::Provider
  @scripts : Array(String)
  @count = 0
  @delay_ms : Int32
  getter calls : Int32 = 0

  def initialize(model : String, scripts : Array(String), @delay_ms = 0)
    super(model)
    @scripts = scripts
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    sleep @delay_ms.milliseconds if @delay_ms > 0
    @calls += 1
    idx = @count
    @count += 1
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end

require "../../../src/channels/email/adapter"

def control_gateway_config(steer_enabled : Bool = true, batch_mode : String = "queue",
                           debounce_idle_ms : Int64 = 8000) : ::Sebas::Platform::Config::Config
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
        session:
          batch_mode: #{batch_mode}
          debounce: { idle_ms: #{debounce_idle_ms}, max_wait_ms: 60000 }
          steer:
            enabled: #{steer_enabled}
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

def control_email_gateway(dir : Path, provider : ::Sebas::Providers::Provider,
                          steer_enabled : Bool = true,
                          batch_mode : String = "queue",
                          debounce_idle_ms : Int64 = 8000) : {::Sebas::Platform::CLI::Gateway, ::FakeSmtpServer}
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway = ::Sebas::Platform::CLI::Gateway.new(
    control_gateway_config(steer_enabled, batch_mode, debounce_idle_ms), dir) do |_agent, _key|
    provider
  end
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  ))
  {gateway, smtp}
end

module Sebas
  describe "控制命令 /stop 与 /flush（M6.5-WP3 #266）" do
    it "/stop：活跃 turn 在轮边界停止，turn 任务落 stopped 终态" do
      dir = gateway_tmp_dir("stop-active")
      # 第一轮工具调用（拉长 400ms 留出 /stop 窗口），第二轮本应是终答；
      # 停止标记在工具轮边界生效 → 第二轮不再发起模型请求
      provider = ControlCommandProvider.new("fake/chat", [
        "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"st\", \"body\": \"r1\"}}\n```",
        "final after stop",
      ], delay_ms: 400)
      gateway, _smtp = control_email_gateway(dir, provider)
      session = "agent:main:test-acc:email:erin@example.com"
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-stop-1", "email", "test-acc", "erin@example.com", "run tool round"
      ))
      gateway.run
      lease_ready = wait_for(10.seconds) { !gateway.steer_registry.lease(session).nil? }
      lease_ready.should be_true

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-stop-2", "email", "test-acc", "erin@example.com", "/stop"
      ))
      stopped = wait_for(20.seconds) { gateway.store.task_status?("turn:evt-stop-1") == "stopped" }
      gateway.shutdown
      stopped.should be_true

      # turn 终态 stopped；模型只在第一轮被调用一次（停止在轮边界生效）
      provider.calls.should eq(1)
      gateway.store.task("turn:evt-stop-1").status.should eq("stopped")
      # 控制命令自身不占 turn；回执落进 transcript（email 与 TUI 同口径）
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:evt-stop-2") }
      gateway.store.transcripts(session).map(&.content).should contain("/stop")
      gateway.store.intent_status("evt-stop-2").should eq("done")
    end

    it "/stop：无活跃 turn 时只回执 no active turn，不创建 turn" do
      dir = gateway_tmp_dir("stop-idle")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      gateway, _smtp = control_email_gateway(dir, provider)
      session = "agent:main:test-acc:email:gina@example.com"
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-stop-idle", "email", "test-acc", "gina@example.com", "/stop"
      ))
      gateway.run
      done = wait_for(10.seconds) { gateway.store.intent_status("evt-stop-idle") == "done" }
      gateway.shutdown
      done.should be_true
      gateway.steer_registry.lease(session).should be_nil
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:evt-stop-idle") }
      gateway.store.transcripts(session).map(&.content).should contain("no active turn")
    end

    it "/flush：立即封存当前发送者的 collecting 桶（seal_reason=flush）；无桶时回执 no collecting batch" do
      dir = gateway_tmp_dir("flush-bucket")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      # idle_ms 拉到 8s：只有显式 /flush 能在断言窗口内封存，idle 扫描器来不及
      gateway, _smtp = control_email_gateway(dir, provider, batch_mode: "debounce",
        debounce_idle_ms: 8000_i64)
      session = "agent:main:test-acc:email:hank@example.com"
      gateway.run
      # 第一条普通消息经 debounce 进入 collecting 桶（未到 idle/max_wait，桶仍在聚合）
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-flush-1", "email", "test-acc", "hank@example.com", "first input"
      ))
      collecting = wait_for(10.seconds) { gateway.store.collecting_batches(session).size == 1 }
      collecting.should be_true
      batch_id = gateway.store.collecting_batches(session).first.batch_id

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-flush-2", "email", "test-acc", "hank@example.com", "/flush"
      ))
      sealed = wait_for(20.seconds) { gateway.store.collecting_batches(session).empty? }
      flushed = wait_for(20.seconds) { gateway.store.intent_status("evt-flush-2") == "done" }
      gateway.shutdown
      sealed.should be_true
      flushed.should be_true
      # /flush 自身不进批次：只有第一条输入形成了批次
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:evt-flush-2") }
      # 封存原因必须是 flush 而不是 idle——否则证明不了「/flush 立即 seal」
      row = gateway.store.session_batch(batch_id).should_not be_nil
      row.seal_reason.should eq("flush")
      gateway.store.transcripts(session).map(&.content).any?(&.starts_with?("sealed batch #{batch_id}")).should be_true

      # 再无 collecting 桶：回执 no collecting batch
      idle_dir = gateway_tmp_dir("flush-idle")
      idle_gateway, _idle_smtp = control_email_gateway(idle_dir,
        ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"]))
      idle_session = "agent:main:test-acc:email:iris@example.com"
      idle_gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-flush-idle", "email", "test-acc", "iris@example.com", "/flush"
      ))
      idle_gateway.run
      idle_done = wait_for(10.seconds) { idle_gateway.store.intent_status("evt-flush-idle") == "done" }
      idle_gateway.shutdown
      idle_done.should be_true
      idle_gateway.store.transcripts(idle_session).map(&.content).should contain("no collecting batch")
    end

    it "/stop：工具启动前标记生效——未启动的工具落 cancelled，不执行" do
      dir = gateway_tmp_dir("stop-tool-start")
      # 第一轮 provider 延迟 400ms 才返回工具调用；/stop 落在这段窗口里，
      # 工具启动前复查命中 → 工具不执行，只留一条 cancelled 结构化结果
      provider = ControlCommandProvider.new("fake/chat", [
        "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"st2\", \"body\": \"r1\"}}\n```",
        "never reached",
      ], delay_ms: 400)
      gateway, _smtp = control_email_gateway(dir, provider)
      session = "agent:main:test-acc:email:jane@example.com"
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-stop-tool-1", "email", "test-acc", "jane@example.com", "run tool round"
      ))
      gateway.run
      wait_for(10.seconds) { !gateway.steer_registry.lease(session).nil? }.should be_true

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-stop-tool-2", "email", "test-acc", "jane@example.com", "/stop"
      ))
      stopped = wait_for(20.seconds) { gateway.store.task_status?("turn:evt-stop-tool-1") == "stopped" }
      gateway.shutdown
      stopped.should be_true

      contents = gateway.store.transcripts(session).map(&.content)
      contents.any?(&.includes?("cancelled (turn stopped)")).should be_true
      # 工具确实没有执行（memory 未写入）
      gateway.store.memo_get("st2").should be_nil
      provider.calls.should eq(1)
    end

    it "/stop：归档会话上拒绝执行、立即回执并记审计（fail-closed）" do
      dir = gateway_tmp_dir("stop-archived")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      gateway, smtp = control_email_gateway(dir, provider)
      session = "agent:main:test-acc:email:kate@example.com"
      gateway.lifecycle_store.touch(session, "main", "user")
      gateway.lifecycle_store.archive(session).should be_true
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "evt-stop-archived", "email", "test-acc", "kate@example.com", "/stop"
      ))
      gateway.run
      failed = wait_for(10.seconds) { gateway.store.intent_status("evt-stop-archived") == "failed" }
      receipt = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("stop rejected: session is archived")) }
      gateway.shutdown
      failed.should be_true
      receipt.should be_true
      # 拒绝路径回执、不建 turn、不写 transcript
      gateway.store.transcripts(session).should be_empty
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:evt-stop-archived") }
    end
  end
end
