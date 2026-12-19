require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def tp_unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
  raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
  value
end

def tp_seg(seq : Int32, first : Int64, last : Int64, summary : String?, title : String?,
           open_items : Bool = false) : ::Sebas::Platform::Store::TopicSegment
  ::Sebas::Platform::Store::TopicSegment.new(
    "seg:test:#{seq}", "agent:main:test", seq, "sealed", first, last,
    summary, summary ? 10 : nil, title, open_items, nil,
    "2026-12-05T00:00:00Z", "2026-12-05T01:00:00Z")
end

def tp_row(id : Int64, role : String, content : String) : ::Sebas::Platform::Store::TranscriptRow
  ::Sebas::Platform::Store::TranscriptRow.new(id, "agent:main:test", role, content, "2026-12-05T00:00:01Z")
end

# 子串位置（顺序断言用）：缺失即断言失败，避免 not_nil! 链式收窄
def tp_pos(text : String, needle : String, file = __FILE__, line = __LINE__) : Int32
  pos = text.index(needle)
  raise ::Spec::AssertionFailed.new("missing #{needle.inspect}", file, line) if pos.nil?
  pos
end

module Sebas
  describe "turn 前缀组装（M4x-TopicSeg-WP3 #541，契约 topic-segment-compaction.md §5）" do
    it "无 sealed 段退回现状：全部原文截尾 window，无摘要消息（行为不变）" do
      rows = (1..3).map { |i| tp_row(i.to_i64, i.odd? ? "user" : "agent", "m#{i}") }
      msgs = ::Sebas::Platform::CLI::TopicPrefix.build("user", [] of ::Sebas::Platform::Store::TopicSegment, rows, nil, 50)
      msgs.map(&.role).should eq(["user", "assistant", "user"])
      msgs.map(&.content).should eq(["m1", "m2", "m3"])
    end

    it "分身不注入（§4.3）：kind=fork_child 即便有 sealed 段也退回现状" do
      rows = [tp_row(1_i64, "user", "a"), tp_row(2_i64, "tool", "tool: b"), tp_row(3_i64, "agent", "c")]
      sealed = [tp_seg(1, 1, 3, "旧摘要", "旧主题")]
      msgs = ::Sebas::Platform::CLI::TopicPrefix.build("fork_child", sealed, rows, 1_i64, 50)
      msgs.any? { |msg| msg.role == "system" && msg.content.includes?("话题摘要") }.should be_false
      msgs.map(&.role).should eq(["user", "user", "assistant"]) # tool 行转 user
      msgs.map(&.content).should eq(["a", "tool: b", "c"])
    end

    it "有 sealed 段：前缀 = 摘要列表（seq 升序，未决项标注）+ open 段原文（不含已封段原文）" do
      sealed = [
        tp_seg(1, 1, 2, "旧话题摘要", "旧话题"),
        tp_seg(2, 3, 4, "配置话题摘要", "配置话题", true),
      ]
      rows = [
        tp_row(1_i64, "user", "旧1"), tp_row(2_i64, "agent", "旧2"),
        tp_row(3_i64, "user", "配1"), tp_row(4_i64, "agent", "配2"),
        tp_row(5_i64, "user", "新1"), tp_row(6_i64, "agent", "新2"),
      ]
      msgs = ::Sebas::Platform::CLI::TopicPrefix.build("user", sealed, rows, 5_i64, 50)
      msgs.size.should eq(3)
      summary = msgs[0]
      summary.role.should eq("system")
      summary.content.should contain("以下是本会话近期的话题摘要")
      # seq 升序 + 段标识 + 主题 + 摘要 + 未决项标注
      summary.content.should contain("#1 · 旧话题")
      summary.content.should contain("#2 · 配置话题")
      summary.content.should contain("旧话题摘要；未决：无。")
      summary.content.should contain("配置话题摘要；未决：有。")
      summary.content.should_not contain("topic_read") # 工具随 WP4 #542 落地，不预宣传
      # 顺序断言（阶段一 #551 核验 a1）：摘要按 seq 升序——把 sort_by 变异为 reverse 时此断言必败
      tp_pos(summary.content, "#2 ·").should be > tp_pos(summary.content, "#1 ·")
      # 原文只含 open 段（id ≥ 5），已封段原文不重复进前缀
      msgs[1].should eq(::Sebas::Providers::Message.new("user", "新1"))
      msgs[2].should eq(::Sebas::Providers::Message.new("assistant", "新2"))
    end

    it "open 段异常长按 window 语义截尾部；全 sealed（无 open 段）只留摘要列表" do
      sealed = [tp_seg(1, 1, 4, "摘要", "主题")]
      rows = (1..6).map { |i| tp_row(i.to_i64, "user", "open#{i}") }
      msgs = ::Sebas::Platform::CLI::TopicPrefix.build("user", sealed, rows, 1_i64, 2)
      msgs.size.should eq(3) # 摘要 + 最后 2 条
      msgs[1].content.should eq("open5")
      msgs[2].content.should eq("open6")

      all_sealed = ::Sebas::Platform::CLI::TopicPrefix.build("user", sealed, rows, nil, 50)
      all_sealed.size.should eq(1)
      all_sealed[0].role.should eq("system")
    end

    it "摘要列表占位：无主题 / 无摘要 / 空 sealed 返回 nil" do
      bare = [tp_seg(1, 1, 2, nil, nil)]
      msg = ::Sebas::Platform::CLI::TopicPrefix.summary_message(bare)
      msg.should_not be_nil
      tp_unwrap(msg).content.should contain("#1 · （无主题）")
      tp_unwrap(msg).content.should contain("（摘要未生成）；未决：无。")
      ::Sebas::Platform::CLI::TopicPrefix.summary_message([] of ::Sebas::Platform::Store::TopicSegment).should be_nil
    end

    it "真实 Gateway 链路：4 段 sealed 时前缀只含最近 3 段摘要 + open 段原文（N 截断）" do
      dir = gateway_tmp_dir("topic-prefix")
      key = Agents.session_key("main", "test-acc", "email", "prefix@example.com")
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
      begin
        # 造 4 个 sealed 段（各带摘要与主题，#1 应被 N=3 截掉）+ 一个带原文的 open 段
        4.times do |i|
          lifecycle.touch(key, "main", "user")
          store.append_transcript(key, "user", "seg#{i + 1} 原文")
          store.seal_topic_segment(key, tp_unwrap(store.last_transcript_id(key)),
            ::Sebas::Platform::Store::TopicSegmentSummary.new("段#{i + 1} 摘要", 10, "主题#{i + 1}", i.odd?)).should_not be_nil
        end
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "open 段预置原文")
        store.close

        smtp = FakeSmtpServer.new
        smtp.serve
        recorder = RecordingProvider.new
        gateway = Platform::CLI::Gateway.new(gw_test_config, dir) do |_agent, _key|
          recorder
        end
        gateway.channels.register(Channels::Email::EmailChannelAdapter.new(
          gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
        ))
        gateway.bus.publish(Platform::Bus::InboundMessage.new(
          "evt-prefix-1", "email", "test-acc", "prefix@example.com", "prefix 阶段的提问"
        ))
        gateway.run
        ok = wait_for { gateway.store.intent_status("evt-prefix-1") == "done" }
        gateway.shutdown
        ok.should be_true

        recorder.turns.size.should eq(1)
        messages = recorder.turns[0]
        # messages[0] = 工具协议 system 前缀；messages[1] = 话题摘要列表（N 截断）
        messages[0].role.should eq("system")
        summary = messages[1]
        summary.role.should eq("system")
        summary.content.should contain("#2 · 主题2")
        summary.content.should contain("#3 · 主题3")
        summary.content.should contain("#4 · 主题4")
        summary.content.should_not contain("#1") # 超出 N 的最老段不进前缀
        summary.content.should_not contain("段1 摘要")
        # 其后为 open 段原文（预置行 + 本次提问），已封段原文（seg1–seg4）不重复进前缀
        originals = messages[2..]
        originals.map(&.role).should eq(["user", "user"])
        # 直接预置的行无来源，不带标记；渠道入站的提问带首行来源标记（来源元数据），
        # 正文原样跟在后面
        originals[0].content.should eq("open 段预置原文")
        originals[1].content.should match(
          /\A\[source channel=email account=test-acc peer=prefix@example\.com time=[^\]]+\]\nprefix 阶段的提问\z/
        )
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end

# 捕获 provider：记录每次 complete 收到的完整消息序列（前缀断言用）
class RecordingProvider < ::Sebas::Providers::Provider
  @mutex = Mutex.new
  getter turns = [] of Array(::Sebas::Providers::Message)

  def initialize
    super("fake/chat")
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @mutex.synchronize { turns << messages }
    ::Sebas::Providers::Completion.new("ok", nil)
  end
end
