require "json"
require "socket"
require "./protocol"
require "../../log"
require "../commitment_admin"
require "../projection_admin"
require "../../platform/store/store"
require "../../agents/agent_admin"

module Sebas
  module Admin
    module IPC
      # 管理命令处理器（M4.5-WP4 CodeRabbit 拆分）：admin_dispatch 族自
      # server.cr 迁入——连接生命周期（listen/handshake/帧循环）与管理命令
      # 职责分离；include mixin，实例变量由宿主 Server 提供（认证入口不变）。
      module AdminCommands
        Log = ::Sebas::Log.for("admin.ipc")

        private def authenticated_response(io : TCPSocket, frame : Frame, &block : Frame -> String) : String
          if caller_authenticated?(io)
            block.call(frame)
          else
            error_response(frame.id, "#{frame.type} requires an authenticated hello handshake")
          end
        end

        # ameba:disable Metrics/CyclomaticComplexity — 生命周期命令表分发，分支即命令本身
        private def lifecycle_dispatch(frame : Frame) : String
          lifecycle = @lifecycle_store
          return error_response(frame.id, "#{frame.type} not available: lifecycle 组件未装配") unless lifecycle

          data = frame.data
          case frame.type
          when "sessions.lifecycle"
            status = data["status"]?.try(&.as_s?)
            entries = lifecycle.list(status).map do |entry|
              JSON::Any.new({
                "session_key"    => JSON::Any.new(entry.session_key),
                "status"         => JSON::Any.new(entry.status),
                "last_active_at" => JSON::Any.new(entry.last_active_at),
              }.as(Hash(String, JSON::Any)))
            end
            ok_response(frame.id, {"sessions" => JSON::Any.new(entries)})
          when "sessions.dormant"
            days = 14
            if raw_days = data["older_than_days"]?
              parsed = raw_days.as_i?
              # 负数 → cutoff 落在未来全误标；越界/非整数不静默回退默认（CodeRabbit）
              return error_response(frame.id, "older_than_days must be a non-negative integer") if parsed.nil? || parsed < 0 || parsed > ::Sebas::Sessions::Lifecycle::MAX_DORMANT_DAYS
              days = parsed.to_i32
            end
            dormant = lifecycle.mark_dormant(days)
            ok_response(frame.id, {"dormant" => JSON::Any.new(dormant.map { |k| JSON::Any.new(k) })})
          when "sessions.archive"
            key = data["session_key"]?.try(&.as_s?)
            return error_response(frame.id, "session_key is required") unless key
            lifecycle.archive(key) ? ok_response(frame.id, {"archived" => JSON::Any.new(key)}) : error_response(frame.id, "session not found or already archived")
          when "sessions.gc"
            confirm = data["confirm"]?.try(&.as_bool?) || false
            cleaned = lifecycle.gc_archived(data["archive_dir"]?.try(&.as_s?) || "archived", confirm)
            ok_response(frame.id, {"collected" => JSON::Any.new(cleaned.to_i64)})
          else
            error_response(frame.id, "unknown lifecycle command")
          end
        end

        private def templates_dispatch(frame : Frame) : String
          templates = @template_registry
          return error_response(frame.id, "#{frame.type} not available: template registry 未装配") unless templates

          data = frame.data
          case frame.type
          when "templates.clone"
            template_id = data["template"]?.try(&.as_s?)
            new_id = data["new_id"]?.try(&.as_s?)
            patch = data["persona_patch"]?.try(&.as_s?)
            return error_response(frame.id, "template and new_id are required") unless template_id && new_id
            begin
              clone = templates.clone_from_template(template_id, new_id, patch)
              ok_response(frame.id, {"id" => JSON::Any.new(clone.id)})
            rescue ex : ::Sebas::Agents::RegistryError
              error_response(frame.id, ex.message.to_s)
            end
          else # templates.list
            ok_response(frame.id, {"templates" => JSON::Any.new(templates.disk_ids.map { |k| JSON::Any.new(k) })})
          end
        end

        # M4.4-WP4 管理面命令路由：approvals.*（既有）/sessions 生命周期/
        # templates（本卡新增）。写命令认证强制（CWE-863 同口径）；查询读

        # 调度管理面（M4.5-WP6）：写命令经 authenticated_response 闸（dispatch 分流），
        # handler 由 gateway 注入（IPC/HTTP 同一实现语义一致）
        private def scheduling_dispatch(io : TCPSocket, frame : Frame) : String
          handler = @scheduling_admin_handler
          return error_response(frame.id, "#{frame.type} not available: scheduling admin 未装配") unless handler
          params = begin
            JSON.parse(frame.data.to_json)
          rescue
            ::JSON::Any.new(Hash(String, ::JSON::Any).new)
          end
          code, body = handler.call(frame.type.to_s, params)
          code == 200 || code == 202 ? ok_response(frame.id, JSON.parse(body).as_h) : error_response(frame.id, body)
        end

        private def admin_dispatch(io : TCPSocket, frame : Frame) : String
          frame_type = frame.type
          return error_response(frame.id, "missing frame type") unless frame_type
          needs_auth = frame_type != "approvals.pending" &&
                       frame.type != "sessions.lifecycle" && frame.type != "templates.list"
          if needs_auth && !caller_authenticated?(io)
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake")
          end
          return error_response(frame.id, "missing frame type") if frame_type.nil?
          case frame_type
          when .starts_with?("approvals.")
            approvals_dispatch(io, frame)
          when "sessions.steer"
            steer_dispatch(frame)
          when .starts_with?("sessions.")
            lifecycle_dispatch(frame)
          else # templates.*
            templates_dispatch(frame)
          end
        end

        # busy steer 提交（M4.5-WP4）：明确 correction 语义入口——handler 由

        private def steer_dispatch(frame : Frame) : String
          handler = @steer_handler
          return error_response(frame.id, "sessions.steer not available: steer 中心未装配") unless handler
          session_key = frame.field("session_key").try(&.as_s?)
          payload = frame.field("payload").try(&.as_s?)
          return error_response(frame.id, "session_key and payload are required") unless session_key && payload
          # 显式指定但类型错误 → 可读错误（静默当未指定会错误绑定当前活跃 turn）
          given_turn = frame.field("target_turn_id")
          if given_turn && given_turn.as_s?.nil?
            return error_response(frame.id, "target_turn_id must be a string")
          end
          given_gen = frame.field("target_generation")
          if given_gen && given_gen.as_i64?.nil?
            return error_response(frame.id, "target_generation must be an integer")
          end
          target_turn_id = given_turn.try(&.as_s?)
          target_generation = given_gen.try(&.as_i64?)
          receipt = handler.call(session_key, payload, target_turn_id, target_generation)
          ok_response(frame.id, {
            "steer_id"   => JSON::Any.new(receipt.steer_id),
            "status"     => JSON::Any.new(receipt.status.to_s),
            "reason"     => JSON::Any.new(receipt.reason || ""),
            "turn_id"    => JSON::Any.new(receipt.target_turn_id),
            "generation" => JSON::Any.new(receipt.target_generation),
          })
        end

        # approvals 命令路由：approve/deny 是写操作（与 fork/join 同级认证，

        private def approvals_dispatch(io : TCPSocket, frame : Frame) : String
          needs_auth = frame.type != "approvals.pending"
          if needs_auth && !caller_authenticated?(io)
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake")
          end
          frame.type == "approvals.pending" ? approvals_pending_response(frame) : approvals_response(frame)
        end

        # approvals.approve/deny：data.id 必带，data.by 可选；决策写 memo +

        private def approvals_response(frame : Frame) : String
          center = @approvals_center
          return error_response(frame.id, "#{frame.type} not available: approvals 组件未装配") unless center

          id = frame.data["id"]?.try(&.as_s?)
          return error_response(frame.id, "id is required") unless id
          by = frame.data["by"]?.try(&.as_s?) || "operator"
          ok = frame.type == "approvals.approve" ? center.approve(id, by) : center.deny(id, by)
          ok ? ok_response(frame.id, {"id"       => JSON::Any.new(id),
                                      "decision" => JSON::Any.new(frame.type == "approvals.approve" ? "approved" : "denied")}) : error_response(frame.id, "no pending approval #{id}")
        end

        private def approvals_pending_response(frame : Frame) : String
          center = @approvals_center
          return error_response(frame.id, "approvals.pending not available: approvals 组件未装配") unless center

          items = center.pending_requests.map do |req|
            JSON::Any.new({
              "id"        => JSON::Any.new(req.id),
              "tool"      => JSON::Any.new(req.tool),
              "args"      => JSON::Any.new(req.args_summary),
              "run_id"    => JSON::Any.new(req.run_id),
              "deadline"  => JSON::Any.new(req.deadline.to_rfc3339),
              "deny_only" => JSON::Any.new(req.deny_only),
            }.as(Hash(String, JSON::Any)))
          end
          ok_response(frame.id, {"pending" => JSON::Any.new(items)})
        end

        private def fork_join_response(frame : Frame) : String
          handler = @fork_handler
          return error_response(frame.id, "#{frame.type} not available: fork 组件未装配") unless handler

          begin
            result = handler.call(JSON::Any.new(frame.data))
            ok_response(frame.id, {"result" => result})
          rescue ex : ::Sebas::Platform::Store::StoreError
            # 校验异常（缺 task / 缺 main agent 配置）转错误响应——保留连接，
            # 客户端拿到该请求的失败原因而非断连（CodeRabbit）
            error_response(frame.id, ex.message.to_s)
          end
        end

        # 注册 fork/join 命令处理器（gateway 装配后接线；handler 收 IPC 帧数据

        private def runs_response(frame : Frame) : String
          if frame.type == "runs.list"
            runs = @runs_view.try(&.list) || [] of JSON::Any
            return ok_response(frame.id, {"runs" => JSON::Any.new(runs)})
          end
          run_id = frame.field("run_id").try(&.as_s?) || ""
          result = @runs_view.try(&.get(run_id))
          result ? ok_response(frame.id, result) : error_response(frame.id, "run not found")
        end

        # 承诺与提醒管理面（M5.3-WP2 #74）：读命令匿名（语义与 HTTP /api/v1
        # token 闸后的读一致），写命令认证强制（CWE-306 同口径）；语义实现在
        # CommitmentAdmin（gateway 注入，IPC/HTTP 双入口同一份）
        setter commitment_admin_handler : (String, ::JSON::Any -> Tuple(Int32, String))?

        # 受控投影管理面（M7.1-WP2 #89）：读命令匿名、写命令认证，语义实现
        # 在 ProjectionAdmin（gateway 注入，IPC/HTTP 双入口同一份）
        setter projection_admin_handler : (String, ::JSON::Any -> Tuple(Int32, String))?

        private def projection_dispatch(io : TCPSocket, frame : Frame) : String
          if ::Sebas::Admin::ProjectionAdmin::WRITE_COMMANDS.includes?(frame.type.to_s) &&
             !caller_authenticated?(io)
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake")
          end
          handler = @projection_admin_handler
          return error_response(frame.id, "#{frame.type} not available: projection admin 未装配") unless handler
          code, body = handler.call(frame.type.to_s, ::JSON::Any.new(frame.data))
          code == 200 || code == 202 ? ok_response(frame.id, JSON.parse(body).as_h) : error_response(frame.id, body)
        end

        private def commitment_dispatch(io : TCPSocket, frame : Frame) : String
          if ::Sebas::Admin::CommitmentAdmin::WRITE_COMMANDS.includes?(frame.type.to_s) &&
             !caller_authenticated?(io)
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake")
          end
          handler = @commitment_admin_handler
          return error_response(frame.id, "#{frame.type} not available: commitment admin 未装配") unless handler
          code, body = handler.call(frame.type.to_s, ::JSON::Any.new(frame.data))
          code == 200 || code == 202 ? ok_response(frame.id, JSON.parse(body).as_h) : error_response(frame.id, body)
        end

        # TUI 会话命令（M6.5-WP4 #267）：tui.input / tui.submissions.get /
        # sessions.ensure。写命令的认证在 dispatch 分流；校验与幂等落库在
        # gateway 注入的 handler 里（失败以 StoreError 表达，这里统一转 error_response）。
        private def tui_dispatch(frame : Frame) : String
          handler = @tui_handler
          return error_response(frame.id, "#{frame.type} not available: tui 组件未装配") unless handler
          result = handler.call(frame.type.to_s, ::JSON::Any.new(frame.data))
          ok_response(frame.id, result.as_h? || {} of String => ::JSON::Any)
        rescue ex : ::Sebas::Platform::Store::StoreError
          error_response(frame.id, ex.message.to_s)
        end

        private def ok_response(id : String?, payload : Hash(String, JSON::Any)) : String
          IPC.ok(id, payload)
        end

        private def error_response(id : String?, message : String) : String
          IPC.error(id, message)
        end

        # agent 写命令（#429 · 提案 tui-agent-view.md §4.3）：create/update 的
        # 参数校验与事务在 AgentAdmin 内；这里只做帧解析、错误映射与事件发布。
        private def agent_admin_dispatch(frame : Frame) : String
          admin = @agent_admin
          return error_response(frame.id, "#{frame.type} not available: agent admin 未装配") unless admin
          agent_id_field = frame.field("agent_id").try(&.as_s?)
          return error_response(frame.id, "agent_id is required") unless agent_id_field
          agent_id = agent_id_field
          case frame.type
          when "agents.create"
            template = frame.field("template").try(&.as_s?)
            return error_response(frame.id, "template is required") unless template
            receipt = admin.create(
              template: template,
              agent_id: agent_id,
              display_name: frame.field("display_name").try(&.as_s?),
              model: frame.field("model").try(&.as_s?),
              tags: string_array_field(frame, "tags"),
              persona_patch: frame.field("persona_patch").try(&.as_s?),
            )
            # 事件在事务提交后发布（AgentAdmin 已释放写锁并落账）
            @tap.publish(::Sebas::Admin::IPC.event_line("agent.created", {
              "agent_id" => ::JSON::Any.new(receipt["agent_id"].as_s),
              "template" => ::JSON::Any.new(receipt["template"].as_s),
            }))
            ok_response(frame.id, receipt)
          when "agents.update"
            patch_field = frame.field("patch")
            return error_response(frame.id, "patch is required") unless patch_field
            patch = patch_field.as_h?
            return error_response(frame.id, "patch must be an object") unless patch
            receipt = admin.update(agent_id, patch)
            @tap.publish(::Sebas::Admin::IPC.event_line("agent.updated", {
              "agent_id" => ::JSON::Any.new(receipt["agent_id"].as_s),
              "changed"  => receipt["changed"],
            }))
            ok_response(frame.id, receipt)
          else
            error_response(frame.id, "unknown command: #{frame.type}")
          end
        rescue ex : ::Sebas::Agents::AgentAdminError
          error_response(frame.id, ex.message.to_s)
        rescue ex : ArgumentError
          error_response(frame.id, ex.message.to_s)
        end

        # 可选字符串数组字段：缺省 nil；非数组/非字符串元素一律 ArgumentError
        private def string_array_field(frame : Frame, name : String) : Array(String)?
          field = frame.field(name)
          return unless field
          values = field.as_a?
          raise ArgumentError.new("#{name} must be an array of strings") unless values
          values.map do |value|
            value.as_s? || raise ArgumentError.new("#{name} must be an array of strings")
          end
        end

        # ---- 会话查询（M6.7-WP2，契约 fork-join-lifecycle.md §4.2 / §4.3）----
        # 读命令，保持匿名可用（与既有 sessions.list / sessions.read 一致）。

        # 缺省 status 为 active+dormant（Q4=A）：archived 必须显式列出，
        # 不传时不用隐式全量兜底。
        SESSION_LIST_DEFAULT_STATUSES = %w[active dormant]

        # 列表项是两路兼容的返回（#429 契约 §4.2 option B）：`sessions` 仍是
        # 旧客户端认识的字符串键数组（未改语义），另加 `entries` 对象数组承载
        # agent_id / kind / status / last_active_at / archived_path；TUI 消费在
        # #430 落地，届时只读 entries 即可。
        private def sessions_list_response(frame : Frame) : String
          begin
            status_filter = SessionFilterParser.parse(frame.field("status"), "status",
              SessionFilterParser::STATUSES)
            kind_filter = SessionFilterParser.parse(frame.field("kind"), "kind",
              SessionFilterParser::KINDS)
            # agent_id 无固定枚举（agent 可增删），不传 allowed 表 = 任意值可过滤
            agent_filter = SessionFilterParser.parse(frame.field("agent_id"), "agent_id", nil)
          rescue ex : ArgumentError
            return error_response(frame.id, ex.message.to_s)
          end
          # 解析式过滤到查询状态的收敛（#502 review 发现）：
          # - 未传 status → 缺省 active+dormant；
          # - 显式 `*`（includes=nil 且无排除项）→ 不限（含 archived）；
          # - 只给排除项（如 `status=!dormant`）→ 从缺省 active+dormant 出发
          #   减集——archived 仍必须显式点名，不得经排除表达式被静默带出。
          statuses = resolve_session_statuses(status_filter)
          rows = @store.session_query_rows(
            statuses: statuses,
            excluded_statuses: status_filter.try(&.excludes),
            kinds: kind_filter.try(&.includes),
            excluded_kinds: kind_filter.try(&.excludes),
            agent_ids: agent_filter.try(&.includes),
            excluded_agent_ids: agent_filter.try(&.excludes),
          )
          ok_response(frame.id, {
            "sessions" => JSON::Any.new(rows.map { |row| JSON::Any.new(row.session_key) }),
            "entries"  => JSON::Any.new(rows.map { |row| JSON::Any.new(session_entry_json(row)) }),
          })
        end

        private def session_entry_json(row : ::Sebas::Platform::Store::SessionQueryRow) : Hash(String, JSON::Any)
          archived = row.archived_path
          {
            "session_key"    => JSON::Any.new(row.session_key),
            "agent_id"       => JSON::Any.new(row.agent_id),
            "kind"           => JSON::Any.new(row.kind),
            "status"         => JSON::Any.new(row.status),
            "last_active_at" => JSON::Any.new(row.last_active_at),
            "archived_path"  => archived ? JSON::Any.new(archived) : JSON::Any.new(nil),
          }
        end

        private def resolve_session_statuses(filter : ::Sebas::Admin::IPC::SessionFilter?) : Array(String)?
          return SESSION_LIST_DEFAULT_STATUSES unless filter
          return filter.includes if filter.includes
          # 显式 `*` = 不限（含 archived）
          return if filter.excludes.empty?
          SESSION_LIST_DEFAULT_STATUSES.reject { |status| filter.excludes.includes?(status) }
        end

        # 归档会话（archived_path 非空）从 GC 导出的 JSON 全量回放：
        # 按数组原序、不带 cursor、不写 SQLite；缺失/损坏/越界显式报错。
        private def sessions_read_response(frame : Frame) : String
          key = frame.field("session_key").try(&.as_s?) || ""
          row = @store.session_query_row(key)
          if archived_path = row.try(&.archived_path)
            if frame.field("after_cursor")
              return error_response(frame.id, "after_cursor is not accepted for archived session #{key} (archive replay is full-only)")
            end
            begin
              entries = SessionArchive.replay(archived_path, @data_dir)
            rescue ex : ArchiveUnavailable
              return error_response(frame.id, ex.message.to_s)
            end
            return ok_response(frame.id, {"entries" => JSON::Any.new(entries)})
          end
          # SQLite 路径：entries 带持久 cursor（transcripts.id），after_cursor
          # 只取更新行（M6.5-WP2 #265，契约 09 §会话查询）。
          after_cursor = frame.field("after_cursor")
          cursor : Int64? = nil
          if after_cursor
            # JSON 整数在 Crystal 一律解析为 Int64（`JSON::Any::Type` 无 Int32），
            # 故只认 Int64；其它类型/负数一律拒绝，不静默退化成全量。
            parsed = after_cursor.raw.as?(Int64)
            return error_response(frame.id, "after_cursor must be a non-negative integer") unless parsed && parsed >= 0
            cursor = parsed
          end
          rows = @store.transcripts(key, cursor).map do |entry|
            JSON::Any.new({cursor: entry.id, created_at: entry.created_at, role: entry.role,
                           content: entry.content}.to_json)
          end
          ok_response(frame.id, {"entries" => JSON::Any.new(rows)})
        end
      end
    end
  end
end
