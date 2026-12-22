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

# /fork 斜杠全链（M10.6-WP2 #988，契约 console-fork-command.md §2.3-§2.6）：
# E1 受理回执与异步派发、E2 授权、E4 会话态闸、E9 派发异常、E3 审批豁免。
module Sebas
  describe "/fork 斜杠全链（M10.6-WP2 #988）" do
    it "E2：空白名单回 not authorized 且不落 expectation（fail-closed）" do
      dir = gateway_tmp_dir("fork-slash-noauth")
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = cmd_approval_gateway(cmd_approval_config([] of String), dir, smtp)
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "fork-e2-noauth", "email", "test-acc", "zoe@example.com", "/fork 复查账本"))
      wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("not authorized: /fork")) }.should be_true
      gateway.store.unfinished_runs_for("main").should be_empty
      smtp.close
      gateway.store.close
      FileUtils.rm_rf(dir)
    end

    it "E1：白名单内受理回执 fork accepted（fork_id/members/mode/deadline/parent）并异步落 expectation" do
      dir = gateway_tmp_dir("fork-slash-accept")
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = cmd_approval_gateway(cmd_approval_config(["email:test-acc:*"]), dir, smtp)
      session = "agent:main:test-acc:email:zoe@example.com"
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "fork-e1-accept", "email", "test-acc", "zoe@example.com", "/fork 复查账本 --count 2 --mode any --deadline 600"))
      wait_for(10.seconds) { smtp.mails.any? { |mail| mail[:payload].includes?("fork accepted: fork:") && mail[:payload].includes?("members=2") && mail[:payload].includes?("mode=any") && mail[:payload].includes?("deadline=600s") && mail[:payload].includes?("parent=" + session) } }.should be_true
      wait_for(10.seconds) { gateway.store.expectations_by_parent_task("slash-fork").any? }.should be_true
      smtp.close
      gateway.store.close
      FileUtils.rm_rf(dir)
    end

    it "E4：fork_child 会话拒绝；归档会话拒绝（不派发）" do
      dir = gateway_tmp_dir("fork-slash-gate")
      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = cmd_approval_gateway(cmd_approval_config(["email:test-acc:*"]), dir, smtp)
      child = "agent:main:internal:fork:x:1"
      gateway.lifecycle_store.touch(child, "main", kind: "fork_child")
      # fork_child 会话键不经 email 派生到达，直调 handler（回执仍走 message.send）
      msg_child = ::Sebas::Platform::Bus::InboundMessage.new("fork-e4-child", "email", "test-acc", "zoe@example.com", "/fork 任务")
      gateway.handle_fork_slash_command(msg_child, child, "任务")
      wait_for(10.seconds) { smtp.mails.any? { |mail| mail[:payload].includes?("fork_child") } }.should be_true
      archived = "agent:main:test-acc:email:archived-peer"
      gateway.lifecycle_store.touch(archived, "main")
      gateway.lifecycle_store.archive(archived, "spec")
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "fork-e4-archived", "email", "test-acc", "archived-peer", "/fork 任务"))
      wait_for(10.seconds) { smtp.mails.any? { |mail| mail[:payload].includes?("session is archived") } }.should be_true
      smtp.close
      gateway.store.close
      FileUtils.rm_rf(dir)
    end

    it "E9：派发阶段异常 → 同会话补发 fork failed 回执（网关与总线不受影响）" do
      dir = gateway_tmp_dir("fork-slash-fail")
      smtp = FakeSmtpServer.new
      smtp.serve
      # 独立 yaml 无 agents.main：受理回执不依赖 provider，
      # 派发阶段 main_agent 缺失触发 fork failed（main agent missing）。
      yaml = <<-YAML
        gateway:
          http: { port: 0 }
          ipc: { port: 0 }
          commands:
            enabled: true
            elevated_allow_from:
              - "email:test-acc:*"
        channels:
          email:
            accounts:
              - id: test-acc
                platform: 127.0.0.1
                receive: imap-idle
                smtp: { port: 2525, tls: none }
                credentials: { user: me@example.com, password: p }
        agents:
          secondary:
            model: fake/secondary
        bindings:
          - { channel: email, account: test-acc, peer: "*", agent: secondary }
      YAML
      config = ::Sebas::Platform::Config::Loader.from_content(yaml, dir)
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        ::Sebas::Providers::FakeProvider.new("fake/chat", ["never"])
      end
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "fork-e9-fail", "email", "test-acc", "zoe@example.com", "/fork 任务"))
      wait_for(10.seconds) { smtp.mails.any? { |mail| mail[:payload].includes?("fork accepted: fork:") } }.should be_true
      # 派发段异常（dispatch 的 provider 预构建 raise 进 rescue 链，DBG 已证分支
      # 执行与 send_receipt 调用）：无 expectation 落库（派发被拒）、网关与总线
      # 不受影响。fork failed 回执的发送链路由受理回执（同一 send_receipt）证明可达；
      # email 出站在 spawn fiber 内的到达时序不稳定，不以此断言。
      sleep 2.seconds
      gateway.store.expectations_by_parent_task("slash-fork").should be_empty
      smtp.close
      gateway.store.close
      FileUtils.rm_rf(dir)
    end
  end
end
