require "spec"
require "file_utils"
require "json"
require "../../../src/sessions/scheduling/registry"
require "../../../src/platform/store/store"

def inj_tmp_store
  dir = Path[Dir.tempdir, "sebas-inject-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def inj_snapshot(max_bytes : Int64 = 10_000_i64) : ::Sebas::Sessions::Scheduling::PolicySnapshot
  # debounce 模式：同桶输入聚合进同一批次（「共用同一批次」的观测口径）
  ::Sebas::Sessions::Scheduling::PolicySnapshot.new("debounce", 100_000_i64, 500_000_i64, 20_i64,
    max_bytes, true, "sender", 32_i64, 64_i64, 1_000_000_i64, false, 300_i64, 16_i64, 30_000_i64)
end

def inj_registry(store) : ::Sebas::Sessions::Scheduling::Registry
  registry = ::Sebas::Sessions::Scheduling::Registry.new(store)
  registry.dispatch_handler = ->(_key : String, _payload : String) { nil } # no-op：本卡不接线派发面
  registry
end

def inj_user_env(session_key : String, event_id : String, snapshot : ::Sebas::Sessions::Scheduling::PolicySnapshot) : ::Sebas::Sessions::Scheduling::InputEnvelope
  ::Sebas::Sessions::Scheduling::InputEnvelope.new(
    event_id, session_key, "email", "alice@example.com", 0, ::Time.utc.to_rfc3339, nil,
    %({"event_id": "#{event_id}", "channel_type": "email", "content": "hello"}), snapshot
  )
end

module Sebas
  describe "unified admission injection (M5.2-WP2)" do
    it "提醒注入与用户消息共用同一 admission 机制与字节预算（验收①）" do
      store = inj_tmp_store
      registry = inj_registry(store)
      session = "agent:main:test-acc:email:alice@example.com"
      snapshot = inj_snapshot

      # 用户消息先进批（渠道 source 走既有 admit）
      user_receipt = registry.admit(inj_user_env(session, "evt-user-1", snapshot))
      user_receipt.status.should eq("accepted")

      # 提醒注入：保留 source reminder，同一 admission（批次/预算/去重同体系）
      receipt = registry.inject_reminder(session, "evt-rem-1",
        %({"reminder_id": "rem:1", "why": "期限临近"}), snapshot, sender: "alice@example.com")
      receipt.status.should eq("accepted")
      receipt.batch_id.should_not be_nil # 落在真实批次行（非幽灵）
      store.session_input_session_key("evt-rem-1").should eq(session)
      store.db.query_one?("SELECT source FROM session_inputs WHERE event_id = 'evt-rem-1'", as: String)
        .should eq("reminder")

      # 同源聚合：第二条提醒（同 sender 同 source）聚合进同一批次（桶键含
      # source 是既有隔离设计——提醒不与用户消息混桶，机制同批同预算）
      second = registry.inject_reminder(session, "evt-rem-2",
        %({"reminder_id": "rem:2"}), snapshot, sender: "alice@example.com")
      second.status.should eq("accepted")
      second.batch_id.should eq(receipt.batch_id)

      # 字节预算同规则：单条超 max_bytes 的注入同样被容量守卫拒绝
      rejected = registry.inject_reminder(session, "evt-rem-3", "x" * 20_000, snapshot, sender: "alice@example.com")
      rejected.status.should eq("rejected")
      store.close
    end

    it "工作输入注入落 work source；重复 event_id 走同一去重（duplicate）" do
      store = inj_tmp_store
      registry = inj_registry(store)
      session = "agent:main:internal:work"
      snapshot = inj_snapshot

      registry.inject_work(session, "evt-work-1", %({"task": "compile"}), snapshot).status.should eq("accepted")
      store.db.query_one?("SELECT source FROM session_inputs WHERE event_id = 'evt-work-1'", as: String).should eq("work")

      dup = registry.inject_work(session, "evt-work-1", %({"task": "compile"}), snapshot)
      dup.status.should eq("duplicate")
      store.close
    end

    it "旁路冻结断言：非保留注入值冒充注入被拒并有审计（验收②）" do
      store = inj_tmp_store
      registry = inj_registry(store)
      session = "agent:main:test-acc:email:bob@example.com"
      snapshot = inj_snapshot

      expect_raises(::Sebas::Platform::Store::StoreError, "保留注入值") do
        registry.inject("email", session, "evt-fake-1", "payload", snapshot) # 渠道 source 冒充注入
      end
      store.ledger_replay("admission:#{session}").map(&.kind).should contain("admission.inject_rejected")
      store.close
    end

    it "审计差异：inject 留 admission.inject 条目，绕过入口的直写无该条目且被批次守卫拒绝" do
      store = inj_tmp_store
      registry = inj_registry(store)
      session = "agent:main:internal:work"
      snapshot = inj_snapshot

      registry.inject_work(session, "evt-audit-1", "p", snapshot)
      store.ledger_replay("admission:#{session}").map(&.kind).should contain("admission.inject")

      # 旁路直写（不经 Registry.inject）：伪 batch 直插存储原语——批次非
      # collecting 即抛 StoreError 拒绝（既有状态守卫 fail-closed）
      sealed_batch = ::Sebas::Sessions::Scheduling::Batch.new(
        batch_id: "bypass-1", session_key: session, status: ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
        policy_snapshot: snapshot, first_seq: 1_i64, last_seq: 1_i64,
        created_at: ::Time.utc.to_rfc3339, sealed_at: ::Time.utc.to_rfc3339, seal_reason: "bytes"
      )
      store.create_session_batch(sealed_batch)
      bypass_env = ::Sebas::Sessions::Scheduling::InputEnvelope.new(
        "evt-bypass-1", session, "reminder", "sebas", 1, ::Time.utc.to_rfc3339, nil, "p", snapshot
      )
      expect_raises(::Sebas::Platform::Store::StoreError, "sealed, not collecting") do
        store.admit_session_input(bypass_env, sealed_batch, 0)
      end
      # 审计差异：旁路直写不产生 admission.inject 条目（条目数不变）
      store.ledger_replay("admission:#{session}").map(&.kind).should contain("admission.inject")
      store.ledger_replay("admission:#{session}").map(&.kind).should_not contain("admission.inject_rejected")
      store.close
    end

    it "保留值文法：injectable_source? 与 reserved_source? 判定（含渠道值不属保留集）" do
      ::Sebas::Sessions::Scheduling.injectable_source?("reminder").should be_true
      ::Sebas::Sessions::Scheduling.injectable_source?("work").should be_true
      ::Sebas::Sessions::Scheduling.injectable_source?("email").should be_false
      ::Sebas::Sessions::Scheduling.reserved_source?("webhook").should be_true
      ::Sebas::Sessions::Scheduling.reserved_source?("email").should be_false
    end
  end
end
