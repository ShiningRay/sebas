require "json"
require "uri"
require "./errors"
require "./flow"
require "./guarded_http"
require "./metadata"
require "./token_bundle"
require "./token_ref"
require "./token_store"
require "./client_token_ref"
require "../../platform/config/schema"

module Sebas
  module Mcp
    module Auth
      # 生产令牌端点：POST form 到授权服务器 token_endpoint。
      class HttpTokenEndpoint < TokenEndpoint
        def initialize(@url : String, *, @allow_loopback_http_for_tests : Bool = false,
                       @test_allowed_addresses : Array(String) = [] of String,
                       @timeout : Time::Span = 10.seconds)
        end

        def post(form : String) : JSON::Any
          GuardedHttp.post_form_json(@url, form,
            allow_loopback_http_for_tests: @allow_loopback_http_for_tests,
            test_allowed_addresses: @test_allowed_addresses,
            timeout: @timeout)
        end
      end

      # RFC 9728 / RFC 8414 metadata 发现（连接时，不在 Loader 静态阶段）。
      module MetadataFetcher
        extend self

        def fetch(endpoint : String, *, allow_loopback_http_for_tests : Bool = false,
                  test_allowed_addresses : Array(String) = [] of String,
                  timeout : Time::Span = 10.seconds) : {ProtectedResourceMetadata, AuthorizationServerMetadata}
          prm = fetch_protected_resource(endpoint, allow_loopback_http_for_tests, test_allowed_addresses, timeout)
          prm.validate!(endpoint)
          server_url = prm.authorization_servers.first? ||
                       raise MetadataError.new("authorization_servers 不能为空")
          as_meta = fetch_authorization_server(server_url, allow_loopback_http_for_tests, test_allowed_addresses, timeout)
          as_meta.validate!
          {prm, as_meta}
        end

        private def fetch_protected_resource(endpoint : String, allow_loopback_http_for_tests : Bool,
                                             test_allowed_addresses : Array(String),
                                             timeout : Time::Span) : ProtectedResourceMetadata
          uri = URI.parse(endpoint)
          origin = origin_of(uri)
          path = uri.path
          suffix = path.empty? || path == "/" ? "" : path
          candidates = ["#{origin}/.well-known/oauth-protected-resource#{suffix}",
                        "#{origin}/.well-known/oauth-protected-resource"]
          last_error : Exception? = nil
          candidates.uniq.each do |url|
            body = GuardedHttp.get_json(url,
              allow_loopback_http_for_tests: allow_loopback_http_for_tests,
              test_allowed_addresses: test_allowed_addresses,
              timeout: timeout)
            return ProtectedResourceMetadata.from_json(body.to_json)
          rescue ex : AuthError | MetadataError
            last_error = ex
          end
          raise MetadataError.new("无法获取 protected resource metadata：#{last_error.try(&.message)}")
        end

        private def fetch_authorization_server(issuer : String, allow_loopback_http_for_tests : Bool,
                                               test_allowed_addresses : Array(String),
                                               timeout : Time::Span) : AuthorizationServerMetadata
          base = issuer.rstrip('/')
          url = "#{base}/.well-known/oauth-authorization-server"
          body = GuardedHttp.get_json(url,
            allow_loopback_http_for_tests: allow_loopback_http_for_tests,
            test_allowed_addresses: test_allowed_addresses,
            timeout: timeout)
          AuthorizationServerMetadata.from_json(body.to_json)
        end

        private def origin_of(uri : URI) : String
          port = uri.port
          default_port = uri.scheme == "https" ? 443 : 80
          authority = port && port != default_port ? "#{uri.host}:#{port}" : uri.host.to_s
          "#{uri.scheme}://#{authority}"
        end
      end

      # M12-WP2 #1017：Client auth 生产解析。以 server/alias 构造带 issuer/
      # resource 的 bound ref（alias 写 TokenRef#digest → slash vault 路径），
      # TokenStore 校验 bundle 绑定；401 强制刷新一次，失败进入 degraded，
      # 不退化为无鉴权请求，错误不含秘密。
      class ClientAuth
        getter bound_ref : TokenRef
        getter server_id : String
        getter alias_name : String
        getter scopes : Array(String)

        def initialize(@store : TokenStore,
                       @metadata : ProtectedResourceMetadata,
                       @as_metadata : AuthorizationServerMetadata,
                       @client_id : String,
                       @scopes : Array(String),
                       @endpoint : TokenEndpoint,
                       @server_id : String,
                       @alias_name : String)
          @bound_ref = ClientTokenRef.bound_ref(@server_id, @alias_name,
            @as_metadata.issuer, @metadata.resource)
        end

        # ameba:disable Metrics/CyclomaticComplexity — 配置静态字段逐项校验/发现分支
        def self.from_config(server_id : String, config : ::Sebas::Platform::Config::McpClientServerConfig,
                             store : TokenStore, *,
                             metadata : ProtectedResourceMetadata? = nil,
                             as_metadata : AuthorizationServerMetadata? = nil,
                             token_endpoint : TokenEndpoint? = nil,
                             allow_loopback_http_for_tests : Bool = false,
                             test_allowed_addresses : Array(String) = [] of String,
                             timeout : Time::Span = 10.seconds) : ClientAuth?
          auth = config.auth
          return unless auth
          ref = auth.token_ref
          raise AuthError.new("auth.token_ref 未配置") if ref.nil? || ref.empty?
          unless ClientTokenRef.valid?(ref, server_id)
            raise AuthError.new("auth.token_ref 形状或 server 段非法")
          end
          alias_name = ClientTokenRef.alias_of(ref) || raise AuthError.new("auth.token_ref 缺少 alias")
          client_id = auth.client_id
          raise AuthError.new("auth.client_id 未配置") if client_id.nil? || client_id.empty?
          endpoint_url = config.url
          raise AuthError.new("HTTP server 缺少 url") if endpoint_url.nil? || endpoint_url.empty?
          prm = metadata
          as_meta = as_metadata
          ep = token_endpoint
          if prm.nil? || as_meta.nil?
            fetched_prm, fetched_asm = MetadataFetcher.fetch(endpoint_url,
              allow_loopback_http_for_tests: allow_loopback_http_for_tests,
              test_allowed_addresses: test_allowed_addresses,
              timeout: timeout)
            prm ||= fetched_prm
            as_meta ||= fetched_asm
          end
          prm = prm || raise AuthError.new("缺少 protected resource metadata")
          as_meta = as_meta || raise AuthError.new("缺少授权服务器 metadata")
          ep ||= HttpTokenEndpoint.new(as_meta.token_endpoint,
            allow_loopback_http_for_tests: allow_loopback_http_for_tests,
            test_allowed_addresses: test_allowed_addresses,
            timeout: timeout)
          prm.validate!(endpoint_url)
          as_meta.validate!
          new(store, prm, as_meta, client_id, auth.scopes, ep, server_id, alias_name)
        end

        # 取当前有效 access token；过期即刷新一次；缺失/失败 fail-closed。
        def token_for : String
          bundle = @store.load(@bound_ref)
          raise AuthError.new("未找到 #{@server_id}/#{@alias_name} 的授权") if bundle.nil?
          bundle = refresh_bundle(bundle) if bundle.expired?
          bundle.access_token
        end

        # 401 即使 token 未过期也强制刷新一次（仅新凭据重试一次）。
        def force_refresh! : String
          bundle = @store.load(@bound_ref)
          raise AuthError.new("未找到 #{@server_id}/#{@alias_name} 的授权") if bundle.nil?
          refresh_bundle(bundle).access_token
        end

        private def refresh_bundle(bundle : TokenBundle) : TokenBundle
          flow = Flow.new(@as_metadata, @metadata, @client_id, "http://127.0.0.1:1455/callback",
            @endpoint, StateRegistry.new)
          refreshed = flow.refresh(bundle)
          @store.save(@bound_ref, refreshed)
          refreshed
        rescue error : AuthError
          @store.delete(@bound_ref)
          raise error
        end
      end
    end
  end
end
