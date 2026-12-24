require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"
require "../../../src/platform/store/search_text"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/sessions/search/transcript_indexer"

def ix_gc_env(name : String) : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-transcript-search-gc-spec", name]
  FileUtils.rm_rf(dir)
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

module Sebas
  module Sessions
    module Search
      describe "会话 GC 与全文索引同事务清理（M11.5-WP2 #972，契约 §4.5 / E12）" do
        it "E12 gc_archived：同一事务删除该会话 transcripts 与索引行，保留他会话与 memory 行" do
          store, lifecycle, dir = ix_gc_env("gc-clear")
          begin
            key = "agent:main:acc:email:carol@example.com"
            other = "agent:main:acc:email:dave@example.com"
            row = store.append_transcript(key, "user", "gc clear 北京")
            store.append_transcript(key, "agent", "gc clear reply")
            other_row = store.append_transcript(other, "user", "gc keep other")
            store.index_memory("memory", "MEMORY.md", "gc keep memory")
            TranscriptIndexer.new(store).drain

            store.search_transcripts(Platform::Store::SearchText.to_match("北京"), session_key: key).map(&.id).should eq([row.id])
            lifecycle.touch(key, "main", "user")
            lifecycle.archive(key).should be_true

            archive_dir = dir / "archive"
            lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true).should eq(1)
            store.transcripts(key).should be_empty
            prefix = "#{key}:"
            store.db.query_one(
              "SELECT COUNT(*) FROM search WHERE kind = 'session' AND substr(key, 1, ?) = ?",
              prefix.size, prefix, as: Int64).should eq(0_i64)
            store.search_transcripts(Platform::Store::SearchText.to_match("北京")).should be_empty
            store.search_transcripts(Platform::Store::SearchText.to_match("reply")).should be_empty
            store.search_transcripts(Platform::Store::SearchText.to_match("other"), session_key: other).map(&.id).should eq([other_row.id])
            store.search_memory("memory").size.should eq(1)
          ensure
            store.close
          end
        end

        it "E12 archive_confirm 闸：false 不删 transcripts 也不动索引行" do
          store, lifecycle, dir = ix_gc_env("gc-confirm")
          begin
            key = "agent:main:acc:email:erin@example.com"
            row = store.append_transcript(key, "user", "gc confirm keep")
            TranscriptIndexer.new(store).drain
            lifecycle.touch(key, "main", "user")
            lifecycle.archive(key).should be_true

            lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: false).should eq(0)
            store.transcripts(key).size.should eq(1)
            store.search_transcripts(Platform::Store::SearchText.to_match("confirm"), session_key: key).map(&.id).should eq([row.id])
          ensure
            store.close
          end
        end

        it "E12 GC 事务回滚时索引行与 transcripts 一并保留" do
          store, lifecycle, dir = ix_gc_env("gc-rollback")
          begin
            key = "agent:main:acc:email:frank@example.com"
            row = store.append_transcript(key, "user", "gc rollback 北京")
            store.append_transcript(key, "agent", "gc retain reply")
            TranscriptIndexer.new(store).drain
            lifecycle.touch(key, "main", "user")
            lifecycle.archive(key).should be_true

            # 注入 UPDATE sessions 失败：事务内已执行 DELETE transcripts 与索引删除，
            # 事务回滚后两者必须一并保留。
            store.db.exec(
              "CREATE TRIGGER gc_fail_archived_path BEFORE UPDATE OF archived_path ON sessions " \
              "WHEN OLD.session_key = '#{key}' " \
              "BEGIN SELECT RAISE(ABORT, 'injected gc failure'); END")
            ::Log.capture("sebas.sessions.lifecycle", :error) do |logs|
              lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: true).should eq(0)
              logs.check(:error, /archived session collect failed/)
              logs.empty
            end

            store.transcripts(key).size.should eq(2)
            store.search_transcripts(Platform::Store::SearchText.to_match("rollback"), session_key: key).map(&.id).should eq([row.id])
            store.search_transcripts(Platform::Store::SearchText.to_match("retain"), session_key: key).size.should eq(1)
            row_after = lifecycle.get(key)
            fail "archived session row missing" unless row_after
            row_after.archived_path.should be_nil
          ensure
            store.close
          end
        end
      end
    end
  end
end
