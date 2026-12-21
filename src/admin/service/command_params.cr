# 共用参数解析（M10.1-WP2 #1021）：handler 迁移（WP3/WP4）时各域复用，
# 避免每条命令手写同形状的 nil/类型/空串判定。只做形状解析，不做业务校验。
require "json"

module Sebas
  module Admin
    module Service
      # 门面统一参数形状（M10.1-WP2 #1021）：handler 签名与解析共用。
      alias Params = Hash(String, JSON::Any)

      module CommandParams
        # 取字符串参数；缺键/非字符串/空串返回 nil（strip 后判空）。
        def self.optional_string(params : Params, key : String) : String?
          value = params[key]?
          return unless value
          raw = value.as_s?
          return unless raw
          raw.strip.presence
        end

        # 取字符串数组参数；缺键返回 nil，元素含非字符串即 raise（形状错误
        # 由调用方转 invalid，不静默丢元素）。
        def self.string_array(params : Params, key : String) : Array(String)?
          value = params[key]?
          return unless value
          raw = value.as_a?
          return unless raw
          raw.map do |item|
            item.as_s? || raise Error.new("#{key} 数组元素必须是字符串")
          end
        end

        # 取布尔参数；缺键返回 nil，非布尔 raise。
        def self.optional_bool(params : Params, key : String) : Bool?
          value = params[key]?
          return unless value
          value.as_bool?
        end
      end
    end
  end
end
