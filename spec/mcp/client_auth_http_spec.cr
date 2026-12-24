require "spec"
require "file_utils"
require "json"
require "../../src/mcp/client/runtime_snapshot"
require "../../src/platform/keys/mcp_token_store"
require "../../src/mcp/auth/client_token_ref"
require "../../src/mcp/auth/token_bundle"
require "../../src/mcp/auth/token_store"
require "./support/wp2_helpers"
require "./support/wp2_http_server"

module Sebas
  describe "MCP HTTP Client + Auth（M12-WP2 #1017）" do
    it "ClientTokenRef.bound_ref 以 alias 命中 slash vault 路径；缺令牌 fail-closed" do
      dir = Path[Dir.tempdir, "sebas-wp2-auth-ref-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      vault = Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
      store = Platform::Keys::McpTokenStore.new(vault)
      tokens = Mcp::Auth::TokenStore.new(store)
      ref = Mcp::Auth::ClientTokenRef.bound_ref("http", "alias1",
        "https://as.example.com", "https://mcp.example.com/rpc")
      ref.server_id.should eq("http")
      ref.digest.should eq("alias1")
      ref.issuer.should eq("https://as.example.com")
      ref.resource.should eq("https://mcp.example.com/rpc")
      bundle = Mcp::Auth::TokenBundle.new("access-1", "https://as.example.com",
        "https://mcp.example.com/rpc", refresh_token: "refresh-1")
      tokens.save(ref, bundle)
      store.get(ref).should_not be_nil
      tokens.load(ref).try(&.access_token).should eq("access-1")
      vault.get("mcp", "http", "alias1").should_not be_nil
    ensure
      File.delete?(dir / "secrets.vault") if dir
    end

    it "E4 HTTP 全链：测试注入环回例外、OAuth 绑定令牌、调用与脱敏" do
      server = Wp2HttpMcpServer.new(auth_required: true, valid_tokens: Set{"initial-token"})
      dir = Path[Dir.tempdir, "sebas-wp2-e4-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      vault = Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
      tokens = Mcp::Auth::TokenStore.new(Platform::Keys::McpTokenStore.new(vault))
      ref = Mcp::Auth::ClientTokenRef.bound_ref("http", "alias1", server.issuer, server.mcp_endpoint)
      tokens.save(ref, Mcp::Auth::TokenBundle.new("initial-token", server.issuer,
        server.mcp_endpoint, refresh_token: "refresh-0", expires_at: Time.utc + 1.hour))

      yaml = <<-YAML
        servers:
          http:
            transport: streamable-http
            url: #{server.mcp_endpoint.to_json}
            auth:
              mode: oauth
              client_id: client-1
              scopes: ["mcp:read"]
              token_ref: "mcp/http/alias1"
            timeout_ms: 3000
            max_response_bytes: 4096
        YAML
      options = Mcp::Client::Manager::Options.new
      options.vault = vault
      options.allow_loopback_http_for_tests = true
      options.initial_wait = 3.seconds
      options.auth_metadata["http"] = {server.protected_resource_metadata, server.auth_server_metadata}
      options.auth_token_endpoints["http"] = Mcp::Auth::HttpTokenEndpoint.new(server.token_endpoint_url,
        allow_loopback_http_for_tests: true, timeout: 3.seconds)
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        status = manager.server_status("http") || raise "missing status"
        status.state.should eq(Mcp::Client::ServerState::Ready)
        manager.remote_tools("http").map(&.tool.name).should eq(["echo"])
        server.missing_auth_requests.should eq(0)
        server.token_requests.should eq(0)

        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-e4-ctx", Random::Secure.hex(4)])
        tool = manager.projected_tools.find(&.name.==("mcp.http.echo")) || raise "missing echo"
        result = tool.run(Wp2Helpers.args, ctx)
        result.ok?.should be_true
        result.output.should eq("pong:echo")
        server.tool_calls.should eq(1)
        server.missing_auth_requests.should eq(0)
        record = manager.recent_calls(1).first
        record.status.should eq("completed")
        summary = record.summary_json
        summary.should_not contain("initial-token")
        summary.should_not contain("refresh-0")
        summary.should_not contain("pong:echo")
        status_json = (manager.server_status("http") || raise "missing status").to_h.to_json
        status_json.should_not contain("initial-token")
        status_json.should_not contain("refresh-0")
      ensure
        manager.stop
        store.try(&.close)
        server.close
        File.delete?(dir / "secrets.vault") if dir
      end
    end

    it "E4 生产默认配置无 allow_private：环回 HTTP 目标被护栏拒绝，零请求" do
      server = Wp2HttpMcpServer.new(auth_required: false)
      yaml = <<-YAML
        servers:
          http:
            transport: streamable-http
            url: #{server.mcp_endpoint.to_json}
            timeout_ms: 2000
        YAML
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 2.seconds
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      begin
        manager.start
        manager.wait_until_settled(2.seconds).should be_true
        status = manager.server_status("http") || raise "missing status"
        status.state.should eq(Mcp::Client::ServerState::Degraded)
        manager.remote_tools("http").should be_empty
        server.total_requests.should eq(0)
      ensure
        manager.stop
        server.close
      end
    end

    it "E4 metadata 发现 + 401 强制刷新一次后成功（不退化为无鉴权请求）" do
      server = Wp2HttpMcpServer.new(auth_required: true, valid_tokens: Set{"initial-token"})
      dir = Path[Dir.tempdir, "sebas-wp2-401-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      vault = Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
      tokens = Mcp::Auth::TokenStore.new(Platform::Keys::McpTokenStore.new(vault))
      ref = Mcp::Auth::ClientTokenRef.bound_ref("http", "alias1", server.issuer, server.mcp_endpoint)
      tokens.save(ref, Mcp::Auth::TokenBundle.new("initial-token", server.issuer,
        server.mcp_endpoint, refresh_token: "refresh-0", expires_at: Time.utc + 1.hour))

      yaml = <<-YAML
        servers:
          http:
            transport: streamable-http
            url: #{server.mcp_endpoint.to_json}
            auth:
              mode: oauth
              client_id: client-1
              scopes: ["mcp:read"]
              token_ref: "mcp/http/alias1"
            timeout_ms: 3000
        YAML
      options = Mcp::Client::Manager::Options.new
      options.vault = vault
      options.allow_loopback_http_for_tests = true
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.server_status("http").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        server.rotate_on_tool_call = true
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-401-ctx", Random::Secure.hex(4)])
        tool = manager.projected_tools.find(&.name.==("mcp.http.echo")) || raise "missing echo"
        result = tool.run(Wp2Helpers.args, ctx)
        result.ok?.should be_true
        result.output.should eq("pong:echo")
        server.token_requests.should eq(1)
        server.token_forms.last.should contain("grant_type=refresh_token")
        server.unauthorized_requests.should eq(1)
        server.missing_auth_requests.should eq(0)
        server.seen_auth_headers.last.should eq("Bearer refreshed-token-1")
        manager.recent_calls(1).first.status.should eq("completed")
      ensure
        manager.stop
        store.try(&.close)
        server.close
        File.delete?(dir / "secrets.vault") if dir
      end
    end

    it "E4 401 刷新失败：degrades、不无鉴权重试、错误与记录不含秘密" do
      server = Wp2HttpMcpServer.new(auth_required: true, valid_tokens: Set{"initial-token"})
      dir = Path[Dir.tempdir, "sebas-wp2-authfail-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      vault = Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
      tokens = Mcp::Auth::TokenStore.new(Platform::Keys::McpTokenStore.new(vault))
      ref = Mcp::Auth::ClientTokenRef.bound_ref("http", "alias1", server.issuer, server.mcp_endpoint)
      tokens.save(ref, Mcp::Auth::TokenBundle.new("initial-token", server.issuer,
        server.mcp_endpoint, refresh_token: "refresh-0", expires_at: Time.utc + 1.hour))

      yaml = <<-YAML
        servers:
          http:
            transport: streamable-http
            url: #{server.mcp_endpoint.to_json}
            auth:
              mode: oauth
              client_id: client-1
              token_ref: "mcp/http/alias1"
            timeout_ms: 3000
        YAML
      options = Mcp::Client::Manager::Options.new
      options.vault = vault
      options.allow_loopback_http_for_tests = true
      options.initial_wait = 3.seconds
      options.auth_metadata["http"] = {server.protected_resource_metadata, server.auth_server_metadata}
      options.auth_token_endpoints["http"] = Mcp::Auth::HttpTokenEndpoint.new(server.token_endpoint_url,
        allow_loopback_http_for_tests: true, timeout: 3.seconds)
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        server.token_endpoint_failure = true
        server.rotate_on_tool_call = true
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-authfail-ctx", Random::Secure.hex(4)])
        tool = manager.projected_tools.find(&.name.==("mcp.http.echo")) || raise "missing echo"
        result = tool.run(Wp2Helpers.args, ctx)
        result.ok?.should be_false
        result.code.should eq("mcp_auth_failed")
        result.category.should eq(Tools::ErrorCategory::Permanent)
        error_text = result.error || ""
        error_text.should_not contain("initial-token")
        error_text.should_not contain("refresh-0")
        error_text.should_not contain("invalid_grant")
        record = manager.recent_calls(1).first
        record.status.should eq("failed")
        record.error_code.should eq("auth_failed")
        server.missing_auth_requests.should eq(0)
        server.tool_calls.should eq(0)
        manager.server_status("http").try(&.state).should eq(Mcp::Client::ServerState::Degraded)
      ensure
        manager.stop
        store.try(&.close)
        server.close
        File.delete?(dir / "secrets.vault") if dir
      end
    end

    it "E4 缺失令牌：不发无鉴权请求，起步 degraded" do
      server = Wp2HttpMcpServer.new(auth_required: true)
      yaml = <<-YAML
        servers:
          http:
            transport: streamable-http
            url: #{server.mcp_endpoint.to_json}
            auth:
              mode: oauth
              client_id: client-1
              token_ref: "mcp/http/missing"
            timeout_ms: 2000
        YAML
      dir = Path[Dir.tempdir, "sebas-wp2-notoken-#{Random::Secure.hex(4)}"]
      FileUtils.mkdir_p(dir)
      vault = Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
      options = Mcp::Client::Manager::Options.new
      options.vault = vault
      options.allow_loopback_http_for_tests = true
      options.initial_wait = 2.seconds
      options.auth_metadata["http"] = {server.protected_resource_metadata, server.auth_server_metadata}
      options.auth_token_endpoints["http"] = Mcp::Auth::HttpTokenEndpoint.new(server.token_endpoint_url,
        allow_loopback_http_for_tests: true, timeout: 2.seconds)
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      begin
        manager.start
        manager.wait_until_settled(2.seconds).should be_true
        manager.server_status("http").try(&.state).should eq(Mcp::Client::ServerState::Degraded)
        server.total_requests.should eq(0)
        server.missing_auth_requests.should eq(0)
      ensure
        manager.stop
        server.close
        File.delete?(dir / "secrets.vault") if dir
      end
    end

    it "E9 停止时有界关闭 HTTP 在途请求，不等待远端超时" do
      server = Wp2HttpMcpServer.new(auth_required: false)
      server.slow_tool_seconds = 5
      yaml = <<-YAML
        servers:
          http:
            transport: streamable-http
            url: #{server.mcp_endpoint.to_json}
            timeout_ms: 15000
        YAML
      options = Mcp::Client::Manager::Options.new
      options.allow_loopback_http_for_tests = true
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      done = Channel(Exception?).new(1)
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.server_status("http").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-http-drain", Random::Secure.hex(4)])
        spawn do
          error : Exception? = nil
          begin
            manager.call_tool("http", "echo", Wp2Helpers.args, ctx, "http-slow")
          rescue ex : Exception
            error = ex
          end
          done.send(error)
        end
        Wp2Helpers.wait_until(2.seconds) { manager.active_calls == 1 }.should be_true
        started = Time.instant
        manager.stop
        error = done.receive
        elapsed = (Time.instant - started).total_seconds
        elapsed.should be < 2.0
        error.should_not be_nil
        record = manager.call_record("http-slow") || raise "missing http slow record"
        record.status.should eq("outcome_unknown")
        expect_raises(Mcp::Client::CallUnavailableError) do
          manager.call_tool("http", "echo", Wp2Helpers.args, ctx)
        end
      ensure
        manager.stop
        store.try(&.close)
        server.close
      end
    end
  end
end
