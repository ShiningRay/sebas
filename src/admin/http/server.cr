require "http/server"
require "./scheduling_http"
require "./commitment_http"
require "./projection_http"
require "./static_routes"
require "./hook_auth"
require "./hook_observability"
require "../commitment_admin"
require "../projection_admin"
require "../service/commands"
require "json"
require "../../log"
require "../../platform/keys/hook_hmac"
require "../../platform/bus/bus"
require "../../channels/registry"
require "../../agents/template_library"
require "../../orchestration/runs_view"
require "../../orchestration/recoveries_view"

# HTTP 管理面（M1-WP9，design.md §9.1 入口 B）：与渠道回调面共用同一监听器；
# 鉴权 token 模式（§9.1 子集，剔除 none/trusted-proxy）；SSE 事件流。
# fail-closed：未带 token 401；回调无对应 adapter 404；验签失败 401/403。
module Sebas
  module Admin
    module HTTP
      class Server
        include ::Sebas::Admin::HTTP::SchedulingHTTPMethods
        include ::Sebas::Admin::HTTP::CommitmentHTTPMethods
        include ::Sebas::Admin::HTTP::ProjectionHTTPMethods
        include ::Sebas::Admin::HTTP::StaticRoutes
        Log = Sebas::Log.for("admin.http")

        getter port : Int32
        getter bind : String
        setter lifecycle : ::Sebas::Sessions::Lifecycle::Store?
        # MCP 服务端挂载（M8.3-WP5，契约 §9.1）：独立路由 + 独立鉴权，先于
        # Admin token 闸分发；未装配时该路径按 404 走原逻辑。
        property mcp_path : String = "/mcp"
        property mcp_handler : ::HTTP::Handler?
        setter templates : ::Sebas::Agents::AgentRegistry?
        setter template_library : ::Sebas::Agents::TemplateLibrary?
        setter steer_center : ::Sebas::Sessions::Scheduling::SteerCenter?
        setter hook_handler : (String, String, String? -> Tuple(Int32, String))?
        # M12.2-WP2 #1027：per-hook 鉴权/验签/审计 seam（gateway 注入；nil 保持
        # 旧全局 Bearer 语义）——策略每请求取当前注册表快照，验签通过后才调 hook_handler。
        setter hook_policy_resolver : (String -> HookPolicy?)?
        setter hook_verifier : (String, HookPolicy, String, String, String -> HookAuthOutcome)?
        setter hook_audit : (String, String, Int32 -> Nil)?
        # M12.2-WP3 #1028：per-hook 限流/计数器（Gateway 注入；nil 保持既有行为）
        setter hook_metrics : ::Sebas::Admin::HTTP::HookMetrics?
        setter scheduling_admin_handler : (String, ::JSON::Any -> Tuple(Int32, String))?
        # 承诺与提醒管理面（M5.3-WP2 #74）：语义实现注入（IPC 同一份）
        setter commitment_admin : ::Sebas::Admin::CommitmentAdmin?
        # 受控投影管理面（M7.1-WP2 #89）：语义实现注入（IPC 同一份）
        setter projection_admin : ::Sebas::Admin::ProjectionAdmin?

        @server : ::HTTP::Server?
        @running = Atomic(Bool).new(false)

        # 命令服务（M9.1-WP1 #677）：与 IPC 共用同一实例（gateway 装配时注入），
        # 保证同一命令在两种传输上形状一致。nil = 未装配（命令路由 501）。
        setter commands : ::Sebas::Admin::Service::Commands?

        # runs 查询视图（M9.2-WP4 #711）：网关注入同一实例（IPC/HTTP 同口径）；
        # nil 时 runs.list 返回空列表（未装配不报错，保持既有调用方行为）。
        setter runs_view : ::Sebas::Orchestration::RunsView?

        # recoveries 只读视图（M10-WP2 #830）：网关注入同一实例；nil 时
        # recoveries.list 返回空列表（未装配不报错，runs.list 同口径）。
        setter recoveries_view : ::Sebas::Orchestration::RecoveriesView?

        def initialize(@channels : Channels::Registry, @tap : IPC::EventTap,
                       @bind : String = "127.0.0.1", @port : Int32 = 18790,
                       @auth_mode : String = "token", @token : String? = nil,
                       @runs_view : ::Sebas::Orchestration::RunsView? = nil,
                       @recoveries_view : ::Sebas::Orchestration::RecoveriesView? = nil,
                       @lifecycle : ::Sebas::Sessions::Lifecycle::Store? = nil,
                       @templates : ::Sebas::Agents::AgentRegistry? = nil,
                       &@on_reload : -> Hash(String, JSON::Any))
        end

        def listen : Nil
          return if @running.swap(true)
          if @auth_mode == "token" && (@token.nil? || @token.try(&.empty?))
            # fail-closed：token 模式未配置令牌 → API 不可用（回调面仍可用：回调走各平台验签）
            Log.warn { "http auth=token but no token configured; API routes disabled (callbacks still served)" }
          end
          server = ::HTTP::Server.new do |ctx|
            started = Time.monotonic
            route(ctx)
          ensure
            # ensure 里局部变量按可 nil 推导：守卫一次（route 前不会触发）
            log_http_request(ctx, started) if started
          end
          @server = server
          address = server.bind_tcp(@bind, @port)
          @port = address.port
          spawn(name: "sebas-http") do
            server.listen
          rescue ::Exception
            nil
          end
          Log.info { "http admin listening http://#{@bind}:#{@port} (auth=#{@auth_mode})" }
        end

        def close : Nil
          @running.set(false)
          @server.try(&.close)
        end

        # 管理 token 热换（gateway.http.token / .env SEBAS_HTTP_TOKEN）：只写不提供 getter，
        # 避免 token 被内省回显；清空时立即 fail-closed（API 回 401）并告警，不打印 token。
        def update_token(value : String?) : Nil
          @token = value
          if @auth_mode == "token" && (value.nil? || value.empty?)
            Log.warn { "http auth=token but no token configured; API routes disabled (callbacks still served)" }
          end
        end

        # 访问日志：方法 + 路径 + 状态码 + 耗时。路径不含 query（回调/查询串可能
        # 带令牌或签名，不进日志）；不记录请求头与响应体（Authorization/凭据不落
        # 日志）。静态面板路径不刷屏。SSE 长连接断开时才记，耗时即存活时长。
        private def log_http_request(ctx : ::HTTP::Server::Context, started : ::Time::Span) : Nil
          path = ctx.request.path
          return if STATIC_PATHS.includes?(path)
          elapsed = (Time.monotonic - started).total_milliseconds.round.to_i
          Log.info { "#{ctx.request.method} #{path} → #{ctx.response.status.code} (#{elapsed}ms)" }
        end

        # hooks 请求体限读（1 MiB）；超限返回 nil 由调用方回 413
        private def read_limited_body(ctx : ::HTTP::Server::Context) : String?
          body_io = ctx.request.body
          String.build do |io|
            buffer = Bytes.new(8192)
            total = 0
            loop do
              read = body_io.try(&.read(buffer)) || 0
              break if read == 0
              total += read
              return if total > 1_048_576
              io.write(buffer[0, read])
            end
          end
        end

        # /hooks/<name> 分流（M12.2-WP2 #1027）：每请求只取一次当前策略快照；
        # hmac 不查全局 Bearer，none/legacy/未知 hook 保留既有 Bearer 闸与顺序。
        private def handle_hook_route(ctx : ::HTTP::Server::Context, path : String) : Nil
          name = path.lchop("/hooks/").split("/")[0]
          policy = resolve_hook_policy(name)
          @hook_metrics.try(&.record_request(name)) if policy
          if policy && policy.hmac?
            handle_hmac_hook(ctx, name, policy)
            return
          end
          handle_legacy_hook(ctx, path, name, policy)
        end

        private def resolve_hook_policy(name : String) : HookPolicy?
          @hook_policy_resolver.try(&.call(name))
        rescue
          nil
        end

        # legacy / mode:none：保留 401 → 503 → 413 → 限流 429（仅 security 存在）
        # → 404 / 202 / 429 的顺序；无 security 不建桶、不限流。
        private def handle_legacy_hook(ctx : ::HTTP::Server::Context, path : String,
                                       name : String, policy : HookPolicy?) : Nil
          provided = ctx.request.headers["Authorization"]?
          expected = @token.try(&.empty?) ? nil : @token
          unless expected && provided == "Bearer #{expected}"
            increment_hook_counter(name, "invalid_bearer") if policy
            ctx.response.status_code = 401
            ctx.response.headers["WWW-Authenticate"] = "Bearer"
            ctx.response.print(%({"error": "unauthorized"}))
            return
          end
          handler = @hook_handler
          unless handler
            ctx.response.status_code = 503
            ctx.response.print(%({"error": "hooks not wired"}))
            return
          end
          idempotency_key = ctx.request.headers["Idempotency-Key"]?
          body = read_limited_body(ctx)
          unless body
            if policy
              reject_hook(ctx, name, "payload_too_large", 413, "payload too large",
                audit: policy.security_declared)
            else
              ctx.response.status_code = 413
              ctx.response.print(%({"error": "payload too large"}))
            end
            return
          end
          if policy && !hook_rate_allowed?(name, policy)
            reject_rate_limited(ctx, name)
            return
          end
          code, hook_body = handler.call(name, body, idempotency_key)
          ctx.response.status_code = code
          ctx.response.content_type = "application/json"
          ctx.response.print(hook_body)
        end

        # hmac：头形态（401）→ 1 MiB 限读（413）→ 验签/时间窗/当前 secret（401）
        # → Idempotency-Key 非空（400）→ 既有 hook_handler（未知 hook 在此 404）。
        private def handle_hmac_hook(ctx : ::HTTP::Server::Context, name : String,
                                     policy : HookPolicy) : Nil
          timestamp = ctx.request.headers["X-Sebas-Timestamp"]?
          signature = ctx.request.headers["X-Sebas-Signature"]?
          if reason = ::Sebas::Platform::Keys::HookHmac.header_error(timestamp, signature)
            reject_hook(ctx, name, reason, 401, "unauthorized")
            return
          end
          body = read_limited_body(ctx)
          unless body
            reject_hook(ctx, name, "payload_too_large", 413, "payload too large")
            return
          end
          verifier = @hook_verifier
          unless verifier
            ctx.response.status_code = 503
            ctx.response.print(%({"error": "hooks not wired"}))
            return
          end
          outcome =
            begin
              verifier.call(name, policy, timestamp.as(String), signature.as(String), body)
            rescue
              HookAuthOutcome.failure("invalid_signature")
            end
          unless outcome.ok?
            reject_hook(ctx, name, outcome.reason || "invalid_signature", 401, "unauthorized")
            return
          end
          idempotency_key = ctx.request.headers["Idempotency-Key"]?
          if idempotency_key.nil? || idempotency_key.strip.empty?
            reject_hook(ctx, name, "missing_idempotency_key", 400, "idempotency key required")
            return
          end
          handler = @hook_handler
          unless handler
            ctx.response.status_code = 503
            ctx.response.print(%({"error": "hooks not wired"}))
            return
          end
          unless hook_rate_allowed?(name, policy)
            reject_rate_limited(ctx, name)
            return
          end
          code, hook_body = handler.call(name, body, idempotency_key)
          ctx.response.status_code = code
          ctx.response.content_type = "application/json"
          ctx.response.print(hook_body)
        end

        private def hook_rate_allowed?(name : String, policy : HookPolicy) : Bool
          return true unless policy.security_declared || policy.hmac?
          metrics = @hook_metrics
          return true unless metrics
          metrics.allow?(name)
        end

        private def reject_rate_limited(ctx : ::HTTP::Server::Context, name : String) : Nil
          record_hook_rejection(name, "rate_limited", 429)
          ctx.response.status_code = 429
          ctx.response.content_type = "application/json"
          ctx.response.print(%({"error":"rate limited","retryable":true}))
        end

        private def reject_hook(ctx : ::HTTP::Server::Context, name : String, reason : String,
                                status : Int32, error : String, audit : Bool = true) : Nil
          record_hook_rejection(name, reason, status, audit)
          ctx.response.status_code = status
          ctx.response.print(%({"error": "#{error}"}))
        end

        private def record_hook_rejection(name : String, reason : String, status : Int32,
                                          audit : Bool = true) : Nil
          increment_hook_counter(name, reason)
          audit_hook(name, reason, status) if audit
        end

        private def increment_hook_counter(name : String, reason : String) : Nil
          if metrics = @hook_metrics
            counter = case reason
                      when "missing_idempotency_key", "rate_limited",
                           "payload_too_large", "capacity_exceeded"
                        reason
                      else
                        "auth_rejected"
                      end
            metrics.increment(name, counter)
          end
        end

        private def audit_hook(name : String, reason : String, status : Int32) : Nil
          @hook_audit.try(&.call(name, reason, status))
        end

        # ameba:disable Metrics/CyclomaticComplexity — 回调/API/管理面路由分流，分支即入口本身
        private def route(ctx : ::HTTP::Server::Context) : Nil
          path = ctx.request.path
          if (mcp = @mcp_handler) && path == @mcp_path
            mcp.call(ctx)
            return
          end
          # 静态面板（M9.1-WP2）：同源、免 token；白名单路径 + 安全头，其余仍走 API 闸。
          return if serve_static(ctx)
          if path.starts_with?("/hooks/") && ctx.request.method == "POST"
            handle_hook_route(ctx, path)
            return
          end
          if path.starts_with?("/cb/")
            dispatch_callback(ctx)
            return
          end
          unless path.starts_with?("/api/v1/")
            ctx.response.status_code = 404
            ctx.response.print(%({"error": "not found"}))
            return
          end
          # 读命令匿名（契约 web-agent-console.md §4.2）；写命令一律走闸后分支，
          # 无 token 401，与既有 /api/v1 口径一致（CWE-306）。
          return if command_route(ctx, authenticated: false)
          unless authorized?(ctx.request)
            ctx.response.status_code = 401
            ctx.response.headers["WWW-Authenticate"] = "Bearer"
            ctx.response.print(%({"error": "unauthorized"}))
            return
          end
          return if command_route(ctx, authenticated: true)
          return if update_status_route(ctx) # update.status 只读共享服务（WP4，认证后）
          return if scheduling_routes(ctx)   # 调度管理面（/api/v1 闸后——token 统一，CWE-862）
          return if commitment_routes(ctx)   # 承诺与提醒管理面（同闸后，401 统一）
          return if projection_routes(ctx)   # 受控投影管理面（同闸后，401 统一）
          route_api(ctx, path)
        end

        # update.status 只读共享服务（self-update.md §9，M13-WP4 #1144）：非 REGISTRY
        # 命令，仅 GET /api/v1/update.status；认证在 route 的 authorized? 闸之后，
        # 语义走 Commands#update_status（与 IPC 专有帧同一实现，无 Web 写入口）。
        private def update_status_route(ctx : ::HTTP::Server::Context) : Bool
          return false unless ctx.request.method == "GET" && ctx.request.path == "/api/v1/update.status"
          commands = @commands
          ctx.response.content_type = "application/json"
          unless commands
            ctx.response.status_code = 501
            ctx.response.print(%({"error": "update.status not available: command service 未装配"}))
            return true
          end
          result = commands.update_status({} of String => JSON::Any)
          ctx.response.status_code = result.status
          ctx.response.print((result.payload || {"error" => JSON::Any.new(result.error.to_s)}).to_json)
          true
        end

        # 命令路由表（M9.1-WP1 #677）：与 IPC 同名同参数，唯一区别是编解码。
        # HTTP 路由单源（M10.1-WP2 #1021）：查 Commands::REGISTRY 的
        # {method, path} 双索引——known/auth/call/HTTP 只读同一 registry，
        # 原手工 COMMAND_ROUTES 表删除（漂移源）。

        # 按命令的认证要求分流：authenticated=false 只处理读命令，=true 只处理写命令。
        # 返回 false 表示「不是本层该处理的命令」，调用方继续既有分支（未知路由 404/401）。
        private def command_route(ctx : ::HTTP::Server::Context, authenticated : Bool) : Bool
          definition = ::Sebas::Admin::Service::Commands::REGISTRY.find_route(ctx.request.method, ctx.request.path)
          return false unless definition
          return false unless ::Sebas::Admin::Service::Commands.auth_required?(definition.name) == authenticated
          serve_command(ctx, definition.name)
          true
        end

        # 传输适配：查询串/JSON body → params，Result → 状态码 + JSON。
        # 参数类型收敛在服务层；这里只把 GET 的已知整数字段转成 JSON 整数。
        private def serve_command(ctx : ::HTTP::Server::Context, command : String) : Nil
          commands = @commands
          ctx.response.content_type = "application/json"
          unless commands
            ctx.response.status_code = 501
            ctx.response.print(%({"error": "#{command} not available: command service 未装配"}))
            return
          end
          params = command_params(ctx)
          unless params
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "invalid_argument: request body must be a JSON object"}))
            return
          end
          # accounts.rotate-credential（M8.8-WP3 #848，契约 §4.3）：stdin 来源
          # 只走本地 CLI 与 IPC 可信通道，值不进 HTTP body——fail-closed，在
          # 进入服务层前就拒绝。
          if command == "accounts.rotate-credential" && stdin_source?(params)
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "invalid_argument: stdin source is local-CLI only; use file or env over HTTP"}))
            return
          end
          # agents.import（M11.2-WP3 #938）：HTTP 只接受内联 manifest，
          # 不允许读服务器路径；本地路径仅走 CLI/IPC。
          if command == "agents.import" && params.has_key?("path")
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "invalid_argument: agents.import over HTTP only accepts inline manifest"}))
            return
          end
          result = commands.call(command, params)
          if result.nil?
            ctx.response.status_code = 404
            ctx.response.print(%({"error": "unknown command"}))
            return
          end
          ctx.response.status_code = result.status
          ctx.response.print((result.payload || {"error" => JSON::Any.new(result.error.to_s)}).to_json)
        end

        # body 非法 JSON 或根非对象 → nil（#897）：调用方回 400，文案对齐
        # templates.clone 的既有口径（「as_h 抛异常会变 500」，同文件下方）。
        # 之前 JSON.parse 裸抛 ParseException，客户端收 Crystal 默认 500 页且无访问日志。
        private def command_params(ctx : ::HTTP::Server::Context) : Hash(String, JSON::Any)?
          params = {} of String => JSON::Any
          ctx.request.query_params.each do |key, value|
            # 只把「确实是整数」的已知整数字段转成 JSON 整数；非法值保持字符串，
            # 交给服务层按同一份校验报错（不在传输层各写一遍错误文案）。
            converted = integer_param?(key) ? value.to_i64? : nil
            params[key] = converted ? JSON::Any.new(converted) : JSON::Any.new(value)
          end
          if body = ctx.request.body
            text = body.gets_to_end
            unless text.empty?
              parsed = begin
                JSON.parse(text)
              rescue JSON::ParseException
                return # 解析失败 → 上层回 400（#897）
              end
              hash = parsed.as_h?
              return unless hash # 根非对象（数组/标量）同按 400 处理
              params.merge!(hash)
            end
          end
          params
        end

        # 只对已知整数参数做转换（after_cursor / limit / offset），其余保持字符串，交给
        # 服务层按同一份校验报错（不在传输层各写一遍错误文案）。
        private def integer_param?(key : String) : Bool
          key == "after_cursor" || key == "limit" || key == "offset"
        end

        # rotate 的 stdin 来源判定：显式 stdin_value 字段，或 source.kind == "stdin"。
        private def stdin_source?(params : Hash(String, JSON::Any)) : Bool
          return true if params.has_key?("stdin_value")
          params["source"]?.try(&.as_h?).try(&.["kind"]?).try(&.as_s?) == "stdin"
        end

        # ameba:disable Metrics/CyclomaticComplexity — 纯路由表转发，分支即路由本身
        private def route_api(ctx : ::HTTP::Server::Context, path : String) : Nil
          case {ctx.request.method, path}
          when {"GET", "/api/v1/system.health"}
            ctx.response.content_type = "application/json"
            ctx.response.print({status: "ok"}.to_json)
          when {"POST", "/api/v1/config.reload"}
            ctx.response.content_type = "application/json"
            ctx.response.print(@on_reload.call.to_json)
          when {"GET", "/api/v1/runs.list"}
            ctx.response.content_type = "application/json"
            state = ctx.request.query_params["state"]? || ::Sebas::Orchestration::RunsView::DEFAULT_STATE
            unless ::Sebas::Orchestration::RunsView.valid_state?(state)
              ctx.response.status_code = 400
              ctx.response.print(%({"error": "invalid state: #{state} (allowed: #{::Sebas::Orchestration::RunsView::STATES.join("/")})"}))
              return
            end
            ctx.response.print({runs: @runs_view.try(&.list(state)) || [] of JSON::Any}.to_json)
          when {"GET", "/api/v1/runs.get"}
            serve_run(ctx)
          when {"GET", "/api/v1/recoveries.list"}
            serve_recoveries(ctx)
          when {"GET", "/api/v1/recoveries.get"}
            serve_recovery(ctx)
          when {"GET", "/api/v1/events"}
            serve_sse(ctx)
          when {"GET", "/api/v1/sessions.lifecycle"}
            serve_sessions_lifecycle(ctx)
          when {"POST", "/api/v1/sessions.dormant"}
            serve_sessions_dormant(ctx)
          when {"POST", "/api/v1/sessions.archive"}
            serve_sessions_archive(ctx)
          when {"POST", "/api/v1/sessions.gc"}
            serve_sessions_gc(ctx)
          when {"POST", "/api/v1/sessions.steer"}
            serve_sessions_steer(ctx)
          when {"GET", "/api/v1/templates.list"}
            ctx.response.content_type = "application/json"
            ctx.response.print({templates: library_ids, entries: list_template_entries}.to_json)
          when {"POST", "/api/v1/templates.clone"}
            serve_template_clone(ctx)
          else
            ctx.response.status_code = 404
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "unknown api route"}))
          end
        end

        # 模板克隆（M4.4-WP4）：template/new_id/persona_patch 参数；未授权 401
        # 由外层统一处理（本方法仅在 authorized? 之后被调用）。
        private def serve_sessions_lifecycle(ctx : ::HTTP::Server::Context) : Nil
          ctx.response.content_type = "application/json"
          status = ctx.request.query_params["status"]?
          entries = @lifecycle.try(&.list(status)).try do |rows|
            rows.map do |entry|
              JSON::Any.new({
                "session_key"    => JSON::Any.new(entry.session_key),
                "agent_id"       => JSON::Any.new(entry.agent_id),
                "kind"           => JSON::Any.new(entry.kind),
                "status"         => JSON::Any.new(entry.status),
                "last_active_at" => JSON::Any.new(entry.last_active_at),
              }.as(Hash(String, JSON::Any)))
            end
          end
          ctx.response.print({sessions: entries || [] of JSON::Any}.to_json)
        end

        # busy steer 提交（M4.5-WP4）：session_key query + JSON body
        # {payload, target_turn_id?, target_generation?}；缺参 400，未装配 503
        # ameba:disable Metrics/CyclomaticComplexity — 参数校验直译（类型错误显式 400）
        private def serve_sessions_steer(ctx : ::HTTP::Server::Context) : Nil
          center = @steer_center
          unless center
            ctx.response.status_code = 503
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "steer center not wired"}))
            return
          end
          session_key = ctx.request.query_params["session_key"]?
          if session_key.nil? || session_key.empty?
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "session_key is required"}))
            return
          end
          body = ctx.request.body.try(&.gets_to_end)
          params = begin
            JSON.parse(body.to_s.empty? ? "{}" : body.to_s).as_h?
          rescue JSON::ParseException
            nil
          end
          unless params
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "request body must be a JSON object"}))
            return
          end
          payload = params["payload"]?.try(&.as_s?)
          unless payload
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "payload is required"}))
            return
          end
          # 显式指定但类型错误 → 400（静默当未指定会错误绑定当前活跃 turn）
          target_turn_id = params["target_turn_id"]?
          if target_turn_id && target_turn_id.as_s?.nil?
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "target_turn_id must be a string"}))
            return
          end
          target_generation = params["target_generation"]?
          if target_generation && target_generation.as_i64?.nil?
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "target_generation must be an integer"}))
            return
          end
          target_turn_id = target_turn_id.try(&.as_s?)
          target_generation = target_generation.try(&.as_i64?)
          receipt = center.submit(session_key, payload, target_turn_id: target_turn_id,
            target_generation: target_generation)
          ctx.response.print({
            steer_id: receipt.steer_id, status: receipt.status.to_s,
            reason: receipt.reason || "", turn_id: receipt.target_turn_id,
            generation: receipt.target_generation,
          }.to_json)
        end

        # 与 IPC 同口径：older_than_days 负数/越界/非整数 400，缺省 14
        private def serve_sessions_dormant(ctx : ::HTTP::Server::Context) : Nil
          ctx.response.content_type = "application/json"
          raw = ctx.request.query_params["older_than_days"]?
          days = 14
          if raw
            parsed = raw.to_i64?
            if parsed.nil? || parsed < 0 || parsed > ::Sebas::Sessions::Lifecycle::MAX_DORMANT_DAYS
              ctx.response.status_code = 400
              ctx.response.print(%({"error": "older_than_days must be a non-negative integer"}))
              return
            end
            days = parsed.to_i32
          end
          dormant = @lifecycle.try(&.mark_dormant(days)) || [] of String
          ctx.response.print({dormant: dormant}.to_json)
        end

        private def serve_sessions_archive(ctx : ::HTTP::Server::Context) : Nil
          ctx.response.content_type = "application/json"
          key = ctx.request.query_params["session_key"]?
          if key.nil? || key.empty?
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "session_key is required"}))
          elsif @lifecycle.try(&.archive(key))
            ctx.response.print({archived: key}.to_json)
          else
            ctx.response.status_code = 404
            ctx.response.print(%({"error": "session not found or already archived"}))
          end
        end

        private def serve_sessions_gc(ctx : ::HTTP::Server::Context) : Nil
          ctx.response.content_type = "application/json"
          confirm = ctx.request.query_params["confirm"]? == "true" # 人工确认闸（CWE 防误触发）
          archive_dir = ctx.request.query_params["archive_dir"]? || "archived"
          collected = @lifecycle.try(&.gc_archived(archive_dir, confirm)) || 0
          ctx.response.print({collected: collected}.to_json)
        end

        # templates.list 治理字段回执（M10.5-WP2 #917）：模板库根 entries；
        # 库未装配时退化空表（契约「根不存在视为空库」）。
        private def library_ids : Array(JSON::Any)
          library = @template_library
          return [] of JSON::Any unless library
          library.ids.map { |id| JSON::Any.new(id) }
        end

        private def list_template_entries : Array(JSON::Any)
          library = @template_library
          return [] of JSON::Any unless library
          library.entries.map do |entry|
            JSON::Any.new({
              "id"               => JSON::Any.new(entry.id),
              "template_version" => JSON::Any.new(entry.template_version),
              "description"      => JSON::Any.new(entry.description),
              "deprecated"       => JSON::Any.new(entry.deprecated),
            } of String => JSON::Any)
          end
        end

        private def serve_template_clone(ctx : ::HTTP::Server::Context) : Nil
          templates = @templates
          unless templates
            ctx.response.status_code = 503
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "template registry not wired"}))
            return
          end
          body = ctx.request.body.try(&.gets_to_end)
          # 解析失败或根非对象 → 400（as_h 抛异常会变 500，CodeRabbit）
          params = begin
            JSON.parse(body.to_s.empty? ? "{}" : body.to_s).as_h?
          rescue JSON::ParseException
            nil
          end
          unless params
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "request body must be a JSON object"}))
            return
          end
          template_id = params["template"]?.try(&.as_s?)
          new_id = params["new_id"]?.try(&.as_s?)
          patch = params["persona_patch"]?.try(&.as_s?)
          if template_id.nil? || template_id.empty? || new_id.nil? || new_id.empty?
            ctx.response.status_code = 400
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": "template and new_id are required"}))
            return
          end
          begin
            clone = templates.clone_from_template(template_id, new_id, patch, @template_library)
            ctx.response.content_type = "application/json"
            ctx.response.print({id: clone.instance.id, source: clone.source, persona: clone.instance.persona[0, 200]}.to_json)
          rescue ex : ::Sebas::Agents::RegistryError
            ctx.response.status_code = 409
            ctx.response.content_type = "application/json"
            ctx.response.print(%({"error": #{ex.message.inspect}}))
          end
        end

        # 渠道账号管理面（M8.2-WP1 #143）：HTTP 与 IPC 共用语义实现；
        # 参数走 query（读）或 JSON body（写），未装配时 501。
        private def serve_run(ctx : ::HTTP::Server::Context) : Nil
          run_id = ctx.request.query_params["run_id"]? || ""
          result = @runs_view.try(&.get(run_id))
          ctx.response.content_type = "application/json"
          if result
            ctx.response.print(result.to_json)
          else
            ctx.response.status_code = 404
            ctx.response.print(%({"error": "run not found"}))
          end
        end

        # recoveries 只读投影（M10-WP2 #830）：serve_run 同款；语义与脱敏
        # 白名单单点在 RecoveriesView。
        private def serve_recoveries(ctx : ::HTTP::Server::Context) : Nil
          state = ctx.request.query_params["state"]? || ::Sebas::Orchestration::RecoveriesView::DEFAULT_STATE
          ctx.response.content_type = "application/json"
          unless ::Sebas::Orchestration::RecoveriesView.valid_state?(state)
            ctx.response.status_code = 400
            ctx.response.print(%({"error": "invalid state: #{state} (allowed: #{::Sebas::Orchestration::RecoveriesView::STATES.join("/")})"}))
            return
          end
          ctx.response.print({recoveries: @recoveries_view.try(&.list(state)) || [] of JSON::Any}.to_json)
        end

        private def serve_recovery(ctx : ::HTTP::Server::Context) : Nil
          id = ctx.request.query_params["recovery_id"]? || ""
          result = @recoveries_view.try(&.get(id))
          ctx.response.content_type = "application/json"
          if result
            ctx.response.print(result.to_json)
          else
            ctx.response.status_code = 404
            ctx.response.print(%({"error": "recovery not found"}))
          end
        end

        private def authorized?(request : ::HTTP::Request) : Bool
          return true unless @auth_mode == "token"
          token = @token
          return false if token.nil? || token.empty? # fail-closed
          header = request.headers["Authorization"]?
          header == "Bearer #{token}"
        end

        private def dispatch_callback(ctx : ::HTTP::Server::Context) : Nil
          parts = ctx.request.path.split("/") # "", "cb", channel, account, rest...
          return unless parts.size >= 4
          adapter = @channels.find(parts[2], parts[3])
          unless adapter
            # 无对应 adapter → 404（fail-closed，Hermes 口径）
            ctx.response.status_code = 404
            ctx.response.print(%({"error": "no adapter for callback path"}))
            return
          end
          result = adapter.handle_callback(ctx.request)
          ctx.response.status_code = result.status
          ctx.response.content_type = result.content_type
          ctx.response.print(result.body)
        end

        # SSE 事件流（§9.2 events.subscribe）
        private def serve_sse(ctx : ::HTTP::Server::Context) : Nil
          ctx.response.headers["Content-Type"] = "text/event-stream"
          ctx.response.headers["Cache-Control"] = "no-cache"
          ctx.response.status_code = 200
          subscriber = Random::Secure.hex(8)
          channel = @tap.register(subscriber, capacity: 256)
          ctx.response.puts(": connected")
          ctx.response.flush
          loop do
            line = channel.receive?
            break if line.nil?
            ctx.response.puts("data: #{line}")
            ctx.response.flush
          end
        rescue ::Exception
          nil # 客户端断开
        ensure
          @tap.unregister(subscriber)
        end
      end
    end
  end
end
