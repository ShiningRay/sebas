require "yaml"

# notices 顶层配置（M12.6-WP3 #1067，契约 agent-broadcast-notices.md §5.4）：
# 仅控自动源与管理命令上限；管理员 notices.broadcast/list 始终可用（enabled
# 不关闭管理命令）。未知键/类型/越界由 NoticesConfigValidation 在装载期拒绝，
# 热更新失败保旧快照。
module Sebas
  module Platform
    module Config
      class NoticesConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        DEFAULT_ENABLED            = true
        DEFAULT_HEALTH_WINDOW_MS   =    30_000
        MIN_HEALTH_WINDOW_MS       =     1_000
        MAX_HEALTH_WINDOW_MS       =   300_000
        DEFAULT_SOURCE_COOLDOWN_MS =    60_000
        MIN_SOURCE_COOLDOWN_MS     =         0
        MAX_SOURCE_COOLDOWN_MS     = 3_600_000
        DEFAULT_MAX_TARGETS        =       100
        MIN_MAX_TARGETS            =         1
        MAX_MAX_TARGETS            =     1_000
        DEFAULT_MAX_BODY_BYTES     =     4_096
        MIN_MAX_BODY_BYTES         =       256
        MAX_MAX_BODY_BYTES         =    16_384

        getter? enabled : Bool = DEFAULT_ENABLED
        getter health_window_ms : Int32 = DEFAULT_HEALTH_WINDOW_MS
        getter source_cooldown_ms : Int32 = DEFAULT_SOURCE_COOLDOWN_MS
        getter max_targets : Int32 = DEFAULT_MAX_TARGETS
        getter max_body_bytes : Int32 = DEFAULT_MAX_BODY_BYTES

        def initialize(@enabled : Bool = DEFAULT_ENABLED,
                       @health_window_ms : Int32 = DEFAULT_HEALTH_WINDOW_MS,
                       @source_cooldown_ms : Int32 = DEFAULT_SOURCE_COOLDOWN_MS,
                       @max_targets : Int32 = DEFAULT_MAX_TARGETS,
                       @max_body_bytes : Int32 = DEFAULT_MAX_BODY_BYTES)
        end

        # 兼容只读布尔访问（getter? 生成 enabled?；同时暴露 enabled 便于投影/比较）。
        def enabled : Bool
          @enabled
        end

        def errors : Array(String)
          list = [] of String
          unless MIN_HEALTH_WINDOW_MS <= @health_window_ms <= MAX_HEALTH_WINDOW_MS
            list << "notices.health_window_ms must be in " \
                    "#{MIN_HEALTH_WINDOW_MS}..#{MAX_HEALTH_WINDOW_MS} (got #{@health_window_ms})"
          end
          unless MIN_SOURCE_COOLDOWN_MS <= @source_cooldown_ms <= MAX_SOURCE_COOLDOWN_MS
            list << "notices.source_cooldown_ms must be in " \
                    "#{MIN_SOURCE_COOLDOWN_MS}..#{MAX_SOURCE_COOLDOWN_MS} (got #{@source_cooldown_ms})"
          end
          unless MIN_MAX_TARGETS <= @max_targets <= MAX_MAX_TARGETS
            list << "notices.max_targets must be in " \
                    "#{MIN_MAX_TARGETS}..#{MAX_MAX_TARGETS} (got #{@max_targets})"
          end
          unless MIN_MAX_BODY_BYTES <= @max_body_bytes <= MAX_MAX_BODY_BYTES
            list << "notices.max_body_bytes must be in " \
                    "#{MIN_MAX_BODY_BYTES}..#{MAX_MAX_BODY_BYTES} (got #{@max_body_bytes})"
          end
          list
        end
      end

      module NoticesConfigValidation
        extend self

        KEYS = ["enabled", "health_window_ms", "source_cooldown_ms", "max_targets", "max_body_bytes"]

        # 原始 YAML 阶段校验（YAML::Serializable 默认忽略未知键且会丢字段路径）。
        def validate_raw(root : YAML::Any, errors : Array(String)) : Nil
          hash = root.as_h?
          return unless hash
          key = YAML::Any.new("notices")
          return unless hash.has_key?(key)
          node = hash[key]
          unless node.raw.is_a?(Hash)
            errors << "notices must be a mapping"
            return
          end
          node.as_h.each do |field_node, value_node|
            name = field_node.as_s? || field_node.to_s
            unless KEYS.includes?(name)
              errors << "notices.#{name} unknown key"
              next
            end
            validate_raw_field(name, value_node, errors)
          end
        end

        private def validate_raw_field(name : String, node : YAML::Any, errors : Array(String)) : Nil
          case name
          when "enabled"
            errors << "notices.enabled must be a boolean" unless node.raw.is_a?(Bool)
          when "health_window_ms"
            validate_raw_int(node, "notices.health_window_ms",
              NoticesConfig::MIN_HEALTH_WINDOW_MS, NoticesConfig::MAX_HEALTH_WINDOW_MS, errors)
          when "source_cooldown_ms"
            validate_raw_int(node, "notices.source_cooldown_ms",
              NoticesConfig::MIN_SOURCE_COOLDOWN_MS, NoticesConfig::MAX_SOURCE_COOLDOWN_MS, errors)
          when "max_targets"
            validate_raw_int(node, "notices.max_targets",
              NoticesConfig::MIN_MAX_TARGETS, NoticesConfig::MAX_MAX_TARGETS, errors)
          when "max_body_bytes"
            validate_raw_int(node, "notices.max_body_bytes",
              NoticesConfig::MIN_MAX_BODY_BYTES, NoticesConfig::MAX_MAX_BODY_BYTES, errors)
          end
        end

        private def validate_raw_int(node : YAML::Any, path : String, min : Int32, max : Int32,
                                     errors : Array(String)) : Nil
          raw = node.raw
          unless raw.is_a?(Int64)
            errors << "#{path} must be an integer"
            return
          end
          unless min <= raw <= max
            errors << "#{path} must be in #{min}..#{max} (got #{raw})"
          end
        end

        # typed 层纯校验（Loader.validate 与直接构造 Config 均复用）。
        def validate(config : NoticesConfig, errors : Array(String)) : Nil
          errors.concat(config.errors)
        end
      end
    end
  end
end
