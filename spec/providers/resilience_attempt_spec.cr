require "spec"
require "../../src/providers/providers"
require "../../src/providers/resilience"
require "../../src/providers/fake_provider"

# attempt 归属与派生指标（#451，契约 tui-runtime-metrics.md §6.6 / §4.2 / §4.3）：
# 指标只归属最终成功 attempt；退避等待不计入 TTFT 与生成时长。
module Sebas
  # 可推进的虚拟钟：避免测试真的 sleep，也不依赖墙钟抖动。
  class AttemptClock
    def initialize(@now : Time::Instant = Time.instant)
    end

    def call : Time::Instant
      @now
    end

    def advance(span : Time::Span) : Nil
      @now += span
    end
  end

  # 脚本化流式 Provider：每次流式调用按 call 序号取脚本，失败注入在首文本之前，
  # 时间戳全部取自虚拟钟。
  class ScriptedStreamProvider < Providers::Provider
    @calls = 0

    def initialize(@model : String, @clock : AttemptClock,
                   @chunks : Array(Array(String)) = [] of Array(String),
                   @fail_calls : Array(Int32) = [] of Int32,
                   @output_tokens : Int64? = 8_i64)
    end

    def calls : Int32
      @calls
    end

    def complete(messages : Array(Providers::Message)) : Providers::Completion
      Providers::Completion.new("scripted", nil)
    end

    def stream(messages : Array(Providers::Message), &block : Providers::StreamEvent -> Nil) : Nil
      @calls += 1
      call = @calls
      block.call(Providers::StreamStarted.new(@clock.call))
      if @fail_calls.includes?(call)
        @clock.advance(50.milliseconds)
        block.call(Providers::StreamFailed.new(code: "transient", message: "attempt #{call} failed",
          first_text_at: nil, retryable: true, at: @clock.call))
        return
      end
      first_text_at = nil
      (@chunks[call - 1]? || [] of String).each do |chunk|
        @clock.advance(100.milliseconds)
        at = @clock.call
        first_text_at ||= at
        block.call(Providers::StreamTextDelta.new(chunk, at))
      end
      @clock.advance(200.milliseconds)
      usage = @output_tokens.try { |tokens| Providers::Usage.new(output_tokens: tokens) }
      block.call(Providers::StreamCompleted.new(usage, first_text_at, @clock.call))
    end
  end

  describe "ResilientProvider attempt 归属（§6.6）" do
    it "重试后成功：指标归属成功 attempt，退避不计入 TTFT" do
      clock = AttemptClock.new
      provider = ScriptedStreamProvider.new("flaky", clock, [[] of String, ["ok"]], [1])
      delays = [] of Time::Span
      resilient = Providers::ResilientProvider.new([provider.as(Providers::Provider)],
        policy: Providers::RetryPolicy.new(max_attempts: 2),
        sleeper: ->(delay : Time::Span) { delays << delay; clock.advance(delay) },
        clock: -> { clock.call })
      events = Providers.collect(resilient)

      delays.size.should eq(1)
      events.last.should be_a(Providers::StreamCompleted)
      report = resilient.last_report || raise "missing attempt report"
      report.attempts.size.should eq(2)
      report.retry_count.should eq(1)
      report.fallback_count.should eq(0)
      report.successful.try(&.index).should eq(2)
      (report.ttft_ms || raise "missing ttft").should be_close(100.0, 0.001)
      (report.generation_ms || raise "missing generation").should be_close(200.0, 0.001)
      (report.tokens_per_second || raise "missing tps").should be_close(40.0, 0.001)
    end

    it "已流出非空文本后失败不再重试，失败事件保留 TTFT" do
      clock = AttemptClock.new
      provider = AfterTextFailureProvider.new("partial", clock)
      resilient = Providers::ResilientProvider.new([provider.as(Providers::Provider)],
        policy: Providers::RetryPolicy.new(max_attempts: 3),
        sleeper: ->(delay : Time::Span) { clock.advance(delay) },
        clock: -> { clock.call })
      collected = [] of Providers::StreamEvent
      resilient.stream([Providers::Message.new("user", "hi")]) { |event| collected << event }

      provider.calls.should eq(1)
      failed = collected.last.as(Providers::StreamFailed)
      failed.first_text_at.should_not be_nil
      report = resilient.last_report || raise "missing attempt report"
      report.attempts.size.should eq(1)
      report.retry_count.should eq(0)
      report.tokens_per_second.should be_nil
      report.generation_ms.should be_nil
    end

    it "全部 attempt 失败：usage 与 tokens/s 为 n/a，attempt 全量保留" do
      clock = AttemptClock.new
      provider = ScriptedStreamProvider.new("down", clock, [] of Array(String), [1, 2])
      resilient = Providers::ResilientProvider.new([provider.as(Providers::Provider)],
        policy: Providers::RetryPolicy.new(max_attempts: 2),
        sleeper: ->(delay : Time::Span) { clock.advance(delay) },
        clock: -> { clock.call })
      collected = [] of Providers::StreamEvent
      resilient.stream([Providers::Message.new("user", "hi")]) { |event| collected << event }

      collected.last.should be_a(Providers::StreamFailed)
      report = resilient.last_report || raise "missing attempt report"
      report.attempts.size.should eq(2)
      report.retry_count.should eq(1)
      report.successful.should be_nil
      report.tokens_per_second.should be_nil
      report.cache_hit_rate.should be_nil
      report.ttft_ms.should be_nil
    end

    it "备用模型：主候选耗尽后切换并只计一次 fallback" do
      clock = AttemptClock.new
      primary = ScriptedStreamProvider.new("primary", clock, [] of Array(String), [1, 2])
      backup = ScriptedStreamProvider.new("backup", clock, [["backup ok"]])
      resilient = Providers::ResilientProvider.new([primary.as(Providers::Provider), backup.as(Providers::Provider)],
        policy: Providers::RetryPolicy.new(max_attempts: 2),
        sleeper: ->(delay : Time::Span) { clock.advance(delay) },
        clock: -> { clock.call })
      collected = [] of Providers::StreamEvent
      resilient.stream([Providers::Message.new("user", "hi")]) { |event| collected << event }

      collected.last.should be_a(Providers::StreamCompleted)
      report = resilient.last_report || raise "missing attempt report"
      report.fallback_count.should eq(1)
      report.retry_count.should eq(1)
      report.successful.try(&.model).should eq("backup")
      report.attempts.size.should eq(3)
    end

    it "非流式 complete 也留下 attempt 记录，但 TTFT/usage 为 n/a" do
      clock = AttemptClock.new
      flaky = Providers::FakeProvider.new("fake/chat", ["ok"])
      flaky.failure_every = nil
      resilient = Providers::ResilientProvider.new([flaky.as(Providers::Provider)],
        policy: Providers::RetryPolicy.new(max_attempts: 3),
        sleeper: ->(delay : Time::Span) { clock.advance(delay) },
        clock: -> { clock.call })
      result = resilient.complete_with_metrics([Providers::Message.new("user", "hi")])

      result.completion.text.should eq("ok")
      report = result.report
      report.attempts.size.should eq(1)
      report.attempts.first.first_text_at.should be_nil
      report.ttft_ms.should be_nil
      report.tokens_per_second.should be_nil
    end
  end

  # 已流出文本后失败：用于验证「部分文本不可回放」的不重试规则。
  class AfterTextFailureProvider < Providers::Provider
    @count = 0

    def initialize(@model : String, @clock : AttemptClock)
    end

    def calls : Int32
      @count
    end

    def complete(messages : Array(Providers::Message)) : Providers::Completion
      Providers::Completion.new("unused", nil)
    end

    def stream(messages : Array(Providers::Message), &block : Providers::StreamEvent -> Nil) : Nil
      @count += 1
      block.call(Providers::StreamStarted.new(@clock.call))
      @clock.advance(100.milliseconds)
      first = @clock.call
      block.call(Providers::StreamTextDelta.new("par", first))
      @clock.advance(100.milliseconds)
      block.call(Providers::StreamFailed.new(code: "transient", message: "dropped",
        first_text_at: first, retryable: true, at: @clock.call))
    end
  end

  # 便捷收集器：非流式 provider 事件收齐。
  module Providers
    def self.collect(provider : ResilientProvider) : Array(StreamEvent)
      events = [] of StreamEvent
      provider.stream([Message.new("user", "hi")]) { |event| events << event }
      events
    end
  end
end
