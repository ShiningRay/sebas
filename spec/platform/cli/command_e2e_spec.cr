require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/admin/tui/client"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# M8.6-WP5 #657：四条端到端用例与失败路径负例。
#
# 覆盖边界（未实测项）：本 suite 走真实 Gateway + IPC/bus + SQLite，但不装配 TUI
# 适配器与真实 IMAP 连接；TUI 用例通过 `tui.input` IPC 提交，email 用例直接把
# 已解析的入站正文投到 bus（引用剥离发生在命令判定，不在 MIME 解析）。
class CommandE2EProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @scripts : Array(String), @delay_ms : Int32 = 0)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    sleep @delay_ms.milliseconds if @delay_ms > 0
    idx = @calls
    @calls += 1
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end

def e2e_tui_yaml : String
  <<-YAML
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
    channels:
      tui:
        accounts:
          - id: local
    agents:
      main:
        model: fake/chat
        session:
          batch_mode: queue
    bindings:
      - { channel: tui, account: local, peer: a, agent: main }
    YAML
end

def e2e_email_yaml(allow_from : Array(String) = [] of String) : String
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "  commands:",
    "    enabled: true",
  ]
  if allow_from.empty?
    lines << "    elevated_allow_from: []"
  else
    lines << "    elevated_allow_from:"
    allow_from.each { |entry| lines << "      - \"#{entry}\"" }
  end
  lines += [
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        smtp: { port: 2525, tls: none }",
    "        credentials: { user: me@example.com, password: p }",
    "agents:",
    "  main:",
    "    model: fake/chat",
    "    session:",
    "      batch_mode: queue",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  lines.join('\n')
end

def e2e_tui_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(e2e_tui_yaml)
end

def e2e_email_config(allow_from : Array(String) = [] of String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(e2e_email_yaml(allow_from))
end

def e2e_email_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                      smtp : FakeSmtpServer,
                      provider : ::Sebas::Providers::Provider) : ::Sebas::Platform::CLI::Gateway
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway.run
  gateway
end

def e2e_tui_payload(id : String, session : String, content : String) : Hash(String, ::JSON::Any)
  {
    "client_submission_id" => ::JSON::Any.new(id),
    "session_key"          => ::JSON::Any.new(session),
    "peer"                 => ::JSON::Any.new("a"),
    "content"              => ::JSON::Any.new(content),
  }
end

# email 真实引用块：`>` 行 + `On ... wrote:` + `-- ` 签名（RFC 3676 风格）。
# 签名行末尾的空格是契约的一部分（strip 精确匹配 `-- `），用数组拼接避免行尾空白。
E2E_EMAIL_QUOTED_STOP = [
  "请看下面这段引用，原样保留。",
  "",
  "On 2026-12-11 10:00, Alice <alice@example.com> wrote:",
  "> /stop",
  "> 这是被引用的历史内容",
  "",
  "-- ",
  "Bob",
].join('\n')

module Sebas
  describe "对话层命令 e2e（M8.6-WP5 #657）" do
    it "TUI 活跃 turn 中间的 /stop 在轮边界生效，turn 落 stopped 而非排到 turn 结束后" do
      dir = gateway_tmp_dir("cmd-e2e-tui-stop")
      provider = CommandE2EProvider.new("fake/chat", [
        "round one\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"e2e\", \"body\": \"r1\"}}\n```",
        "never reached",
      ], delay_ms: 800)
      gateway = ::Sebas::Platform::CLI::Gateway.new(e2e_tui_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:a"

      client.request("tui.input", e2e_tui_payload("busy", session, "start a tool round"))
      wait_for(10.seconds) { !gateway.steer_registry.lease(session).nil? }.should be_true

      response = client.request("tui.input", e2e_tui_payload("stop", session, "/stop")).should_not be_nil
      response["ok"].as_bool.should be_true
      stopped = wait_for(20.seconds) { gateway.store.task_status?("turn:tui:a:busy") == "stopped" }
      handled = wait_for(10.seconds) { gateway.store.tui_submission("tui:a:stop").try(&.status) == "handled" }
      client.close
      gateway.shutdown

      stopped.should be_true
      handled.should be_true
      # 停止标记在边界生效：模型只被调一次，命令自身不占 turn、不进调度面
      provider.calls.should eq(1)
      gateway.store.session_input?("tui:stop").should be_false
      gateway.store.transcripts(session).map(&.content).should contain("stop requested for turn turn:tui:a:busy")
    end

    it "email 真实引用块中的 /stop 不触发命令，原文照常送模型并写 transcript" do
      dir = gateway_tmp_dir("cmd-e2e-email-quote")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = CommandE2EProvider.new("fake/chat", ["quoted body handled"])
      gateway = e2e_email_gateway(e2e_email_config, dir, smtp, provider)
      session = "agent:main:test-acc:email:zoe@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "e2e-quoted", "email", "test-acc", "zoe@example.com", E2E_EMAIL_QUOTED_STOP))
      done = wait_for(20.seconds) { gateway.store.task_status?("turn:e2e-quoted") == "done" }
      gateway.shutdown
      smtp.close

      done.should be_true
      provider.calls.should eq(1)
      # 引用块原样进 transcript（剥离只影响判定，不改正文）
      texts = gateway.store.transcripts(session).map(&.content)
      texts.any?(&.includes?("请看下面这段引用")).should be_true
      texts.any?(&.includes?("> /stop")).should be_true
      texts.any?(&.includes?("stop requested")).should be_false
      texts.any?(&.includes?("no active turn")).should be_false
    end

    it "未授权 /approve 拒绝且审批保持 pending；白名单命中后同一命令才生效" do
      # 负例：空白名单 → not authorized，无审批副作用
      dir = gateway_tmp_dir("cmd-e2e-approve-denied")
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = e2e_email_gateway(e2e_email_config, dir, smtp,
        ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"]))
      # 后台发起审批（该请求必须保持 pending 直到超时）
      spawn do
        gateway.approvals.request("command.exec", "echo hi", "e2e-run-denied", false, "manual",
          timeout_seconds: 30)
      end
      wait_for(10.seconds) { gateway.approvals.pending_requests.any?(&.run_id.==("e2e-run-denied")) }.should be_true
      denied_id = gateway.approvals.pending_requests.find! { |req| req.run_id == "e2e-run-denied" }.id

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "e2e-approve-denied", "email", "test-acc", "zoe@example.com", "/approve #{denied_id}"))
      receipt = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("not authorized")) }
      memo = gateway.store.memo_get("decision:#{denied_id}")
      pending = gateway.approvals.pending_requests.any? { |req| req.id == denied_id }
      gateway.shutdown
      smtp.close

      receipt.should be_true
      memo.should be_nil
      pending.should be_true

      # 正例（失败路径负例的对照）：白名单命中 → approve 生效，by 记渠道身份
      dir2 = gateway_tmp_dir("cmd-e2e-approve-granted")
      smtp2 = FakeSmtpServer.new
      smtp2.serve
      allow = ["email:test-acc:zoe@example.com"]
      gateway2 = e2e_email_gateway(e2e_email_config(allow), dir2, smtp2,
        ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"]))
      granted_ch = Channel(::Sebas::Orchestration::Approvals::Decision).new(1)
      spawn do
        decision = gateway2.approvals.request("command.exec", "echo hi", "e2e-run-granted", false, "manual",
          timeout_seconds: 30)
        begin
          granted_ch.send(decision)
        rescue Channel::ClosedError
        end
      end
      wait_for(10.seconds) { gateway2.approvals.pending_requests.any?(&.run_id.==("e2e-run-granted")) }.should be_true
      granted_id = gateway2.approvals.pending_requests.find! { |req| req.run_id == "e2e-run-granted" }.id

      gateway2.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "e2e-approve-granted", "email", "test-acc", "zoe@example.com", "/approve #{granted_id}"))
      approved_receipt = wait_for(10.seconds) { smtp2.mails.any?(&.[:payload].includes?("approved #{granted_id}")) }
      gateway2.shutdown
      smtp2.close

      approved_receipt.should be_true
      select
      when decision = granted_ch.receive
        decision.approved.should be_true
        decision.reason.should contain("approved by email:test-acc:zoe@example.com")
      when timeout(30.seconds)
        fail "granted approval decision did not return"
      end
    end

    it "未知命令回执且不写 transcript、不进批次、不送 LLM；/etc/hosts 照常聊天" do
      dir = gateway_tmp_dir("cmd-e2e-unknown")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = CommandE2EProvider.new("fake/chat", ["chat ok"])
      gateway = e2e_email_gateway(e2e_email_config, dir, smtp, provider)
      session = "agent:main:test-acc:email:kate@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "e2e-unknown", "email", "test-acc", "kate@example.com", "/bogus"))
      receipt = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("unknown command: /bogus（可用 /help 查看）")) }

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "e2e-path", "email", "test-acc", "kate@example.com", "/etc/hosts"))
      chat_done = wait_for(20.seconds) { gateway.store.task_status?("turn:e2e-path") == "done" }
      gateway.shutdown
      smtp.close

      receipt.should be_true
      chat_done.should be_true
      # 未知命令：不写 transcript、不建 turn、不占调度面；只有 /etc/hosts 进了会话
      texts = gateway.store.transcripts(session).map(&.content)
      texts.should_not contain("/bogus")
      texts.should contain("/etc/hosts")
      expect_raises(DB::NoResultsError) { gateway.store.task("turn:e2e-unknown") }
      gateway.store.session_input?("e2e-unknown").should be_false
      provider.calls.should eq(1)
    end

    it "TUI 提交记录缺失或损坏时不误触发命令（fail-closed）" do
      dir = gateway_tmp_dir("cmd-e2e-tui-corrupt")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(e2e_tui_config, dir) { |_agent, _key| provider }
      gateway.run
      session = "agent:main:local:tui:a"

      # 缺失：无提交记录直接投 bus → 丢弃，不执行命令
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "e2e-no-record", "tui", "local", "a", "/stop"))
      # 损坏：session_key 不合规 → recovery_required 终态，不重放
      gateway.store.create_tui_submission("a", "corrupt", "garbage-session", "/stop", "tui:a:corrupt")
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "tui:a:corrupt", "tui", "local", "a", "/stop"))
      recovery = wait_for(10.seconds) { gateway.store.tui_submission("tui:a:corrupt").try(&.status) == "recovery_required" }
      gateway.shutdown

      recovery.should be_true
      gateway.steer_registry.lease(session).should be_nil
      gateway.store.tui_submission("tui:a:no-record").should be_nil
      texts = gateway.store.transcripts(session).map(&.content)
      texts.any?(&.includes?("stop requested")).should be_false
      provider.calls.should eq(0)
    end
  end
end
