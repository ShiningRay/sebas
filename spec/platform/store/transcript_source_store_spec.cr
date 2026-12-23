require "spec"
require "db"
require "file_utils"
require "../../../src/platform/store/store"

# 来源元数据存储用例：transcripts.source 列读写、JSONL / 事件同步带出、
# v20 迁移与存量回填、损坏值容错。
TRANSCRIPT_SOURCE_SPEC_DIR = Path[Dir.tempdir, "sebas-transcript-source-spec"]

def transcript_source_store(name : String) : ::Sebas::Platform::Store::Store
  FileUtils.rm_rf(TRANSCRIPT_SOURCE_SPEC_DIR)
  Dir.mkdir_p(TRANSCRIPT_SOURCE_SPEC_DIR)
  ::Sebas::Platform::Store::Store.new(TRANSCRIPT_SOURCE_SPEC_DIR / "#{name}.db")
end

# v19 形态的存量库：走过全量迁移链到 19（transcripts 尚无 source 列），
# 再以旧四列 INSERT 写入升级前的转写行。
def legacy_v19_database(name : String) : String
  FileUtils.rm_rf(TRANSCRIPT_SOURCE_SPEC_DIR)
  Dir.mkdir_p(TRANSCRIPT_SOURCE_SPEC_DIR)
  path = TRANSCRIPT_SOURCE_SPEC_DIR / "#{name}.db"
  DB.open("sqlite3:#{path}") do |db|
    ::Sebas::Platform::Store::SchemaMigrator.migrate(
      db, ::Sebas::Platform::Store::MIGRATIONS.select(&.version.<= 19))
    {
      {"agent:main:work:lark:ou_1", "user", "from lark"},
      {"agent:main:work:lark:ou_1", "agent", "reply"},
      {"agent:main:work:telegram:-100", "user", "from telegram"},
      {"agent:b:internal:collaboration:main", "user", "from agent"},
      {"not-a-session-key", "user", "legacy"},
    }.each do |(key, role, content)|
      db.exec("INSERT INTO transcripts (session_key, role, content, created_at) VALUES (?, ?, ?, ?)",
        key, role, content, "2026-12-01T00:00:00Z")
    end
  end
  path.to_s
end

module Sebas
  module Platform
    module Store
      describe "transcripts.source（来源元数据）" do
        it "append 带来源落 source 列并原样读回；不带来源为 nil" do
          store = transcript_source_store("roundtrip")
          source = Bus::MessageSource.new("lark", "work", "ou_1", "group", "ou_9", "thread-1")
          written = store.append_transcript("agent:main:work:lark:ou_1", "user", "hello", source: source)
          written.source.should eq(source)
          store.append_transcript("agent:main:work:lark:ou_1", "agent", "hi")

          rows = store.transcripts("agent:main:work:lark:ou_1")
          rows.size.should eq(2)
          rows[0].content.should eq("hello") # 正文列不改写
          rows[0].source.should eq(source)
          rows[1].source.should be_nil
          store.close
        end

        it "JSONL 归档与 transcript.appended 事件同步带出 source；无来源的行不带该键" do
          store = transcript_source_store("side-channels")
          events = [] of Hash(String, JSON::Any)
          store.on_transcript_appended = ->(_kind : String, payload : Hash(String, JSON::Any)) do
            events << payload
          end
          key = "agent:main:acc1:email:a@x.com"
          store.append_transcript(key, "user", "mail body",
            source: Bus::MessageSource.new("email", "acc1", "a@x.com", subject: "Re: x"))
          store.append_transcript(key, "agent", "reply")

          lines = File.read_lines(store.sessions_dir / Dir.children(store.sessions_dir).first)
          JSON.parse(lines[0])["source"]["channel"].as_s.should eq("email")
          JSON.parse(lines[0])["source"]["subject"].as_s.should eq("Re: x")
          JSON.parse(lines[1]).as_h.has_key?("source").should be_false

          events.size.should eq(2)
          events[0]["source"]["channel"].as_s.should eq("email")
          events[0]["content"].as_s.should eq("mail body")
          events[1].has_key?("source").should be_false
          store.close
        end

        it "source 列内容损坏不炸读取：按无来源处理" do
          store = transcript_source_store("corrupt")
          key = "agent:main:acc1:email:a@x.com"
          first = store.append_transcript(key, "user", "one")
          second = store.append_transcript(key, "user", "two")
          store.db.exec("UPDATE transcripts SET source = ? WHERE id = ?", "{not json", first.id)
          store.db.exec("UPDATE transcripts SET source = ? WHERE id = ?", %({"channel": 1}), second.id)

          rows = store.transcripts(key)
          rows.map(&.content).should eq(["one", "two"])
          rows.map(&.source).should eq([nil, nil])
          store.close
        end

        it "backfill_transcript_sources：外部五段键的 user 行按键回填，其余不动，幂等" do
          store = transcript_source_store("backfill")
          {
            {"agent:main:work:lark:ou_1", "user"},
            {"agent:main:work:lark:ou_1", "agent"},
            {"agent:main:local:tui:web", "user"},
            {"agent:b:internal:collaboration:main", "user"},
            {"agent:main:hooks:webhook:ci", "user"},
            {"not-a-session-key", "user"},
          }.each do |(key, role)|
            store.append_transcript(key, role, "text")
          end
          store.append_transcript("agent:main:work:lark:ou_1", "user", "already sourced",
            source: Bus::MessageSource.new("lark", "work", "ou_1", "group"))

          store.backfill_transcript_sources.should eq(2)
          store.memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO).should eq("done") # 完成标记与回填同事务提交
          rows = store.transcripts("agent:main:work:lark:ou_1")
          rows[0].source.should eq(Bus::MessageSource.new("lark", "work", "ou_1")) # 回填只有三元组
          rows[1].source.should be_nil                                             # agent 行不回填
          rows[2].source.try(&.conversation_type).should eq("group")               # 已有来源不被覆盖
          store.transcripts("agent:main:local:tui:web")[0].source.should eq(
            Bus::MessageSource.new("tui", "local", "web"))
          store.transcripts("agent:b:internal:collaboration:main")[0].source.should be_nil
          store.transcripts("agent:main:hooks:webhook:ci")[0].source.should be_nil
          store.transcripts("not-a-session-key")[0].source.should be_nil

          store.backfill_transcript_sources.should eq(0) # 幂等
          store.close
        end

        it "v20 迁移：v19 存量库打开即补列并自动回填，再次打开不重跑" do
          path = legacy_v19_database("upgrade")
          store = Store.new(path)
          SchemaMigrator.current_version(store.db).should be >= 20 # 迁移只前推，v21+ 追加不回退
          rows = store.transcripts("agent:main:work:lark:ou_1")
          rows[0].content.should eq("from lark")
          rows[0].source.should eq(Bus::MessageSource.new("lark", "work", "ou_1"))
          rows[1].source.should be_nil
          store.transcripts("agent:main:work:telegram:-100")[0].source.should eq(
            Bus::MessageSource.new("telegram", "work", "-100"))
          store.transcripts("agent:b:internal:collaboration:main")[0].source.should be_nil
          store.transcripts("not-a-session-key")[0].source.should be_nil
          store.memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO).should eq("done")
          # 升级后的新行照常带来源写入
          store.append_transcript("agent:main:work:lark:ou_1", "user", "new",
            source: Bus::MessageSource.new("lark", "work", "ou_1", "p2p"))
          store.close

          reopened = Store.new(path)
          reopened.backfill_transcript_sources.should eq(0)
          reopened.close
        end

        it "完成标记缺失即重试：版本已记到 v20 但回填未完成的库，下次打开补做；完成后不再重跑" do
          path = legacy_v19_database("interrupted")
          # 模拟「迁移已提交、回填未做」：绕过 Store 直接把迁移链跑到最新
          DB.open("sqlite3:#{path}") do |db|
            SchemaMigrator.migrate(db)
          end
          store = Store.new(path)
          store.transcripts("agent:main:work:lark:ou_1")[0].source.should eq(
            Bus::MessageSource.new("lark", "work", "ou_1"))
          store.memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO).should eq("done")
          # 完成后不再重跑：之后写入的无来源行（内部路径 / 直接写入）不会被回填
          store.append_transcript("agent:main:work:lark:ou_1", "user", "written later")
          store.close

          reopened = Store.new(path)
          reopened.transcripts("agent:main:work:lark:ou_1").last.source.should be_nil
          reopened.backfill_transcript_sources_if_due(20).should be_nil
          reopened.close
        end

        it "回填失败不阻断、不落完成标记：下次重试；版本未到不执行" do
          store = transcript_source_store("retry")
          # 新库打开时回填已跑完并落了标记；删掉标记 = 「版本已记、回填未完成」的残留态
          store.db.exec("DELETE FROM memos WHERE key = ?", TRANSCRIPT_SOURCE_BACKFILL_MEMO)
          store.append_transcript("agent:main:work:lark:ou_1", "user", "legacy row")
          store.backfill_transcript_sources_if_due(19).should be_nil # 版本闸：未到 v20 不执行
          store.memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO).should be_nil

          store.db.exec("PRAGMA query_only = ON") # 让回填的写入立即失败
          store.backfill_transcript_sources_if_due(20).should be_nil
          store.memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO).should be_nil # 标记与回填同事务，一并回滚
          store.transcripts("agent:main:work:lark:ou_1")[0].source.should be_nil

          store.db.exec("PRAGMA query_only = OFF")
          store.backfill_transcript_sources_if_due(20).should eq(1) # 下次重试成功
          store.transcripts("agent:main:work:lark:ou_1")[0].source.should eq(
            Bus::MessageSource.new("lark", "work", "ou_1"))
          store.memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO).should eq("done")
          store.close
        end
      end
    end
  end
end
