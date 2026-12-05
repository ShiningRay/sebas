# frozen_string_literal: true

# 时长串解析（M4x-TopicSeg-WP2 #540，契约 §7.1）：配置里的 idle_after 用
# 「正整数 + 单位」的短串（如 30m / 2h / 90s）。只接受 s/m/h 三种单位、单段
# 形式；未知单位或非法数字返回 nil（loader 校验与运行期消费方共用同一口径）。
module Sebas
  module Platform
    module Config
      module Duration
        def self.parse(text : String) : ::Time::Span?
          match = text.strip.match(/\A(\d+)([smh])\z/)
          return unless match
          value = match[1].to_i
          return unless value.positive?
          case match[2]
          when "s" then value.seconds
          when "m" then value.minutes
          else          value.hours
          end
        end
      end
    end
  end
end
