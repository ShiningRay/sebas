require "json"
require "digest/sha256"
require "yaml"
require "./result"
require "../../orchestration/dsl/dsl"
require "../../orchestration/reload/workflow_reloader"
require "../../platform/store/store"

# workflow 写命令（M9.2-WP2 #709，契约 orchestration-write-commands.md §3.3–§3.6）。
#
# 四步写盘：parse/validate（失败不落盘）→ 写同目录 .tmp 并 fsync → rename →
# 触发 WorkflowReloader 全量对账。`rename` 与重载之间没有事务边界，重载失败
# 不回滚文件（回滚会引入第三份事实）：回执 `internal` 并记 `workflow.reload_failed`，
# 提示用 config.reload 或重启收口。
module Sebas
  module Admin
    module Service
      class WorkflowWriter
        # 终态集合（与 runs 口径一致）：非终态的 run 会阻止 delete。
        getter dir : Path

        # 重载与装载查询以闭包注入：网关注入真 reloader（同一实例），spec 可
        # 注入失败/假实现验证 internal 路径，不必起完整网关。
        def initialize(@store : ::Sebas::Platform::Store::Store, @dir : Path,
                       @reload : -> ::Sebas::Orchestration::WorkflowReloader::Report,
                       @registered : String -> Bool,
                       @agent_ids : -> Array(String),
                       @ledger : (String, String, String -> Nil)? = nil)
        end

        # 源文本判定走 WorkflowDirectory.classify（M10.4-WP1 #904 抽取的单一
        # 真源）：与 scan 同序 parse → enabled → 冒号 → validator。
        # Loaded → 返回 workflow；Disabled → 另跑 validator（禁用态也须合法）；
        # 其余回 invalid_argument（errors 取 Entry.errors），不落盘。
        private def parse_source(source : String) : {::Sebas::Orchestration::DSL::Workflow?, Array(String)}
          return {nil, ["source is required"]} if source.strip.empty?
          entry = ::Sebas::Orchestration::WorkflowDirectory.classify(
            source, "inline", @agent_ids.call)
          case entry.status
          when .loaded?
            {entry.workflow, [] of String}
          when .disabled?
            workflow = entry.workflow
            if workflow
              errors = ::Sebas::Orchestration::DSL::Validator.validate(workflow, @agent_ids.call)
              errors.empty? ? {workflow, [] of String} : {nil, errors}
            else
              {nil, ["disabled workflow has no parsed body"]}
            end
          else
            {nil, entry.errors}
          end
        end

        private def path_for(id : String) : Path
          @dir / "#{id}.yaml"
        end

        private def revision_for(id : String) : String?
          path = path_for(id)
          return unless File.exists?(path)
          Digest::SHA256.hexdigest(File.read(path))
        end

        # 写临时文件 → fsync → rename（同目录，保证同一文件系统）。
        private def write_atomic(id : String, source : String) : Nil
          Dir.mkdir_p(@dir)
          target = path_for(id)
          tmp = @dir / "#{id}.yaml.tmp"
          File.open(tmp, "w") do |file|
            file.print(source)
            file.flush
            file.fsync
          end
          File.rename(tmp, target)
        end

        # 重载失败：文件已落盘但不回滚，回执 internal + ledger workflow.reload_failed。
        private def reload_or_fail(event : String, id : String) : Result?
          report = @reload.call
          return if report.failed.empty?
          @ledger.try(&.call("workflow:#{id}", "workflow.reload_failed",
            %({"workflow_id": #{id.to_json}, "event": #{event.to_json}, "error": #{report.failed.join("; ").to_json}})))
          Result.failure("workflow #{id} written but reload failed: #{report.failed.join("; ")}", 500)
        end

        private def workflow_payload(id : String, status : Int32) : Result
          Result.ok({
            "workflow" => JSON::Any.new({
              "id"       => JSON::Any.new(id),
              "revision" => JSON::Any.new(revision_for(id) || ""),
              "file"     => JSON::Any.new("#{id}.yaml"),
            }),
          }, status: status)
        end

        # §3.3 create：id 以 YAML 内字段为准；目录已存在同 id → conflict。
        def create(source : String) : Result
          workflow, errors = parse_source(source)
          return Result.invalid("workflow invalid: #{errors.join("; ")}") unless errors.empty?
          workflow = workflow.as(::Sebas::Orchestration::DSL::Workflow)
          id = workflow.id
          return Result.failure("workflow already exists: #{id}", 409) if File.exists?(path_for(id))
          return Result.failure("workflow already registered: #{id}", 409) if @registered.call(id)
          write_atomic(id, source)
          if failure = reload_or_fail("workflow.created", id)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", "workflow.created",
            %({"workflow_id": #{id.to_json}, "revision": #{(revision_for(id) || "").to_json}})))
          workflow_payload(id, 201)
        end

        # §3.4 update：YAML 内 id 必须等于入参 id（改 id 走 delete + create）；
        # if_revision 与当前文件 sha256 不一致 → conflict（并发写保护）。
        def update(id : String, source : String, if_revision : String?) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = path_for(id)
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          current = revision_for(id)
          if revision = if_revision
            return Result.failure("revision mismatch: #{id}", 409) unless revision == current
          end
          workflow, errors = parse_source(source)
          return Result.invalid("workflow invalid: #{errors.join("; ")}") unless errors.empty?
          workflow = workflow.as(::Sebas::Orchestration::DSL::Workflow)
          return Result.invalid("workflow id in source does not match: #{workflow.id}") unless workflow.id == id
          write_atomic(id, source)
          if failure = reload_or_fail("workflow.updated", id)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", "workflow.updated",
            %({"workflow_id": #{id.to_json}, "revision": #{(revision_for(id) || "").to_json}})))
          workflow_payload(id, 200)
        end

        # §3.5 delete：文件存在且已装载；有非终态 run → conflict 并附 run_ids。
        def delete(id : String) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = path_for(id)
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          return Result.failure("workflow not loaded: #{id}", 404) unless @registered.call(id)
          runs = @store.unfinished_runs_for(id)
          unless runs.empty?
            return Result.new(409, {
              "error"   => JSON::Any.new("workflow has unfinished runs"),
              "run_ids" => JSON::Any.new(runs.map { |run_id| JSON::Any.new(run_id) }),
            })
          end
          File.delete(path)
          if failure = reload_or_fail("workflow.deleted", id)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", "workflow.deleted",
            %({"workflow_id": #{id.to_json}})))
          Result.ok({"deleted" => JSON::Any.new(true), "workflow_id" => JSON::Any.new(id)})
        end

        # §3.6 enable：只改 enabled 字段（其余值保留；serde 重排不保证字节一致，
        # revision 必然变化）。YAML 是唯一真源，不提供独立写 wake_schedules 的入口。
        def enable(id : String, enabled : Bool) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = path_for(id)
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          raw = File.read(path)
          rewritten =
            begin
              doc = YAML.parse(raw).as_h
              doc[YAML::Any.new("enabled")] = YAML::Any.new(enabled)
              doc.to_yaml
            rescue ex : YAML::ParseException
              return Result.invalid("invalid workflow YAML: #{ex.message}")
            end
          # 重写后仍须能解析且校验通过（改 enabled 不应引入新错误）。
          _, errors = parse_source(rewritten)
          return Result.invalid("workflow invalid: #{errors.join("; ")}") unless errors.empty?
          write_atomic(id, rewritten)
          event = enabled ? "workflow.enabled" : "workflow.disabled"
          if failure = reload_or_fail(event, id)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", event,
            %({"workflow_id": #{id.to_json}, "enabled": #{enabled.to_json}})))
          workflow_payload(id, 200)
        end
      end
    end
  end
end
