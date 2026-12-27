# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环端口运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "../support/m11_5_acceptance_support"

module Sebas
  describe "M11.5 transcript 全文检索独立验收（#976，隔离实例）" do
    it "E1 append 路径零变化：索引器未启动时不可检索，transcripts/JSONL/事件逐项一致" do
      M115Acc.with_store("e1") do |store|
        key = "agent:main:acc:email:alice@example.com"
        events = [] of Hash(String, JSON::Any)
        store.on_transcript_appended = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
        row = M115Acc.append(store, key, "user", "北京开会 alpha")

        M115Acc.search_ids(store, "北京开会", session_key: key).should be_empty
        M115Acc.search_ids(store, "alpha", session_key: key).should be_empty
        M115Acc.transcript_index_count(store).should eq(0_i64)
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
      end
    end

    it "E2 增量：user/agent 落库后周期内可命中；tool/compaction/system/assistant 不入索引" do
      M115Acc.with_store("e2") do |store|
        key = "agent:main:acc:email:peer1"
        indexer = Sessions::Search::TranscriptIndexer.new(store, scan_interval: 20.milliseconds)
        begin
          indexer.start
          u = M115Acc.append(store, key, "user", "我今天去了北京开会")
          M115Acc.append(store, key, "tool", "toolonly 北京开会")
          a = M115Acc.append(store, key, "agent", "OpenAI 发布会几点")
          M115Acc.append(store, key, "compaction", "compactiononly")
          M115Acc.append(store, key, "system", "systemonly")
          M115Acc.append(store, key, "assistant", "assistantonly")

          M115Acc.wait_until(5.seconds) do
            !M115Acc.search_ids(store, "北京", session_key: key).empty? &&
              !M115Acc.search_ids(store, "发布会", session_key: key).empty?
          end.should be_true

          M115Acc.search_ids(store, "北京", session_key: key).should eq([u.id])
          M115Acc.search_ids(store, "发布会", session_key: key).should eq([a.id])
          M115Acc.search_ids(store, "toolonly", session_key: key).should be_empty
          M115Acc.search_ids(store, "compactiononly", session_key: key).should be_empty
          M115Acc.search_ids(store, "systemonly", session_key: key).should be_empty
          M115Acc.search_ids(store, "assistantonly", session_key: key).should be_empty
          body = store.db.query_one(
            "SELECT body FROM search WHERE kind = 'session' AND key = ?",
            store.transcript_search_key(key, u.id), as: String)
          body.should eq(Platform::Store::SearchText.normalize_body("我今天去了北京开会"))

          later = M115Acc.append(store, key, "user", "later incremental 增量")
          M115Acc.wait_until(5.seconds) do
            !M115Acc.search_ids(store, "incremental", session_key: key).empty?
          end.should be_true
          M115Acc.search_ids(store, "incremental", session_key: key).should eq([later.id])
          M115Acc.transcript_index_count(store).should eq(3_i64)
        ensure
          indexer.stop
          M115Acc.wait_until(2.seconds) { !indexer.running? }.should be_true
        end
      end
    end

    it "E3 存量回填：Gateway 启动先于回填完成；期间 append 正常无 checkout_timeout；最终全量可检索" do
      key = "agent:main:acc:email:alice@example.com"
      expected_seed_index = 1001_i64
      max_seed = 0_i64
      M115Acc.with_gateway("e3", ->(seed_store : Platform::Store::Store) do
        seed_store.db.transaction do |tx|
          conn = tx.connection
          M115Acc.seed_raw_transcript(conn, key, "user", "firstbatch alpha")
          699.times { |i| M115Acc.seed_raw_transcript(conn, key, "user", "user backfill #{i}") }
          200.times { |i| M115Acc.seed_raw_transcript(conn, key, "tool", "toolbackfill #{i}") }
          300.times { |i| M115Acc.seed_raw_transcript(conn, key, "agent", "agent backfill #{i}") }
          100.times { |i| M115Acc.seed_raw_transcript(conn, key, "compaction", "compactionbackfill #{i}") }
          100.times { |i| M115Acc.seed_raw_transcript(conn, key, "system", "systembackfill #{i}") }
          100.times { |i| M115Acc.seed_raw_transcript(conn, key, "assistant", "assistantbackfill #{i}") }
          M115Acc.seed_raw_transcript(conn, key, "user", "lastbatch omega")
        end
        max_seed = seed_store.max_transcript_id.as(Int64)
        nil
      end) do |gateway, _dir|
        idx = M115Acc.unwrap(gateway.transcript_indexer)
        started = Time.instant
        gateway.run
        (Time.instant - started).should be < 3.seconds
        idx.running?.should be_true
        gateway.store.transcript_search_cursor.id.should be < max_seed

        append_started = Time.instant
        live = gateway.store.append_transcript(key, "user", "live during backfill zeta")
        (Time.instant - append_started).should be < 3.seconds

        M115Acc.wait_until(15.seconds) do
          gateway.store.transcript_search_cursor.id == gateway.store.max_transcript_id
        end.should be_true
        M115Acc.transcript_index_count(gateway.store).should eq(expected_seed_index + 1)
        M115Acc.search_ids(gateway.store, "firstbatch", session_key: key).should eq([1_i64])
        M115Acc.search_ids(gateway.store, "lastbatch", session_key: key).size.should eq(1)
        M115Acc.search_ids(gateway.store, "zeta", session_key: key).should eq([live.id])
        M115Acc.search_ids(gateway.store, "toolbackfill").should be_empty
        M115Acc.search_ids(gateway.store, "compactionbackfill").should be_empty
        M115Acc.search_ids(gateway.store, "systembackfill").should be_empty
        M115Acc.search_ids(gateway.store, "assistantbackfill").should be_empty
      end
    end

    it "E6 中文检索：词/短语 AND/中英混排/单字/大小写/语法字面化与空查询不查库" do
      M115Acc.with_store("e6") do |store|
        key = "agent:main:acc:email:peer1"
        r1 = M115Acc.append(store, key, "user", "我今天去了北京开会")
        r2 = M115Acc.append(store, key, "agent", "北京和上海都下雨")
        r3 = M115Acc.append(store, key, "user", "OpenAI 发布会，几点开始")
        r4 = M115Acc.append(store, key, "agent", "single 字 and Mixed CASE")
        M115Acc.append(store, key, "tool", "北京开会工具回包")
        M115Acc.append(store, key, "system", "北京开会系统消息")
        M115Acc.index_all(store)

        Platform::Store::SearchText.normalize_body("我今天去了北京").should eq("我 今 天 去 了 北 京")
        Platform::Store::SearchText.to_match("北京开会").should eq(%("北 京 开 会"))
        Platform::Store::SearchText.to_match("OpenAI 发布会，几点").should eq(%("OpenAI" "发 布 会" "几 点"))
        Platform::Store::SearchText.to_match(%(北京 OR "上海")).should eq(%("北 京" "OR" "上 海"))
        Platform::Store::SearchText.to_match("北京*").should eq(%("北 京"))
        Platform::Store::SearchText.to_match("foo-bar:(baz)").should eq(%("foo" "bar" "baz"))
        Platform::Store::SearchText.to_match("，。！？()*:\"'").should eq("")

        M115Acc.search_ids(store, "北京", session_key: key).sort!.should eq([r1.id, r2.id].sort!)
        M115Acc.search_ids(store, "北京开会", session_key: key).should eq([r1.id])
        M115Acc.search_ids(store, "发布会", session_key: key).should eq([r3.id])
        M115Acc.search_ids(store, "OpenAI发布会", session_key: key).should eq([r3.id])
        M115Acc.search_ids(store, "openai", session_key: key).should eq([r3.id])
        M115Acc.search_ids(store, "字", session_key: key).should eq([r4.id])
        M115Acc.search_ids(store, "case", session_key: key).should eq([r4.id])
        M115Acc.search_ids(store, "北京 OR 上海", session_key: key).should be_empty
        M115Acc.search_ids(store, "北京*", session_key: key).sort!.should eq([r1.id, r2.id].sort!)
        M115Acc.search_ids(store, %("北京"), session_key: key).sort!.should eq([r1.id, r2.id].sort!)
        M115Acc.search_ids(store, "(北京)", session_key: key).sort!.should eq([r1.id, r2.id].sort!)
        M115Acc.search_ids(store, "北京:上海", session_key: key).should eq([r2.id])
        M115Acc.search_ids(store, "工具回包", session_key: key).should be_empty
        M115Acc.search_ids(store, "系统消息", session_key: key).should be_empty
        M115Acc.search_ids(store, "，。！").should be_empty
      end

      dir = M115Acc.tmp_dir("e6-closed")
      closed = Platform::Store::Store.new(dir / "sebas.db")
      closed.close
      begin
        closed.search_transcripts(Platform::Store::SearchText.to_match("")).should be_empty
        closed.search_transcripts(Platform::Store::SearchText.to_match("，。！？")).should be_empty
        closed.search_transcripts("   ").should be_empty
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E7 模型侧范围：S1 只命中 S1、S2 不串；fork_child 只命中自身；跨会话 scope_denied" do
      M115Acc.with_store("e7") do |store|
        s1 = "agent:main:acc1:email:peer1"
        s2 = "agent:main:acc1:email:peer2"
        fork = "agent:main:internal:fork:fork:abc:1"
        source = Platform::Bus::MessageSource.new("email", "acc1", "peer1", subject: "Re: x")
        r1 = M115Acc.append(store, s1, "user", "alpha keyword from session one", source)
        M115Acc.append(store, s1, "agent", "beta reply")
        M115Acc.append(store, s2, "user", "alpha keyword from session two")
        M115Acc.append(store, s2, "user", "secret only in session two")
        M115Acc.append(store, fork, "user", "fork only token")
        M115Acc.index_all(store)

        tool = Tools::SessionSearchTool.new
        result = tool.run(M115Acc.args("alpha"), M115Acc.ctx(store, s1))
        result.ok?.should be_true
        result.output.lines.size.should eq(1)
        result.output.should match(
          /\A##{r1.id} \S+ \[user\] \[source channel=email account=acc1 peer=peer1 subject="Re: x"\]: alpha keyword from session one\z/
        )
        result.output.should_not contain("session two")
        other = tool.run(M115Acc.args("alpha"), M115Acc.ctx(store, s2))
        other.output.should contain("session two")
        other.output.should_not contain("session one")
        tool.run(M115Acc.args("secret"), M115Acc.ctx(store, s1)).output.should eq("(no results)")
        tool.run(M115Acc.args("fork"), M115Acc.ctx(store, s1)).output.should eq("(no results)")
        tool.run(M115Acc.args("fork"), M115Acc.ctx(store, fork)).output.should contain("fork only token")
        tool.run(M115Acc.args("alpha"), M115Acc.ctx(store, fork)).output.should eq("(no results)")

        cross = tool.run(M115Acc.args("alpha", session_key: s2), M115Acc.ctx(store, s1))
        cross.ok?.should be_false
        cross.code.should eq("scope_denied")
        cross.category.should eq(Tools::ErrorCategory::Permanent)
        cross.error.to_s.should contain("仅可检索当前会话")
        tool.run(M115Acc.args("alpha", session_key: s1), M115Acc.ctx(store, s1)).output.should contain("session one")

        channels = Channels::Registry.new
        executor = Tools::Executor.new(Tools.default_registry(channels), channels)
        e2e = executor.run("session.search", M115Acc.args("beta"), M115Acc.ctx(store, s1))
        e2e.ok?.should be_true
        e2e.output.should contain("beta reply")
      end
    end

    it "E8 收敛：memory.search 不命中 transcript 行；kind=memory 不变；memory.save 拒收 session 且不删索引" do
      M115Acc.with_store("e8") do |store|
        key = "agent:main:acc1:email:e8"
        row = M115Acc.append(store, key, "user", "transcript-only uniqueterm")
        M115Acc.index_all(store)
        store.index_memory("memory", "MEMORY.md", "user prefers concise replies")
        ctx = M115Acc.ctx(store, key)
        memory_search = Tools::MemorySearchTool.new

        only_transcript = memory_search.run(M115Acc.args("uniqueterm"), ctx)
        only_transcript.ok?.should be_true
        only_transcript.output.should eq("(no results)")
        memory_search.run(M115Acc.args("uniqueterm", kind: "memory"), ctx).output.should eq("(no results)")
        memory_search.run(M115Acc.args("uniqueterm", kind: "session"), ctx).ok?.should be_false
        memory_search.run(M115Acc.args("uniqueterm", kind: "session"), ctx).code.should eq("invalid_args")

        mem = memory_search.run(M115Acc.args("concise"), ctx)
        mem.ok?.should be_true
        mem.output.should eq("[memory] MEMORY.md: user prefers concise replies")
        mem_kind = memory_search.run(M115Acc.args("concise", kind: "memory"), ctx)
        mem_kind.ok?.should be_true
        mem_kind.output.should eq("[memory] MEMORY.md: user prefers concise replies")
        store.search_memory("uniqueterm").should be_empty
        store.search_memory("uniqueterm", kind: "session").should be_empty

        save = Tools::MemorySaveTool.new
        bad = save.run(JSON.parse(%({"key": "k1", "body": "reserved kind body", "kind": "session"})), ctx)
        bad.ok?.should be_false
        bad.code.should eq("invalid_args")
        store.memo_get("memory:session:k1").should be_nil
        store.search_memory("reserved").should be_empty

        session_index_key = store.transcript_search_key(key, row.id)
        same_key = save.run(
          JSON.parse(%({"key": "#{session_index_key}", "body": "memory collision alpha", "kind": "memory"})), ctx)
        same_key.ok?.should be_true
        store.search_memory("collision", kind: "memory").map(&.key).should eq([session_index_key])
        M115Acc.search_ids(store, "uniqueterm", session_key: key).should eq([row.id])
      end
    end

    it "E9 工具面不变项：reception/fork 默认档、workflow 白名单不含 session.search；默认工具面注册只读工具" do
      Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
      Agents::Reception::READ_ONLY_TOOLS.includes?("session.search").should be_false
      Orchestration::Fork::Capability::DEFAULT_READ_ONLY.should eq(["memory.search", "session.read"])
      Orchestration::Fork::Capability::DEFAULT_READ_ONLY.includes?("session.search").should be_false
      default_grant = Orchestration::Fork::Capability.resolve(nil, ["*"])
      default_grant.effective.should eq(["memory.search", "session.read"])
      default_grant.effective.includes?("session.search").should be_false
      Orchestration::Fork::Capability.resolve(["session.search"], ["*"]).effective.should eq(["session.search"])

      Orchestration::DSL::Validator::KNOWN_TOOLS.includes?("session.search").should be_false
      wf = Orchestration::DSL::Parser.parse_workflow(<<-YAML)
        id: search-wf
        trigger:
          type: cron
          schedule: "0 9 * * *"
        actions:
          - id: search
            tool: session.search
            args: { query: "alpha" }
        YAML
      errors = Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
      errors.should contain("workflow.search-wf.actions[search]: unknown tool 'session.search'")

      agent = Platform::Config::AgentConfig.from_yaml("model: test")
      face = Tools::Face.build(
        Channels::Registry.new, nil, agent, true, config: Platform::Config::Config.new)
      face.names.should eq(["session.read", "config.view_self"])
      face.names.includes?("session.search").should be_false

      registry = Tools.default_registry(Channels::Registry.new)
      tool = M115Acc.unwrap(registry.find("session.search"))
      tool.name.should eq("session.search")
      tool.replay.should eq(Tools::ReplaySemantics::Safe)
      tool.risk.should eq(Tools::Risk::Low)
      tool.side_effect.should eq(Tools::SideEffect::ReadOnly)
      registry.describe.should contain("session.search")
    end

    it "E10 管理面：全局/会话/agent/交集范围、字段与 null 状态、IPC/HTTP 同形、source 与 sessions.read 一致" do
      M115Acc.with_dual do |ipc, http, store, _dir|
        s1 = "agent:main:acc:email:peer1"
        s2 = "agent:main:acc:email:peer2"
        s3 = "agent:other:acc:email:peer3"
        s4 = "agent:main:acc:email:peer4"
        M115Acc.seed_session(store, s1, "main", "user", "active")
        M115Acc.seed_session(store, s2, "main", "fork_child", "dormant")
        M115Acc.seed_session(store, s3, "other", "user", "archived")
        source = Platform::Bus::MessageSource.new("email", "acc", "peer1", "p2p", "u9", "th-1", "hello")
        r1 = M115Acc.append(store, s1, "user", "nebula first in main", source)
        r2 = M115Acc.append(store, s1, "agent", "nebula reply in main")
        r3 = M115Acc.append(store, s2, "user", "nebula fork")
        r4 = M115Acc.append(store, s3, "agent", "nebula other agent")
        r5 = M115Acc.append(store, s4, "user", "nebula orphan")
        M115Acc.append(store, s1, "tool", "nebula tool should not index")
        M115Acc.append(store, s1, "assistant", "nebula assistant should not index")
        max_id = M115Acc.index_all(store)

        global = M115Acc.search_via_ipc(ipc, {"query" => JSON::Any.new("nebula")})
        global["query"].as_s.should eq("nebula")
        global["scope"]["session_key"].raw.should be_nil
        global["scope"]["agent_id"].raw.should be_nil
        global["indexed_through"].as_i64.should eq(max_id)
        global["truncated"].as_bool.should be_false
        global["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id, r3.id, r4.id, r5.id].sort)
        m1 = M115Acc.match_for(global, r1.id)
        m1["session_key"].as_s.should eq(s1)
        m1["agent_id"].as_s.should eq("main")
        m1["session_kind"].as_s.should eq("user")
        m1["session_status"].as_s.should eq("active")
        m1["role"].as_s.should eq("user")
        m1["created_at"].as_s.should eq(r1.created_at)
        m1["excerpt"].as_s.should contain("nebula")
        m1["source"]["channel"].as_s.should eq("email")
        m1["source"]["subject"].as_s.should eq("hello")

        read = M115Acc.ipc_request(ipc.port, M115Acc::TOKEN, "sessions.read",
          {"session_key" => JSON::Any.new(s1)})
        read["ok"].as_bool.should be_true
        read_entry = read["payload"]["entries"].as_a.map { |raw| JSON.parse(raw.as_s) }
          .find { |entry| entry["cursor"].as_i64 == r1.id }
        read_entry.should_not be_nil
        m1["source"].should eq(M115Acc.unwrap(read_entry)["source"])

        m2 = M115Acc.match_for(global, r2.id)
        m2.as_h.has_key?("source").should be_false
        m5 = M115Acc.match_for(global, r5.id)
        m5["session_kind"].raw.should be_nil
        m5["session_status"].raw.should be_nil
        M115Acc.match_for(global, r3.id)["session_kind"].as_s.should eq("fork_child")
        M115Acc.match_for(global, r3.id)["session_status"].as_s.should eq("dormant")
        M115Acc.match_for(global, r4.id)["agent_id"].as_s.should eq("other")

        by_key = M115Acc.search_via_ipc(ipc, {
          "query" => JSON::Any.new("nebula"), "session_key" => JSON::Any.new(s1),
        })
        by_key["scope"]["session_key"].as_s.should eq(s1)
        by_key["scope"]["agent_id"].raw.should be_nil
        by_key["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id].sort)
        by_agent = M115Acc.search_via_ipc(ipc, {
          "query" => JSON::Any.new("nebula"), "agent_id" => JSON::Any.new("main"),
        })
        by_agent["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id, r3.id, r5.id].sort)
        both = M115Acc.search_via_ipc(ipc, {
          "query" => JSON::Any.new("nebula"), "session_key" => JSON::Any.new(s1),
          "agent_id" => JSON::Any.new("main"),
        })
        both["matches"].as_a.map(&.["cursor"].as_i64).sort!.should eq([r1.id, r2.id].sort)
        mismatch = M115Acc.search_via_ipc(ipc, {
          "query" => JSON::Any.new("nebula"), "session_key" => JSON::Any.new(s1),
          "agent_id" => JSON::Any.new("other"),
        })
        mismatch["matches"].as_a.should be_empty

        http_res = M115Acc.http_get(http, "/api/v1/sessions.search",
          {"query" => "nebula", "session_key" => s1, "limit" => "10", "offset" => "0"})
        http_res.status_code.should eq(200)
        ipc_payload = M115Acc.search_via_ipc(ipc, {
          "query" => JSON::Any.new("nebula"), "session_key" => JSON::Any.new(s1),
          "limit" => JSON::Any.new(10_i64), "offset" => JSON::Any.new(0_i64),
        })
        JSON.parse(http_res.body).should eq(ipc_payload)
      end
    end

    it "E10 非法参数 error_response、HTTP/IPC 认证与只读边界" do
      M115Acc.with_dual do |ipc, http, store, _dir|
        key = "agent:main:acc:email:readonly"
        M115Acc.seed_session(store, key, "main", "user", "active")
        M115Acc.append(store, key, "user", "readonly nebula")
        M115Acc.index_all(store)

        M115Acc.expect_dual_invalid(ipc, http, {} of String => JSON::Any,
          {} of String => String, "query is required")
        M115Acc.expect_dual_invalid(ipc, http, {"query" => JSON::Any.new("   ")},
          {"query" => "   "}, "query must not be blank")
        long = "x" * 201
        M115Acc.expect_dual_invalid(ipc, http, {"query" => JSON::Any.new(long)},
          {"query" => long}, "query must be at most 200 characters")
        M115Acc.expect_dual_invalid(ipc, http,
          {"query" => JSON::Any.new("ok"), "limit" => JSON::Any.new(0_i64)},
          {"query" => "ok", "limit" => "0"}, "limit must be an integer between 1 and 100")
        M115Acc.expect_dual_invalid(ipc, http,
          {"query" => JSON::Any.new("ok"), "offset" => JSON::Any.new(-1_i64)},
          {"query" => "ok", "offset" => "-1"}, "offset must be a non-negative integer")
        M115Acc.expect_dual_invalid(ipc, http,
          {"query" => JSON::Any.new("ok"), "session_key" => JSON::Any.new(" ")},
          {"query" => "ok", "session_key" => " "}, "session_key must not be blank")

        no_auth = M115Acc.http_get(http, "/api/v1/sessions.search", {"query" => "nebula"}, token: nil)
        no_auth.status_code.should eq(401)
        JSON.parse(no_auth.body)["error"].as_s.should eq("unauthorized")
        wrong = M115Acc.http_get(http, "/api/v1/sessions.search", {"query" => "nebula"}, token: "wrong")
        wrong.status_code.should eq(401)
        ipc_res = M115Acc.ipc_request(ipc.port, nil, "sessions.search", {"query" => JSON::Any.new("nebula")})
        ipc_res["ok"].as_bool.should be_false
        ipc_res["error"].as_s.should contain("requires an authenticated hello handshake")
        Admin::Service::Commands.known?("sessions.search").should be_true
        Admin::Service::Commands.auth_required?("sessions.search").should be_true

        appended = [] of String
        store.on_transcript_appended = ->(kind : String, _payload : Hash(String, JSON::Any)) { appended << kind }
        tables = %w[transcripts search sessions memos ledger]
        before = tables.map { |table| M115Acc.table_count(store, table) }
        before_cursor = store.memo_get("transcript_search_cursor")
        payload = M115Acc.search_via_ipc(ipc, {"query" => JSON::Any.new("nebula")})
        payload["matches"].as_a.size.should eq(1)
        response = M115Acc.http_get(http, "/api/v1/sessions.search", {"query" => "nebula"})
        response.status_code.should eq(200)
        tables.map { |table| M115Acc.table_count(store, table) }.should eq(before)
        store.memo_get("transcript_search_cursor").should eq(before_cursor)
        appended.should be_empty
      end
    end

    it "E13 摘录：首个命中短语 300 字符窗口、截断省略号、短正文不截断；来源标记与 session.read 同形" do
      M115Acc.with_store("e13-tool") do |store|
        key = "agent:main:acc1:email:excerpt"
        source = Platform::Bus::MessageSource.new("email", "acc1", "peer", subject: "Re: x")
        mid = M115Acc.append(store, key, "user", ("前" * 200) + "关键字命中" + ("后" * 400), source)
        head = M115Acc.append(store, key, "user", "开头命中" + ("x" * 500))
        tail = M115Acc.append(store, key, "user", ("x" * 500) + "结尾命中")
        fallback = M115Acc.append(store, key, "user", ("x" * 50) + "北 京" + ("y" * 500))
        M115Acc.index_all(store)
        tool = Tools::SessionSearchTool.new
        ctx = M115Acc.ctx(store, key)

        mid_result = tool.run(M115Acc.args("关键字"), ctx)
        mid_result.ok?.should be_true
        mid_excerpt = M115Acc.unwrap(mid_result.output.match(/\A##{mid.id} \S+ \[user\] \[source [^\]]+\]: (.*)\z/))[1]
        mid_excerpt.should contain("关键字命中")
        mid_excerpt.should start_with("…")
        mid_excerpt.should end_with("…")
        mid_excerpt.size.should eq(300)
        Agents::TranscriptMessages.label(mid).should end_with(source.tag)
        mid_result.output.should contain(source.tag)

        head_excerpt = M115Acc.unwrap(tool.run(M115Acc.args("开头"), ctx).output.match(/\A##{head.id} \S+ \[user\]: (.*)\z/))[1]
        head_excerpt.should start_with("开头命中")
        head_excerpt.should end_with("…")
        head_excerpt.size.should be <= 300
        tail_excerpt = M115Acc.unwrap(tool.run(M115Acc.args("结尾"), ctx).output.match(/\A##{tail.id} \S+ \[user\]: (.*)\z/))[1]
        tail_excerpt.should start_with("…")
        tail_excerpt.should end_with("结尾命中")
        tail_excerpt.size.should be <= 300
        fallback_excerpt = M115Acc.unwrap(tool.run(M115Acc.args("北京"), ctx).output.match(/\A##{fallback.id} \S+ \[user\]: (.*)\z/))[1]
        fallback_excerpt.should start_with("x" * 50 + "北 京")
        fallback_excerpt.should end_with("…")
        fallback_excerpt.size.should eq(300)
      end

      M115Acc.with_dual do |ipc, _http, store, _dir|
        key = "agent:main:acc:email:excerpt"
        M115Acc.seed_session(store, key, "main", "user", "active")
        centered = M115Acc.append(store, key, "user", "A" * 500 + " kwalign " + "B" * 500)
        short = M115Acc.append(store, key, "user", "shortterm only")
        cjk = M115Acc.append(store, key, "user", "前" * 200 + "北京开会" + "后" * 200)
        M115Acc.index_all(store)
        centered_excerpt = M115Acc.match_for(
          M115Acc.search_via_ipc(ipc, {"query" => JSON::Any.new("kwalign")}), centered.id)["excerpt"].as_s
        centered_excerpt.size.should eq(300)
        centered_excerpt.starts_with?("…").should be_true
        centered_excerpt.ends_with?("…").should be_true
        centered_excerpt.index("kwalign").should eq(150)
        short_excerpt = M115Acc.match_for(
          M115Acc.search_via_ipc(ipc, {"query" => JSON::Any.new("shortterm")}), short.id)["excerpt"].as_s
        short_excerpt.should eq("shortterm only")
        cjk_excerpt = M115Acc.match_for(
          M115Acc.search_via_ipc(ipc, {"query" => JSON::Any.new("北京开会")}), cjk.id)["excerpt"].as_s
        cjk_excerpt.size.should eq(300)
        cjk_excerpt.includes?("北京开会").should be_true
        cjk_excerpt.starts_with?("…").should be_true
        cjk_excerpt.ends_with?("…").should be_true
      end
    end

    it "E14 生命周期：config.reload 复用运行中实例且单 fiber（generation 不变），shutdown 停止" do
      idx_ref = nil.as(Sessions::Search::TranscriptIndexer?)
      M115Acc.with_gateway("e14", reloadable: true) do |gateway, _dir|
        idx = M115Acc.unwrap(gateway.transcript_indexer)
        idx_ref = idx
        idx.running?.should be_false
        gateway.run
        idx.running?.should be_true
        idx.generation.should eq(1)
        key = "agent:main:acc:internal:tui:local"
        gateway.store.append_transcript(key, "user", "reload alpha 北京")
        M115Acc.wait_until(5.seconds) do
          !M115Acc.search_ids(gateway.store, "北京", session_key: key).empty?
        end.should be_true

        reload = gateway.trigger_reload
        reload["accepted"].as_bool.should be_true
        gateway.transcript_indexer.should be(idx)
        idx.running?.should be_true
        idx.generation.should eq(1)

        row = gateway.store.append_transcript(key, "agent", "reload beta")
        M115Acc.wait_until(5.seconds) do
          !M115Acc.search_ids(gateway.store, "beta", session_key: key).empty?
        end.should be_true
        M115Acc.search_ids(gateway.store, "beta", session_key: key).should eq([row.id])
      end
      M115Acc.unwrap(idx_ref).running?.should be_false
    end

    it "对照组：session.read/topics/topic_read、memory.search、sessions.list/read 不回归" do
      M115Acc.with_store("controls") do |store|
        key = "agent:main:acc1:email:peer"
        source = Platform::Bus::MessageSource.new("email", "acc1", "peer", subject: "Re: control")
        M115Acc.append(store, key, "user", "control transcript alpha", source)
        M115Acc.append(store, key, "agent", "control transcript beta")
        store.index_memory("memory", "MEMORY.md", "control memory concise")
        M115Acc.index_all(store)
        ctx = M115Acc.ctx(store, key)

        read = Tools::SessionReadTool.new.run(JSON.parse("{}"), ctx)
        read.ok?.should be_true
        read.output.should contain("control transcript alpha")
        read.output.should contain(source.tag)
        Tools::SessionReadTool.new.run(
          JSON.parse(%({"session_key": "agent:main:acc1:email:other"})), ctx).code.should eq("scope_denied")

        topics = Tools::SessionTopicsTool.new.run(JSON.parse("{}"), ctx)
        topics.ok?.should be_true
        topics.output.should eq("(no topic segments)")
        missing_seq = Tools::SessionTopicReadTool.new.run(JSON.parse("{}"), ctx)
        missing_seq.ok?.should be_false
        missing_seq.code.should eq("invalid_args")
        not_found = Tools::SessionTopicReadTool.new.run(JSON.parse(%({"seq": 1})), ctx)
        not_found.ok?.should be_false
        not_found.code.should eq("topic_not_found")

        # 造一个 sealed 话题段验证 topics/topic_read 正常路径
        M115Acc.seed_session(store, key, "main", "user", "active")
        open = M115Acc.unwrap(store.ensure_open_topic_segment(key))
        M115Acc.append(store, key, "user", "segment row one")
        M115Acc.append(store, key, "agent", "segment row two")
        store.seal_topic_segment(key, M115Acc.unwrap(store.last_transcript_id(key)),
          Platform::Store::TopicSegmentSummary.new("段1 摘要", 10, "主题1", false))
        topics2 = Tools::SessionTopicsTool.new.run(JSON.parse("{}"), ctx)
        topics2.ok?.should be_true
        topics2.output.should contain("#1 · 主题1")
        topics2.output.should contain("段1 摘要")
        topic_read = Tools::SessionTopicReadTool.new.run(JSON.parse(%({"seq": 1})), ctx)
        topic_read.ok?.should be_true
        topic_read.output.should contain("segment row one")
        topic_read.output.should contain("segment row two")
        open.should_not be_nil

        mem = Tools::MemorySearchTool.new.run(M115Acc.args("concise"), ctx)
        mem.ok?.should be_true
        mem.output.should eq("[memory] MEMORY.md: control memory concise")
        M115Acc.index_all(store)
        search = Tools::SessionSearchTool.new.run(M115Acc.args("control"), ctx)
        search.ok?.should be_true
        search.output.should contain("control transcript alpha")
      end

      M115Acc.with_dual do |ipc, _http, store, _dir|
        key = "agent:main:acc:email:list-control"
        M115Acc.seed_session(store, key, "main", "user", "active")
        row = M115Acc.append(store, key, "user", "list control transcript")
        list = M115Acc.ipc_request(ipc.port, M115Acc::TOKEN, "sessions.list", {} of String => JSON::Any)
        list["ok"].as_bool.should be_true
        sessions = list["payload"]["sessions"].as_a
        sessions.any? { |item| item.as_s == key }.should be_true
        read = M115Acc.ipc_request(ipc.port, M115Acc::TOKEN, "sessions.read",
          {"session_key" => JSON::Any.new(key)})
        read["ok"].as_bool.should be_true
        entries = read["payload"]["entries"].as_a.map { |raw| JSON.parse(raw.as_s) }
        entries.any? { |entry| entry["cursor"].as_i64 == row.id && entry["content"].as_s == "list control transcript" }
          .should be_true
      end
    end

    it "E16 文档同步：spec 06/09/13、agent-memory-layers 衔接、提案 §11、README 与 CHANGELOG" do
      root = Path[__DIR__, "..", ".."]
      spec06 = File.read(root / "docs/design/spec/06-session-memory.md")
      spec06.should contain("transcript-full-text-search.md")
      spec06.should contain("transcript_search_cursor")
      spec06.should contain("session.search")
      spec06.should contain("sessions.search")
      spec06.should contain("真值校验")
      spec09 = File.read(root / "docs/design/spec/09-admin-protocol.md")
      spec09.should contain("sessions.search")
      spec09.should contain("GET /api/v1/sessions.search")
      spec09.should contain("须 token")
      spec13 = File.read(root / "docs/design/spec/13-module-layout.md")
      %w[search_text.cr transcript_search_store.cr transcript_indexer.cr session_search_tool.cr transcript_search.cr].each do |file|
        spec13.should contain(file)
      end
      memory_layers = File.read(root / "docs/design/proposals/agent-memory-layers.md")
      memory_layers.should contain("M11.5")
      memory_layers.should contain("session.search")
      memory_layers.should contain("kind='session'")
      proposal = File.read(root / "docs/design/proposals/transcript-full-text-search.md")
      proposal.should contain("## 11.")
      proposal.should contain("M11.5-WP5 #975")
      readme = File.read(root / "docs/design/README.md")
      readme.should contain("transcript-full-text-search.md")
      readme.should contain("#975")
      changelog = File.read(root / "CHANGELOG.md")
      changelog.should contain("M11.5-WP5 #975")
      changelog.should contain("M11.5-WP3 #973")
      changelog.should contain("session.search")
      changelog.should contain("sessions.search")
    end
  end
end
