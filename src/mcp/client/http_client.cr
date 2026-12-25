require "json"
require "../transport/streamable_http_client"
require "../protocol/frame"
require "../protocol/types"
require "../protocol/negotiation"
require "../../version"
require "./payload_text"

module Sebas
  module Mcp
    module Client
      # 无状态 Streamable HTTP 客户端（M8.3-WP4 #465；M12-WP2 #1017 补齐握手
      # 回退、目录分页/ttl/cacheScope、list_changed 失效与停止）。
      #
      # 与 stdio client 的差异：没有常驻进程与 reader fiber；每个请求可经
      # transport_factory 构造新的独立 transport（动态凭据/连接时护栏），
      # 429 仅对只读方法有界重试，401 直接上抛由 Manager 刷新一次后重试。
      class HttpClient
        class StoppedError < Exception
        end

        # 远端 JSON-RPC 错误（与传输/鉴权/护栏错误区分，目录发现只忽略能力缺失）。
        class RpcError < Transport::StreamableHttpError
          getter code : Int32
          getter rpc_message : String

          def initialize(@code : Int32, @rpc_message : String)
            super("远端错误 #{@code}：#{@rpc_message}")
          end
        end

        READ_ONLY_METHODS = {
          "server/discover", "initialize", "ping",
          "tools/list", "resources/list", "prompts/list",
          "resources/templates/list",
          "resources/read", "prompts/get",
        }

        getter transport : Transport::StreamableHttpTransport
        getter protocol_version : String? = nil
        getter server_info : Protocol::Types::ServerInfo? = nil
        getter tools : Array(Protocol::Types::Tool) = [] of Protocol::Types::Tool
        getter resources : Array(Protocol::Types::Resource) = [] of Protocol::Types::Resource
        getter templates : Array(Protocol::Types::ResourceTemplate) = [] of Protocol::Types::ResourceTemplate
        getter prompts : Array(Protocol::Types::Prompt) = [] of Protocol::Types::Prompt
        getter discovery_errors : Array(String) = [] of String
        getter catalog_ttl_ms : Int64? = nil
        getter catalog_cache_scope : String? = nil
        getter catalog_refreshed_at : Time::Instant? = nil

        def initialize(@transport : Transport::StreamableHttpTransport,
                       @timeout : Time::Span = 30.seconds,
                       *, @transport_factory : Proc(Transport::StreamableHttpTransport)? = nil)
          @next_id = 0_i64
          @mutex = Mutex.new
          @active_transports = [] of Transport::StreamableHttpTransport
          @catalog_stale = false
          @stopped = false
        end

        def stop : Nil
          @stopped = true
          @transport.stop
          transports = @mutex.synchronize { @active_transports.dup }
          transports.each(&.stop)
        end

        def stopped? : Bool
          @stopped
        end

        def catalog_stale? : Bool
          @catalog_stale || catalog_expired?
        end

        def catalog_expired? : Bool
          ttl = @catalog_ttl_ms
          return false if ttl.nil? || ttl <= 0
          refreshed = @catalog_refreshed_at
          return true unless refreshed
          Time.instant - refreshed > ttl.milliseconds
        end

        # 发送请求并返回匹配 id 的响应消息。
        def request(method : String, params : JSON::Any? = nil) : Protocol::Message
          raise StoppedError.new("MCP HTTP client 已停止") if @stopped
          id = @mutex.synchronize do
            @next_id += 1
          end
          message = Protocol::Message.new(Protocol::Message::Kind::Request, JSON::Any.new(id), method, params)
          response = post_message(message, read_only?(method))
          response.messages.each do |candidate|
            if candidate.kind.notification? && candidate.method.to_s.ends_with?("list_changed")
              @catalog_stale = true
            end
          end
          match = response.messages.find { |candidate| candidate.id_number == id }
          unless match
            raise Transport::StreamableHttpError.new("响应中缺少 id=#{id} 的消息（method=#{method}）")
          end
          if error = match.error
            raise RpcError.new(error.code, error.message)
          end
          match
        end

        def notify(method : String, params : JSON::Any? = nil) : Nil
          raise StoppedError.new("MCP HTTP client 已停止") if @stopped
          message = Protocol::Message.new(Protocol::Message::Kind::Notification, nil, method, params)
          post_message(message, true)
        end

        def call_tool(name : String, arguments : JSON::Any?) : Protocol::Types::CallToolResult
          params = JSON.parse(%({"name":#{name.to_json},"arguments":#{arguments ? arguments.to_json : "{}"}}))
          result = request("tools/call", params).result || JSON::Any.new(nil)
          Protocol::Types::CallToolResult.parse(result)
        end

        def discover : Protocol::Types::DiscoverResult
          result = request("server/discover").result || JSON::Any.new(nil)
          Protocol::Types::DiscoverResult.parse(result)
        end

        def read_only?(method : String) : Bool
          READ_ONLY_METHODS.includes?(method)
        end

        # 握手：优先 server/discover，旧 server 回退 initialize（含 initialized
        # 通知）；401/护栏错误不触发回退（不无鉴权重试）。
        def handshake! : Nil
          begin
            raw = request("server/discover").result || JSON::Any.new(nil)
            discovered = Protocol::Types::DiscoverResult.parse(raw)
            @protocol_version = Protocol::Negotiation.client_pick(discovered.protocol_versions) ||
                                discovered.protocol_versions.first?
            @server_info = discovered.server_info
            return
          rescue ex : Transport::Unauthorized | Transport::GuardError
            raise ex
          rescue Transport::StreamableHttpError
            # 旧 server 不支持 server/discover，回退 initialize
          end
          initialize_handshake!
        end

        def initialize_handshake! : Nil
          versions = [Protocol::Negotiation.server_version(Protocol::LATEST)] + Protocol::Negotiation.server_versions
          versions.uniq!
          last_error : Exception? = nil
          versions.each do |candidate|
            raw = request("initialize", JSON.parse({
              "protocolVersion" => candidate,
              "capabilities"    => {} of String => JSON::Any,
              "clientInfo"      => {"name" => "sebas", "version" => Sebas::VERSION},
            }.to_json)).result || JSON::Any.new(nil)
            @protocol_version = raw["protocolVersion"]?.try(&.as_s?) || candidate
            @server_info = Protocol::Types::ServerInfo.parse(raw["serverInfo"]? || raw)
            notify("notifications/initialized")
            return
          rescue ex : Transport::Unauthorized | Transport::GuardError
            raise ex
          rescue ex : Transport::StreamableHttpError
            last_error = ex
          end
          raise Transport::StreamableHttpError.new("握手失败：#{last_error.try(&.message)}")
        end

        # 发现四类目录；逐条解析隔离非法条目（记录有界发现错误），分页 cursor
        # 循环到 nextCursor 为空，并传播 ttlMs/cacheScope。
        def discover_catalogs! : Nil
          version = @protocol_version || Protocol::LATEST
          @discovery_errors.clear
          @catalog_ttl_ms = nil
          @catalog_cache_scope = nil
          @tools = discover_list("tools/list", "tools", version) { |raw| Protocol::Types::Tool.parse(raw) }
          @resources = discover_list("resources/list", "resources", version) { |raw| Protocol::Types::Resource.parse(raw) }
          @templates = discover_list("resources/templates/list", "resourceTemplates", version) do |raw|
            Protocol::Types::ResourceTemplate.parse(raw)
          end
          @prompts = discover_list("prompts/list", "prompts", version) { |raw| Protocol::Types::Prompt.parse(raw) }
          @catalog_refreshed_at = Time.instant
          @catalog_stale = false
        end

        def refresh_catalog_if_needed : Nil
          return unless catalog_stale?
          discover_catalogs!
        end

        def read_resource(uri : String) : String
          raw = request("resources/read", JSON.parse({"uri" => uri}.to_json)).result || JSON::Any.new(nil)
          PayloadText.resource(raw)
        end

        def get_prompt(name : String, arguments : Hash(String, String)? = nil) : String
          params = {"name" => name}
          params["arguments"] = arguments if arguments
          raw = request("prompts/get", JSON.parse(params.to_json)).result || JSON::Any.new(nil)
          PayloadText.prompt(raw)
        end

        private def current_transport : Transport::StreamableHttpTransport
          if factory = @transport_factory
            factory.call
          else
            @transport
          end
        end

        private def post_message(message : Protocol::Message,
                                 read_only : Bool) : Transport::StreamableHttpTransport::Response
          transport = current_transport
          @mutex.synchronize { @active_transports << transport }
          begin
            transport.post(message, read_only: read_only)
          ensure
            @mutex.synchronize { @active_transports.delete(transport) }
          end
        end

        private def discover_list(method : String, items_key : String, version : String,
                                  &block : JSON::Any -> T) : Array(T) forall T
          items = [] of T
          cursor : String? = nil
          pages = 0
          loop do
            pages += 1
            break if pages > 100
            params = cursor ? JSON.parse({"cursor" => cursor}.to_json) : nil
            raw = begin
              request(method, params).result || JSON::Any.new(nil)
            rescue RpcError
              break
            end
            envelope = begin
              Protocol::Types::ListEnvelope.parse(raw, version, method, items_key)
            rescue ex : ::Exception
              record_discovery_error("#{method}: #{ex.message}")
              break
            end
            @catalog_ttl_ms = envelope.ttl_ms if envelope.ttl_ms
            @catalog_cache_scope = envelope.cache_scope if envelope.cache_scope
            envelope.items.each_with_index do |item, index|
              items << block.call(item)
            rescue ex : ::Exception
              record_discovery_error("#{method}[#{index}]: #{ex.message}")
            end
            next_cursor = envelope.next_cursor
            break if next_cursor.nil? || next_cursor.empty?
            cursor = next_cursor
          end
          items
        end

        private def record_discovery_error(message : String?) : Nil
          return if @discovery_errors.size >= 100
          text = message.to_s.gsub(/[\r\n\t]+/, " ").strip
          text = text[0, 300] if text.size > 300
          @discovery_errors << text unless text.empty?
        end
      end
    end
  end
end
