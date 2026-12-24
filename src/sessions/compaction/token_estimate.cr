# frozen_string_literal: true

require "../../providers/providers"

# 会话压缩的 token 估算唯一实现（M11.6-WP1 #980，契约 compaction-token-trigger.md §4.1）。
#
# 口径（既有启发式，数值不变）：CJK 字符（ord ≥ 0x2E80）按 1 token，
# 其余字符按 4 字符 ≈ 1 token（向上取整）。旧入口 IdleSealer / LLMCompactor /
# RequestMetrics 的 estimate_tokens 只做委托，保留各自签名与返回类型。
module Sebas
  module Sessions
    module Compaction
      module TokenEstimate
        extend self
        CJK_START = 0x2E80

        def estimate(text : String) : Int64
          cjk = 0
          other = 0
          text.each_char do |char|
            if char.ord >= CJK_START
              cjk += 1
            else
              other += 1
            end
          end
          (cjk + (other + 3) // 4).to_i64
        end

        def estimate(texts : Array(String)) : Int64
          texts.sum { |text| estimate(text) }
        end

        def estimate_texts(texts : Array(String)) : Int64
          estimate(texts)
        end

        # 对消息列表（如 Providers::Message，带 content）求和；不依赖具体消息类。
        def estimate_messages(messages) : Int64
          messages.sum { |message| estimate(message.content) }
        end

        # 兼容按消息数组直接调用的写法；Array(String) 走上面的专用重载。
        def estimate(messages : Array(::Sebas::Providers::Message)) : Int64
          estimate_messages(messages)
        end
      end
    end
  end
end
