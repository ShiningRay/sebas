require "spec"
require "file_utils"
require "json"
require "../../src/tools/executor"
require "../../src/platform/store/store"

def m1210v_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def m1210v_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-m1210-tools-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def m1210v_insert_session(store : ::Sebas::Platform::Store::Store, key : String) : Nil
  now = Time.utc.to_rfc3339(fraction_digits: 9)
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', 'user', NULL, 'active', ?, ?)",
    key, now, now)
end

def m1210v_seed(store : ::Sebas::Platform::Store::Store, key : String,
                sealed_count : Int32, rows_per_segment : Int32 = 2, open_rows : Int32 = 0) : Nil
  m1210v_insert_session(store, key)
  sealed_count.times do |i|
    m1210v_unwrap(store.ensure_open_topic_segment(key))
    rows_per_segment.times { |j| store.append_transcript(key, "user", "seg#{i + 1}-row#{j + 1}") }
    store.seal_topic_segment(key, m1210v_unwrap(store.last_transcript_id(key)),
      ::Sebas::Platform::Store::TopicSegmentSummary.new("段#{i + 1} 摘要", 10 + i, "主题#{i + 1}", i.even?))
  end
  if open_rows.positive?
    m1210v_unwrap(store.ensure_open_topic_segment(key))
    open_rows.times { |j| store.append_transcript(key, "user", "open-row#{j + 1}") }
  end
end

describe "M12.10-WP1 话题段共用取数原语与模型工具边界（#1168，E4）" do
  it "TopicSegmentView：列表/定位/段范围夹取/after_cursor/条目数与空段边界" do
    store = m1210v_store
    begin
      key = "agent:main:acc1:email:shared-view"
      m1210v_seed(store, key, sealed_count: 2, rows_per_segment: 2, open_rows: 2)
      view = ::Sebas::Platform::Store::TopicSegmentView

      listing = view.list(store, key, 1)
      listing.sealed.map(&.seq).should eq([2])
      m1210v_unwrap(listing.open).seq.should eq(3)
      m1210v_unwrap(listing.open).first_transcript_id.should eq(5)
      full = view.list(store, key, 20)
      full.sealed.map(&.seq).should eq([2, 1])
      full.sealed.map { |segment| view.transcript_count(segment) }.should eq([2_i64, 2_i64])

      seg1 = view.find(store, key, 1)
      seg2 = view.find(store, key, 2)
      seg3 = view.find(store, key, 3)
      seg1.should_not be_nil
      seg2.should_not be_nil
      seg3.should_not be_nil
      m1210v_unwrap(seg1).status.should eq("sealed")
      m1210v_unwrap(seg3).status.should eq("open")
      view.find(store, key, 99).should be_nil

      view.transcripts_in_segment(store, key, m1210v_unwrap(seg1)).map(&.content).should eq(["seg1-row1", "seg1-row2"])
      view.transcripts_in_segment(store, key, m1210v_unwrap(seg3)).map(&.content).should eq(["open-row1", "open-row2"])
      view.transcripts_after(store, key, m1210v_unwrap(seg2), nil).map(&.id).should eq([3_i64, 4_i64])
      view.transcripts_after(store, key, m1210v_unwrap(seg2), 0_i64).map(&.id).should eq([3_i64, 4_i64])
      view.transcripts_after(store, key, m1210v_unwrap(seg2), 3_i64).map(&.id).should eq([4_i64])
      view.transcripts_after(store, key, m1210v_unwrap(seg2), 99_i64).should be_empty
      view.transcripts_after(store, key, m1210v_unwrap(seg3), 5_i64).map(&.id).should eq([6_i64])

      empty_key = "agent:main:acc1:email:shared-empty"
      m1210v_insert_session(store, empty_key)
      store.db.exec(
        "INSERT INTO session_topic_segments " \
        "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
        "VALUES ('seg:empty:1', ?, 1, 'sealed', 1, 0, ?, ?)",
        empty_key, "2026-12-27T00:00:00Z", "2026-12-27T00:01:00Z")
      empty_segment = view.find(store, empty_key, 1)
      empty_segment.should_not be_nil
      view.transcript_count(m1210v_unwrap(empty_segment)).should eq(0)
    ensure
      store.close
    end
  end

  it "模型工具经共用原语取数且仍限当前会话（scope_denied 不回归）" do
    store = m1210v_store
    begin
      key = "agent:main:acc1:email:tool-current"
      other = "agent:main:acc1:email:tool-other"
      m1210v_seed(store, key, sealed_count: 1, rows_per_segment: 2, open_rows: 0)
      m1210v_seed(store, other, sealed_count: 1, rows_per_segment: 2, open_rows: 0)
      ctx = ::Sebas::Tools::ToolContext.new(key, "acc1", "evt-m1210", store)
      topics = ::Sebas::Tools::SessionTopicsTool.new
      topic_read = ::Sebas::Tools::SessionTopicReadTool.new

      ok = topics.run(JSON.parse("{}"), ctx)
      ok.ok?.should be_true
      ok.output.should contain("#1 · 主题1")
      ok.output.should contain("段1 摘要")
      read = topic_read.run(JSON.parse(%({"seq": 1})), ctx)
      read.ok?.should be_true
      read.output.should contain("seg1-row1")

      denied_topics = topics.run(JSON.parse(%({"session_key": "#{other}"})), ctx)
      denied_topics.ok?.should be_false
      denied_topics.code.should eq("scope_denied")
      denied_topics.output.should_not contain("主题1")
      denied_read = topic_read.run(JSON.parse(%({"session_key": "#{other}", "seq": 1})), ctx)
      denied_read.ok?.should be_false
      denied_read.code.should eq("scope_denied")
      denied_read.output.should_not contain("seg1-row1")

      unknown = topic_read.run(JSON.parse(%({"seq": 99})), ctx)
      unknown.ok?.should be_false
      unknown.code.should eq("topic_not_found")
    ensure
      store.close
    end
  end
end
