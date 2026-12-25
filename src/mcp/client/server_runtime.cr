require "json"
require "time"
require "../../platform/config/schema"
require "../auth/client_auth"
require "../bridge/tool_bridge"
require "./catalog"
require "./http_client"
require "./stdio_client"

module Sebas
  module Mcp
    module Client
      enum ServerState
        Disabled
        Connecting
        Ready
        Degraded
        Stopped
      end

      # 只读状态快照（WP3 管理面消费）：不含 token、完整响应正文或 stdio env 值。
      class ServerStatus
        getter server_id : String
        getter transport : String
        # ameba:disable Naming/QueryBoolMethods — 状态载荷字段名固定为 enabled
        getter enabled : Bool
        getter state : ServerState
        getter protocol_version : String?
        getter latency_ms : Int64?
        getter last_error : String?
        getter tool_count : Int32
        getter resource_count : Int32
        getter template_count : Int32
        getter prompt_count : Int32
        getter discovery_errors : Array(String)
        getter generation : Int64
        getter reconnect_attempts : Int32

        def initialize(@server_id : String, @transport : String, @enabled : Bool,
                       @state : ServerState, @protocol_version : String?, @latency_ms : Int64?,
                       @last_error : String?, @tool_count : Int32, @resource_count : Int32,
                       @template_count : Int32, @prompt_count : Int32,
                       @discovery_errors : Array(String), @generation : Int64,
                       @reconnect_attempts : Int32)
        end

        def to_h : Hash(String, JSON::Any)
          {
            "server_id"          => JSON::Any.new(server_id),
            "transport"          => JSON::Any.new(transport),
            "enabled"            => JSON::Any.new(enabled),
            "state"              => JSON::Any.new(state.to_s.downcase),
            "protocol_version"   => JSON::Any.new(protocol_version),
            "latency_ms"         => latency_ms.nil? ? JSON::Any.new(nil) : JSON::Any.new(latency_ms),
            "last_error"         => JSON::Any.new(last_error),
            "tool_count"         => JSON::Any.new(tool_count),
            "resource_count"     => JSON::Any.new(resource_count),
            "template_count"     => JSON::Any.new(template_count),
            "prompt_count"       => JSON::Any.new(prompt_count),
            "discovery_errors"   => JSON::Any.new(discovery_errors.map { |e| JSON::Any.new(e) }),
            "generation"         => JSON::Any.new(generation),
            "reconnect_attempts" => JSON::Any.new(reconnect_attempts),
          } of String => JSON::Any
        end
      end

      # 单个 MCP server 的运行态（Manager 私有持有）：状态、目录快照、并发预算、
      # 调用记录所需的 client/auth 引用与有界脱敏发现错误。
      class ServerRuntime
        MAX_DISCOVERY_ERRORS = 100

        getter id : String
        getter config : ::Sebas::Platform::Config::McpClientServerConfig
        getter generation : Int64
        getter state : ServerState = ServerState::Disabled
        getter protocol_version : String? = nil
        getter latency_ms : Int64? = nil
        getter last_error : String? = nil
        getter discovery_errors : Array(String) = [] of String
        getter tools : Array(Bridge::RemoteTool) = [] of Bridge::RemoteTool
        getter catalog : Catalog
        getter ttl_ms : Int64? = nil
        getter cache_scope : String? = nil
        getter refreshed_at : Time::Instant? = nil
        getter reconnect_attempts : Int32 = 0
        getter auth : Auth::ClientAuth? = nil

        @stdio_client : StdioClient? = nil
        @http_client : HttpClient? = nil
        @active_calls = 0
        @mutex = Mutex.new
        @stopped = false

        def initialize(@id : String, @config : ::Sebas::Platform::Config::McpClientServerConfig,
                       @generation : Int64)
          @catalog = Catalog.new(@id)
        end

        def enabled? : Bool
          @config.enabled?
        end

        def transport : String
          @config.transport
        end

        def state=(value : ServerState) : Nil
          @mutex.synchronize { @state = value }
        end

        def set_state(value : ServerState, error : String? = nil) : Nil
          @mutex.synchronize do
            @state = value
            @last_error = error
            @last_error = nil if value.ready?
          end
        end

        def latency_ms=(value : Int64) : Nil
          @mutex.synchronize { @latency_ms = value }
        end

        def reconnect_attempts=(value : Int32) : Nil
          @mutex.synchronize { @reconnect_attempts = value }
        end

        def stopped? : Bool
          @stopped
        end

        def stop_flag! : Nil
          @stopped = true
        end

        def try_acquire : Bool
          @mutex.synchronize do
            return false if @active_calls >= @config.max_concurrent_calls
            @active_calls += 1
            true
          end
        end

        def release : Nil
          @mutex.synchronize do
            @active_calls -= 1 if @active_calls.positive?
          end
        end

        def active_calls : Int32
          @mutex.synchronize { @active_calls }
        end

        def stdio_client=(client : StdioClient) : Nil
          @mutex.synchronize { @stdio_client = client }
        end

        def stdio_client : StdioClient?
          @mutex.synchronize { @stdio_client }
        end

        def http_client=(client : HttpClient) : Nil
          @mutex.synchronize { @http_client = client }
        end

        def http_client : HttpClient?
          @mutex.synchronize { @http_client }
        end

        def auth=(auth : Auth::ClientAuth?) : Nil
          @mutex.synchronize { @auth = auth }
        end

        def clear_client : Nil
          stop_client
          stop_http
        end

        def stop_client : Nil
          stdio = @mutex.synchronize do
            old = @stdio_client
            @stdio_client = nil
            old
          end
          stdio.try(&.stop)
        end

        def stop_http : Nil
          http = @mutex.synchronize do
            old = @http_client
            @http_client = nil
            old
          end
          http.try(&.stop)
        end

        def clear_catalog : Nil
          @mutex.synchronize do
            @tools = [] of Bridge::RemoteTool
            @catalog = Catalog.new(@id)
            @ttl_ms = nil
            @cache_scope = nil
            @refreshed_at = nil
            @protocol_version = nil
          end
        end

        def apply_catalog(protocol_version : String?, tools : Array(Bridge::RemoteTool),
                          catalog : Catalog, ttl_ms : Int64?, cache_scope : String?,
                          errors : Array(String)) : Nil
          @mutex.synchronize do
            @protocol_version = protocol_version
            @tools = tools
            @catalog = catalog
            @ttl_ms = ttl_ms
            @cache_scope = cache_scope
            @refreshed_at = Time.instant
            errors.each { |message| append_discovery_error_locked(message) }
          end
        end

        def add_discovery_error(message : String?) : Nil
          @mutex.synchronize { append_discovery_error_locked(message) }
        end

        private def append_discovery_error_locked(message : String?) : Nil
          text = sanitize(message)
          return if text.empty? || @discovery_errors.includes?(text)
          @discovery_errors << text
          while @discovery_errors.size > MAX_DISCOVERY_ERRORS
            @discovery_errors.shift
          end
        end

        def add_client_errors(errors : Array(String)) : Nil
          @mutex.synchronize do
            errors.each { |message| append_discovery_error_locked(message) }
          end
        end

        def catalog_expired? : Bool
          ttl = @ttl_ms
          return false if ttl.nil? || ttl <= 0
          refreshed = @refreshed_at
          return true unless refreshed
          Time.instant - refreshed > ttl.milliseconds
        end

        def client_catalog_stale? : Bool
          if stdio = stdio_client
            return true if stdio.catalog_stale?
          elsif http = http_client
            return true if http.catalog_stale?
          end
          catalog_expired?
        end

        def status : ServerStatus
          @mutex.synchronize do
            ServerStatus.new(
              server_id: @id,
              transport: @config.transport,
              enabled: @config.enabled?,
              state: @state,
              protocol_version: @protocol_version,
              latency_ms: @latency_ms,
              last_error: @last_error,
              tool_count: @tools.size,
              resource_count: @catalog.resources.size,
              template_count: @catalog.templates.size,
              prompt_count: @catalog.prompts.size,
              discovery_errors: @discovery_errors.dup,
              generation: @generation,
              reconnect_attempts: @reconnect_attempts
            )
          end
        end

        private def sanitize(message : String?) : String
          text = message.to_s.gsub(/[\r\n\t]+/, " ").strip
          text = text.gsub(/Bearer\s+[A-Za-z0-9._~+\/=-]+/i, "Bearer [REDACTED]")
          text = text[0, 300] if text.size > 300
          text
        end
      end
    end
  end
end
