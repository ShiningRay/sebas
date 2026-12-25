require "spec"
require "../../src/platform/bus/bus"

# M3-WP7 扩展点定稿（m8 提案 §4.1）：InboundMessage.message_id 承载渠道侧消息
# 定位 ID（Telegram 的 message.message_id 等）。非破坏契约：尾置默认 nil，
# 既有五参位置构造（email/wecom/lark 适配器与回放路径）零改动。
describe Sebas::Platform::Bus::InboundMessage do
  it "constructs with five positional args and defaults message_id to nil" do
    message = Sebas::Platform::Bus::InboundMessage.new("evt-1", "email", "acc-1", "peer@x", "hello")
    message.message_id.should be_nil
  end

  it "carries message_id and round-trips it through JSON" do
    message = Sebas::Platform::Bus::InboundMessage.new("evt-2", "telegram", "bot-1", "12345", "hi", "msg-42")
    message.message_id.should eq("msg-42")
    parsed = Sebas::Platform::Bus::InboundMessage.from_json(message.to_json)
    parsed.should eq(message)
    parsed.message_id.should eq("msg-42")
  end

  it "parses legacy JSON without message_id" do
    message = Sebas::Platform::Bus::InboundMessage.from_json(%({"event_id":"e","channel_type":"email","account_id":"a","peer":"p","content":"c"}))
    message.message_id.should be_nil
  end

  # M8.1-WP1 扩展点定稿（#235，m8 提案 §5.7）：Slack 需要 team_id（workspace 归属）
  # 与 ts（消息时间戳/thread 锚点）；channel 由 peer 承载。尾置默认 nil，
  # 旧适配器六参构造与旧 intent payload 反序列化零改动。
  it "carries team_id and ts and round-trips them through JSON" do
    message = Sebas::Platform::Bus::InboundMessage.new("evt-3", "slack", "team-a", "C123", "hi",
      message_id: "1700000000.000100", team_id: "T123", ts: "1700000000.000100")
    message.team_id.should eq("T123")
    message.ts.should eq("1700000000.000100")
    parsed = Sebas::Platform::Bus::InboundMessage.from_json(message.to_json)
    parsed.should eq(message)
    parsed.team_id.should eq("T123")
    parsed.ts.should eq("1700000000.000100")
  end

  it "parses legacy JSON without team_id or ts" do
    message = Sebas::Platform::Bus::InboundMessage.from_json(%({"event_id":"e","channel_type":"wecom","account_id":"a","peer":"p","content":"c","message_id":"m1"}))
    message.team_id.should be_nil
    message.ts.should be_nil
    message.message_id.should eq("m1")
  end
end

describe Sebas::Platform::Bus::Bus do
  after_each do
    ::Log.setup_from_env(default_level: :none)
  end

  it "logs a Lark inbound message at debug before routing, including its internal IDs" do
    backend = ::Log::MemoryBackend.new
    ::Log.setup do |config|
      config.bind "sebas.bus", :debug, backend
    end
    bus = Sebas::Platform::Bus::Bus.new(4)
    message = Sebas::Platform::Bus::InboundMessage.new(
      "lark:team:evt-1",
      "lark",
      "team",
      "oc_team_group",
      "第一行\n第二行",
      message_id: "om_msg_1",
      source: Sebas::Platform::Bus::SourceContext.new(
        conversation_type: "group",
        sender_id: "ou_alice",
      ),
    )

    bus.publish(message)

    backend.entries.size.should eq(1)
    line = backend.entries.first.message.to_s
    line.should contain("inbound message (channel=lark account=team peer=oc_team_group")
    line.should contain("conversation_type=group sender_id=ou_alice event_id=lark:team:evt-1 message_id=om_msg_1")
    line.should contain("第一行\\n第二行")
    line.lines.size.should eq(1)
  end

  it "does not log an inbound message at info level" do
    backend = ::Log::MemoryBackend.new
    ::Log.setup do |config|
      config.bind "sebas.bus", :info, backend
    end
    bus = Sebas::Platform::Bus::Bus.new(4)
    message = Sebas::Platform::Bus::InboundMessage.new(
      "evt-2", "email", "personal", "from@example.com", "hello",
    )

    bus.publish(message)

    backend.entries.should be_empty
  end

  it "logs a channel message without optional source fields" do
    backend = ::Log::MemoryBackend.new
    ::Log.setup do |config|
      config.bind "sebas.bus", :debug, backend
    end
    bus = Sebas::Platform::Bus::Bus.new(4)
    message = Sebas::Platform::Bus::InboundMessage.new(
      "evt-3", "email", "personal", "from@example.com", "hello",
    )

    bus.publish(message)

    line = backend.entries.first.message.to_s
    line.should contain("inbound message (channel=email account=personal peer=from@example.com")
    line.should contain("conversation_type=p2p sender_id=- event_id=evt-3 message_id=-")
  end
end
