require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 提升命令与白名单（M8.6-WP3 #655，A4/A5）：
# - 空白名单 = /approve /deny 全拒（fail-closed），显式 not authorized 且不改审批状态；
# - 命中白名单时 by 记渠道身份，三类拒绝原因（未知/已决/过期）可辨；
# - commands.enabled=false 时命令回到普通聊天文本。
def cmd_approval_config(allow_from : Array(String), enabled : Bool = true) : ::Sebas::Platform::Config::Config
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "  commands:",
    "    enabled: #{enabled}",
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
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def cmd_approval_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                         smtp : FakeSmtpServer) : ::Sebas::Platform::CLI::Gateway
  provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway.run
  gateway
end

def cmd_approval_request(gateway : ::Sebas::Platform::CLI::Gateway, run_id : String,
                         timeout_seconds : Int32 = 30) : Channel(::Sebas::Orchestration::Approvals::Decision)
  channel = Channel(::Sebas::Orchestration::Approvals::Decision).new(1)
  spawn do
    decision = gateway.approvals.request("command.exec", "echo hi", run_id, false, "manual",
      timeout_seconds: timeout_seconds)
    # 收尾时调用方可能已关闭通道（spec 主动收殓），发送失败不影响断言
    begin
      channel.send(decision)
    rescue Channel::ClosedError
    end
  end
  wait_for(10.seconds) { gateway.approvals.pending_requests.any? { |req| req.run_id == run_id } }.should be_true
  channel
end

def cmd_approval_id(gateway : ::Sebas::Platform::CLI::Gateway, run_id : String) : String
  gateway.approvals.pending_requests.find! { |req| req.run_id == run_id }.id
end

module Sebas
  describe "提升命令与白名单（M8.6-WP3 #655）" do
    it "空白名单下 /approve /deny 回 not authorized 且审批仍 pending" do
      dir = gateway_tmp_dir("cmd-approval-noauth")
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = cmd_approval_gateway(cmd_approval_config([] of String), dir, smtp)
      cmd_approval_request(gateway, "run-noauth")
      id = cmd_approval_id(gateway, "run-noauth")

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-noauth-approve", "email", "test-acc", "zoe@example.com", "/approve #{id}"))
      denied = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("not authorized")) }
      denied.should be_true
      gateway.approvals.pending_requests.any? { |req| req.id == id }.should be_true

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-noauth-deny", "email", "test-acc", "zoe@example.com", "/deny #{id}"))
      wait_for(10.seconds) { smtp.mails.count(&.[:payload].includes?("not authorized")) >= 2 }.should be_true
      gateway.approvals.pending_requests.any? { |req| req.id == id }.should be_true

      gateway.shutdown
      smtp.close
    end

    it "白名单内 /approve 生效，by 记渠道身份；/deny 同理" do
      dir = gateway_tmp_dir("cmd-approval-authorized")
      smtp = FakeSmtpServer.new
      smtp.serve
      config = cmd_approval_config(["email:test-acc:zoe@example.com"])
      gateway = cmd_approval_gateway(config, dir, smtp)

      approve_decision = cmd_approval_request(gateway, "run-approve")
      approve_id = cmd_approval_id(gateway, "run-approve")
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-authorized-approve", "email", "test-acc", "zoe@example.com", "/approve #{approve_id}"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("approved #{approve_id}")) }.should be_true
      select
      when decision = approve_decision.receive
        decision.approved.should be_true
        decision.reason.should contain("approved by email:test-acc:zoe@example.com")
      when timeout(10.seconds)
        fail "approve decision did not return"
      end

      deny_decision = cmd_approval_request(gateway, "run-deny")
      deny_id = cmd_approval_id(gateway, "run-deny")
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-authorized-deny", "email", "test-acc", "zoe@example.com", "/deny #{deny_id}"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("denied #{deny_id}")) }.should be_true
      select
      when decision = deny_decision.receive
        decision.approved.should be_false
        decision.reason.should contain("denied by email:test-acc:zoe@example.com")
      when timeout(10.seconds)
        fail "deny decision did not return"
      end

      gateway.shutdown
      smtp.close
    end

    it "未知 id、已决 id、过期 id 三类拒绝原因可辨" do
      dir = gateway_tmp_dir("cmd-approval-reasons")
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = cmd_approval_gateway(cmd_approval_config(["email:test-acc:zoe@example.com"]), dir, smtp)

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-unknown-id", "email", "test-acc", "zoe@example.com", "/approve nope"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("unknown approval id: nope")) }.should be_true

      decided = cmd_approval_request(gateway, "run-decided")
      decided_id = cmd_approval_id(gateway, "run-decided")
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-decide-1", "email", "test-acc", "zoe@example.com", "/approve #{decided_id}"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("approved #{decided_id}")) }.should be_true
      decided.close

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-decide-2", "email", "test-acc", "zoe@example.com", "/approve #{decided_id}"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("already decided: #{decided_id}")) }.should be_true

      # 过期：1 秒超时后请求侧写 timeout deny memo，/approve 按过期解释
      expired = cmd_approval_request(gateway, "run-expired", timeout_seconds: 1)
      expired_id = cmd_approval_id(gateway, "run-expired")
      select
      when decision = expired.receive
        decision.approved.should be_false
      when timeout(10.seconds)
        fail "expired request did not time out"
      end
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-expired", "email", "test-acc", "zoe@example.com", "/approve #{expired_id}"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("expired: #{expired_id}")) }.should be_true

      gateway.shutdown
      smtp.close
    end

    it "commands.enabled=false 时 /stop 按普通聊天文本处理" do
      dir = gateway_tmp_dir("cmd-disabled")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["ok"])
      config = cmd_approval_config([] of String, enabled: false)
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:zoe@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cmd-disabled-stop", "email", "test-acc", "zoe@example.com", "/stop"))
      done = wait_for(20.seconds) { gateway.store.task_status?("turn:cmd-disabled-stop") == "done" }
      done.should be_true
      gateway.shutdown
      smtp.close

      provider.calls.should eq(1)
      gateway.store.transcripts(session).map(&.content).should contain("/stop")
    end

    it "非法 elevated_allow_from 条目加载期拒绝" do
      yaml = gw_random_port_yaml + "\n" + <<-YAML
        gateway:
          commands:
            elevated_allow_from: ["email:only-two", "email:acc:peer:extra"]
        YAML
      expect_raises(::Sebas::Platform::Config::ConfigError) do
        ::Sebas::Platform::Config::Loader.from_content(yaml)
      end
    end
  end
end
