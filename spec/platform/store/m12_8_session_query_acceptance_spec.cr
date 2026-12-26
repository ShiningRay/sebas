# frozen_string_literal: true

# spec-external-ok: M12.8-WP3 独立验收，仅临时目录与临时 SQLite；不访问外部网络。
require "spec"
require "file_utils"
require "../../../src/platform/store/store"

def m128_query_env : {::Sebas::Platform::Store::Store, Path}
  dir = Path[Dir.tempdir, "sebas-m128-query-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  {store, dir}
end

def m128_query_ts(base : ::Time, offset_seconds : Int64) : String
  (base + offset_seconds.seconds).to_rfc3339(fraction_digits: 9)
end

def m128_insert_session(store : ::Sebas::Platform::Store::Store, key : String,
                        kind : String, status : String, fork_id : String?,
                        last_active_at : String) : Nil
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', ?, ?, ?, ?, ?)", key, kind, fork_id, status, last_active_at, last_active_at)
end

def m128_insert_segment(store : ::Sebas::Platform::Store::Store, segment_id : String,
                        key : String, seq : Int64, status : String, first_id : Int64,
                        last_id : Int64, sealed_at : String?) : Nil
  store.db.exec(
    "INSERT INTO session_topic_segments " \
    "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    segment_id, key, seq, status, first_id, last_id, m128_query_ts(::Time.utc, -86_400_i64), sealed_at)
end

module Sebas
  module Platform
    module Store
      describe "M12.8-WP3 sessions.list 字段聚合验收（#1162 E5/E6）" do
        it "SessionQueryRow 所有路径：无 sealed 段 0/null、有 sealed 段 COUNT/MAX、open 不计、fork_id 不变" do
          store, dir = m128_query_env
          begin
            base = ::Time.utc
            multi_key = "agent:main:acc-m128-multi:email:p1"
            none_key = "agent:main:acc-m128-none:email:p2"
            dormant_key = "agent:main:acc-m128-dormant:email:p3"
            archived_key = "agent:main:acc-m128-archived:email:p4"
            fork_key = "agent:main:internal:fork:fork:m128f1:1"
            implicit_none = "agent:main:acc-m128-implicit:email:p5"
            implicit_sealed = "agent:main:acc-m128-implicit2:email:p6"
            multi_first = m128_query_ts(base, -7200_i64)
            multi_second = m128_query_ts(base, -3600_i64)
            multi_future_open = m128_query_ts(base, 3600_i64)
            dormant_sealed = m128_query_ts(base, -10_800_i64)
            archived_sealed = m128_query_ts(base, -14_400_i64)
            fork_sealed = m128_query_ts(base, -1800_i64)
            implicit_sealed_at = m128_query_ts(base, -900_i64)

            m128_insert_session(store, multi_key, "user", "active", nil, m128_query_ts(base, -300_i64))
            m128_insert_session(store, none_key, "user", "active", nil, m128_query_ts(base, -400_i64))
            m128_insert_session(store, dormant_key, "user", "dormant", nil, m128_query_ts(base, -500_i64))
            m128_insert_session(store, archived_key, "user", "archived", nil, m128_query_ts(base, -600_i64))
            m128_insert_session(store, fork_key, "fork_child", "active", "fork:m128f1",
              m128_query_ts(base, -700_i64))
            m128_insert_segment(store, "seg:m128:1", multi_key, 1_i64, "sealed", 1_i64, 1_i64, multi_first)
            m128_insert_segment(store, "seg:m128:2", multi_key, 2_i64, "sealed", 2_i64, 2_i64, multi_second)
            m128_insert_segment(store, "seg:m128:3", multi_key, 3_i64, "open", 3_i64, 0_i64, multi_future_open)
            m128_insert_segment(store, "seg:m128:4", dormant_key, 1_i64, "sealed", 1_i64, 1_i64, dormant_sealed)
            m128_insert_segment(store, "seg:m128:5", archived_key, 1_i64, "sealed", 1_i64, 1_i64, archived_sealed)
            m128_insert_segment(store, "seg:m128:6", fork_key, 1_i64, "sealed", 1_i64, 1_i64, fork_sealed)

            store.append_transcript(implicit_none, "user", "implicit only")
            store.append_transcript(implicit_sealed, "user", "implicit sealed")
            m128_insert_segment(store, "seg:m128:7", implicit_sealed, 1_i64, "sealed", 1_i64, 1_i64,
              implicit_sealed_at)

            rows = store.session_query_rows
            multi = rows.find! { |row| row.session_key == multi_key }
            multi.sealed_segment_count.should eq(2_i64)
            multi.last_sealed_at.should eq(multi_second)
            multi.sealed_segment_count.should_not eq(3_i64)

            none = rows.find! { |row| row.session_key == none_key }
            none.sealed_segment_count.should eq(0_i64)
            none.last_sealed_at.should be_nil

            dormant = rows.find! { |row| row.session_key == dormant_key }
            dormant.sealed_segment_count.should eq(1_i64)
            dormant.last_sealed_at.should eq(dormant_sealed)

            archived = rows.find! { |row| row.session_key == archived_key }
            archived.sealed_segment_count.should eq(1_i64)
            archived.last_sealed_at.should eq(archived_sealed)

            fork = rows.find! { |row| row.session_key == fork_key }
            fork.fork_id.should eq("fork:m128f1")
            fork.kind.should eq("fork_child")
            fork.sealed_segment_count.should eq(1_i64)
            fork.last_sealed_at.should eq(fork_sealed)

            implicit = rows.find! { |row| row.session_key == implicit_none }
            implicit.kind.should eq("user")
            implicit.status.should eq("active")
            implicit.conversation_type.should eq("unknown")
            implicit.fork_id.should be_nil
            implicit.sealed_segment_count.should eq(0_i64)
            implicit.last_sealed_at.should be_nil

            implicit2 = rows.find! { |row| row.session_key == implicit_sealed }
            implicit2.fork_id.should be_nil
            implicit2.sealed_segment_count.should eq(1_i64)
            implicit2.last_sealed_at.should eq(implicit_sealed_at)

            single = store.session_query_row(multi_key).should_not be_nil
            single.sealed_segment_count.should eq(2_i64)
            single.last_sealed_at.should eq(multi_second)
            plain = store.session_query_row(none_key).should_not be_nil
            plain.sealed_segment_count.should eq(0_i64)
            plain.last_sealed_at.should be_nil

            legacy = SessionQueryRow.new(
              "legacy:m128", "main", "user", "active", m128_query_ts(base, -10_i64), nil, nil, "unknown")
            legacy.sealed_segment_count.should eq(0_i64)
            legacy.last_sealed_at.should be_nil
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "E8 无新增覆盖索引；聚合计划复用既有 session_key 索引前缀" do
          store, dir = m128_query_env
          begin
            index_rows = [] of Tuple(String, String?)
            store.db.query(
              "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name = 'session_topic_segments' ORDER BY name"
            ) do |result_set|
              result_set.each do
                index_rows << {result_set.read(String), result_set.read(String?)}
              end
            end
            names = index_rows.map(&.[0])
            named = names.select(&.starts_with?("idx_"))
            named.sort!.should eq([
              "idx_session_topic_segments_open",
              "idx_session_topic_segments_session_last",
              "idx_session_topic_segments_session_seq",
            ])
            names.any?(&.includes?("sealed_at")).should be_false
            index_rows.any? { |(_, sql)| !sql.nil? && sql.includes?("sealed_at") }.should be_false

            plan = [] of String
            sql = "EXPLAIN QUERY PLAN SELECT sessions.session_key, " \
                  "(SELECT COUNT(*) FROM session_topic_segments seg " \
                  "INDEXED BY idx_session_topic_segments_session_seq " \
                  "WHERE seg.session_key = sessions.session_key AND seg.status = 'sealed') AS sealed_segment_count, " \
                  "(SELECT MAX(seg.sealed_at) FROM session_topic_segments seg " \
                  "INDEXED BY idx_session_topic_segments_session_seq " \
                  "WHERE seg.session_key = sessions.session_key AND seg.status = 'sealed') AS last_sealed_at " \
                  "FROM sessions"
            store.db.query(sql) do |result_set|
              result_set.each do
                result_set.read(Int64)
                result_set.read(Int64)
                result_set.read(Int64)
                plan << result_set.read(String)
              end
            end
            joined = plan.join("\n")
            joined.should contain("idx_session_topic_segments_session_seq")
            plan.size.should be >= 2
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end
      end
    end
  end
end
