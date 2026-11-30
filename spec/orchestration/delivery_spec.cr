require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/delivery"
require "../../src/channels/base"
require "../../src/platform/store/store"

DLV_NOW = ::Time.utc(2026, 12, 2, 10, 0, 0)

# 假 adapter（卡面「假 adapter 注入」口径）：脚本化 SendResult，可抛异常
class DlvFakeAdapter < ::Sebas::Channels::ChannelAdapter
  @behavior : Symbol = :ok
  @sent : Array(Tuple(String, String, String)) = [] of Tuple(String, String, String)

  def initialize(@channel_type : String = "email", @account_id : String = "fake-acc")
  end

  setter behavior

  property? start_called : Bool = false

  def start : Nil
    @start_called = true
  end

  def stop : Nil
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    case @behavior
    when :ok
      @sent << {peer, content, idempotency_key.to_s}
      ::Sebas::Channels::SendResult.success("mid-#{idempotency_key.to_s.split(":").last}")
    when :error
      ::Sebas::Channels::SendResult.error("channel send failed")
    else # :crash
      raise "channel crashed mid-send"
    end
  end

  def sent_calls : Int32
    @sent.size
  end
end

def dlv_setup(budget : Int32 = 1) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-delivery-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  now = DLV_NOW.to_rfc3339
  store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
    id: "c-dlv", outcome: "完成准备", source: "用户原话", owner: "user", state: "active",
    due_at: nil, prepare_window: nil, due_wall: nil, due_tz: nil,
    completion_condition: nil, followup_policy: nil, remind_policy: nil,
    plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
    next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: now, updated_at: now
  ))
  store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
    id: "rem-dlv", commitment_id: "c-dlv", why: "期限临近", escalate_budget: budget,
    due_at: nil, state: "pending", created_at: now
  ))
  store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
    id: "dlv-dlv", reminder_id: "rem-dlv", commitment_id: "c-dlv",
    trigger_reason: "time_due", plan_version: 1, channel: "email",
    state: "scheduled", supersedes: nil, sent_at: nil, created_at: now
  ))
  store
end

module Sebas
  describe "notification delivery (M5.2-WP3)" do
    it "七态迁移表：合法对判定与越权拒绝" do
      store = dlv_setup
      store.valid_delivery_transition?("scheduled", "sent").should be_true
      store.valid_delivery_transition?("scheduled", "unknown").should be_true
      store.valid_delivery_transition?("scheduled", "expired").should be_true
      store.valid_delivery_transition?("scheduled", "superseded").should be_true
      store.valid_delivery_transition?("sent", "actioned").should be_true
      store.valid_delivery_transition?("seen", "actioned").should be_true
      store.valid_delivery_transition?("scheduled", "seen").should be_false # 未发送无已读
      store.valid_delivery_transition?("actioned", "sent").should be_false  # 终态无出边
      store.valid_delivery_transition?("superseded", "sent").should be_false
      store.valid_delivery_transition?("sent", "sent").should be_false # 无自环
      expect_raises(::Sebas::Platform::Store::StoreError, "七态迁移表") do
        store.transition_delivery!("dlv-dlv", "scheduled", "seen")
      end
      store.close
    end

    it "发送成功：scheduled→sent 落 message_id 与 sent_at（卡面「落 message_id」）" do
      store = dlv_setup
      adapter = DlvFakeAdapter.new
      dispatcher = ::Sebas::Orchestration::Delivery::Dispatcher.new(store)
      outcome = dispatcher.dispatch("dlv-dlv", adapter, "alice@example.com", "期限提醒", "rem:1:v1", DLV_NOW)
      outcome.should eq(:sent)
      row = store.delivery("dlv-dlv")
      row.state.should eq("sent")
      row.message_id.should eq("mid-v1") # 假 adapter 以幂等键尾段为回执 id
      row.sent_at.should eq(DLV_NOW.to_rfc3339)
      adapter.sent_calls.should eq(1)
      store.close
    end

    it "渠道失败口径：无 adapter 标 unknown 不标 completed；结果不污染 Commitment" do
      store = dlv_setup
      dispatcher = ::Sebas::Orchestration::Delivery::Dispatcher.new(store)
      outcome = dispatcher.dispatch("dlv-dlv", nil, "alice@example.com", "提醒", "rem:1:v1", DLV_NOW)
      outcome.should eq(:unknown)
      store.delivery("dlv-dlv").state.should eq("unknown") # 无 adapter = 结果未知
      store.commitment("c-dlv").state.should eq("active")  # 不污染承诺状态
      store.close
    end

    it "发送错误：预算内保持 scheduled 可重试并递减预算；预算耗尽置 expired" do
      store = dlv_setup(budget: 2)
      adapter = DlvFakeAdapter.new
      adapter.behavior = :error
      dispatcher = ::Sebas::Orchestration::Delivery::Dispatcher.new(store)

      first = dispatcher.dispatch("dlv-dlv", adapter, "peer", "提醒", "rem:1:v1", DLV_NOW)
      first.should eq(:retry)
      store.delivery("dlv-dlv").state.should eq("scheduled") # 保持可重试
      store.reminder?("rem-dlv").try(&.escalate_budget).should eq(1)

      second = dispatcher.dispatch("dlv-dlv", adapter, "peer", "提醒", "rem:1:v1", DLV_NOW)
      second.should eq(:retry)
      store.reminder?("rem-dlv").try(&.escalate_budget).should eq(0)

      third = dispatcher.dispatch("dlv-dlv", adapter, "peer", "提醒", "rem:1:v1", DLV_NOW)
      third.should eq(:expired)
      store.delivery("dlv-dlv").state.should eq("expired") # 预算耗尽 ≠ completed
      store.commitment("c-dlv").state.should eq("active")
      store.close
    end

    it "渠道异常：结果不确定置 unknown，不盲目重试（§6.4）" do
      store = dlv_setup(budget: 3)
      adapter = DlvFakeAdapter.new
      adapter.behavior = :crash
      dispatcher = ::Sebas::Orchestration::Delivery::Dispatcher.new(store)
      outcome = dispatcher.dispatch("dlv-dlv", adapter, "peer", "提醒", "rem:1:v1", DLV_NOW)
      outcome.should eq(:unknown)
      store.delivery("dlv-dlv").state.should eq("unknown")
      store.reminder?("rem-dlv").try(&.escalate_budget).should eq(3) # 异常不耗预算：结果未知不等于失败
      store.close
    end

    it "用户侧确认链：sent→seen→actioned；非法跳转被拒" do
      store = dlv_setup
      adapter = DlvFakeAdapter.new
      dispatcher = ::Sebas::Orchestration::Delivery::Dispatcher.new(store)
      dispatcher.dispatch("dlv-dlv", adapter, "peer", "提醒", "rem:1:v1", DLV_NOW).should eq(:sent)
      dispatcher.acknowledge("dlv-dlv", "sent", "seen", DLV_NOW)
      store.delivery("dlv-dlv").state.should eq("seen")
      dispatcher.acknowledge("dlv-dlv", "seen", "actioned", DLV_NOW)
      store.delivery("dlv-dlv").state.should eq("actioned")
      expect_raises(::Sebas::Platform::Store::StoreError) do
        dispatcher.acknowledge("dlv-dlv", "actioned", "sent", DLV_NOW) # 终态越权
      end
      store.close
    end
  end
end
