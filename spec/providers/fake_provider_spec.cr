require "spec"
require "../../src/providers/fake_provider"

describe Sebas::Providers::FakeProvider do
  it "默认 failure_every=nil：按脚本返回后回声最后一条 user 消息，calls 准确计数" do
    provider = Sebas::Providers::FakeProvider.new("fake/test", ["first", "second"])
    provider.failure_every.should be_nil
    provider.calls.should eq(0)

    r1 = provider.complete([Sebas::Providers::Message.new("user", "a")])
    r1.ok?.should be_true
    r1.text.should eq("first")

    r2 = provider.complete([Sebas::Providers::Message.new("user", "b")])
    r2.ok?.should be_true
    r2.text.should eq("second")

    r3 = provider.complete([Sebas::Providers::Message.new("user", "hello")])
    r3.ok?.should be_true
    r3.text.should eq("echo: hello")
    provider.calls.should eq(3)
  end

  it "受控失败 failure_every=N：每第 N 次调用返回 Completion.error，其余调用正常完成且不吞脚本项" do
    provider = Sebas::Providers::FakeProvider.new("fake/test", ["ok-1", "ok-2", "ok-3"])
    provider.failure_every = 3

    results = (1..6).map do |idx|
      provider.complete([Sebas::Providers::Message.new("user", "msg-#{idx}")])
    end

    provider.calls.should eq(6)
    results[0].ok?.should be_true
    results[0].text.should eq("ok-1")
    results[1].ok?.should be_true
    results[1].text.should eq("ok-2")

    results[2].ok?.should be_false
    (results[2].error || "").should contain("fake controlled failure (call #3)")

    results[3].ok?.should be_true
    results[3].text.should eq("ok-3")
    results[4].ok?.should be_true
    results[4].text.should eq("echo: msg-5")

    results[5].ok?.should be_false
    (results[5].error || "").should contain("fake controlled failure (call #6)")
  end
end
