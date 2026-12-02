require "spec"
require "../../src/providers/resilience"

# 确定性错误脚本：记录调用数，不依赖真实网络和 sleep。
private class ResilienceScriptedProvider < Sebas::Providers::Provider
  getter calls = 0
  getter seen = [] of Array(Sebas::Providers::Message)

  def initialize(model : String, @results : Array(Sebas::Providers::Completion))
    super(model)
  end

  def complete(messages : Array(Sebas::Providers::Message)) : Sebas::Providers::Completion
    @calls += 1
    @seen << messages
    @results[{(@calls - 1), @results.size - 1}.min]
  end
end

private def no_sleep(delays : Array(Time::Span)) : Sebas::Providers::Sleeper
  ->(delay : Time::Span) { delays << delay; nil }
end

private def messages : Array(Sebas::Providers::Message)
  [Sebas::Providers::Message.new("user", "hello")]
end

describe Sebas::Providers::ResilientProvider do
  it "短暂错误在同一模型上有界重试，成功即停止" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("429", retryable: true),
      Sebas::Providers::Completion.new("recovered", nil),
    ])
    delays = [] of Time::Span
    provider = Sebas::Providers::ResilientProvider.new([primary] of Sebas::Providers::Provider,
      Sebas::Providers::RetryPolicy.new(3, 1.second, 8.seconds), no_sleep(delays))

    provider.complete(messages).text.should eq("recovered")
    primary.calls.should eq(2)
    delays.size.should eq(1)
    delays.first.should be >= 1.second
    delays.first.should be <= 8.seconds
  end

  it "主模型耗尽后按序切备用，保留原消息且不改变主模型身份" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("503", retryable: true),
    ])
    fallback = ResilienceScriptedProvider.new("backup", [
      Sebas::Providers::Completion.new("backup answer", nil),
    ])
    delays = [] of Time::Span
    provider = Sebas::Providers::ResilientProvider.new(
      [primary, fallback] of Sebas::Providers::Provider,
      Sebas::Providers::RetryPolicy.new(2, 1.millisecond, 1.second), no_sleep(delays))

    provider.complete(messages).text.should eq("backup answer")
    provider.model.should eq("primary")
    primary.calls.should eq(2)
    fallback.calls.should eq(1)
    fallback.seen.first.map(&.content).should eq(["hello"])
  end

  it "认证/参数错误不重试同一模型，也不盲目切换备用" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("401"),
    ])
    fallback = ResilienceScriptedProvider.new("backup", [
      Sebas::Providers::Completion.new("should not run", nil),
    ])
    provider = Sebas::Providers::ResilientProvider.new(
      [primary, fallback] of Sebas::Providers::Provider)

    result = provider.complete(messages)
    result.ok?.should be_false
    primary.calls.should eq(1)
    fallback.calls.should eq(0)
  end

  it "备用链全失败时保留逐候选错误" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("429", retryable: true),
    ])
    fallback = ResilienceScriptedProvider.new("backup", [
      Sebas::Providers::Completion.error("503", retryable: true),
    ])
    provider = Sebas::Providers::ResilientProvider.new(
      [primary, fallback] of Sebas::Providers::Provider,
      Sebas::Providers::RetryPolicy.new(1, 0.seconds, 1.second))

    error = provider.complete(messages).error.to_s
    error.should contain("primary: 429")
    error.should contain("backup: 503")
    primary.calls.should eq(1)
    fallback.calls.should eq(1)
  end

  it "Retry-After 超过等待上限时不再等当前模型，直接尝试备用" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("429", retryable: true, retry_after: 60.seconds),
    ])
    fallback = ResilienceScriptedProvider.new("backup", [
      Sebas::Providers::Completion.new("fast fallback", nil),
    ])
    delays = [] of Time::Span
    provider = Sebas::Providers::ResilientProvider.new(
      [primary, fallback] of Sebas::Providers::Provider,
      Sebas::Providers::RetryPolicy.new(3, 1.second, 8.seconds), no_sleep(delays))

    provider.complete(messages).text.should eq("fast fallback")
    primary.calls.should eq(1)
    delays.should be_empty
  end

  it "下一次调用从主模型重新开始，不黏住上次的备用模型" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("503", retryable: true),
      Sebas::Providers::Completion.new("primary healthy", nil),
    ])
    fallback = ResilienceScriptedProvider.new("backup", [
      Sebas::Providers::Completion.new("backup answer", nil),
    ])
    provider = Sebas::Providers::ResilientProvider.new(
      [primary, fallback] of Sebas::Providers::Provider,
      Sebas::Providers::RetryPolicy.new(1, 0.seconds, 1.second))

    provider.complete(messages).text.should eq("backup answer")
    provider.complete(messages).text.should eq("primary healthy")
    primary.calls.should eq(2)
    fallback.calls.should eq(1)
  end

  it "整链失败后，下一次调用仍从主模型重新分配完整预算" do
    primary = ResilienceScriptedProvider.new("primary", [
      Sebas::Providers::Completion.error("503", retryable: true),
      Sebas::Providers::Completion.new("primary recovered", nil),
    ])
    fallback = ResilienceScriptedProvider.new("backup", [
      Sebas::Providers::Completion.error("503", retryable: true),
    ])
    provider = Sebas::Providers::ResilientProvider.new(
      [primary, fallback] of Sebas::Providers::Provider,
      Sebas::Providers::RetryPolicy.new(1, 0.seconds, 1.second))

    provider.complete(messages).ok?.should be_false
    provider.complete(messages).text.should eq("primary recovered")
    primary.calls.should eq(2)
    fallback.calls.should eq(1)
  end
end
