require "yaml"
require "json"
require "../../log"
require "../../sessions/scheduling/policy"
require "./trigger_security"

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

      record Trigger, type : String, schedule : String, source : String,
        security : TriggerSecurity? = nil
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
      # workflow 级运行回执配置（M11.4-WP1 #964，workflow-report-channel.md
      # §4.1）：on 闭集 done/failed/stopped，缺省 [failed, stopped]；
      # channel/account/peer/template 必填，装载期由 Validator 校验账号命中、
      # 非空与模板长度。缺段 = 无 report，行为与未配置完全一致。
      record ReportPolicy,
        on : Array(String) = ["failed", "stopped"],
        channel : String = "",
        account : String = "",
        peer : String = "",
        template : String = ""
      # agent：可省（M9.6-WP1 #736，契约 workflow-exec-agent.md §3）；非空时必须是
      # 已配置 agent，装载期只校验存在性，disabled/装配状态留运行期监督体。
      record Workflow, id : String, description : String, enabled : Bool,
        trigger : Trigger, actions : Array(Action),
        batch : ::Sebas::Sessions::Scheduling::SessionPolicyConfig?, agent : String? = nil,
        recovery : RecoveryPolicy? = nil, compaction : CompactionPolicy? = nil,
        report : ReportPolicy? = nil

      module Parser
        extend self

        REPORT_STATUSES = %w[done failed stopped]
        REPORT_KEYS     = %w[on channel account peer template]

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
            parse_compaction(doc, id), parse_report(doc, id)
          )
        end

        # 顶层 report 块（M11.4-WP1 #964，契约 §4.1/§4.5）：块须为 mapping，键闭集
        # {on, channel, account, peer, template}，未知键与类型错误在解析期拒绝并
        # 定位到 workflow.<id>.report.<field>；on 闭集 done/failed/stopped、非空、
        # 无重复，缺省 [failed, stopped]。账号命中与 peer/template 非空、模板长度
        # 留给 Validator（disabled 的 workflow 不校验 report）。
        private def parse_report(doc : YAML::Any, wf_id : String) : ReportPolicy?
          tag = "workflow.#{wf_id}.report"
          # YAML::Any#[]? 对「缺键」与「键值为 null」同形，这里按原始 mapping 的
          # 键存在性区分：显式写 report: null 仍按非 mapping 拒绝。
          present = doc.raw.is_a?(Hash) && doc.as_h.has_key?(YAML::Any.new("report"))
          return unless present
          node = doc["report"]?
          raise DSLError.new("#{tag} must be a mapping") if node.nil?
          unless node.raw.is_a?(Hash)
            raise DSLError.new("#{tag} must be a mapping")
          end
          node.as_h.each_key do |key|
            name = report_key_name(key)
            unless REPORT_KEYS.includes?(name)
              raise DSLError.new("#{tag}.#{name}: unknown key")
            end
          end
          on = ["failed", "stopped"]
          present_on, raw_on = report_field(node, "on")
          if present_on
            list = raw_on.try(&.as_a?)
            raise DSLError.new("#{tag}.on must be a list of strings") unless list
            values = list.map do |item|
              value = item.as_s?
              raise DSLError.new("#{tag}.on must be a list of strings") unless value
              value
            end
            raise DSLError.new("#{tag}.on must not be empty") if values.empty?
            seen = Set(String).new
            values.each do |value|
              unless REPORT_STATUSES.includes?(value)
                raise DSLError.new("#{tag}.on: unsupported status '#{value}' (allowed: done, failed, stopped)")
              end
              unless seen.add?(value)
                raise DSLError.new("#{tag}.on: duplicate status '#{value}'")
              end
            end
            on = values
          end
          ReportPolicy.new(
            on,
            parse_report_string(node, "channel", tag),
            parse_report_string(node, "account", tag),
            parse_report_string(node, "peer", tag),
            parse_report_string(node, "template", tag)
          )
        end

        # YAML 1.1 把未加引号的 on 解析为布尔键 true（与 F7 的值侧同类）：
        # 归一为 "on"，避免设计示例中的 `on: [failed]` 被误判为未知键。
        private def report_key_name(key : YAML::Any) : String
          if name = key.as_s?
            name
          elsif key.raw == true
            "on"
          else
            key.to_s
          end
        end

        # 取 report 字段并保留「键存在但值为 null」与「缺键」的区分。
        private def report_field(node : YAML::Any, name : String) : {Bool, YAML::Any?}
          hash = node.as_h
          key = YAML::Any.new(name)
          return {true, hash[key]?} if hash.has_key?(key)
          if name == "on"
            bool_key = YAML::Any.new(true)
            return {true, hash[bool_key]?} if hash.has_key?(bool_key)
          end
          {false, nil}
        end

        private def parse_report_string(node : YAML::Any, key : String, tag : String) : String
          present, field = report_field(node, key)
          return "" unless present
          value = field.try(&.as_s?)
          raise DSLError.new("#{tag}.#{key} must be a string") if value.nil?
          value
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
          security = TriggerSecurityConfig.parse(node, type, wf_id)
          Trigger.new(type, schedule, source, security)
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
        # agent.turn（M13.2-WP1 #1274，契约 workflow-agent-turn.md §4.1）是白名单里唯一
        # 的 LLM 回合动作：参数闭集由 validate_agent_turn 严格校验；执行体是 WP2 (#1275)
        # 的 Engine 注入分支，不经通用执行器——WP2 落地前运行期查无此工具即 run failed。
        KNOWN_TOOLS                 = %w[message.send memory.search memory.save session.read fork join agent.turn]
        AGENT_TURN_PROMPT_MAX_BYTES = 16384

        # 纯函数校验（热更新复用口径）：返回错误列表，空=合法。
        # account_ids 为账号解析器（渠道类型 → 已配置账号 id），必传且无「放行」
        # 缺省：调用点遗漏表现为编译错误，不允许静默跳过 report 账号校验
        # （M11.4-WP1 #964，契约 §4.5）。
        def validate(workflow : Workflow, agent_names : Enumerable(String),
                     account_ids : String -> Enumerable(String)) : Array(String)
          errors = [] of String
          agents = agent_names.to_a
          validate_trigger(workflow, errors)
          validate_actions(workflow, agents, errors)
          validate_batch(workflow, errors)
          validate_agent(workflow, agents, errors)
          validate_compaction(workflow, errors)
          validate_report(workflow, account_ids, errors)
          errors
        end

        # workflow.report 装载期校验（M11.4-WP1 #964，契约 §4.5）：
        # channel/account 须命中 account_ids(channel)；peer/template 非空，
        # template 不超过 4000 字符；enabled: false 的 workflow 不校验 report
        # （沿用 disabled 先于校验的既有顺序）。
        private def validate_report(workflow : Workflow,
                                    account_ids : String -> Enumerable(String),
                                    errors : Array(String)) : Nil
          return unless workflow.enabled
          report = workflow.report
          return unless report
          tag = "workflow.#{workflow.id}.report"
          if report.channel.strip.empty?
            errors << "#{tag}.channel: must not be empty"
          else
            ids = account_ids.call(report.channel).to_a
            if ids.empty?
              errors << "#{tag}.channel: channel '#{report.channel}' is not configured"
            elsif report.account.strip.empty?
              errors << "#{tag}.account: must not be empty"
            elsif !ids.includes?(report.account)
              errors << "#{tag}.account: account '#{report.account}' is not configured for channel '#{report.channel}'"
            end
          end
          errors << "#{tag}.peer: must not be empty" if report.peer.strip.empty?
          if report.template.strip.empty?
            errors << "#{tag}.template: must not be empty"
          elsif report.template.size > 4000
            errors << "#{tag}.template: must be at most 4000 characters (got #{report.template.size})"
          end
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
          agent = workflow.agent.try(&.strip)
          return if agent.nil? || agent.empty?
          errors << "workflow.#{workflow.id}.agent: unknown agent '#{agent}'" unless agents.includes?(agent)
        end

        private def validate_trigger(workflow : Workflow, errors : Array(String)) : Nil
          TriggerSecurityConfig.validate(workflow.id, workflow.trigger.type,
            workflow.trigger.security, errors)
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
            if !KNOWN_TOOLS.includes?(action.tool) && !action.tool.starts_with?("plugin.") &&
               !valid_mcp_tool_name?(action.tool)
              errors << "#{tag}: unknown tool '#{action.tool}'"
            end
            # 发消息类动作必须带幂等键或可派生（§7.3：不重发）
            if action.tool == "message.send" && action.idempotency_key.empty?
              errors << "#{tag}: message.send requires idempotency_key"
            end
            validate_agent_turn(action, tag, errors) if action.tool == "agent.turn"
          end
        end

        # agent.turn 参数闭集（M13.2-WP1 #1274，契约 workflow-agent-turn.md §4.1）：args 须为
        # JSON object 且键闭集仅 prompt（非空字符串、UTF-8 ≤ AGENT_TURN_PROMPT_MAX_BYTES 字节）；
        # 回合内工具审批由 AgentRuntime 与目标 agent 配置承担，不支持动作级 approval；
        # 幂等由 run/action 派生，不支持自定义 idempotency_key。
        private def validate_agent_turn(action : Action, tag : String, errors : Array(String)) : Nil
          args = begin
            ::JSON.parse(action.args)
          rescue ::JSON::ParseException
            errors << "#{tag}.args: must be a JSON object"
            return
          end
          unless object = args.as_h?
            errors << "#{tag}.args: must be a JSON object (got #{args.raw.class.name})"
            return
          end
          object.each_key do |key|
            errors << "#{tag}.args.#{key}: unknown key" unless key == "prompt"
          end
          if prompt = object["prompt"]?
            if text = prompt.as_s?
              errors << "#{tag}.args.prompt: must not be empty" if text.strip.empty?
              if text.bytesize > AGENT_TURN_PROMPT_MAX_BYTES
                errors << "#{tag}.args.prompt: must be at most #{AGENT_TURN_PROMPT_MAX_BYTES} bytes (got #{text.bytesize})"
              end
            else
              errors << "#{tag}.args.prompt: must be a string"
            end
          else
            errors << "#{tag}.args.prompt: is required"
          end
          errors << "#{tag}: agent.turn 不支持动作级 approval 配置" unless action.approval_mode.empty?
          errors << "#{tag}: agent.turn 使用 run/action 派生幂等，不支持自定义 idempotency_key" unless action.idempotency_key.empty?
        end

        # M12-WP2 #1017：DSL 语法层只放行合法 `mcp.<server>.<tool>`（含四个
        # 通用 resource/prompt 点分工具名）；授权在运行期按 workflow.agent
        # 的 tools.allow 精确全名重查，语法放行不等于授权。
        private def valid_mcp_tool_name?(tool : String) : Bool
          return false unless tool.starts_with?("mcp.")
          rest = tool.byte_slice(4)
          dot = rest.index('.')
          return false unless dot
          server = rest[0, dot]
          tool_name = rest[(dot + 1)..]
          return false unless server.size <= 128 && server.matches?(/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/)
          return false unless tool_name.size <= 128
          tool_name.matches?(/\A[A-Za-z0-9][A-Za-z0-9_-]*(\.[A-Za-z0-9][A-Za-z0-9_-]*)*\z/)
        end
      end
    end
  end
end
