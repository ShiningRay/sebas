require "spec"
require "file_utils"
require "random/secure"
require "../../src/sessions/context_history"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/platform/store/store"
require "../../src/agents/transcript_messages"
require "../../src/agents/context/builtin_builder"
require "../../src/platform/cli/topic_prefix"

# M12.7-WP2 #1155（契约 §6 / E4–E5）：取数边界不提前 `.last(window)`，
# 返回完整历史 + 显式 WindowSlice；行→Context 消息映射与既有 TranscriptMessages 同口径。

private def ch_with_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-context-history-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

private def ch_rows(store : Sebas::Platform::Store::Store) : Array(Sebas::Platform::Store::TranscriptRow)
  session = "agent:main:local:tui:room"
  source = Sebas::Platform::Bus::MessageSource.new(
    "email", "acc-1", "peer@example.com",
    conversation_type: "p2p", sender_id: "sender-1", sender_name: "Alice")
  store.append_transcript(session, "user", "first", source)
  store.append_transcript(session, "agent", "second")
  store.append_transcript(session, "tool", "third")
  store.append_transcript(session, "user", "fourth")
  store.append_transcript(session, "agent", "fifth")
  store.transcripts(session)
end

describe "上下文历史取数边界（M12.7-WP2 #1155）" do
  it "E4 全量历史不提前 window 截断；role/来源渲染映射与既有 TranscriptMessages 一致" do
    ch_with_tmp do |tmp|
      store = Sebas::Platform::Store::Store.new(tmp / "sebas.db")
      begin
        rows = ch_rows(store)
        session = rows.first.session_key
        loaded = Sebas::Sessions::ContextHistory.load(store, session)
        loaded.total_count.should eq(5)
        loaded.messages.size.should eq(5)

        expected = Sebas::Agents::TranscriptMessages.build(
          Sebas::Agents::TranscriptMessages.enrich(rows, store))
        actual = loaded.messages.map { |message| {message.role, message.content} }
        actual.should eq(expected.map { |message| {message.role, message.content} })
        actual.map(&.[0]).should eq(["user", "assistant", "user", "user", "assistant"])
        actual.first[1].should contain("first")
        loaded.messages.map(&.id).should eq(rows.map(&.id.to_s))

        # 取数层保留完整历史，由窗口切片显式记录丢弃范围（不静默在读取处丢行）。
        slice = loaded.window_slice(2)
        slice.window.should eq(2)
        slice.dropped_count.should eq(3)
        slice.dropped_message_ids.should eq(rows[0, 3].map(&.id.to_s))
        slice.messages.map(&.content).should eq([actual[3][1], actual[4][1]])
        loaded.windowed_view(2).messages.map(&.id).should eq(rows.last(2).map(&.id.to_s))

        loaded.window_slice(0).messages.should be_empty
        loaded.window_slice(0).dropped_count.should eq(5)
        loaded.window_slice(10).dropped_count.should eq(0)
        loaded.window_slice(10).messages.size.should eq(5)
      ensure
        store.close
      end
    end
  end

  it "E4 空历史/自定义窗口边界与非法负窗口 fail-closed" do
    ch_with_tmp do |tmp|
      store = Sebas::Platform::Store::Store.new(tmp / "sebas.db")
      begin
        empty = Sebas::Sessions::ContextHistory.load(store, "agent:main:local:tui:empty")
        empty.total_count.should eq(0)
        empty.messages.should be_empty
        empty.view.size.should eq(0)
        empty.window_slice(50).dropped_count.should eq(0)

        rows = ch_rows(store)
        loaded = Sebas::Sessions::ContextHistory.load(store, rows.first.session_key)
        err = expect_raises(Sebas::Context::ContractError) { loaded.window_slice(-1) }
        err.code.should eq(Sebas::Context::ERROR_INVALID_INPUT)
        expect_raises(Sebas::Context::ContractError) { loaded.windowed_view(-2) }

        # 无 Store 的纯行映射复用同一映射口径（source 标签仍由 TranscriptMessages 渲染）。
        bare = Sebas::Sessions::ContextHistory.messages_from_rows(rows)
        bare.size.should eq(5)
        bare.map(&.role).should eq(["user", "assistant", "user", "user", "assistant"])
      ensure
        store.close
      end
    end
  end

  it "E4 话题段取数：sealed 摘要 + open 段原文与 TopicPrefix 对照等价，且不提前截窗" do
    ch_with_tmp do |tmp|
      store = Sebas::Platform::Store::Store.new(tmp / "sebas.db")
      begin
        session = "agent:main:local:tui:topic"
        lifecycle = Sebas::Sessions::Lifecycle::Store.new(store)
        lifecycle.touch(session, "main", "user")
        store.append_transcript(session, "user", "old one")
        store.append_transcript(session, "agent", "old two")
        store.append_transcript(session, "user", "open three")
        store.append_transcript(session, "agent", "open four")
        store.ensure_open_topic_segment(session)
        rows = store.transcripts(session)
        sealed_result = store.seal_topic_segment(session, rows[1].id,
          Sebas::Platform::Store::TopicSegmentSummary.new(
            summary_text: "old summary", topic_title: "Topic A", has_open_items: true))
        sealed_result.should_not be_nil
        sealed = store.sealed_topic_segments(session, 3)
        sealed.size.should eq(1)
        open = store.open_topic_segment(session)
        open.should_not be_nil

        loaded = Sebas::Sessions::ContextHistory.load_topic(store, session, "user", 3)
        loaded.sealed_count.should eq(1)
        loaded.total_count.should eq(2)
        loaded.messages.map(&.content).should eq(["open three", "open four"])
        loaded.summary_segment.should_not be_nil
        baseline_summary = Sebas::Platform::CLI::TopicPrefix.summary_message(sealed)
        baseline_summary.should_not be_nil
        loaded.summary.should eq(baseline_summary.try(&.content))
        loaded.window_slice(1).dropped_count.should eq(1)
        loaded.window_slice(1).dropped_message_ids.should eq([rows[2].id.to_s])

        enriched = Sebas::Agents::TranscriptMessages.enrich(rows, store)
        baseline = Sebas::Platform::CLI::TopicPrefix.build(
          "user", sealed, enriched, open.try(&.first_transcript_id), 1)
        input = Sebas::Context::ContextBuilderInput.new(
          Sebas::Context::TrustedScope.new(session, "main"),
          "",
          history: loaded.view,
          mandatory_segments: [loaded.summary_segment].compact,
          history_window: 1,
        )
        output = Sebas::Context::BuiltinContextBuilder.new(window: 1).build(input)
        output.messages.map { |message| {message.role, message.content} }.should eq(
          baseline.map { |message| {message.role, message.content} })
        output.diagnostics.truncation.try(&.dropped_messages).should eq(1)

        # 分身会话（fork_child）或无 sealed 段：退回全量原文，不注入摘要
        fork_loaded = Sebas::Sessions::ContextHistory.load_topic(
          store, session, Sebas::Platform::Store::TOPIC_SEGMENT_SKIP_KIND, 3)
        fork_loaded.summary.should be_nil
        fork_loaded.total_count.should eq(4)
        fork_loaded.messages.map(&.content).should eq(["old one", "old two", "open three", "open four"])

        plain_session = "agent:main:local:tui:plain"
        store.append_transcript(plain_session, "user", "plain one")
        plain = Sebas::Sessions::ContextHistory.load_topic(store, plain_session, "user", 3)
        plain.summary.should be_nil
        plain.total_count.should eq(1)
        expect_raises(Sebas::Context::ContractError) do
          Sebas::Sessions::ContextHistory.load_topic(store, session, "user", 0)
        end
      ensure
        store.close
      end
    end
  end
end
