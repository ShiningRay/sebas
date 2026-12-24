require "spec"
require "file_utils"
require "log/spec"
require "../../../src/sessions/search/transcript_indexer"
require "../../../src/platform/store/store"
require "../../../src/platform/store/search_text"

def ix_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-transcript-indexer-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def ix_wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

# 可推进的单调时钟：E5 退避测试不依赖真实等待。
class IxFakeClock
  property instant : ::Time::Instant

  def initialize
    @instant = ::Time.instant
  end

  def now : ::Time::Instant
    @instant
  end

  def advance(span : ::Time::Span) : Nil
    @instant += span
  end
end

module Sebas
  module Sessions
    module Search
      describe "TranscriptIndexer 会话全文索引器（M11.5-WP2 #972，契约 §4.3/§6 E1–E5）" do
        it "默认常量锁定契约：周期 1s、批 500、事务预算 50ms、批间让出 20ms、3 次失败退避至 60s" do
          store = ix_store("defaults")
          begin
            indexer = TranscriptIndexer.new(store)
            indexer.scan_interval.should eq(1.second)
            indexer.batch_size.should eq(500)
            indexer.transaction_budget.should eq(50.milliseconds)
            indexer.inter_batch_delay.should eq(20.milliseconds)
            indexer.failure_threshold.should eq(3)
            indexer.initial_backoff.should eq(2.seconds)
            indexer.max_backoff.should eq(60.seconds)
            indexer.running?.should be_false
            indexer.generation.should eq(0)
          ensure
            store.close
          end
        end

        it "E1 append 路径零改动：索引器未启动时 append 后不可检索，transcripts/JSONL/事件一致" do
          store = ix_store("e1")
          begin
            key = "agent:main:acc:email:alice@example.com"
            events = [] of Hash(String, JSON::Any)
            store.on_transcript_appended = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
            row = store.append_transcript(key, "user", "北京开会 alpha")

            store.search_transcripts(Platform::Store::SearchText.to_match("北京开会")).should be_empty
            store.search_transcripts(Platform::Store::SearchText.to_match("alpha")).should be_empty
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(0_i64)
            store.transcript_search_cursor.version.should eq(0)
            store.transcript_search_cursor.id.should eq(0_i64)

            store.transcripts(key).map(&.id).should eq([row.id])
            events.size.should eq(1)
            events[0]["cursor"].as_i64.should eq(row.id)
            events[0]["role"].as_s.should eq("user")
            events[0]["content"].as_s.should eq("北京开会 alpha")

            files = Dir.children(store.sessions_dir)
            files.size.should eq(1)
            line = JSON.parse(File.read_lines(store.sessions_dir / files[0]).first)
            line["session_key"].as_s.should eq(key)
            line["role"].as_s.should eq("user")
            line["content"].as_s.should eq("北京开会 alpha")
          ensure
            store.close
          end
        end

        it "E2 增量：user/agent 行落库后一个周期内可命中，其余角色不入索引" do
          store = ix_store("e2")
          indexer = TranscriptIndexer.new(store, scan_interval: 20.milliseconds)
          begin
            key = "agent:main:acc:email:peer1"
            indexer.start
            u = store.append_transcript(key, "user", "我今天去了北京开会")
            store.append_transcript(key, "tool", "toolonly 北京开会")
            a = store.append_transcript(key, "agent", "OpenAI 发布会几点")
            store.append_transcript(key, "compaction", "compactiononly")
            store.append_transcript(key, "system", "systemonly")
            store.append_transcript(key, "assistant", "assistantonly")

            ix_wait_for(5.seconds) do
              !store.search_transcripts(Platform::Store::SearchText.to_match("北京"), session_key: key).empty? &&
                !store.search_transcripts(Platform::Store::SearchText.to_match("发布会"), session_key: key).empty?
            end.should be_true

            store.search_transcripts(Platform::Store::SearchText.to_match("北京"), session_key: key).map(&.id).should eq([u.id])
            store.search_transcripts(Platform::Store::SearchText.to_match("发布会"), session_key: key).map(&.id).should eq([a.id])
            store.search_transcripts(Platform::Store::SearchText.to_match("toolonly"), session_key: key).should be_empty
            store.search_transcripts(Platform::Store::SearchText.to_match("compactiononly"), session_key: key).should be_empty
            store.search_transcripts(Platform::Store::SearchText.to_match("systemonly"), session_key: key).should be_empty
            store.search_transcripts(Platform::Store::SearchText.to_match("assistantonly"), session_key: key).should be_empty
            body = store.db.query_one(
              "SELECT body FROM search WHERE kind = 'session' AND key = ?",
              store.transcript_search_key(key, u.id), as: String)
            body.should eq(Platform::Store::SearchText.normalize_body("我今天去了北京开会"))

            # 增量：首轮追平后新落库的行由后续周期继续追平
            later = store.append_transcript(key, "user", "later incremental 增量")
            ix_wait_for(5.seconds) do
              !store.search_transcripts(Platform::Store::SearchText.to_match("incremental"), session_key: key).empty?
            end.should be_true
            store.search_transcripts(Platform::Store::SearchText.to_match("incremental"), session_key: key).map(&.id).should eq([later.id])
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(3_i64)
            indexer.stop
            ix_wait_for(500.milliseconds) { !indexer.running? }
          ensure
            indexer.stop
            sleep 50.milliseconds
            store.close
          end
        end

        it "E4 断点续跑：首批提交后重启索引器从游标继续，无重复、无遗漏" do
          store = ix_store("e4")
          begin
            key = "agent:main:acc:email:peer1"
            rows = Array.new(5) do |i|
              store.append_transcript(key, i.even? ? "user" : "agent", "resume row #{i} 北京")
            end
            tool = store.append_transcript(key, "tool", "resume tool")

            # 模拟首进程只提交了前 2 行的批次后被强杀：索引行与游标同事务已落库。
            first = store.index_transcripts_batch(0_i64, limit: 2)
            first.indexed.should eq(2)
            first.rows.should eq(2)
            first.cursor.should eq(rows[1].id)

            # 重启：新索引器从已提交游标继续追平。
            indexer = TranscriptIndexer.new(store, batch_size: 2)
            indexer.drain.should eq(3)
            store.transcript_search_cursor.id.should eq(tool.id)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(5_i64)
            duplicates = store.db.query_one(
              "SELECT COUNT(*) FROM (SELECT key FROM search WHERE kind = 'session' GROUP BY key HAVING COUNT(*) > 1)",
              as: Int64)
            duplicates.should eq(0_i64)
            store.search_transcripts(Platform::Store::SearchText.to_match("resume"), session_key: key).size.should eq(5)

            # 再跑一轮不重复写入
            indexer.drain.should eq(0)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(5_i64)
          ensure
            store.close
          end
        end

        it "格式版本不等：清空 kind=session 行并归零游标后从 0 重建，memory 行保留" do
          store = ix_store("format-version")
          begin
            key = "agent:main:acc:email:peer1"
            rows = [
              store.append_transcript(key, "user", "format rebuild alpha"),
              store.append_transcript(key, "agent", "format rebuild beta"),
            ]
            store.index_memory("memory", "MEMORY.md", "format keep memory")
            indexer = TranscriptIndexer.new(store)
            indexer.drain.should eq(2)

            # 模拟旧格式版本游标与陈旧会话索引行
            store.set_transcript_search_cursor(rows.last.id, version: 0)
            store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
              "#{key}:999999", "stale old format")

            indexer.drain.should eq(2)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(2_i64)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE body = 'stale old format'", as: Int64).should eq(0_i64)
            cursor = store.transcript_search_cursor
            cursor.version.should eq(Platform::Store::TRANSCRIPT_SEARCH_FORMAT_VERSION)
            cursor.id.should eq(rows.last.id)
            store.search_memory("format").size.should eq(1)
            store.search_transcripts(Platform::Store::SearchText.to_match("rebuild"), session_key: key).size.should eq(2)
          ensure
            store.close
          end
        end

        it "事务预算超时截断本批：drain 经多个小批追平且每行只索引一次" do
          store = ix_store("budget-drain")
          begin
            key = "agent:main:acc:email:peer1"
            rows = Array.new(5) { |i| store.append_transcript(key, "user", "budget drain #{i}") }
            indexer = TranscriptIndexer.new(store, transaction_budget: 0.milliseconds)
            indexer.drain.should eq(5)
            store.transcript_search_cursor.id.should eq(rows.last.id)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(5_i64)
            store.search_transcripts(Platform::Store::SearchText.to_match("budget"), session_key: key).size.should eq(5)
          ensure
            store.close
          end
        end

        it "E5 批内失败整批回滚、游标不动、只 WARN；下轮重试成功并清失败计数" do
          store = ix_store("e5-rollback")
          begin
            key = "agent:main:acc:email:peer1"
            rows = Array.new(2) { |i| store.append_transcript(key, "user", "atomic row #{i}") }
            # 先把游标初始化到当前格式版本，确保失败发生在批写入路径而非格式重置路径。
            store.set_transcript_search_cursor(0_i64)
            store.db.exec(
              "CREATE TRIGGER ix_fail_cursor_insert BEFORE INSERT ON memos " \
              "WHEN NEW.key = 'transcript_search_cursor' " \
              "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
            store.db.exec(
              "CREATE TRIGGER ix_fail_cursor_update BEFORE UPDATE ON memos " \
              "WHEN NEW.key = 'transcript_search_cursor' " \
              "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")

            indexer = TranscriptIndexer.new(store)
            ::Log.capture("sebas.sessions.search.transcript_indexer", :warn) do |logs|
              indexer.catch_up_once.should eq(0)
              logs.check(:warn, /transcript indexing batch failed/)
              logs.empty
            end

            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(0_i64)
            store.transcript_search_cursor.id.should eq(0_i64)
            indexer.consecutive_failures.should eq(1)

            store.db.exec("DROP TRIGGER ix_fail_cursor_insert")
            store.db.exec("DROP TRIGGER ix_fail_cursor_update")
            indexer.catch_up_once.should eq(2)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(2_i64)
            store.transcript_search_cursor.id.should eq(rows.last.id)
            indexer.consecutive_failures.should eq(0)
            indexer.backoff_remaining.should eq(::Time::Span.zero)
            store.search_transcripts(Platform::Store::SearchText.to_match("atomic"), session_key: key).size.should eq(2)
          ensure
            store.close
          end
        end

        it "E5 连续失败 3 次后退避指数增长并封顶 60s，退避期内不查库，成功后恢复" do
          store = ix_store("e5-backoff")
          begin
            key = "agent:main:acc:email:peer1"
            row = store.append_transcript(key, "user", "backoff row")
            store.set_transcript_search_cursor(0_i64)
            store.db.exec(
              "CREATE TRIGGER ix_fail_cursor_insert BEFORE INSERT ON memos " \
              "WHEN NEW.key = 'transcript_search_cursor' " \
              "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
            store.db.exec(
              "CREATE TRIGGER ix_fail_cursor_update BEFORE UPDATE ON memos " \
              "WHEN NEW.key = 'transcript_search_cursor' " \
              "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
            clock = IxFakeClock.new
            indexer = TranscriptIndexer.new(store, failure_threshold: 3,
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

            # 退避期内直接跳过、不查库（无新 WARN、失败计数不变）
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

            store.db.exec("DROP TRIGGER ix_fail_cursor_insert")
            store.db.exec("DROP TRIGGER ix_fail_cursor_update")
            indexer.drain.should eq(1)
            indexer.consecutive_failures.should eq(0)
            indexer.backoff_remaining.should eq(::Time::Span.zero)
            store.transcript_search_cursor.id.should eq(row.id)
            store.search_transcripts(Platform::Store::SearchText.to_match("backoff"), session_key: key).map(&.id).should eq([row.id])
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(1_i64)
          ensure
            store.close
          end
        end
      end
    end
  end
end
