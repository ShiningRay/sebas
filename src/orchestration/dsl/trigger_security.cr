require "yaml"

# webhook trigger 的 per-hook 安全配置（M12.2-WP1 #1026，契约
# webhook-ingress-security.md §4.1/§4.2）。`security` 段只允许出现在
# type=webhook 的 trigger 下；解析与校验均在装载/写命令/热重载共用的
# DSL 入口完成，错误定位 `workflow.<id>.trigger.security.<field>`。
module Sebas
  module Orchestration
    module DSL
      WEBHOOK_SECURITY_MODES              = ["none", "hmac"]
      DEFAULT_SECURITY_MODE               = "none"
      DEFAULT_TIMESTAMP_TOLERANCE_SECONDS =  300
      MIN_TIMESTAMP_TOLERANCE_SECONDS     =    1
      MAX_TIMESTAMP_TOLERANCE_SECONDS     = 3600
      DEFAULT_RATE_LIMIT_RPS              =  5.0
      DEFAULT_RATE_LIMIT_BURST            =   10

      # per-hook 限流参数（契约 §4.1/§4.5）：默认 5 rps / 10 burst；
      # 只有 security 段存在时生效（由 WP3 限流器消费）。
      record TriggerRateLimit, rps : Float64 = DEFAULT_RATE_LIMIT_RPS,
        burst : Int32 = DEFAULT_RATE_LIMIT_BURST

      # trigger.security 的强类型投影。缺省模式 none；`rate_limit` 始终是
      # 有效值（缺省声明即启用 5/10）。`timestamp_tolerance_seconds` 只允许
      # mode=hmac 显式声明（解析期拒绝 mode=none 的显式声明；纯校验拒绝非默认值）。
      record TriggerSecurity,
        mode : String = DEFAULT_SECURITY_MODE,
        timestamp_tolerance_seconds : Int32 = DEFAULT_TIMESTAMP_TOLERANCE_SECONDS,
        rate_limit : TriggerRateLimit = TriggerRateLimit.new do
        def hmac? : Bool
          mode == "hmac"
        end

        def effective_timestamp_tolerance_seconds : Int32
          hmac? ? timestamp_tolerance_seconds : DEFAULT_TIMESTAMP_TOLERANCE_SECONDS
        end

        def validate(workflow_id : String = "workflow", trigger_type : String = "webhook") : Array(String)
          errors = [] of String
          TriggerSecurityConfig.validate(workflow_id, trigger_type, self, errors)
          errors
        end
      end

      module TriggerSecurityConfig
        extend self

        SECURITY_KEYS   = ["mode", "timestamp_tolerance_seconds", "rate_limit"]
        RATE_LIMIT_KEYS = ["rps", "burst"]

        # 解析 trigger 节点上的可选 security 段；调用方已确定 trigger.type。
        # 缺省整段返回 nil（与旧 workflow 解析结果逐项一致）；存在时校验
        # 映射形态、未知键、类型/范围并返回规范化 TriggerSecurity。
        # ameba:disable Metrics/CyclomaticComplexity — security 各字段逐项解析并定位完整错误路径
        def parse(trigger_node : YAML::Any, trigger_type : String, workflow_id : String) : TriggerSecurity?
          tag = "workflow.#{workflow_id}.trigger.security"
          return unless mapping?(trigger_node) && has_field?(trigger_node, "security")
          if trigger_type != "webhook"
            raise DSLError.new("#{tag}: only allowed for webhook trigger")
          end
          node = trigger_node["security"]?
          unless node && mapping?(node)
            raise DSLError.new("#{tag}: must be a mapping")
          end
          reject_unknown_keys!(node, SECURITY_KEYS, tag)

          mode = DEFAULT_SECURITY_MODE
          if has_field?(node, "mode")
            raw_mode = node["mode"]?
            value = raw_mode.try(&.as_s?)
            unless value && WEBHOOK_SECURITY_MODES.includes?(value)
              raise DSLError.new("#{tag}.mode: must be none or hmac (got #{preview(raw_mode)})")
            end
            mode = value
          end

          tolerance = DEFAULT_TIMESTAMP_TOLERANCE_SECONDS
          if has_field?(node, "timestamp_tolerance_seconds")
            if mode != "hmac"
              raise DSLError.new(
                "#{tag}.timestamp_tolerance_seconds: only allowed when mode is hmac"
              )
            end
            raw_tolerance = node["timestamp_tolerance_seconds"]?
            int = raw_tolerance.try(&.as_i64?)
            if int.nil? || int < MIN_TIMESTAMP_TOLERANCE_SECONDS || int > MAX_TIMESTAMP_TOLERANCE_SECONDS
              raise DSLError.new(
                "#{tag}.timestamp_tolerance_seconds: must be an integer in " \
                "#{MIN_TIMESTAMP_TOLERANCE_SECONDS}..#{MAX_TIMESTAMP_TOLERANCE_SECONDS} " \
                "(got #{preview(raw_tolerance)})"
              )
            end
            tolerance = int.to_i32
          end

          rate_limit = TriggerRateLimit.new
          if has_field?(node, "rate_limit")
            raw_limit = node["rate_limit"]?
            unless raw_limit && mapping?(raw_limit)
              raise DSLError.new("#{tag}.rate_limit: must be a mapping")
            end
            reject_unknown_keys!(raw_limit, RATE_LIMIT_KEYS, "#{tag}.rate_limit")
            rate_limit = parse_rate_limit(raw_limit, "#{tag}.rate_limit")
          end

          TriggerSecurity.new(mode, tolerance, rate_limit)
        end

        private def parse_rate_limit(node : YAML::Any, tag : String) : TriggerRateLimit
          rps = DEFAULT_RATE_LIMIT_RPS
          if has_field?(node, "rps")
            raw_rps = node["rps"]?
            value = raw_rps.try(&.as_f?)
            if value.nil? || !value.finite? || value <= 0.0
              raise DSLError.new("#{tag}.rps: must be a positive finite number (got #{preview(raw_rps)})")
            end
            rps = value
          end

          burst = DEFAULT_RATE_LIMIT_BURST
          if has_field?(node, "burst")
            raw_burst = node["burst"]?
            int = raw_burst.try(&.as_i64?)
            if int.nil? || int < 1 || int > Int32::MAX
              raise DSLError.new("#{tag}.burst: must be an integer >= 1 (got #{preview(raw_burst)})")
            end
            burst = int.to_i32
          end
          TriggerRateLimit.new(rps, burst)
        end

        # 纯函数校验（Validator.validate 调用）：不依赖 YAML，校验 struct 的
        # mode/范围、非 webhook 声明以及 rate_limit 边界；追加错误并返回 nil。
        def validate(workflow_id : String, trigger_type : String,
                     security : TriggerSecurity?, errors : Array(String)) : Nil
          return if security.nil?
          tag = "workflow.#{workflow_id}.trigger.security"
          unless trigger_type == "webhook"
            errors << "#{tag}: only allowed for webhook trigger"
            return
          end
          unless WEBHOOK_SECURITY_MODES.includes?(security.mode)
            errors << "#{tag}.mode: must be none or hmac (got '#{security.mode}')"
          end
          if security.mode == "hmac"
            tolerance = security.timestamp_tolerance_seconds
            unless MIN_TIMESTAMP_TOLERANCE_SECONDS <= tolerance <= MAX_TIMESTAMP_TOLERANCE_SECONDS
              errors << "#{tag}.timestamp_tolerance_seconds: must be in " \
                        "#{MIN_TIMESTAMP_TOLERANCE_SECONDS}..#{MAX_TIMESTAMP_TOLERANCE_SECONDS} " \
                        "(got #{tolerance})"
            end
          elsif security.timestamp_tolerance_seconds != DEFAULT_TIMESTAMP_TOLERANCE_SECONDS
            errors << "#{tag}.timestamp_tolerance_seconds: only allowed when mode is hmac"
          end

          limit = security.rate_limit
          unless limit.rps.finite? && limit.rps > 0.0
            errors << "#{tag}.rate_limit.rps: must be a positive finite number (got #{limit.rps})"
          end
          if limit.burst < 1
            errors << "#{tag}.rate_limit.burst: must be an integer >= 1 (got #{limit.burst})"
          end
        end

        def validate_security(security : TriggerSecurity, trigger_type : String = "webhook",
                              workflow_id : String = "workflow") : Array(String)
          errors = [] of String
          validate(workflow_id, trigger_type, security, errors)
          errors
        end

        private def mapping?(node : YAML::Any) : Bool
          node.raw.is_a?(Hash)
        end

        private def has_field?(node : YAML::Any, name : String) : Bool
          return false unless mapping?(node)
          hash = node.as_h
          hash.has_key?(YAML::Any.new(name))
        end

        private def reject_unknown_keys!(node : YAML::Any, allowed : Array(String), tag : String) : Nil
          node.as_h.each_key do |key|
            name = key.as_s? || key.to_s
            unless allowed.includes?(name)
              raise DSLError.new("#{tag}.#{name}: unknown key")
            end
          end
        end

        private def preview(raw : YAML::Any?) : String
          return "null" if raw.nil?
          text = raw.to_s
          text.size > 80 ? "#{text[0, 80]}..." : text
        end
      end
    end
  end
end
