# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "log/spec"
require "../support/m11_5_acceptance_support"

module Sebas
  describe "M11.5 transcript 全文检索故障注入验收（#976，隔离实例）" do
    it "E4 回填中途强杀：已提交批次保留、重启从游标续跑，索引行恰等于 user/agent 行且无重复" do
      dir = M115Acc.tmp_dir("e4-kill")
      store1 = Platform::Store::Store.new(dir / "sebas.db")
      begin
        store1.db.transaction do |tx|
          conn = tx.connection
          1000.times do |i|
            role = i < 200 && i % 2 == 0 ? "tool" : (i.even? ? "user" : "agent")
            M115Acc.seed_raw_transcript(conn, "agent:main:acc:email:resume", role, "resume row #{i} 北京")
          end
        end
        cursor = 0_i64
        3.times do
          batch = store1.index_transcripts_batch(cursor, limit: 100)
          batch.rows.should eq(100)
          cursor = batch.cursor
        end
        cursor.should eq(300_i64)
        M115Acc.transcript_index_count(store1).should eq(200_i64)
        store1.transcript_search_cursor.id.should eq(300_i64)
      ensure
        store1.close
      end

      store2 = Platform::Store::Store.new(dir / "sebas.db")
      begin
        max_id = store2.max_transcript_id.as(Int64)
        store2.transcripts("agent:main:acc:email:resume").size.should eq(1000)
        indexer = Sessions::Search::TranscriptIndexer.new(store2, batch_size: 150, inter_batch_delay: 0.milliseconds)
        indexer.drain.should eq(700)
        store2.transcript_search_cursor.id.should eq(max_id)
        M115Acc.transcript_index_count(store2).should eq(900_i64)
        M115Acc.duplicate_index_count(store2).should eq(0_i64)
        M115Acc.search_ids(store2, "resume", session_key: "agent:main:acc:email:resume", limit: 1000).size.should eq(900)
        M115Acc.search_ids(store2, "resume", limit: 1000).size.should eq(900)
        indexer.drain.should eq(0)
        M115Acc.transcript_index_count(store2).should eq(900_i64)
        M115Acc.duplicate_index_count(store2).should eq(0_i64)
      ensure
        store2.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E5 批内失败整批回滚、游标不动、只 WARN；连续 3 次失败指数退避至封顶，成功后恢复" do
      M115Acc.with_store("e5-rollback") do |store|
        key = "agent:main:acc:email:peer1"
        rows = Array.new(2) { |i| M115Acc.append(store, key, "user", "atomic row #{i}") }
        store.set_transcript_search_cursor(0_i64)
        store.db.exec(
          "CREATE TRIGGER m115_fail_cursor_insert BEFORE INSERT ON memos " \
          "WHEN NEW.key = 'transcript_search_cursor' " \
          "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
        store.db.exec(
          "CREATE TRIGGER m115_fail_cursor_update BEFORE UPDATE ON memos " \
          "WHEN NEW.key = 'transcript_search_cursor' " \
          "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")

        indexer = Sessions::Search::TranscriptIndexer.new(store)
        ::Log.capture("sebas.sessions.search.transcript_indexer", :warn) do |logs|
          indexer.catch_up_once.should eq(0)
          logs.check(:warn, /transcript indexing batch failed/)
          logs.empty
        end
        M115Acc.transcript_index_count(store).should eq(0_i64)
        store.transcript_search_cursor.id.should eq(0_i64)
        indexer.consecutive_failures.should eq(1)

        store.db.exec("DROP TRIGGER m115_fail_cursor_insert")
        store.db.exec("DROP TRIGGER m115_fail_cursor_update")
        indexer.catch_up_once.should eq(2)
        M115Acc.transcript_index_count(store).should eq(2_i64)
        store.transcript_search_cursor.id.should eq(rows.last.id)
        indexer.consecutive_failures.should eq(0)
        indexer.backoff_remaining.should eq(::Time::Span.zero)
        M115Acc.search_ids(store, "atomic", session_key: key).size.should eq(2)
      end

      M115Acc.with_store("e5-backoff") do |store|
        key = "agent:main:acc:email:peer1"
        row = M115Acc.append(store, key, "user", "backoff row")
        store.set_transcript_search_cursor(0_i64)
        store.db.exec(
          "CREATE TRIGGER m115_fail_cursor_insert BEFORE INSERT ON memos " \
          "WHEN NEW.key = 'transcript_search_cursor' " \
          "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
        store.db.exec(
          "CREATE TRIGGER m115_fail_cursor_update BEFORE UPDATE ON memos " \
          "WHEN NEW.key = 'transcript_search_cursor' " \
          "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
        clock = M115Clock.new
        indexer = Sessions::Search::TranscriptIndexer.new(store, failure_threshold: 3,
          initial_backoff: 10.milliseconds, max_backoff: 50.milliseconds,
          monotonic: -> { clock.now })

        1.upto(2) do |failure_count|
          indexer.catch_up_once.should eq(0)
          indexer.consecutive_failures.should eq(failure_count)
          indexer.backoff_remaining.should eq(::Time::Span.zero)
        end
        indexer.catch_up_once.should eq(0)
        indexer.consecutive_failures.should eq(3)
        indexer.backoff_remaining.should eq(10.milliseconds)
        ::Log.capture("sebas.sessions.search.transcript_indexer", :warn) do |logs|
          indexer.catch_up_once.should eq(0)
          logs.empty
        end
        indexer.consecutive_failures.should eq(3)

        clock.advance(10.milliseconds)
        indexer.catch_up_once.should eq(0)
        indexer.consecutive_failures.should eq(4)
        indexer.backoff_remaining.should eq(20.milliseconds)
        clock.advance(20.milliseconds)
        indexer.catch_up_once.should eq(0)
        indexer.consecutive_failures.should eq(5)
        indexer.backoff_remaining.should eq(40.milliseconds)
        clock.advance(40.milliseconds)
        indexer.catch_up_once.should eq(0)
        indexer.consecutive_failures.should eq(6)
        indexer.backoff_remaining.should eq(50.milliseconds)
        clock.advance(50.milliseconds)
        indexer.catch_up_once.should eq(0)
        indexer.backoff_remaining.should eq(50.milliseconds)

        store.db.exec("DROP TRIGGER m115_fail_cursor_insert")
        store.db.exec("DROP TRIGGER m115_fail_cursor_update")
        indexer.drain.should eq(1)
        indexer.consecutive_failures.should eq(0)
        indexer.backoff_remaining.should eq(::Time::Span.zero)
        store.transcript_search_cursor.id.should eq(row.id)
        M115Acc.search_ids(store, "backoff", session_key: key).should eq([row.id])
        M115Acc.transcript_index_count(store).should eq(1_i64)
      end
    end

    it "E11 真值校验：不存在/他会话/畸形键/坏 id 的伪造索引行被丢弃并留 WARN，真实行不受影响" do
      M115Acc.with_store("e11") do |store|
        s1 = "agent:main:acc:email:peer1"
        s2 = "agent:main:acc:email:peer2"
        r1 = M115Acc.append(store, s1, "user", "truth check alpha")
        r2 = M115Acc.append(store, s2, "user", "truth check alpha")
        M115Acc.index_all(store)
        store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
          "#{s1}:999999", "forgedmissing")
        store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
          "#{s1}:#{r2.id}", "forgedmismatch")
        store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
          "malformed-no-colon", "forgedmalformed")
        store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
          "#{s1}:notanumber", "forgedbadid")

        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "forgedmissing", session_key: s1).should be_empty
          logs.check(:warn, /transcript 999999 missing/)
          logs.empty
        end
        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "forgedmismatch", session_key: s1).should be_empty
          logs.check(:warn, /transcript #{r2.id} session mismatch/)
          logs.empty
        end
        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "forgedmismatch").should be_empty
          logs.check(:warn, /transcript #{r2.id} session mismatch/)
          logs.empty
        end
        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "forgedmalformed").should be_empty
          logs.check(:warn, /malformed key/)
          logs.empty
        end
        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "forgedbadid", session_key: s1).should be_empty
          logs.check(:warn, /malformed transcript id/)
          logs.empty
        end

        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "truth", session_key: s1).should eq([r1.id])
          logs.empty
        end
        ::Log.capture("sebas", :warn) do |logs|
          M115Acc.search_ids(store, "truth").sort!.should eq([r1.id, r2.id].sort!)
          logs.empty
        end
        store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64)
          .should eq(6_i64)
      end
    end

    it "E12 删除同步：archive_confirm 闸、GC 事务回滚保留索引、正常 GC 同事务清索引且保留他会话/记忆" do
      dir = M115Acc.tmp_dir("e12-gc")
      store = Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = Sessions::Lifecycle::Store.new(store, dir)
      begin
        key = "agent:main:acc:email:carol@example.com"
        other = "agent:main:acc:email:dave@example.com"
        M115Acc.append(store, key, "user", "gc clear 北京")
        M115Acc.append(store, key, "agent", "gc clear reply")
        other_row = M115Acc.append(store, other, "user", "gc keep other")
        store.index_memory("memory", "MEMORY.md", "gc keep memory")
        M115Acc.index_all(store)
        lifecycle.touch(key, "main", "user")
        lifecycle.archive(key).should be_true

        lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: false).should eq(0)
        store.transcripts(key).size.should eq(2)
        M115Acc.search_ids(store, "clear", session_key: key).size.should eq(2)

        store.db.exec(
          "CREATE TRIGGER m115_gc_fail BEFORE UPDATE OF archived_path ON sessions " \
          "WHEN OLD.session_key = '#{key}' " \
          "BEGIN SELECT RAISE(ABORT, 'injected gc failure'); END")
        ::Log.capture("sebas.sessions.lifecycle", :error) do |logs|
          lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: true).should eq(0)
          logs.check(:error, /archived session collect failed/)
          logs.empty
        end
        store.transcripts(key).size.should eq(2)
        M115Acc.search_ids(store, "clear", session_key: key).size.should eq(2)
        lifecycle.get(key).try(&.archived_path).should be_nil

        store.db.exec("DROP TRIGGER m115_gc_fail")
        lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: true).should eq(1)
        store.transcripts(key).should be_empty
        prefix = "#{key}:"
        store.db.query_one(
          "SELECT COUNT(*) FROM search WHERE kind = 'session' AND substr(key, 1, ?) = ?",
          prefix.size, prefix, as: Int64).should eq(0_i64)
        M115Acc.search_ids(store, "clear").should be_empty
        M115Acc.search_ids(store, "other", session_key: other).should eq([other_row.id])
        store.search_memory("memory").size.should eq(1)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
