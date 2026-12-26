require "yaml"
require "./schema"
require "./agent_manifest_error"

module Sebas
  module Platform
    module Config
      # AMF 的 AgentConfig 字段闭集与唯一映射入口（M11.2-WP1 #936）。
      #
      # 解析器只把 AgentConfig 字段交给这里；嵌套映射的未知键与类型也在此校验。
      # 返回 AgentConfig? 是为了支持 AMF 省略 model（发布前按 template → main 解析）；
      # 未解析出 model 时返回 nil，而不是伪造默认模型。
      module AgentManifestMapper
        extend self

        FIELDS = %w[
          model provider fallbacks retry display_name avatar memory tools skills
          session category tags compaction identity context
        ]

        SESSION_FIELDS      = %w[batch_mode debounce queue steer]
        DEBOUNCE_INT_FIELDS = %w[idle_ms max_wait_ms max_messages max_bytes max_active_buckets]
        QUEUE_FIELDS        = %w[max_pending_batches max_pending_bytes]
        STEER_INT_FIELDS    = %w[debounce_ms max_pending_messages max_wait_ms]

        def to_agent_config(fields : Hash(String, YAML::Any),
                            fallback_model : String? = nil) : AgentConfig
          config, errors = map_fields(fields, fallback_model)
          if config.nil?
            errors << "model: is required (no template/main default)" if errors.empty?
            raise AgentManifestError.new(errors)
          end
          raise AgentManifestError.new(errors) unless errors.empty?
          config
        end

        def map_fields(fields : Hash(String, YAML::Any),
                       fallback_model : String? = nil) : {AgentConfig?, Array(String)}
          errors = [] of String
          fields.each_key do |key|
            errors << "#{key}: unknown AgentConfig field" unless FIELDS.includes?(key)
          end
          check_string(fields, "model", errors, allow_nil: false)
          check_string(fields, "provider", errors)
          check_fallbacks(fields, errors)
          check_retry(fields, errors)
          check_string(fields, "display_name", errors)
          check_string(fields, "avatar", errors)
          check_memory(fields, errors)
          check_tools(fields, errors)
          check_string_array(fields, "skills", errors, allow_nil: true)
          check_session(fields, errors)
          check_string(fields, "category", errors)
          check_string_array(fields, "tags", errors, allow_nil: false)
          check_compaction(fields, errors)
          check_identity(fields, errors)
          check_context(fields, errors)

          model = fields["model"]?.try(&.as_s?)
          errors << "model: must not be empty" if model && model.strip.empty?
          if model.nil? && (fallback = fallback_model)
            if fallback.strip.empty?
              errors << "model: must not be empty"
            else
              model = fallback
            end
          end
          return {nil, errors} unless errors.empty?
          return {nil, [] of String} if model.nil?

          build = fields.dup
          build["model"] = YAML::Any.new(model) unless build.has_key?("model")
          begin
            {AgentConfig.from_yaml(build.to_yaml), errors}
          rescue ex : YAML::ParseException
            {nil, ["<config>: #{ex.message}"]}
          end
        end

        private def check_string(fields : Hash(String, YAML::Any), key : String,
                                 errors : Array(String), allow_nil : Bool = true) : Nil
          if node = fields[key]?
            check_string_value(node, key, errors, allow_nil)
          end
        end

        private def check_string_value(node : YAML::Any, path : String,
                                       errors : Array(String), allow_nil : Bool = true) : Nil
          if node.raw.nil?
            errors << "#{path}: must be a string" unless allow_nil
          elsif !node.raw.is_a?(String)
            errors << "#{path}: must be a string"
          end
        end

        private def check_bool_value(node : YAML::Any, path : String,
                                     errors : Array(String), allow_nil : Bool = true) : Nil
          if node.raw.nil?
            errors << "#{path}: must be a boolean" unless allow_nil
          elsif !node.raw.is_a?(Bool)
            errors << "#{path}: must be a boolean"
          end
        end

        private def check_int32_value(node : YAML::Any, path : String,
                                      errors : Array(String), allow_nil : Bool = false) : Nil
          if node.raw.nil?
            errors << "#{path}: must be a 32-bit integer" unless allow_nil
            return
          end
          value = node.as_i?
          unless value && value >= Int32::MIN.to_i64 && value <= Int32::MAX.to_i64
            errors << "#{path}: must be a 32-bit integer"
          end
        end

        private def check_int64_value(node : YAML::Any, path : String,
                                      errors : Array(String), allow_nil : Bool = true) : Nil
          if node.raw.nil?
            errors << "#{path}: must be an integer" unless allow_nil
            return
          end
          errors << "#{path}: must be an integer" unless node.as_i?
        end

        private def check_string_array(fields : Hash(String, YAML::Any), key : String,
                                       errors : Array(String), allow_nil : Bool) : Nil
          if node = fields[key]?
            check_string_array_value(node, key, errors, allow_nil)
          end
        end

        private def check_string_array_value(node : YAML::Any, path : String,
                                             errors : Array(String), allow_nil : Bool) : Nil
          if node.raw.nil?
            errors << "#{path}: must be an array of strings" unless allow_nil
            return
          end
          array = node.as_a?
          unless array
            errors << "#{path}: must be an array of strings"
            return
          end
          array.each_with_index do |item, index|
            errors << "#{path}[#{index}]: must be a string" unless item.raw.is_a?(String)
          end
        end

        private def mapping(node : YAML::Any, path : String,
                            errors : Array(String)) : Hash(String, YAML::Any)?
          hash = node.as_h?
          unless hash
            errors << "#{path}: must be a mapping"
            return
          end
          result = {} of String => YAML::Any
          hash.each do |key_node, value|
            key = key_node.as_s?
            if key
              result[key] = value
            else
              errors << "#{path}.<key>: field names must be strings"
            end
          end
          result
        end

        private def check_fallbacks(fields : Hash(String, YAML::Any),
                                    errors : Array(String)) : Nil
          node = fields["fallbacks"]?
          return unless node
          array = node.as_a?
          unless array
            errors << "fallbacks: must be an array"
            return
          end
          array.each_with_index do |item, index|
            path = "fallbacks[#{index}]"
            hash = mapping(item, path, errors)
            next unless hash
            hash.each do |key, value|
              case key
              when "model"    then check_string_value(value, "#{path}.model", errors, allow_nil: false)
              when "provider" then check_string_value(value, "#{path}.provider", errors)
              else                 errors << "#{path}.#{key}: unknown field"
              end
            end
            errors << "#{path}.model: is required" unless hash.has_key?("model")
          end
        end

        private def check_retry(fields : Hash(String, YAML::Any),
                                errors : Array(String)) : Nil
          node = fields["retry"]?
          return unless node
          hash = mapping(node, "retry", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "max_attempts", "initial_delay_ms", "max_delay_ms"
              check_int32_value(value, "retry.#{key}", errors)
            else
              errors << "retry.#{key}: unknown field"
            end
          end
        end

        private def check_memory(fields : Hash(String, YAML::Any),
                                 errors : Array(String)) : Nil
          node = fields["memory"]?
          return unless node
          return if node.raw.nil?
          hash = mapping(node, "memory", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "window"
              check_int32_value(value, "memory.window", errors)
            when "inject"
              check_memory_inject(value, errors)
            when "consolidate"
              check_memory_consolidate(value, errors)
            when "history"
              check_memory_history(value, errors)
            else
              errors << "memory.#{key}: unknown field"
            end
          end
        end

        private def check_memory_inject(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "memory.inject", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "enabled"
              check_bool_value(value, "memory.inject.enabled", errors)
            when "soul", "memory", "user"
              check_int32_value(value, "memory.inject.#{key}", errors, allow_nil: true)
            else
              errors << "memory.inject.#{key}: unknown field"
            end
          end
        end

        private def check_identity(fields : Hash(String, YAML::Any),
                                   errors : Array(String)) : Nil
          node = fields["identity"]?
          return unless node
          return if node.raw.nil?
          hash = mapping(node, "identity", errors)
          return unless hash
          hash.each do |key, value|
            if key == "inject"
              check_identity_inject(value, errors)
            else
              errors << "identity.#{key}: unknown field"
            end
          end
        end

        private def check_identity_inject(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "identity.inject", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "enabled"
              check_bool_value(value, "identity.inject.enabled", errors)
            when "time"
              raw = value.raw
              valid = case raw
                      when Bool   then raw == false # YAML 1.1: off → false
                      when String then IDENTITY_TIME_MODES.includes?(raw)
                      else             false
                      end
              unless valid
                errors << "identity.inject.time: must be date, timestamp, or off"
              end
            else
              errors << "identity.inject.#{key}: unknown field"
            end
          end
        end

        # 上下文管理扩展点（M12.7-WP1 #1154）：AMF per-agent context 覆盖字段闭集
        # 与类型/枚举校验，与主配置 Loader raw 校验同口径。
        private def check_context(fields : Hash(String, YAML::Any),
                                  errors : Array(String)) : Nil
          node = fields["context"]?
          return unless node
          return if node.raw.nil?
          hash = mapping(node, "context", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "builder", "compactor" then check_context_selection(value, "context.#{key}", errors)
            when "on_error"             then check_context_on_error(value, errors)
            when "budget_tokens"        then check_context_budget(value, errors)
            else
              errors << "context.#{key}: unknown field"
            end
          end
        end

        private def check_context_selection(value : YAML::Any, path : String,
                                            errors : Array(String)) : Nil
          raw = value.raw
          return if raw.nil?
          unless raw.is_a?(String)
            errors << "#{path}: must be a string"
            return
          end
          text = raw
          valid = text == "builtin" || (text.starts_with?("plugin:") && /\A[a-z][a-z0-9-]{0,63}\z/.matches?(text["plugin:".size..]))
          errors << "#{path}: must be builtin or plugin:<id>" unless valid
        end

        private def check_context_on_error(value : YAML::Any,
                                           errors : Array(String)) : Nil
          raw = value.raw
          return if raw.nil?
          unless raw.is_a?(String)
            errors << "context.on_error: must be a string"
            return
          end
          errors << "context.on_error: must be fail_closed or builtin" unless ["fail_closed", "builtin"].includes?(raw)
        end

        private def check_context_budget(value : YAML::Any,
                                         errors : Array(String)) : Nil
          return if value.raw.nil?
          check_int32_value(value, "context.budget_tokens", errors)
          if number = value.as_i?
            errors << "context.budget_tokens: must be non-negative" if number < 0
          end
        end

        private def check_memory_consolidate(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "memory.consolidate", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "enabled"
              check_bool_value(value, "memory.consolidate.enabled", errors)
            when "window"
              check_int32_value(value, "memory.consolidate.window", errors, allow_nil: true)
            when "idle_after"
              check_string_value(value, "memory.consolidate.idle_after", errors)
            else
              errors << "memory.consolidate.#{key}: unknown field"
            end
          end
        end

        private def check_memory_history(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "memory.history", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "max_lines", "entry_chars"
              check_int32_value(value, "memory.history.#{key}", errors, allow_nil: true)
            else
              errors << "memory.history.#{key}: unknown field"
            end
          end
        end

        private def check_tools(fields : Hash(String, YAML::Any),
                                errors : Array(String)) : Nil
          node = fields["tools"]?
          return unless node
          return if node.raw.nil?
          hash = mapping(node, "tools", errors)
          return unless hash
          hash.each do |key, value|
            if key == "allow"
              check_string_array_value(value, "tools.allow", errors, allow_nil: false)
            else
              errors << "tools.#{key}: unknown field"
            end
          end
        end

        private def check_session(fields : Hash(String, YAML::Any),
                                  errors : Array(String)) : Nil
          node = fields["session"]?
          return unless node
          return if node.raw.nil?
          hash = mapping(node, "session", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "batch_mode"
              check_string_value(value, "session.batch_mode", errors)
            when "debounce" then check_debounce(value, errors)
            when "queue"    then check_queue(value, errors)
            when "steer"    then check_steer(value, errors)
            else                 errors << "session.#{key}: unknown field"
            end
          end
        end

        private def check_debounce(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "session.debounce", errors)
          return unless hash
          hash.each do |key, value|
            if DEBOUNCE_INT_FIELDS.includes?(key)
              check_int64_value(value, "session.debounce.#{key}", errors)
            elsif key == "flush_on_turn_end"
              check_bool_value(value, "session.debounce.flush_on_turn_end", errors)
            elsif key == "group_by"
              check_string_value(value, "session.debounce.group_by", errors)
            else
              errors << "session.debounce.#{key}: unknown field"
            end
          end
        end

        private def check_queue(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "session.queue", errors)
          return unless hash
          hash.each do |key, value|
            if QUEUE_FIELDS.includes?(key)
              check_int64_value(value, "session.queue.#{key}", errors)
            else
              errors << "session.queue.#{key}: unknown field"
            end
          end
        end

        private def check_steer(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "session.steer", errors)
          return unless hash
          hash.each do |key, value|
            if STEER_INT_FIELDS.includes?(key)
              check_int64_value(value, "session.steer.#{key}", errors)
            elsif key == "enabled"
              check_bool_value(value, "session.steer.enabled", errors)
            else
              errors << "session.steer.#{key}: unknown field"
            end
          end
        end

        private def check_compaction(fields : Hash(String, YAML::Any),
                                     errors : Array(String)) : Nil
          node = fields["compaction"]?
          return unless node
          return if node.raw.nil?
          hash = mapping(node, "compaction", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "idle"
              check_compaction_idle(value, errors)
            when "prefix_segments"
              check_int32_value(value, "compaction.prefix_segments", errors, allow_nil: true)
            when "token"
              check_compaction_token(value, errors)
            else
              errors << "compaction.#{key}: unknown field"
            end
          end
        end

        private def check_compaction_token(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "compaction.token", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "enabled"
              check_bool_value(value, "compaction.token.enabled", errors)
            when "ratio"
              check_number_value(value, "compaction.token.ratio", errors)
            when "context_window"
              check_int32_value(value, "compaction.token.context_window", errors, allow_nil: true)
            when "threshold_tokens"
              check_int32_value(value, "compaction.token.threshold_tokens", errors, allow_nil: true)
            when "models"
              check_compaction_token_models(value, errors)
            else
              errors << "compaction.token.#{key}: unknown field"
            end
          end
        end

        private def check_compaction_token_models(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "compaction.token.models", errors)
          return unless hash
          hash.each do |model, value|
            path = "compaction.token.models.#{model}"
            model_hash = mapping(value, path, errors)
            next unless model_hash
            model_hash.each do |key, item|
              case key
              when "context_window"
                check_int32_value(item, "#{path}.context_window", errors, allow_nil: true)
              when "threshold_tokens"
                check_int32_value(item, "#{path}.threshold_tokens", errors, allow_nil: true)
              else
                errors << "#{path}.#{key}: unknown field"
              end
            end
          end
        end

        private def check_number_value(node : YAML::Any, path : String,
                                       errors : Array(String), allow_nil : Bool = false) : Nil
          if node.raw.nil?
            errors << "#{path}: must be a number" unless allow_nil
          elsif !(node.raw.is_a?(Int64) || node.raw.is_a?(Float64))
            errors << "#{path}: must be a number"
          end
        end

        private def check_compaction_idle(node : YAML::Any, errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = mapping(node, "compaction.idle", errors)
          return unless hash
          hash.each do |key, value|
            case key
            when "enabled"
              check_bool_value(value, "compaction.idle.enabled", errors)
            when "idle_after"
              check_string_value(value, "compaction.idle.idle_after", errors)
            when "min_tokens"
              check_int32_value(value, "compaction.idle.min_tokens", errors, allow_nil: true)
            else
              errors << "compaction.idle.#{key}: unknown field"
            end
          end
        end
      end
    end
  end
end
