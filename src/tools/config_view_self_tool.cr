# frozen_string_literal: true

require "json"
require "./registry"
require "../platform/store/session_query_store"

# config.view_self 只读工具（M12.9-WP2 #1165，契约 agent-config-self-view.md §5）：
# 输入闭集仅可选 `section`（model/limits/tools/skills），默认返回 SelfConfigView
# 全量自身生效配置视图；无 agent_id/路径/raw 参数。目标 agent 由当前 turn 的
# 已认证身份派生（Gateway 在 turn 起始绑定，builder 捕获同 turn 配置快照与
# Face；用户入参不参与目标选择）。读调用写结构化审计日志：agent/session/turn、
# 工具名、请求分区、结果状态；日志与错误不携带视图内容或凭据。
module Sebas
  module Tools
    class ConfigViewSelfTool < Tool
      NAME                  = "config.view_self"
      SECTIONS              = ["model", "limits", "tools", "skills"]
      ALLOWED_KEYS          = ["section"]
      DEFAULT_SECTION_LABEL = "default"
      INVALID_SECTION_LABEL = "invalid"
      Log                   = Sebas::Log.for("tools.config_view_self")

      alias ViewBuilder = Proc(Hash(String, JSON::Any))

      # 一个 turn 的绑定：agent/turn 身份 + 投影闭包（捕获该 turn 起始快照）。
      record TurnBinding, agent_id : String, turn_id : String, view_builder : ViewBuilder

      property turn_binding : TurnBinding? = nil

      def initialize
        super(NAME,
          "Read the current authenticated agent's own redacted effective config view " \
          "(optional section: model, limits, tools, skills)",
          ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
      end

      # 每 turn 由装配方绑定；未绑定（非 Gateway turn 路径）时 fail-closed。
      def bind_turn(agent_id : String, turn_id : String, view_builder : ViewBuilder) : Nil
        @turn_binding = TurnBinding.new(agent_id, turn_id, view_builder)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        hash = args.as_h?
        unless hash
          return fail_with_audit(ctx, @turn_binding, DEFAULT_SECTION_LABEL, "invalid_args",
            "arguments must be a JSON object")
        end
        if unknown = hash.keys.find { |key| !ALLOWED_KEYS.includes?(key) }
          return fail_with_audit(ctx, @turn_binding, DEFAULT_SECTION_LABEL, "invalid_args",
            "unknown argument: #{sanitize_key(unknown)}")
        end

        section : String? = nil
        section_label = DEFAULT_SECTION_LABEL
        if hash.has_key?("section")
          value = hash["section"].as_s?
          if value.nil?
            return fail_with_audit(ctx, @turn_binding, INVALID_SECTION_LABEL, "invalid_args",
              "section must be a string")
          end
          unless SECTIONS.includes?(value)
            return fail_with_audit(ctx, @turn_binding, INVALID_SECTION_LABEL, "invalid_args",
              "section must be one of model, limits, tools, skills")
          end
          section = value
          section_label = value
        end

        binding = @turn_binding
        unless binding
          return fail_with_audit(ctx, nil, section_label, "context_unavailable",
            "config.view_self requires the authenticated turn context")
        end
        session_agent = ::Sebas::Platform::Store::SessionKey.agent_id(ctx.session_key)
        if session_agent != binding.agent_id
          return fail_with_audit(ctx, binding, section_label, "scope_denied",
            "config.view_self 仅可读取当前 turn 已认证 agent 的视图")
        end

        full = begin
          binding.view_builder.call
        rescue ex : ::Exception
          Log.warn { "config.view_self projection failed class=#{ex.class.name}" }
          return fail_with_audit(ctx, binding, section_label, "view_unavailable",
            "self config view is unavailable")
        end

        output = JSON::Any.new(shape_view(full, section)).to_json
        audit(ctx, binding, section_label, "ok")
        ToolResult.success(output)
      end

      private def shape_view(full : Hash(String, JSON::Any), section : String?) : Hash(String, JSON::Any)
        return full if section.nil?

        selected = {} of String => JSON::Any
        selected["schema_version"] = full["schema_version"]? || JSON::Any.new(nil)
        selected["agent_id"] = full["agent_id"]? || JSON::Any.new(nil)
        selected[section] = full[section]? || JSON::Any.new(nil)
        selected
      end

      private def fail_with_audit(ctx : ToolContext, binding : TurnBinding?, section_label : String,
                                  status : String, message : String) : ToolResult
        audit(ctx, binding, section_label, status)
        ToolResult.fail(message, status, ErrorCategory::Permanent)
      end

      private def audit(ctx : ToolContext, binding : TurnBinding?, section_label : String,
                        status : String) : Nil
        agent = binding.try(&.agent_id) || "unknown"
        turn = binding.try(&.turn_id) || ctx.event_id
        Log.info do
          "config.view_self audit agent=#{agent} session=#{ctx.session_key} turn=#{turn} " \
          "tool=#{NAME} section=#{section_label} status=#{status}"
        end
      end

      # 错误信息中的未知参数名截断，避免把任意长/控制字符回显进错误与日志。
      private def sanitize_key(key : String) : String
        key.size > 64 ? "#{key[0, 64]}..." : key
      end
    end
  end
end
