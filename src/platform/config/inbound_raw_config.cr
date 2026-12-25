require "yaml"

# inbound_raw 顶层配置（M12.3-WP2 #1039，契约 email-inbound-normalization.md
# §5.3/§6）：原件留存默认关闭（opt-in）；max_message_bytes 同时是取信/解析与
# 留存单封上限（1..64 MiB），retain_days 为 1..365 天。未知键/类型/范围由
# InboundRawConfigValidation 在装载期拒绝，热更新失败保旧快照。
module Sebas
  module Platform
    module Config
      class InboundRawConfig
        include YAML::Serializable
        include YAML::Serializable::Strict

        DEFAULT_MESSAGE_BYTES = 26_214_400 # 25 MiB
        MIN_MESSAGE_BYTES     =          1
        MAX_MESSAGE_BYTES     = 64 * 1024 * 1024 # 64 MiB
        DEFAULT_RETAIN_DAYS   =  30
        MIN_RETAIN_DAYS       =   1
        MAX_RETAIN_DAYS       = 365

        getter? enabled : Bool = false
        getter max_message_bytes : Int32 = DEFAULT_MESSAGE_BYTES
        getter retain_days : Int32 = DEFAULT_RETAIN_DAYS

        def initialize(@enabled : Bool = false,
                       @max_message_bytes : Int32 = DEFAULT_MESSAGE_BYTES,
                       @retain_days : Int32 = DEFAULT_RETAIN_DAYS)
        end

        # 兼容只读布尔访问（既有配置对象 README：getter? 生成 enabled?）；
        # 同时暴露 enabled 便于状态投影/比较代码直接取值。
        def enabled : Bool
          @enabled
        end

        def errors : Array(String)
          list = [] of String
          unless MIN_MESSAGE_BYTES <= @max_message_bytes <= MAX_MESSAGE_BYTES
            list << "inbound_raw.max_message_bytes must be in " \
                    "#{MIN_MESSAGE_BYTES}..#{MAX_MESSAGE_BYTES} (got #{@max_message_bytes})"
          end
          unless MIN_RETAIN_DAYS <= @retain_days <= MAX_RETAIN_DAYS
            list << "inbound_raw.retain_days must be in " \
                    "#{MIN_RETAIN_DAYS}..#{MAX_RETAIN_DAYS} (got #{@retain_days})"
          end
          list
        end
      end

      module InboundRawConfigValidation
        extend self

        KEYS = ["enabled", "max_message_bytes", "retain_days"]

        # 原始 YAML 阶段校验（YAML::Serializable 默认忽略未知键且会丢字段路径）。
        def validate_raw(root : YAML::Any, errors : Array(String)) : Nil
          hash = root.as_h?
          return unless hash
          key = YAML::Any.new("inbound_raw")
          return unless hash.has_key?(key)
          node = hash[key]
          unless node.raw.is_a?(Hash)
            errors << "inbound_raw must be a mapping"
            return
          end
          node.as_h.each do |field_node, value_node|
            name = field_node.as_s? || field_node.to_s
            unless KEYS.includes?(name)
              errors << "inbound_raw.#{name} unknown key"
              next
            end
            validate_raw_field(name, value_node, errors)
          end
        end

        private def validate_raw_field(name : String, node : YAML::Any, errors : Array(String)) : Nil
          case name
          when "enabled"
            errors << "inbound_raw.enabled must be a boolean" unless node.raw.is_a?(Bool)
          when "max_message_bytes"
            validate_raw_int(node, "inbound_raw.max_message_bytes",
              InboundRawConfig::MIN_MESSAGE_BYTES, InboundRawConfig::MAX_MESSAGE_BYTES, errors)
          when "retain_days"
            validate_raw_int(node, "inbound_raw.retain_days",
              InboundRawConfig::MIN_RETAIN_DAYS, InboundRawConfig::MAX_RETAIN_DAYS, errors)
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
        def validate(config : InboundRawConfig, errors : Array(String)) : Nil
          errors.concat(config.errors)
        end
      end
    end
  end
end
