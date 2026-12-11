require "json"
require "uri"
require "./errors"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # RFC 9728 protected resource metadata。
      class ProtectedResourceMetadata
        include JSON::Serializable

        getter resource : String
        getter authorization_servers : Array(String)
        getter scopes_supported : Array(String)?

        def initialize(@resource : String, @authorization_servers : Array(String),
                       @scopes_supported : Array(String)? = nil)
        end

        def validate!(endpoint : String) : Nil
          unless TokenRef.normalize(@resource) == TokenRef.normalize(endpoint)
            raise MetadataError.new("protected resource metadata 的 resource 与端点不符")
          end
          raise MetadataError.new("authorization_servers 不能为空") if @authorization_servers.empty?
        end
      end

      # RFC 8414 / RFC 9207 授权服务器 metadata（只支持规范子集）。
      class AuthorizationServerMetadata
        include JSON::Serializable

        getter issuer : String
        getter authorization_endpoint : String
        getter token_endpoint : String
        getter code_challenge_methods_supported : Array(String)?
        @client_id_metadata_document_supported : Bool = false

        def supports_cimd? : Bool
          @client_id_metadata_document_supported
        end

        def initialize(@issuer : String, @authorization_endpoint : String, @token_endpoint : String,
                       @code_challenge_methods_supported : Array(String)? = nil,
                       @client_id_metadata_document_supported : Bool = false)
        end

        def supports_pkce_s256? : Bool
          methods = @code_challenge_methods_supported
          methods.nil? || methods.includes?("S256")
        end

        def validate! : Nil
          raise MetadataError.new("授权服务器 issuer 不能为空") if @issuer.empty?
          raise MetadataError.new("授权服务器未声明 S256 PKCE") unless supports_pkce_s256?
          {"authorization_endpoint" => @authorization_endpoint, "token_endpoint" => @token_endpoint}.each do |name, url|
            uri = begin
              URI.parse(url)
            rescue URI::Error
              raise MetadataError.new("#{name} 不是合法 URL")
            end
            next if uri.scheme == "https"
            next if uri.scheme == "http" && %w[127.0.0.1 ::1 localhost].includes?(uri.host.to_s.downcase)
            raise MetadataError.new("#{name} 必须使用 https")
          end
        end
      end
    end
  end
end
