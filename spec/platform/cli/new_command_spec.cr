require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# /new 命令 e2e（M8.6-WP4 #656）：封段+摘要+新开段；活跃 turn / fork / 归档
# 拒绝；email 引用剥离；collecting 桶先隐式 /flush 再封段。
def new_cmd_email_config(batch_mode : String) : ::Sebas::Platform::Config::Config
  session_lines = if batch_mode == "debounce"
                    ["      batch_mode: debounce", "      debounce: { idle_ms: 8000, max_wait_ms: 60000 }"]
                  else
                    ["      batch_mode: queue"]
                  end
  lines = [
    gw_random_port_yaml,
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
  ] + session_lines + [
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

# 慢 provider：给活跃 turn 窗口，便于断言 /new 拒绝路径。
class NewCmdSlowProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @scripts : Array(String), @delay_ms : Int32 = 600)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    sleep @delay_ms.milliseconds
    idx = @calls
    @calls += 1
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end

module Sebas
  describe "/new 命令（M8.6-WP4 #656）" do
    it "封存当前段（摘要落段行）并以新段承接后续原文" do
      dir = gateway_tmp_dir("new-seal")
      smtp = FakeSmtpServer.new
      smtp.serve
      # turn 请求走流式（usage 校准出口装配）；压缩请求仍走 complete
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["topic summary"])
      provider.stream_script = [["hello reply"], ["next reply"]]
      gateway = ::Sebas::Platform::CLI::Gateway.new(new_cmd_email_config("queue"), dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:zoe@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-1", "email", "test-acc", "zoe@example.com", "/new"))
      sent = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("new: no open topic segment")) }
      sent.should be_true

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-2", "email", "test-acc", "zoe@example.com", "hello"))
      done = wait_for(20.seconds) { gateway.store.task_status?("turn:new-2") == "done" }
      done.should be_true
      gateway.store.open_topic_segment(session).should_not be_nil

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-3", "email", "test-acc", "zoe@example.com", "/new"))
      sealed_mail = wait_for(20.seconds) { smtp.mails.any?(&.[:payload].includes?("sealed segment ")) }
      sealed_mail.should be_true
      # 封口后无新原文 → dormant（无 open 段）；新原文到达才开新段
      gateway.store.open_topic_segment(session).should be_nil
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-4", "email", "test-acc", "zoe@example.com", "next topic"))
      done2 = wait_for(20.seconds) { gateway.store.task_status?("turn:new-4") == "done" }
      gateway.shutdown
      smtp.close

      done2.should be_true
      seg = gateway.store.sealed_topic_segments(session, 1).first
      seg.summary_text.should eq("topic summary")
      seg.summary_tokens.should_not be_nil
      # 摘要只落段行，不写转写
      gateway.store.transcripts(session).map(&.content).should_not contain("topic summary")
      # 新 open 段从封口锚点之后开始，不重复封口内容
      open = gateway.store.open_topic_segment(session).should_not be_nil
      open.first_transcript_id.should eq(seg.last_transcript_id + 1)
    end

    it "email 引用块中的命令不触发，正文原样入会话" do
      dir = gateway_tmp_dir("new-quote")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["plain reply"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(new_cmd_email_config("queue"), dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:kate@example.com"
      body = "Thanks for the update\n> /stop\nOn Mon, Jan 1, Ann <ann@example.com> wrote:\n/stop"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-quote-1", "email", "test-acc", "kate@example.com", body))
      done = wait_for(20.seconds) { gateway.store.task_status?("turn:new-quote-1") == "done" }
      gateway.shutdown
      smtp.close

      done.should be_true
      provider.calls.should eq(1)
      transcripts = gateway.store.transcripts(session).map(&.content)
      transcripts.should contain(body)
      transcripts.should_not contain("stop requested")
    end

    it "活跃 turn 中 /new 被拒，不封段" do
      dir = gateway_tmp_dir("new-active")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = NewCmdSlowProvider.new("fake/chat", ["slow reply"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(new_cmd_email_config("queue"), dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:leo@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-active-1", "email", "test-acc", "leo@example.com", "run"))
      lease = wait_for(10.seconds) { !gateway.steer_registry.lease(session).nil? }
      lease.should be_true

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-active-2", "email", "test-acc", "leo@example.com", "/new"))
      rejected = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("new rejected: turn in flight")) }
      done = wait_for(20.seconds) { gateway.store.task_status?("turn:new-active-1") == "done" }
      gateway.shutdown
      smtp.close

      rejected.should be_true
      done.should be_true
      gateway.store.sealed_topic_segments(session, 1).should be_empty
    end

    it "collecting 桶先隐式 /flush 再封段，桶不跨段" do
      dir = gateway_tmp_dir("new-flush")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["r1", "topic summary"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(new_cmd_email_config("debounce"), dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:mia@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-flush-1", "email", "test-acc", "mia@example.com", "first input"))
      collecting = wait_for(10.seconds) { gateway.store.collecting_batches(session).size == 1 }
      collecting.should be_true
      batch_id = gateway.store.collecting_batches(session).first.batch_id

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-flush-2", "email", "test-acc", "mia@example.com", "/new"))
      sealed_mail = wait_for(20.seconds) { smtp.mails.any?(&.[:payload].includes?("sealed segment ")) }
      sealed_mail.should be_true
      gateway.shutdown
      smtp.close

      # 桶已被 /new 隐式封存（collecting 清空且原因=flush，不是命令自己成批）
      gateway.store.collecting_batches(session).should be_empty
      gateway.store.session_batch(batch_id).try(&.seal_reason).should eq("flush")
      gateway.store.sealed_topic_segments(session, 1).size.should eq(1)
    end

    it "归档与 fork 会话拒绝 /new，不产生封段" do
      dir = gateway_tmp_dir("new-archived-fork")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["hi"])
      gateway = ::Sebas::Platform::CLI::Gateway.new(new_cmd_email_config("queue"), dir) { |_agent, _key| provider }
      gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
        gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
      gateway.run
      session = "agent:main:test-acc:email:ann@example.com"

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-arch-1", "email", "test-acc", "ann@example.com", "hi"))
      wait_for(20.seconds) { gateway.store.task_status?("turn:new-arch-1") == "done" }.should be_true
      gateway.lifecycle_store.archive(session, "manual").should be_true
      before = gateway.store.sealed_topic_segments(session, 10).size

      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-arch-2", "email", "test-acc", "ann@example.com", "/new"))
      sleep 500.milliseconds
      gateway.store.sealed_topic_segments(session, 10).size.should eq(before)
      gateway.store.open_topic_segment(session).should be_nil

      fork = "agent:main:test-acc:email:fork@example.com"
      gateway.lifecycle_store.touch(fork, "main", "fork_child", "ann@example.com")
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "new-fork-1", "email", "test-acc", "fork@example.com", "/new"))
      rejected = wait_for(10.seconds) { smtp.mails.any?(&.[:payload].includes?("fork sessions are read-only")) }
      gateway.shutdown
      smtp.close

      rejected.should be_true
      gateway.store.sealed_topic_segments(fork, 10).should be_empty
    end
  end
end
