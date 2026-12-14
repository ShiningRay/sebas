require "json"
require "http/client"
require "./providers"
require "./transport"

module Sebas
  module Providers
    # 远端模型清单拉取（M9.5-WP1 #726，契约 models-admin.md §4）：
    # `GET <base_url>/models`，按 wire 格式分派认证头；失败显式返回
    # `unsupported` / `unauthorized` / `unreachable`，绝不以空清单冒充成功。
    # 超时 10s、不重试、不跟随重定向（HTTP::Client 默认行为）。
    module Models
      TIMEOUT           = 10.seconds
      ANTHROPIC_VERSION = "2023-06-01"

      # wire 条目：只承诺 id 与可选 owned_by，其余字段忽略（契约 §4/§8）。
      record Entry, id : String, owned_by : String?

      record Ok, models : Array(Entry), fetched_at : Time

      record Failure, code : String, message : String

      alias Result = Ok | Failure

      # 拉取并解析远端清单。base_url 已含 API 前缀（如 `https://api.openai.com/v1`），
      # 这里只追加 `/models`；认证头按 wire 格式分派，缺 key 时不加头（由上游 401 暴露）。
      def self.fetch?(base_url : String, format : String, api_key : String?,
                      allow_insecure_http : Bool = false,
                      timeout : Time::Span = TIMEOUT) : Result
        unless {"openai", "anthropic"}.includes?(format)
          return Failure.new("unsupported", "protocol '#{format}' has no models fetch implementation")
        end

        uri = URI.parse(base_url)
        if error = Transport.guard(uri, allow_insecure_http)
          return Failure.new("unreachable", error)
        end
        host = uri.host
        return Failure.new("unreachable", "provider base_url missing host") if host.nil?

        path = uri.path.rstrip('/') + "/models"
        headers = HTTP::Headers{"Accept" => "application/json"}
        if key = api_key
          if format == "anthropic"
            headers["x-api-key"] = key
            headers["anthropic-version"] = ANTHROPIC_VERSION
          else
            headers["Authorization"] = "Bearer #{key}"
          end
        end

        client = HTTP::Client.new(host, uri.port || (uri.scheme == "https" ? 443 : 80), uri.scheme == "https")
        client.connect_timeout = timeout
        client.read_timeout = timeout
        response = begin
          client.get(path, headers: headers)
        ensure
          client.close
        end

        case response.status_code
        when 401, 403
          return Failure.new("unauthorized", "provider rejected api_key (HTTP #{response.status_code})")
        when 404
          return Failure.new("unsupported", "provider has no models endpoint (HTTP 404)")
        end
        unless response.success?
          return Failure.new("unreachable", "provider models endpoint returned HTTP #{response.status_code}")
        end

        parse(response.body)
      rescue ex : Socket::Error | IO::TimeoutError | OpenSSL::SSL::Error | JSON::ParseException
        Failure.new("unreachable", "models fetch failed: #{ex.message}")
      end

      # 契约 §4：`{data:[{id, owned_by?}]}`；data 缺失或非数组 → unreachable（不猜格式）。
      private def self.parse(body : String) : Result
        data = JSON.parse(body)["data"]?.try(&.as_a?)
        return Failure.new("unreachable", "models response has no data array") if data.nil?
        entries = [] of Entry
        data.each do |item|
          id = item["id"]?.try(&.as_s?)
          next if id.nil? || id.empty?
          entries << Entry.new(id, item["owned_by"]?.try(&.as_s?))
        end
        Ok.new(entries, Time.utc)
      rescue JSON::ParseException
        Failure.new("unreachable", "models response is not valid JSON")
      end
    end
  end
end
