require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"
require "../../../src/platform/store/search_text"

def temp_transcript_batch_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-transcript-index-batch-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  module Platform
    module Store
      describe "会话索引批原语（M11.5-WP2 #972 存储层支撑）" do
        it "index_transcripts_batch：单事务按 id 升序至多 limit 行，只索引 user/agent 行并推进游标" do
          store = temp_transcript_batch_store("order")
          begin
            key = "agent:main:acc:email:peer1"
            store.append_transcript(key, "tool", "tool beta")
            u = store.append_transcript(key, "user", "北京开会")
            store.append_transcript(key, "assistant", "assistant skip")
            a = store.append_transcript(key, "agent", "OpenAI 发布会")
            store.append_transcript(key, "system", "system skip")
            last = store.append_transcript(key, "user", "later gamma")

            first = store.index_transcripts_batch(0_i64, limit: 3)
            first.rows.should eq(3)
            first.indexed.should eq(1)
            first.cursor.should eq(a.id - 1) # 前三条：tool / user / assistant，游标到 assistant
            first.truncated.should be_false
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(1_i64)
            body = store.db.query_one(
              "SELECT body FROM search WHERE kind = 'session' AND key = ?",
              store.transcript_search_key(key, u.id), as: String)
            body.should eq(SearchText.normalize_body("北京开会"))

            second = store.index_transcripts_batch(first.cursor, limit: 500)
            second.rows.should eq(3)
            second.indexed.should eq(2) # agent + user，system 跳过
            second.cursor.should eq(last.id)
            second.truncated.should be_false
            cursor = store.transcript_search_cursor
            cursor.version.should eq(TRANSCRIPT_SEARCH_FORMAT_VERSION)
            cursor.id.should eq(last.id)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(3_i64)
            store.search_transcripts(SearchText.to_match("发布会"), session_key: key).map(&.id).should eq([a.id])
            store.search_transcripts(SearchText.to_match("later"), session_key: key).map(&.id).should eq([last.id])
            store.search_transcripts(SearchText.to_match("tool"), session_key: key).should be_empty
            store.search_transcripts(SearchText.to_match("assistant"), session_key: key).should be_empty
            store.search_transcripts(SearchText.to_match("system"), session_key: key).should be_empty
          ensure
            store.close
          end
        end

        it "index_transcripts_batch：事务预算超时在当前行截断本批，至少处理一行保证游标前进" do
          store = temp_transcript_batch_store("budget")
          begin
            key = "agent:main:acc:email:peer1"
            rows = Array.new(3) { |i| store.append_transcript(key, "user", "budget row #{i}") }
            batch = store.index_transcripts_batch(0_i64, limit: 500, budget: 0.milliseconds)
            batch.truncated.should be_true
            batch.rows.should eq(1)
            batch.indexed.should eq(1)
            batch.cursor.should eq(rows[0].id)
            store.transcript_search_cursor.id.should eq(rows[0].id)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(1_i64)

            batched = store.index_transcripts_batch(0_i64, limit: 500)
            batched.truncated.should be_false
            batched.rows.should eq(3)
            batched.indexed.should eq(3)
            batched.cursor.should eq(rows[2].id)
          ensure
            store.close
          end
        end

        it "reset_transcript_search_index：清空 kind=session 与游标归零同事务，memory 行保留" do
          store = temp_transcript_batch_store("reset")
          begin
            key = "agent:main:acc:email:peer1"
            row = store.append_transcript(key, "user", "reset alpha")
            store.index_memory("memory", "MEMORY.md", "keep memory")
            store.index_transcripts_batch(0_i64, limit: 500)
            store.transcript_search_cursor.id.should eq(row.id)

            store.reset_transcript_search_index(2)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(0_i64)
            cursor = store.transcript_search_cursor
            cursor.version.should eq(2)
            cursor.id.should eq(0_i64)
            store.search_memory("keep").size.should eq(1)
          ensure
            store.close
          end
        end

        it "delete_transcript_search_for_session：substr 前缀等值删除指定会话索引，保留他会话与 memory 行" do
          store = temp_transcript_batch_store("delete-session")
          begin
            s1 = "agent:main:acc:email:p_1"
            s2 = "agent:main:acc:email:pX1"
            r1 = store.append_transcript(s1, "user", "delete one alpha")
            r2 = store.append_transcript(s2, "user", "delete other beta")
            store.index_memory("memory", "MEMORY.md", "delete keep memory")
            store.index_transcripts_batch(0_i64, limit: 500)

            store.db.transaction do |tx|
              store.delete_transcript_search_for_session(tx.connection, s1)
            end
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session' AND key = ?",
              store.transcript_search_key(s1, r1.id), as: Int64).should eq(0_i64)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session' AND key = ?",
              store.transcript_search_key(s2, r2.id), as: Int64).should eq(1_i64)
            store.search_transcripts(SearchText.to_match("beta"), session_key: s2).map(&.id).should eq([r2.id])
            store.search_memory("delete").size.should eq(1)
          ensure
            store.close
          end
        end
      end
    end
  end
end
