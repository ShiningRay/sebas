require "json"
require "socket"
require "random"
require "../../version"
require "../../platform/store/store"
require "../../platform/config/reload" # agents.list 读 Config::CURRENT（显式声明依赖）
require "./protocol"
require "./admin_commands"
require "./mcp_commands"
require "./process_commands"
require "./session_query"
require "./metrics_registry"
require "../service/commands"                 # M9.1-WP1 #677：命令语义单点（IPC/HTTP 共用）
require "../../platform/cli/command_registry" # commands.list 读命令（M8.6-WP1 #653）

# 事件广播（M0-WP7）：bus → 多订阅者扇出；订阅者队列有界，满则丢弃（TUI 只读视图可容忍，
# 不反压总线主链路）。
module Sebas
  module Admin
    module IPC
      class EventTap
        # 订阅者连同它声明的 caps：LLM 指标事件只发给声明了 llm.metrics 的连接
        # （契约 §8.1「旧 TUI 不声明该 capability 时不接收 LLM 指标事件」）。
        private record Subscriber, channel : Channel(String), caps : Array(String)

        @subs = Hash(String, Subscriber).new
        @mutex = Mutex.new

        def register(subscriber_id : String, caps : Array(String) = [] of String,
                     capacity : Int32 = 128) : Channel(String)
          @mutex.synchronize do
            channel = Channel(String).new(capacity)
            @subs[subscriber_id] = Subscriber.new(channel, caps)
            channel
          end
        end

        def unregister(subscriber_id : String?) : Nil
          return unless id = subscriber_id
          @mutex.synchronize do
            channel = @subs.delete(id).try(&.channel)
            channel.try(&.close)
          end
        end

        def publish(line : String, required_cap : String? = nil) : Nil
          @mutex.synchronize do
            @subs.each_value do |subscriber|
              next if required_cap && !subscriber.caps.includes?(required_cap)
              channel = subscriber.channel
              # 满则丢弃（视图可容忍）：非阻塞发送经 select + timeout 0 实现
              select
              when channel.send(line)
              when timeout 0.seconds
              end
            end
          end
        end

        def subscriber_count : Int32
          @mutex.synchronize { @subs.size }
        end
      end

      # 事件行编码：统一 type 前缀（events.* 由管理面契约 §9.2 划分）
      def self.event_line(kind : String, payload : Hash(String, JSON::Any) = {} of String => JSON::Any) : String
        {type: "event.#{kind}", ts: Time.utc.to_rfc3339, payload: payload}.to_json
      end
    end
  end
end

module Sebas
  module Admin
    module IPC
      class Server
        include ::Sebas::Admin::IPC::AdminCommands
        include ::Sebas::Admin::IPC::McpCommands
        include ::Sebas::Admin::IPC::ProcessCommands
        Log = Sebas::Log.for("admin.ipc")

        getter token : String
        getter port : Int32
        getter discovery_path : Path

        @tap = EventTap.new
        # LLM 指标快照注册表（M7.5-WP3 #453）：进程内有界，按会话保留当前/最近/均值。
        getter metrics = MetricsRegistry.new
        # MCP facade 的 IPC 薄桥（M8.3-WP8）：executor 与工具名由 gateway 装配。
        setter mcp_executor : ::Sebas::Tools::Executor?
        setter mcp_tool_lister : Proc(Array(String))?
        @server : TCPServer?
        @running = Atomic(Bool).new(false)
        # 命令服务（M9.1-WP1 #677）：IPC 只做帧编解码与认证闸，语义单点在
        # Service::Commands；HTTP 侧复用同一实例（gateway 取本 getter 注入）。
        getter commands : ::Sebas::Admin::Service::Commands

        # runs 视图（M9.2-WP4 #711）：网关注入后 runs.list/runs.get 生效。
        setter runs_view : ::Sebas::Orchestration::RunsView?

        # recoveries 只读视图（M10-WP2 #830）：网关注入后 recoveries.list/get 生效。
        setter recoveries_view : ::Sebas::Orchestration::RecoveriesView?

        # fork/join 触发面（M4.1-WP5，Q3：用户显式命令，不动生产 agent_turn）；
        # nil 时 fork/join 命令回 not available（gateway 未装配 fork 组件的旧链路）。
        @fork_handler : (JSON::Any -> JSON::Any)?
        # 已认证连接（hello token 匹配）——持有 socket 引用本身（防 object_id
        # 内存地址复用导致匿名连接继承认证，CWE-613），连接结束即撤销。
        @authenticated_connections = Set(TCPSocket).new

        def initialize(@store : Platform::Store::Store, data_dir : Path,
                       @host : String = "127.0.0.1", @port : Int32 = DEFAULT_PORT,
                       @token : String = Random::Secure.hex(16),
                       @runs_view : ::Sebas::Orchestration::RunsView? = nil,
                       &@on_reload : -> Hash(String, JSON::Any))
          # IPC 明文 TCP（CWE-319）：仅允许回环绑定——远程部署须经认证加密传输
          # （TLS 另卡），否则可观察链路的攻击者可截获可复用 token。
          unless {"127.0.0.1", "::1", "localhost"}.includes?(@host)
            raise ArgumentError.new("IPC host 必须为回环地址（127.0.0.1/::1/localhost），实际：#{@host}；远程 IPC 需加密传输（另卡）")
          end
          discovery_dir = data_dir / "ipc"
          Dir.mkdir_p(discovery_dir)
          @discovery_path = discovery_dir / "discovery.json"
          # 归档回放（M6.7-WP2）：归档目录相对 data_dir（与 lifecycle 的
          # base_dir 同源），故保留 data_dir 供 sessions.read 做越界校验。
          @data_dir = data_dir
          # 命令服务（M9.1-WP1 #677）：IPC 与 HTTP 共用同一份语义实现；本类
          # 只负责帧编解码与认证闸，语义不再各写一份。
          @commands = ::Sebas::Admin::Service::Commands.new(@store, data_dir, @metrics)
          write_discovery("tcp", @host, @port)
        end

        def listen : Nil
          return if @running.swap(true)
          @server = TCPServer.new(@host, @port)
          bound = @server
          return unless bound              # 服务器句柄缺失
          @port = bound.local_address.port # 端口 0 = 随机端口，回写 discovery
          write_discovery("tcp", @host, @port)
          spawn do
            while @running.get
              begin
                listener = @server
                break unless listener
                client = listener.accept
              rescue ::Exception
                break
              end
              spawn handle_client(client)
            end
          end
          Log.info { "ipc server listening tcp://#{@host}:#{@port} (discovery: #{@discovery_path})" }
        end

        def close : Nil
          @running.set(false)
          @server.try(&.close)
          File.delete(@discovery_path) if File.exists?(@discovery_path)
        end

        def tap : EventTap
          @tap
        end

        private def write_discovery(transport : String, host : String, port : Int32) : Nil
          File.write(@discovery_path, {
            protocol: PROTOCOL, version: VERSION, transport: transport,
            host: host, port: port, token: @token,
          }.to_json)
        end

        # 客户端处理：握手 → 读帧 fiber + 事件扇出 select → 命令分派
        private def handle_client(io : TCPSocket) : Nil
          io.sync = true
          hello = handshake(io)
          return unless hello
          mark_authenticated(io, hello)
          # 握手后的清理作用域覆盖认证后的首次响应（hello_ack 写失败也撤销
          # 认证，CodeRabbit CWE-613 补充）：begin 从此处开始到连接结束。
          begin
            io.puts({type: "hello_ack", protocol: PROTOCOL, version: VERSION, caps: CAPABILITIES}.to_json)
            subscriber_id = Random::Secure.hex(8)

            frames = Channel(Frame?).new
            spawn do
              # 读帧 fiber：socket 断开/关闭时异常必须就地消化，否则炸进程
              loop do
                begin
                  frame = read_frame(io)
                rescue ::Exception
                  frame = nil
                end
                frames.send(frame)
                break if frame.nil?
              end
            end
            if hello.caps.includes?("events.subscribe")
              events = @tap.register(subscriber_id, hello.caps)
              loop do
                select
                when frame = frames.receive
                  break if frame.nil?
                  dispatch(io, frame)
                when line = events.receive?
                  if line
                    # 客户端已断开时写事件会抛 IO::Error；就地消化并结束该连接，
                    # 避免裸 fiber 异常打印栈（TUI 前端退出时必然发生）
                    begin
                      io.puts(line)
                    rescue ::Exception
                      break
                    end
                  end
                end
              end
            else
              loop do
                frame = frames.receive
                break if frame.nil?
                dispatch(io, frame)
              end
            end
          ensure
            # 连接结束（正常/异常）即撤销认证——认证绑定 socket 本身，
            # object_id 可被 GC 后的新连接复用（CWE-613）
            @authenticated_connections.delete(io)
            @tap.unregister(subscriber_id)
            io.close rescue nil
          end
        end

        # 握手：首帧必须为合法 hello；失败回错误并断开
        private def handshake(io : TCPSocket) : Hello?
          line = read_line(io)
          unless line
            io.close
            return
          end
          hello = begin
            Hello.parse(JSON.parse(line))
          rescue JSON::ParseException
            nil # 非 JSON 首帧 → 握手失败
          end
          unless hello
            io.puts({type: "error", error: "handshake required: #{PROTOCOL} v#{VERSION}"}.to_json)
            io.close
          end
          hello
        end

        # 命令服务的 IPC 适配：只做 Result → 帧的编解码，语义与 `Commands#call` 同源。
        # 错误帧保留既有 ok/error 键以向后兼容，并补 `status`（与 HTTP 状态码一致）
        # 及 handler 结构化 payload（如契约错误 code）。（#1136）
        private def service_response(frame : Frame) : String
          command = frame.type.to_s
          result = @commands.call(command, frame.data)
          return error_response(frame.id, "unknown command: #{frame.type}") unless result
          encode_result(frame, result)
        end

        # Result → 帧的统一编码（service_response 与 update.status 专有帧共用）。
        private def encode_result(frame : Frame, result : ::Sebas::Admin::Service::Result) : String
          return ok_response(frame.id, result.payload || {} of String => JSON::Any) if result.ok?

          JSON.build do |json|
            json.object do
              json.field "type", "response"
              json.field "id", frame.id
              json.field "ok", false
              json.field "status", result.status
              json.field "error", result.error.to_s
              if code = result.code
                json.field "code", code
              end
              if payload = result.payload
                payload.each do |key, value|
                  next if key == "ok" || key == "status" || key == "error" || (key == "code" && result.code)
                  json.field(key) { value.to_json(json) }
                end
              end
            end
          end
        end

        # REGISTRY 命令的统一 IPC 分发（M10.1 / #1136）：known?、auth_required?、call
        # 全部读 `Service::Commands` 同一 registry，不再维护第二份 IPC 白名单。
        # 认证由 `auth_required?`（仅 anonymous? handler 为 false）决定：需认证时
        # 复用 `authenticated_response` 的 hello token 检查；匿名项直达 service_response。
        private def registry_response(io : TCPSocket, frame : Frame) : String
          command = frame.type.to_s
          if ::Sebas::Admin::Service::Commands.auth_required?(command)
            authenticated_response(io, frame) { service_response(frame) }
          else
            service_response(frame)
          end
        end

        # IPC 分派：REGISTRY 命令在入口统一走 `registry_response`（与 HTTP 同源）；
        # 本 case 只保留不在 REGISTRY 内的 IPC 专有帧（templates/lifecycle/scheduling/
        # commitments/runs 视图等），严禁再往 case 里加 REGISTRY 命令名。（#1136）
        private def dispatch(io : TCPSocket, frame : Frame) : Nil
          command_type = frame.type
          if command_type && ::Sebas::Admin::Service::Commands.known?(command_type)
            io.puts(registry_response(io, frame))
            return
          end
          legacy_dispatch(io, frame)
        end

        # 非 REGISTRY 的 IPC 专有帧表分发（不含任何 REGISTRY 命令名）。
        # ameba:disable Metrics/CyclomaticComplexity — 命令表分发，分支即命令本身
        private def legacy_dispatch(io : TCPSocket, frame : Frame) : Nil
          case frame.type
          when "sessions.dormant", "sessions.archive", "sessions.gc", "sessions.lifecycle",
               "sessions.steer", "templates.clone", "templates.list"
            io.puts(admin_dispatch(io, frame))
          when "sessions.queue.get", "sessions.steer.get", "metrics.scheduling",
               "config.scheduling.get", "config.scheduling.validate"
            io.puts(scheduling_dispatch(io, frame)) # 读命令匿名（语义与 HTTP 一致）
          when "sessions.queue.flush", "config.scheduling.update", "config.scheduling.reset"
            io.puts(authenticated_response(io, frame) { scheduling_dispatch(io, frame) })
          when "commitments.list", "commitments.get", "checkpoints.list", "deliveries.list",
               "reminders.list", "today.view", "commitments.create", "commitments.update",
               "commitments.pause", "commitments.snooze", "commitments.complete",
               "commitments.cancel", "today.dayend", "external.objects.list",
               "external.failures.list", "external.connectors.disable",
               "external.collections.list", "external.collections.restore", "external.sync.trigger"
            io.puts(commitment_dispatch(io, frame)) # 读写分流在 commitment_dispatch 内（读匿名/写认证）
          when "mcp.tools.list", "mcp.tools.call"
            io.puts(authenticated_response(io, frame) { mcp_dispatch(frame) }) # 外部 principal 已由 facade 鉴权，IPC 层仍要求写命令认证
          when "processes.list", "processes.terminate"
            # #587：list 是「读命令匿名」口径的显式例外（进程表含命令行/owner，
            # 等同本地运维面，Proposal #511 Q2=A 要求 token）；terminate 是写命令。
            io.puts(authenticated_response(io, frame) { process_dispatch(frame) })
          when "projections.list", "projections.revoke"
            io.puts(projection_dispatch(io, frame)) # 读写分流在 projection_dispatch 内（读匿名/写认证）
          when "update.drain_for_update"
            io.puts(authenticated_response(io, frame) { update_drain_dispatch(frame) })
          when "update.status"
            # update.status 只读共享服务（self-update.md §9，M13-WP4 #1144）：认证 IPC 专有帧，
            # 不进 Service registry 清单（无 HTTP 注册命令，HTTP 走同名专用只读路由）。
            io.puts(authenticated_response(io, frame) { encode_result(frame, @commands.update_status(frame.data)) })
          when "ping"
            io.puts(ok_response(frame.id, {"pong" => JSON::Any.new(Time.utc.to_rfc3339)}))
          when "system.health"
            io.puts(ok_response(frame.id, {"status"   => JSON::Any.new("ok"),
                                           "version"  => JSON::Any.new(::Sebas.version_string),
                                           "sessions" => JSON::Any.new(@store.session_keys.size.to_i64)}))
          when "commands.list"
            # IPC 专有斜杠命令元数据（Platform::CLI::CommandRegistry），不属于 67 条 Service registry
            io.puts(commands_list_response(frame))
          when "events.subscribe"
            io.puts(ok_response(frame.id, {"subscribed" => JSON::Any.new(true)}))
          when "config.status"
            io.puts(ok_response(frame.id, {"reload" => JSON::Any.new("config.reload command available")}))
          when "config.reload"
            result = @on_reload.call
            io.puts(ok_response(frame.id, result))
          when "runs.list", "runs.get"
            io.puts(runs_response(frame))
          when "recoveries.list", "recoveries.get"
            io.puts(recoveries_response(frame))
          else
            io.puts(error_response(frame.id, "unknown command: #{frame.type}"))
          end
        end

        private def update_drain_dispatch(frame : Frame) : String
          handler = @update_drain_handler
          return error_response(frame.id, "update.drain_for_update not wired", code: "unavailable") unless handler
          handler.call(frame)
        end

        # commands.list（M8.6-WP1 #653）：匿名读命令，只返回注册表元数据——
        # 与 /help 同源（A6），不含 handler、store 状态或任何会话内容。
        private def commands_list_response(frame : Frame) : String
          entries = ::Sebas::Platform::CLI::CommandRegistry.all.map do |spec|
            JSON::Any.new({
              "name"      => JSON::Any.new(spec.name),
              "usage"     => JSON::Any.new(spec.usage),
              "summary"   => JSON::Any.new(spec.summary),
              "elevated"  => JSON::Any.new(spec.elevated?),
              "read_only" => JSON::Any.new(spec.read_only?),
              "channels"  => JSON::Any.new(spec.channels.map { |channel| JSON::Any.new(channel) }),
            } of String => JSON::Any)
          end
          ok_response(frame.id, {"commands" => JSON::Any.new(entries)})
        end

        # LLM 指标事件入口（M7.5-WP3 #453）：Runtime 的 metrics sink 接到这里。
        # 先落注册表（快照可对账），再按 llm.metrics cap 广播低延迟提示。
        # 事件载荷只含指标，正文/参数/凭据在 Runtime 侧就不进 payload。
        def ingest_llm_metrics(name : String, payload : JSON::Any) : Nil
          @metrics.apply(name, payload)
          hash = payload.as_h?
          return unless hash
          @tap.publish(::Sebas::Admin::IPC.event_line(name, hash), required_cap: LLM_METRICS_CAP)
        end

        # gateway 装配 runtime.metrics_sink 时的形态（#452 的 Sink 别名同签名）。
        def llm_metrics_sink : Proc(String, JSON::Any, Nil)
          ->(name : String, payload : JSON::Any) { ingest_llm_metrics(name, payload); nil }
        end

        # 只读命令 llm.metrics.snapshot（契约 §8.3）：与会话读命令同口径匿名可用。
        # 写命令认证包装（CWE-306）：调用者须在 hello 里提供匹配 token——
        # 读命令维持匿名可用，写命令认证强制（CodeRabbit）。
        # 匿名可用。
        # gateway 注入 SteerCenter.submit；payload 字段名 steer（纠偏正文）
        # CWE-306 口径）；pending 清单是读命令，匿名可用。
        # 唤醒等待中的 request（Center.decide）。返回决策结果或错误原因。
        # approvals.pending：待决清单（读命令匿名可用）——id/tool/args/run/deadline

        # 返回结果 JSON）。
        def fork_handler=(handler : JSON::Any -> JSON::Any) : Nil
          @fork_handler = handler
          @commands.fork_handler = handler
        end

        setter steer_handler : (String, String, String?, Int64? -> ::Sebas::Sessions::Scheduling::SteerReceipt)?

        # 审批装配接线（M4.2-WP3）：approvals.approve/deny/pending 命令的处理体。
        getter approvals_center : ::Sebas::Orchestration::Approvals::Center?

        def approvals_center=(center : ::Sebas::Orchestration::Approvals::Center?) : Nil
          @approvals_center = center
          @commands.approvals_center = center
        end

        # 进程登记表接线（M8.5-WP1 #587）：装配时把 registry 事件接到 EventTap，
        # 订阅方经 `event.process.started/exited` 收到；nil = 未装配，processes.* 回 not available。
        getter process_registry : ::Sebas::Platform::ProcessRegistry?
        # 进程终止的审批模式由 gateway 按 `approval.mode` 注入，**不接受客户端回传**
        # （否则客户端可用 mode=off 绕过 L3）。
        property process_approval_mode : String = "manual"

        def process_registry=(registry : ::Sebas::Platform::ProcessRegistry?) : Nil
          @process_registry = registry
          registry.try(&.on_event = ->(kind : String, payload : Hash(String, ::JSON::Any)) {
            @tap.publish(::Sebas::Admin::IPC.event_line(kind, payload))
            nil
          })
        end

        # 会话生命周期接线（M4.4-WP4）：sessions.dormant/archive/gc 命令的处理体。
        setter lifecycle_store
        getter lifecycle_store : ::Sebas::Sessions::Lifecycle::Store?

        # agent 写命令接线（#429）：agents.create / agents.update 的处理体。
        # 事件在 handler 返回之后发布（AgentAdmin 已释放写锁并落账），
        # 符合契约「提交后发布」。
        getter agent_admin : ::Sebas::Agents::AgentAdmin?

        def agent_admin=(admin : ::Sebas::Agents::AgentAdmin?) : Nil
          @agent_admin = admin
          @commands.agent_admin = admin
          @commands.event_sink = ->(kind : String, payload : Hash(String, ::JSON::Any)) {
            @tap.publish(::Sebas::Admin::IPC.event_line(kind, payload))
            nil
          }
        end

        # 模板注册表接线（M4.4-WP4）：templates.clone/list 命令的处理体。
        setter template_registry
        setter template_library
        setter scheduling_admin_handler : (String, ::JSON::Any -> Tuple(Int32, String))?
        # TUI 本地渠道接线（M6.5-WP4 #267）：tui.input / tui.submissions.get /
        # sessions.ensure 的处理体由 gateway 注入（校验与幂等落库在 GatewayTui）。
        getter tui_handler : (String, ::JSON::Any -> ::JSON::Any)?

        def tui_handler=(handler : (String, ::JSON::Any -> ::JSON::Any)?) : Nil
          @tui_handler = handler
          @commands.tui_handler = handler
        end

        getter template_registry : ::Sebas::Agents::AgentRegistry?
        getter template_library : ::Sebas::Agents::TemplateLibrary?

        # 更新排空控制命令（M13-WP3 #1143）：认证 IPC 专有帧，不走 Service registry（不进 HTTP 清单）。
        setter update_drain_handler : Proc(Frame, String)?

        # token 匹配则本连接视为已认证（写命令 fork/join 的前置条件）。
        # 认证绑定 socket 引用本身（非 object_id——内存地址可复用）。
        private def mark_authenticated(io : TCPSocket, hello : Hello) : Nil
          @authenticated_connections.add(io) if hello.token == @token
        end

        # 调用者认证：fork/join 写命令前置条件，普通读命令匿名可用。
        private def caller_authenticated?(io : TCPSocket) : Bool
          @authenticated_connections.includes?(io)
        end

        private def read_line(io : TCPSocket) : String?
          line = io.gets
          return if line.nil?
          line.chomp
        end

        # 断开/坏帧（8MiB 超限）返回 nil
        private def read_frame(io : TCPSocket) : Frame?
          line = read_line(io)
          return if line.nil?
          Frame.parse(line)
        end
      end
    end
  end
end
