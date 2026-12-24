require "spec"
require "../../../src/platform/cli/usage_calibration"

def ucc_usage(total : Int64?, input : Int64? = total) : ::Sebas::Providers::Usage
  ::Sebas::Providers::Usage.new(input_tokens: input, output_tokens: 10_i64, total_input_tokens: total)
end

def ucc_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

module Sebas
  describe "usage 校准样本表（M11.6-WP3 #982，契约 §4.4/E9/E10）" do
    it "E9 首轮配对：ratio = actual / estimate，最近一次有效样本覆盖" do
      samples = Platform::CLI::UsageCalibration::Samples.new
      session = "agent:main:acc:email:u@example.com"

      first = ucc_unwrap(samples.record(session, 1, "fake/chat", ucc_usage(3000_i64), 1000_i64, "fake/chat"))
      first.ratio.should be_close(3.0, 1e-9)
      first.model.should eq("fake/chat")
      ucc_unwrap(samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)

      second = ucc_unwrap(samples.record(session, 1, "fake/chat", ucc_usage(1500_i64), 1000_i64, "fake/chat"))
      second.ratio.should be_close(1.5, 1e-9)
      ucc_unwrap(samples.get(session, "fake/chat")).ratio.should be_close(1.5, 1e-9)
    end

    it "E9 夹取：ratio 0.2 → 0.5、ratio 10 → 4.0" do
      samples = Platform::CLI::UsageCalibration::Samples.new
      low = ucc_unwrap(samples.record("s-low", 1, "fake/chat", ucc_usage(200_i64), 1000_i64, "fake/chat"))
      low.ratio.should be_close(0.5, 1e-9)
      high = ucc_unwrap(samples.record("s-high", 1, "fake/chat", ucc_usage(10_000_i64), 1000_i64, "fake/chat"))
      high.ratio.should be_close(4.0, 1e-9)
      ucc_unwrap(samples.get("s-low", "fake/chat")).ratio.should be_close(0.5, 1e-9)
      ucc_unwrap(samples.get("s-high", "fake/chat")).ratio.should be_close(4.0, 1e-9)
    end

    it "E10 无效首轮不更新样本：工具轮、估算 0、模型不一致、total 缺失、失败无 usage" do
      samples = Platform::CLI::UsageCalibration::Samples.new
      session = "agent:main:acc:email:e10@example.com"
      ucc_unwrap(samples.record(session, 1, "fake/chat", ucc_usage(3000_i64), 1000_i64, "fake/chat"))

      # 工具轮/上限轮（round != 1）不配对
      samples.record(session, 2, "fake/chat", ucc_usage(10_000_i64), 1000_i64, "fake/chat").should be_nil
      samples.record(session, 8, "fake/chat", ucc_usage(10_000_i64), 1000_i64, "fake/chat").should be_nil
      # 边界估算值为 0 或负数不配对
      samples.record(session, 1, "fake/chat", ucc_usage(3000_i64), 0_i64, "fake/chat").should be_nil
      samples.record(session, 1, "fake/chat", ucc_usage(3000_i64), -5_i64, "fake/chat").should be_nil
      # 备用模型接棒（成功模型 != agent 主模型）不配对
      samples.record(session, 1, "fake/backup", ucc_usage(3000_i64), 1000_i64, "fake/chat").should be_nil
      # provider 回 usage 但 total_input_tokens 缺失不配对
      samples.record(session, 1, "fake/chat", ucc_usage(nil, 3000_i64), 1000_i64, "fake/chat").should be_nil

      kept = ucc_unwrap(samples.get(session, "fake/chat"))
      kept.ratio.should be_close(3.0, 1e-9)
      kept.model.should eq("fake/chat")

      # 空表无效记录后仍为空（请求失败/usage 完全缺失时回调不触发，等价于不写入）
      empty = "agent:main:acc:email:empty@example.com"
      samples.record(empty, 2, "fake/chat", ucc_usage(3000_i64), 1000_i64, "fake/chat").should be_nil
      samples.get(empty, "fake/chat").should be_nil
    end

    it "样本 model 与 agent 当前主模型不一致按无样本处理" do
      samples = Platform::CLI::UsageCalibration::Samples.new
      session = "agent:main:acc:email:model@example.com"
      samples.record(session, 1, "fake/chat", ucc_usage(3000_i64), 1000_i64, "fake/chat").should_not be_nil

      samples.get(session, "fake/chat").should_not be_nil
      samples.get(session, "fake/other").should be_nil
      samples.get("another-session", "fake/chat").should be_nil
    end
  end
end
