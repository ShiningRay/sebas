require "json"
require "./errors"

module Sebas
  module Mcp
    module Protocol
      # 受限 JSON Schema 校验器（Proposal §16-7）。
      #
      # 只实现 MCP 用到的子集；出现任何未列出的关键字（`$ref`、`oneOf`、`allOf`、
      # `not`、`if` 等）一律 fail-closed 拒收，不做「尽力而为」的部分校验——
      # 静默忽略等于把校验交给远端写法。
      module Schema
        SUPPORTED_KEYWORDS = %w[
          type properties required additionalProperties items enum
          minimum maximum minLength maxLength pattern
        ]
        KNOWN_TYPES = %w[object array string number integer boolean null]

        def self.validate(schema : JSON::Any, instance : JSON::Any) : Nil
          violations = [] of String
          walk(schema, instance, "$", violations)
          return if violations.empty?

          data = JSON.parse({"reason"     => "schema_violation",
                             "violations" => violations}.to_json)
          raise Protocol.error(ErrorCode::INVALID_PARAMS, "schema_violation",
            "参数不符合 inputSchema：#{violations.join("; ")}", data)
        end

        # 校验 schema 本身：未知关键字或未知类型都当错误，不等到实例校验时才发现。
        def self.check_schema(schema : JSON::Any) : Nil
          assert_supported(schema, "$")
        end

        def self.assert_supported(schema : JSON::Any, path : String = "$") : Nil
          table = schema.as_h?
          return unless table

          unknown = table.keys - SUPPORTED_KEYWORDS
          unless unknown.empty?
            raise Protocol.invalid_params(
              "#{path} 含不支持的 schema 关键字：#{unknown.join(",")}")
          end

          table["type"]?.try { |type| assert_type(type, path) }

          table["items"]?.try { |item| assert_supported(item, "#{path}.items") }

          additional = table["additionalProperties"]?
          if additional && !additional.raw.is_a?(Bool)
            assert_supported(additional, "#{path}.additionalProperties")
          end

          properties = table["properties"]?.try(&.as_h?)
          properties.try do |map|
            map.each { |name, sub| assert_supported(sub, "#{path}.properties.#{name}") }
          end
        end

        private def self.assert_type(type : JSON::Any, path : String) : Nil
          case raw = type.raw
          when String
            unless KNOWN_TYPES.includes?(raw)
              raise Protocol.invalid_params("#{path}.type 未知类型：#{raw}")
            end
          when Array
            raw.each do |entry|
              name = entry.as_s?
              unless name && KNOWN_TYPES.includes?(name)
                raise Protocol.invalid_params("#{path}.type 含未知类型")
              end
            end
          else
            raise Protocol.invalid_params("#{path}.type 必须是字符串或字符串数组")
          end
        end

        private def self.walk(schema : JSON::Any, instance : JSON::Any,
                              path : String, violations : Array(String)) : Nil
          table = schema.as_h?
          return unless table

          check_type(table, instance, path, violations)
          check_enum(table, instance, path, violations)
          check_number(table, instance, path, violations)
          check_string(table, instance, path, violations)
          check_object(table, instance, path, violations)
          check_array(table, instance, path, violations)
        end

        private def self.check_type(table : Hash(String, JSON::Any), instance : JSON::Any,
                                    path : String, violations : Array(String)) : Nil
          type = table["type"]?
          return unless type

          names = case raw = type.raw
                  when String then [raw]
                  when Array  then raw.compact_map(&.as_s?)
                  else             [] of String
                  end
          return if names.empty?

          actual = actual_type(instance)
          return if names.includes?(actual)
          return if actual == "integer" && names.includes?("number")

          violations << "#{path} 类型应为 #{names.join("|")}，实际 #{actual}"
        end

        private def self.check_enum(table : Hash(String, JSON::Any), instance : JSON::Any,
                                    path : String, violations : Array(String)) : Nil
          values = table["enum"]?.try(&.as_a?)
          return unless values
          return if values.any? { |value| value.raw == instance.raw }

          violations << "#{path} 不在 enum 允许值内"
        end

        private def self.check_number(table : Hash(String, JSON::Any), instance : JSON::Any,
                                      path : String, violations : Array(String)) : Nil
          number = instance.as_f?
          return unless number

          min = table["minimum"]?.try(&.as_f?)
          violations << "#{path} 小于 minimum #{min}" if min && number < min
          max = table["maximum"]?.try(&.as_f?)
          violations << "#{path} 大于 maximum #{max}" if max && number > max
        end

        private def self.check_string(table : Hash(String, JSON::Any), instance : JSON::Any,
                                      path : String, violations : Array(String)) : Nil
          text = instance.as_s?
          return unless text

          min = table["minLength"]?.try(&.as_i?)
          violations << "#{path} 长度小于 minLength #{min}" if min && text.size < min
          max = table["maxLength"]?.try(&.as_i?)
          violations << "#{path} 长度大于 maxLength #{max}" if max && text.size > max
          pattern = table["pattern"]?.try(&.as_s?)
          if pattern && !Regex.new(pattern).matches?(text)
            violations << "#{path} 不匹配 pattern #{pattern}"
          end
        end

        private def self.check_object(table : Hash(String, JSON::Any), instance : JSON::Any,
                                      path : String, violations : Array(String)) : Nil
          object = instance.as_h?
          return unless object

          required = table["required"]?.try(&.as_a?)
          required.try do |names|
            names.each do |name|
              key = name.as_s?
              next unless key
              violations << "#{path}.#{key} 是必填项" unless object.has_key?(key)
            end
          end

          properties = table["properties"]?.try(&.as_h?)
          additional = table["additionalProperties"]?

          object.each do |name, value|
            if properties && properties.has_key?(name)
              walk(properties[name], value, "#{path}.#{name}", violations)
            else
              check_additional(additional, name, value, path, violations)
            end
          end
        end

        private def self.check_additional(additional : JSON::Any?, name : String,
                                          value : JSON::Any, path : String,
                                          violations : Array(String)) : Nil
          return unless additional

          if additional.raw.is_a?(Bool)
            violations << "#{path}.#{name} 是未声明字段" unless additional.as_bool
          else
            walk(additional, value, "#{path}.#{name}", violations)
          end
        end

        private def self.check_array(table : Hash(String, JSON::Any), instance : JSON::Any,
                                     path : String, violations : Array(String)) : Nil
          array = instance.as_a?
          return unless array
          items = table["items"]?
          return unless items

          array.each_with_index do |entry, index|
            walk(items, entry, "#{path}[#{index}]", violations)
          end
        end

        private def self.actual_type(instance : JSON::Any) : String
          case instance.raw
          when Nil     then "null"
          when Bool    then "boolean"
          when Int64   then "integer"
          when Float64 then "number"
          when String  then "string"
          when Array   then "array"
          else              "object"
          end
        end
      end
    end
  end
end
