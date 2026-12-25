require "spec"
require "json"
require "../../src/providers/providers"

# usage 归一化与派生指标（#451，契约 tui-runtime-metrics.md §6.1 / §4.3 / §4.4）：
# 核心口径——缺字段保持 nil（n/a），绝不折叠成 0；非法读数抛错而不是静默纠正。
module Sebas
  module Providers
    describe "Usage 归一化（§6.1 / §4.4）" do
      it "OpenAI-compatible 读 prompt/completion/cached 并按 prompt_tokens 作总输入" do
        usage = Usage.from_openai(JSON.parse(%({"prompt_tokens":120,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":90}})))
        usage.input_tokens.should eq(120)
        usage.output_tokens.should eq(30)
        usage.cached_input_tokens.should eq(90)
        usage.cache_creation_input_tokens.should be_nil
        usage.total_input_tokens.should eq(120)
        usage.cache_hit_rate.should eq(0.75)
      end

      it "OpenAI-compatible 缺 details 时 cached 为 nil 而不是 0" do
        usage = Usage.from_openai(JSON.parse(%({"prompt_tokens":10,"completion_tokens":2})))
        usage.cached_input_tokens.should be_nil
        usage.cache_hit_rate.should be_nil
        usage.thinking_tokens.should be_nil
      end

      it "OpenAI-compatible details 为 null 时 cached/thinking 为 nil 而不是崩溃" do
        usage = Usage.from_openai(JSON.parse(
          %({"prompt_tokens":10,"completion_tokens":2,"prompt_tokens_details":null,"completion_tokens_details":null})))
        usage.input_tokens.should eq(10)
        usage.output_tokens.should eq(2)
        usage.cached_input_tokens.should be_nil
        usage.thinking_tokens.should be_nil
      end

      it "Anthropic 总输入 = input + cache_read + cache_creation，缓存写入只计分母" do
        usage = Usage.from_anthropic(JSON.parse(
          %({"input_tokens":40,"output_tokens":8,"cache_read_input_tokens":30,"cache_creation_input_tokens":30})))
        usage.input_tokens.should eq(40)
        usage.cached_input_tokens.should eq(30)
        usage.cache_creation_input_tokens.should eq(30)
        usage.total_input_tokens.should eq(100)
        usage.cache_hit_rate.should eq(0.3)
      end

      it "Anthropic 只报告部分字段时总和仍按已报字段计算" do
        usage = Usage.from_anthropic(JSON.parse(%({"cache_read_input_tokens":10})))
        usage.input_tokens.should be_nil
        usage.total_input_tokens.should eq(10)
        # 已报字段里缓存读 = 总输入，命中率按定义就是 1.0（不因 input_tokens 缺失而失真）
        usage.cache_hit_rate.should eq(1.0)
      end

      it "负数读数被拒" do
        expect_raises(UsageError, /must not be negative/) do
          Usage.from_openai(JSON.parse(%({"prompt_tokens":-1})))
        end
      end

      it "非数值读数被拒" do
        expect_raises(UsageError, /must be a number/) do
          Usage.from_anthropic(JSON.parse(%({"input_tokens":"many"})))
        end
      end

      it "merge 以非空值为准（Anthropic 分两帧到达）" do
        start = Usage.from_anthropic(JSON.parse(%({"input_tokens":20,"cache_read_input_tokens":5})))
        delta = Usage.from_anthropic(JSON.parse(%({"output_tokens":12})))
        merged = start.merge(delta)
        merged.input_tokens.should eq(20)
        merged.output_tokens.should eq(12)
        merged.cached_input_tokens.should eq(5)
        merged.total_input_tokens.should eq(25)
      end

      it "缓存命中率在 total<=0 或 cached>total 时返回 nil" do
        Usage.new(total_input_tokens: 0_i64, cached_input_tokens: 0_i64).cache_hit_rate.should be_nil
        Usage.new(total_input_tokens: 10_i64, cached_input_tokens: 11_i64).cache_hit_rate.should be_nil
        Usage.new(total_input_tokens: 10_i64).cache_hit_rate.should be_nil
        Usage.new(total_input_tokens: 10_i64, cached_input_tokens: 10_i64).cache_hit_rate.should eq(1.0)
      end
    end
  end
end
