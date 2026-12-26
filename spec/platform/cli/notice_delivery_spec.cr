require "spec"
require "file_utils"
require "json"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/orchestration/notices/notices"

private class NoticeWp2Provider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)
  @cursor = 0

  def initialize(model : String, @responses : Array(String), @fail : Bool = false)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    raise "notice provider unavailable" if @fail
    text = @responses[@cursor]? || "idle"
    @cursor += 1
    ::Sebas::Providers::Completion.new(text, nil)
  end

  def seen_text : String
    @seen.flatten.map(&.content).join("\n")
  end
end

private def notice_wp2_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-notice-wp2", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def notice_wp2_config(agent_ids : Array(String)) : ::Sebas::Platform::Config::Config
  yaml = String.build do |io|
    io << "agents:\n"
    agent_ids.each do |id|
      io << "  " << id << ":\n    model: fake/" << id << "\n"
    end
    io << "gateway:\n  ipc: { port: 0 }\n  http: { port: 0 }\n"
    io << "  collaboration: { max_hops: 4 }\n"
  end
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

private def notice_wp2_wait(seconds : Int32 = 10, &block : -> Bool) : Bool
  deadline = Time.instant + seconds.seconds
  until Time.instant > deadline
    return true if block.call
    sleep 10.milliseconds
  end
  block.call
end

private def notice_wp2_delivery(broadcast_id : String, agent_id : String,
                                kind : String = "operator", severity : String = "warning",
                                title : String? = "升级提醒", body : String = "今晚升级") : ::Sebas::Orchestration::Notices::Delivery
  broadcast = ::Sebas::Orchestration::Notices::Broadcast.new(
    broadcast_id, kind, severity, title, body, "operator", "2026-12-25T04:00:00Z", [agent_id]
  )
  ::Sebas::Orchestration::Notices::Delivery.build(broadcast, agent_id)
end

private def notice_wp2_tool_call(agent : String, content : String) : String
  "```json\n{\"tool\": \"message_agent\", \"args\": {\"agent\": \"#{agent}\", \"content\": \"#{content}\"}}\n```"
end

module Sebas
  describe "notice 会话与内部投递（M12.6-WP2 #1066 E5–E7）" do
    it "E5/E7 admit_notice 经 scheduling.admit，notice 会话执行一轮 turn、来源与隔离正确" do
      dir = notice_wp2_dir("basic")
      work = NoticeWp2Provider.new("fake/work", ["notice ack"])
      main = NoticeWp2Provider.new("fake/main", ["main idle"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["main", "work"]), dir) do |agent, _key|
        agent.model == "fake/work" ? work.as(Providers::Provider) : main.as(Providers::Provider)
      end
      begin
        delivery = notice_wp2_delivery("bcast:wp2:basic", "work")
        outcome = gateway.admit_notice(delivery)
        outcome.status.should eq("accepted")
        outcome.reason.should be_nil
        outcome.batch_id.should_not be_nil
        notice_key = "agent:work:internal:notice:system"

        wait = notice_wp2_wait do
          rows = gateway.store.transcripts(notice_key)
          rows.any? { |row| row.role == "user" } &&
            rows.any? { |row| row.role == "agent" && row.content == "notice ack" } &&
            gateway.store.intent_status(delivery.delivery_id) == "done"
        end
        wait.should be_true

        rows = gateway.store.transcripts(notice_key)
        user_rows = rows.select { |row| row.role == "user" }
        user_rows.size.should eq(1)
        user_rows.first.content.should eq(delivery.content)
        source = user_rows.first.source
        source.should_not be_nil
        if user_source = source
          user_source.channel.should eq("notice")
          user_source.account.should eq("internal")
          user_source.peer.should eq("system")
        end
        rows.select { |row| row.role == "agent" }.map(&.content).should eq(["notice ack"])
        gateway.store.intent_status(delivery.delivery_id).should eq("done")
        gateway.store.task_status?("turn:#{delivery.delivery_id}").should eq("done")
        gateway.store.session_query_rows(kinds: %w[notice]).map(&.session_key).should contain(notice_key)
        gateway.lifecycle_store.get(notice_key).try(&.kind).should eq("notice")
        gateway.store.transcripts("agent:main:internal:collaboration:work").should be_empty
        main.seen.size.should eq(0)

        work.seen.size.should eq(1)
        prompt = work.seen_text
        prompt.should contain("[source channel=notice account=internal peer=system")
        prompt.should contain("System notice (operator/warning): 升级提醒")
        prompt.should contain("今晚升级")
        prompt.should contain("[notice: notice:bcast:wp2:basic:work] [broadcast: bcast:wp2:basic]")

        duplicate = gateway.admit_notice(delivery)
        duplicate.status.should eq("accepted")
        sleep 100.milliseconds
        gateway.store.transcripts(notice_key).count { |row| row.role == "user" }.should eq(1)
        gateway.store.transcripts(notice_key).count { |row| row.role == "agent" }.should eq(1)
        work.seen.size.should eq(1)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 unknown_agent 与 session_archived 目标 skipped，不占批/不写 intent/不写 transcript" do
      dir = notice_wp2_dir("skipped")
      work = NoticeWp2Provider.new("fake/work", ["unused"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["work"]), dir) do |_agent, _key|
        work.as(Providers::Provider)
      end
      begin
        unknown = notice_wp2_delivery("bcast:wp2:unknown", "ghost")
        unknown_outcome = gateway.admit_notice(unknown)
        unknown_outcome.status.should eq("skipped")
        unknown_outcome.reason.should eq("unknown_agent")
        gateway.store.session_input?(unknown.delivery_id).should be_false
        gateway.store.intent_status(unknown.delivery_id).should be_nil
        gateway.store.transcripts(unknown.session_key).should be_empty

        notice_key = "agent:work:internal:notice:system"
        gateway.lifecycle_store.touch(notice_key, "work", "notice")
        gateway.lifecycle_store.archive(notice_key).should be_true
        archived = notice_wp2_delivery("bcast:wp2:archived", "work")
        archived_outcome = gateway.admit_notice(archived)
        archived_outcome.status.should eq("skipped")
        archived_outcome.reason.should eq("session_archived")
        gateway.store.session_input?(archived.delivery_id).should be_false
        gateway.store.intent_status(archived.delivery_id).should be_nil
        gateway.store.transcripts(notice_key).should be_empty
        work.seen.size.should eq(0)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 同会话多条 notice 按 admission 顺序各执行一轮并保序" do
      dir = notice_wp2_dir("order")
      work = NoticeWp2Provider.new("fake/work", ["first reply", "second reply"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["work"]), dir) do |_agent, _key|
        work.as(Providers::Provider)
      end
      begin
        first = notice_wp2_delivery("bcast:wp2:order:1", "work", title: "第一条", body: "先到")
        second = notice_wp2_delivery("bcast:wp2:order:2", "work", title: "第二条", body: "后到")
        gateway.admit_notice(first).status.should eq("accepted")
        gateway.admit_notice(second).status.should eq("accepted")
        notice_key = "agent:work:internal:notice:system"
        wait = notice_wp2_wait do
          gateway.store.intent_status(first.delivery_id) == "done" &&
            gateway.store.intent_status(second.delivery_id) == "done" &&
            gateway.store.transcripts(notice_key).count { |row| row.role == "agent" } == 2
        end
        wait.should be_true
        rows = gateway.store.transcripts(notice_key)
        rows.select { |row| row.role == "user" }.map(&.content).should eq([first.content, second.content])
        rows.select { |row| row.role == "agent" }.map(&.content).should eq(["first reply", "second reply"])
        work.seen.size.should eq(2)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E6 单向无回投、notice turn collab_hops=0，后续 message_agent 仍 0→1 正常计数" do
      dir = notice_wp2_dir("hops")
      work = NoticeWp2Provider.new("fake/work", [
        notice_wp2_tool_call("main", "relay from notice"),
        "notice done",
      ])
      main = NoticeWp2Provider.new("fake/main", ["main ack"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["main", "work"]), dir) do |agent, _key|
        agent.model == "fake/work" ? work.as(Providers::Provider) : main.as(Providers::Provider)
      end
      begin
        delivery = notice_wp2_delivery("bcast:wp2:hops", "work")
        gateway.admit_notice(delivery).status.should eq("accepted")
        notice_key = "agent:work:internal:notice:system"
        main_collab = "agent:main:internal:collaboration:work"
        wait = notice_wp2_wait do
          gateway.store.intent_status(delivery.delivery_id) == "done" &&
            gateway.store.transcripts(main_collab).any? { |row| row.role == "agent" && row.content == "main ack" }
        end
        wait.should be_true

        work.seen.size.should eq(2)
        work.seen_text.should match(/queued dm:[^ ]+ hops=1/)
        notice_rows = gateway.store.transcripts(notice_key)
        notice_rows.count { |row| row.role == "user" }.should eq(1)
        notice_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["notice done"])
        main_rows = gateway.store.transcripts(main_collab)
        main_user = main_rows.find { |row| row.role == "user" }
        main_user.should_not be_nil
        if relay_row = main_user
          relay_row.content.should contain("Message from 🤖 work: relay from notice")
          relay_row.content.should contain("[delivery: dm:")
        end
        main_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["main ack"])
        # 单向无回投：notice 会话只有一条 user notice，无回投新增 user 行
        # （tool 行属于本 turn 的 message_agent 工具结果，不是回投）。
        notice_rows.count { |row| row.role == "user" }.should eq(1)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 崩溃重放 notice：intent dispatched 后 replay_unfinished 不重复注入/不重复 turn" do
      dir = notice_wp2_dir("replay")
      work = NoticeWp2Provider.new("fake/work", ["replayed notice ack"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["work"]), dir) do |_agent, _key|
        work.as(Providers::Provider)
      end
      begin
        delivery = notice_wp2_delivery("bcast:wp2:replay", "work")
        notice_key = "agent:work:internal:notice:system"
        gateway.store.record_intent(delivery.delivery_id, "message", delivery.payload)
        gateway.store.finish_intent(delivery.delivery_id, "dispatched")
        # 崩溃前已注入 user 行（模拟「注入后、turn 完成前」中断）。
        gateway.store.append_transcript(notice_key, "user", delivery.content,
          source: delivery.message_source)
        gateway.replay_unfinished
        wait = notice_wp2_wait do
          gateway.store.intent_status(delivery.delivery_id) == "done" &&
            gateway.store.transcripts(notice_key).any? { |row| row.role == "agent" }
        end
        wait.should be_true
        rows = gateway.store.transcripts(notice_key)
        rows.count { |row| row.role == "user" }.should eq(1)
        rows.select { |row| row.role == "agent" }.map(&.content).should eq(["replayed notice ack"])
        work.seen.size.should eq(1)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 崩溃重放 notice：仅有 dispatched intent 时补注入 user 行并完成一次 turn" do
      dir = notice_wp2_dir("replay-inject")
      work = NoticeWp2Provider.new("fake/work", ["replay injected ack"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["work"]), dir) do |_agent, _key|
        work.as(Providers::Provider)
      end
      begin
        delivery = notice_wp2_delivery("bcast:wp2:replay2", "work")
        notice_key = "agent:work:internal:notice:system"
        gateway.store.record_intent(delivery.delivery_id, "message", delivery.payload)
        gateway.store.finish_intent(delivery.delivery_id, "dispatched")
        gateway.replay_unfinished
        wait = notice_wp2_wait do
          gateway.store.intent_status(delivery.delivery_id) == "done" &&
            gateway.store.transcripts(notice_key).any? { |row| row.role == "agent" }
        end
        wait.should be_true
        rows = gateway.store.transcripts(notice_key)
        rows.count { |row| row.role == "user" }.should eq(1)
        user_row = rows.find { |row| row.role == "user" }
        user_row.should_not be_nil
        if existing = user_row
          existing.content.should eq(delivery.content)
        end
        rows.select { |row| row.role == "agent" }.map(&.content).should eq(["replay injected ack"])
        work.seen.size.should eq(1)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 崩溃重放 notice：agent 回复已落库时不再重复 turn/transcript" do
      dir = notice_wp2_dir("replay-reply")
      work = NoticeWp2Provider.new("fake/work", ["must not run"])
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["work"]), dir) do |_agent, _key|
        work.as(Providers::Provider)
      end
      begin
        delivery = notice_wp2_delivery("bcast:wp2:replay3", "work")
        notice_key = "agent:work:internal:notice:system"
        gateway.store.record_intent(delivery.delivery_id, "message", delivery.payload)
        gateway.store.finish_intent(delivery.delivery_id, "dispatched")
        gateway.store.append_transcript(notice_key, "user", delivery.content,
          source: delivery.message_source)
        gateway.store.append_transcript(notice_key, "agent", "already persisted")
        task_id = "turn:#{delivery.delivery_id}"
        gateway.store.create_task(task_id, "turn", payload: delivery.payload)
        gateway.replay_unfinished
        gateway.store.intent_status(delivery.delivery_id).should eq("done")
        gateway.store.task_status?(task_id).should eq("done")
        rows = gateway.store.transcripts(notice_key)
        rows.map(&.role).should eq(["user", "agent"])
        rows.last.content.should eq("already persisted")
        work.seen.size.should eq(0)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 单目标 turn 失败只标记该目标 intent failed，不阻断其他目标" do
      dir = notice_wp2_dir("failure-isolation")
      main = NoticeWp2Provider.new("fake/main", ["main ok"])
      work = NoticeWp2Provider.new("fake/work", [] of String, true)
      gateway = Platform::CLI::Gateway.new(notice_wp2_config(["main", "work"]), dir) do |agent, _key|
        agent.model == "fake/main" ? main.as(Providers::Provider) : work.as(Providers::Provider)
      end
      begin
        main_delivery = notice_wp2_delivery("bcast:wp2:fail", "main")
        work_delivery = notice_wp2_delivery("bcast:wp2:fail", "work")
        gateway.admit_notice(main_delivery).status.should eq("accepted")
        gateway.admit_notice(work_delivery).status.should eq("accepted")
        wait = notice_wp2_wait do
          gateway.store.intent_status(main_delivery.delivery_id) == "done" &&
            gateway.store.intent_status(work_delivery.delivery_id) == "failed" &&
            gateway.store.transcripts("agent:main:internal:notice:system").any? { |row| row.role == "agent" }
        end
        wait.should be_true
        main_rows = gateway.store.transcripts("agent:main:internal:notice:system")
        main_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["main ok"])
        work_rows = gateway.store.transcripts("agent:work:internal:notice:system")
        work_rows.count { |row| row.role == "user" }.should eq(1)
        work_rows.any? { |row| row.role == "agent" }.should be_false
        gateway.store.task_status?("turn:#{work_delivery.delivery_id}").should eq("failed")
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end
  end
end
