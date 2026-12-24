require "atomic"
require "set"
require "../../tools/registry"
require "./call_record"
require "./errors"
require "./manager"

module Sebas
  module Mcp
    module Client
      # M12-WP2 #1017：单个 MCP generation 的不可变运行快照（Manager + config +
      # generation）。Gateway 原子持有当前快照；prepare 失败回收候选 Manager，
      # commit 后先 seal 旧代再 drain，seal 后不得再登记新调用。
      class RuntimeSnapshot
        getter generation : Int64
        getter config : ::Sebas::Platform::Config::McpConfig
        getter manager : Manager

        @sealed = Atomic(Bool).new(false)
        @committed = Atomic(Bool).new(false)
        @active_calls = 0
        @state_mutex = Mutex.new

        def initialize(@generation : Int64, @config : ::Sebas::Platform::Config::McpConfig,
                       @manager : Manager)
        end

        def self.prepare(generation : Int64, config : ::Sebas::Platform::Config::McpConfig,
                         options : Manager::Options? = nil,
                         startup_wait : Time::Span? = nil) : RuntimeSnapshot
          manager = Manager.new(config, generation, options)
          begin
            manager.start(startup_wait)
            new(generation, config, manager)
          rescue ex : ::Exception
            manager.stop(Time::Span.zero)
            raise ex
          end
        end

        def committed? : Bool
          @committed.get
        end

        def commit! : RuntimeSnapshot
          @committed.set(true)
          self
        end

        def sealed? : Bool
          @sealed.get
        end

        # 封口：此后 begin_call 返回 nil；已登记的在途调用继续。
        def seal! : Nil
          @state_mutex.synchronize { @sealed.set(true) }
        end

        # 调用准入与快照选择同一边界：seal 后不得再登记。
        def begin_call(server_id : String, tool : String, ctx : Tools::ToolContext,
                       request_id : String) : CallLease?
          @state_mutex.synchronize do
            return if @sealed.get
            @active_calls += 1
            CallLease.new(self, server_id, tool, ctx, request_id)
          end
        end

        def call_tool(server_id : String, tool : String, args : JSON::Any,
                      ctx : Tools::ToolContext, request_id : String) : Protocol::Types::CallToolResult
          lease = begin_call(server_id, tool, ctx, request_id)
          raise CallUnavailableError.new("MCP generation #{@generation} 已封口") if lease.nil?
          begin
            @manager.call_tool(server_id, tool, args, ctx, request_id)
          ensure
            lease.finish
          end
        end

        def read_resource(server_id : String, uri : String) : String
          with_lease { @manager.read_resource(server_id, uri) }
        end

        def get_prompt(server_id : String, name : String,
                       arguments : Hash(String, String)? = nil) : String
          with_lease { @manager.get_prompt(server_id, name, arguments) }
        end

        private def with_lease(& : -> T) : T forall T
          @state_mutex.synchronize do
            raise CallUnavailableError.new("MCP generation #{@generation} 已封口") if @sealed.get
            @active_calls += 1
          end
          begin
            yield
          ensure
            finish_lease
          end
        end

        def finish_lease : Nil
          @state_mutex.synchronize do
            @active_calls -= 1 if @active_calls.positive?
          end
        end

        def active_calls : Int32
          @state_mutex.synchronize { @active_calls }
        end

        # 等待在途调用结束；返回是否在 deadline 内 drain 完成。
        def drain!(timeout : Time::Span = 5.seconds) : Bool
          deadline = Time.instant + timeout
          loop do
            return true if active_calls == 0
            return false if Time.instant >= deadline
            sleep 10.milliseconds
          end
        end

        def stop! : Nil
          seal!
          @manager.stop(Time::Span.zero)
        end

        # 候选回滚：未提交的候选停止并回收；已提交快照不因回滚误停。
        def rollback! : Nil
          return if committed?
          stop!
        end

        def projected_tools(reserved_names : Set(String) = Set(String).new) : Array(Tools::Tool)
          return [] of Tools::Tool if sealed?
          handler = ->(server_id : String, tool : String, args : JSON::Any?, ctx : Tools::ToolContext, request_id : String) do
            call_tool(server_id, tool, args || JSON::Any.new(nil), ctx, request_id)
          end
          @manager.projected_tools(reserved_names, handler,
            resource_reader: ->(server_id : String, uri : String) { read_resource(server_id, uri) },
            prompt_fetcher: ->(server_id : String, name : String) { get_prompt(server_id, name) })
        end

        def statuses : Array(ServerStatus)
          @manager.statuses
        end

        def server_status(server_id : String) : ServerStatus?
          @manager.server_status(server_id)
        end

        def catalog(server_id : String) : Catalog?
          @manager.catalog(server_id)
        end

        def remote_tools(server_id : String) : Array(Bridge::RemoteTool)
          @manager.remote_tools(server_id)
        end

        def discovery_errors(server_id : String) : Array(String)
          @manager.discovery_errors(server_id)
        end

        def catalog_ttl_ms(server_id : String) : Int64?
          @manager.catalog_ttl_ms(server_id)
        end

        def catalog_cache_scope(server_id : String) : String?
          @manager.catalog_cache_scope(server_id)
        end

        def note_discovery_error(server_id : String, message : String?) : Nil
          @manager.note_discovery_error(server_id, message)
        end

        def call_record(request_id : String) : CallRecord?
          @manager.call_record(request_id)
        end

        def recent_calls(limit : Int32 = 100) : Array(CallRecord)
          @manager.recent_calls(limit)
        end

        def call_records : Array(CallRecord)
          @manager.call_records
        end
      end

      # 已登记的一次在途调用（供 drain 计数与调用方 ensure finish）。
      class CallLease
        getter snapshot : RuntimeSnapshot
        getter server_id : String
        getter tool : String
        getter context : Tools::ToolContext
        getter request_id : String
        @finished = false

        def initialize(@snapshot : RuntimeSnapshot, @server_id : String, @tool : String,
                       @context : Tools::ToolContext, @request_id : String)
        end

        def finish : Nil
          return if @finished
          @finished = true
          @snapshot.finish_lease
        end
      end
    end
  end
end
