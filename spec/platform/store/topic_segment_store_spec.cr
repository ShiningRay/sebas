require "spec"
require "file_utils"
require "../../../src/platform/store/store"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def topic_segment_env : {::Sebas::Platform::Store::Store, Path}
  dir = Path[Dir.tempdir, "sebas-topic-segment-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  {store, dir}
end

# 断言非 nil 并收窄类型：`x.should_not be_nil` 返回 self，静态类型仍含 Nil，取字段需再收窄
def unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

# 直写 sessions 行（不经 Lifecycle#touch）：store 层用例要自由控制 kind / status
def insert_topic_session(store : ::Sebas::Platform::Store::Store, key : String,
                         kind : String = "user", status : String = "active") : Nil
  now = ::Time.utc.to_rfc3339(fraction_digits: 9)
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', ?, NULL, ?, ?, ?)", key, kind, status, now, now)
end

# 绕过 store 方法直插段行：验证 DB 约束本身
def insert_raw_segment(store : ::Sebas::Platform::Store::Store, key : String, seq : Int32,
                       status : String, first : Int64, last : Int64) : Nil
  store.db.exec(
    "INSERT INTO session_topic_segments " \
    "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at) " \
    "VALUES (?, ?, ?, ?, ?, ?, ?)",
    "seg:raw:#{seq}", key, seq.to_i64, status, first, last, ::Time.utc.to_rfc3339
  )
end

def topic_segment_count(store : ::Sebas::Platform::Store::Store, key : String, status : String? = nil) : Int64
  if status
    store.db.scalar("SELECT COUNT(*) FROM session_topic_segments WHERE session_key = ? AND status = ?",
      key, status).as(Int64)
  else
    store.db.scalar("SELECT COUNT(*) FROM session_topic_segments WHERE session_key = ?", key).as(Int64)
  end
end

module Sebas
  module Platform
    module Store
      describe "话题段存储（M4x-TopicSeg-WP1 #539，契约 topic-segment-compaction.md §3/§4/§10）" do
        it "迁移 v12：新库直达最新版本并建出话题段表与三个索引" do
          store, dir = topic_segment_env
          begin
            SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
            MIGRATIONS.last.version.should be >= 12
            objects = [] of String
            store.db.query("SELECT name FROM sqlite_master WHERE tbl_name = 'session_topic_segments'") do |result_set|
              result_set.each { objects << result_set.read(String) }
            end
            objects.should contain("session_topic_segments")
            objects.should contain("idx_session_topic_segments_session_seq")
            objects.should contain("idx_session_topic_segments_open")
            objects.should contain("idx_session_topic_segments_session_last")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "迁移 v12：存量 v11 库重开自动补建话题段表（零手工动作）" do
          dir = Path[Dir.tempdir, "sebas-topic-segment-spec", Random::Secure.hex(4)]
          FileUtils.mkdir_p(dir)
          path = dir / "sebas.db"
          # 插值内不写 gsub('\\', "/")：Crystal 1.22 对「char 字面量后紧跟双引号串」的
          # 插值报 Unterminated string interpolation，Path#to_posix 直接给正斜杠
          raw = ::DB.open("sqlite3:#{path.to_posix}?initial_pool_size=1&max_pool_size=1")
          begin
            SchemaMigrator.migrate(raw, MIGRATIONS.first(11)).should eq((1..11).to_a)
          ensure
            raw.close
          end

          store = Store.new(path)
          begin
            SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
            insert_topic_session(store, "legacy")
            store.ensure_open_topic_segment("legacy").try(&.seq).should eq(1)
            store.close
            # 再开一次：幂等，不重放已提交迁移
            reopened = Store.new(path)
            SchemaMigrator.current_version(reopened.db).should eq(MIGRATIONS.last.version)
            reopened.close
          ensure
            FileUtils.rm_rf(dir)
          end
        end

        it "唤醒：首次建首段（seq 1、first 1、open、无尾哨兵 0），再次唤醒沿用同一 open 段" do
          store, dir = topic_segment_env
          begin
            insert_topic_session(store, "agent:main:acc:email:a@example.com")
            first = unwrap(store.ensure_open_topic_segment("agent:main:acc:email:a@example.com"))
            first.seq.should eq(1)
            first.status.should eq("open")
            first.first_transcript_id.should eq(1)
            first.last_transcript_id.should eq(0)
            first.sealed_at.should be_nil
            first.summary_text.should be_nil
            first.segment_id.should match(/\Aseg:[0-9a-f]{32}:1\z/)

            again = unwrap(store.ensure_open_topic_segment("agent:main:acc:email:a@example.com"))
            again.segment_id.should eq(first.segment_id)
            topic_segment_count(store, "agent:main:acc:email:a@example.com").should eq(1)
            topic_segment_count(store, "agent:main:acc:email:a@example.com", "open").should eq(1)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "唤醒：dormant 翻回 active；archived 不开段不回 active；无 sessions 行返回 nil" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:wake@example.com"
            insert_topic_session(store, key, status: "dormant")
            store.ensure_open_topic_segment(key).should_not be_nil
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("active")

            archived = "agent:main:acc:email:old@example.com"
            insert_topic_session(store, archived, status: "archived")
            store.ensure_open_topic_segment(archived).should be_nil
            topic_segment_count(store, archived).should eq(0)
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", archived).should eq("archived")

            store.ensure_open_topic_segment("agent:main:acc:email:norow@example.com").should be_nil
            topic_segment_count(store, "agent:main:acc:email:norow@example.com").should eq(0)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "分身跳过（§4.3）：kind=fork_child 不建段，dormant 分身也不翻 active" do
          store, dir = topic_segment_env
          begin
            fork = "agent:main:acc:email:parent:internal:fork:f1"
            insert_topic_session(store, fork, kind: "fork_child")
            store.ensure_open_topic_segment(fork).should be_nil
            store.seal_topic_segment(fork, 0).should be_nil
            topic_segment_count(store, fork).should eq(0)

            dormant_fork = "agent:main:acc:email:parent:internal:fork:f2"
            insert_topic_session(store, dormant_fork, kind: "fork_child", status: "dormant")
            store.ensure_open_topic_segment(dormant_fork).should be_nil
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", dormant_fork).should eq("dormant")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "封口：按锚点置 sealed 并写入注入的摘要字段，封口后无 open 段 → dormant" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:seal@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            %w[first second third].each { |text| store.append_transcript(key, "user", text) }
            anchor = unwrap(store.last_transcript_id(key))

            outcome = store.seal_topic_segment(key, anchor, TopicSegmentSummary.new(
              "完成 IMAP 配置并测试通过", 42, "配置邮箱收发", has_open_items: true, model: "stub"
            )).should_not be_nil
            sealed = outcome.sealed
            sealed.status.should eq("sealed")
            sealed.last_transcript_id.should eq(anchor)
            sealed.sealed_at.should_not be_nil
            sealed.summary_text.should eq("完成 IMAP 配置并测试通过")
            sealed.summary_tokens.should eq(42)
            sealed.topic_title.should eq("配置邮箱收发")
            sealed.has_open_items.should be_true
            sealed.model.should eq("stub")
            outcome.next_open.should be_nil

            store.open_topic_segment(key).should be_nil
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("dormant")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "封口无 open 段返回 nil；未注入摘要时摘要字段全空" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:empty@example.com"
            insert_topic_session(store, key)
            store.seal_topic_segment(key, 0).should be_nil

            store.ensure_open_topic_segment(key).should_not be_nil
            sealed = unwrap(store.seal_topic_segment(key, 0)).sealed
            sealed.status.should eq("sealed")
            # 空段：锚点恰为 first - 1，范围合法
            sealed.first_transcript_id.should eq(1)
            sealed.last_transcript_id.should eq(0)
            sealed.summary_text.should be_nil
            sealed.summary_tokens.should be_nil
            sealed.topic_title.should be_nil
            sealed.has_open_items.should be_false
            sealed.model.should be_nil
            sealed.created_at.should_not be_nil
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "封口原子性（§10）：锚点后已有新原文时紧接开启下一段（first = 锚点 + 1），会话保持 active" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:race@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            %w[before-1 before-2].each { |text| store.append_transcript(key, "user", text) }
            anchor = unwrap(store.last_transcript_id(key))
            # 封口期间来了新消息：锚点之后的原文
            late = store.append_transcript(key, "user", "arrived during compaction")
            late.id.should be > anchor

            outcome = unwrap(store.seal_topic_segment(key, anchor))
            outcome.sealed.last_transcript_id.should eq(anchor)
            next_open = unwrap(outcome.next_open)
            next_open.seq.should eq(2)
            next_open.status.should eq("open")
            next_open.first_transcript_id.should eq(anchor + 1)
            store.open_topic_segment(key).try(&.segment_id).should eq(next_open.segment_id)
            topic_segment_count(store, key, "open").should eq(1)
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("active")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "封口校验：锚点早于段首前一位抛 StoreError，且不改任何段与状态" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:bad@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            store.seal_topic_segment(key, 0).should_not be_nil # 空首段 [1, 0]
            second = unwrap(store.ensure_open_topic_segment(key))
            second.first_transcript_id.should eq(1)

            store.db.exec("UPDATE session_topic_segments SET first_transcript_id = ? WHERE segment_id = ?",
              500, second.segment_id)
            store.db.exec("UPDATE sessions SET status = 'active' WHERE session_key = ?", key)
            expect_raises(StoreError, "话题段封口锚点早于段首") do
              store.seal_topic_segment(key, 10)
            end
            store.open_topic_segment(key).try(&.segment_id).should eq(second.segment_id)
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("active")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "封口校验：锚点晚于转写尾抛 StoreError（上界），段保持 open" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:over@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            2.times { |i| store.append_transcript(key, "user", "m#{i}") }
            tail = unwrap(store.last_transcript_id(key))

            expect_raises(StoreError, "晚于转写尾") { store.seal_topic_segment(key, tail + 100) }
            seg = unwrap(store.open_topic_segment(key))
            seg.status.should eq("open")
            seg.last_transcript_id.should eq(0)

            # 空段同理：无转写时锚点只能是段首前一位
            empty = "agent:main:acc:email:over-empty@example.com"
            insert_topic_session(store, empty)
            store.ensure_open_topic_segment(empty).should_not be_nil
            expect_raises(StoreError, "晚于转写尾") { store.seal_topic_segment(empty, 50) }
            store.open_topic_segment(empty).try(&.last_transcript_id).should eq(0)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "原文不动：封口前后 transcripts 逐行一致，且不新增 role=compaction 转写（#160 勘误 5）" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:keep@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            3.times { |i| store.append_transcript(key, i.even? ? "user" : "assistant", "line #{i}") }
            before = store.transcripts(key)

            store.seal_topic_segment(key, unwrap(store.last_transcript_id(key)),
              TopicSegmentSummary.new("summary", 7)).should_not be_nil
            after = store.transcripts(key)
            after.size.should eq(before.size)
            before.zip(after).each do |was, now|
              now.id.should eq(was.id)
              now.role.should eq(was.role)
              now.content.should eq(was.content)
              now.created_at.should eq(was.created_at)
            end
            after.any?(&.role.==("compaction")).should be_false
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "查询：topic_segment 按 seq、sealed_topic_segments 倒序与 limit、last_transcript_id" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:list@example.com"
            insert_topic_session(store, key)
            store.last_transcript_id(key).should be_nil

            4.times do |i|
              store.ensure_open_topic_segment(key).should_not be_nil
              store.append_transcript(key, "user", "round #{i}")
              store.seal_topic_segment(key, unwrap(store.last_transcript_id(key)),
                TopicSegmentSummary.new("summary #{i}")).should_not be_nil
            end
            # 段首尾相接：每段 first = 上段 last + 1
            (1..4).each do |seq|
              current = unwrap(store.topic_segment(key, seq.to_i32))
              current.status.should eq("sealed")
              next if seq == 1
              previous = unwrap(store.topic_segment(key, (seq - 1).to_i32))
              current.first_transcript_id.should eq(previous.last_transcript_id + 1)
            end

            latest = store.sealed_topic_segments(key, 2)
            latest.map(&.seq).should eq([4, 3])
            latest.map(&.summary_text).should eq(["summary 3", "summary 2"])
            store.sealed_topic_segments(key, 10).map(&.seq).should eq([4, 3, 2, 1])
            store.sealed_topic_segments("agent:main:acc:email:none@example.com", 3).should be_empty
            store.topic_segment(key, 99).should be_nil
            expect_raises(StoreError) { store.sealed_topic_segments(key, 0) }
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "DB 约束：同会话第二个 open 段、重复 seq、非法 status、段尾早于段首前一位均被拒" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:constraint@example.com"
            insert_topic_session(store, key)
            insert_raw_segment(store, key, 1, "open", 1, 0)

            # 同会话至多一个 open 段（部分唯一索引）
            expect_raises(::SQLite3::Exception) { insert_raw_segment(store, key, 2, "open", 2, 0) }
            # 会话内序号不重
            expect_raises(::SQLite3::Exception) { insert_raw_segment(store, key, 1, "sealed", 1, 1) }
            # 状态取值闭集
            expect_raises(::SQLite3::Exception) { insert_raw_segment(store, key, 3, "paused", 2, 2) }
            # sealed 段尾不得早于段首前一位
            expect_raises(::SQLite3::Exception) { insert_raw_segment(store, key, 4, "sealed", 10, 5) }
            topic_segment_count(store, key).should eq(1)

            # 另一会话不受影响：各有自己的 open 段与 seq 空间
            other = "agent:main:acc:email:other@example.com"
            insert_topic_session(store, other)
            store.ensure_open_topic_segment(other).try(&.seq).should eq(1)
            store.ensure_open_topic_segment(key).try(&.seq).should eq(1)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "归档封口：open 段按转写尾封口且不开下一段，封口与置 archived 同事务；重复调用返回 false" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:archive@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            %w[before-1 before-2].each { |text| store.append_transcript(key, "user", text) }
            tail = unwrap(store.last_transcript_id(key))

            store.archive_topic_segment(key).should be_true
            store.open_topic_segment(key).should be_nil
            sealed = store.sealed_topic_segments(key, 5)
            sealed.map(&.seq).should eq([1])
            sealed.first.last_transcript_id.should eq(tail)
            sealed.first.summary_text.should be_nil
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("archived")
            # 已归档：再次调用不迁移、不建段
            store.archive_topic_segment(key).should be_false
            store.ensure_open_topic_segment(key).should be_nil
            topic_segment_count(store, key).should eq(1)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "归档封口：无转写的空段按段首前一位封口；无 open 段时只置 archived" do
          store, dir = topic_segment_env
          begin
            empty = "agent:main:acc:email:empty@example.com"
            insert_topic_session(store, empty)
            store.ensure_open_topic_segment(empty).should_not be_nil
            store.archive_topic_segment(empty).should be_true
            sealed = store.sealed_topic_segments(empty, 1)
            sealed.first.status.should eq("sealed")
            sealed.first.last_transcript_id.should eq(0)
            store.open_topic_segment(empty).should be_nil

            plain = "agent:main:acc:email:plain@example.com"
            insert_topic_session(store, plain)
            store.archive_topic_segment(plain).should be_true
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", plain).should eq("archived")
            topic_segment_count(store, plain).should eq(0)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "归档封口：锚点早于段首前一位抛 StoreError，封口与置 archived 一并回滚" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:bad-anchor@example.com"
            insert_topic_session(store, key)
            open = unwrap(store.ensure_open_topic_segment(key))
            store.append_transcript(key, "user", "only row")
            # 制造数据异常：段首挪到转写尾够不到的位置
            store.db.exec("UPDATE session_topic_segments SET first_transcript_id = ? WHERE segment_id = ?",
              1_000_000, open.segment_id)

            expect_raises(StoreError, "话题段封口锚点早于段首") { store.archive_topic_segment(key) }
            store.open_topic_segment(key).try(&.segment_id).should eq(open.segment_id)
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("active")
            topic_segment_count(store, key, "sealed").should eq(0)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "同事务（触发器注入）：置 archived 被拒时归档封口一并回滚，不留半截段" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:tx-archive@example.com"
            insert_topic_session(store, key)
            open = unwrap(store.ensure_open_topic_segment(key))
            store.append_transcript(key, "user", "x")
            store.db.exec("CREATE TRIGGER v_block_archive BEFORE UPDATE OF status ON sessions " \
                          "WHEN NEW.status = 'archived' BEGIN SELECT RAISE(ABORT, 'blocked by spec'); END")

            raised = false
            begin
              store.archive_topic_segment(key)
            rescue ::Exception
              raised = true
            end
            raised.should be_true
            store.open_topic_segment(key).try(&.segment_id).should eq(open.segment_id)
            store.sealed_topic_segments(key, 5).should be_empty
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("active")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "同事务（触发器注入）：封口后的 dormant 迁移被拒时封口一并回滚，摘要未落" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:tx-seal@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            2.times { |i| store.append_transcript(key, "user", "line #{i}") }
            anchor = unwrap(store.last_transcript_id(key))
            store.db.exec("CREATE TRIGGER v_block_dormant BEFORE UPDATE OF status ON sessions " \
                          "WHEN NEW.status = 'dormant' BEGIN SELECT RAISE(ABORT, 'blocked by spec'); END")

            raised = false
            begin
              store.seal_topic_segment(key, anchor, TopicSegmentSummary.new("summary"))
            rescue ::Exception
              raised = true
            end
            raised.should be_true
            seg = unwrap(store.open_topic_segment(key))
            seg.status.should eq("open")
            seg.last_transcript_id.should eq(0)
            seg.summary_text.should be_nil
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("active")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "同事务（触发器注入）：唤醒的 dormant→active 被拒时开段一并回滚，不留下 open 段" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:tx-wake@example.com"
            insert_topic_session(store, key)
            store.ensure_open_topic_segment(key).should_not be_nil
            # 直写造成「无 open 段的 dormant 会话」：段置 sealed、会话置 dormant
            store.db.exec("UPDATE session_topic_segments SET status = 'sealed', last_transcript_id = 0, " \
                          "sealed_at = 'x' WHERE session_key = ?", key)
            store.db.exec("UPDATE sessions SET status = 'dormant' WHERE session_key = ?", key)
            store.db.exec("CREATE TRIGGER v_block_active BEFORE UPDATE OF status ON sessions " \
                          "WHEN NEW.status = 'active' BEGIN SELECT RAISE(ABORT, 'blocked by spec'); END")

            raised = false
            begin
              store.ensure_open_topic_segment(key)
            rescue ::Exception
              raised = true
            end
            raised.should be_true
            store.open_topic_segment(key).should be_nil
            topic_segment_count(store, key).should eq(1)
            store.db.scalar("SELECT status FROM sessions WHERE session_key = ?", key).should eq("dormant")
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "并发唤醒原子性：多 fiber 同时 ensure_open 恰建一个 open 段，全部拿到同一段" do
          store, dir = topic_segment_env
          begin
            key = "agent:main:acc:email:concurrent@example.com"
            insert_topic_session(store, key)
            fibers = 8
            results = Channel(String?).new(fibers)
            fibers.times do
              spawn do
                results.send(store.ensure_open_topic_segment(key).try(&.segment_id))
              end
            end
            ids = Array.new(fibers) { results.receive }
            ids.none?(Nil).should be_true
            ids.uniq.size.should eq(1)
            topic_segment_count(store, key).should eq(1)
            topic_segment_count(store, key, "open").should eq(1)
            store.open_topic_segment(key).try(&.segment_id).should eq(ids.first)
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end
      end
    end
  end
end
