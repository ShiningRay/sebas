require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"
require "../../../src/platform/store/search_text"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def temp_transcript_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-transcript-search-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  module Platform
    module Store
      describe "SearchText 与 transcript 全文检索存储层（M11.5-WP1 #971）" do
        it "E6 normalize_body：每个 CJK 字符与相邻字符间插空格，其余原样保留" do
          SearchText.normalize_body("我今天去了北京").should eq("我 今 天 去 了 北 京")
          SearchText.normalize_body("OpenAI发布会").should eq("OpenAI 发 布 会")
          SearchText.normalize_body("hello world").should eq("hello world")
          SearchText.normalize_body("北京，开会").should eq("北 京 ， 开 会")
          SearchText.normalize_body("発売する").should eq("発 売 す る")
          SearchText.normalize_body("한국어").should eq("한 국 어")
          SearchText.normalize_body("北京 开会").should eq("北 京 开 会")
          SearchText.normalize_body("").should eq("")
        end

        it "E6 to_match：CJK 短语、字母数字短语、短语间 AND、不透传 FTS5 语法" do
          SearchText.to_match("北京开会").should eq(%("北 京 开 会"))
          SearchText.to_match("OpenAI 发布会，几点").should eq(%("OpenAI" "发 布 会" "几 点"))
          SearchText.to_match(%(北京 OR "上海")).should eq(%("北 京" "OR" "上 海"))
          SearchText.to_match("北京*").should eq(%("北 京"))
          SearchText.to_match("foo-bar:(baz)").should eq(%("foo" "bar" "baz"))
          SearchText.to_match("a北京b").should eq(%("a" "北 京" "b"))
          SearchText.to_match("").should eq("")
          SearchText.to_match("  ，。！？()*:\"'").should eq("")
        end

        it "CJK 判定按 Unicode 区块（Han/假名/谚文音节），不含标点、ASCII 与谚文字母" do
          SearchText.cjk?('北').should be_true
          SearchText.cjk?(0x3400.chr).should be_true
          SearchText.cjk?(0x20000.chr).should be_true
          SearchText.cjk?('あ').should be_true
          SearchText.cjk?('ア').should be_true
          SearchText.cjk?(0xFF76.chr).should be_true
          SearchText.cjk?('한').should be_true
          SearchText.cjk?('，').should be_false
          SearchText.cjk?('a').should be_false
          SearchText.cjk?('1').should be_false
          SearchText.cjk?(0x1100.chr).should be_false
        end

        it "E6 中文检索命中语义：词、多短语 AND、中英混排、单字、大小写与语法字面化" do
          store = temp_transcript_store("e6")
          begin
            s1 = "agent:main:acc:email:peer1"
            r1 = store.append_transcript(s1, "user", "我今天去了北京开会")
            r2 = store.append_transcript(s1, "agent", "北京和上海都下雨")
            r3 = store.append_transcript(s1, "user", "OpenAI 发布会，几点开始")
            r4 = store.append_transcript(s1, "agent", "single 字 and Mixed CASE")
            store.append_transcript(s1, "tool", "北京开会工具回包")
            r6 = store.append_transcript(s1, "system", "北京开会系统消息")
            rows = store.transcripts(s1)
            cursor = store.index_transcripts(rows, rows.last.id)
            cursor.should eq(r6.id)

            search = ->(query : String) do
              store.search_transcripts(SearchText.to_match(query), session_key: s1)
            end

            search.call("北京").map(&.id).sort!.should eq([r1.id, r2.id].sort!)
            search.call("北京开会").map(&.id).should eq([r1.id])
            search.call("发布会").map(&.id).should eq([r3.id])
            search.call("OpenAI发布会").map(&.id).should eq([r3.id])
            search.call("openai").map(&.id).should eq([r3.id])
            search.call("字").map(&.id).should eq([r4.id])
            search.call("北京 OR 上海").should be_empty
            search.call("北京*").map(&.id).sort!.should eq([r1.id, r2.id].sort!)
            search.call(%("北京")).map(&.id).sort!.should eq([r1.id, r2.id].sort!)
            search.call("(北京)").map(&.id).sort!.should eq([r1.id, r2.id].sort!)
            search.call("北京:上海").map(&.id).should eq([r2.id])
            search.call("，。！").should be_empty
            # tool / system 行不入索引（r5/r6 含同一关键词也不得命中）
            search.call("工具回包").should be_empty
            search.call("系统消息").should be_empty
          ensure
            store.close
          end
        end

        it "范围过滤用 substr 等值而非 LIKE；session_key / agent_id 范围与交集" do
          store = temp_transcript_store("scope")
          begin
            s1 = "agent:main:acc:email:peer_1"
            s2 = "agent:main:acc:email:peerX1"
            s3 = "agent:main:acc:email:peer%1"
            s4 = "agent:main:acc:email:peerZZ1"
            w1 = "agent:writer:acc:email:peer1"
            rows = [
              store.append_transcript(s1, "user", "scope word alpha"),
              store.append_transcript(s2, "user", "scope word beta"),
              store.append_transcript(s3, "user", "scope word gamma"),
              store.append_transcript(s4, "user", "scope word delta"),
              store.append_transcript(w1, "user", "scope word epsilon"),
            ]
            store.index_transcripts(rows, rows.last.id)
            match = SearchText.to_match("scope")

            store.search_transcripts(match, session_key: s1).map(&.session_key).should eq([s1])
            store.search_transcripts(match, session_key: s3).map(&.session_key).should eq([s3])
            store.search_transcripts(match, agent_id: "main").map(&.session_key).sort!.should eq([s1, s2, s3, s4].sort!)
            store.search_transcripts(match, agent_id: "writer").map(&.session_key).should eq([w1])
            store.search_transcripts(match, session_key: s1, agent_id: "writer").should be_empty
            store.search_transcripts(match, session_key: s1, agent_id: "main").map(&.session_key).should eq([s1])
            store.search_transcripts(match).size.should eq(5)
          ensure
            store.close
          end
        end

        it "limit 与 offset 分页并保持 rank / id 排序" do
          store = temp_transcript_store("paging")
          begin
            s1 = "agent:main:acc:email:peer1"
            rows = Array.new(3) do |i|
              store.append_transcript(s1, "user", "paging common word #{i}")
            end
            store.index_transcripts(rows, rows.last.id)
            match = SearchText.to_match("paging")
            all = store.search_transcripts(match, session_key: s1)
            all.size.should eq(3)
            page1 = store.search_transcripts(match, session_key: s1, limit: 2, offset: 0)
            page2 = store.search_transcripts(match, session_key: s1, limit: 2, offset: 2)
            page1.size.should eq(2)
            page2.size.should eq(1)
            (page1 + page2).map(&.id).should eq(all.map(&.id))
            store.search_transcripts(match, session_key: s1, limit: 0).should be_empty
            store.search_transcripts(match, session_key: s1, offset: -1).should be_empty
          ensure
            store.close
          end
        end

        it "空 / 纯标点查询规范化后为空：不查库直接返回空结果" do
          store = temp_transcript_store("empty")
          s1 = "agent:main:acc:email:peer1"
          row = store.append_transcript(s1, "user", "北京开会")
          store.index_transcripts([row], row.id)
          store.close
          # 连接已关闭：若查库会抛错；空 MATCH 串必须直接返回空结果。
          store.search_transcripts(SearchText.to_match("")).should be_empty
          store.search_transcripts(SearchText.to_match("，。！？")).should be_empty
          store.search_transcripts("   ").should be_empty
        end

        it "index_transcripts 只索引 user/agent 行，游标覆盖批内全部行" do
          store = temp_transcript_store("roles")
          begin
            s1 = "agent:main:acc:email:peer1"
            u = store.append_transcript(s1, "user", "indexed user alpha")
            store.append_transcript(s1, "tool", "tool only beta")
            a = store.append_transcript(s1, "agent", "indexed agent gamma")
            store.append_transcript(s1, "compaction", "compaction delta")
            store.append_transcript(s1, "system", "system epsilon")
            asst = store.append_transcript(s1, "assistant", "assistant zeta")
            rows = store.transcripts(s1)
            cursor = store.index_transcripts(rows, rows.last.id)
            cursor.should eq(asst.id)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(2_i64)
            store.search_transcripts(SearchText.to_match("beta"), session_key: s1).should be_empty
            store.search_transcripts(SearchText.to_match("delta"), session_key: s1).should be_empty
            store.search_transcripts(SearchText.to_match("epsilon"), session_key: s1).should be_empty
            store.search_transcripts(SearchText.to_match("zeta"), session_key: s1).should be_empty
            store.search_transcripts(SearchText.to_match("alpha"), session_key: s1).map(&.id).should eq([u.id])
            store.search_transcripts(SearchText.to_match("gamma"), session_key: s1).map(&.id).should eq([a.id])
          ensure
            store.close
          end
        end

        it "E8 search_memory 缺省排除 session；kind=session 收敛为空；kind=memory 对照组不变" do
          store = temp_transcript_store("e8-convergence")
          begin
            s1 = "agent:main:acc:email:peer1"
            row = store.append_transcript(s1, "user", "会话机密 uniqueterm")
            store.index_transcripts([row], row.id)
            store.search_memory("uniqueterm").should be_empty
            store.search_memory("uniqueterm", kind: "session").should be_empty
            store.search_memory("uniqueterm", kind: "memory").should be_empty

            store.index_memory("memory", "MEMORY.md", "user prefers concise replies")
            results = store.search_memory("concise")
            results.size.should eq(1)
            results.first.kind.should eq("memory")
            results.first.key.should eq("MEMORY.md")
            results.first.body.should eq("user prefers concise replies")
            store.search_memory("concise", kind: "memory").map(&.key).should eq(["MEMORY.md"])
            store.search_memory("concise", kind: "note").should be_empty
          ensure
            store.close
          end
        end

        it "E8 index_memory 按 key 删除加 kind 限定：同键他类行与 session 行不受影响" do
          store = temp_transcript_store("e8-kind-delete")
          begin
            key = "shared-key"
            store.index_memory("memory", key, "memory old alpha")
            store.index_memory("note", key, "note keep beta")
            store.index_memory("memory", key, "memory new gamma")
            store.search_memory("alpha").should be_empty
            store.search_memory("gamma", kind: "memory").map(&.key).should eq([key])
            store.search_memory("beta", kind: "note").map(&.key).should eq([key])

            s1 = "agent:main:acc:email:peer1"
            row = store.append_transcript(s1, "user", "session keep delta")
            store.index_transcripts([row], row.id)
            session_index_key = store.transcript_search_key(s1, row.id)
            store.index_memory("memory", session_index_key, "memory collides")
            store.search_transcripts(SearchText.to_match("delta"), session_key: s1).map(&.id).should eq([row.id])

            # delete_memory 既有 kind 可选口径保持：带 kind 只删该类，不带 kind 全删。
            store.delete_memory(key, "note")
            store.search_memory("beta", kind: "note").should be_empty
            store.search_memory("gamma", kind: "memory").size.should eq(1)
            store.delete_memory(key)
            store.search_memory("gamma", kind: "memory").should be_empty
          ensure
            store.close
          end
        end

        it "E11 真值校验：不存在 / 他会话 / 畸形键的伪造索引行被丢弃并 WARN" do
          store = temp_transcript_store("e11-truth")
          begin
            s1 = "agent:main:acc:email:peer1"
            s2 = "agent:main:acc:email:peer2"
            r1 = store.append_transcript(s1, "user", "truth check alpha")
            r2 = store.append_transcript(s2, "user", "truth check alpha")
            store.index_transcripts([r1, r2], r2.id)
            store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
              "#{s1}:999999", "forgedmissing")
            store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
              "#{s1}:#{r2.id}", "forgedmismatch")
            store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
              "malformed-no-colon", "forgedmalformed")
            store.db.exec("INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
              "#{s1}:notanumber", "forgedbadid")

            ::Log.capture("sebas", :warn) do |logs|
              store.search_transcripts(SearchText.to_match("forgedmissing"), session_key: s1).should be_empty
              logs.check(:warn, /transcript 999999 missing/)
              logs.empty
            end

            ::Log.capture("sebas", :warn) do |logs|
              store.search_transcripts(SearchText.to_match("forgedmismatch"), session_key: s1).should be_empty
              logs.check(:warn, /transcript #{r2.id} session mismatch/)
              logs.empty
            end

            ::Log.capture("sebas", :warn) do |logs|
              store.search_transcripts(SearchText.to_match("forgedmalformed")).should be_empty
              logs.check(:warn, /malformed key/)
              logs.empty
            end

            ::Log.capture("sebas", :warn) do |logs|
              store.search_transcripts(SearchText.to_match("forgedbadid"), session_key: s1).should be_empty
              logs.check(:warn, /malformed transcript id/)
              logs.empty
            end

            # 伪造行不影响真实行检索，真值行按 scope 正常返回且无 WARN。
            ::Log.capture("sebas", :warn) do |logs|
              scoped = store.search_transcripts(SearchText.to_match("truth"), session_key: s1)
              scoped.map(&.id).should eq([r1.id])
              logs.empty
            end
            ::Log.capture("sebas", :warn) do |logs|
              global = store.search_transcripts(SearchText.to_match("truth"))
              global.map(&.id).sort!.should eq([r1.id, r2.id].sort!)
              logs.empty
            end
          ensure
            store.close
          end
        end

        it "游标 memo 读写、格式版本常量与清空会话索引" do
          store = temp_transcript_store("cursor")
          begin
            fresh = store.transcript_search_cursor
            fresh.version.should eq(0)
            fresh.id.should eq(0_i64)

            store.set_transcript_search_cursor(42_i64)
            cursor = store.transcript_search_cursor
            cursor.version.should eq(TRANSCRIPT_SEARCH_FORMAT_VERSION)
            cursor.id.should eq(42_i64)
            raw = store.memo_get(TRANSCRIPT_SEARCH_CURSOR_MEMO)
            fail "cursor memo missing" unless raw
            JSON.parse(raw)["v"].as_i.should eq(TRANSCRIPT_SEARCH_FORMAT_VERSION)
            JSON.parse(raw)["id"].as_i64.should eq(42_i64)

            store.memo_replace(TRANSCRIPT_SEARCH_CURSOR_MEMO, "{not json")
            ::Log.capture("sebas", :warn) do |logs|
              bad = store.transcript_search_cursor
              bad.version.should eq(0)
              bad.id.should eq(0_i64)
              logs.check(:warn, /cursor unreadable/)
              logs.empty
            end

            store.index_memory("memory", "MEMORY.md", "keep memory")
            row = store.append_transcript("agent:main:acc:email:peer1", "user", "session row clear")
            store.index_transcripts([row], row.id)
            store.clear_transcript_search_index
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(0_i64)
            store.search_memory("memory").size.should eq(1)
          ensure
            store.close
          end
        end

        it "批量写事务原子性：游标写失败时索引行整批回滚，重试成功后游标推进" do
          store = temp_transcript_store("atomic")
          begin
            s1 = "agent:main:acc:email:peer1"
            rows = [
              store.append_transcript(s1, "user", "atomic batch alpha"),
              store.append_transcript(s1, "agent", "atomic batch beta"),
            ]
            store.db.exec(
              "CREATE TRIGGER fail_cursor_insert BEFORE INSERT ON memos " \
              "WHEN NEW.key = 'transcript_search_cursor' " \
              "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")
            store.db.exec(
              "CREATE TRIGGER fail_cursor_update BEFORE UPDATE ON memos " \
              "WHEN NEW.key = 'transcript_search_cursor' " \
              "BEGIN SELECT RAISE(ABORT, 'injected cursor failure'); END")

            expect_raises(::Exception) do
              store.index_transcripts(rows, rows.last.id)
            end
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(0_i64)
            store.transcript_search_cursor.id.should eq(0_i64)

            store.db.exec("DROP TRIGGER fail_cursor_insert")
            store.db.exec("DROP TRIGGER fail_cursor_update")
            cursor = store.index_transcripts(rows, rows.last.id)
            cursor.should eq(rows.last.id)
            store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64).should eq(2_i64)
            store.transcript_search_cursor.id.should eq(rows.last.id)
            store.search_transcripts(SearchText.to_match("atomic"), session_key: s1).size.should eq(2)
          ensure
            store.close
          end
        end
      end
    end
  end
end
