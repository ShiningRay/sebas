require "spec"
require "../../../src/platform/supervisor/supervisor"

# 假适配器：可控 health 序列 + 凭据指纹
class FakeSupervisedAdapter < ::Sebas::Channels::ChannelAdapter
  property health_status : String = "offline"
  getter started = Channel(Nil).new(4)
  getter stopped = Channel(Nil).new(4)
  @run_guard = Atomic(Bool).new(false)
  @start_count = Atomic(Int32).new(0)

  def start_count : Int32
    @start_count.get
  end

  def initialize(account_id : String, @fingerprint : String? = nil, channel_type : String = "email")
    super(channel_type, account_id)
  end

  def credential_fingerprint : String
    @fingerprint || account_id
  end

  def health : String
    @health_status
  end

  # start 自守卫（M10.2-WP2 #876 契约「适配器 start/stop 幂等」——与
  # email/telegram/slack/lark-ws/wecom-aibot 的 @running.swap 同口径）
  def start : Nil
    return if @run_guard.swap(true)
    @health_status = "online"
    @start_count.add(1)
    @started.send(nil)
  end

  def stop : Nil
    @health_status = "stopped"
    @stopped.send(nil)
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    ::Sebas::Channels::SendResult.success
  end
end

def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

module Sebas
  describe "account supervisor (M1-WP2)" do
    it "starts registered adapters and tracks health transitions" do
      bus = Platform::Bus::Bus.new(64)
      supervisor = Platform::Supervisor::Supervisor.new(bus)
      adapter = FakeSupervisedAdapter.new("acc-1")
      supervisor.register(adapter).should eq(:registered)

      supervisor.start_all
      wait_for { adapter.health_status == "online" }
      wait_for { supervisor.health_status("email", "acc-1") == "online" }.should be_true

      # 首次上线转换 → AccountEvent 上报（管理面可见）
      online_event = bus.receive?(5.seconds)
      online_event = online_event.should be_a(Platform::Bus::AccountEvent)
      online_event.kind.should eq("health.online")

      # 健康变化 → 第二条上报
      adapter.health_status = "backoff"
      event = bus.receive?(5.seconds)
      event = event.should be_a(Platform::Bus::AccountEvent)
      event.account_id.should eq("acc-1")
      event.kind.should eq("health.backoff")
      bus.close
      supervisor.stop_all
    end

    it "health 转换事件携带 previous_kind（首次未知 nil，后续为前一状态）" do
      bus = Platform::Bus::Bus.new(16)
      supervisor = Platform::Supervisor::Supervisor.new(bus)
      adapter = FakeSupervisedAdapter.new("acc-prev")
      supervisor.register(adapter)
      supervisor.start_all
      begin
        first = bus.receive?(5.seconds).should be_a(Platform::Bus::AccountEvent)
        first.kind.should eq("health.online")
        first.previous_kind.should be_nil

        adapter.health_status = "backoff"
        second = bus.receive?(5.seconds).should be_a(Platform::Bus::AccountEvent)
        second.kind.should eq("health.backoff")
        second.previous_kind.should eq("online")
      ensure
        supervisor.stop_all
        bus.close
      end
    end

    it "parks duplicate credentials instead of crashing (§5.1/§10.1)" do
      supervisor = Platform::Supervisor::Supervisor.new
      a = FakeSupervisedAdapter.new("acc-a", "fp-secret-1")
      b = FakeSupervisedAdapter.new("acc-b", "fp-secret-1") # 同渠道同凭据
      c = FakeSupervisedAdapter.new("acc-c", "fp-secret-2")
      supervisor.register(a).should eq(:registered)
      supervisor.register(b).should eq(:parked)
      supervisor.register(c).should eq(:registered)
      supervisor.parked?("email", "acc-b").should be_true
      supervisor.parked?("email", "acc-c").should be_false
      supervisor.adapters.map(&.account_id).sort!.should eq(["acc-a", "acc-c"]) # parked 不启动
    end

    it "isolates same-name accounts across channels (M8.8 前置 #844)" do
      supervisor = Platform::Supervisor::Supervisor.new
      email_main = FakeSupervisedAdapter.new("main", "fp-email")
      lark_main = FakeSupervisedAdapter.new("main", "fp-lark", "lark")
      supervisor.register(email_main).should eq(:registered)
      supervisor.register(lark_main).should eq(:registered)

      supervisor.start_all
      wait_for { supervisor.health_status("email", "main") == "online" }
      wait_for { supervisor.health_status("lark", "main") == "online" }

      # email 侧健康变化不串写 lark 侧同名账号
      email_main.health_status = "backoff"
      wait_for { supervisor.health_status("email", "main") == "backoff" }
      supervisor.health_status("lark", "main").should eq("online")

      # 移除 email 侧只摘 email 适配器与运行态，lark 侧不受影响
      supervisor.remove_account("email", "main")
      supervisor.adapters.map { |a| "#{a.channel_type}/#{a.account_id}" }.sort!.should eq(["lark/main"])
      supervisor.health_status("lark", "main").should eq("online")
      supervisor.health_status("email", "main").should be_nil
      supervisor.stop_all
    end

    it "parks duplicates per channel and keeps other channels unparked (M8.8 前置 #844)" do
      supervisor = Platform::Supervisor::Supervisor.new
      a = FakeSupervisedAdapter.new("acc-a", "fp-1")
      b = FakeSupervisedAdapter.new("acc-b", "fp-1")              # 同渠道同凭据 → park
      lark_b = FakeSupervisedAdapter.new("acc-b", "fp-1", "lark") # 跨渠道同凭据指纹不碰撞 → 不 park
      supervisor.register(a).should eq(:registered)
      supervisor.register(b).should eq(:parked)
      supervisor.register(lark_b).should eq(:registered)
      supervisor.parked?("email", "acc-b").should be_true
      supervisor.parked?("lark", "acc-b").should be_false
    end

    it "releases the fingerprint owner on removal so re-registration is not parked (M8.8 前置 #844)" do
      supervisor = Platform::Supervisor::Supervisor.new
      first = FakeSupervisedAdapter.new("acc-a", "fp-1")
      supervisor.register(first).should eq(:registered)
      supervisor.remove_account("email", "acc-a")

      second = FakeSupervisedAdapter.new("acc-a", "fp-1")
      supervisor.register(second).should eq(:registered)
      supervisor.parked?("email", "acc-a").should be_false
    end

    it "stops all adapters gracefully" do
      supervisor = Platform::Supervisor::Supervisor.new
      adapters = Array.new(3) { |i| FakeSupervisedAdapter.new("acc-#{i}") }
      adapters.each { |a| supervisor.register(a) }
      supervisor.start_all
      wait_for { adapters.all? { |a| a.health_status == "online" } }.should be_true
      supervisor.stop_all
      wait_for { adapters.all? { |a| a.health_status == "stopped" } }.should be_true
      adapters.each(&.health_status.should(eq("stopped")))
    end
    it "replace_account 世代隔离：停旧对象→注册新→启动新，迟到旧代 stop 不伤新实例（#876）" do
      supervisor = Platform::Supervisor::Supervisor.new
      old = FakeSupervisedAdapter.new("acc-r", "fp-rot")
      supervisor.register(old)
      supervisor.start_account(old)
      wait_for { old.health_status == "online" }.should be_true

      new = FakeSupervisedAdapter.new("acc-r", "fp-rot")
      supervisor.replace_account(old, new).should eq(:registered)
      # 停旧实例：旧对象 stopped
      wait_for { old.health_status == "stopped" }.should be_true
      # 注册并启动新实例：新对象 online（断言适配器真实状态——监督体的
      # health 追踪表只在 start_all 的 watch 循环里刷新，本用例未起 watch）
      wait_for { new.health_status == "online" }.should be_true
      supervisor.adapter_for("email", "acc-r").should eq(new) # 在册实例=新对象

      # 迟到的旧代 stop 通知（仅持旧对象引用）不作用于新实例
      old.stop
      wait_for { new.health_status == "online" }.should be_true
      supervisor.adapter_for("email", "acc-r").should eq(new)
    end

    it "start_account 单账号启动且幂等（#876 热新增路径）" do
      supervisor = Platform::Supervisor::Supervisor.new
      adapter = FakeSupervisedAdapter.new("acc-hot")
      supervisor.register(adapter).should eq(:registered)
      supervisor.start_account(adapter)
      wait_for { adapter.health_status == "online" }.should be_true
      started_before = adapter.start_count
      supervisor.start_account(adapter) # 重复 start：适配器自守卫
      adapter.start_count.should eq(started_before)
      adapter.health_status.should eq("online")
    end
  end
end
