# spec-external-ok: 本机 Gateway + 捕获 provider + NameLookup 注入查询器，无外部网络
require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

def sender_name_spec_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-sender-name-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

private class SenderNameCaptureProvider < ::Sebas::Providers::Provider
  getter seen_messages = [] of Array(::Sebas::Providers::Message)

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen_messages << messages
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

private def sender_name_lark_config : ::Sebas::Platform::Config::Config
  yaml = <<-YAML
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
    channels:
      lark:
        accounts:
          - id: lark-a
            allow_missing_credentials: true
            platform: feishu.cn
            receive: ws-longconn
            credentials: { app_id: a1 }
    agents:
      main: { model: fake/chat }
    bindings:
      - { channel: lark, account: lark-a, peer: "oc_group", agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

module Sebas
  describe "TranscriptMessages.enrich / 来源标记中的平台昵称" do
    it "只补副本：缓存命中写入 sender_name，原行与库内行不改写" do
      store = sender_name_spec_store
      begin
        key = "agent:main:lark-a:lark:oc_group"
        source = Platform::Bus::MessageSource.new("lark", "lark-a", "oc_group",
          conversation_type: "group", sender_id: "ou_alice")
        row = store.append_transcript(key, "user", "大家好", source: source)
        # 缓存新鲜度按当前时间构造，避免固定时间戳在 TTL 24h 后过期导致基线漂移。
        now = Time.utc
        store.memo_replace("name:v1:lark:lark-a:user:ou_alice",
          {name: "爱丽丝", fetched_at: now.to_rfc3339}.to_json)

        enriched = Agents::TranscriptMessages.enrich([row], store)
        enriched.size.should eq(1)
        enriched[0].id.should eq(row.id)
        enriched[0].content.should eq("大家好")
        enriched[0].source.try(&.sender_name).should eq("爱丽丝")
        enriched[0].source.try(&.sender_id).should eq("ou_alice")

        row.source.try(&.sender_name).should be_nil
        store.transcripts(key).first.source.try(&.sender_name).should be_nil
        Agents::TranscriptMessages.content_for(enriched[0]).lines.first
          .should contain(%(sender_name="爱丽丝"))
        Agents::TranscriptMessages.label(enriched[0]).should contain(%(sender_name="爱丽丝"))
        Agents::TranscriptMessages.content_for(row).lines.first.should_not contain("sender_name")
      ensure
        store.close
      end
    end

    it "已有 sender_name 不覆盖；无来源/发送者的行保持原样" do
      store = sender_name_spec_store
      begin
        key = "agent:main:lark-a:lark:oc_group"
        store.memo_replace("name:v1:lark:lark-a:user:ou_alice",
          {name: "缓存名", fetched_at: Time.utc.to_rfc3339}.to_json)
        kept = store.append_transcript(key, "user", "已有", source: Platform::Bus::MessageSource.new(
          "lark", "lark-a", "oc_group", conversation_type: "group", sender_id: "ou_alice",
          sender_name: "来源自带名"))
        agent_row = store.append_transcript(key, "agent", "回复")
        anonymous = store.append_transcript(key, "user", "匿名", source: Platform::Bus::MessageSource.new(
          "lark", "lark-a", "oc_group", conversation_type: "group"))

        Agents::TranscriptMessages.enrich([kept, agent_row, anonymous], store)
          .map { |row| row.source.try(&.sender_name) }.should eq(["来源自带名", nil, nil])
      ensure
        store.close
      end
    end

    it "未命中先回退 ID 并后台刷新；刷新完成后同会话下一条历史带上昵称" do
      store = sender_name_spec_store
      begin
        ::Sebas::Channels::NameLookup.reset_for_spec
        calls = [] of String
        ::Sebas::Channels::NameLookup.fetcher = ->(c : String, a : String, k : String, i : String) do
          calls << "#{c}:#{a}:#{k}:#{i}"
          "鲍勃"
        end
        key = "agent:main:lark-a:lark:oc_group"
        row = store.append_transcript(key, "user", "hi", source: Platform::Bus::MessageSource.new(
          "lark", "lark-a", "oc_group", conversation_type: "group", sender_id: "ou_bob"))

        Agents::TranscriptMessages.enrich([row], store)[0].source.try(&.sender_name).should be_nil
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true
        calls.should eq(["lark:lark-a:user:ou_bob"])
        Agents::TranscriptMessages.enrich([row], store)[0].source.try(&.sender_name).should eq("鲍勃")
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        store.close
      end
    end

    it "无可用查询的渠道（如 weixin）回退 ID，不落退避标记" do
      store = sender_name_spec_store
      begin
        ::Sebas::Channels::NameLookup.reset_for_spec
        key = "agent:main:wx-a:weixin:wxid_1"
        row = store.append_transcript(key, "user", "hi", source: Platform::Bus::MessageSource.new(
          "weixin", "wx-a", "wxid_1", conversation_type: "p2p", sender_id: "wxid_1"))
        Agents::TranscriptMessages.enrich([row], store)[0].source.try(&.sender_name).should be_nil
        store.memo_get("name-fail:v1:weixin:wx-a:user:wxid_1").should be_nil
      ensure
        store.close
      end
    end
  end

  describe "Gateway 会话历史里的发送者昵称（LLM 来源标记）" do
    it "首轮未命中先回退 ID，后台缓存后下一轮历史与后续轮次都带 sender_name" do
      dir = Path[Dir.tempdir, "sebas-sender-name-gateway", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      provider = SenderNameCaptureProvider.new("fake/chat", "ok")
      ::Sebas::Channels::NameLookup.reset_for_spec
      ::Sebas::Channels::NameLookup.fetcher = ->(_c : String, _a : String, _k : String, i : String) do
        i == "ou_alice" ? "爱丽丝" : "鲍勃"
      end
      gateway = ::Sebas::Platform::CLI::Gateway.new(sender_name_lark_config, dir) do |_agent, _key|
        provider
      end
      begin
        target = ::Sebas::Platform::Bus::ConversationTarget.new(
          channel_type: "lark", account_id: "lark-a", conversation_type: "group",
          conversation_id: "oc_group", sender_id: "ou_alice")
        first = target.to_inbound("evt-name-1", "first message")
        gateway.process_message(first)
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true

        second = ::Sebas::Platform::Bus::ConversationTarget.new(
          channel_type: "lark", account_id: "lark-a", conversation_type: "group",
          conversation_id: "oc_group", sender_id: "ou_bob").to_inbound("evt-name-2", "second message")
        gateway.process_message(second)
        ::Sebas::Channels::NameLookup.wait_idle(2.seconds).should be_true

        third = target.to_inbound("evt-name-3", "third message")
        gateway.process_message(third)

        first_turn = provider.seen_messages[0].select { |msg| msg.role == "user" }.map(&.content)
        first_turn.size.should eq(1)
        first_turn[0].should contain("sender=ou_alice")
        first_turn[0].should_not contain("sender_name=")

        second_turn = provider.seen_messages[1].select { |msg| msg.role == "user" }.map(&.content)
        second_turn.size.should eq(2)
        second_turn[0].should contain(%(sender_name="爱丽丝"))
        second_turn[1].should contain("sender=ou_bob")
        second_turn[1].should_not contain("sender_name=")

        third_turn = provider.seen_messages[2].select { |msg| msg.role == "user" }.map(&.content)
        third_turn.size.should eq(3)
        third_turn[0].should contain(%(sender_name="爱丽丝"))
        third_turn[1].should contain(%(sender_name="鲍勃"))
        third_turn[2].should contain(%(sender_name="爱丽丝"))

        key = Agents.session_key("main", "lark-a", "lark", "oc_group")
        gateway.store.transcripts(key).select { |row| row.role == "user" }
          .all? { |row| row.source.try(&.sender_name).nil? }.should be_true
      ensure
        ::Sebas::Channels::NameLookup.reset_for_spec
        gateway.shutdown
      end
    end
  end
end
