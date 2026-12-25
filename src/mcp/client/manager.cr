require "atomic"
require "io/error"
require "json"
require "random/secure"
require "set"
require "time"
require "../../platform/config/schema"
require "../../platform/keys/mcp_token_store"
require "../../platform/process_registry"
require "../../tools/registry"
require "../auth/client_auth"
require "../bridge/prompt_tools"
require "../bridge/resource_tools"
require "../bridge/tool_bridge"
require "./call_record"
require "./errors"
require "./server_runtime"

module Sebas
  module Mcp
    module Client
      # M12-WP2 #1017：gateway 内嵌的 MCP Client Manager。
      # - 每个 enabled server 一个 Client 与一个监督 fiber（有界指数退避重连）；
      # - 状态/目录只读快照；Manager 是桥接层唯一目录来源；
      # - stdio 复用 ProcessTree/ProcessRegistry；HTTP 每请求独立客户端；
      # - 并发预算、有界调用记录与安全摘要；token_ref/OAuth 绑定解析；
      # - 只读查询端口供 WP3 管理面消费（不另建历史副本）。
      class Manager
        Log              = Sebas::Log.for("mcp.client.manager")
        MAX_CALL_RECORDS = 1000

        class Options
          property vault : ::Sebas::Platform::Keys::Vault? = nil
          property process_registry : ::Sebas::Platform::ProcessRegistry? = nil
          property token_store : Auth::TokenStore? = nil
          property http_transport_factory : Proc(::Sebas::Platform::Config::McpClientServerConfig, Transport::StreamableHttpTransport)? = nil
          property? allow_loopback_http_for_tests : Bool = false
          property test_allowed_addresses : Array(String) = [] of String
          property dns_resolver : Proc(String, Int32, Array(String))? = nil
          property auth_metadata = {} of String => Tuple(Auth::ProtectedResourceMetadata, Auth::AuthorizationServerMetadata)
          property auth_token_endpoints = {} of String => Auth::TokenEndpoint
          property drain_timeout : Time::Span = 5.seconds
          property reconnect_base : Time::Span = 100.milliseconds
          property reconnect_max : Time::Span = 2.seconds
          property initial_wait : Time::Span = 2.seconds
        end

        getter generation : Int64
        getter config : ::Sebas::Platform::Config::McpConfig
        getter options : Options

        @runtimes = {} of String => ServerRuntime
        @call_records = [] of CallRecord
        @call_index = {} of String => CallRecord
        @records_mutex = Mutex.new
        @lifecycle_mutex = Mutex.new
        @connect_mutex = Mutex.new
        @accepting = Atomic(Bool).new(true)
        @started = false
        @stopped = false

        def initialize(@config : ::Sebas::Platform::Config::McpConfig,
                       @generation : Int64 = 0_i64, options : Options? = nil)
          @options = options || Options.new
          @config.servers.each do |id, server_config|
            @runtimes[id] = ServerRuntime.new(id, server_config, @generation)
          end
        end

        def server_ids : Array(String)
          @runtimes.keys.sort!
        end

        def accepting? : Bool
          @accepting.get
        end

        def started? : Bool
          @started
        end

        def stopped? : Bool
          @stopped
        end

        # 启动所有 enabled server 的监督 fiber；并发连接，单点失败只进入 degraded，
        # 不阻塞其他 server 或 gateway。
        def start(startup_wait : Time::Span? = nil) : Nil
          should_start = @lifecycle_mutex.synchronize do
            next false if @started || @stopped
            @started = true
            true
          end
          return unless should_start
          @runtimes.each_value do |runtime|
            if runtime.enabled?
              runtime.set_state(ServerState::Connecting)
              spawn(name: "sebas-mcp-#{runtime.id}") { supervise(runtime) }
            else
              runtime.set_state(ServerState::Disabled)
            end
          end
          wait_until_settled(startup_wait || @options.initial_wait)
        end

        # 等待所有 enabled server 离开 connecting（ready/degraded）。
        def wait_until_settled(timeout : Time::Span = 5.seconds) : Bool
          deadline = Time.instant + timeout
          loop do
            settled = @runtimes.each_value.all? do |runtime|
              !runtime.enabled? || runtime.state != ServerState::Connecting
            end
            return true if settled
            return false if Time.instant >= deadline
            sleep 10.milliseconds
          end
        end

        # 停止 Manager：先拒绝新调用，等待在途调用 drain（可给 0 表示立即），
        # 然后回收 stdio 进程树/HTTP 在途请求，状态置 stopped。
        def stop(drain_timeout : Time::Span = 0.seconds) : Nil
          return if @stopped
          @stopped = true
          @accepting.set(false)
          if drain_timeout > Time::Span.zero
            deadline = Time.instant + drain_timeout
            while active_calls > 0 && Time.instant < deadline
              sleep 10.milliseconds
            end
          end
          @runtimes.each_value do |runtime|
            runtime.stop_flag!
            runtime.stop_client
            runtime.stop_http
            runtime.set_state(ServerState::Stopped)
          end
        end

        # 当前所有 server 的只读状态快照（稳定排序，不含秘密）。
        def statuses : Array(ServerStatus)
          server_ids.map { |id| @runtimes[id].status }
        end

        def server_status(server_id : String) : ServerStatus?
          @runtimes[server_id]?.try(&.status)
        end

        def active_calls : Int32
          @runtimes.each_value.sum(0, &.active_calls)
        end

        def discovery_errors(server_id : String) : Array(String)
          @runtimes[server_id]?.try(&.discovery_errors.dup) || [] of String
        end

        def catalog_ttl_ms(server_id : String) : Int64?
          @runtimes[server_id]?.try(&.ttl_ms)
        end

        def catalog_cache_scope(server_id : String) : String?
          @runtimes[server_id]?.try(&.cache_scope)
        end

        def note_discovery_error(server_id : String, message : String?) : Nil
          @runtimes[server_id]?.try(&.add_discovery_error(message))
        end

        # 当前 server 目录快照（必要时按 list_changed / ttlMs 刷新）；不可用时 nil。
        def catalog(server_id : String) : Catalog?
          runtime = ready_runtime(server_id)
          return unless runtime
          refresh_catalog_if_needed(runtime)
          return unless runtime.state == ServerState::Ready
          runtime.catalog
        end

        def remote_tools(server_id : String) : Array(Bridge::RemoteTool)
          runtime = ready_runtime(server_id)
          return [] of Bridge::RemoteTool unless runtime
          refresh_catalog_if_needed(runtime)
          return [] of Bridge::RemoteTool unless runtime.state == ServerState::Ready
          runtime.tools.dup
        end

        # 由当前 generation 目录快照投影本 turn 的 MCP 工具（含每 server 四个通用
        # resource/prompt 工具）；与内置/插件或重复发现撞名的条目隐藏并记发现错误，
        # 不中断后续合法条目，也不事后盲删既有工具。
        def projected_tools(reserved_names : Set(String) = Set(String).new,
                            call_handler : Proc(String, String, JSON::Any?, Tools::ToolContext, String, Protocol::Types::CallToolResult)? = nil,
                            *,
                            resource_reader : Proc(String, String, String)? = nil,
                            prompt_fetcher : Proc(String, String, String)? = nil) : Array(Tools::Tool)
          tools = [] of Tools::Tool
          emitted = Set(String).new
          server_ids.each do |server_id|
            runtime = ready_runtime(server_id)
            next unless runtime
            refresh_catalog_if_needed(runtime)
            next unless runtime.state == ServerState::Ready
            append_projected_remote_tools(runtime, reserved_names, emitted, call_handler, tools)
            append_projected_generic_tools(runtime, reserved_names, emitted, tools,
              resource_reader, prompt_fetcher)
          end
          tools
        end

        # 调用工具：并发预算、有界调用记录、稳定错误分类；失败抛 CallError 子类
        # 由 McpTool 的 ResultMapper 映射为结构化 ToolResult。
        # ameba:disable Metrics/CyclomaticComplexity — 准入/并发/记录/错误分类统一路径
        def call_tool(server_id : String, tool : String, args : JSON::Any,
                      ctx : Tools::ToolContext, request_id : String? = nil) : Protocol::Types::CallToolResult
          rid = request_id || generate_request_id
          record = start_record(rid, server_id, tool)
          runtime = @runtimes[server_id]?
          unless runtime
            fail_record(record, "failed", "unknown_server", "unavailable")
            raise CallUnavailableError.new("未知 MCP server：#{server_id}")
          end
          if @accepting.get && runtime.enabled? && runtime.state == ServerState::Degraded
            connect_once(runtime)
          end
          unless @accepting.get && runtime.enabled? && runtime.state == ServerState::Ready
            fail_record(record, "failed", "unavailable", "unavailable")
            raise CallUnavailableError.new("MCP server #{server_id} 当前不可用")
          end
          unless runtime.try_acquire
            fail_record(record, "failed", "busy", "busy")
            raise CallBusyError.new("MCP server #{server_id} 并发预算已满")
          end
          begin
            result = if runtime.transport == "stdio"
                       call_stdio(runtime, tool, args)
                     else
                       call_http(runtime, tool, args)
                     end
            mapped = Bridge::ResultMapper.map(result, effective_max_bytes(runtime))
            CallSummary.apply(record, mapped.output, mapped.ok?,
              mapped.output.includes?(Bridge::ResultMapper::TRUNCATED))
            finish_record(record, "completed", nil, mapped.ok? ? "ok" : "error")
            result
          rescue ex : ::Exception
            status, code, category = classify_error(ex)
            fail_record(record, status, code, category)
            raise wrap_error(ex)
          ensure
            runtime.release
          end
        end

        def read_resource(server_id : String, uri : String) : String
          execute_text_call(server_id, "resource.read") do |runtime|
            if runtime.transport == "stdio"
              stdio = runtime.stdio_client || raise CallUnavailableError.new("MCP stdio client 未连接")
              stdio.read_resource(uri)
            else
              http = runtime.http_client || raise CallUnavailableError.new("MCP HTTP client 未连接")
              http.read_resource(uri)
            end
          end
        end

        def get_prompt(server_id : String, name : String, arguments : Hash(String, String)? = nil) : String
          execute_text_call(server_id, "prompt.get") do |runtime|
            if runtime.transport == "stdio"
              stdio = runtime.stdio_client || raise CallUnavailableError.new("MCP stdio client 未连接")
              stdio.get_prompt(name, arguments)
            else
              http = runtime.http_client || raise CallUnavailableError.new("MCP HTTP client 未连接")
              http.get_prompt(name, arguments)
            end
          end
        end

        # 只读查询端口（WP3 `mcp.calls.get` 直接读取，不另建历史副本）。
        def call_record(request_id : String) : CallRecord?
          @records_mutex.synchronize { @call_index[request_id]? }
        end

        def recent_calls(limit : Int32 = 100) : Array(CallRecord)
          @records_mutex.synchronize do
            return [] of CallRecord if limit <= 0
            @call_records.last(Math.min(limit, @call_records.size)).reverse
          end
        end

        def call_records : Array(CallRecord)
          @records_mutex.synchronize { @call_records.dup }
        end

        private def ready_runtime(server_id : String) : ServerRuntime?
          runtime = @runtimes[server_id]?
          return unless runtime && runtime.enabled? && runtime.state == ServerState::Ready
          runtime
        end

        private def supervise(runtime : ServerRuntime) : Nil
          attempt = 0
          loop do
            break if @stopped || runtime.stopped?
            if runtime.state == ServerState::Ready
              monitor_ready_runtime(runtime)
              sleep 50.milliseconds
              next
            end
            if runtime.state == ServerState::Degraded
              attempt += 1
              runtime.reconnect_attempts = attempt
              sleep(backoff(attempt))
              break if @stopped || runtime.stopped?
            end
            runtime.set_state(ServerState::Connecting)
            connect_once(runtime)
            break if @stopped || runtime.stopped?
            if runtime.state == ServerState::Ready
              attempt = 0
              runtime.reconnect_attempts = 0
            end
          end
        rescue ex : ::Exception
          runtime.set_state(ServerState::Degraded, sanitize(ex.message))
        end

        private def monitor_ready_runtime(runtime : ServerRuntime) : Nil
          return unless stdio = runtime.stdio_client
          return unless stdio.state.degraded? || stdio.state.stopped?
          reason = sanitize(stdio.last_error || "stdio connection lost")
          runtime.stop_client
          runtime.clear_catalog
          runtime.set_state(ServerState::Degraded, reason)
        end

        private def backoff(attempt : Int32) : Time::Span
          exponent = [attempt - 1, 6].min
          base = @options.reconnect_base * (1 << exponent)
          capped = base > @options.reconnect_max ? @options.reconnect_max : base
          jitter = capped / 4
          capped + (jitter > Time::Span.zero ? Random.rand(jitter.total_milliseconds.to_i).milliseconds : Time::Span.zero)
        end

        private def connect_once(runtime : ServerRuntime) : Nil
          @connect_mutex.synchronize do
            started = Time.instant
            begin
              case runtime.transport
              when "stdio"
                connect_stdio(runtime)
              when "streamable-http"
                connect_http(runtime)
              else
                raise CallUnavailableError.new("不支持的 transport：#{runtime.transport}")
              end
              if @stopped || runtime.stopped?
                runtime.stop_client
                runtime.stop_http
                runtime.clear_catalog
                runtime.set_state(ServerState::Stopped)
                return
              end
              runtime.latency_ms = (Time.instant - started).total_milliseconds.to_i64
              runtime.set_state(ServerState::Ready)
            rescue ex : ::Exception
              runtime.stop_client
              runtime.stop_http
              runtime.clear_catalog
              runtime.set_state(ServerState::Degraded, sanitize(ex.message))
            end
          end
        end

        private def connect_stdio(runtime : ServerRuntime) : Nil
          sc = runtime.config
          command = sc.command
          raise CallUnavailableError.new("stdio command 未配置") if command.nil? || command.empty?
          spec = ServerSpec.new(command, sc.args, env: sc.env, chdir: sc.cwd)
          client = StdioClient.new(spec,
            call_timeout: sc.timeout_ms.milliseconds,
            idle_timeout: sc.idle_timeout_ms.milliseconds,
            registry: @options.process_registry || ::Sebas::Platform::ProcessRegistry.shared)
          client.start
          runtime.stdio_client = client
          apply_stdio_catalog(runtime, client)
        end

        private def connect_http(runtime : ServerRuntime) : Nil
          sc = runtime.config
          url = sc.url
          raise CallUnavailableError.new("HTTP url 未配置") if url.nil? || url.empty?
          auth = runtime.auth || build_auth(runtime)
          runtime.auth = auth
          client = build_http_client(runtime, auth)
          runtime.http_client = client
          begin
            client.handshake!
            client.discover_catalogs!
          rescue ex : Transport::Unauthorized
            raise ex unless auth
            auth.force_refresh!
            client = build_http_client(runtime, auth)
            runtime.http_client = client
            client.handshake!
            client.discover_catalogs!
          end
          apply_http_catalog(runtime, client)
        end

        private def build_auth(runtime : ServerRuntime) : Auth::ClientAuth?
          return unless runtime.config.auth
          store = @options.token_store
          if store.nil?
            vault = @options.vault
            raise CallAuthError.new("MCP auth 需要可用 vault") if vault.nil?
            store = Auth::TokenStore.new(::Sebas::Platform::Keys::McpTokenStore.new(vault))
          end
          pair = @options.auth_metadata[runtime.id]?
          prm = pair.try(&.[0])
          as_meta = pair.try(&.[1])
          endpoint = @options.auth_token_endpoints[runtime.id]?
          Auth::ClientAuth.from_config(runtime.id, runtime.config, store,
            metadata: prm,
            as_metadata: as_meta,
            token_endpoint: endpoint,
            allow_loopback_http_for_tests: @options.allow_loopback_http_for_tests?,
            test_allowed_addresses: @options.test_allowed_addresses,
            timeout: runtime.config.timeout_ms.milliseconds)
        end

        private def build_http_transport(runtime : ServerRuntime,
                                         auth : Auth::ClientAuth?) : Transport::StreamableHttpTransport
          sc = runtime.config
          if factory = @options.http_transport_factory
            return factory.call(sc)
          end
          token_provider = nil.as(Proc(String)?)
          if auth
            token_provider = -> { auth.token_for }
          end
          Transport::StreamableHttpTransport.new(sc.url.to_s,
            Hash(String, String).new,
            allow_private: @options.allow_loopback_http_for_tests?,
            timeout: sc.timeout_ms.milliseconds,
            test_allowed_addresses: @options.test_allowed_addresses,
            max_response_bytes: sc.max_response_bytes,
            dns_resolver: @options.dns_resolver,
            token_provider: token_provider)
        end

        private def build_http_client(runtime : ServerRuntime, auth : Auth::ClientAuth?) : HttpClient
          placeholder = build_http_transport(runtime, auth)
          factory = -> { build_http_transport(runtime, auth) }
          HttpClient.new(placeholder, runtime.config.timeout_ms.milliseconds,
            transport_factory: factory)
        end

        private def apply_stdio_catalog(runtime : ServerRuntime, client : StdioClient) : Nil
          apply_catalog(runtime, client.protocol_version, client.tools, client.resources,
            client.templates, client.prompts, client.discovery_errors,
            client.catalog_ttl_ms, client.catalog_cache_scope)
        end

        private def apply_http_catalog(runtime : ServerRuntime, client : HttpClient) : Nil
          apply_catalog(runtime, client.protocol_version, client.tools, client.resources,
            client.templates, client.prompts, client.discovery_errors,
            client.catalog_ttl_ms, client.catalog_cache_scope)
        end

        private def apply_catalog(runtime : ServerRuntime, protocol_version : String?,
                                  raw_tools : Array(Protocol::Types::Tool),
                                  raw_resources : Array(Protocol::Types::Resource),
                                  raw_templates : Array(Protocol::Types::ResourceTemplate),
                                  raw_prompts : Array(Protocol::Types::Prompt),
                                  client_errors : Array(String),
                                  ttl_ms : Int64?, cache_scope : String?) : Nil
          errors = [] of String
          tools = filter_tools(runtime.id, raw_tools, errors)
          resources = filter_resources(raw_resources, errors)
          templates = filter_templates(raw_templates, errors)
          prompts = filter_prompts(raw_prompts, errors)
          max_bytes = catalog_max_bytes(runtime.config)
          catalog = Catalog.new(runtime.id, resources: resources, templates: templates,
            prompts: prompts, scope: ->(_uri : String) { true }, max_bytes: max_bytes)
          all_errors = client_errors + errors
          runtime.apply_catalog(protocol_version, tools, catalog, ttl_ms, cache_scope, all_errors)
        end

        private def filter_tools(server_id : String, raw : Array(Protocol::Types::Tool),
                                 errors : Array(String)) : Array(Bridge::RemoteTool)
          seen = Set(String).new
          result = [] of Bridge::RemoteTool
          raw.each do |tool|
            begin
              Bridge::Naming.qualified(server_id, tool.name)
            rescue ex : Bridge::NamingError
              errors << "tool #{tool.name}: #{ex.message}"
              next
            end
            unless seen.add?(tool.name)
              errors << "duplicate tool name: #{tool.name}"
              next
            end
            result << Bridge::RemoteTool.new(tool, Bridge::Annotations.from(tool.annotations))
          end
          result
        end

        private def filter_resources(raw : Array(Protocol::Types::Resource),
                                     errors : Array(String)) : Array(Protocol::Types::Resource)
          seen = Set(String).new
          result = [] of Protocol::Types::Resource
          raw.each do |resource|
            unless seen.add?(resource.uri)
              errors << "duplicate resource URI: #{resource.uri}"
              next
            end
            result << resource
          end
          result
        end

        private def filter_templates(raw : Array(Protocol::Types::ResourceTemplate),
                                     errors : Array(String)) : Array(Protocol::Types::ResourceTemplate)
          seen = Set(String).new
          result = [] of Protocol::Types::ResourceTemplate
          raw.each do |template|
            unless seen.add?(template.uri_template)
              errors << "duplicate resource template: #{template.uri_template}"
              next
            end
            result << template
          end
          result
        end

        private def filter_prompts(raw : Array(Protocol::Types::Prompt),
                                   errors : Array(String)) : Array(Protocol::Types::Prompt)
          seen = Set(String).new
          result = [] of Protocol::Types::Prompt
          raw.each do |prompt|
            unless seen.add?(prompt.name)
              errors << "duplicate prompt name: #{prompt.name}"
              next
            end
            result << prompt
          end
          result
        end

        private def refresh_catalog_if_needed(runtime : ServerRuntime) : Nil
          return unless runtime.state == ServerState::Ready
          stale = runtime.client_catalog_stale? ||
                  (client_protocol(runtime) != runtime.protocol_version)
          return unless stale
          begin
            if stdio = runtime.stdio_client
              stdio.refresh_catalog_if_needed
              apply_stdio_catalog(runtime, stdio)
            elsif http = runtime.http_client
              http.refresh_catalog_if_needed
              apply_http_catalog(runtime, http)
            end
          rescue ex : ::Exception
            runtime.stop_client
            runtime.clear_catalog
            runtime.set_state(ServerState::Degraded, sanitize(ex.message))
          end
        end

        private def client_protocol(runtime : ServerRuntime) : String?
          if stdio = runtime.stdio_client
            stdio.protocol_version
          elsif http = runtime.http_client
            http.protocol_version
          end
        end

        private def append_projected_remote_tools(runtime : ServerRuntime, reserved_names : Set(String),
                                                  emitted : Set(String),
                                                  call_handler : Proc(String, String, JSON::Any?, Tools::ToolContext, String, Protocol::Types::CallToolResult)?,
                                                  tools : Array(Tools::Tool)) : Nil
          runtime.tools.each do |remote|
            qualified = begin
              Bridge::Naming.qualified(runtime.id, remote.tool.name)
            rescue ex : Bridge::NamingError
              runtime.add_discovery_error("tool #{remote.tool.name}: #{ex.message}")
              next
            end
            if reserved_names.includes?(qualified) || emitted.includes?(qualified)
              runtime.add_discovery_error("tool name conflict: #{qualified}")
              next
            end
            emitted.add(qualified)
            policy = Bridge::ToolPolicy.resolve(remote.annotations, Bridge::HostOverride.new)
            legacy = ->(_name : String, _args : JSON::Any?) do
              raise CallUnavailableError.new("contextual caller not wired")
            end
            tool = Bridge::McpTool.new(legacy, runtime.id, remote.tool, policy,
              effective_max_bytes(runtime))
            server_id = runtime.id
            tool.contextual_caller = ->(remote_name : String, args : JSON::Any?, ctx : Tools::ToolContext, request_id : String) do
              call_args = args || JSON::Any.new(nil)
              if handler = call_handler
                handler.call(server_id, remote_name, call_args, ctx, request_id)
              else
                call_tool(server_id, remote_name, call_args, ctx, request_id)
              end
            end
            tools << tool
          end
        end

        private def append_projected_generic_tools(runtime : ServerRuntime, reserved_names : Set(String),
                                                   emitted : Set(String),
                                                   tools : Array(Tools::Tool),
                                                   resource_reader : Proc(String, String, String)?,
                                                   prompt_fetcher : Proc(String, String, String)?) : Nil
          server_id = runtime.id
          current = runtime.catalog
          provider = -> { catalog(server_id) || Catalog.new(server_id) }
          reader = ->(uri : String) do
            if custom = resource_reader
              custom.call(server_id, uri)
            else
              read_resource(server_id, uri)
            end
          end
          fetcher = ->(name : String) do
            if custom = prompt_fetcher
              custom.call(server_id, name)
            else
              get_prompt(server_id, name)
            end
          end
          generic = [
            Bridge::ResourceListTool.new(current, catalog_provider: provider),
            Bridge::ResourceReadTool.new(current, reader,
              catalog_provider: provider),
            Bridge::PromptListTool.new(current, catalog_provider: provider),
            Bridge::PromptGetTool.new(current, fetcher,
              catalog_provider: provider),
          ] of Tools::Tool
          generic.each do |tool|
            if reserved_names.includes?(tool.name) || emitted.includes?(tool.name)
              runtime.add_discovery_error("tool name conflict: #{tool.name}")
              next
            end
            emitted.add(tool.name)
            tools << tool
          end
        end

        private def call_stdio(runtime : ServerRuntime, tool : String,
                               args : JSON::Any) : Protocol::Types::CallToolResult
          client = runtime.stdio_client || raise CallUnavailableError.new("MCP stdio client 未连接")
          if client.state.degraded? || client.state.stopped?
            begin
              client.ensure_ready
            rescue ex : ::Exception
              degrade_runtime(runtime, ex.message)
              raise CallUnavailableError.new("MCP server #{runtime.id} 连接已断开")
            end
          end
          begin
            client.call_tool(tool, args, runtime.config.timeout_ms.milliseconds)
          rescue ex : TimeoutError
            raise ex
          rescue ex : ConnectionError
            degrade_runtime(runtime, ex.message)
            raise ex
          end
        end

        private def call_http(runtime : ServerRuntime, tool : String,
                              args : JSON::Any) : Protocol::Types::CallToolResult
          client = runtime.http_client || raise CallUnavailableError.new("MCP HTTP client 未连接")
          auth = runtime.auth
          begin
            client.call_tool(tool, args)
          rescue ex : Transport::Unauthorized
            raise ex unless auth
            begin
              auth.force_refresh!
            rescue err : Auth::AuthError
              degrade_runtime(runtime, err.message)
              raise CallAuthError.new(sanitize(err.message))
            end
            begin
              client.call_tool(tool, args)
            rescue Transport::Unauthorized
              degrade_runtime(runtime, "鉴权失败（已刷新一次）")
              raise CallAuthError.new("MCP server 鉴权失败（已刷新一次）")
            rescue err : Auth::AuthError
              degrade_runtime(runtime, err.message)
              raise CallAuthError.new(sanitize(err.message))
            end
          rescue ex : Auth::AuthError
            degrade_runtime(runtime, ex.message)
            raise CallAuthError.new(sanitize(ex.message))
          rescue ex : Transport::GuardError
            raise CallUnavailableError.new(sanitize(ex.message))
          rescue IO::TimeoutError
            raise CallTimeoutError.new("MCP HTTP 调用超时")
          rescue ex : Transport::HttpStatusError
            raise CallOutcomeUnknownError.new(sanitize(ex.message))
          rescue ex : Transport::StreamableHttpError | IO::Error | Socket::Error
            degrade_runtime(runtime, ex.message)
            raise CallOutcomeUnknownError.new(sanitize(ex.message))
          end
        end

        private def degrade_runtime(runtime : ServerRuntime, reason : String?) : Nil
          runtime.stop_client
          runtime.stop_http
          runtime.clear_catalog
          runtime.set_state(ServerState::Degraded, sanitize(reason))
        end

        private def execute_text_call(server_id : String, tool_name : String,
                                      &block : ServerRuntime -> String) : String
          rid = generate_request_id
          record = start_record(rid, server_id, tool_name)
          runtime = @runtimes[server_id]?
          unless runtime
            fail_record(record, "failed", "unknown_server", "unavailable")
            raise CallUnavailableError.new("未知 MCP server：#{server_id}")
          end
          if @accepting.get && runtime.enabled? && runtime.state == ServerState::Degraded
            connect_once(runtime)
          end
          unless @accepting.get && runtime.enabled? && runtime.state == ServerState::Ready
            fail_record(record, "failed", "unavailable", "unavailable")
            raise CallUnavailableError.new("MCP server #{server_id} 当前不可用")
          end
          unless runtime.try_acquire
            fail_record(record, "failed", "busy", "busy")
            raise CallBusyError.new("MCP server #{server_id} 并发预算已满")
          end
          begin
            output = block.call(runtime)
            CallSummary.apply(record, output, true, false)
            finish_record(record, "completed", nil, "ok")
            output
          rescue ex : ::Exception
            status, code, category = classify_error(ex)
            fail_record(record, status, code, category)
            raise wrap_error(ex)
          ensure
            runtime.release
          end
        end

        private def classify_error(error : Exception) : {String, String, String}
          case error
          when CallTimeoutError, TimeoutError, IO::TimeoutError
            {"timeout", "timeout", "timeout"}
          when CallCancelledError
            {"cancelled", "cancelled", "cancelled"}
          when CallAuthError, Transport::Unauthorized, Auth::AuthError
            {"failed", "auth_failed", "auth_failed"}
          when CallBusyError
            {"failed", "busy", "busy"}
          when CallUnavailableError
            {"failed", "unavailable", "unavailable"}
          when Transport::GuardError
            {"failed", "guard_denied", "unavailable"}
          when Protocol::Error
            {"failed", "invalid_response", "invalid_arguments"}
          else
            {"outcome_unknown", "outcome_unknown", "outcome_unknown"}
          end
        end

        private def wrap_error(error : Exception) : Exception
          case error
          when CallError, Protocol::Error
            error
          when TimeoutError, IO::TimeoutError
            CallTimeoutError.new(sanitize(error.message))
          when Transport::Unauthorized, Auth::AuthError
            CallAuthError.new(sanitize(error.message))
          when Transport::GuardError
            CallUnavailableError.new(sanitize(error.message))
          else
            CallOutcomeUnknownError.new(sanitize(error.message))
          end
        end

        private def effective_max_bytes(runtime : ServerRuntime) : Int64
          configured = runtime.config.max_response_bytes
          configured > Bridge::ResultMapper::DEFAULT_MAX_BYTES ? Bridge::ResultMapper::DEFAULT_MAX_BYTES : configured
        end

        private def catalog_max_bytes(config : ::Sebas::Platform::Config::McpClientServerConfig) : Int32
          configured = config.max_response_bytes
          hard = Catalog::MAX_BYTES.to_i64
          value = configured > hard ? hard : configured
          value = 1_i64 if value < 1_i64
          value > Int32::MAX ? Int32::MAX : value.to_i32
        end

        private def generate_request_id : String
          loop do
            candidate = "mcpcall-#{@generation}-#{Random::Secure.hex(8)}"
            exists = @records_mutex.synchronize { @call_index.has_key?(candidate) }
            return candidate unless exists
          end
        end

        private def start_record(request_id : String, server_id : String, tool : String) : CallRecord
          @records_mutex.synchronize do
            record = CallRecord.new(request_id, server_id, tool, @generation)
            @call_records << record
            @call_index[request_id] = record
            while @call_records.size > MAX_CALL_RECORDS
              evicted = @call_records.shift
              @call_index.delete(evicted.request_id)
            end
            record
          end
        end

        private def finish_record(record : CallRecord, status : String, error_code : String?,
                                  category : String) : Nil
          @records_mutex.synchronize do
            record.status = status
            record.duration_ms = record.elapsed_ms
            record.error_code = error_code
            record.category = category
          end
        end

        private def fail_record(record : CallRecord, status : String, error_code : String,
                                category : String) : Nil
          @records_mutex.synchronize do
            record.status = status
            record.duration_ms = record.elapsed_ms
            record.error_code = error_code
            record.category = category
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
