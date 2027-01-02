require "yaml"
require "../update/codes"

# update 顶层配置（M13-WP1 #1141，契约 self-update.md §5.6）：
# 渠道/自动检查与自动应用/检查间隔/排空超时/维护窗口。缺省口径：自动检查开、
# 自动应用关（opt-in）、仅 stable、major/prerelease 默认拒绝。无 `update` 块
# 时字段整体为 nil，保持既有行为（不创建默认实例、不触发任何更新语义）。
# 未知键/类型/区间/时间格式由 UpdateConfigValidation 在装载期拒绝，热更新
# 失败保旧快照。
module Sebas
  module Platform
    module Config
      class UpdateMaintenanceWindow
        include YAML::Serializable
        include YAML::Serializable::Strict

        getter start : String

        # `end` 是 Crystal 关键字：YAML 键仍叫 `end`，落在本仓字段 ends_at。
        @[YAML::Field(key: "end")]
        getter ends_at : String

        def initialize(@start : String, @ends_at : String)
        end

        # HH:MM（本地时间）；start > end 表示跨午夜。格式与字段在 validate_raw
        # 与 errors 双处拒绝（raw 阶段给路径，typed 层兜底）。
        TIME_PATTERN = /\A([01][0-9]|2[0-3]):[0-5][0-9]\z/

        def errors(prefix : String) : Array(String)
          list = [] of String
          unless start.matches?(TIME_PATTERN)
            list << "#{prefix}.maintenance_window.start must be HH:MM (00:00..23:59), got #{start.inspect}"
          end
          unless ends_at.matches?(TIME_PATTERN)
            list << "#{prefix}.maintenance_window.end must be HH:MM (00:00..23:59), got #{ends_at.inspect}"
          end
          list
        end
      end

      class UpdateConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        DEFAULT_CHANNEL                = "stable"
        DEFAULT_AUTO_CHECK             = true
        DEFAULT_AUTO_APPLY             = false
        DEFAULT_CHECK_INTERVAL_MINUTES =   1440
        MIN_CHECK_INTERVAL_MINUTES     =     15
        MAX_CHECK_INTERVAL_MINUTES     = 10_080
        DEFAULT_DRAIN_TIMEOUT_SECONDS  =    120
        MIN_DRAIN_TIMEOUT_SECONDS      =      5
        MAX_DRAIN_TIMEOUT_SECONDS      =    900

        getter channel : String = DEFAULT_CHANNEL
        getter? auto_check : Bool = DEFAULT_AUTO_CHECK
        getter? auto_apply : Bool = DEFAULT_AUTO_APPLY
        getter check_interval_minutes : Int32 = DEFAULT_CHECK_INTERVAL_MINUTES
        getter drain_timeout_seconds : Int32 = DEFAULT_DRAIN_TIMEOUT_SECONDS
        getter? allow_major : Bool = false
        getter? allow_prerelease : Bool = false
        getter maintenance_window : UpdateMaintenanceWindow? = nil

        def initialize(@channel : String = DEFAULT_CHANNEL,
                       @auto_check : Bool = DEFAULT_AUTO_CHECK,
                       @auto_apply : Bool = DEFAULT_AUTO_APPLY,
                       @check_interval_minutes : Int32 = DEFAULT_CHECK_INTERVAL_MINUTES,
                       @drain_timeout_seconds : Int32 = DEFAULT_DRAIN_TIMEOUT_SECONDS,
                       @allow_major : Bool = false,
                       @allow_prerelease : Bool = false,
                       @maintenance_window : UpdateMaintenanceWindow? = nil)
        end

        def errors : Array(String)
          list = [] of String
          unless channel == ::Sebas::Platform::Update::SUPPORTED_CHANNELS.first
            list << "update.channel must be #{::Sebas::Platform::Update::SUPPORTED_CHANNELS.first.inspect} (got #{channel.inspect})"
          end
          unless MIN_CHECK_INTERVAL_MINUTES <= check_interval_minutes <= MAX_CHECK_INTERVAL_MINUTES
            list << "update.check_interval_minutes must be in " \
                    "#{MIN_CHECK_INTERVAL_MINUTES}..#{MAX_CHECK_INTERVAL_MINUTES} (got #{check_interval_minutes})"
          end
          unless MIN_DRAIN_TIMEOUT_SECONDS <= drain_timeout_seconds <= MAX_DRAIN_TIMEOUT_SECONDS
            list << "update.drain_timeout_seconds must be in " \
                    "#{MIN_DRAIN_TIMEOUT_SECONDS}..#{MAX_DRAIN_TIMEOUT_SECONDS} (got #{drain_timeout_seconds})"
          end
          if window = maintenance_window
            list.concat(window.errors("update"))
          end
          list
        end
      end

      module UpdateConfigValidation
        extend self

        KEYS = ["channel", "auto_check", "auto_apply", "check_interval_minutes",
                "drain_timeout_seconds", "allow_major", "allow_prerelease",
                "maintenance_window"]

        # 原始 YAML 阶段校验（YAML::Serializable 默认忽略未知键且会丢字段路径）。
        def validate_raw(root : YAML::Any, errors : Array(String)) : Nil
          hash = root.as_h?
          return unless hash
          key = YAML::Any.new("update")
          return unless hash.has_key?(key)
          node = hash[key]
          unless node.raw.is_a?(Hash)
            errors << "update must be a mapping"
            return
          end
          node.as_h.each do |field_node, value_node|
            name = field_node.as_s? || field_node.to_s
            unless KEYS.includes?(name)
              errors << "update.#{name} unknown key"
              next
            end
            validate_raw_field(name, value_node, errors)
          end
        end

        private def validate_raw_field(name : String, node : YAML::Any, errors : Array(String)) : Nil
          case name
          when "channel"
            raw = node.raw
            if raw.is_a?(String)
              unless raw == ::Sebas::Platform::Update::SUPPORTED_CHANNELS.first
                errors << "update.channel must be #{::Sebas::Platform::Update::SUPPORTED_CHANNELS.first.inspect} (got #{raw.inspect})"
              end
            else
              errors << "update.channel must be a string"
            end
          when "auto_check", "auto_apply", "allow_major", "allow_prerelease"
            errors << "update.#{name} must be a boolean" unless node.raw.is_a?(Bool)
          when "check_interval_minutes"
            validate_raw_int(node, "update.check_interval_minutes",
              UpdateConfig::MIN_CHECK_INTERVAL_MINUTES, UpdateConfig::MAX_CHECK_INTERVAL_MINUTES, errors)
          when "drain_timeout_seconds"
            validate_raw_int(node, "update.drain_timeout_seconds",
              UpdateConfig::MIN_DRAIN_TIMEOUT_SECONDS, UpdateConfig::MAX_DRAIN_TIMEOUT_SECONDS, errors)
          when "maintenance_window"
            validate_raw_window(node, errors)
          end
        end

        private def validate_raw_window(node : YAML::Any, errors : Array(String)) : Nil
          raw = node.raw
          if raw.nil?
            return # 显式 null = 不限定窗口
          end
          hash = node.as_h?
          unless hash
            errors << "update.maintenance_window must be a mapping or null"
            return
          end
          hash.each do |field_node, value_node|
            name = field_node.as_s? || field_node.to_s
            unless name == "start" || name == "end"
              errors << "update.maintenance_window.#{name} unknown key"
              next
            end
            value = value_node.raw
            unless value.is_a?(String) && value.matches?(UpdateMaintenanceWindow::TIME_PATTERN)
              errors << "update.maintenance_window.#{name} must be HH:MM (00:00..23:59)"
            end
          end
          keys = hash.keys.map { |k| k.as_s? || k.to_s }
          %w[start end].each do |required|
            unless keys.includes?(required)
              errors << "update.maintenance_window.#{required} missing"
            end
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
        def validate(config : UpdateConfig, errors : Array(String)) : Nil
          errors.concat(config.errors)
        end
      end
    end
  end
end
