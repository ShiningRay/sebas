# frozen_string_literal: true

# 会话全文检索的文本规范化（M11.5-WP1 #971，契约 transcript-full-text-search.md §4.2）：
# `search` 虚表使用 FTS5 `unicode61`，连续 CJK 字符会被当成单个 token，中文词搜不到。
# 入库与查询共用同一套切分规则，但不改虚表 tokenizer：
#
# - `normalize_body`：每个 CJK 字符与其相邻字符之间插入一个空格，其余字符原样保留；
# - `to_match`：按同一规则切分后，原本相邻的 CJK 单字组成一个带引号短语，其余字母数字
#   串各自成一个带引号短语，短语之间为 AND；引号、`OR`、`*`、括号、冒号等 FTS5 语法
#   字符一律按字面/分隔处理，不透传。
#
# CJK 判定按 Unicode 区块（Han、假名、谚文音节），不复用 token 估算的 `ord >= 0x2E80`
# 粗估口径。规范化后没有任何短语的查询返回空串，调用方据此直接返回空结果、不查库。
module Sebas
  module Platform
    module Store
      module SearchText
        # Han 表意文字区块：基本区、扩展 A–I、兼容表意文字与补充区。
        HAN_RANGES = [
          0x3400..0x4DBF,
          0x4E00..0x9FFF,
          0xF900..0xFAFF,
          0x20000..0x2A6DF,
          0x2A700..0x2B73F,
          0x2B740..0x2B81F,
          0x2B820..0x2CEAF,
          0x2CEB0..0x2EBEF,
          0x2EBF0..0x2EE5F,
          0x2F800..0x2FA1F,
          0x30000..0x3134F,
          0x31350..0x323AF,
        ]
        # 假名区块：平假名、片假名、片假名语音扩展与半角片假名。
        KANA_RANGES = [
          0x3040..0x309F,
          0x30A0..0x30FF,
          0x31F0..0x31FF,
          0xFF66..0xFF9F,
        ]
        # 谚文音节（Hangul Syllables）。
        HANGUL_SYLLABLE_RANGES = [
          0xAC00..0xD7A3,
        ]

        # 单个字符是否属于 CJK（Han / 假名 / 谚文音节）。按 Unicode 区块判定，含扩展区。
        def self.cjk?(char : Char) : Bool
          cp = char.ord
          in_ranges?(cp, HAN_RANGES) || in_ranges?(cp, KANA_RANGES) || in_ranges?(cp, HANGUL_SYLLABLE_RANGES)
        end

        private def self.in_ranges?(cp : Int32, ranges : Array(Range(Int32, Int32))) : Bool
          ranges.any?(&.includes?(cp))
        end

        # 入库规范化：每个 CJK 字符与其相邻字符之间插入一个空格，其余字符原样保留。
        # 相邻字符中已有空白时不重复插空格（避免制造双空格），首尾不插。
        def self.normalize_body(text : String) : String
          chars = text.chars
          return "" if chars.empty?
          String.build(chars.size * 2) do |io|
            chars.each_with_index do |char, index|
              if index > 0
                prev = chars[index - 1]
                if (cjk?(prev) || cjk?(char)) && !prev.whitespace? && !char.whitespace?
                  io << ' '
                end
              end
              io << char
            end
          end
        end

        # 查询规范化：返回 FTS5 MATCH 串，全部为带引号短语、短语间 AND。
        # 相邻 CJK 单字合成一个短语（`北京开会` → `"北 京 开 会"`），其余字母数字串各自
        # 成一个短语（`OpenAI 发布会，几点` → `"OpenAI" "发 布 会" "几 点"`）；标点与
        # FTS5 语法字符只作分隔符。没有任何短语时返回空串。
        def self.to_match(query : String) : String
          phrases = [] of String
          cjk_run = [] of Char
          word_run = [] of Char

          flush_cjk = -> do
            unless cjk_run.empty?
              phrases << "\"#{cjk_run.join(" ")}\""
              cjk_run.clear
            end
          end
          flush_word = -> do
            unless word_run.empty?
              phrases << "\"#{word_run.join}\""
              word_run.clear
            end
          end

          query.each_char do |char|
            if cjk?(char)
              flush_word.call
              cjk_run << char
            elsif char.letter? || char.number?
              flush_cjk.call
              word_run << char
            else
              flush_cjk.call
              flush_word.call
            end
          end
          flush_cjk.call
          flush_word.call

          phrases.join(" ")
        end
      end
    end
  end
end
