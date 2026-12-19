# spec-external-ok: 0.0.0.0 是「形似环回实非环回」redirect_uri 拒绝用例的边界样本（只校验主机判定，零请求），白名单无等价替代（#855）
require "spec"
require "json"
require "file_utils"
require "../../src/mcp/auth/manager"
require "../../src/mcp/auth/callback"
require "../../src/platform/keys/mcp_token_store"

private class MemorySecretStore < Sebas::Mcp::Auth::SecretStore
  getter entries = {} of String => String

  def get(ref : Sebas::Mcp::Auth::TokenRef) : String?
    @entries[ref.to_s]?
  end

  def set(ref : Sebas::Mcp::Auth::TokenRef, value : String) : Nil
    @entries[ref.to_s] = value
  end

  def delete(ref : Sebas::Mcp::Auth::TokenRef) : Nil
    @entries.delete(ref.to_s)
  end
end

private class FakeTokenEndpoint < Sebas::Mcp::Auth::TokenEndpoint
  getter forms = [] of String

  def initialize(@responses : Array(JSON::Any))
  end

  def post(form : String) : JSON::Any
    @forms << form
    @responses.shift? || JSON.parse("{}")
  end
end

private def protected_meta(resource = "https://mcp.example.com/rpc",
                           servers = ["https://as.example.com"]) : Sebas::Mcp::Auth::ProtectedResourceMetadata
  Sebas::Mcp::Auth::ProtectedResourceMetadata.new(resource, servers, ["mcp:read"])
end

private def auth_server(issuer = "https://as.example.com",
                        methods = ["S256"]) : Sebas::Mcp::Auth::AuthorizationServerMetadata
  Sebas::Mcp::Auth::AuthorizationServerMetadata.new(
    issuer,
    "https://as.example.com/authorize",
    "https://as.example.com/token",
    methods,
  )
end

private def ref(issuer = "https://as.example.com",
                resource = "https://mcp.example.com/rpc") : Sebas::Mcp::Auth::TokenRef
  Sebas::Mcp::Auth::TokenRef.build("github", issuer, resource)
end

private def bundle(access = "access-secret", refresh = "refresh-secret",
                   expires_at : Time? = nil,
                   issuer = "https://as.example.com",
                   resource = "https://mcp.example.com/rpc") : Sebas::Mcp::Auth::TokenBundle
  Sebas::Mcp::Auth::TokenBundle.new(access, issuer, resource, refresh, expires_at)
end

private def flow(endpoint : Sebas::Mcp::Auth::TokenEndpoint,
                 states = Sebas::Mcp::Auth::StateRegistry.new) : Sebas::Mcp::Auth::Flow
  Sebas::Mcp::Auth::Flow.new(auth_server(), protected_meta(), "client-1", "http://127.0.0.1:1455/callback", endpoint, states)
end

describe "MCP OAuth 2.1（#466）" do
  describe "metadata 校验" do
    it "resource 与端点不符时拒绝" do
      expect_raises(Sebas::Mcp::Auth::MetadataError, "resource 与端点不符") do
        protected_meta(resource: "https://evil.example.com/rpc").validate!("https://mcp.example.com/rpc")
      end
    end

    it "authorization_servers 为空时拒绝" do
      expect_raises(Sebas::Mcp::Auth::MetadataError, "authorization_servers 不能为空") do
        protected_meta(servers: [] of String).validate!("https://mcp.example.com/rpc")
      end
    end

    it "授权服务器未声明 S256 时拒绝" do
      expect_raises(Sebas::Mcp::Auth::MetadataError, "未声明 S256") { auth_server(methods: ["plain"]).validate! }
    end

    it "非 https 授权端点拒绝（环回除外）" do
      bad = Sebas::Mcp::Auth::AuthorizationServerMetadata.new(
        "https://as.example.com", "http://as.example.com/authorize",
        "https://as.example.com/token", ["S256"],
      )
      expect_raises(Sebas::Mcp::Auth::MetadataError, "必须使用 https") { bad.validate! }
    end
  end

  describe "PKCE 与 state" do
    it "challenge 是 verifier 的 S256 base64url" do
      verifier = Sebas::Mcp::Auth::Pkce.verifier
      verifier.size.should eq(43)
      expected = Digest::SHA256.base64digest(verifier).tr("+/", "-_").chomp("=")
      Sebas::Mcp::Auth::Pkce.challenge(verifier).should eq(expected)
      Sebas::Mcp::Auth::Pkce.challenge(verifier).should_not contain("=")
    end

    it "state 一次性消费" do
      states = Sebas::Mcp::Auth::StateRegistry.new
      state = states.issue("client-1", "https://mcp.example.com/rpc", "verifier-1")
      states.consume(state, "client-1", "https://mcp.example.com/rpc").should eq("verifier-1")
      expect_raises(Sebas::Mcp::Auth::StateError, "无效或已使用") do
        states.consume(state, "client-1", "https://mcp.example.com/rpc")
      end
    end

    it "state 与 client/resource 不匹配时拒绝" do
      states = Sebas::Mcp::Auth::StateRegistry.new
      state = states.issue("client-1", "https://mcp.example.com/rpc", "verifier-1")
      expect_raises(Sebas::Mcp::Auth::StateError, "不匹配") do
        states.consume(state, "client-2", "https://mcp.example.com/rpc")
      end
      state2 = states.issue("client-1", "https://mcp.example.com/rpc", "verifier-2")
      expect_raises(Sebas::Mcp::Auth::StateError, "不匹配") do
        states.consume(state2, "client-1", "https://other.example.com/rpc")
      end
    end
  end

  describe "回调校验" do
    it "只接受环回 http 地址" do
      Sebas::Mcp::Auth::Callback.validate_redirect_uri!("http://127.0.0.1:1455/callback")
      Sebas::Mcp::Auth::Callback.validate_redirect_uri!("http://localhost:1455/callback")
      expect_raises(Sebas::Mcp::Auth::AuthError, "环回") do
        Sebas::Mcp::Auth::Callback.validate_redirect_uri!("https://127.0.0.1:1455/callback")
      end
      expect_raises(Sebas::Mcp::Auth::AuthError, "环回") do
        Sebas::Mcp::Auth::Callback.validate_redirect_uri!("http://0.0.0.0:1455/callback")
      end
    end

    it "iss 必须与授权服务器一致" do
      Sebas::Mcp::Auth::Callback.validate_issuer!("https://as.example.com/", "https://as.example.com")
      expect_raises(Sebas::Mcp::Auth::AuthError, "iss 与授权服务器不符") do
        Sebas::Mcp::Auth::Callback.validate_issuer!("https://evil.example.com", "https://as.example.com")
      end
      expect_raises(Sebas::Mcp::Auth::AuthError, "缺少 iss") do
        Sebas::Mcp::Auth::Callback.validate_issuer!(nil, "https://as.example.com")
      end
    end
  end

  describe "token_ref 与 vault 绑定" do
    it "ref 不透明且绑定 issuer/resource" do
      one = ref
      one.to_s.should match(/\Amcp:github:[0-9a-f]{16}\z/)
      one.to_s.should_not contain("as.example.com")
      ref(issuer: "https://other-as.example.com").digest.should_not eq(one.digest)
      ref(resource: "https://other.example.com/rpc").digest.should_not eq(one.digest)
      Sebas::Mcp::Auth::TokenRef.parse(one.to_s).digest.should eq(one.digest)
    end

    it "跨 AS / 资源保存或读回都拒绝" do
      store = Sebas::Mcp::Auth::TokenStore.new(MemorySecretStore.new)
      expect_raises(Sebas::Mcp::Auth::AuthError, "issuer 与期望不符") do
        store.save(ref, bundle(issuer: "https://other-as.example.com"))
      end
      expect_raises(Sebas::Mcp::Auth::AuthError, "resource 与期望不符") do
        store.save(ref, bundle(resource: "https://other.example.com/rpc"))
      end
    end

    it "vault 适配器按 ref 往返读写" do
      dir = Dir.tempdir
      file = File.join(dir, "mcp-vault-#{Random::Secure.hex(4)}.json")
      key = Random::Secure.random_bytes(32)
      vault = Sebas::Platform::Keys::EncryptedFileVault.new(Path[file], key)
      store = Sebas::Platform::Keys::McpTokenStore.new(vault)
      tokens = Sebas::Mcp::Auth::TokenStore.new(store)
      begin
        tokens.save(ref, bundle)
        tokens.load(ref).try(&.access_token).should eq("access-secret")
        tokens.delete(ref)
        tokens.load(ref).should be_nil
      ensure
        File.delete?(file)
      end
    end
  end

  describe "授权流程" do
    it "authorize_url 带 PKCE/resource/state，不含 verifier" do
      endpoint = FakeTokenEndpoint.new([] of JSON::Any)
      url, state = flow(endpoint).authorize_url("mcp:read")
      url.should contain("code_challenge_method=S256")
      url.should contain("resource=https%3A%2F%2Fmcp.example.com%2Frpc")
      url.should contain("state=#{state}")
      url.should_not contain("code_verifier")
    end

    it "exchange 提交 PKCE verifier 与 resource，并绑定 issuer" do
      endpoint = FakeTokenEndpoint.new([
        JSON.parse(%({"access_token":"at","refresh_token":"rt","expires_in":3600})),
      ])
      f = flow(endpoint)
      _, state = f.authorize_url
      state.should_not be_empty
      result = f.exchange(state, "code-1", "client-1", "https://mcp.example.com/rpc")
      result.access_token.should eq("at")
      result.issuer.should eq("https://as.example.com")
      form = endpoint.forms.last
      form.should contain("code_verifier=")
      form.should contain("grant_type=authorization_code")
      form.should contain("resource=https%3A%2F%2Fmcp.example.com%2Frpc")
    end

    it "刷新失败 fail-closed 且错误不泄漏令牌" do
      endpoint = FakeTokenEndpoint.new([
        JSON.parse(%({"error":"invalid_grant"})),
      ])
      f = flow(endpoint)
      error = expect_raises(Sebas::Mcp::Auth::AuthError, "invalid_grant") do
        f.refresh(bundle(expires_at: Time.utc - 1.hour))
      end
      error.message.to_s.should_not contain("refresh-secret")
    end

    it "过期令牌刷新成功后替换 vault 内容" do
      endpoint = FakeTokenEndpoint.new([
        JSON.parse(%({"access_token":"new-at","refresh_token":"new-rt","expires_in":3600})),
      ])
      f = flow(endpoint)
      secrets = MemorySecretStore.new
      store = Sebas::Mcp::Auth::TokenStore.new(secrets)
      store.save(ref, bundle(expires_at: Time.utc - 1.hour))
      manager = Sebas::Mcp::Auth::Manager.new(store, f)
      manager.token_for(ref).should eq("new-at")
      store.load(ref).try(&.access_token).should eq("new-at")
    end

    it "刷新失败时删除坏令牌（不拿旧令牌重试）" do
      endpoint = FakeTokenEndpoint.new([
        JSON.parse(%({"error":"invalid_grant"})),
      ])
      f = flow(endpoint)
      secrets = MemorySecretStore.new
      store = Sebas::Mcp::Auth::TokenStore.new(secrets)
      store.save(ref, bundle(expires_at: Time.utc - 1.hour))
      manager = Sebas::Mcp::Auth::Manager.new(store, f)
      expect_raises(Sebas::Mcp::Auth::AuthError) { manager.token_for(ref) }
      store.load(ref).should be_nil
    end
  end

  describe "秘密脱敏" do
    it "inspect 不包含令牌" do
      text = bundle.inspect
      text.should contain("issuer=")
      text.should_not contain("access-secret")
      text.should_not contain("refresh-secret")
    end
  end
end
