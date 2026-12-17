require "spec"
require "../../src/channels/common/account_events"

module Sebas
  describe "account runtime event ring (M8.8-WP2 #847)" do
    it "records events and reports last_error / last_success_at" do
      ring = Channels::Common::AccountEventRing.new
      ring.record("lark", "acc-1", "send", true, nil)
      ring.record("lark", "acc-1", "send", false, "lark code=230020")
      ring.record("lark", "acc-1", "connect", true, nil)

      error = ring.last_error("lark", "acc-1") || raise "last_error missing"
      error.operation.should eq("send")
      error.ok.should be_false
      error.message.should eq("lark code=230020")

      success = ring.last_success_at("lark", "acc-1") || raise "last_success_at missing"
      success.should be <= Time.utc
    end

    it "keeps at most CAPACITY events per account (环形容量 20)" do
      ring = Channels::Common::AccountEventRing.new
      25.times { |i| ring.record("email", "acc-2", "send", i.odd?, "m#{i}") }
      ring.size("email", "acc-2").should eq(Channels::Common::AccountEventRing::CAPACITY)
      # 最早的 5 条被挤出：最近一条必在
      ring.last_error("email", "acc-2").try(&.message).should eq("m24")
    end

    it "keeps channels with the same account name independent (跨渠道同名各自独立)" do
      ring = Channels::Common::AccountEventRing.new
      ring.record("email", "main", "send", false, "smtp send failed")
      ring.record("lark", "main", "send", true, nil)

      ring.size("email", "main").should eq(1)
      ring.size("lark", "main").should eq(1)
      ring.last_error("email", "main").try(&.message).should eq("smtp send failed")
      ring.last_error("lark", "main").should be_nil
      ring.last_success_at("lark", "main").should_not be_nil
    end

    it "clears entries when the account is deleted (注销后条目可回收)" do
      ring = Channels::Common::AccountEventRing.new
      ring.record("wecom", "corp-1", "send", true, nil)
      ring.size("wecom", "corp-1").should eq(1)
      ring.clear("wecom", "corp-1")
      ring.size("wecom", "corp-1").should eq(0)
      ring.last_error("wecom", "corp-1").should be_nil
      ring.last_success_at("wecom", "corp-1").should be_nil
    end

    it "sanitizes messages: newlines flattened, overlong text truncated (脱敏防线)" do
      ring = Channels::Common::AccountEventRing.new
      ring.record("email", "acc-3", "send", false, "line1\nline2\tline3")
      ring.last_error("email", "acc-3").try(&.message).should eq("line1 line2 line3")

      long = "x" * 500
      ring.record("email", "acc-3", "send", false, long)
      ring.last_error("email", "acc-3").try(&.message).try(&.size).should eq(200)
    end

    it "returns nil error / success for unknown accounts (查询无事件不为造空态)" do
      ring = Channels::Common::AccountEventRing.new
      ring.last_error("slack", "nobody").should be_nil
      ring.last_success_at("slack", "nobody").should be_nil
    end
  end
end
