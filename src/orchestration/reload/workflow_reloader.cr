require "json"
require "../workflow_directory"
require "../engine"
require "../triggers/triggers"

# workflow 热重载（M9.2-WP2 #709，契约 orchestration-write-commands.md §3.7）。
#
# 一次全量对账：目录扫描 → 与引擎注册表三段 diff（新增注册 / 更新替换 /
# 消失注销）→ 触发面重载（webhook 名重建、cron 行对账）。单文件失败只计入
# `skipped`，不中断其余文件，且**保留旧注册**（文件仍在只是解析/校验失败时
# 不注销）；`rename` 与重载之间没有事务边界，重载失败不回滚文件（回滚会引入
# 第三份事实）。
#
# 只作用于 workflow 面：不跑 apply_config 的其余步骤（密钥/插件面不受影响）。
module Sebas
  module Orchestration
    class WorkflowReloader
      Log = Sebas::Log.for("orchestration.reload")

      # 一次对账的结果。`skipped` 是目录里未能装载的文件/条目（disabled/parse/
      # invalid/duplicate，含「保留旧注册」者），`failed` 只在重载自身失败时出现。
      # `entries` 是本次扫描的全量条目（M10.4-WP2 #905：写命令对账用）。
      record Report, added : Array(String), updated : Array(String), removed : Array(String),
        skipped : Array(String), failed : Array(String),
        entries : Array(WorkflowDirectory::Entry) = [] of WorkflowDirectory::Entry

      # 目录扫描的分类结果：可装载集合 + 基线 + 跳过/保留清单。
      private record ScanState,
        workflows : Hash(String, DSL::Workflow),
        revisions : Hash(String, String),
        files : Hash(String, String),
        skipped : Array(String),
        retained : Set(String)

      def initialize(@engine : Engine, @triggers : TriggerManager, @dir : Path,
                     @agent_ids : -> Array(String),
                     @account_ids : String -> Array(String))
        # 基线 revision 与 id→文件名映射：构造时的目录内容。装载注册发生在构造
        # 前后都一致——同一份 scan 结果既登记注册表又登记基线。
        @revisions = {} of String => String
        @files = {} of String => String
        prime_revisions
      end

      # 全量对账。目录不存在视为空（与 WorkflowDirectory.scan 同口径）。
      def reload : Report
        entries = WorkflowDirectory.scan(@dir, @agent_ids.call, @account_ids)
        state = classify(entries)
        before = @engine.workflows.keys
        added = [] of String
        updated = [] of String
        removed = [] of String

        state.workflows.each do |id, workflow|
          if !before.includes?(id)
            added << id
          elsif @revisions[id]? != state.revisions[id]?
            updated << id
          end
          @engine.register(workflow)
        end

        # 消失注销：文件确实不在才注销；文件仍在但本次未能装载的条目保留旧注册
        # （契约 §3.7「单文件失败保留旧注册」），显式 disabled 除外。
        (before - state.workflows.keys).each do |id|
          next if state.retained.includes?(id)
          @engine.unregister(id)
          removed << id
        end

        @revisions = state.revisions
        @files = state.files
        @triggers.reload!
        report = Report.new(added, updated, removed, state.skipped, [] of String, entries)
        Log.info { "workflow reload: +#{added.size} ~#{updated.size} -#{removed.size} skipped=#{state.skipped.size}" }
        report
      rescue ex : Exception
        # 重载失败不回滚文件：回执由调用方给 internal + ledger workflow.reload_failed
        Log.error(exception: ex) { "workflow reload failed" }
        Report.new([] of String, [] of String, [] of String, [] of String, [ex.message || "reload failed"])
      end

      # 是否已装载（写命令的 create/delete 前置判定）。
      def registered?(id : String) : Bool
        @engine.workflows.has_key?(id)
      end

      # 基线登记（网关启动装载后调用；幂等）。
      def prime_revisions : Nil
        WorkflowDirectory.scan(@dir, @agent_ids.call, @account_ids).each do |entry|
          next unless entry.status.loaded?
          id = entry.workflow.try(&.id)
          next if id.nil?
          @revisions[id] = entry.revision || ""
          @files[id] = entry.file
        end
      end

      private def classify(entries : Array(WorkflowDirectory::Entry)) : ScanState
        workflows = {} of String => DSL::Workflow
        revisions = {} of String => String
        files = {} of String => String
        skipped = [] of String
        retained = Set(String).new
        entries.each { |entry| classify_entry(entry, workflows, revisions, files, skipped, retained) }
        ScanState.new(workflows, revisions, files, skipped, retained)
      end

      private def classify_entry(entry : WorkflowDirectory::Entry, workflows : Hash(String, DSL::Workflow),
                                 revisions : Hash(String, String), files : Hash(String, String),
                                 skipped : Array(String), retained : Set(String)) : Nil
        workflow = entry.workflow
        if entry.status.loaded? && workflow
          workflows[workflow.id] = workflow
          revisions[workflow.id] = entry.revision || ""
          files[workflow.id] = entry.file
          return
        end
        skipped << (workflow.try(&.id) || entry.file)
        return if entry.status.disabled?
        if id = workflow.try(&.id)
          retained << id
        else
          # 文件读不出时 id 未知：按上次登记的文件映射找回，保留其注册。
          @files.each do |known_id, file|
            retained << known_id if file == entry.file
          end
        end
      end
    end
  end
end
