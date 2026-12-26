require "spec"
require "../../../src/platform/store/store"

# sessions.list 数据源（M6.7-WP2，契约 fork-join-lifecycle.md §4.2）：
# 验证 sessions 表过滤矩阵，以及「只有转录、从未 touch」的会话按 active/user
# 隐式补入（不丢失旧版 sessions.list 的覆盖面）。
module Sebas
  # 建临时库并铺一组覆盖各维度的会话
  def self.session_query_fixture : ::Sebas::Platform::Store::Store
    dir = Path[Dir.tempdir, "sebas-session-query-spec", Random::Secure.hex(6)]
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    rows = [
      # session_key, agent_id, kind, status, last_active_at
      {"s-active-user", "main", "user", "active", "2026-01-05T00:00:00Z"},
      {"s-dormant-user", "main", "user", "dormant", "2026-01-04T00:00:00Z"},
      {"s-active-fork", "main", "fork_child", "active", "2026-01-03T00:00:00Z"},
      {"s-dormant-fork", "main", "fork_child", "dormant", "2026-01-02T00:00:00Z"},
      {"s-archived-user", "main", "user", "archived", "2026-01-01T00:00:00Z"},
    ]
    rows.each do |(key, agent, kind, status, last_active)|
      store.db.exec(
        "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
        "VALUES (?, ?, ?, ?, ?, ?)",
        key, agent, kind, status, last_active, last_active)
    end
    store
  end

  describe "会话列表查询（sessions 表 + 转录隐式补入）" do
    it "缺省不限维度时返回全部（含 archived）" do
      store = session_query_fixture
      begin
        keys = store.session_query_rows.map(&.session_key)
        keys.should eq(%w[s-active-user s-dormant-user s-active-fork s-dormant-fork s-archived-user])
      ensure
        store.close
      end
    end

    it "status 包含集过滤" do
      store = session_query_fixture
      begin
        keys = store.session_query_rows(statuses: %w[active]).map(&.session_key)
        keys.should eq(%w[s-active-user s-active-fork])

        keys = store.session_query_rows(statuses: %w[active dormant]).map(&.session_key)
        keys.should eq(%w[s-active-user s-dormant-user s-active-fork s-dormant-fork])

        keys = store.session_query_rows(statuses: %w[archived]).map(&.session_key)
        keys.should eq(%w[s-archived-user])
      ensure
        store.close
      end
    end

    it "kind 组合：status=active,dormant 且排除 fork_child = 主区集合" do
      store = session_query_fixture
      begin
        keys = store.session_query_rows(statuses: %w[active dormant], excluded_kinds: %w[fork_child])
          .map(&.session_key)
        keys.should eq(%w[s-active-user s-dormant-user])
      ensure
        store.close
      end
    end

    it "kind 包含集：只取分身" do
      store = session_query_fixture
      begin
        keys = store.session_query_rows(kinds: %w[fork_child]).map(&.session_key)
        keys.should eq(%w[s-active-fork s-dormant-fork])
      ensure
        store.close
      end
    end

    it "status 排除集" do
      store = session_query_fixture
      begin
        keys = store.session_query_rows(excluded_statuses: %w[archived]).map(&.session_key)
        keys.should eq(%w[s-active-user s-dormant-user s-active-fork s-dormant-fork])
      ensure
        store.close
      end
    end

    it "只有转录的会话按 active/user 隐式补入，且参与排序" do
      store = session_query_fixture
      begin
        store.append_transcript("only-transcript", "user", "hi")
        keys = store.session_query_rows(statuses: %w[active dormant]).map(&.session_key)
        keys.should contain("only-transcript")

        # 显式排除 active 后隐式行不再出现（它被归类为 active）
        keys = store.session_query_rows(statuses: %w[dormant]).map(&.session_key)
        keys.should_not contain("only-transcript")

        # kind=!fork_child 时隐式行（user）仍在；kind=fork_child 时不在
        keys = store.session_query_rows(kinds: %w[fork_child]).map(&.session_key)
        keys.should_not contain("only-transcript")
      ensure
        store.close
      end
    end

    it "session_query_row 读取单会话元数据（含 archived_path）" do
      store = session_query_fixture
      begin
        store.db.exec("UPDATE sessions SET archived_path = ? WHERE session_key = ?",
          "/tmp/a.json", "s-archived-user")
        row = store.session_query_row("s-archived-user").should_not be_nil
        row.status.should eq("archived")
        row.archived_path.should eq("/tmp/a.json")
        row.kind.should eq("user")
        store.session_query_row("no-such-session").should be_nil
      ensure
        store.close
      end
    end

    it "fork_id：fork_child 行读出所属 fork，其余会话与隐式补入行为 null" do
      store = session_query_fixture
      begin
        store.db.exec("UPDATE sessions SET fork_id = ? WHERE session_key = ?", "fork:abc123", "s-active-fork")
        fork_row = store.session_query_row("s-active-fork").should_not be_nil
        fork_row.fork_id.should eq("fork:abc123")
        user_row = store.session_query_row("s-active-user").should_not be_nil
        user_row.fork_id.should be_nil

        # 只有转录的隐式行没有 sessions 行元数据，fork_id 恒 nil
        store.append_transcript("only-transcript", "user", "hi")
        implicit = store.session_query_rows.find! { |row| row.session_key == "only-transcript" }
        implicit.fork_id.should be_nil
      ensure
        store.close
      end
    end

    it "sealed_segment_count / last_sealed_at：无 sealed 段 0/null，有 sealed 段计数与 MAX" do
      store = session_query_fixture
      begin
        # s-active-user：2 条 sealed + 1 条 open（open 即使带 sealed_at 也不得计入）
        store.db.exec(
          "INSERT INTO session_topic_segments " \
          "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          "seg:sq:1", "s-active-user", 1, "sealed", 1_i64, 1_i64,
          "2026-01-05T00:00:00Z", "2026-01-05T01:00:00Z")
        store.db.exec(
          "INSERT INTO session_topic_segments " \
          "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          "seg:sq:2", "s-active-user", 2, "sealed", 2_i64, 2_i64,
          "2026-01-05T01:00:00Z", "2026-01-06T02:00:00Z")
        store.db.exec(
          "INSERT INTO session_topic_segments " \
          "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          "seg:sq:3", "s-active-user", 3, "open", 3_i64, 0_i64,
          "2026-01-06T02:00:00Z", "2026-01-09T00:00:00Z")
        # 另一会话只 1 条 sealed：聚合按 session_key 隔离
        store.db.exec(
          "INSERT INTO session_topic_segments " \
          "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          "seg:sq:4", "s-dormant-user", 1, "sealed", 1_i64, 1_i64,
          "2026-01-04T00:00:00Z", "2026-01-04T03:00:00Z")

        rows = store.session_query_rows
        active = rows.find! { |row| row.session_key == "s-active-user" }
        active.sealed_segment_count.should eq(2_i64)
        active.last_sealed_at.should eq("2026-01-06T02:00:00Z")

        dormant = rows.find! { |row| row.session_key == "s-dormant-user" }
        dormant.sealed_segment_count.should eq(1_i64)
        dormant.last_sealed_at.should eq("2026-01-04T03:00:00Z")

        # 无 sealed 段：显式 0/null；单行读取同口径
        no_sealed = rows.find! { |row| row.session_key == "s-active-fork" }
        no_sealed.sealed_segment_count.should eq(0_i64)
        no_sealed.last_sealed_at.should be_nil
        single = store.session_query_row("s-active-user").should_not be_nil
        single.sealed_segment_count.should eq(2_i64)
        single.last_sealed_at.should eq("2026-01-06T02:00:00Z")
        store.session_query_row("s-active-fork").try(&.last_sealed_at).should be_nil
      ensure
        store.close
      end
    end

    it "隐式 active 行与默认值补齐两列，fork_id 等既有字段不回归" do
      store = session_query_fixture
      begin
        store.append_transcript("only-transcript", "user", "hi")
        store.append_transcript("only-transcript-2", "user", "hi2")
        implicit = store.session_query_rows.find! { |row| row.session_key == "only-transcript" }
        implicit.sealed_segment_count.should eq(0_i64)
        implicit.last_sealed_at.should be_nil
        implicit.fork_id.should be_nil
        implicit.conversation_type.should eq("unknown")
        implicit.status.should eq("active")
        implicit.kind.should eq("user")

        # 所有 SessionQueryRow 构造路径默认值：旧 8 参调用得到 0/null，不丢列
        legacy = ::Sebas::Platform::Store::SessionQueryRow.new("k", "main", "user", "active", "2026-01-01T00:00:00Z", nil,
          nil, "unknown")
        legacy.sealed_segment_count.should eq(0_i64)
        legacy.last_sealed_at.should be_nil

        # fork_row 带 fork_id 且封口聚合不影响既有 fork 字段
        store.db.exec("UPDATE sessions SET fork_id = ? WHERE session_key = ?", "fork:abc123", "s-active-fork")
        store.db.exec(
          "INSERT INTO session_topic_segments " \
          "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
          "seg:sq:fork", "s-active-fork", 1, "sealed", 1_i64, 1_i64,
          "2026-01-03T00:00:00Z", "2026-01-03T04:00:00Z")
        fork_row = store.session_query_row("s-active-fork").should_not be_nil
        fork_row.fork_id.should eq("fork:abc123")
        fork_row.sealed_segment_count.should eq(1_i64)
        fork_row.last_sealed_at.should eq("2026-01-03T04:00:00Z")
      ensure
        store.close
      end
    end

    it "首版不新增 MAX(sealed_at) 覆盖索引，保留既有 topic 段索引" do
      store = session_query_fixture
      begin
        names = [] of String
        store.db.query("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'session_topic_segments'") do |result_set|
          result_set.each { names << result_set.read(String) }
        end
        names.should contain("idx_session_topic_segments_session_seq")
        names.should contain("idx_session_topic_segments_session_last")
        names.should contain("idx_session_topic_segments_open")
        names.any?(&.includes?("sealed_at")).should be_false
      ensure
        store.close
      end
    end

    it "sessions 表索引随 v9 迁移建立（status / kind）" do
      store = session_query_fixture
      begin
        names = [] of String
        store.db.query("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'sessions'") do |result_set|
          result_set.each { names << result_set.read(String) }
        end
        names.should contain("idx_sessions_status")
        names.should contain("idx_sessions_kind")
      ensure
        store.close
      end
    end
  end

  # #429（M7.3-WP1）：sessions 表成为唯一事实源后，agent_id 维度过滤、
  # 隐式补入行的键解析，以及「有转录无会话行」的 v14 回填。
  describe "会话迁移与键解析（#429）" do
    it "agent_id 包含集与排除集过滤 sessions 行" do
      store = session_query_fixture
      begin
        store.session_query_rows(agent_ids: %w[main]).map(&.session_key).size.should eq(5)
        store.session_query_rows(agent_ids: %w[ghost]).should be_empty
        store.session_query_rows(excluded_agent_ids: %w[main]).should be_empty
      ensure
        store.close
      end
    end

    it "隐式补入行的 agent_id/kind 由会话键解析（subagent / collaboration / unknown）" do
      store = session_query_fixture
      begin
        store.append_transcript("agent:worker:mail:subagent:sub1", "user", "hi")
        store.append_transcript("agent:worker:internal:collaboration:main", "user", "hi")
        store.append_transcript("legacy-no-agent-prefix", "user", "hi")

        agent_keys = store.session_query_rows(agent_ids: %w[worker]).map(&.session_key)
        agent_keys.should contain("agent:worker:mail:subagent:sub1")
        agent_keys.should contain("agent:worker:internal:collaboration:main")
        agent_keys.should_not contain("legacy-no-agent-prefix")

        store.session_query_rows(kinds: %w[subagent]).map(&.session_key)
          .should eq(["agent:worker:mail:subagent:sub1"])
        store.session_query_rows(kinds: %w[collaboration]).map(&.session_key)
          .should eq(["agent:worker:internal:collaboration:main"])
        store.session_query_rows(agent_ids: %w[unknown]).map(&.session_key)
          .should contain("legacy-no-agent-prefix")
      ensure
        store.close
      end
    end

    it "backfill_session_rows 回填缺失会话行、unknown 占位并幂等" do
      store = session_query_fixture
      begin
        store.append_transcript("agent:worker:mail:subagent:sub1", "user", "hi")
        store.append_transcript("no-prefix-key", "user", "hi")

        first = store.backfill_session_rows
        first.inserted.should eq(2)
        first.unparsable.should eq(1)

        backfilled = store.session_query_row("agent:worker:mail:subagent:sub1").should_not be_nil
        backfilled.agent_id.should eq("worker")
        backfilled.kind.should eq("subagent")
        legacy = store.session_query_row("no-prefix-key") || raise "missing legacy row"
        legacy.agent_id.should eq("unknown")

        store.backfill_session_rows.inserted.should eq(0)
      ensure
        store.close
      end
    end

    it "v14 迁移建立 idx_sessions_agent" do
      store = session_query_fixture
      begin
        names = [] of String
        store.db.query("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'sessions'") do |result_set|
          result_set.each { names << result_set.read(String) }
        end
        names.should contain("idx_sessions_agent")
      ensure
        store.close
      end
    end
  end
end
