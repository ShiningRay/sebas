require "spec"
require "../src/log"

describe Sebas do
  describe ".debug_text" do
    it "quotes short text as a single escaped line" do
      Sebas.debug_text("你好\nworld").should eq("\"你好\\nworld\"")
    end

    it "keeps text up to the limit unchanged apart from quoting" do
      Sebas.debug_text("abc", limit: 3).should eq("\"abc\"")
    end

    it "truncates by characters and appends the original length" do
      Sebas.debug_text("你好世界abcdef", limit: 4).should eq("\"你好世界…(len=10)\"")
    end

    it "handles an empty preview limit" do
      Sebas.debug_text("你好", limit: 0).should eq("\"…(len=2)\"")
    end
  end

  describe ".debug_messages" do
    it "prints role and quoted content for every message" do
      messages = [{"system", "规则"}, {"user", "你好"}]
      Sebas.debug_messages(messages).should eq("system: \"规则\" | user: \"你好\"")
    end

    it "truncates each message content to the per-message limit" do
      messages = [{"user", "你好世界abcdef"}]
      Sebas.debug_messages(messages, limit: 4).should eq("user: \"你好世界…(len=10)\"")
    end

    it "keeps only the most recent messages and marks the omitted count" do
      messages = [{"system", "s"}, {"user", "u1"}, {"assistant", "a1"}]
      Sebas.debug_messages(messages, keep: 2).should eq("…(前 1 条省略) user: \"u1\" | assistant: \"a1\"")
    end
  end
end
