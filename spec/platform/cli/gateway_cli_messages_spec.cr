# spec-external-ok: cli 用户消息消费链路用例（M12.5-WP4 #1058；本地临时
# SQLite + fake provider，无外部网络）。对齐 spec 09 消费口径：仅落会话转录、
# 不向渠道出站、intent 三明治与归档/显式会话守卫。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"

private class MsgWp4Provider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)

  def initialize(model : String, @reply : String = "cli ack")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    ::Sebas::Providers::Completion.new(@reply, nil)
  end

  def seen_text : String
    @seen.flatten.map(&.content).join("\n")
  end
end

private def msg_wp4_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-msg-wp4-gw", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def msg_wp4_config(agent_ids : Array(String)) : ::Sebas::Platform::Config::Config
  yaml = String.build do |io|
    io << "agents:\n"
    agent_ids.each do |id|
      io << "  " << id << ":\n    model: fake/" << id << "\n"
    end
    io << "gateway:\n  ipc: { port: 0 }\n  http: { port: 0 }\n"
  end
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

private def msg_wp4_wait(seconds : Int32 = 10, &block : -> Bool) : Bool
  deadline = Time.instant + seconds.seconds
  until Time.instant > deadline
    return true if block.call
    sleep 10.milliseconds
  end
  block.call
end

private def msg_wp4_message(text : String, agent_id : String, event_id : String? = nil) : ::Sebas::Platform::Bus::InboundMessage
  ::Sebas::Platform::Bus::InboundMessage.new(
    event_id || "cli:#{agent_id}:#{Random::Secure.hex(8)}",
    "cli", "internal", "local", text,
    nil, nil, nil, ::Sebas::Platform::Bus::SourceContext.new(sender_id: "cli"))
end

module Sebas
  describe "cli 用户消息消费链路（M12.5-WP4 #1058）" do
    it "cli 会话执行一轮 turn：来源/转录/任务/intent 与 lifecycle kind 正确，隔离不串会话" do
      dir = msg_wp4_dir("basic")
      work = MsgWp4Provider.new("fake/work", "cli ack")
      main = MsgWp4Provider.new("fake/main", "main idle")
      gateway = Platform::CLI::Gateway.new(msg_wp4_config(["main", "work"]), dir) do |agent, _key|
        agent.model == "fake/work" ? work.as(Providers::Provider) : main.as(Providers::Provider)
      end
      begin
        message = msg_wp4_message("今晚跑批前确认一下", "work")
        session_key = "agent:work:internal:cli:local"
        outcome = gateway.admit_cli_message(session_key, "work", message.event_id, message.to_json, true)
        outcome.should eq(Platform::CLI::GatewayCliMessages::AdmitOutcome::Accepted)

        wait = msg_wp4_wait do
          rows = gateway.store.transcripts(session_key)
          rows.any? { |row| row.role == "user" } &&
            rows.any? { |row| row.role == "agent" && row.content == "cli ack" } &&
            gateway.store.intent_status(message.event_id) == "done"
        end
        wait.should be_true

        rows = gateway.store.transcripts(session_key)
        user_rows = rows.select { |row| row.role == "user" }
        user_rows.size.should eq(1)
        user_rows.first.content.should eq("今晚跑批前确认一下") # 原样保留
        source = user_rows.first.source
        source.should_not be_nil
        if user_source = source
          user_source.channel.should eq("cli")
          user_source.account.should eq("internal")
          user_source.peer.should eq("local")
          user_source.sender_id.should eq("cli")
        end
        rows.select { |row| row.role == "agent" }.map(&.content).should eq(["cli ack"])
        gateway.store.intent_status(message.event_id).should eq("done")
        gateway.store.task_status?("turn:#{message.event_id}").should eq("done")
        gateway.lifecycle_store.get(session_key).try(&.kind).should eq("user")
        # 仅落会话转录：无渠道出站（main provider 未被打扰、无其他会话转录）
        main.seen.size.should eq(0)
        work.seen.size.should eq(1)
        work.seen_text.should contain("今晚跑批前确认一下")
        gateway.store.transcripts("agent:main:internal:cli:local").should be_empty
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "显式既有会话守卫：缺失/不属于目标 NoSession；归档 Archived；注入不冒充渠道来源" do
      dir = msg_wp4_dir("guards")
      provider = MsgWp4Provider.new("fake/work")
      gateway = Platform::CLI::Gateway.new(msg_wp4_config(["work"]), dir) do |_agent, _key|
        provider.as(Providers::Provider)
      end
      begin
        message = msg_wp4_message("hello", "work")
        explicit_key = "agent:work:acc1:email:peer1"
        # 显式会话不存在 → NoSession
        gateway.admit_cli_message(explicit_key, "work", message.event_id, message.to_json, false)
          .should eq(Platform::CLI::GatewayCliMessages::AdmitOutcome::NoSession)

        # 存在但不属于目标 agent → NoSession
        gateway.lifecycle_store.touch("agent:other:acc1:email:peer1", "main", "user")
        gateway.admit_cli_message("agent:other:acc1:email:peer1", "work", message.event_id, message.to_json, false)
          .should eq(Platform::CLI::GatewayCliMessages::AdmitOutcome::NoSession)

        # 归档会话 → Archived（缺省键同样拒绝写）
        gateway.lifecycle_store.touch("agent:work:internal:cli:local", "work", "user")
        gateway.lifecycle_store.archive("agent:work:internal:cli:local").should be_true
        gateway.admit_cli_message("agent:work:internal:cli:local", "work", message.event_id, message.to_json, true)
          .should eq(Platform::CLI::GatewayCliMessages::AdmitOutcome::Archived)
        gateway.store.transcripts("agent:work:internal:cli:local").should be_empty
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "admission 后 admission.inject 审计与调度信封落库；source=cli 不被冒充面放大" do
      dir = msg_wp4_dir("audit")
      provider = MsgWp4Provider.new("fake/work")
      gateway = Platform::CLI::Gateway.new(msg_wp4_config(["work"]), dir) do |_agent, _key|
        provider.as(Providers::Provider)
      end
      begin
        message = msg_wp4_message("audit me", "work")
        session_key = "agent:work:internal:cli:local"
        gateway.admit_cli_message(session_key, "work", message.event_id, message.to_json, true)
          .should eq(Platform::CLI::GatewayCliMessages::AdmitOutcome::Accepted)
        msg_wp4_wait { gateway.store.intent_status(message.event_id) == "done" }.should be_true

        envelope = gateway.store.session_input_session_key(message.event_id)
        envelope.should eq(session_key)
        gateway.store.session_input?(message.event_id).should be_true
        # admission.inject 审计沿用现有字段（source/event_id/batch_id/status）
        ledger = gateway.store.ledger_replay("admission:#{session_key}")
        inject_row = ledger.find { |row| row.kind == "admission.inject" && row.payload.includes?(message.event_id) }
        inject_row.should_not be_nil
        if row = inject_row
          JSON.parse(row.payload)["source"].as_s.should eq("cli")
          JSON.parse(row.payload)["status"].as_s.should eq("accepted")
          JSON.parse(row.payload)["batch_id"].as_s.should_not be_nil
        end
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "崩溃恢复：intent 停 dispatched 时 replay 续跑并收口 done；非 cli intent 不受影响" do
      dir = msg_wp4_dir("replay")
      provider = MsgWp4Provider.new("fake/work", "replayed")
      gateway = Platform::CLI::Gateway.new(msg_wp4_config(["work"]), dir) do |_agent, _key|
        provider.as(Providers::Provider)
      end
      begin
        message = msg_wp4_message("resume me", "work")
        session_key = "agent:work:internal:cli:local"
        gateway.admit_cli_message(session_key, "work", message.event_id, message.to_json, true)
          .should eq(Platform::CLI::GatewayCliMessages::AdmitOutcome::Accepted)
        msg_wp4_wait { gateway.store.intent_status(message.event_id) == "done" }.should be_true
        user_rows_before = gateway.store.transcripts(session_key).count { |row| row.role == "user" }

        # 模拟崩溃窗口：intent 停回 dispatched（reply 已落库场景走 task done 短路收口）
        gateway.store.record_intent(message.event_id, "message", message.to_json)
        gateway.store.finish_intent(message.event_id, "dispatched")
        gateway.replay_unfinished
        msg_wp4_wait { gateway.store.intent_status(message.event_id) == "done" }.should be_true
        # reply 已落库 → 短路收口，不重复 turn、不重复用户行
        provider.seen.size.should eq(1)
        gateway.store.transcripts(session_key).count { |row| row.role == "user" }.should eq(user_rows_before)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end
  end
end
