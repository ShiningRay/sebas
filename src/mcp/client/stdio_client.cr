require "json"
require "../../version"
require "../protocol/frame"
require "../protocol/types"
require "../protocol/version"
require "../protocol/negotiation"
require "../transport/stdio_client"
require "../../platform/process_registry"
require "./payload_text"

# 常驻 stdio MCP client（M8.3-WP3 #464；契约 §7.1）。
#
# 状态机：disabled → connecting → ready ⇄ degraded → stopped。
# - 握手：现代 server 走 `server/discover`（契约 §4.1），旧 server 回退 `initialize`；
# - 发现：tools / resources / templates / prompts 四类，方法不存在视为该能力缺席；
# - 调用：请求按 id 派发，单次超时只取消该调用；
# - 断线：进程退出/协议违规 → degraded，下次请求按指数退避+抖动重连，
#   重连后重新握手与发现，不复用旧快照；
# - 停止：回收进程树（transport.stop 负责），状态置 stopped；
# - 登记（M8.5-WP4 #590）：连接建立后登记进统一进程表（source=mcp:<command>），
#   shutdown 与重连注销；活动级 `idle`/`busy` 只展示、不干预（Proposal #511 §Risks 5）。
#
# stdout 只认 JSON-RPC 帧：非 JSON 行、非法帧、超大帧一律视为协议违规并销毁连接
# （契约 §7.2）。stderr 由 transport 独立排空，不进 Agent 上下文。
module Sebas
  module Mcp
    module Client
      Log = Sebas::Log.for("mcp.client.stdio")

      alias Types = Sebas::Mcp::Protocol::Types

      class Error < Exception
      end

      class ConnectionError < Error
      end

      class TimeoutError < ConnectionError
      end

      class ViolationError < ConnectionError
      end

      # JSON-RPC 错误响应（server 返回的 error 对象）。
      class RpcError < Error
        getter code : Int32
        getter rpc_message : String
        getter data : JSON::Any?

        def initialize(@code : Int32, @rpc_message : String, @data : JSON::Any? = nil)
          super("JSON-RPC 错误 #{code}: #{@rpc_message}")
        end
      end

      # 一个 server 的启动参数。配置面由 #466 解析，本包只消费结构。
      class ServerSpec
        property command : String
        property args : Array(String)
        property env : Hash(String, String)?
        property chdir : String?

        def initialize(@command : String, @args : Array(String) = [] of String,
                       @env : Hash(String, String)? = nil, @chdir : String? = nil)
        end
      end

      class StdioClient
        enum State
          Disabled
          Connecting
          Ready
          Degraded
          Stopped
        end

        DEFAULT_CALL_TIMEOUT   = 30.seconds
        DEFAULT_IDLE_TIMEOUT   = 5.minutes
        MAX_RECONNECT_ATTEMPTS = 3
        BASE_BACKOFF           = 100.milliseconds
        MAX_BACKOFF            = 5.seconds

        getter state : State = State::Disabled
        getter server_info : Types::ServerInfo?
        getter protocol_version : String?
        getter tools : Array(Types::Tool) = [] of Types::Tool
        getter resources : Array(Types::Resource) = [] of Types::Resource
        getter templates : Array(Types::ResourceTemplate) = [] of Types::ResourceTemplate
        getter prompts : Array(Types::Prompt) = [] of Types::Prompt
        getter last_error : String?
        getter reconnect_attempts : Int32 = 0
        getter discovery_errors : Array(String) = [] of String
        getter catalog_ttl_ms : Int64? = nil
        getter catalog_cache_scope : String? = nil
        getter catalog_refreshed_at : Time::Instant? = nil

        @transport : Transport::StdioTransport?
        @reader : Fiber?
        @pending = {} of String => Channel(Protocol::Message | Exception)
        @pending_mutex = Mutex.new
        @next_id = 0
        @last_activity = Time.instant
        @violation : String?
        @idle_fiber : Fiber?
        @catalog_stale = false
        @handle : ::Sebas::Platform::ProcessRegistry::Handle?
        @activity_mutex = Mutex.new
        @busy = 0
        @idle_watch_started = false
        @discovering = false

        def initialize(@spec : ServerSpec, @call_timeout : Time::Span = DEFAULT_CALL_TIMEOUT,
                       @idle_timeout : Time::Span = DEFAULT_IDLE_TIMEOUT,
                       @max_reconnect_attempts : Int32 = MAX_RECONNECT_ATTEMPTS,
                       @registry : ::Sebas::Platform::ProcessRegistry? = ::Sebas::Platform::ProcessRegistry.shared)
          @handle = nil
        end

        # 首次连接。失败抛 ConnectionError 并置 degraded（监督方可重试），不阻塞启动方。
        def start : Nil
          return if @state.ready? || @state.connecting?
          @state = State::Connecting
          begin
            connect_once
            @state = State::Ready
            @reconnect_attempts = 0
            start_idle_watch
          rescue ex : ConnectionError | Transport::StdioError
            @last_error = ex.message
            @state = State::Degraded
            Log.warn(exception: ex) { "MCP server #{@spec.command} 首次连接失败" }
            raise ConnectionError.new(ex.message.to_s)
          end
        end

        # 确保可用：ready 直接返回；degraded 触发重连；disabled/stopped 抛错。
        def ensure_ready : Nil
          case @state
          when State::Ready
            refresh_catalog_if_needed
            touch
          when State::Degraded
            reconnect!
          when State::Disabled, State::Stopped
            raise ConnectionError.new("MCP client 处于 #{@state} 状态")
          else
            raise ConnectionError.new("MCP client 正在连接")
          end
        end

        # M12-WP2 #1017：目录是否已失效（list_changed 或 ttlMs 到期）。
        def catalog_stale? : Bool
          return false if @discovering
          @catalog_stale || catalog_expired?
        end

        def catalog_expired? : Bool
          ttl = @catalog_ttl_ms
          return false if ttl.nil? || ttl <= 0
          refreshed = @catalog_refreshed_at
          return true unless refreshed
          Time.instant - refreshed > ttl.milliseconds
        end

        # 仅当已连接且目录失效时重新发现；不访问旧数组。
        def refresh_catalog_if_needed : Nil
          return unless @state.ready?
          return if @discovering
          return unless catalog_stale?
          discover_catalogs
        end

        def read_resource(uri : String) : String
          raw = request("resources/read", JSON.parse({"uri" => uri}.to_json))
          PayloadText.resource(raw)
        end

        def get_prompt(name : String, arguments : Hash(String, String)? = nil) : String
          params = {"name" => name}
          params["arguments"] = arguments if arguments
          raw = request("prompts/get", JSON.parse(params.to_json))
          PayloadText.prompt(raw)
        end

        # 发起一次 JSON-RPC 请求并等结果。超时只取消本次调用。
        def request(method : String, params : JSON::Any? = nil,
                    timeout : Time::Span = @call_timeout) : JSON::Any
          # connecting 阶段（握手/发现）走本方法，不能再触发 ensure_ready 自锁。
          ensure_ready unless @state.connecting?
          touch
          mark_busy
          id = next_id
          channel = Channel(Protocol::Message | Exception).new(1)
          @pending_mutex.synchronize { @pending[id] = channel }
          payload = {
            "jsonrpc" => "2.0",
            "id"      => id,
            "method"  => method,
            "params"  => params || JSON.parse("{}"),
          }.to_json
          write(payload)
          message = receive_response(id, channel, timeout)
          raise message.as(Exception) if message.is_a?(Exception)
          if error = message.error
            raise RpcError.new(error.code, error.message, error.data)
          end
          message.result || JSON.parse("{}")
        rescue ex : RpcError
          raise ex
        rescue ex : Transport::ClosedError | Transport::StdioError
          degrade!("传输中断: #{ex.message}")
          raise ConnectionError.new(ex.message.to_s)
        ensure
          @pending_mutex.synchronize { @pending.delete(id) }
          mark_idle
        end

        # tools/call：参数原样透传，结果按协议解析（内容/structuredContent/isError）。
        def call_tool(name : String, arguments : JSON::Any,
                      timeout : Time::Span = @call_timeout) : Types::CallToolResult
          raw = request("tools/call",
            JSON.parse({"name" => name, "arguments" => arguments}.to_json), timeout)
          Types::CallToolResult.parse(raw)
        end

        # 取消一个在途请求：发 notifications/cancelled（尽力而为）。
        def cancel(id : String, reason : String = "client_cancelled") : Nil
          write(JSON.parse({
            "jsonrpc" => "2.0",
            "method"  => "notifications/cancelled",
            "params"  => {"requestId" => id, "reason" => reason},
          }.to_json).to_s)
        rescue ex : Transport::StdioError
          Log.debug { "取消通知发送失败: #{ex.message}" }
        end

        # 停止连接并回收进程树。幂等。
        def stop : Nil
          return if @state.stopped?
          @state = State::Stopped
          unregister("terminated")
          @transport.try(&.stop)
          @transport = nil
          fail_pending(ConnectionError.new("client 已停止"))
        end

        def touch : Nil
          @last_activity = Time.instant
        end

        # 断线重连：指数退避 + 抖动，成功后重新握手与发现。
        def reconnect! : Nil
          return if @state.stopped?
          unregister("terminated")
          @transport.try(&.stop)
          @transport = nil
          attempt = 0
          while attempt < @max_reconnect_attempts
            attempt += 1
            @reconnect_attempts = attempt
            sleep backoff(attempt)
            begin
              connect_once
              @state = State::Ready
              @reconnect_attempts = 0
              @last_error = nil
              Log.info { "MCP server #{@spec.command} 第 #{attempt} 次重连成功" }
              return
            rescue ex : ConnectionError | Transport::StdioError
              @last_error = ex.message
              Log.warn(exception: ex) { "MCP server #{@spec.command} 第 #{attempt} 次重连失败" }
            end
          end
          @state = State::Degraded
          raise ConnectionError.new("重连失败（#{@max_reconnect_attempts} 次）: #{@last_error}")
        end

        private def connect_once : Nil
          @state = State::Connecting
          @violation = nil
          @tools = [] of Protocol::Types::Tool
          @resources = [] of Protocol::Types::Resource
          @templates = [] of Protocol::Types::ResourceTemplate
          @prompts = [] of Protocol::Types::Prompt
          @discovery_errors.clear
          @catalog_ttl_ms = nil
          @catalog_cache_scope = nil
          @catalog_refreshed_at = nil
          transport = Transport::StdioTransport.new(@spec.command, @spec.args, @spec.env, @spec.chdir)
          begin
            transport.start
            @transport = transport
            start_reader(transport)
            handshake
            discover_catalogs
            register(transport)
          rescue ex : ::Exception
            # 启动/握手/发现任一异常先回收候选 transport/进程，再维持
            # degraded 交由监督方/ensure_ready 重连（契约 §5.3/§9）。
            begin
              transport.stop
            rescue
              nil
            end
            @transport = nil
            unregister("terminated")
            raise ex if ex.is_a?(ConnectionError) || ex.is_a?(Transport::StdioError)
            raise ConnectionError.new(ex.message.to_s)
          end
        end

        private def handshake : Nil
          begin
            raw = request("server/discover", nil, 10.seconds)
            discover = Types::DiscoverResult.parse(raw)
            @protocol_version = Protocol::Negotiation.client_pick(discover.protocol_versions) ||
                                discover.protocol_versions.first?
            @server_info = discover.server_info
            Log.debug { "server/discover 成功，协议 #{@protocol_version}" }
            return
          rescue RpcError
            Log.debug { "server/discover 不可用，回退 initialize" }
          end
          initialize_handshake
        end

        private def initialize_handshake : Nil
          versions = [Protocol::Negotiation.server_version(Protocol::LATEST)] + Protocol::Negotiation.server_versions
          versions.uniq!
          last_error : Exception? = nil
          versions.each do |candidate|
            error = try_initialize(candidate)
            return if error.nil?
            last_error = error
          end
          raise ConnectionError.new("握手失败: #{last_error.try(&.message)}")
        end

        private def try_initialize(candidate : String) : Exception?
          raw = request("initialize",
            JSON.parse({
              "protocolVersion" => candidate,
              "capabilities"    => {} of String => JSON::Any,
              "clientInfo"      => {"name" => "sebas", "version" => Sebas::VERSION},
            }.to_json), 10.seconds)
          @protocol_version = raw["protocolVersion"]?.try(&.as_s?) || candidate
          @server_info = Types::ServerInfo.parse(raw["serverInfo"]? || raw)
          write(JSON.parse({"jsonrpc" => "2.0", "method" => "notifications/initialized"}.to_json).to_s)
          Log.debug { "initialize 成功，协议 #{@protocol_version}" }
          nil
        rescue ex : RpcError | TimeoutError
          ex
        end

        private def discover_catalogs : Nil
          @discovering = true
          version = @protocol_version || Protocol::LATEST
          @discovery_errors.clear
          @catalog_ttl_ms = nil
          @catalog_cache_scope = nil
          @tools = discover_list("tools/list", "tools", version) { |raw| Types::Tool.parse(raw) }
          @resources = discover_list("resources/list", "resources", version) { |raw| Types::Resource.parse(raw) }
          @templates = discover_list("resources/templates/list", "resourceTemplates", version) do |raw|
            Types::ResourceTemplate.parse(raw)
          end
          @prompts = discover_list("prompts/list", "prompts", version) { |raw| Types::Prompt.parse(raw) }
          @catalog_refreshed_at = Time.instant
          @catalog_stale = false
          Log.debug { "发现完成: #{@tools.size} tools / #{@resources.size} resources / #{@templates.size} templates / #{@prompts.size} prompts" }
        ensure
          @discovering = false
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
              request(method, params, 10.seconds)
            rescue RpcError
              break
            end
            envelope = begin
              Types::ListEnvelope.parse(raw, version, method, items_key)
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

        private def start_reader(transport : Transport::StdioTransport) : Nil
          @reader = spawn do
            loop do
              line = transport.read_line
              if line.nil?
                on_disconnected("server 关闭 stdout")
                break
              end
              handle_line(line)
              break if @violation
            end
          rescue ex : Transport::StdioError
            on_disconnected(ex.message.to_s)
          end
        end

        private def handle_line(line : String) : Nil
          message = Protocol.parse_frame(line)
          case message.kind
          when .response?
            deliver(message)
          when .notification?
            handle_notification(message)
          when .request?
            respond_unsupported(message)
          end
        rescue ex : Protocol::Error
          degrade!("协议违规: #{ex.message}")
        end

        private def deliver(message : Protocol::Message) : Nil
          id = message.id.try(&.as_s?)
          return unless id
          channel = @pending_mutex.synchronize { @pending[id]? }
          channel.try(&.send(message))
        end

        private def handle_notification(message : Protocol::Message) : Nil
          case message.method
          when "notifications/tools/list_changed", "notifications/resources/list_changed",
               "notifications/prompts/list_changed"
            Log.debug { "收到 #{message.method}，下次请求前重新发现" }
            @catalog_stale = true
          end
          touch
        end

        # server→client 请求（sampling/roots/elicitation）：本包不声明这些能力，回 method not found。
        private def respond_unsupported(message : Protocol::Message) : Nil
          id = message.id
          return unless id
          write(JSON.parse({
            "jsonrpc" => "2.0",
            "id"      => id,
            "error"   => {"code" => -32601, "message" => "client does not implement #{message.method}"},
          }.to_json).to_s)
        rescue ex : Transport::StdioError
          Log.debug { "回退 server 请求失败: #{ex.message}" }
        end

        private def receive_response(id : String, channel : Channel(Protocol::Message | Exception),
                                     timeout : Time::Span) : Protocol::Message | Exception
          select
          when message = channel.receive
            touch
            message
          when timeout(timeout)
            @pending_mutex.synchronize { @pending.delete(id) }
            cancel(id, "timeout")
            raise TimeoutError.new("MCP 请求超时（#{timeout.total_seconds.round(1)}s）")
          end
        end

        private def write(payload : String) : Nil
          transport = @transport || raise Transport::ClosedError.new("transport 未就绪")
          transport.write_line(payload)
        rescue ex : Transport::StdioError
          degrade!(ex.message.to_s)
          raise ex
        end

        # 传输层失效：停 transport、唤醒等待者、置 degraded。
        private def on_disconnected(reason : String) : Nil
          return if @violation
          degrade!("连接断开: #{reason}")
        end

        private def degrade!(reason : String) : Nil
          return if @violation || @state.stopped?
          @violation = reason
          @last_error = reason
          @state = State::Degraded
          unregister("terminated")
          @transport.try(&.stop)
          @transport = nil
          fail_pending(ConnectionError.new(reason))
          Log.warn { "MCP server #{@spec.command} 降级: #{reason}" }
        end

        private def fail_pending(error : Exception) : Nil
          pending = @pending_mutex.synchronize do
            copy = @pending.dup
            @pending.clear
            copy
          end
          pending.each_value do |channel|
            channel.try(&.send(error))
          end
        end

        private def start_idle_watch : Nil
          return if @idle_timeout.total_seconds <= 0
          return if @idle_watch_started
          @idle_watch_started = true
          @idle_fiber = spawn do
            loop do
              sleep 1.second
              break if @state.stopped? || @state.disabled?
              if @state.ready? && idle_for? && @busy.zero?
                Log.info { "MCP server #{@spec.command} 空闲超时，回收连接" }
                idle_close
              end
            end
          end
        end

        private def idle_for? : Bool
          Time.instant - @last_activity > @idle_timeout
        end

        # 空闲只关闭当前 transport 并进入 degraded；下次请求可重连，
        # 不落入永久 stopped（M12-WP2 #1017，契约 §5.3）。
        private def idle_close : Nil
          return unless @state.ready?
          @state = State::Degraded
          @last_error = "idle timeout"
          @violation = "idle timeout"
          unregister("idle")
          @transport.try(&.stop)
          @transport = nil
        end

        private def backoff(attempt : Int32) : Time::Span
          base = BASE_BACKOFF * (2 ** (attempt - 1))
          half = (base.total_nanoseconds // 2).to_i64
          jitter_ns = half > 0 ? Random.rand(half) : 0_i64
          jitter = Time::Span.new(nanoseconds: jitter_ns)
          span = base + jitter
          span > MAX_BACKOFF ? MAX_BACKOFF : span
        end

        # 连接建立后登记。source/command/cwd 由 client 侧给出；owner 恒 nil
        # （stdio server 属 gateway 级资源，无特定 session）。
        private def register(transport : Transport::StdioTransport) : Nil
          registry = @registry
          return unless registry
          pid = transport.pid
          return unless pid
          unregister("terminated")
          command = ([@spec.command] + @spec.args).join(' ')
          @handle = registry.register(
            source: "mcp:#{@spec.command}",
            pid: pid,
            command: command,
            cwd: @spec.chdir,
            owner_ref: nil,
            timeout_ms: @call_timeout.total_milliseconds.to_i32,
            pgid_or_job: transport.job_ref || pid.to_s)
          @handle.try { |handle| registry.set_activity(handle.id, "idle") }
          Log.debug { "MCP server #{@spec.command} 已登记为 #{@handle.try(&.id)}" }
        end

        # 注销当前登记；幂等（Handle#finish 二次调用返回 false）。
        private def unregister(reason : String) : Nil
          handle = @handle
          return unless handle
          @handle = nil
          handle.finish(nil, reason)
        rescue ex
          Log.debug { "注销 MCP server 登记失败: #{ex.message}" }
        end

        # 活动级状态：仅展示，不参与 lifecycle；未登记时静默跳过。
        private def mark_busy : Nil
          handle = @handle
          return unless handle
          registry = @registry
          return unless registry
          first = @activity_mutex.synchronize do
            previous = @busy
            @busy += 1
            previous.zero?
          end
          registry.set_activity(handle.id, "busy") if first
        end

        private def mark_idle : Nil
          handle = @handle
          return unless handle
          registry = @registry
          return unless registry
          last = @activity_mutex.synchronize do
            @busy = @busy - 1 if @busy.positive?
            @busy.zero?
          end
          registry.set_activity(handle.id, "idle") if last
        end

        private def next_id : String
          @next_id += 1
          @next_id.to_s
        end
      end
    end
  end
end
