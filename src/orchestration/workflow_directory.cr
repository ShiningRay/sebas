require "digest/sha256"
require "./dsl/dsl"

# workflow 目录对账（M9.2-WP1 #708，契约 orchestration-write-commands.md §3.2）。
#
# 装载与只读对账共用同一份判定，避免「网关说没生效、管理面说已装载」两套口径：
# 网关用 `scan` 的结果注册，`workflows.list` 用同一函数现算 directory 段。
# 本模块只读盘、不写盘、不注册——注册仍由调用方对 Loaded 条目执行。
module Sebas
  module Orchestration
    module WorkflowDirectory
      # 单文件判定结果。`Skipped` 族即契约 `skipped.reason` 词表，一一对应。
      enum Status
        Loaded
        Disabled
        ParseError
        Invalid
        DuplicateId
        Unreadable

        def reason : String
          case self
          in Loaded      then "loaded"
          in Disabled    then "disabled"
          in ParseError  then "parse_error"
          in Invalid     then "invalid"
          in DuplicateId then "duplicate_id"
          in Unreadable  then "unreadable"
          end
        end
      end

      # `revision` 是文件内容 sha256（update 的乐观锁基线）；读不出/解析失败时
      # 仍尽量给出 revision（读到了内容就算），只有 unreadable 没有。
      record Entry, file : String, status : Status, workflow : DSL::Workflow?,
        revision : String?, errors : Array(String)

      def self.loaded?(entry : Entry) : Bool
        entry.status.loaded?
      end

      # 目录扫描：不存在目录视为空（向后兼容，无 workflow 部署时行为不变）。
      # 文件名排序保证同一目录两次扫描顺序稳定；重复 id 只认首个（后者按
      # duplicate_id 记录，不覆盖先装载者）。
      def self.scan(dir : Path, agent_ids : Enumerable(String)) : Array(Entry)
        return [] of Entry unless Dir.exists?(dir)
        files = Dir.children(dir).select(&.ends_with?(".yaml")).sort!
        seen = Set(String).new
        files.map do |file|
          path = dir / file
          raw =
            begin
              File.read(path)
            rescue
              next Entry.new(file, Status::Unreadable, nil, nil, [] of String)
            end
          revision = Digest::SHA256.hexdigest(raw)
          workflow =
            begin
              DSL::Parser.parse_workflow(raw)
            rescue ex : DSL::DSLError
              next Entry.new(file, Status::ParseError, nil, revision, [ex.message || "parse error"])
            end
          next Entry.new(file, Status::Disabled, workflow, revision, [] of String) unless workflow.enabled
          if workflow.trigger.type == "webhook" && workflow.trigger.source.includes?(":")
            next Entry.new(file, Status::Invalid, workflow, revision,
              ["workflow.trigger.source must not contain ':'"])
          end
          errors = DSL::Validator.validate(workflow, agent_ids)
          next Entry.new(file, Status::Invalid, workflow, revision, errors) unless errors.empty?
          unless seen.add?(workflow.id)
            next Entry.new(file, Status::DuplicateId, workflow, revision,
              ["duplicate workflow id '#{workflow.id}' (already loaded from another file)"])
          end
          Entry.new(file, Status::Loaded, workflow, revision, [] of String)
        end
      end
    end
  end
end
