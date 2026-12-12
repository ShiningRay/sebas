require "uri"

# Agent 展示元数据 avatar（M9.1-WP3 #679，提案 web-agent-console.md §6）。
#
# 形态互斥、只判形状不判可达：加载期不做网络请求，也不碰文件系统。
# 分类与校验放在配置层单点，`Loader#validate_agents` 与 `agents.list` 共用
# 同一份判定，避免「校验放行、序列化又算成另一种 kind」。
module Sebas
  module Platform
    module Config
      module Avatar
        # emoji 码位区段：符号、表情、旗帜、肤色修饰与 ZWJ 组合。
        private RANGES = [
          0x2190..0x21FF,   # arrows
          0x2300..0x23FF,   # misc technical（⌚ ⏰）
          0x2600..0x27BF,   # misc symbols + dingbats（☀ ✅）
          0x2B00..0x2BFF,   # misc symbols and arrows（⭐ ⬛）
          0x1F000..0x1FAFF, # emoji 主区（😀 🦊 🚀）
          0x1F1E6..0x1F1FF, # regional indicators（国旗）
          0xFE0E..0xFE0F,   # variation selectors
          0x200D..0x200D,   # zero width joiner
          0x1F3FB..0x1F3FF, # skin tone modifiers
        ]

        # Crystal 的 `Char#control?` 把 ZWJ 也算控制字符，但 ZWJ 是合法 emoji
        # 组合符（👨‍👩‍👧‍👦），故控制字符判定显式放行 ZWJ。
        ZWJ = '\u{200D}'

        private def self.control_char?(char : Char) : Bool
          char.control? && char != ZWJ
        end

        # 允许的形态；`path` 本期不纳入（Q6 裁决）。
        enum Kind
          Emoji
          Url

          def to_wire : String
            case self
            in .emoji? then "emoji"
            in .url?   then "url"
            end
          end
        end

        # 嗅探：单字素簇 emoji → 绝对 http(s) URL → 其余非法。
        # 返回 nil 表示形态无法归类（调用方按非法处理）。
        def self.kind?(value : String) : Kind?
          return if value.empty?
          return if value.each_char.any? { |char| control_char?(char) }
          return Kind::Emoji if emoji_grapheme?(value)
          return Kind::Url if http_url?(value)
          nil
        end

        # 供 `Loader#validate_agents` 使用：合法返回 nil，非法返回错误原因。
        def self.error?(value : String) : String?
          if kind?(value)
            nil
          elsif value.empty?
            "must not be empty"
          elsif value.each_char.any? { |char| control_char?(char) }
            "must not contain control characters"
          elsif value.graphemes.size > 1 && !http_url?(value)
            "must be a single grapheme cluster (emoji) or an absolute http(s) URL"
          else
            "must be a single emoji grapheme cluster or an absolute http(s) URL (got '#{value}')"
          end
        end

        # 单字素簇且每个码位都落在 emoji 区段（含 ZWJ / 变体选择符 / 肤色修饰）。
        # 用标准库 `String#graphemes` 判定簇数，不引入宽度库（Q7：不校验显示宽度）。
        private def self.emoji_grapheme?(value : String) : Bool
          return false unless value.graphemes.size == 1
          value.each_char.all? do |char|
            codepoint = char.ord
            RANGES.any?(&.includes?(codepoint))
          end
        end

        private def self.http_url?(value : String) : Bool
          uri = URI.parse(value)
          scheme = uri.scheme
          return false unless scheme && %w[http https].includes?(scheme.downcase)
          host = uri.host
          !host.nil? && !host.empty?
        rescue URI::Error
          false
        end
      end
    end
  end
end
