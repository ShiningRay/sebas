require "spec"
require "json"
require "../../src/platform/bus/bus"

# 统一出站目的地（#927）：平台类型归一、目的地/作者分离、旧事件按 peer 兜底推导。
module Sebas
  module Platform
    module Bus
      describe ConversationTarget do
        it "classify：按平台与 peer 形状判 p2p/group，未知不猜" do
          ConversationTarget.classify("lark", "oc_1").should eq("group")
          ConversationTarget.classify("lark", "ou_1").should eq("p2p")
          ConversationTarget.classify("slack", "D1").should eq("p2p")
          ConversationTarget.classify("slack", "C1").should eq("group")
          ConversationTarget.classify("slack", "G1").should eq("group")
          ConversationTarget.classify("telegram", "-1001").should eq("group")
          ConversationTarget.classify("telegram", "777").should eq("p2p")
          ConversationTarget.classify("qqbot", "group:g1").should eq("group")
          ConversationTarget.classify("qqbot", "c2c:u1").should eq("p2p")
          ConversationTarget.classify("dingtalk", "group:cid1").should eq("group")
          ConversationTarget.classify("dingtalk", "c2c:staff1").should eq("p2p")
          ConversationTarget.classify("wecom", "oc_1").should eq("unknown")
          ConversationTarget.classify("weixin", "wxid").should eq("p2p")
          ConversationTarget.classify("email", "a@example.com").should eq("p2p")
          ConversationTarget.classify("tui", "session-1").should eq("local")
        end

        it "normalize_conversation_type：常见平台别名归到四类，空/未知归 unknown" do
          ConversationTarget.normalize_conversation_type("private").should eq("p2p")
          ConversationTarget.normalize_conversation_type("supergroup").should eq("group")
          ConversationTarget.normalize_conversation_type("GROUP").should eq("group")
          ConversationTarget.normalize_conversation_type("channel").should eq("group")
          ConversationTarget.normalize_conversation_type("local").should eq("local")
          ConversationTarget.normalize_conversation_type(nil).should eq("unknown")
          ConversationTarget.normalize_conversation_type("").should eq("unknown")
        end

        it "from_message：来源类型、作者、线程优先，缺失时按 peer 推导，目的地不取作者" do
          event = InboundMessage.new("evt-1", "lark", "work", "oc_1", "hi",
            message_id: "om_1",
            source: SourceContext.new(conversation_type: "group", sender_id: "ou_9", thread_id: "omt_1"))
          target = event.conversation_target
          target.should eq(ConversationTarget.new("lark", "work", "group", "oc_1", "omt_1", "ou_9", "om_1"))

          explicit_unknown = InboundMessage.new("evt-2", "lark", "work", "oc_1", "hi",
            message_id: "om_2", source: SourceContext.new(conversation_type: "unknown", sender_id: "ou_9"))
          explicit_unknown.conversation_target.conversation_type.should eq("unknown")
          explicit_unknown.conversation_target.sender_id.should eq("ou_9")
          explicit_unknown.conversation_target.conversation_id.should eq("oc_1")

          legacy = InboundMessage.new("evt-3", "telegram", "bot", "-100", "hi")
          legacy.conversation_target.conversation_type.should eq("group")
          legacy.conversation_target.conversation_id.should eq("-100")
          legacy.conversation_target.sender_id.should be_nil
        end

        it "to_inbound：目的地/作者/线程/消息 id/主题完整带出，event_id 与内容用参数值" do
          target = ConversationTarget.new("email", "acc", "p2p", "peer@example.com",
            sender_id: "from@example.com", message_id: "uid-1")
          event = target.to_inbound("evt-1", "hello", subject: "Re: budget")
          event.event_id.should eq("evt-1")
          event.content.should eq("hello")
          event.peer.should eq("peer@example.com")
          event.message_id.should eq("uid-1")
          event.source.should eq(SourceContext.new(conversation_type: "p2p", sender_id: "from@example.com", subject: "Re: budget"))
          event.conversation_target.should eq(target)
        end

        it "非法 conversation_type 拒绝构造；JSON 往返保真" do
          expect_raises(ArgumentError, /conversation_type/) do
            ConversationTarget.new("lark", "acc", "channel", "oc_1")
          end
          target = ConversationTarget.new("lark", "acc", "group", "oc_1", "omt_1", "ou_9", "om_1")
          parsed = ConversationTarget.from_json(target.to_json)
          parsed.should eq(target)
          parsed.to_json.should contain(%("conversation_id":"oc_1"))
          parsed.to_json.should contain(%("sender_id":"ou_9"))
        end
      end
    end
  end
end
