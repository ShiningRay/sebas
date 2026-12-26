require "spec"
require "json"
require "../../src/orchestration/notices/notices"

module Sebas
  describe "Notices::Delivery notice 载荷（M12.6-WP2 #1066）" do
    it "固定会话键/标记/正文首行与尾部标记，payload 字段闭集不含 from_agent" do
      broadcast = Orchestration::Notices::Broadcast.new(
        "bcast:deliv:1", "operator", "warning", "维护通知", "今晚升级存储",
        "operator", "2026-12-25T01:02:03Z", ["work"]
      )
      delivery = Orchestration::Notices::Delivery.build(broadcast, "work")

      delivery.delivery_id.should eq("notice:bcast:deliv:1:work")
      delivery.broadcast_id.should eq("bcast:deliv:1")
      delivery.agent_id.should eq("work")
      delivery.session_key.should eq("agent:work:internal:notice:system")
      delivery.channel_type.should eq("notice")
      delivery.account_id.should eq("internal")
      delivery.peer.should eq("system")
      delivery.kind.should eq("operator")
      delivery.severity.should eq("warning")
      delivery.title.should eq("维护通知")
      delivery.body.should eq("今晚升级存储")
      delivery.source.should eq("operator")
      delivery.created_at.should eq("2026-12-25T01:02:03Z")
      delivery.from_agent.should be_nil
      delivery.expect_reply.should be_false

      lines = delivery.content.lines
      lines.first.should eq("System notice (operator/warning): 维护通知")
      lines[1].should eq("今晚升级存储")
      lines.last.should eq("[notice: notice:bcast:deliv:1:work] [broadcast: bcast:deliv:1]")

      data = JSON.parse(delivery.payload).as_h
      data["channel_type"].as_s.should eq("notice")
      data["account_id"].as_s.should eq("internal")
      data["peer"].as_s.should eq("system")
      data["session_key"].as_s.should eq("agent:work:internal:notice:system")
      data["delivery_id"].as_s.should eq("notice:bcast:deliv:1:work")
      data["event_id"].as_s.should eq("notice:bcast:deliv:1:work")
      data["broadcast_id"].as_s.should eq("bcast:deliv:1")
      data["agent_id"].as_s.should eq("work")
      data["kind"].as_s.should eq("operator")
      data["severity"].as_s.should eq("warning")
      data["title"].as_s.should eq("维护通知")
      data["body"].as_s.should eq("今晚升级存储")
      data["source"].as_s.should eq("operator")
      data["created_at"].as_s.should eq("2026-12-25T01:02:03Z")
      data["content"].as_s.should eq(delivery.content)
      data["expect_reply"].as_bool.should be_false
      data.has_key?("from_agent").should be_false

      source = delivery.message_source
      source.channel.should eq("notice")
      source.account.should eq("internal")
      source.peer.should eq("system")
      source.tag.should contain("channel=notice account=internal peer=system")

      roundtrip = Orchestration::Notices::Delivery.from_payload(delivery.payload)
      roundtrip.should eq(delivery)
    end

    it "缺省标题省略标题但保留首行前缀；正文多行与 payload 解析兼容" do
      broadcast = Orchestration::Notices::Broadcast.new(
        "bcast:deliv:2", "account.health", "info", nil, "第一行\n第二行",
        "account.health", "2026-12-25T02:00:00Z", ["main"]
      )
      delivery = Orchestration::Notices::Delivery.build(broadcast, "main")
      lines = delivery.content.lines
      lines.first.should eq("System notice (account.health/info):")
      lines[1].should eq("第一行")
      lines[2].should eq("第二行")
      lines.last.should eq("[notice: notice:bcast:deliv:2:main] [broadcast: bcast:deliv:2]")
      JSON.parse(delivery.payload)["title"].raw.should be_nil
    end

    it "非法 UTF-8 与控制字符清理：标题单行、正文合法 UTF-8、标记不可被字段换行伪造" do
      invalid_body = String.new(Bytes[0x41_u8, 0xFF_u8, 0x42_u8])
      broadcast = Orchestration::Notices::Broadcast.new(
        "bcast:deliv:3", "operator", "critical", "标题\r\n带控制\x01", invalid_body,
        "operator", "2026-12-25T03:00:00Z", ["work"]
      )
      delivery = Orchestration::Notices::Delivery.build(broadcast, "work")
      delivery.content.valid_encoding?.should be_true
      delivery.payload.valid_encoding?.should be_true
      first = delivery.content.lines.first
      first.should eq("System notice (operator/critical): 标题 带控制")
      first.should_not contain("\r")
      first.should_not contain("\n")
      first.should_not contain("\x01")
      delivery.content.lines.last.should eq("[notice: notice:bcast:deliv:3:work] [broadcast: bcast:deliv:3]")
      delivery.content.should contain("A�B")
    end
  end
end
