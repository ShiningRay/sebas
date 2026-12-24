# frozen_string_literal: true

module Sebas
  module Agents
    module Memory
      # USER.md 写入口的敏感内容过滤（M11.3-WP1 #956，契约 §4.6 / E16）：
      # 逐条（逐行）匹配凭证 / 证件与账号 / 联系方式形态；命中条目丢弃，
      # 回执只给被过滤条数与类别，不回显命中内容。
      module Sensitive
        enum Category
          Credential
          Identity
          Contact

          def key : String
            case self
            when Credential then "credential"
            when Identity   then "identity"
            else                 "contact"
            end
          end
        end

        record Result, content : String, removed : Int32, categories : Array(Category) do
          def clean? : Bool
            removed == 0
          end

          def category_keys : Array(String)
            categories.map(&.key)
          end
        end

        PRIVATE_KEY_BEGIN = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/i
        PRIVATE_KEY_END   = /-----END [A-Z0-9 ]*PRIVATE KEY-----/i

        # 凭证形态：api_key= / token: / Bearer 片段 / 私钥块。
        CREDENTIAL_PATTERNS = [
          /\bapi[_-]?key\s*[:=]/i,
          /\b(?:access|refresh|auth|api)?[_-]?token\s*[:=]/i,
          /\bBearer\b/i,
        ]

        # 证件与账号形态：18 位（含 X 校验位）与 15 位居民身份证、银行卡号。
        ID_CARD_PATTERN    = /(?<!\d)[1-9]\d{5}(?:18|19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)/
        ID_CARD_15_PATTERN = /(?<!\d)[1-9]\d{7}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}(?!\d)/
        BANK_CARD_PATTERNS = [
          /(?<!\d)\d{16,19}(?!\d)/,
          /(?<!\d)\d{4}(?:[ -]\d{4}){3}(?:[ -]?\d{1,3})?(?!\d)/,
        ]

        # 联系方式形态：中国大陆手机号（可带 +86 与空格 / 连字符分组）。
        PHONE_PATTERN = /(?<!\d)(?:\+?86[ -]?)?1[3-9]\d(?:[ -]?\d{4}){2}(?!\d)/

        def self.private_key_begin?(line : String) : Bool
          line.matches?(PRIVATE_KEY_BEGIN)
        end

        def self.classify(line : String) : Category?
          return Category::Credential if private_key_begin?(line)
          CREDENTIAL_PATTERNS.each do |pattern|
            return Category::Credential if line.matches?(pattern)
          end
          return Category::Identity if line.matches?(ID_CARD_PATTERN) ||
                                       line.matches?(ID_CARD_15_PATTERN) ||
                                       BANK_CARD_PATTERNS.any? { |pattern| line.matches?(pattern) }
          return Category::Contact if line.matches?(PHONE_PATTERN)
          nil
        end

        # 过滤正文：命中行丢弃（私钥块整块丢弃），保留其余行与换行结构。
        def self.filter(content : String) : Result
          return Result.new("", 0, [] of Category) if content.empty?

          categories = [] of Category
          kept = [] of String
          removed = 0
          in_private_key = false

          content.each_line do |raw_line|
            line = raw_line.chomp
            if in_private_key
              removed += 1
              add_category(categories, Category::Credential)
              in_private_key = false if line.matches?(PRIVATE_KEY_END)
              next
            end
            if private_key_begin?(line)
              removed += 1
              add_category(categories, Category::Credential)
              in_private_key = !line.matches?(PRIVATE_KEY_END)
              next
            end
            if category = classify(line)
              removed += 1
              add_category(categories, category)
            else
              kept << line
            end
          end

          filtered = kept.join("\n")
          filtered += "\n" if !kept.empty? && content.ends_with?("\n")
          Result.new(filtered, removed, categories)
        end

        private def self.add_category(categories : Array(Category), category : Category) : Nil
          categories << category unless categories.includes?(category)
        end
      end
    end
  end
end
