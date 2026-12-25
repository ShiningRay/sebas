# 入站 scrub 纵深防御（M12.3-WP3 #1040；契约
# email-inbound-normalization.md §5.5）：非法 UTF-8 以 U+FFFD 替换，合法内容
# 逐字节不变。
module Sebas
  module Platform
    module Bus
      module InboundSanitize
        def self.text(value : String) : String
          value.valid_encoding? ? value : value.scrub
        end

        def self.optional(value : String?) : String?
          value.try { |text| self.text(text) }
        end

        def self.sanitize_text(value : String) : String
          text(value)
        end
      end
    end
  end
end
