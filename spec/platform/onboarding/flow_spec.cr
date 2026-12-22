# spec-external-ok: FlowResult 元数据回归断言 iLink 固定端点 ilinkai.weixin.qq.com 的 api_base_url 字面量，Provider 为脚本替身，零请求（#1110）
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
                 @on_poll : Proc(Nil)? = nil,
                 @account_fields : Hash(String, String) = {} of String => String)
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

  def platform_metadata : Hash(String, String)
    @account_fields.dup
  end
end

private def flow_begin(url : String = "https://example.test/qr", expires_in : Int32 = 300,
                       interval : Int32 = 5) : FlowNS::BeginResult
  FlowNS::BeginResult.new(url, expires_in, interval, "feishu.cn")
end

private def flow_poll(status : FlowNS::PollStatus, delta : Int32 = 0) : FlowNS::PollOutcome
  FlowNS::PollOutcome.new(status, delta)
end

private def vr_provider(poll_outcomes, verify_outcomes, capable : Bool = true) : VerifyFlowProvider
  VerifyFlowProvider.new([flow_begin], poll_outcomes, verify_outcomes, capable)
end

class VerifyFlowProvider < ScriptedFlowProvider
  getter verify_codes = [] of String
  getter verify_calls = 0

  def initialize(begin_results, poll_outcomes,
                 @verify_outcomes : Array(FlowNS::PollOutcome),
                 @capable : Bool = true)
    super(begin_results, poll_outcomes)
  end

  def verify_capable? : Bool
    @capable
  end

  def verify(code : String, state : FlowNS::PollState) : FlowNS::PollOutcome
    @verify_calls += 1
    @verify_codes << code
    @verify_outcomes.shift? || FlowNS::PollOutcome.new(FlowNS::PollStatus::VerificationRequired)
  end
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

  it "授权成功时把平台非秘密元数据带进 FlowResult；失败终态不带" do
    fields = {"bot_id" => "wxbot@im.bot", "api_base_url" => "https://ilinkai.weixin.qq.com"}
    ok_provider = ScriptedFlowProvider.new(
      [flow_begin],
      [flow_poll(FlowNS::PollStatus::Authorized)],
      account_fields: fields,
    )
    ok = FlowNS::Flow.new(ok_provider, ->(_line : String) { nil },
      interactive: false,
      clock: -> { 1000_i64 },
      sleeper: ->(_span : Time::Span) { nil }).run
    ok.status.should eq(FlowNS::FlowStatus::Authorized)
    ok.account_fields.should eq(fields)

    failed = FlowNS::Flow.new(
      ScriptedFlowProvider.new([flow_begin], [flow_poll(FlowNS::PollStatus::Denied)],
        account_fields: fields),
      ->(_line : String) { nil }, interactive: false,
      clock: -> { 1000_i64 }, sleeper: ->(_span : Time::Span) { nil }).run
    failed.status.should eq(FlowNS::FlowStatus::Denied)
    failed.account_fields.should be_empty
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

  describe "二次验证码 CLI 流（M10.2-WP1 #875）" do
    it "错一次后受理：验证码经 provider 提交平台，受理回 polling 续到 authorized" do
      provider = vr_provider(
        [flow_poll(FlowNS::PollStatus::Waiting),
         flow_poll(FlowNS::PollStatus::VerificationRequired),
         flow_poll(FlowNS::PollStatus::Waiting),
         flow_poll(FlowNS::PollStatus::Authorized)],
        [flow_poll(FlowNS::PollStatus::VerificationRequired),
         flow_poll(FlowNS::PollStatus::Waiting)])
      codes = ["0000", "9999"]
      now = 1000_i64
      lines = [] of String
      flow = FlowNS::Flow.new(provider, ->(line : String) { lines << line; nil },
        interactive: false,
        clock: -> { now },
        sleeper: ->(span : Time::Span) { now += span.total_seconds.to_i64; nil },
        verify_reader: -> { codes.shift? || "" })
      result = flow.run
      result.status.should eq(FlowNS::FlowStatus::Authorized)
      provider.verify_calls.should eq(2)
      provider.verify_codes.should eq(["0000", "9999"])
      lines.join("\n").should contain("验证码被平台拒绝")
      lines.join("\n").should contain("验证码已受理")
    end

    it "连错达上限转 failed，不再轮询不再提交" do
      provider = vr_provider(
        [flow_poll(FlowNS::PollStatus::VerificationRequired)],
        [flow_poll(FlowNS::PollStatus::VerificationRequired)] * 5)
      codes = ["1111", "2222", "3333", "4444", "5555"]
      now = 2000_i64
      flow = FlowNS::Flow.new(provider, ->(_line : String) { nil },
        interactive: false,
        clock: -> { now },
        sleeper: ->(span : Time::Span) { now += span.total_seconds.to_i64; nil },
        verify_reader: -> { codes.shift? || "" })
      result = flow.run
      result.status.should eq(FlowNS::FlowStatus::Failed)
      provider.verify_calls.should eq(3) # MAX_VERIFY_ATTEMPTS 封顶
      result.attempt.detail.to_s.should contain("上限 3 次")
    end

    it "平台要求验证码但终端不可交互：按 failed 收会话，不提交平台" do
      provider = vr_provider(
        [flow_poll(FlowNS::PollStatus::VerificationRequired)],
        [] of FlowNS::PollOutcome, capable: true)
      now = 3000_i64
      lines = [] of String
      flow = FlowNS::Flow.new(provider, ->(line : String) { lines << line; nil },
        interactive: false,
        clock: -> { now },
        sleeper: ->(_span : Time::Span) { nil })
      result = flow.run
      result.status.should eq(FlowNS::FlowStatus::Failed)
      provider.verify_calls.should eq(0)
      lines.join("\n").should contain("不可交互")
    end

    it "格式不合法就地重读：不消耗平台提交与连错计数" do
      provider = vr_provider(
        [flow_poll(FlowNS::PollStatus::VerificationRequired),
         flow_poll(FlowNS::PollStatus::Waiting),
         flow_poll(FlowNS::PollStatus::Authorized)],
        [flow_poll(FlowNS::PollStatus::Waiting)])
      codes = ["abcd", "12", "7777"]
      now = 4000_i64
      lines = [] of String
      flow = FlowNS::Flow.new(provider, ->(line : String) { lines << line; nil },
        interactive: false,
        clock: -> { now },
        sleeper: ->(span : Time::Span) { now += span.total_seconds.to_i64; nil },
        verify_reader: -> { codes.shift? || "" })
      result = flow.run
      result.status.should eq(FlowNS::FlowStatus::Authorized)
      provider.verify_calls.should eq(1)
      provider.verify_codes.should eq(["7777"])
      output = lines.join("\n")
      output.should contain("格式不合法")
      result.attempt.verify_failures.should eq(0)
    end

    it "EOF：验证码输入中断按 failed 收会话" do
      provider = vr_provider(
        [flow_poll(FlowNS::PollStatus::VerificationRequired)],
        [] of FlowNS::PollOutcome)
      now = 5000_i64
      flow = FlowNS::Flow.new(provider, ->(_line : String) { nil },
        interactive: false,
        clock: -> { now },
        sleeper: ->(_span : Time::Span) { nil },
        verify_reader: -> { "" })
      result = flow.run
      result.status.should eq(FlowNS::FlowStatus::Failed)
      result.attempt.detail.to_s.should contain("输入中断")
    end
  end
end
