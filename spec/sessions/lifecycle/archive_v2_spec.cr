require "spec"
require "json"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/admin/ipc/session_query"

def m1210a_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

describe "M12.10-WP2 SessionArchive v2 导出与段视图回放（#1169，E5–E7）" do
  it "E5/E6 GC 导出 v2 信封含完整段行、open 已封口；段摘要与段范围原文可定位；SQLite 段行保留" do
    dir = Path[Dir.tempdir, "sebas-m1210a-archive-v2", Random::Secure.hex(4)]
    FileUtils.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
    begin
      key = "agent:main:acc1:email:v2@example.com"
      lifecycle.touch(key, "main", "user")
      source = ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "v2@example.com", "direct", "v2@example.com", nil)
      row1 = store.append_transcript(key, "user", "段1-原文1", source)
      row2 = store.append_transcript(key, "agent", "段1-原文2")
      seal1 = m1210a_unwrap(store.seal_topic_segment(key, row2.id,
        ::Sebas::Platform::Store::TopicSegmentSummary.new("段1摘要", 42, "主题1", true, "model-x")))
      m1210a_unwrap(store.ensure_open_topic_segment(key))
      row3 = store.append_transcript(key, "user", "段2-原文1")
      row4 = store.append_transcript(key, "agent", "段2-原文2")
      lifecycle.archive(key).should be_true
      store.open_topic_segment(key).should be_nil

      archive_dir = dir / "archive"
      lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true).should eq(1)
      archived_path = m1210a_unwrap(m1210a_unwrap(lifecycle.get(key)).archived_path)
      File.exists?(archived_path).should be_true
      store.transcripts(key).should be_empty

      # E7：GC 仅删 transcripts/索引并把 archived_path 写回；归档段行保留在 SQLite。
      store.sealed_topic_segments(key, 10).map(&.seq).should eq([2, 1])
      store.open_topic_segment(key).should be_nil
      lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true).should eq(0)

      doc = JSON.parse(File.read(archived_path))
      doc.as_h.keys.sort!.should eq(["schema_version", "segments", "session_key", "transcripts"])
      doc["schema_version"].as_i.should eq(2)
      doc["session_key"].as_s.should eq(key)

      transcripts = doc["transcripts"].as_a
      transcripts.size.should eq(4)
      transcripts.map(&.["id"].as_i).should eq([row1.id, row2.id, row3.id, row4.id])
      transcripts.map(&.["content"].as_s).should eq(["段1-原文1", "段1-原文2", "段2-原文1", "段2-原文2"])
      transcripts.map(&.["role"].as_s).should eq(["user", "agent", "user", "agent"])
      transcripts.each do |entry|
        entry["created_at"].as_s.should_not be_empty
        %w[id created_at role content].each { |field| entry.as_h.has_key?(field).should be_true }
      end
      transcripts[0]["source"]["channel"].as_s.should eq("email")
      transcripts[1].as_h.has_key?("source").should be_false

      segment_fields = [
        "segment_id", "seq", "status", "first_transcript_id", "last_transcript_id",
        "summary_text", "summary_tokens", "topic_title", "has_open_items", "model",
        "created_at", "sealed_at",
      ]
      segments = doc["segments"].as_a
      segments.size.should eq(2)
      segments.each do |segment|
        segment.as_h.keys.sort!.should eq(segment_fields.sort!)
        segment["status"].as_s.should eq("sealed")
        segment["created_at"].as_s.should_not be_empty
        segment["sealed_at"].as_s.should_not be_empty
      end
      segments.map(&.["seq"].as_i).should eq([1, 2])
      first_seg = segments[0]
      first_seg["segment_id"].as_s.should eq(seal1.sealed.segment_id)
      first_seg["first_transcript_id"].as_i.should eq(seal1.sealed.first_transcript_id)
      first_seg["last_transcript_id"].as_i.should eq(row2.id)
      first_seg["summary_text"].as_s.should eq("段1摘要")
      first_seg["summary_tokens"].as_i.should eq(42)
      first_seg["topic_title"].as_s.should eq("主题1")
      first_seg["has_open_items"].as_bool.should be_true
      first_seg["model"].as_s.should eq("model-x")
      second_seg = segments[1]
      second_seg["first_transcript_id"].as_i.should eq(row2.id + 1)
      second_seg["last_transcript_id"].as_i.should eq(row4.id)
      second_seg["summary_text"].raw.should be_nil
      second_seg["summary_tokens"].raw.should be_nil
      second_seg["topic_title"].raw.should be_nil
      second_seg["has_open_items"].as_bool.should be_false
      second_seg["model"].raw.should be_nil
      segments.any? { |segment| segment["status"].as_s == "open" }.should be_false

      # replay 兼容：v2 仍按既有 entries JSON 文本形状返回（不带 id/cursor）。
      entries = ::Sebas::Admin::IPC::SessionArchive.replay(archived_path, dir)
      entries.size.should eq(4)
      contents = entries.map { |entry| JSON.parse(entry.as_s) }
      contents.map(&.["content"].as_s).should eq(["段1-原文1", "段1-原文2", "段2-原文1", "段2-原文2"])
      contents[1].as_h.keys.sort!.should eq(["content", "created_at", "role"])
      contents[0]["source"]["channel"].as_s.should eq("email")
      contents[0]["sender"]["id"].as_s.should eq("v2@example.com")

      view = ::Sebas::Admin::IPC::SessionArchive.read_archive(archived_path, dir)
      view.schema_version.should eq(2)
      view.session_key.should eq(key)
      view.v2?.should be_true
      view.legacy?.should be_false
      view.segment_view?.should be_true
      view.has_segment_info?.should be_true
      view.no_segment_info?.should be_false
      view.open_segment.should be_nil
      view.segments.map(&.seq).should eq([1, 2])
      view.segments[0].summary_text.should eq("段1摘要")
      view.entries_for_seq(1).should_not be_nil
      m1210a_unwrap(view.entries_for_seq(1)).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
        .should eq(["段1-原文1", "段1-原文2"])
      m1210a_unwrap(view.entries_for_seq(2)).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
        .should eq(["段2-原文1", "段2-原文2"])
      view.entries_for_seq(99).should be_nil
      segment_views = ::Sebas::Admin::IPC::SessionArchive.replay_segments(archived_path, dir)
      segment_views.map(&.seq).should eq([1, 2])
      segment_views[0].summary_text.should eq("段1摘要")
      segment_views[1].summary_text.should be_nil
      segment_views[0].entries.size.should eq(2)
      one = ::Sebas::Admin::IPC::SessionArchive.replay_segment(archived_path, dir, 2)
      m1210a_unwrap(one).entries.size.should eq(2)
      view.to_h["open_segment"].raw.should be_nil
      view.to_h["has_open_segment"].as_bool.should be_false
      view.to_h["no_segment_info"].as_bool.should be_false
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end
