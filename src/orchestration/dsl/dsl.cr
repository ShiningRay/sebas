require "yaml"
require "json"
require "../../log"
require "../../sessions/scheduling/policy"

# 编排 DSL（M2-WP1，design.md §7.6）：触发→条件→动作 YAML 解析与校验。
# v1 条件不做图灵完备（§15.3.21）：仅声明式谓词（元数据匹配 + all/any/not 组合）。
module Sebas
  module Orchestration
    module DSL
      class DSLError < ::Exception; end

      class ValidationError < DSLError
        getter errors : Array(String)

        def initialize(@errors)
          super("workflow validation failed:\n" + @errors.map { |e| "  - #{e}" }.join("\n"))
        end
      end

      record Trigger, type : String, schedule : String, source : String
      record Action, id : String, tool : String, args : String, replay : String,
        idempotency_key : String, approval_mode : String, approval_timeout : Int32
      # workflow 级恢复配置（M10-WP3 #831，unattended-recovery.md §7「workflow 可
      # 声明有限预算与显式禁用安全恢复」）。缺省 enabled、预算 3 次总 Attempt
      # （含原 Run）——Q7=C 缺省口径，未标注动作行为不变。
      record RecoveryPolicy, enabled : Bool = true, max_attempts : Int32 = 3,
        deadline_seconds : Int32? = nil
      # workflow 级压缩开关（M11.7-WP1 #993，compaction-run-terminal-seal.md
      # §4.6）：seal_on_run_end 缺省 true；unknown_keys 只承载解析期看到的
      # 未知键，供 Validator 做键闭集校验（disabled 的 workflow 不校验）。
      record CompactionPolicy, seal_on_run_end : Bool = true,
        unknown_keys : Array(String) = [] of String
      # agent：可省（M9.6-WP1 #736，契约 workflow-exec-agent.md §3）；非空时必须是
      # 已配置 agent，装载期只校验存在性，disabled/装配状态留运行期监督体。
      record Workflow, id : String, description : String, enabled : Bool,
        trigger : Trigger, actions : Array(Action),
        batch : ::Sebas::Sessions::Scheduling::SessionPolicyConfig?, agent : String? = nil,
        recovery : RecoveryPolicy? = nil, compaction : CompactionPolicy? = nil

      module Parser
        extend self

        def parse_workflow(raw : String) : Workflow
          doc = YAML.parse(raw)
          from_node(doc)
        rescue ex : YAML::ParseException
          raise DSLError.new("invalid workflow YAML: #{ex.message}") # 消息自带行号
        end

        def from_node(doc : YAML::Any) : Workflow
          id = doc["id"]?.try(&.as_s?)
          raise DSLError.new("workflow.id is required") if id.nil? || id.empty?
          trigger_node = doc["trigger"]?
          raise DSLError.new("workflow.#{id}.trigger is required") unless trigger_node
          trigger = parse_trigger(trigger_node, id)
          actions_node = doc["actions"]?
          actions_list = actions_node.try(&.as_a?)
          raise DSLError.new("workflow.#{id}.actions is required") unless actions_list
          actions = actions_list.map_with_index { |a, i| parse_action(a, id, i) }
          Workflow.new(
            id, doc["description"]?.try(&.as_s?) || "",
            doc["enabled"]?.try(&.as_bool?) != false,
            trigger, actions, parse_batch(doc, id), parse_agent(doc), parse_recovery(doc, id),
            parse_compaction(doc, id)
          )
        end

        # 顶层 compaction 块（M11.7-WP1 #993，契约 §4.6）：键闭集
        # {seal_on_run_end}，布尔，缺省 true。类型错误同 parse_recovery 在解析期
        # 抛 DSLError；未知键留给 Validator（disabled 的 workflow 不校验）。
        private def parse_compaction(doc : YAML::Any, wf_id : String) : CompactionPolicy?
          node = doc["compaction"]?
          return unless node
          unless node.raw.is_a?(Hash)
            raise DSLError.new("workflow.#{wf_id}.compaction must be a mapping")
          end
          seal_on_run_end = true
          if raw_seal = node["seal_on_run_end"]?
            bool = raw_seal.as_bool?
            if bool.nil?
              raise DSLError.new("workflow.#{wf_id}.compaction.seal_on_run_end must be a boolean")
            end
            seal_on_run_end = bool
          end
          unknown_keys = [] of String
          node.as_h.each_key do |key|
            name = key.as_s? || key.to_s
            unknown_keys << name unless name == "seal_on_run_end"
          end
          CompactionPolicy.new(seal_on_run_end, unknown_keys)
        end

        # 顶层 recovery 键（M10-WP3 #831）：enabled（缺省 true）+ max_attempts
        # （缺省 3，含原 Run）。缺段 = Q7=C 缺省，行为与未配置完全一致。
        private def parse_recovery(doc : YAML::Any, wf_id : String) : RecoveryPolicy?
          node = doc["recovery"]?
          return unless node
          unless node.raw.is_a?(Hash)
            raise DSLError.new("workflow.#{wf_id}.recovery must be a mapping")
          end
          enabled = true
          if raw_enabled = node["enabled"]?
            bool = raw_enabled.as_bool?
            raise DSLError.new("workflow.#{wf_id}.recovery.enabled must be a boolean") if bool.nil?
            enabled = bool
          end
          max_attempts = 3
          if raw_max = node["max_attempts"]?
            int = raw_max.as_i64?
            if int.nil? || int <= 0
              raise DSLError.new("workflow.#{wf_id}.recovery.max_attempts must be a positive integer")
            end
            max_attempts = int.to_i32
          end
          deadline_seconds = nil
          if raw_deadline = node["deadline_seconds"]?
            int = raw_deadline.as_i64?
            if int.nil? || int <= 0
              raise DSLError.new("workflow.#{wf_id}.recovery.deadline_seconds must be a positive integer")
            end
            deadline_seconds = int.to_i32
          end
          RecoveryPolicy.new(enabled, max_attempts, deadline_seconds)
        end

        # 顶层 agent 键（M9.6-WP1 #736）：strip 后空串视同缺省。
        private def parse_agent(doc : YAML::Any) : String?
          raw = doc["agent"]?.try(&.as_s?)
          return unless raw
          value = raw.strip
          value.empty? ? nil : value
        end

        private def parse_batch(doc : YAML::Any, wf_id : String) : ::Sebas::Sessions::Scheduling::SessionPolicyConfig?
          node = doc["batch"]?
          return unless node
          begin
            ::Sebas::Sessions::Scheduling::SessionPolicyConfig.from_any(node)
          rescue ex : ::Sebas::Sessions::Scheduling::PolicyError
            raise DSLError.new("workflow.#{wf_id}.batch: #{ex.message}")
          end
        end

        private def parse_trigger(node : YAML::Any, wf_id : String) : Trigger
          type = node["type"]?.try(&.as_s?) || ""
          unless {"cron", "event", "webhook", "account"}.includes?(type)
            raise DSLError.new("workflow.#{wf_id}.trigger.type must be cron/event/webhook/account (got '#{type}')")
          end
          schedule = parse_string_field(node, "schedule", wf_id) || ""
          source = parse_string_field(node, "source", wf_id) || ""
          if type == "cron" && schedule.empty?
            raise DSLError.new("workflow.#{wf_id}.trigger.schedule is required for cron")
          end
          if {"event", "webhook", "account"}.includes?(type) && source.empty?
            raise DSLError.new("workflow.#{wf_id}.trigger.source is required for #{type}")
          end
          Trigger.new(type, schedule, source)
        end

        # F7（M10.4-WP1 #904）：裸 on/off/yes/no 会被 YAML 当布尔，给了值却
        # 不是字符串时按 §4.6 提示加引号，不误报 "is required"。
        private def parse_string_field(node : YAML::Any, key : String, wf_id : String) : String?
          field = node[key]?
          if field && !field.raw.nil? && field.as_s?.nil?
            raise DSLError.new("workflow.#{wf_id}.trigger.#{key} must be a string (quote YAML literals such as on/off/yes/no)")
          end
          field.try(&.as_s?)
        end

        private def parse_action(node : YAML::Any, wf_id : String, index : Int32) : Action
          tag = "workflow.#{wf_id}.actions[#{index}]"
          id = node["id"]?.try(&.as_s?) || ""
          raise DSLError.new("#{tag}.id is required") if id.empty?
          tool = node["tool"]?.try(&.as_s?) || ""
          raise DSLError.new("#{tag}.tool is required") if tool.empty?
          args_node = node["args"]?
          args_json = "{}"
          if args_node
            buffer = IO::Memory.new
            builder = ::JSON::Builder.new(buffer)
            builder.start_document
            args_node.to_json(builder)
            builder.end_document
            builder.flush
            rendered = buffer.to_s
            args_json = rendered == "null" ? "{}" : rendered
          end
          approval = node["approval"]?
          approval_mode = approval.try(&.["mode"]?).try(&.as_s?) || ""
          approval_timeout = approval.try(&.["timeout_seconds"]?).try(&.as_i?) || 300
          Action.new(
            id, tool,
            args_json,
            node["replay"]?.try(&.as_s?) || "",
            node["idempotency_key"]?.try(&.as_s?) || "",
            approval_mode, approval_timeout.to_i32
          )
        end
      end

      module Validator
        extend self

        # subagent.ask 不在白名单（M4x-Comm-WP3 #187）：白名单有、执行无的缺口以
        # 「校验期即报 unknown tool」关死——运行期它落通用执行器查无此工具，run 中途
        # 才失败，前序动作副作用已发生。求助并取结果类编排原语待后续 WP 设计。
        KNOWN_TOOLS = %w[message.send memory.search memory.save session.read fork join]

        # 纯函数校验（热更新复用口径）：返回错误列表，空=合法
        def validate(workflow : Workflow, agent_names : Enumerable(String)) : Array(String)
          errors = [] of String
          agents = agent_names.to_a
          validate_trigger(workflow, errors)
          validate_actions(workflow, agents, errors)
          validate_batch(workflow, errors)
          validate_agent(workflow, agents, errors)
          validate_compaction(workflow, errors)
          errors
        end

        # workflow.compaction 键闭集校验（M11.7-WP1 #993，契约 §4.6）：
        # 未知键在装载期拒绝；enabled: false 的 workflow 不校验 compaction
        # （沿用 disabled 先于校验的既有顺序）。
        private def validate_compaction(workflow : Workflow, errors : Array(String)) : Nil
          return unless workflow.enabled
          policy = workflow.compaction
          return unless policy
          policy.unknown_keys.each do |key|
            errors << "workflow.#{workflow.id}.compaction.#{key}: unknown key"
          end
        end

        # workflow.batch 覆盖校验（session-input-scheduling.md §3.1：workflow 作用域
        # 不继承 gateway.session / agents.*.session；显式字段仍过硬范围校验）
        private def validate_batch(workflow : Workflow, errors : Array(String)) : Nil
          return unless wf_batch = workflow.batch
          begin
            ::Sebas::Sessions::Scheduling::Policy.resolve_workflow(wf_batch)
          rescue ex : ::Sebas::Sessions::Scheduling::PolicyError
            ex.message.to_s.lines.select(&.strip.starts_with?("- ")).each do |line|
              errors << "workflow.#{workflow.id}.batch: #{line.strip.lchop("- ").strip}"
            end
          end
        end

        # agent 只校验存在性（M9.6-WP1 #736）：运行期派生与 disabled/装配判定不在
        # 装载期（引擎/监督体各自负责）。
        private def validate_agent(workflow : Workflow, agents : Array(String), errors : Array(String)) : Nil
          agent = workflow.agent
          return unless agent
          errors << "workflow.#{workflow.id}.agent: unknown agent '#{agent}'" unless agents.includes?(agent)
        end

        private def validate_trigger(workflow : Workflow, errors : Array(String)) : Nil
          return unless workflow.trigger.type == "cron"
          # 最小 cron 合法性：5 或 6 字段
          fields = workflow.trigger.schedule.split(" ", remove_empty: true)
          unless {"5", "6"}.includes?(fields.size.to_s)
            errors << "workflow.#{workflow.id}: cron schedule must have 5 or 6 fields"
          end
        end

        private def validate_actions(workflow : Workflow, agents : Array(String), errors : Array(String)) : Nil
          seen = Set(String).new
          workflow.actions.each do |action|
            tag = "workflow.#{workflow.id}.actions[#{action.id}]"
            errors << "#{tag}: duplicate action id" unless seen.add?(action.id)
            unless {"safe", "effectful", ""}.includes?(action.replay)
              errors << "#{tag}: replay must be safe or effectful (got '#{action.replay}')"
            end
            unless {"", "manual", "smart", "off"}.includes?(action.approval_mode)
              errors << "#{tag}: approval.mode must be manual/smart/off"
            end
            if !KNOWN_TOOLS.includes?(action.tool) && !action.tool.starts_with?("plugin.")
              errors << "#{tag}: unknown tool '#{action.tool}'"
            end
            # 发消息类动作必须带幂等键或可派生（§7.3：不重发）
            if action.tool == "message.send" && action.idempotency_key.empty?
              errors << "#{tag}: message.send requires idempotency_key"
            end
          end
        end
      end
    end
  end
end
