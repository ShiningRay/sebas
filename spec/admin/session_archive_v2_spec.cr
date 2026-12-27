require "spec"
require "json"
require "file_utils"
require "../../src/admin/ipc/session_query"

module Sebas
  module Admin
    module IPC
      describe "SessionArchive v2 信封与 v1 兼容回放（M12.10-WP2 #1169，E6/E7）" do
        describe "v2 段视图优先与范围原文定位" do
          it "按段 seq 范围排序并可用 transcript id 定位段范围原文" do
            dir = Path[Dir.tempdir, "sebas-m1210a-archive-admin", Random::Secure.hex(4)]
            Dir.mkdir_p(dir)
            archive = dir / "v2.json"
            begin
              File.write(archive, <<-JSON)
                {
                  "schema_version": 2,
                  "session_key": "agent:main:acc1:email:seg@example.com",
                  "transcripts": [
                    {"id": 15, "created_at": "2026-12-27T00:00:15Z", "role": "agent", "content": "seg2-row2"},
                    {"id": 10, "created_at": "2026-12-27T00:00:10Z", "role": "user", "content": "seg1-row1",
                     "source": {"channel": "email", "account": "acc1", "peer": "seg@example.com", "sender_id": "seg@example.com"}},
                    {"id": 12, "created_at": "2026-12-27T00:00:12Z", "role": "agent", "content": "seg1-row2"},
                    {"id": 13, "created_at": "2026-12-27T00:00:13Z", "role": "user", "content": "seg2-row1"}
                  ],
                  "segments": [
                    {"segment_id": "seg:a:2", "seq": 2, "status": "sealed", "first_transcript_id": 13,
                     "last_transcript_id": 15, "summary_text": "段2摘要", "summary_tokens": 20,
                     "topic_title": "主题2", "has_open_items": false, "model": "m2",
                     "created_at": "2026-12-27T00:00:13Z", "sealed_at": "2026-12-27T00:01:00Z"},
                    {"segment_id": "seg:a:1", "seq": 1, "status": "sealed", "first_transcript_id": 10,
                     "last_transcript_id": 12, "summary_text": "段1摘要", "summary_tokens": 10,
                     "topic_title": "主题1", "has_open_items": true, "model": "m1",
                     "created_at": "2026-12-27T00:00:10Z", "sealed_at": "2026-12-27T00:00:30Z"}
                  ]
                }
                JSON

              entries = SessionArchive.replay(archive.to_s, dir)
              parsed = entries.map { |entry| JSON.parse(entry.as_s) }
              parsed.map(&.["content"].as_s).should eq(["seg1-row1", "seg1-row2", "seg2-row1", "seg2-row2"])
              parsed[1].as_h.keys.sort!.should eq(["content", "created_at", "role"])
              parsed[0]["source"]["channel"].as_s.should eq("email")
              parsed[0]["sender"]["id"].as_s.should eq("seg@example.com")

              doc = SessionArchive.read_archive(archive.to_s, dir)
              doc.schema_version.should eq(2)
              doc.session_key.should eq("agent:main:acc1:email:seg@example.com")
              doc.segment_view?.should be_true
              doc.no_segment_info?.should be_false
              doc.open_segment.should be_nil
              doc.segments.map(&.seq).should eq([1, 2])
              doc.segments[0].summary_tokens.should eq(10)
              doc.segments[0].has_open_items.should be_true
              doc.segments[1].model.should eq("m2")
              doc.segments[1].sealed_at.should eq("2026-12-27T00:01:00Z")

              view1 = doc.segment_view_for(1)
              view1.should_not be_nil
              view1 = view1.as(ArchiveSegmentView)
              view1.segment.summary_text.should eq("段1摘要")
              view1.entries.map { |entry| JSON.parse(entry.as_s)["content"].as_s }.should eq(["seg1-row1", "seg1-row2"])
              view2 = doc.segment_view_for(2)
              view2 = view2.as(ArchiveSegmentView)
              view2.entries.map { |entry| JSON.parse(entry.as_s)["content"].as_s }.should eq(["seg2-row1", "seg2-row2"])

              views = SessionArchive.replay_segments(archive.to_s, dir)
              views.map(&.seq).should eq([1, 2])
              views[0].to_h["entries"].as_a.map(&.["content"].as_s).should eq(["seg1-row1", "seg1-row2"])
              SessionArchive.replay_segment(archive.to_s, dir, 2).try(&.seq).should eq(2)
              SessionArchive.replay_segment(archive.to_s, dir, 9).should be_nil

              hash = doc.to_h
              hash["schema_version"].as_i.should eq(2)
              hash["segment_view"].as_bool.should be_true
              hash["open_segment"].raw.should be_nil
              hash["has_open_segment"].as_bool.should be_false
              hash["no_segment_info"].as_bool.should be_false
              hash["segments"].as_a.size.should eq(2)
              hash["segments"].as_a[0]["entries"].as_a.map(&.["content"].as_s).should eq(["seg1-row1", "seg1-row2"])
            ensure
              FileUtils.rm_rf(dir)
            end
          end

          it "v2 夹具缺 transcript id 时按段首连续基准退化定位（段范围仍可定位）" do
            dir = Path[Dir.tempdir, "sebas-m1210a-archive-noid", Random::Secure.hex(4)]
            Dir.mkdir_p(dir)
            archive = dir / "v2-noid.json"
            begin
              File.write(archive, <<-JSON)
                {
                  "schema_version": 2,
                  "session_key": "agent:main:acc1:email:noid@example.com",
                  "transcripts": [
                    {"created_at": "2026-12-27T00:00:01Z", "role": "user", "content": "a1"},
                    {"created_at": "2026-12-27T00:00:02Z", "role": "agent", "content": "a2"},
                    {"created_at": "2026-12-27T00:00:03Z", "role": "user", "content": "b1"},
                    {"created_at": "2026-12-27T00:00:04Z", "role": "agent", "content": "b2"}
                  ],
                  "segments": [
                    {"segment_id": "seg:n:1", "seq": 1, "status": "sealed", "first_transcript_id": 1,
                     "last_transcript_id": 2, "summary_text": "A", "summary_tokens": null,
                     "topic_title": null, "has_open_items": false, "model": null,
                     "created_at": "2026-12-27T00:00:01Z", "sealed_at": "2026-12-27T00:00:02Z"},
                    {"segment_id": "seg:n:2", "seq": 2, "status": "sealed", "first_transcript_id": 3,
                     "last_transcript_id": 4, "summary_text": "B", "summary_tokens": null,
                     "topic_title": null, "has_open_items": false, "model": null,
                     "created_at": "2026-12-27T00:00:03Z", "sealed_at": "2026-12-27T00:00:04Z"}
                  ]
                }
                JSON
              doc = SessionArchive.read_archive(archive.to_s, dir)
              doc.segment_view?.should be_true
              doc.segments.map(&.seq).should eq([1, 2])
              doc.entries_for_seq(1).should_not be_nil
              doc.entries_for_seq(1).as(Array(JSON::Any)).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
                .should eq(["a1", "a2"])
              doc.entries_for_seq(2).as(Array(JSON::Any)).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
                .should eq(["b1", "b2"])
              SessionArchive.replay(archive.to_s, dir).map { |entry| JSON.parse(entry.as_s)["content"].as_s }
                .should eq(["a1", "a2", "b1", "b2"])
            ensure
              FileUtils.rm_rf(dir)
            end
          end
        end

        describe "v1/v2 退化与无段信息显式标记" do
          it "v1 旧裸数组整份回放，read_archive 显式标记无段信息；v2 空 segments 同样退化标记" do
            dir = Path[Dir.tempdir, "sebas-m1210a-archive-legacy", Random::Secure.hex(4)]
            Dir.mkdir_p(dir)
            v1 = dir / "v1.json"
            v2_empty = dir / "v2-empty.json"
            begin
              File.write(v1, <<-JSON)
                [
                  {"created_at": "2026-01-02T00:00:00Z", "role": "user", "content": "v1-later"},
                  {"created_at": "2026-01-01T00:00:00Z", "role": "assistant", "content": "v1-first"}
                ]
                JSON
              entries = SessionArchive.replay(v1.to_s, dir)
              entries.map { |entry| JSON.parse(entry.as_s)["content"].as_s }.should eq(["v1-later", "v1-first"])
              legacy = SessionArchive.read_archive(v1.to_s, dir)
              legacy.schema_version.should eq(1)
              legacy.legacy?.should be_true
              legacy.v2?.should be_false
              legacy.session_key.should be_nil
              legacy.segments.should be_empty
              legacy.no_segment_info?.should be_true
              legacy.has_segment_info?.should be_false
              legacy.segment_view?.should be_false
              legacy.open_segment.should be_nil
              SessionArchive.replay_segments(v1.to_s, dir).should be_empty
              legacy.to_h["no_segment_info"].as_bool.should be_true
              legacy.to_h["legacy"].as_bool.should be_true

              File.write(v2_empty, <<-JSON)
                {
                  "schema_version": 2,
                  "session_key": "agent:main:acc1:email:empty@example.com",
                  "transcripts": [
                    {"id": 1, "created_at": "2026-12-27T00:00:00Z", "role": "user", "content": "only-row"}
                  ],
                  "segments": []
                }
                JSON
              doc = SessionArchive.read_archive(v2_empty.to_s, dir)
              doc.v2?.should be_true
              doc.segments.should be_empty
              doc.no_segment_info?.should be_true
              doc.segment_view?.should be_false
              doc.open_segment.should be_nil
              doc.to_h["no_segment_info"].as_bool.should be_true
              SessionArchive.replay(v2_empty.to_s, dir).size.should eq(1)
              SessionArchive.replay_segments(v2_empty.to_s, dir).should be_empty
            ensure
              FileUtils.rm_rf(dir)
            end
          end
        end

        describe "非法 v2 信封一律 ArchiveUnavailable" do
          it "缺必填/未知版本/字段类型或闭集非法/段范围非法/非对象顶层均拒绝" do
            dir = Path[Dir.tempdir, "sebas-m1210a-archive-invalid", Random::Secure.hex(4)]
            Dir.mkdir_p(dir)
            begin
              valid_segment = {
                "segment_id"          => JSON::Any.new("seg:i:1"),
                "seq"                 => JSON::Any.new(1_i64),
                "status"              => JSON::Any.new("sealed"),
                "first_transcript_id" => JSON::Any.new(1_i64),
                "last_transcript_id"  => JSON::Any.new(1_i64),
                "summary_text"        => JSON::Any.new("s"),
                "summary_tokens"      => JSON::Any.new(1_i64),
                "topic_title"         => JSON::Any.new("t"),
                "has_open_items"      => JSON::Any.new(false),
                "model"               => JSON::Any.new("m"),
                "created_at"          => JSON::Any.new("2026-12-27T00:00:00Z"),
                "sealed_at"           => JSON::Any.new("2026-12-27T00:00:01Z"),
              }
              valid_transcript = {
                "id"         => JSON::Any.new(1_i64),
                "created_at" => JSON::Any.new("2026-12-27T00:00:00Z"),
                "role"       => JSON::Any.new("user"),
                "content"    => JSON::Any.new("row"),
              }
              valid = {
                "schema_version" => JSON::Any.new(2_i64),
                "session_key"    => JSON::Any.new("agent:main:acc1:email:bad@example.com"),
                "transcripts"    => JSON::Any.new([JSON::Any.new(valid_transcript)]),
                "segments"       => JSON::Any.new([JSON::Any.new(valid_segment)]),
              }

              variants = [] of JSON::Any
              variants << JSON::Any.new(3_i64)
              variants << JSON::Any.new("just a string")
              variants << JSON::Any.new({"not" => JSON::Any.new("an envelope")})

              no_schema = valid.dup
              no_schema.delete("schema_version")
              variants << JSON::Any.new(no_schema)
              bad_schema = valid.dup
              bad_schema["schema_version"] = JSON::Any.new(3_i64)
              variants << JSON::Any.new(bad_schema)
              bad_schema_text = valid.dup
              bad_schema_text["schema_version"] = JSON::Any.new("2")
              variants << JSON::Any.new(bad_schema_text)

              no_key = valid.dup
              no_key.delete("session_key")
              variants << JSON::Any.new(no_key)
              blank_key = valid.dup
              blank_key["session_key"] = JSON::Any.new("  ")
              variants << JSON::Any.new(blank_key)
              bad_key_type = valid.dup
              bad_key_type["session_key"] = JSON::Any.new(1_i64)
              variants << JSON::Any.new(bad_key_type)

              no_transcripts = valid.dup
              no_transcripts.delete("transcripts")
              variants << JSON::Any.new(no_transcripts)
              bad_transcripts_type = valid.dup
              bad_transcripts_type["transcripts"] = JSON::Any.new("nope")
              variants << JSON::Any.new(bad_transcripts_type)
              bad_transcript = valid_transcript.dup
              bad_transcript.delete("content")
              variants << JSON::Any.new(valid.merge({"transcripts" => JSON::Any.new([JSON::Any.new(bad_transcript)])}))
              bad_transcript_id = valid_transcript.dup
              bad_transcript_id["id"] = JSON::Any.new("1")
              variants << JSON::Any.new(valid.merge({"transcripts" => JSON::Any.new([JSON::Any.new(bad_transcript_id)])}))

              no_segments = valid.dup
              no_segments.delete("segments")
              variants << JSON::Any.new(no_segments)
              bad_segments_type = valid.dup
              bad_segments_type["segments"] = JSON::Any.new("nope")
              variants << JSON::Any.new(bad_segments_type)

              %w[segment_id seq status first_transcript_id last_transcript_id created_at].each do |required|
                bad_seg = valid_segment.dup
                bad_seg.delete(required)
                variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_seg)])}))
              end
              extra_seg = valid_segment.dup
              extra_seg["extra"] = JSON::Any.new(1_i64)
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(extra_seg)])}))
              bad_status = valid_segment.dup
              bad_status["status"] = JSON::Any.new("archived")
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_status)])}))
              bad_first = valid_segment.dup
              bad_first["first_transcript_id"] = JSON::Any.new(0_i64)
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_first)])}))
              bad_last = valid_segment.dup
              bad_last["last_transcript_id"] = JSON::Any.new(-1_i64)
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_last)])}))
              bad_range = valid_segment.dup
              bad_range["first_transcript_id"] = JSON::Any.new(5_i64)
              bad_range["last_transcript_id"] = JSON::Any.new(1_i64)
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_range)])}))
              bad_tokens = valid_segment.dup
              bad_tokens["summary_tokens"] = JSON::Any.new("many")
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_tokens)])}))
              bad_open = valid_segment.dup
              bad_open["has_open_items"] = JSON::Any.new("yes")
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(bad_open)])}))
              dup_seq = valid_segment.dup
              dup_seq["segment_id"] = JSON::Any.new("seg:i:dup")
              variants << JSON::Any.new(valid.merge({"segments" => JSON::Any.new([JSON::Any.new(valid_segment), JSON::Any.new(dup_seq)])}))

              variants.each_with_index do |variant, index|
                path = dir / "invalid-#{index}.json"
                File.write(path, variant.to_json)
                ex = expect_raises(ArchiveUnavailable) do
                  SessionArchive.replay(path.to_s, dir)
                end
                ex.message.to_s.should eq("archive file missing or corrupted: #{path}")
                expect_raises(ArchiveUnavailable) do
                  SessionArchive.read_archive(path.to_s, dir)
                end
              end
            ensure
              FileUtils.rm_rf(dir)
            end
          end
        end
      end
    end
  end
end
