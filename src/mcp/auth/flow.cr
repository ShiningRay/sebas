require "json"
require "uri"
require "./errors"
require "./callback"
require "./metadata"
require "./pkce"
require "./state_registry"
require "./token_bundle"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # 令牌端点端口：生产实现走 HTTP，测试注入 fake。
      abstract class TokenEndpoint
        abstract def post(form : String) : JSON::Any
      end

      # 授权码 + PKCE 流程。只支持规范子集；任何异常都 fail-closed。
      class Flow
        getter client_id : String
        getter redirect_uri : String

        def initialize(@as : AuthorizationServerMetadata, @prm : ProtectedResourceMetadata,
                       @client_id : String, @redirect_uri : String,
                       @endpoint : TokenEndpoint, @states : StateRegistry = StateRegistry.new)
          @as.validate!
          @prm.validate!(@prm.resource)
          Callback.validate_redirect_uri!(@redirect_uri)
        end

        def authorize_url(scope : String? = nil) : {String, String}
          verifier = Pkce.verifier
          state = @states.issue(@client_id, @prm.resource, verifier)
          params = {
            "client_id"             => @client_id,
            "response_type"         => "code",
            "redirect_uri"          => @redirect_uri,
            "code_challenge"        => Pkce.challenge(verifier),
            "code_challenge_method" => "S256",
            "state"                 => state,
            "resource"              => @prm.resource,
          }
          params["scope"] = scope if scope
          {with_query(@as.authorization_endpoint, params), state}
        end

        def exchange(state : String, code : String, client_id : String, resource : String) : TokenBundle
          verifier = @states.consume(state, client_id, resource)
          form = URI::Params.encode({
            "grant_type"    => "authorization_code",
            "code"          => code,
            "redirect_uri"  => @redirect_uri,
            "client_id"     => client_id,
            "code_verifier" => verifier,
            "resource"      => resource,
          })
          parse_token(@endpoint.post(form), @as.issuer, resource)
        end

        def refresh(bundle : TokenBundle) : TokenBundle
          refresh_token = bundle.refresh_token
          raise AuthError.new("没有 refresh_token，需重新授权") if refresh_token.nil?
          form = URI::Params.encode({
            "grant_type"    => "refresh_token",
            "refresh_token" => refresh_token,
            "client_id"     => @client_id,
            "resource"      => bundle.resource,
          })
          parse_token(@endpoint.post(form), @as.issuer, bundle.resource)
        end

        private def parse_token(body : JSON::Any, issuer : String, resource : String) : TokenBundle
          if error = body["error"]?
            code = error.as_s? || "unknown"
            raise AuthError.new("授权服务器拒绝：#{code}")
          end
          access = body["access_token"]?.try(&.as_s?)
          raise AuthError.new("授权服务器响应缺少 access_token") if access.nil?
          expires_in = body["expires_in"]?.try(&.as_i64?)
          TokenBundle.new(
            access_token: access,
            issuer: issuer,
            resource: resource,
            refresh_token: body["refresh_token"]?.try(&.as_s?),
            expires_at: expires_in.try { |seconds| Time.utc + seconds.seconds },
            scope: body["scope"]?.try(&.as_s?),
          )
        end

        private def with_query(base : String, params : Hash(String, String)) : String
          uri = URI.parse(base)
          query = URI::Params.encode(params)
          existing = uri.query
          uri.query = existing && !existing.empty? ? "#{existing}&#{query}" : query
          uri.to_s
        end
      end
    end
  end
end
