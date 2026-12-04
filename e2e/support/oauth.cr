# e2e 的 OAuth 换取 access token（M6.9-WP3 #535）
#
# 配置里只有 client_id / client_secret / refresh_token 的**环境变量名**，没有可供适配器
# 直接当 bearer 用的值：Google 走 refresh_token，Graph 走 client credentials（WBS WP3）。
# 换来的 token 只在进程内存里，不进报告、不进日志；错误消息先过 `Redact.scrub`。
require "json"
require "uri"
require "./http"
require "./redact"

module E2E
  module OAuth
    extend self

    GOOGLE_TOKEN_URL = "https://oauth2.googleapis.com/token"
    # 租户 id 是配置值，运行时拼进 URL；这里只放模板（避免把真实租户写成字面量）。
    GRAPH_TOKEN_URL = "https://login.microsoftonline.com/%s/oauth2/v2.0/token"
    GRAPH_SCOPE     = "https://graph.microsoft.com/.default"

    def google_access_token(provider : Provider, http : Http) : String
      form = URI::Params.encode({
        "client_id"     => provider.credential("client_id_env"),
        "client_secret" => provider.credential("client_secret_env"),
        "refresh_token" => provider.credential("refresh_token_env"),
        "grant_type"    => "refresh_token",
      })
      response = http.post(
        GOOGLE_TOKEN_URL,
        {"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"},
        form
      )
      token_from(response, "google")
    end

    def graph_access_token(provider : Provider, http : Http) : String
      tenant = URI.encode_path_segment(provider.credential("tenant_id_env"))
      form = URI::Params.encode({
        "client_id"     => provider.credential("client_id_env"),
        "client_secret" => provider.credential("client_secret_env"),
        "scope"         => GRAPH_SCOPE,
        "grant_type"    => "client_credentials",
      })
      response = http.post(
        GRAPH_TOKEN_URL % tenant,
        {"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"},
        form
      )
      token_from(response, "microsoft")
    end

    private def token_from(response : Cal::HttpResponse, provider : String) : String
      unless response.status_code == 200
        snippet = response.body[0, 300]?
        raise ConfigError.new(
          "#{provider} OAuth 换 token 失败（HTTP #{response.status_code}）：#{Redact.scrub(snippet || "")}"
        )
      end
      payload = begin
        JSON.parse(response.body)
      rescue JSON::ParseException
        raise ConfigError.new("#{provider} OAuth 响应不是合法 JSON")
      end
      token = payload["access_token"]?.try(&.as_s?)
      if token.nil? || token.empty?
        raise ConfigError.new("#{provider} OAuth 响应缺少 access_token")
      end
      token
    end
  end
end
