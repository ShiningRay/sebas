require "spec"
require "json"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/admin/ipc/session_query"

def m1170a_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

private def m1170a_write(path : Path, content : String) : Path
  File.write(path, content)
  path
end

describe "M12.10-WP3 归档 v1/v2 兼容独立验收（#1170，E5–E7 No-Go 对照）" do
  it "E5/E6/E7 GC v2 导出完整段行/open 封口/段视图回放/SQLite 段行保留/v1 兼容" do
    dir = Path[Dir.tempdir, "sebas-m1170a-archive", Random::Secure.hex(4)]
    FileUtils.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
    begin
      key = "agent:main:acc1:email:wp3-archive@example.com"
      lifecycle.touch(key, "main", "user")
      source = ::Sebas::Platform::Bus::MessageSource.new("email", "acc1", "wp3-archive@example.com", "direct", "wp3-archive@example.com", nil)
      row1 = store.append_transcript(key, "user", "段1-原文1", source)
      row2 = store.append_transcript(key, "agent", "段1-原文2")
      seal = m1170a_unwrap(store.seal_topic_segment(key, row2.id,
        ::Sebas::Platform::Store::TopicSegmentSummary.new("段1摘要", 33, "主题1", true, "model-wp3")))
      m1170a_unwrap(store.ensure_open_topic_segment(key))
      row3 = store.append_transcript(key, "user", "段2-原文1")
      row4 = store.append_transcript(key, "agent", "段2-原文2")
      lifecycle.archive(key).should be_true
      store.open_topic_segment(key).should be_nil
      lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: true).should eq(1)
      archived_path = m1170a_unwrap(m1170a_unwrap(lifecycle.get(key)).archived_path)
      File.exists?(archived_path).should be_true
      store.transcripts(key).should be_empty
      store.sealed_topic_segments(key, 10).map(&.seq).should eq([2, 1])
      store.open_topic_segment(key).should be_nil
      lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: true).should eq(0)

      doc = JSON.parse(File.read(archived_path))
      doc.as_h.keys.sort!.should eq(["schema_version", "segments", "session_key", "transcripts"])
      doc["schema_version"].as_i.should eq(2)
      doc["session_key"].as_s.should eq(key)
      transcripts = doc["transcripts"].as_a
      transcripts.size.should eq(4)
      transcripts.map(&.["id"].as_i).should eq([row1.id, row2.id, row3.id, row4.id])
      transcripts.map(&.["content"].as_s).should eq(["段1-原文1", "段1-原文2", "段2-原文1", "段2-原文2"])
      transcripts[0]["source"]["channel"].as_s.should eq("email")
      transcripts[1].as_h.has_key?("source").should be_false
      transcripts.each do |entry|
        %w[id created_at role content].each { |field| entry.as_h.has_key?(field).should be_true }
      end

      field_set = [
        "segment_id", "seq", "status", "first_transcript_id", "last_transcript_id",
        "summary_text", "summary_tokens", "topic_title", "has_open_items", "model",
        "created_at", "sealed_at",
      ]
      segments = doc["segments"].as_a
      segments.size.should eq(2)
      segments.each do |segment|
        segment.as_h.keys.sort!.should eq(field_set.sort!)
        segment["status"].as_s.should eq("sealed")
      end
      segments.map(&.["seq"].as_i).should eq([1, 2])
      segments[0]["segment_id"].as_s.should eq(seal.sealed.segment_id)
      segments[0]["summary_text"].as_s.should eq("段1摘要")
      segments[0]["summary_tokens"].as_i.should eq(33)
      segments[0]["topic_title"].as_s.should eq("主题1")
      segments[0]["has_open_items"].as_bool.should be_true
      segments[0]["model"].as_s.should eq("model-wp3")
      segments[1]["summary_text"].raw.should be_nil
      segments[1]["last_transcript_id"].as_i.should eq(row4.id)
      segments.any? { |segment| segment["status"].as_s == "open" }.should be_false

      entries = ::Sebas::Admin::IPC::SessionArchive.replay(archived_path, dir)
      contents = entries.map { |entry| JSON.parse(entry.as_s) }
      contents.map(&.["content"].as_s).should eq(["段1-原文1", "段1-原文2", "段2-原文1", "段2-原文2"])
      contents[1].as_h.keys.sort!.should eq(["content", "created_at", "role"])
      contents[0]["sender"]["id"].as_s.should eq("wp3-archive@example.com")
      view = ::Sebas::Admin::IPC::SessionArchive.read_archive(archived_path, dir)
      view.schema_version.should eq(2)
      view.segment_view?.should be_true
      view.no_segment_info?.should be_false
      view.open_segment.should be_nil
      view.to_h["has_open_segment"].as_bool.should be_false
      view.segments.map(&.summary_text).should eq(["段1摘要", nil])
      m1170a_unwrap(view.entries_for_seq(1)).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
        .should eq(["段1-原文1", "段1-原文2"])
      m1170a_unwrap(view.entries_for_seq(2)).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
        .should eq(["段2-原文1", "段2-原文2"])
      views = ::Sebas::Admin::IPC::SessionArchive.replay_segments(archived_path, dir)
      views.map(&.seq).should eq([1, 2])
      views[0].entries.size.should eq(2)
      ::Sebas::Admin::IPC::SessionArchive.replay_segment(archived_path, dir, 2).try(&.seq).should eq(2)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E6 退化与 No-Go：只剩 sealed 段无 open 不报错；v1 旧归档仍可回放；v2 段视图不丢段" do
    dir = Path[Dir.tempdir, "sebas-m1170a-archive-fixtures", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    now = Time.utc.to_rfc3339(fraction_digits: 9)
    begin
      # v2 只剩 sealed 段（无 open 标记/无 open 段，不报错）+ 全局 id 有间隔时仍精确定位。
      sealed_only = <<-JSON
        {
          "schema_version": 2,
          "session_key": "agent:main:acc1:email:wp3-sealed@example.com",
          "transcripts": [
            {"id": 101, "created_at": "#{now}", "role": "user", "content": "s1-a"},
            {"id": 103, "created_at": "#{now}", "role": "agent", "content": "s1-b"},
            {"id": 105, "created_at": "#{now}", "role": "user", "content": "s2-a"},
            {"id": 108, "created_at": "#{now}", "role": "agent", "content": "s2-b"}
          ],
          "segments": [
            {"segment_id": "seg:wp3:1", "seq": 1, "status": "sealed", "first_transcript_id": 101,
             "last_transcript_id": 103, "summary_text": "S1", "summary_tokens": 5,
             "topic_title": "T1", "has_open_items": false, "model": "m",
             "created_at": "#{now}", "sealed_at": "#{now}"},
            {"segment_id": "seg:wp3:2", "seq": 2, "status": "sealed", "first_transcript_id": 105,
             "last_transcript_id": 108, "summary_text": "S2", "summary_tokens": 6,
             "topic_title": "T2", "has_open_items": true, "model": "m",
             "created_at": "#{now}", "sealed_at": "#{now}"}
          ]
        }
        JSON
      sealed_path = m1170a_write(dir / "sealed-only.json", sealed_only)
      doc = ::Sebas::Admin::IPC::SessionArchive.read_archive(sealed_path.to_s, dir)
      doc.segment_view?.should be_true
      doc.open_segment.should be_nil
      doc.to_h["has_open_segment"].as_bool.should be_false
      doc.no_segment_info?.should be_false
      doc.segments.size.should eq(2)
      total_segment_entries = doc.segment_views.sum(&.entries.size)
      total_segment_entries.should eq(4)
      m1170a_unwrap(doc.entries_for_seq(1)).map { |e| JSON.parse(e.as_s)["content"].as_s }.should eq(["s1-a", "s1-b"])
      m1170a_unwrap(doc.entries_for_seq(2)).map { |e| JSON.parse(e.as_s)["content"].as_s }.should eq(["s2-a", "s2-b"])
      replayed = ::Sebas::Admin::IPC::SessionArchive.replay(sealed_path.to_s, dir)
      replayed.map { |e| JSON.parse(e.as_s)["content"].as_s }.should eq(["s1-a", "s1-b", "s2-a", "s2-b"])
      doc.entries.size.should eq(4)

      # v1 旧裸数组整份回放（No-Go：「v1 旧归档不可回放」不得复现）。
      v1_content = <<-JSON
        [
          {"created_at": "#{now}", "role": "user", "content": "legacy-1"},
          {"created_at": "#{now}", "role": "assistant", "content": "legacy-2",
           "source": {"channel": "email", "account": "acc1", "peer": "legacy@example.com", "sender_id": "legacy@example.com"}}
        ]
        JSON
      v1_path = m1170a_write(dir / "v1.json", v1_content)
      v1_entries = ::Sebas::Admin::IPC::SessionArchive.replay(v1_path.to_s, dir)
      v1_entries.size.should eq(2)
      JSON.parse(v1_entries[0].as_s)["content"].as_s.should eq("legacy-1")
      parsed_v1 = JSON.parse(v1_entries[1].as_s)
      parsed_v1["content"].as_s.should eq("legacy-2")
      parsed_v1["sender"]["id"].as_s.should eq("legacy@example.com")
      legacy = ::Sebas::Admin::IPC::SessionArchive.read_archive(v1_path.to_s, dir)
      legacy.legacy?.should be_true
      legacy.segments.should be_empty
      legacy.no_segment_info?.should be_true
      legacy.to_h["no_segment_info"].as_bool.should be_true
      ::Sebas::Admin::IPC::SessionArchive.replay_segments(v1_path.to_s, dir).should be_empty

      # v2 空 segments：显式无段信息标记 + 整份 transcripts 回放。
      empty_segments = <<-JSON
        {"schema_version": 2, "session_key": "agent:main:acc1:email:wp3-empty@example.com",
         "transcripts": [{"id": 1, "created_at": "#{now}", "role": "user", "content": "only"}],
         "segments": []}
        JSON
      empty_path = m1170a_write(dir / "v2-empty.json", empty_segments)
      empty = ::Sebas::Admin::IPC::SessionArchive.read_archive(empty_path.to_s, dir)
      empty.segments.should be_empty
      empty.no_segment_info?.should be_true
      empty.segment_view?.should be_false
      empty.open_segment.should be_nil
      ::Sebas::Admin::IPC::SessionArchive.replay(empty_path.to_s, dir).size.should eq(1)

      # v2 原始顺序与段顺序不同：段视图回放仍按段 seq/范围原文顺序（不丢条目）。
      reordered = <<-JSON
        {"schema_version": 2, "session_key": "agent:main:acc1:email:wp3-order@example.com",
         "transcripts": [
           {"id": 2, "created_at": "#{now}", "role": "agent", "content": "seg1-b"},
           {"id": 1, "created_at": "#{now}", "role": "user", "content": "seg1-a"}
         ],
         "segments": [
           {"segment_id": "seg:wp3:o1", "seq": 1, "status": "sealed", "first_transcript_id": 1,
            "last_transcript_id": 2, "summary_text": "O1", "summary_tokens": 1,
            "topic_title": "O", "has_open_items": false, "model": null,
            "created_at": "#{now}", "sealed_at": "#{now}"}
         ]}
        JSON
      order_path = m1170a_write(dir / "v2-order.json", reordered)
      ordered = ::Sebas::Admin::IPC::SessionArchive.replay(order_path.to_s, dir)
      ordered.map { |e| JSON.parse(e.as_s)["content"].as_s }.should eq(["seg1-a", "seg1-b"])
      order_doc = ::Sebas::Admin::IPC::SessionArchive.read_archive(order_path.to_s, dir)
      order_doc.segments.size.should eq(1)
      order_doc.entries.size.should eq(2)
      order_doc.segment_views.sum(&.entries.size).should eq(2)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "E6/E7 非法/缺必填/未知版本归档仍 ArchiveUnavailable；v1 坏数组仍拒绝" do
    dir = Path[Dir.tempdir, "sebas-m1170a-archive-invalid", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    now = Time.utc.to_rfc3339(fraction_digits: 9)
    begin
      segment = {
        "segment_id"          => JSON::Any.new("seg:wp3:i1"),
        "seq"                 => JSON::Any.new(1_i64),
        "status"              => JSON::Any.new("sealed"),
        "first_transcript_id" => JSON::Any.new(1_i64),
        "last_transcript_id"  => JSON::Any.new(1_i64),
        "summary_text"        => JSON::Any.new("s"),
        "summary_tokens"      => JSON::Any.new(1_i64),
        "topic_title"         => JSON::Any.new("t"),
        "has_open_items"      => JSON::Any.new(false),
        "model"               => JSON::Any.new("m"),
        "created_at"          => JSON::Any.new(now),
        "sealed_at"           => JSON::Any.new(now),
      }
      transcript = {
        "id"         => JSON::Any.new(1_i64),
        "created_at" => JSON::Any.new(now),
        "role"       => JSON::Any.new("user"),
        "content"    => JSON::Any.new("row"),
      }
      valid = {
        "schema_version" => JSON::Any.new(2_i64),
        "session_key"    => JSON::Any.new("agent:main:acc1:email:wp3-bad@example.com"),
        "transcripts"    => JSON::Any.new([JSON::Any.new(transcript)]),
        "segments"       => JSON::Any.new([JSON::Any.new(segment)]),
      }
      variants = [] of JSON::Any
      variants << JSON::Any.new({"not" => JSON::Any.new("an archive")})
      variants << JSON::Any.new(3_i64)
      no_version = valid.dup
      no_version.delete("schema_version")
      variants << JSON::Any.new(no_version)
      bad_version = valid.dup
      bad_version["schema_version"] = JSON::Any.new(99_i64)
      variants << JSON::Any.new(bad_version)
      no_key = valid.dup
      no_key.delete("session_key")
      variants << JSON::Any.new(no_key)
      no_transcripts = valid.dup
      no_transcripts.delete("transcripts")
      variants << JSON::Any.new(no_transcripts)
      no_segments = valid.dup
      no_segments.delete("segments")
      variants << JSON::Any.new(no_segments)
      bad_transcript = transcript.dup
      bad_transcript.delete("content")
      variants << JSON::Any.new(valid.merge({"transcripts" => JSON::Any.new([JSON::Any.new(bad_transcript)])}))
      missing_seg_field = segment.dup
      missing_seg_field.delete("segment_id")
      variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(missing_seg_field)])}))
      extra_seg_field = segment.dup
      extra_seg_field["unexpected"] = JSON::Any.new(1_i64)
      variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(extra_seg_field)])}))
      bad_status = segment.dup
      bad_status["status"] = JSON::Any.new("dormant")
      variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_status)])}))
      bad_range = segment.dup
      bad_range["first_transcript_id"] = JSON::Any.new(5_i64)
      bad_range["last_transcript_id"] = JSON::Any.new(1_i64)
      variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_range)])}))
      dup_seg = segment.dup
      dup_seg["segment_id"] = JSON::Any.new("seg:wp3:i2")
      variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(segment), JSON::Any.new(dup_seg)])}))

      variants.each_with_index do |variant, index|
        path = dir / "invalid-#{index}.json"
        File.write(path, variant.to_json)
        expect_raises(::Sebas::Admin::IPC::ArchiveUnavailable) do
          ::Sebas::Admin::IPC::SessionArchive.replay(path.to_s, dir)
        end
        expect_raises(::Sebas::Admin::IPC::ArchiveUnavailable) do
          ::Sebas::Admin::IPC::SessionArchive.read_archive(path.to_s, dir)
        end
      end
      bad_v1 = m1170a_write(dir / "bad-v1.json", %([{"created_at":"#{now}","role":"user"}]))
      expect_raises(::Sebas::Admin::IPC::ArchiveUnavailable) do
        ::Sebas::Admin::IPC::SessionArchive.replay(bad_v1.to_s, dir)
      end
      expect_raises(::Sebas::Admin::IPC::ArchiveUnavailable) do
        ::Sebas::Admin::IPC::SessionArchive.read_archive(bad_v1.to_s, dir)
      end
      missing_file = dir / "missing-file.json"
      expect_raises(::Sebas::Admin::IPC::ArchiveUnavailable) do
        ::Sebas::Admin::IPC::SessionArchive.replay(missing_file.to_s, dir)
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
