require "json"
require "digest/sha256"
require "./result"
require "../../orchestration/workflow_directory"

# workflows 域命令（M9.2-WP1 #708，契约 orchestration-write-commands.md §3.2）。
#
# `workflows.list` 是请求时现算的只读视图：目录里存在但未装载的文件必须出现
# （含 skipped.reason），否则运维看不到「我加的 workflow 为什么没生效」。
# 装载本身由网关复用 `WorkflowDirectory.scan`，因此这里不做第二套判定。
module Sebas
  module Admin
    module Service
      module Workflows
        extend self

        # `registered_ids` 为当前引擎里真正注册的 workflow id（网关注入）；
        # 未注入时按「本次扫描判定为 Loaded 的集合」返回，便于无引擎场景
        # （HTTP 只读、测试）仍得到自洽视图。
        # `workflows.get`（编辑回填用读命令）：按 `<id>.yaml` 约定读源文全文，
        # revision 与 list/update 同一口径（文件内容 sha256）。文件不存在 404；
        # 只读磁盘，不碰引擎注册表——未装载的手写文件也能取到源文。
        def get(data_dir : Path, id : String) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = data_dir / "workflows" / "#{id}.yaml"
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          source = begin
            File.read(path)
          rescue ex : IO::Error
            # 目录冒充 .yaml 等不可读形态：与 list 的 unreadable 判定同源
            return Result.failure("workflow unreadable: #{id} (#{ex.message})", 500)
          end
          Result.ok({
            "id"       => JSON::Any.new(id),
            "source"   => JSON::Any.new(source),
            "revision" => JSON::Any.new(Digest::SHA256.hexdigest(source)),
          })
        end

        def list(data_dir : Path, agent_ids : Enumerable(String), registered_ids : Array(String)? = nil) : Result
          entries = ::Sebas::Orchestration::WorkflowDirectory.scan(data_dir / "workflows", agent_ids)
          loaded = entries.select(&.status.loaded?)
          loaded_ids = loaded.compact_map { |entry| entry.workflow.try(&.id) }
          visible_ids = registered_ids || loaded_ids
          workflows = loaded.compact_map do |entry|
            workflow = entry.workflow
            next unless workflow
            next unless visible_ids.includes?(workflow.id)
            workflow_json(workflow, entry.revision)
          end
          skipped = entries.reject(&.status.loaded?).map do |entry|
            JSON::Any.new({
              "file"   => JSON::Any.new(entry.file),
              "reason" => JSON::Any.new(entry.status.reason),
            } of String => JSON::Any)
          end
          Result.ok({
            "workflows" => JSON::Any.new(workflows),
            "directory" => JSON::Any.new({
              "loaded"  => JSON::Any.new(loaded_ids.map { |id| JSON::Any.new(id) }),
              "skipped" => JSON::Any.new(skipped),
            } of String => JSON::Any),
          })
        end

        private def workflow_json(workflow : ::Sebas::Orchestration::DSL::Workflow,
                                  revision : String?) : JSON::Any
          JSON::Any.new({
            "id"          => JSON::Any.new(workflow.id),
            "description" => JSON::Any.new(workflow.description),
            "enabled"     => JSON::Any.new(workflow.enabled),
            "trigger"     => JSON::Any.new({
              "type"     => JSON::Any.new(workflow.trigger.type),
              "schedule" => JSON::Any.new(workflow.trigger.schedule),
              "source"   => JSON::Any.new(workflow.trigger.source),
            } of String => JSON::Any),
            "actions_count" => JSON::Any.new(workflow.actions.size.to_i64),
            "revision"      => JSON::Any.new(revision),
          } of String => JSON::Any)
        end
      end
    end
  end
end
