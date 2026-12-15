require "spec"
require "../../../src/platform/onboarding/flow"

alias FlowNS = Sebas::Platform::Onboarding

# 脚本化适配器：回放预置 begin/poll 响应，不联网；clock/sleeper 由测试注入。
class ScriptedFlowProvider < FlowNS::Provider
  getter begun = 0
  getter polls = 0
  getter platform : String = "feishu.cn"
  getter device_code : String = "dev-1"
  property on_poll : Proc(Nil)?

  def initialize(@begin_results : Array(FlowNS::BeginResult),
                 @poll_outcomes : Array(FlowNS::PollOutcome),
                 @credentials : Hash(String, String) = {"app_id" => "cli_a", "app_secret" => "s"},
                 @creator : String? = "ou_scan",
                 @on_poll : Proc(Nil)? = nil)
  end

  def begin_authorization(now : Int64) : FlowNS::BeginResult
    @begun += 1
    @begin_results.first? || raise "no scripted begin result"
  end

  def poll(state : FlowNS::PollState) : FlowNS::PollOutcome
    @polls += 1
    @on_poll.try(&.call)
    @poll_outcomes.shift? || FlowNS::PollOutcome.new(FlowNS::PollStatus::Waiting)
  end

  def credentials : Hash(String, String)
    @credentials.dup
  end

  def creator : String?
    @creator
  end
end

private def flow_begin(url : String = "https://example.test/qr", expires_in : Int32 = 300,
                       interval : Int32 = 5) : FlowNS::BeginResult
  FlowNS::BeginResult.new(url, expires_in, interval, "feishu.cn")
end

private def flow_poll(status : FlowNS::PollStatus, delta : Int32 = 0) : FlowNS::PollOutcome
  FlowNS::PollOutcome.new(status, delta)
end

describe FlowNS::Flow do
  it "交互模式渲染二维码与可点击 URL，授权成功后回传凭据与创建者" do
    provider = ScriptedFlowProvider.new(
      [flow_begin],
      [flow_poll(FlowNS::PollStatus::Authorized)],
    )
    lines = [] of String
    flow = FlowNS::Flow.new(provider, ->(line : String) { lines << line; nil },
      interactive: true,
      clock: -> { 1000_i64 },
      sleeper: ->(_span : Time::Span) { nil })
    result = flow.run
    result.status.should eq(FlowNS::FlowStatus::Authorized)
    result.credentials["app_id"].should eq("cli_a")
    result.credentials["app_secret"].should eq("s")
    result.creator.should eq("ou_scan")
    result.platform.should eq("feishu.cn")
    output = lines.join("\n")
    output.should contain("https://example.test/qr")
    (output.includes?('█') || output.includes?('▀') || output.includes?('▄')).should be_true
    provider.polls.should eq(1)
  end

  it "非交互模式不画矩阵，只给 URL 与人工操作说明" do
    provider = ScriptedFlowProvider.new(
      [flow_begin],
      [flow_poll(FlowNS::PollStatus::Authorized)],
    )
    lines = [] of String
    flow = FlowNS::Flow.new(provider, ->(line : String) { lines << line; nil },
      interactive: false,
      clock: -> { 1000_i64 },
      sleeper: ->(_span : Time::Span) { nil })
    result = flow.run
    result.status.should eq(FlowNS::FlowStatus::Authorized)
    output = lines.join("\n")
    output.should contain("未渲染二维码")
    output.should contain("https://example.test/qr")
    (output.includes?('█') || output.includes?('▀') || output.includes?('▄')).should be_false
  end

  it "slow_down 按增量拉长轮询间隔，并按新间隔重试" do
    now = 1000_i64
    provider = ScriptedFlowProvider.new(
      [flow_begin],
      [flow_poll(FlowNS::PollStatus::SlowDown, 5),
       flow_poll(FlowNS::PollStatus::Authorized)],
    )
    flow = FlowNS::Flow.new(provider, ->(_line : String) { nil },
      interactive: false,
      clock: -> { now },
      sleeper: ->(span : Time::Span) { now += span.total_seconds.to_i64; nil })
    result = flow.run
    result.status.should eq(FlowNS::FlowStatus::Authorized)
    result.attempt.interval.should eq(10)
  end

  it "到期刷新最多 3 次，超过后转 expired 并停止轮询" do
    now = 0_i64
    provider = ScriptedFlowProvider.new(
      Array.new(4) { flow_begin(expires_in: 5, interval: 5) },
      Array.new(4) { flow_poll(FlowNS::PollStatus::Waiting) },
    )
    flow = FlowNS::Flow.new(provider, ->(_line : String) { nil },
      interactive: false,
      clock: -> { now },
      sleeper: ->(span : Time::Span) { now += span.total_seconds.to_i64; nil })
    result = flow.run
    result.status.should eq(FlowNS::FlowStatus::Expired)
    provider.begun.should eq(4)
    provider.polls.should eq(4)
  end

  it "denied 终态" do
    provider = ScriptedFlowProvider.new(
      [flow_begin],
      [flow_poll(FlowNS::PollStatus::Denied)],
    )
    flow = FlowNS::Flow.new(provider, ->(_line : String) { nil },
      interactive: false,
      clock: -> { 1000_i64 },
      sleeper: ->(_span : Time::Span) { nil })
    result = flow.run
    result.status.should eq(FlowNS::FlowStatus::Denied)
  end

  it "取消幂等且不再写任何结果" do
    provider = ScriptedFlowProvider.new(
      [flow_begin],
      [flow_poll(FlowNS::PollStatus::Waiting)],
    )
    lines = [] of String
    flow = FlowNS::Flow.new(provider, ->(line : String) { lines << line; nil },
      interactive: false,
      clock: -> { 1000_i64 },
      sleeper: ->(_span : Time::Span) { nil })
    provider.on_poll = -> { flow.cancel; nil }
    result = flow.run
    result.status.should eq(FlowNS::FlowStatus::Cancelled)
    result.detail.should eq("用户取消")
    result.credentials.should be_empty
  end
end
