require "spec"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/sessions/lifecycle/lifecycle"

def lifecycle_env
  dir = Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  store.append_transcript("agent:main:acc:email:alice@example.com", "user", "hello")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store)
  {store, lifecycle, dir}
end

module Sebas
  describe "会话生命周期治理（M4.4-WP3，semantics §5 第 9 表）" do
    it "touch 登记会话（upsert：重复 touch 刷新 last_active_at 不重复行）" do
      store, lifecycle, _dir = lifecycle_env
      lifecycle.touch("agent:main:acc:email:alice@example.com", "main", "user")
      lifecycle.touch("agent:main:acc:email:alice@example.com", "main", "user")
      lifecycle.list.size.should eq(1)
      row = lifecycle.get("agent:main:acc:email:alice@example.com").should be_a(::Sebas::Sessions::Lifecycle::SessionRow)
      row = row.as(::Sebas::Sessions::Lifecycle::SessionRow)
      row.status.should eq("active")
      row.kind.should eq("user")
      store.close
    end

    it "休眠阈值：last_active_at 超阈值的 active 会话标 dormant" do
      store, lifecycle, _dir = lifecycle_env
      lifecycle.touch("agent:main:acc:email:old@example.com", "main", "user")
      store.db.exec(
        "UPDATE sessions SET last_active_at = ? WHERE session_key = ?",
        (::Time.utc - 30.days).to_rfc3339, "agent:main:acc:email:old@example.com"
      )
      lifecycle.touch("agent:main:acc:email:fresh@example.com", "main", "user")

      dormant = lifecycle.mark_dormant(older_than_days: 14)
      dormant.should eq(["agent:main:acc:email:old@example.com"])
      old_row = lifecycle.get("agent:main:acc:email:old@example.com")
      old_row = old_row.as(::Sebas::Sessions::Lifecycle::SessionRow)
      old_row.status.should eq("dormant")
      fresh_row = lifecycle.get("agent:main:acc:email:fresh@example.com")
      fresh_row = fresh_row.as(::Sebas::Sessions::Lifecycle::SessionRow)
      fresh_row.status.should eq("active")
      lifecycle.mark_dormant(older_than_days: 14).should be_empty
    end

    it "归档可查不可写 + GC 人工确认导出并清理（不重复回收）" do
      store, lifecycle, dir = lifecycle_env
      key = "agent:main:acc:email:carol@example.com"
      store.append_transcript(key, "user", "to be archived")
      lifecycle.touch(key, "main", "user")

      lifecycle.archive(key).should be_true
      archived_row = lifecycle.get(key)
      archived_row = archived_row.as(::Sebas::Sessions::Lifecycle::SessionRow)
      archived_row.status.should eq("archived")
      lifecycle.archived?(key).should be_true

      archive_dir = dir / "archive"
      cleaned = lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true)
      cleaned.should eq(1)
      store.transcripts(key).should be_empty
      Dir.children(archive_dir).size.should eq(1)
      collected_row = lifecycle.get(key)
      collected_row = collected_row.as(::Sebas::Sessions::Lifecycle::SessionRow)
      collected_row.archived_path.should_not be_nil
      lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true).should eq(0)
      store.close
    end

    it "回收人工确认闸：archive_confirm=false 不清理" do
      store, lifecycle, dir = lifecycle_env
      key = "agent:main:acc:email:dave@example.com"
      store.append_transcript(key, "user", "keep me")
      lifecycle.touch(key, "main", "user")
      lifecycle.archive(key).should be_true

      cleaned = lifecycle.gc_archived((dir / "archive").to_s, archive_confirm: false)
      cleaned.should eq(0)
      store.transcripts(key).size.should eq(1) # 未清理
      store.close
    end

    it "mark_dormant 条件 UPDATE：查改间隙被 touch 刷新的会话不误标" do
      store, lifecycle, _dir = lifecycle_env
      key = "agent:main:acc:email:racy@example.com"
      store.append_transcript(key, "user", "racy touch")
      lifecycle.touch(key, "main", "user")
      store.db.exec(
        "UPDATE sessions SET last_active_at = ? WHERE session_key = ?",
        (::Time.utc - 30.days).to_rfc3339, key
      )

      # 查询出 stale 集、再 touch 刷新（模拟查改间隙竞态），条件 UPDATE 不再命中
      cutoff = (::Time.utc - 14.days).to_rfc3339
      stale = [] of String
      store.db.query(
        "SELECT session_key FROM sessions WHERE status = 'active' AND last_active_at < ?",
        cutoff) do |result_set|
        while result_set.move_next
          stale << result_set.read(String)
        end
      end
      stale.should eq([key])
      lifecycle.touch(key, "main", "user") # 竞态点

      affected = store.db.exec(
        "UPDATE sessions SET status = 'dormant' WHERE session_key = ? AND status = 'active' AND last_active_at < ?",
        key, cutoff).rows_affected
      affected.should eq(0)
      row = lifecycle.get(key).as(::Sebas::Sessions::Lifecycle::SessionRow)
      row.status.should eq("active")
      store.close
    end

    it "gc 目录限定：base_dir 注入后越界目录拒收（不写盘），界内正常" do
      store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4), "sebas.db"])
      data_dir = Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(data_dir)
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, data_dir)
      key = "agent:main:acc:email:erin@example.com"
      store.append_transcript(key, "user", "gc guard")
      lifecycle.touch(key, "main", "user")
      lifecycle.archive(key).should be_true

      outside = Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4)]
      lifecycle.gc_archived((outside / "evil").to_s, archive_confirm: true).should eq(0)
      Dir.exists?(outside / "evil").should be_false # 越界不写盘

      lifecycle.gc_archived((data_dir / "archive").to_s, archive_confirm: true).should eq(1)
      Dir.children(data_dir / "archive").size.should eq(1)
      store.close
    end

    {% if flag?(:windows) %}
      pending "gc symlink 复核（Windows symlink 需特权，跳过）"
    {% else %}
      it "gc 目录限定：界内 symlink 指向界外时 realpath 复核拒收（CWE-59）" do
        store = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4), "sebas.db"])
        data_dir = Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4)]
        FileUtils.mkdir_p(data_dir)
        outside = Path[Dir.tempdir, "sebas-lifecycle-spec", Random::Secure.hex(4)]
        FileUtils.mkdir_p(outside)
        link = data_dir / "archive"
        File.symlink(outside, link) # 界内 symlink 指向界外

        lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, data_dir)
        key = "agent:main:acc:email:symlink@example.com"
        store.append_transcript(key, "user", "no leak")
        lifecycle.touch(key, "main", "user")
        lifecycle.archive(key).should be_true

        lifecycle.gc_archived("archive", archive_confirm: true).should eq(0)
        Dir.children(outside).should be_empty # 界外零写入
        store.close
      end
    {% end %}

    # ---- event.session.archived（M6.7-WP3，#412；契约 fork-join-lifecycle §6.1）----

    it "archive 出口发事件：默认 reason=manual，字段派生自 sessions 行，archived_path=null" do
      store, lifecycle, _dir = lifecycle_env
      key = "agent:main:acc:email:frank@example.com"
      store.append_transcript(key, "user", "archived by hand")
      lifecycle.touch(key, "main", "user")

      events = [] of Hash(String, JSON::Any)
      lifecycle.on_archive = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
      lifecycle.archive(key).should be_true
      events.size.should eq(1)
      events[0]["session_key"].as_s.should eq(key)
      events[0]["kind"].as_s.should eq("user")
      events[0]["fork_id"].as_s?.should be_nil
      events[0]["archived_path"].as_s?.should be_nil
      events[0]["reason"].as_s.should eq("manual")
      store.close
    end

    it "fork_child 归档：fork_id 派生自行；显式 reason=dormant_expired 透传" do
      store, lifecycle, _dir = lifecycle_env
      key = "agent:main:acc:internal:fork:ff111111:1"
      lifecycle.touch(key, "main", "fork_child", fork_id: "fork:ff111111")

      events = [] of Hash(String, JSON::Any)
      lifecycle.on_archive = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
      lifecycle.archive(key, "dormant_expired").should be_true
      events[0]["kind"].as_s.should eq("fork_child")
      events[0]["fork_id"].as_s.should eq("fork:ff111111")
      events[0]["reason"].as_s.should eq("dormant_expired")
      store.close
    end

    it "已归档 no-op 不重复发事件；GC 后二次事件带 archived_path，reason 回读 memo" do
      store, lifecycle, dir = lifecycle_env
      key = "agent:main:acc:internal:fork:ff222222:1"
      store.append_transcript(key, "user", "gc second event")
      lifecycle.touch(key, "main", "fork_child", fork_id: "fork:ff222222")

      events = [] of Hash(String, JSON::Any)
      lifecycle.on_archive = ->(_kind : String, payload : Hash(String, JSON::Any)) { events << payload }
      lifecycle.archive(key, "dormant_expired").should be_true
      lifecycle.archive(key).should be_false # 已归档 no-op，不再发
      events.size.should eq(1)

      archive_dir = dir / "archive"
      lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true).should eq(1)
      events.size.should eq(2)
      events[1]["session_key"].as_s.should eq(key)
      events[1]["archived_path"].as_s.should_not be_nil
      events[1]["reason"].as_s.should eq("dormant_expired") # memo 回读
      lifecycle.gc_archived(archive_dir.to_s, archive_confirm: true).should eq(0)
      events.size.should eq(2) # 已回收行跳过，不重复发
      store.close
    end

    it "sink 异常 observe 隔离：归档结果不被覆盖" do
      store, lifecycle, _dir = lifecycle_env
      key = "agent:main:acc:email:gina@example.com"
      lifecycle.touch(key, "main", "user")
      lifecycle.on_archive = ->(_kind : String, _payload : Hash(String, JSON::Any)) { raise "sink boom" }
      lifecycle.archive(key).should be_true
      lifecycle.archived?(key).should be_true
      store.close
    end

    it "发布在持锁路径外：sink 内做 store 读取不池死锁" do
      store, lifecycle, _dir = lifecycle_env
      key = "agent:main:acc:email:hank@example.com"
      lifecycle.touch(key, "main", "user")
      probed = false
      lifecycle.on_archive = ->(_kind : String, _payload : Hash(String, JSON::Any)) {
        # sink 与调用方同 fiber 同步执行；若发布被移入事务/持锁路径，
        # pool(1) 再 checkout 即死锁悬挂——探针读取本身就是口径断言
        store.memo_get("lock-probe")
        probed = true
      }
      lifecycle.archive(key).should be_true
      probed.should be_true
      store.close
    end
  end
end
