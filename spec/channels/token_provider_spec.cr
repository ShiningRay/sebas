require "spec"
require "http/server"
require "../../src/channels/common/token_provider"

# 假 token 服务器：记录调用次数并按脚本应答（顶层助手；describe 块内不能声明 def）
def with_token_server(script : Array(String), &) : Nil
  calls = Atomic(Int32).new(0)
  server = HTTP::Server.new do |ctx|
    idx = calls.add(1)
    ctx.response.content_type = "application/json"
    ctx.response.print(script[Math.min(idx, script.size - 1)])
  end
  addr = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  begin
    yield addr.port, -> { calls.get }
  ensure
    server.close
  end
end

module Sebas
  describe "channel token providers (M1-WP3)" do
    it "fetches wecom gettoken and caches within validity (重复获取返回相同 token)" do
      with_token_server([
        %({"errcode":0,"errmsg":"ok","access_token":"tok-1","expires_in":7200}),
      ]) do |port, calls|
        provider = Channels::Common::WecomTokenProvider.new("corp", "secret", base_url: "http://127.0.0.1:#{port}")
        token = provider.token
        token.value.should eq("tok-1")
        token.expires_at.should be > Time.utc + 1.hours
        provider.token.value.should eq("tok-1")
        calls.call.should eq(1) # 缓存命中：仅一次网络获取
        provider.invalidate     # 失效重取（§14 M1 验收第 3 条的前半）
        provider.token.value.should eq("tok-1")
        calls.call.should eq(2)
      end
    end

    it "非 2xx 非 JSON body typed 报错（带状态码，不抛裸 JSON::ParseException）" do
      # 2026-12-18 真机实证：旧路径 404 body "404 page not found" 会让裸
      # JSON.parse 抛 Unexpected char 'p'，无状态码不可诊断。
      [:lark, :wecom].each do |kind|
        calls = Atomic(Int32).new(0)
        server = HTTP::Server.new do |ctx|
          calls.add(1)
          ctx.response.status_code = 404
          ctx.response.content_type = "text/plain"
          ctx.response.print("404 page not found")
        end
        addr = server.bind_tcp("127.0.0.1", 0)
        spawn { server.listen }
        begin
          provider = if kind == :lark
                       Channels::Common::LarkTokenProvider.new("app", "secret", base_url: "http://127.0.0.1:#{addr.port}")
                     else
                       Channels::Common::WecomTokenProvider.new("corp", "secret", base_url: "http://127.0.0.1:#{addr.port}")
                     end
          error = expect_raises(Channels::Common::TokenFetchError) { provider.token }
          error.message.to_s.should contain("http 404")
          calls.get.should eq(1)
        ensure
          server.close
        end
      end
    end

    it "fails typed on wecom errcode" do
      with_token_server([%({"errcode":40001,"errmsg":"invalid credential"})]) do |port, _|
        provider = Channels::Common::WecomTokenProvider.new("corp", "bad", base_url: "http://127.0.0.1:#{port}")
        expect_raises(Channels::Common::TokenFetchError, /40001/) do
          provider.token
        end
      end
    end

    it "lark token 请求带 /open-apis 前缀（真实端点无前缀 404，2026-12-18 实证回归闸）" do
      paths = [] of String
      server = HTTP::Server.new do |ctx|
        paths << ctx.request.path
        ctx.response.content_type = "application/json"
        ctx.response.print(%({"code":0,"msg":"ok","tenant_access_token":"t-path","expire":7200}))
      end
      addr = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      begin
        provider = Channels::Common::LarkTokenProvider.new("app", "secret", base_url: "http://127.0.0.1:#{addr.port}")
        provider.token.value.should eq("t-path")
        paths.should eq(["/open-apis/auth/v3/tenant_access_token/internal"])
      ensure
        server.close
      end
    end

    it "fetches lark tenant_access_token and caches within validity" do
      with_token_server([
        %({"code":0,"msg":"ok","tenant_access_token":"t-abc","expire":7200}),
      ]) do |port, calls|
        provider = Channels::Common::LarkTokenProvider.new("app", "secret", base_url: "http://127.0.0.1:#{port}")
        provider.token.value.should eq("t-abc")
        provider.token.value.should eq("t-abc")
        calls.call.should eq(1) # 有效期内缓存命中
      end
    end

    it "renews early when lark expire is shorter than the refresh buffer" do
      with_token_server([
        %({"code":0,"msg":"ok","tenant_access_token":"t-1","expire":600}),
        %({"code":0,"msg":"ok","tenant_access_token":"t-2","expire":600}),
      ]) do |port, calls|
        provider = Channels::Common::LarkTokenProvider.new("app", "secret", base_url: "http://127.0.0.1:#{port}")
        provider.token.expires_at.should be < Time.utc + 11.minutes # 以 expires_in 为准勿硬编码
        provider.token.value.should eq("t-2")                       # 剩余 10min < 30min buffer → 提前刷新
        calls.call.should eq(2)
      end
    end

    it "fails typed on lark error code" do
      with_token_server([%({"code":10003,"msg":"invalid app_id"})]) do |port, _|
        provider = Channels::Common::LarkTokenProvider.new("bad", "x", base_url: "http://127.0.0.1:#{port}")
        expect_raises(Channels::Common::TokenFetchError, /10003/) do
          provider.token
        end
      end
    end

    it "support refresh-buffer based early renewal (提前刷新)" do
      calls = Atomic(Int32).new(0)
      provider = Channels::Common::CachedTokenProvider.new(refresh_buffer: 30.minutes) do
        calls.add(1)
        Channels::Common::Token.new("t#{calls.get}", Time.utc + 20.minutes) # 剩余 < buffer → 提前刷新
      end
      provider.token.value.should eq("t1")
      provider.token.value.should eq("t2") # 临期提前刷新，非等过期
      calls.get.should eq(2)
    end

    # ---- 只读快照（M8.8-WP2 #847，accounts.status §4.1）----

    it "static provider reports not_applicable without a fake expiry" do
      provider = Channels::Common::StaticTokenProvider.new("secret")
      snapshot = provider.snapshot
      snapshot.state.should eq("not_applicable")
      snapshot.expires_at.should be_nil
    end

    it "cached provider snapshot reads the cache without triggering a refresh" do
      calls = Atomic(Int32).new(0)
      provider = Channels::Common::CachedTokenProvider.new(refresh_buffer: 30.minutes) do
        calls.add(1)
        Channels::Common::Token.new("t", Time.utc + 2.hours) # 充分有效
      end
      # 从未刷新过：unknown（不造示意值）
      provider.snapshot.state.should eq("unknown")
      provider.snapshot.expires_at.should be_nil
      calls.get.should eq(0) # 快照不触发 fetch

      provider.token # 建缓存
      snapshot = provider.snapshot
      snapshot.state.should eq("valid")
      snapshot.expires_at.should_not be_nil
      calls.get.should eq(1) # 快照仍不消耗获取次数

      # 查询无副作用口径：重复快照稳定
      provider.snapshot.state.should eq("valid")
      calls.get.should eq(1)
    end

    it "cached provider snapshot maps expiring / expired against the 30min buffer" do
      expiring = Channels::Common::CachedTokenProvider.new(refresh_buffer: 30.minutes) do
        Channels::Common::Token.new("t", Time.utc + 10.minutes) # 剩余 < buffer → expiring
      end
      expiring.token # 建缓存
      expiring.snapshot.state.should eq("expiring")
      expiring.snapshot.expires_at.should_not be_nil

      expired = Channels::Common::CachedTokenProvider.new(refresh_buffer: 30.minutes) do
        Channels::Common::Token.new("t", Time.utc - 1.minutes) # 已过线 → expired
      end
      expired.token
      snapshot = expired.snapshot
      snapshot.state.should eq("expired")
      snapshot.expires_at.should_not be_nil
    end

    it "feeds the account event ring on refresh success / failure (observes)" do
      ring = Channels::Common::ACCOUNT_EVENTS
      probe_id = "spec-#{Random::Secure.hex(4)}"
      with_token_server([
        %({"code":0,"msg":"ok","tenant_access_token":"t-ok","expire":7200}),
        %({"code":10003,"msg":"invalid app_id"}),
      ]) do |port, _|
        provider = Channels::Common::LarkTokenProvider.new("app", "secret", base_url: "http://127.0.0.1:#{port}")
        provider.observes("lark", probe_id)
        provider.token # 刷新成功
        ring.last_error("lark", probe_id).should be_nil
        ring.last_success_at("lark", probe_id).should_not be_nil

        provider.invalidate
        expect_raises(Channels::Common::TokenFetchError) { provider.token } # 刷新失败
        error = ring.last_error("lark", probe_id) || raise("refresh failure not recorded")
        error.operation.should eq("token_refresh")
        error.message.to_s.should_not contain("secret") # 摘要不含凭据
      ensure
        ring.clear("lark", probe_id)
      end
    end
  end
end
