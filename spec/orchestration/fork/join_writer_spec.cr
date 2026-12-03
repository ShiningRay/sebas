require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/store/expectations_store"
require "../../../src/orchestration/fork/expectations"
require "../../../src/orchestration/fork/join_writer"

def jw_env
  dir = Path[Dir.tempdir, "sebas-joinwriter-spec", "#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  writer = ::Sebas::Orchestration::Fork::JoinWriter.new(store)
  ex = ::Sebas::Orchestration::Fork::Expectations.new(store)
  {store, writer, ex}
end

def seed_fork(store, ex, fork_id : String, mode : String, n : Int32, parent_session : String) : Array(String)
  store.create_task("parent-1", "fork_parent") unless store.task_status?("parent-1")
  members = [] of String
  n.times do |i|
    task_id = "#{fork_id}:#{i + 1}"
    store.create_task(task_id, "fork_child", parent_id: "parent-1", owner_task_id: "parent-1")
    members << task_id
  end
  ex.create(fork_id, "parent-1", parent_session, mode, members, Time.utc + 1.hour)
  members
end

# #410：成员会话键反推（与 JoinWriter#member_session_key 同构，父 agent 段取
# 父会话键第二段——seed_fork 的父会话恒为 agent:main:...）。
def jw_member_session(fork_id : String, index : Int32) : String
  ::Sebas::Agents.session_key("main", "internal", "fork", "#{fork_id}:#{index}")
end

def jw_session_status(store, session_key : String) : String?
  store.db.query_one?("SELECT status FROM sessions WHERE session_key = ?", session_key, as: String)
end

def jw_fork_rows(store, fork_id : String) : Int64
  store.db.scalar("SELECT COUNT(*) FROM sessions WHERE fork_id = ? AND kind = 'fork_child'", fork_id).as(Int64)
end

module Sebas
  describe "JoinWriter 分层回写（M4.1-WP4）" do
    it "正常完成：L1 回写父会话可见（system 行含 join.report JSON），成员引用齐全" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:alice@example.com"
      members = seed_fork(store, ex, "fork:aa111111", "allSettled", 2, parent_session)
      members.each do |task_id|
        i = task_id.split(":").last
        sk = ::Sebas::Agents.session_key("main", "internal", "fork", "fork:aa111111:#{i}")
        store.append_transcript(sk, "user", "task #{i}")
        store.append_transcript(sk, "agent", "conclusion #{i}")
        store.complete_task(task_id, "conclusion #{i}")
      end
      ex.judge("fork:aa111111")
      writer.write("fork:aa111111").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)

      rows = store.transcripts(parent_session)
      report_row = rows.last
      report_row.role.should eq("system")
      data = JSON.parse(report_row.content)
      data["type"].as_s.should eq("join.report")
      data["outcome"].as_s.should eq("settled")
      data["members"].as_a.size.should eq(2)
      data["members"][0]["session"].as_s.should contain("internal:fork")
      data["members"][0]["lines"].as_i.should eq(2)
      store.close
    end

    it "超时 expired：partial 由 members[].state 承载（未终态成员标 running）" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:bob@example.com"
      seed_fork(store, ex, "fork:bb222222", "all", 2, parent_session)
      store.complete_task("fork:bb222222:1")
      row = store.expectation("fork:bb222222")
      store.transition_expectation(row.id, "open", "expired",
        settled_count: 1, result: "deadline exceeded")
      writer.write("fork:bb222222")

      rows = store.transcripts(parent_session)
      data = JSON.parse(rows.last.content)
      data["outcome"].as_s.should eq("expired")
      data["members"][1]["state"].as_s.should eq("running")
      store.close
    end

    it "非终态拒绝：open 行 write 返回 NonTerminal，不落 memo" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:dave@example.com"
      seed_fork(store, ex, "fork:dd444444", "all", 2, parent_session)
      writer.write("fork:dd444444").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::NonTerminal)
      writer.written?("fork:dd444444").should be_false # memo 未被占住
      store.close
    end

    it "any 模式：选定成功结论进 L1；all 失败 outcome=failed" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:erin@example.com"
      members = seed_fork(store, ex, "fork:ee555555", "any", 2, parent_session)
      members.each_with_index do |task_id, i|
        sk = ::Sebas::Agents.session_key("main", "internal", "fork", "fork:ee555555:#{i + 1}")
        store.append_transcript(sk, "user", "t")
        store.append_transcript(sk, "agent", "conclusion of member #{i + 1}")
        store.complete_task(task_id, "conclusion of member #{i + 1}")
      end
      ex.judge("fork:ee555555")
      writer.write("fork:ee555555")
      data = JSON.parse(store.transcripts(parent_session).last.content)
      # any 只合并选定的先成功者（同秒并列按 members 遍历序取首个——确定性规则）；
      # 两成员 updated_at 同秒 → 选 member 1（声明序首）
      conclusions = data["members"].as_a.compact_map(&.["conclusion"]?.try(&.as_s))
      conclusions.size.should eq(1)
      conclusions.first.should eq("conclusion of member 1")
      store.close

      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:frank@example.com"
      seed_fork(store, ex, "fork:ff666666", "all", 2, parent_session)
      store.fail_task("fork:ff666666:1")
      store.fail_task("fork:ff666666:2")
      ex.judge("fork:ff666666")
      writer.write("fork:ff666666")
      row = store.expectation("fork:ff666666")
      row.status.should eq("settled") # 先看状态机落位
      row.result.should eq("failed")  # 再看 result 载荷
      data = JSON.parse(store.transcripts(parent_session).last.content)
      data["outcome"].as_s.should eq("failed") # all 失败映射
      store.close
    end

    it "重放不重复回写（memo 幂等）：第二次 write 返回 Duplicate，行数不变" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:carol@example.com"
      seed_fork(store, ex, "fork:cc333333", "allSettled", 1, parent_session)
      store.complete_task("fork:cc333333:1", "done")
      ex.judge("fork:cc333333")

      writer.write("fork:cc333333").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      count_after_first = store.transcripts(parent_session).size
      writer.write("fork:cc333333").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Duplicate)
      store.transcripts(parent_session).size.should eq(count_after_first)
      writer.written?("fork:cc333333").should be_true
      store.close
    end

    # ---- #410（M6.7-WP1）：Join 事务提交即归档分身会话 ----

    it "归档三种存储终态（#410）：settled / settled+failed / expired / cancelled 全覆盖" do
      # settled（allSettled 全成功）
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:g@example.com"
      seed_fork(store, ex, "fork:a0000001", "allSettled", 2, parent_session)
      store.complete_task("fork:a0000001:1")
      store.complete_task("fork:a0000001:2")
      ex.judge("fork:a0000001")
      writer.write("fork:a0000001").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      (1..2).each do |i|
        jw_session_status(store, jw_member_session("fork:a0000001", i)).should eq("archived")
      end
      # 补行路径：本例没有 lifecycle.touch，成员会话行由归档事务补建
      jw_fork_rows(store, "fork:a0000001").should eq(2_i64)
      store.close

      # settled + result=failed（all 模式成员失败仍归档：分身使命已结束）
      store, writer, ex = jw_env
      seed_fork(store, ex, "fork:a0000002", "all", 1, "agent:main:test-acc:email:h@example.com")
      store.fail_task("fork:a0000002:1", "boom")
      ex.judge("fork:a0000002")
      store.expectation("fork:a0000002").result.should eq("failed")
      writer.write("fork:a0000002")
      jw_session_status(store, jw_member_session("fork:a0000002", 1)).should eq("archived")
      store.close

      # expired（deadline 到期，未终态成员标 partial）
      store, writer, ex = jw_env
      seed_fork(store, ex, "fork:a0000003", "all", 2, "agent:main:test-acc:email:i@example.com")
      store.complete_task("fork:a0000003:1")
      row = store.expectation("fork:a0000003")
      store.transition_expectation(row.id, "open", "expired", settled_count: 1, result: "deadline exceeded")
      writer.write("fork:a0000003")
      (1..2).each do |i|
        jw_session_status(store, jw_member_session("fork:a0000003", i)).should eq("archived")
      end
      store.close

      # cancelled（父会话显式取消：取消即终点）
      store, writer, ex = jw_env
      seed_fork(store, ex, "fork:a0000004", "all", 1, "agent:main:test-acc:email:j@example.com")
      row = store.expectation("fork:a0000004")
      store.transition_expectation(row.id, "open", "cancelled", result: "parent abort")
      writer.write("fork:a0000004")
      jw_session_status(store, jw_member_session("fork:a0000004", 1)).should eq("archived")
      store.close
    end

    it "归档覆盖既有会话行（#410）：touch 建过的 active 行被同一条 UPDATE 收口，created_at 保留" do
      store, writer, ex = jw_env
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, Dir.tempdir)
      parent_session = "agent:main:test-acc:email:k@example.com"
      seed_fork(store, ex, "fork:b0000001", "allSettled", 1, parent_session)
      member_key = jw_member_session("fork:b0000001", 1)
      lifecycle.touch(member_key, "main", "fork_child", "fork:b0000001")
      jw_session_status(store, member_key).should eq("active")
      created_at = store.db.query_one("SELECT created_at FROM sessions WHERE session_key = ?", member_key, as: String)

      store.complete_task("fork:b0000001:1")
      ex.judge("fork:b0000001")
      writer.write("fork:b0000001")

      jw_session_status(store, member_key).should eq("archived")
      store.db.query_one("SELECT created_at FROM sessions WHERE session_key = ?", member_key,
        as: String).should eq(created_at)
      jw_fork_rows(store, "fork:b0000001").should eq(1_i64) # 补行不重复插
      store.close
    end

    it "幂等重入（#410）：第二次 write 返回 Duplicate，报告行与会话行都不再变化" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:l@example.com"
      seed_fork(store, ex, "fork:c0000001", "allSettled", 2, parent_session)
      store.complete_task("fork:c0000001:1")
      store.complete_task("fork:c0000001:2")
      ex.judge("fork:c0000001")
      writer.write("fork:c0000001").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      report_count = store.transcripts(parent_session).size
      rows_before = jw_fork_rows(store, "fork:c0000001")

      writer.write("fork:c0000001").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Duplicate)
      store.transcripts(parent_session).size.should eq(report_count)
      jw_fork_rows(store, "fork:c0000001").should eq(rows_before)
      store.close
    end

    it "事务原子性（#410）：归档语句失败时 join.report 行与 memo 同时回滚，重试可成功" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:m@example.com"
      seed_fork(store, ex, "fork:d0000001", "allSettled", 1, parent_session)
      store.complete_task("fork:d0000001:1")
      ex.judge("fork:d0000001")

      # 注入失败：成员会话行的 INSERT 触发 ABORT——事务内三条写入必须整体回滚
      store.db.exec(<<-SQL)
        CREATE TRIGGER inject_fork_archive_failure BEFORE INSERT ON sessions
        WHEN NEW.kind = 'fork_child'
        BEGIN
          SELECT RAISE(ABORT, 'injected: fork archive failed');
        END
        SQL

      expect_raises(::Exception, /injected: fork archive failed/) do
        writer.write("fork:d0000001")
      end
      store.transcripts(parent_session).should be_empty # join.report 未落地
      writer.written?("fork:d0000001").should be_false  # memo 未占住
      jw_fork_rows(store, "fork:d0000001").should eq(0_i64)

      store.db.exec("DROP TRIGGER inject_fork_archive_failure")
      writer.write("fork:d0000001").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      jw_session_status(store, jw_member_session("fork:d0000001", 1)).should eq("archived")
      store.close
    end

    # ---- event.session.archived（M6.7-WP3，#412；契约 fork-join-lifecycle §6.1）----

    it "join 事务提交后逐成员发事件：字段派生自行，archived_path=null、reason=joined" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:ivy@example.com"
      members = seed_fork(store, ex, "fork:c0000001", "allSettled", 2, parent_session)
      members.each do |task_id|
        i = task_id.split(":").last
        sk = jw_member_session("fork:c0000001", i.to_i)
        store.append_transcript(sk, "user", "task #{i}")
        store.append_transcript(sk, "agent", "conclusion #{i}")
        store.complete_task(task_id, "conclusion #{i}")
      end
      ex.judge("fork:c0000001")

      events = [] of Hash(String, JSON::Any)
      writer.on_archive = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
      writer.write("fork:c0000001").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      events.size.should eq(2)
      events.each_with_index do |payload, idx|
        payload["session_key"].as_s.should eq(jw_member_session("fork:c0000001", idx + 1))
        payload["kind"].as_s.should eq("fork_child")
        payload["fork_id"].as_s.should eq("fork:c0000001")
        payload["archived_path"].as_s?.should be_nil
        payload["reason"].as_s.should eq("joined")
      end
      store.close
    end

    it "Duplicate 幂等路径不发事件（重复回写零事件副作用）" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:jack@example.com"
      seed_fork(store, ex, "fork:c0000002", "allSettled", 1, parent_session)
      sk = jw_member_session("fork:c0000002", 1)
      store.append_transcript(sk, "user", "t")
      store.append_transcript(sk, "agent", "c")
      store.complete_task("fork:c0000002:1", "c")
      ex.judge("fork:c0000002")

      events = [] of Hash(String, JSON::Any)
      writer.on_archive = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
      writer.write("fork:c0000002").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      events.size.should eq(1)
      events.clear
      writer.write("fork:c0000002").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Duplicate)
      events.should be_empty
      store.close
    end

    it "sink 异常 observe 隔离：write 仍返回 Written（DB 事实不回滚）" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:kate@example.com"
      seed_fork(store, ex, "fork:c0000003", "allSettled", 1, parent_session)
      sk = jw_member_session("fork:c0000003", 1)
      store.append_transcript(sk, "user", "t")
      store.append_transcript(sk, "agent", "c")
      store.complete_task("fork:c0000003:1", "c")
      ex.judge("fork:c0000003")

      writer.on_archive = ->(_kind : String, _payload : Hash(String, JSON::Any)) { raise "sink boom" }
      writer.write("fork:c0000003").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      jw_session_status(store, sk).should eq("archived")
      store.close
    end

    it "发布在持锁路径外：sink 内做 store 读取不池死锁" do
      store, writer, ex = jw_env
      parent_session = "agent:main:test-acc:email:lem@example.com"
      seed_fork(store, ex, "fork:c0000004", "allSettled", 1, parent_session)
      sk = jw_member_session("fork:c0000004", 1)
      store.append_transcript(sk, "user", "t")
      store.append_transcript(sk, "agent", "c")
      store.complete_task("fork:c0000004:1", "c")
      ex.judge("fork:c0000004")

      probed = false
      writer.on_archive = ->(_kind : String, _payload : Hash(String, JSON::Any)) {
        # sink 与调用方同 fiber 同步执行；若发布被移入事务/持锁路径，
        # pool(1) 再 checkout 即死锁悬挂——探针读取本身就是口径断言
        store.memo_get("lock-probe")
        probed = true
      }
      writer.write("fork:c0000004").should eq(::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written)
      probed.should be_true
      store.close
    end
  end
end
