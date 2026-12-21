# spec-external-ok: 钉钉 Stream 协议常量、字段归一、ACK 帧与 WSS endpoint
# 白名单的纯函数断言，零网络、零真实凭据（M10.3-WP2 #888，契约 §6/§10）。
require "spec"
require "json"
require "../../src/channels/dingtalk/dingtalk"

alias Dk = Sebas::Channels::Dingtalk

# 构造最小可归一回调（单聊、text），extra 以 `"k":v` 形式追加。
private def dk_normalize(extra : String) : Dk::NormalizedInbound?
  data = %({"conversationType":1,"msgId":"m-c","senderStaffId":"s-c",) + extra + "}"
  Dk.normalize_inbound("acc", JSON.parse(data))
end

private def dk_content(extra : String) : String
  (dk_normalize(extra) || fail("expected normalized message")).content
end

private def dk_ack_data(frame : String) : JSON::Any
  parsed = JSON.parse(frame)
  text = parsed["data"].as_s? || fail("ACK data must be JSON text")
  JSON.parse(text)
end

describe Dk do
  it "normalizes direct message (conversationType 1 int) and locks all fields" do
    payload = %({"conversationType":1,"conversationId":"conv-1","msgId":"m1",) +
              %("senderStaffId":"staff-1","senderCorpId":"corp-1","senderNick":"Alice",) +
              %("robotCode":"robot-1","msgtype":"text","text":{"content":"hello"},) +
              %("sessionWebhook":"https://oapi.dingtalk.com/robot/sendBySession?session=hook-secret",) +
              %("sessionWebhookExpiredTime":1700000000000})
    original = JSON.parse(payload)
    n = Dk.normalize_inbound("acc-1", original) || fail("expected direct message")

    n.event_id.should eq("dingtalk:acc-1:m1")
    n.msg_id.should eq("m1")
    n.peer.should eq("c2c:staff-1")
    n.chat_type.should eq("p2p")
    n.conversation_type.should eq(1)
    n.conversation_id.should eq("conv-1")
    n.sender_staff_id.should eq("staff-1")
    n.sender_corp_id.should eq("corp-1")
    n.sender_nick.should eq("Alice")
    n.robot_code.should eq("robot-1")
    n.content.should eq("hello")
    n.session_webhook.should eq("https://oapi.dingtalk.com/robot/sendBySession?session=hook-secret")
    n.session_webhook_expired_time.should eq(1_700_000_000_000_i64)

    # raw 是剔除 sessionWebhook 的回调 data JSON；不修改调用方原对象。
    raw = JSON.parse(n.raw).as_h
    raw.has_key?("sessionWebhook").should be_false
    raw["msgId"].as_s.should eq("m1")
    raw["text"]["content"].as_s.should eq("hello")
    raw["senderNick"].as_s.should eq("Alice")
    n.raw.should_not contain(%("sessionWebhook"))
    n.raw.should_not contain("hook-secret")
    original.as_h.has_key?("sessionWebhook").should be_true
  end

  it "normalizes string conversationType 1 and 2; prefixes prevent c2c/group collisions" do
    direct = Dk.normalize_inbound("acc", JSON.parse(
      %({"conversationType":"1","msgId":"m-d","senderStaffId":"same-id","msgtype":"text","text":{"content":"hi"}})
    )) || fail("expected string conversationType 1")
    direct.conversation_type.should eq(1)
    direct.peer.should eq("c2c:same-id")
    direct.chat_type.should eq("p2p")

    group = Dk.normalize_inbound("acc", JSON.parse(
      %({"conversationType":"2","conversationId":"same-id","msgId":"m-g","senderStaffId":"staff-g",) +
      %("isInAtList":true,"msgtype":"text","text":{"content":"@bot hi"}})
    )) || fail("expected string conversationType 2")
    group.conversation_type.should eq(2)
    group.peer.should eq("group:same-id")
    group.chat_type.should eq("group")
    group.conversation_id.should eq("same-id")
    group.peer.should_not eq(direct.peer)

    group_int = Dk.normalize_inbound("acc", JSON.parse(
      %({"conversationType":2,"conversationId":"same-id","msgId":"m-gi","senderStaffId":"staff-g",) +
      %("isInAtList":true,"msgtype":"text","text":{"content":"@bot int"}})
    )) || fail("expected int conversationType 2")
    group_int.conversation_type.should eq(2)
    group_int.peer.should eq("group:same-id")
  end

  it "skips group non-@ / missing ids / unsupported msgtype / invalid shapes" do
    skipped = [
      %({"conversationType":2,"conversationId":"g-1","msgId":"m-skip","senderStaffId":"s-1","msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":2,"conversationId":"g-1","msgId":"m-skip","senderStaffId":"s-1","isInAtList":false,"msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":2,"msgId":"m-skip","senderStaffId":"s-1","isInAtList":true,"msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":1,"senderStaffId":"s-1","msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":1,"msgId":"","senderStaffId":"s-1","msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":1,"msgId":"m-skip","msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":3,"msgId":"m-skip","senderStaffId":"s-1","msgtype":"text","text":{"content":"hi"}}),
      %({"msgId":"m-skip","senderStaffId":"s-1","msgtype":"text","text":{"content":"hi"}}),
      %({"conversationType":1,"msgId":"m-skip","senderStaffId":"s-1","msgtype":"picture","text":{"content":"hi"}}),
      %({"conversationType":1,"msgId":"m-skip","senderStaffId":"s-1","msgtype":"text","text":{"content":"   "}}),
    ]
    skipped.each do |payload|
      Dk.normalize_inbound("acc", JSON.parse(payload)).should be_nil
    end
    Dk.normalize_inbound("acc", JSON.parse("[]")).should be_nil
  end

  it "extracts content from text.content with markdown / top-level fallbacks" do
    dk_content(%("msgtype":"text","text":{"content":"from text"},"markdown":{"text":"from md"})).should eq("from text")
    dk_content(%("msgtype":"markdown","markdown":{"title":"t","text":"## md"})).should eq("## md")
    dk_content(%("msgtype":"markdown","markdown":{"content":"md content"})).should eq("md content")
    dk_content(%("msgtype":"markdown","markdown":{"text":"","content":"md fallback"})).should eq("md fallback")
    dk_content(%("msgtype":"text","content":"top-level content")).should eq("top-level content")
    dk_content(%("msgtype":"TEXT","text":{"content":"case-insensitive"})).should eq("case-insensitive")
    dk_content(%("text":{"content":"msgtype omitted"})).should eq("msgtype omitted")
  end

  it "parses sessionWebhookExpiredTime from integer or numeric string; non-numeric is nil" do
    int_expiry = dk_normalize(%("text":{"content":"hi"},"sessionWebhookExpiredTime":1700000000123)) || fail("expected int expiry")
    int_expiry.session_webhook_expired_time.should eq(1_700_000_000_123_i64)

    str_expiry = dk_normalize(%("text":{"content":"hi"},"sessionWebhookExpiredTime":"1700000000456")) || fail("expected string expiry")
    str_expiry.session_webhook_expired_time.should eq(1_700_000_000_456_i64)

    bad_expiry = dk_normalize(%("text":{"content":"hi"},"sessionWebhookExpiredTime":"not-a-number")) || fail("expected bad expiry")
    bad_expiry.session_webhook_expired_time.should be_nil
  end

  it "event_id is dingtalk:<account>:<msgId>" do
    Dk.event_id("main", "msg:42").should eq("dingtalk:main:msg:42")
  end

  it "ping ACK: code 200, matching messageId, and data JSON carrying opaque" do
    opaque = JSON.parse(%({"opaque":"op-123"}))["opaque"]?
    frame = Dk.ping_ack("ping-1", opaque)
    parsed = JSON.parse(frame)
    parsed["code"].as_i.should eq(200)
    parsed["message"].as_s.should eq("OK")
    headers = parsed["headers"].as_h
    headers["messageId"].as_s.should eq("ping-1")
    headers["contentType"].as_s.should eq("application/json")
    dk_ack_data(frame)["opaque"].as_s.should eq("op-123")
    frame.should_not contain("sessionWebhook")
    frame.should_not contain("clientSecret")
    frame.should_not contain("client_secret")
    frame.should_not contain("accessToken")

    object_opaque = JSON.parse(%({"opaque":{"nonce":"n1"}}))["opaque"]?
    dk_ack_data(Dk.ping_ack("ping-2", object_opaque))["opaque"]["nonce"].as_s.should eq("n1")

    dk_ack_data(Dk.ping_ack("ping-3", nil))["opaque"].as_s.should eq("")
  end

  it "callback ACK: code 200, matching messageId, data response null" do
    frame = Dk.callback_ack("cb-1")
    parsed = JSON.parse(frame)
    parsed["code"].as_i.should eq(200)
    parsed["headers"]["messageId"].as_s.should eq("cb-1")
    parsed["headers"]["contentType"].as_s.should eq("application/json")
    response = dk_ack_data(frame)
    response.as_h.has_key?("response").should be_true
    response["response"].raw.should be_nil
    frame.should_not contain("sessionWebhook")
    frame.should_not contain("clientSecret")
    frame.should_not contain("accessToken")
  end

  it "wss_url accepts both official hosts, preserves query, encodes ticket" do
    Dk.wss_url("wss://wss-open-connection.dingtalk.com/connect", "t 1/+&=")
      .should eq("wss://wss-open-connection.dingtalk.com/connect?ticket=t+1%2F%2B%26%3D")
    Dk.wss_url("wss://wss-api.dingtalk.com/connect?foo=bar", "ticket-2")
      .should eq("wss://wss-api.dingtalk.com/connect?foo=bar&ticket=ticket-2")
    Dk.wss_url("wss://WSS-API.DINGTALK.COM/connect", "x")
      .should eq("wss://WSS-API.DINGTALK.COM/connect?ticket=x")
    Dk.wss_url("wss://wss-api.dingtalk.com:443/connect", "x")
      .should eq("wss://wss-api.dingtalk.com:443/connect?ticket=x")
  end

  it "wss_url rejects non-wss, non-official, userinfo, port and fragment without echoing input" do
    rejected = [
      "http://wss-api.dingtalk.com/connect",
      "ws://wss-api.dingtalk.com/connect",
      "wss://evil.example/connect",
      "wss://wss-api.dingtalk.com.evil.example/connect",
      "wss://user:pass@wss-api.dingtalk.com/connect",
      "wss://wss-api.dingtalk.com:8443/connect",
      "wss://wss-api.dingtalk.com/connect#fragment",
      "not-a-url",
    ]
    rejected.each do |endpoint|
      error = expect_raises(Dk::EndpointNotAllowedError) { Dk.wss_url(endpoint, "secret-ticket") }
      error.message.to_s.should_not contain("evil")
      error.message.to_s.should_not contain("secret-ticket")
      error.message.to_s.should_not contain(endpoint)
    end
  end

  it "wss_url rejects missing ticket with StreamOpenError" do
    error = expect_raises(Dk::StreamOpenError) do
      Dk.wss_url("wss://wss-api.dingtalk.com/connect", "")
    end
    error.message.to_s.should contain("ticket missing")
    error.should_not be_a(Dk::EndpointNotAllowedError)
  end
end
