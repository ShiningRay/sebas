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
                       @account_ids : String -> Array(String),
                       @ledger : (String, String, String -> Nil)? = nil)
        end

        # 源文本判定走 WorkflowDirectory.classify（M10.4-WP1 #904 抽取的单一
        # 真源）：与 scan 同序 parse → enabled → 冒号 → validator。
        # Loaded → 返回 workflow；Disabled → 另跑 validator（禁用态也须合法）；
        # 其余回 invalid_argument（errors 取 Entry.errors），不落盘。
        private def parse_source(source : String) : {::Sebas::Orchestration::DSL::Workflow?, Array(String)}
          return {nil, ["source is required"]} if source.strip.empty?
          entry = ::Sebas::Orchestration::WorkflowDirectory.classify(
            source, "inline", @agent_ids.call, @account_ids)
          case entry.status
          when .loaded?
            {entry.workflow, [] of String}
          when .disabled?
            workflow = entry.workflow
            if workflow
              errors = ::Sebas::Orchestration::DSL::Validator.validate(
                workflow, @agent_ids.call, @account_ids)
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

        # 按 id 定位实际文件（M10.4-WP3 #906，契约 §4.4）：现扫目录，取
        # workflow.id == id 的首个条目的 file，优先 Loaded / Disabled；无命中回退
        # <id>.yaml。只在 data_dir/workflows/ 内解析，不接受调用方传入路径。
        private def file_for(id : String) : Path
          entries = ::Sebas::Orchestration::WorkflowDirectory.scan(
            @dir, @agent_ids.call, @account_ids)
            .select { |entry| entry.workflow.try(&.id) == id }
          entry = entries.find { |e| e.status.loaded? || e.status.disabled? } || entries.first?
          @dir / (entry.try(&.file) || "#{id}.yaml")
        end

        private def revision_for(path : Path) : String?
          return unless File.exists?(path)
          Digest::SHA256.hexdigest(File.read(path))
        end

        # 写临时文件 → fsync → rename（同目录，保证同一文件系统）。
        private def write_atomic(path : Path, source : String) : Nil
          Dir.mkdir_p(@dir)
          tmp = @dir / (path.stem + ".yaml.tmp")
          File.open(tmp, "w") do |file|
            file.print(source)
            file.flush
            file.fsync
          end
          File.rename(tmp, path)
        end

        # 重载失败：文件已落盘但不回滚，回执 internal + ledger workflow.reload_failed。
        private def reload_or_fail(event : String, id : String) : Result?
          report = @reload.call
          return if report.failed.empty?
          @ledger.try(&.call("workflow:#{id}", "workflow.reload_failed",
            %({"workflow_id": #{id.to_json}, "event": #{event.to_json}, "error": #{report.failed.join("; ").to_json}})))
          Result.failure("workflow #{id} written but reload failed: #{report.failed.join("; ")}", 500)
        end

        # 写前查重（M10.4-WP2 #905，契约 §4.2）：现扫目录，存在 workflow.id == id
        # 的条目即冲突（不论状态、不论文件名），载荷带 file。取代「<id>.yaml 存在」
        # 与「已注册」两条判断——它们漏掉异名文件与未对账文件（F5）。
        private def find_existing(id : String) : ::Sebas::Orchestration::WorkflowDirectory::Entry?
          ::Sebas::Orchestration::WorkflowDirectory.scan(
            @dir, @agent_ids.call, @account_ids).find do |entry|
            entry.workflow.try(&.id) == id
          end
        end

        # 写后对账（M10.4-WP2 #905，契约 §4.2）：以对账落点为准，不看回执想当然。
        # 目标条目 Loaded 且已注册，或 Disabled 且未注册，且 revision 等于本次写入
        # 内容的 sha256，才算成功（nil）；DuplicateId 回 conflict 409 并带
        # conflicts_with；其余回 internal 500。失败处置：create 删除本次写入的新
        # 文件（此前不存在、从未注册，删除即恢复原状）；update/enable 保留文件
        # （重载失败不回滚的既定取舍），ledger 记 workflow.not_loaded。
        private def reconcile_after_write(id : String, event : String,
                                          written_sha : String, target_file : String,
                                          is_create : Bool) : Result?
          report = @reload.call
          unless report.failed.empty?
            @ledger.try(&.call("workflow:#{id}", "workflow.reload_failed",
              %({"workflow_id": #{id.to_json}, "event": #{event.to_json}, "error": #{report.failed.join("; ").to_json}})))
            reason = "workflow #{id} written but reload failed: #{report.failed.join("; ")}"
            delete_new_file_if_create(id) if is_create
            return Result.failure(reason, 500)
          end
          # 目标条目按本次写入的文件名定位（create 写 <id>.yaml，update/enable 写
          # file_for 定位的实际文件，M10.4-WP3 #906）：按 id 找会误取同 id 的已装载
          # 条目，DuplicateId 场景拿到的是冲突源而非目标。
          target = report.entries.find { |entry| entry.file == target_file }
          result = reconcile_entry(id, target, written_sha, report)
          if result
            file = target.try(&.file) || target_file
            @ledger.try(&.call("workflow:#{id}", "workflow.not_loaded",
              %({"workflow_id": #{id.to_json}, "event": #{event.to_json}, "file": #{file.to_json}, "reason": #{result.error.to_s.to_json}})))
            delete_new_file_if_create(id) if is_create
          end
          result
        end

        # 对账单条目：契约 §4.2 判定表。Loaded/Disabled 看注册状态与 revision；
        # DuplicateId 取已装载那份的 file 作 conflicts_with；其余兜底 internal。
        private def reconcile_entry(id : String, target : ::Sebas::Orchestration::WorkflowDirectory::Entry?,
                                    written_sha : String,
                                    report : ::Sebas::Orchestration::WorkflowReloader::Report) : Result?
          return Result.failure("workflow #{id} written but absent from directory scan", 500) if target.nil?
          registered = @registered.call(id)
          revision_ok = target.revision == written_sha
          case target.status
          when .loaded?
            reconcile_ok(id, "loaded", registered, true, revision_ok)
          when .disabled?
            reconcile_ok(id, "disabled", registered, false, revision_ok)
          when .duplicate_id?
            loaded_file = report.entries
              .find { |entry| entry.status.loaded? && entry.workflow.try(&.id) == id }
              .try(&.file) || ""
            Result.new(409, {
              "error"          => JSON::Any.new("workflow id conflict: #{id}"),
              "conflicts_with" => JSON::Any.new(loaded_file),
            })
          else
            Result.failure("workflow #{id} written but reconcile failed: status=#{target.status}", 500)
          end
        end

        # Loaded 行须已注册（want_registered=true）、Disabled 行须未注册（false）；
        # revision 均须等于本次写入。两条件都满足即对账成功（nil），任一不满足
        # 回 internal 500。
        private def reconcile_ok(id : String, status : String, actual_registered : Bool,
                                 want_registered : Bool, revision_ok : Bool) : Result?
          return if actual_registered == want_registered && revision_ok
          Result.failure("workflow #{id} written but reconcile failed: status=#{status} registered=#{actual_registered} revision_mismatch=#{!revision_ok}", 500)
        end

        # create 失败处置：删除本次写入的新文件（原状恢复）。
        private def delete_new_file_if_create(id : String) : Nil
          File.delete(path_for(id)) if File.exists?(path_for(id))
        end

        private def workflow_payload(id : String, status : Int32, file : String? = nil) : Result
          actual_file = file || file_for(id).basename
          Result.ok({
            "workflow" => JSON::Any.new({
              "id"       => JSON::Any.new(id),
              "revision" => JSON::Any.new(revision_for(@dir / actual_file) || ""),
              "file"     => JSON::Any.new(actual_file),
            }),
          }, status: status)
        end

        # §3.3 create：id 以 YAML 内字段为准；写前现扫目录查重（同 id 即 409 带
        # file，M10.4-WP2 #905）；写后对账落点不符回失败并按契约处置文件。
        # create 恒写 <id>.yaml（§4.4）。
        def create(source : String) : Result
          workflow, errors = parse_source(source)
          return Result.invalid("workflow invalid: #{errors.join("; ")}") unless errors.empty?
          workflow = workflow.as(::Sebas::Orchestration::DSL::Workflow)
          id = workflow.id
          if conflict = find_existing(id)
            return Result.new(409, {
              "error" => JSON::Any.new("workflow already exists: #{id}"),
              "file"  => JSON::Any.new(conflict.file),
            })
          end
          write_atomic(path_for(id), source)
          if failure = reconcile_after_write(id, "workflow.created", Digest::SHA256.hexdigest(source),
               "#{id}.yaml", true)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", "workflow.created",
            %({"workflow_id": #{id.to_json}, "revision": #{(revision_for(path_for(id)) || "").to_json}})))
          workflow_payload(id, 201, "#{id}.yaml")
        end

        # §3.4 update：YAML 内 id 必须等于入参 id（改 id 走 delete + create）；
        # if_revision 与当前文件 sha256 不一致 → conflict（并发写保护）。
        def update(id : String, source : String, if_revision : String?) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = file_for(id)
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          current = revision_for(path)
          if revision = if_revision
            return Result.failure("revision mismatch: #{id}", 409) unless revision == current
          end
          workflow, errors = parse_source(source)
          return Result.invalid("workflow invalid: #{errors.join("; ")}") unless errors.empty?
          workflow = workflow.as(::Sebas::Orchestration::DSL::Workflow)
          return Result.invalid("workflow id in source does not match: #{workflow.id}") unless workflow.id == id
          write_atomic(path, source)
          if failure = reconcile_after_write(id, "workflow.updated", Digest::SHA256.hexdigest(source),
               path.basename, false)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", "workflow.updated",
            %({"workflow_id": #{id.to_json}, "revision": #{(revision_for(path) || "").to_json}})))
          workflow_payload(id, 200, path.basename)
        end

        # §3.5 delete：前置「文件存在」（M10.4-WP3 #906，契约 §4.3，修 F4——禁用
        # 与被跳过的文件删得掉）；有非终态 run → conflict 并附 run_ids。删除后
        # reload：已注册者注销（含「保留旧注册」者），未注册者无事。
        def delete(id : String) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = file_for(id)
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          runs = @store.unfinished_runs_for(id)
          unless runs.empty?
            return Result.new(409, {
              "error"   => JSON::Any.new("workflow has unfinished runs"),
              "run_ids" => JSON::Any.new(runs.map { |run_id| JSON::Any.new(run_id) }),
            })
          end
          was_loaded = @registered.call(id)
          File.delete(path)
          if failure = reload_or_fail("workflow.deleted", id)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", "workflow.deleted",
            %({"workflow_id": #{id.to_json}, "was_loaded": #{was_loaded.to_json}})))
          Result.ok({"deleted" => JSON::Any.new(true), "workflow_id" => JSON::Any.new(id)})
        end

        # §3.6 enable：只改 enabled 字段（其余值保留；serde 重排不保证字节一致，
        # revision 必然变化）。YAML 是唯一真源，不提供独立写 wake_schedules 的入口。
        # 读写路径走 file_for（M10.4-WP3 #906，契约 §4.4）——异名手写文件可被改。
        def enable(id : String, enabled : Bool) : Result
          return Result.invalid("id is required") if id.strip.empty?
          path = file_for(id)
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
          write_atomic(path, rewritten)
          event = enabled ? "workflow.enabled" : "workflow.disabled"
          if failure = reconcile_after_write(id, event, Digest::SHA256.hexdigest(rewritten),
               path.basename, false)
            return failure
          end
          @ledger.try(&.call("workflow:#{id}", event,
            %({"workflow_id": #{id.to_json}, "enabled": #{enabled.to_json}})))
          workflow_payload(id, 200, path.basename)
        end
      end
    end
  end
end
