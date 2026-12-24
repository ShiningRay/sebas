require "spec"
require "../../../src/sessions/compaction/token_estimate"
require "../../../src/providers/providers"

module Sebas
  describe "compaction TokenEstimate (M11.6-WP1 #980)" do
    it "按既有启发式估算：CJK 每字 1，其余 4 字符 1" do
      Sessions::Compaction::TokenEstimate.estimate("中文四字").should eq(4)
      Sessions::Compaction::TokenEstimate.estimate("abcd").should eq(1)
      Sessions::Compaction::TokenEstimate.estimate("abcde").should eq(2)
      Sessions::Compaction::TokenEstimate.estimate("").should eq(0)
    end

    it "对文本列表与消息列表求和" do
      Sessions::Compaction::TokenEstimate.estimate(["abcd", "efgh"]).should eq(2)
      Sessions::Compaction::TokenEstimate.estimate_texts(["中文四字", "abcd"]).should eq(5)
      messages = [
        Providers::Message.new("system", "abcd"),
        Providers::Message.new("user", "中文四字"),
      ]
      Sessions::Compaction::TokenEstimate.estimate_messages(messages).should eq(5)
      Sessions::Compaction::TokenEstimate.estimate(messages).should eq(5)
    end
  end
end
