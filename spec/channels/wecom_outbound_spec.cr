# 企微 app-callback 生产接线（M8.1-WP2 #232）：XML 密文信封入站 + message/send
# 出站（TokenProvider 注入、agentid、幂等键透传、60020 typed error）。
require "spec"
require "http"
require "json"
require "file_utils"
require "../../src/channels/wecom/app_callback"
require "../../src/channels/common/token_provider"
require "../../src/platform/store/store"
require "../../src/platform/bus/bus"
require "../../src/platform/config/loader"

module Sebas
  WECOM_OUT_TOKEN   = "out-token"
  WECOM_OUT_AES_KEY = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq"
  WECOM_OUT_CORPID  = "corp-out"
  WECOM_OUT_SECRET  = "out-secret"

  # 企微 API mock：gettoken + message/send；send_response 可替换以模拟错误码。
  class WecomApiStub
    getter send_bodies = [] of String
    getter idempotency_headers = [] of String?
    getter token_requests = 0
    property send_response : String

    def initialize(@send_response : String = %({"errcode":0,"errmsg":"ok","msgid":"m-1"}))
      server = HTTP::Server.new do |ctx|
        case ctx.request.path
        when "/cgi-bin/gettoken"
          @token_requests += 1
          ctx.response.content_type = "application/json"
          ctx.response.print(%({"errcode":0,"access_token":"tok-1","expires_in":7200}))
        when "/cgi-bin/message/send"
          @send_bodies << (ctx.request.body.try(&.gets_to_end) || "")
          @idempotency_headers << ctx.request.headers["X-Idempotency-Key"]?
          ctx.response.content_type = "application/json"
          ctx.response.print(@send_response)
        else
          ctx.response.status_code = 404
        end
      end
      address = server.bind_tcp("127.0.0.1", 0)
      @port = address.port
      @server = server
      @closed = false
      spawn do
        server.listen
      rescue
        # 测试可能在 listen 前就 close（快例），此时静默收尾即可。
      end
    end

    def url : String
      "http://127.0.0.1:#{@port}"
    end

    def close : Nil
      return if @closed
      @closed = true
      @server.close
    end

    @server : HTTP::Server
    @port : Int32
    @closed : Bool
  end

  module WecomOutboundHelpers
    def self.build_adapter(store, stub : WecomApiStub, with_provider : Bool = true)
      account = Platform::Config::WecomAccount.from_yaml(<<-YAML)
        id: #{WECOM_OUT_CORPID}
        mode: app-callback
        callback_path: /msg
        api_base_url: #{stub.url}
        credentials:
          corpid: #{WECOM_OUT_CORPID}
          agentid: 1000002
          token: #{WECOM_OUT_TOKEN}
          aes_key: #{WECOM_OUT_AES_KEY}
          secret: #{WECOM_OUT_SECRET}
        YAML
      bus = Platform::Bus::Bus.new(16)
      adapter = Channels::Wecom::WecomCallbackAdapter.new(account, bus, store)
      if with_provider
        adapter.with_token_provider(
          Channels::Common::WecomTokenProvider.new(WECOM_OUT_CORPID, WECOM_OUT_SECRET, stub.url))
      end
      {adapter, bus}
    end

    def self.post(body : String, signature : String, content_type : String = "text/xml") : HTTP::Request
      HTTP::Request.new("POST",
        "/cb/wecom/#{WECOM_OUT_CORPID}/msg?msg_signature=#{signature}&timestamp=1700000000&nonce=n1",
        body: body, headers: HTTP::Headers{"Content-Type" => content_type})
    end
  end

  describe "wecom app-callback wiring (M8.1-WP2 #232)" do
    it "parses the XML cipher envelope: decrypt → dedupe by msgid → bus" do
      dir = Path[Dir.tempdir, "sebas-wecom-out", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      stub = WecomApiStub.new
      adapter, bus = WecomOutboundHelpers.build_adapter(store, stub)
      crypto = Channels::Wecom::WecomCrypto.new(WECOM_OUT_TOKEN, WECOM_OUT_AES_KEY, WECOM_OUT_CORPID)

      inner = %(<xml><msgid>9001</msgid><from>userid:li</from><text>xml envelope</text></xml>)
      encrypt = crypto.encrypt(inner, WECOM_OUT_CORPID)
      outer = %(<xml><ToUserName>#{WECOM_OUT_CORPID}</ToUserName><Encrypt><![CDATA[#{encrypt}]]></Encrypt></xml>)
      signature = crypto.signature("1700000000", "n1", encrypt)

      result = adapter.handle_callback(WecomOutboundHelpers.post(outer, signature))
      result.status.should eq(200)
      event = bus.receive?(2.seconds)
      event.should be_a(Platform::Bus::InboundMessage)
      event.as(Platform::Bus::InboundMessage).content.should eq("xml envelope")

      # 企微重试（同 msgid 再投）：200 但不二投
      adapter.handle_callback(WecomOutboundHelpers.post(outer, signature)).status.should eq(200)
      bus.receive?(300.milliseconds).should be_nil

      store.close
      bus.close
      stub.close
      FileUtils.rm_rf(dir)
    end

    it "sends via message/send with agentid, touser and idempotency header; token cached" do
      dir = Path[Dir.tempdir, "sebas-wecom-out", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      stub = WecomApiStub.new
      adapter, bus = WecomOutboundHelpers.build_adapter(store, stub)

      result = adapter.send("userid:li", "hello outbound", "send:wecom:#{WECOM_OUT_CORPID}:userid:li:1")
      result.ok?.should be_true
      result.message_id.should eq("m-1")
      body = stub.send_bodies.first
      body.should contain(%("agentid":1000002))
      body.should contain(%("touser":"userid:li"))
      body.should contain(%("content":"hello outbound"))
      stub.idempotency_headers.first.should eq("send:wecom:#{WECOM_OUT_CORPID}:userid:li:1")
      stub.token_requests.should eq(1)

      # 第二次发送复用缓存 token（不再 gettoken）
      adapter.send("userid:li", "again", nil).ok?.should be_true
      stub.token_requests.should eq(1)

      store.close
      bus.close
      stub.close
      FileUtils.rm_rf(dir)
    end

    it "maps errcode 60020 (untrusted IP) to a typed error with account id, never secret" do
      dir = Path[Dir.tempdir, "sebas-wecom-out", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      stub = WecomApiStub.new(%({"errcode":60020,"errmsg":"not allow to access from your ip"}))
      adapter, bus = WecomOutboundHelpers.build_adapter(store, stub)

      result = adapter.send("userid:li", "blocked", nil)
      result.ok?.should be_false
      result.error.to_s.should contain("60020")
      result.error.to_s.should contain(WECOM_OUT_CORPID)
      result.error.to_s.should_not contain(WECOM_OUT_SECRET)

      store.close
      bus.close
      stub.close
      FileUtils.rm_rf(dir)
    end

    it "invalidates the token on 42001 and refetches on the next send" do
      dir = Path[Dir.tempdir, "sebas-wecom-out", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      stub = WecomApiStub.new(%({"errcode":42001,"errmsg":"access_token expired"}))
      adapter, bus = WecomOutboundHelpers.build_adapter(store, stub)

      first = adapter.send("userid:li", "x", nil)
      first.ok?.should be_false
      first.error.to_s.should contain("42001")

      stub.send_response = %({"errcode":0,"errmsg":"ok","msgid":"m-2"})
      second = adapter.send("userid:li", "x", nil)
      second.ok?.should be_true
      stub.token_requests.should eq(2)

      store.close
      bus.close
      stub.close
      FileUtils.rm_rf(dir)
    end

    it "fails loud when no token provider is injected" do
      dir = Path[Dir.tempdir, "sebas-wecom-out", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      stub = WecomApiStub.new
      adapter, bus = WecomOutboundHelpers.build_adapter(store, stub, with_provider: false)

      result = adapter.send("userid:li", "x", nil)
      result.ok?.should be_false
      result.error.to_s.should contain("token provider not configured")

      store.close
      bus.close
      stub.close
      FileUtils.rm_rf(dir)
    end
  end
end
