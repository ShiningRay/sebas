require "json"
require "./protocol"
require "../../platform/process_registry"

module Sebas
  module Admin
    module IPC
      # 进程登记表面板（M8.5-WP1 #587，Proposal #511 §2）。
      #
      # 命令集合是封闭的（09-admin-protocol.md）：`processes.list` / `processes.terminate`。
      # - list：Q2=A 的**显式例外**——进程表含命令行、cwd 与 owner，等同本地运维面，
      #   因此即便它是读命令也要求 token（与 `sessions.read` 不同，理由写进契约）；
      # - terminate：写命令，走 `Approvals::Center`（L3，命令类不复用 memo）；
      #   `args_summary` 只能由服务端从登记表构造——memo key 含 SHA1(args_summary)，
      #   客户端回传的命令行可被用来伪造/复用别人的审批决策（硬约束 4）。
      module ProcessCommands
        # 命令行展示上限（与审批卡 DISPLAY_LIMIT 一致）：事件与列表都不透传完整输出。
        COMMAND_DISPLAY_LIMIT = 512

        private def process_dispatch(frame : Frame) : String
          registry = @process_registry
          return error_response(frame.id, "#{frame.type} not available: 进程登记表未装配") unless registry

          case frame.type
          when "processes.list"
            process_list_response(frame, registry)
          when "processes.terminate"
            process_terminate_response(frame, registry)
          else
            error_response(frame.id, "unknown command: #{frame.type}")
          end
        end

        private def process_list_response(frame : Frame, registry : ::Sebas::Platform::ProcessRegistry) : String
          state = frame.field("state").try(&.as_s?)
          if state && !::Sebas::Platform::ProcessRegistry::STATES.includes?(state)
            return error_response(frame.id, "invalid state: #{state} (expected running|terminating)")
          end
          limit = frame.field("limit").try(&.as_i?) || 100
          limit = limit.clamp(1, 200).to_i
          active = registry.list(state, limit).map { |entry| process_entry_json(entry) }
          finished = registry.finished_list(limit).map { |item| process_finished_json(item) }
          ok_response(frame.id, {
            "processes" => JSON::Any.new(active),
            "finished"  => JSON::Any.new(finished),
          })
        end

        private def process_terminate_response(frame : Frame, registry : ::Sebas::Platform::ProcessRegistry) : String
          # 字段名用 `process_id` 而非 `id`：帧信封的 `id` 是请求关联键，
          # 客户端（TUI Pump / Client#request）把它当回包匹配键并用载荷 `id` 覆盖，
          # 用 `id` 传进程会导致响应关联错位（读到超时）。
          id = frame.field("process_id").try(&.as_s?)
          return error_response(frame.id, "process_id is required") if id.nil? || id.empty?

          entry = registry.find(id)
          return error_response(frame.id, "process not found: #{id}") unless entry

          center = @approvals_center
          return error_response(frame.id, "processes.terminate not available: approvals 未装配") unless center

          # args_summary 只从登记表取；不读请求体里的 command/cwd（硬约束 4）。
          summary = "terminate #{entry.id} source=#{entry.source} pid=#{entry.pid} #{entry.command}"
          unattended = frame.field("unattended").try(&.as_bool?) || false
          decision = center.request("processes.terminate", summary, "processes:#{entry.id}",
            unattended, @process_approval_mode, reuse_memo: false)
          unless decision.approved
            return error_response(frame.id, "denied: #{decision.reason}")
          end

          result = registry.terminate(entry.id)
          case result.status
          when "not_found"
            error_response(frame.id, "process not found: #{entry.id}")
          else
            entry_json = result.entry
            finished_json = result.finished
            ok_response(frame.id, {
              "status"   => JSON::Any.new(result.status),
              "process"  => entry_json ? process_entry_json(entry_json) : JSON::Any.new(nil),
              "finished" => finished_json ? process_finished_json(finished_json) : JSON::Any.new(nil),
            })
          end
        end

        private def process_entry_json(entry : ::Sebas::Platform::ProcessRegistry::Entry) : JSON::Any
          cwd = entry.cwd
          owner = entry.owner_ref
          JSON::Any.new({
            "id"          => JSON::Any.new(entry.id),
            "source"      => JSON::Any.new(entry.source),
            "pid"         => JSON::Any.new(entry.pid.to_i64),
            "pgid_or_job" => JSON::Any.new(entry.pgid_or_job),
            "command"     => JSON::Any.new(process_command_display(entry.command)),
            "cwd"         => cwd ? JSON::Any.new(cwd) : JSON::Any.new(nil),
            "owner"       => owner ? JSON::Any.new(owner) : JSON::Any.new(nil),
            "started_at"  => JSON::Any.new(entry.started_at.to_rfc3339),
            "timeout_ms"  => JSON::Any.new(entry.timeout_ms.to_i64),
            "state"       => JSON::Any.new(entry.state),
            "activity"    => JSON::Any.new(entry.activity),
            "bytes_out"   => JSON::Any.new(entry.bytes_out),
          })
        end

        private def process_finished_json(item : ::Sebas::Platform::ProcessRegistry::Finished) : JSON::Any
          code = item.exit_code
          JSON::Any.new({
            "id"          => JSON::Any.new(item.id),
            "source"      => JSON::Any.new(item.source),
            "pid"         => JSON::Any.new(item.pid.to_i64),
            "command"     => JSON::Any.new(process_command_display(item.command)),
            "exit_code"   => code ? JSON::Any.new(code.to_i64) : JSON::Any.new(nil),
            "duration_ms" => JSON::Any.new(item.duration_ms),
            "reason"      => JSON::Any.new(item.reason),
            "finished_at" => JSON::Any.new(item.finished_at.to_rfc3339),
          })
        end

        private def process_command_display(command : String) : String
          return command if command.size <= COMMAND_DISPLAY_LIMIT

          "#{command[0, COMMAND_DISPLAY_LIMIT - 1]}…"
        end
      end
    end
  end
end
