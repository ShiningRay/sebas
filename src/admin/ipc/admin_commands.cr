require "json"
require "socket"
require "./protocol"
require "../../log"
require "../commitment_admin"
require "../projection_admin"
require "../../platform/store/store"
require "../../agents/agent_admin"
require "../../orchestration/recoveries_view" # recoveries.list/get 投影（M10-WP2 #830，显式声明依赖）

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
            error_response(frame.id, "#{frame.type} requires an authenticated hello handshake", code: "unauthorized")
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

        # templates.list 治理字段回执（M10.5-WP2 #917）：模板库根 entries；
        # 库未装配时退化空表（不报错，契约「根不存在视为空库」）。
        # templates 兼容 id 数组（sebas-web templatesList 消费 {templates: string[]}）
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
              clone = templates.clone_from_template(template_id, new_id, patch, @template_library)
              ok_response(frame.id, {"id"     => JSON::Any.new(clone.instance.id),
                                     "source" => JSON::Any.new(clone.source)})
            rescue ex : ::Sebas::Agents::RegistryError
              error_response(frame.id, ex.message.to_s)
            end
          else # templates.list
            ok_response(frame.id, {
              # templates 兼容 id 数组（sebas-web templatesList 消费）；entries 带治理字段
              "templates" => JSON::Any.new(library_ids),
              "entries"   => JSON::Any.new(list_template_entries),
            })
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
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake", code: "unauthorized")
          end
          return error_response(frame.id, "missing frame type") if frame_type.nil?
          case frame_type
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

        private def runs_response(frame : Frame) : String
          if frame.type == "runs.list"
            state = frame.field("state").try(&.as_s?) || ::Sebas::Orchestration::RunsView::DEFAULT_STATE
            unless ::Sebas::Orchestration::RunsView.valid_state?(state)
              return error_response(frame.id, "invalid state: #{state} (allowed: #{::Sebas::Orchestration::RunsView::STATES.join("/")})")
            end
            runs = @runs_view.try(&.list(state)) || [] of JSON::Any
            return ok_response(frame.id, {"runs" => JSON::Any.new(runs)})
          end
          run_id = frame.field("run_id").try(&.as_s?) || ""
          result = @runs_view.try(&.get(run_id))
          result ? ok_response(frame.id, result) : error_response(frame.id, "run not found")
        end

        # recoveries 只读投影（M10-WP2 #830）：runs_response 同款编解码——
        # 语义与脱敏白名单单点在 RecoveriesView，本方法不得再长分支判断。
        # get 参数名 recovery_id（不叫 id）：IPC 帧信封顶层 id 是帧号，payload
        # 键与其同名会在 TUI client 合并 payload 时覆盖帧号，响应匹配器永远
        # 失配（读超时回 nil）——runs.get 用 run_id 是同一道理。
        private def recoveries_response(frame : Frame) : String
          if frame.type == "recoveries.list"
            state = frame.field("state").try(&.as_s?) || ::Sebas::Orchestration::RecoveriesView::DEFAULT_STATE
            unless ::Sebas::Orchestration::RecoveriesView.valid_state?(state)
              return error_response(frame.id, "invalid state: #{state} (allowed: #{::Sebas::Orchestration::RecoveriesView::STATES.join("/")})")
            end
            recoveries = @recoveries_view.try(&.list(state)) || [] of JSON::Any
            return ok_response(frame.id, {"recoveries" => JSON::Any.new(recoveries)})
          end
          id = frame.field("recovery_id").try(&.as_s?) || ""
          result = @recoveries_view.try(&.get(id))
          result ? ok_response(frame.id, result) : error_response(frame.id, "recovery not found")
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
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake", code: "unauthorized")
          end
          handler = @projection_admin_handler
          return error_response(frame.id, "#{frame.type} not available: projection admin 未装配") unless handler
          code, body = handler.call(frame.type.to_s, ::JSON::Any.new(frame.data))
          code == 200 || code == 202 ? ok_response(frame.id, JSON.parse(body).as_h) : error_response(frame.id, body)
        end

        private def commitment_dispatch(io : TCPSocket, frame : Frame) : String
          if ::Sebas::Admin::CommitmentAdmin::WRITE_COMMANDS.includes?(frame.type.to_s) &&
             !caller_authenticated?(io)
            return error_response(frame.id, "#{frame.type} requires an authenticated hello handshake", code: "unauthorized")
          end
          handler = @commitment_admin_handler
          return error_response(frame.id, "#{frame.type} not available: commitment admin 未装配") unless handler
          code, body = handler.call(frame.type.to_s, ::JSON::Any.new(frame.data))
          code == 200 || code == 202 ? ok_response(frame.id, JSON.parse(body).as_h) : error_response(frame.id, body)
        end

        private def ok_response(id : String?, payload : Hash(String, JSON::Any)) : String
          IPC.ok(id, payload)
        end

        private def error_response(id : String?, message : String, code : String? = nil) : String
          IPC.error(id, message, code)
        end
      end
    end
  end
end
