# Slack mrkdwn 转换（M8.1-WP5 #141）：把仓库内 Markdown 子集转成 Slack 方言。
#
# Slack 方言与 CommonMark 差异（官方 mrkdwn 文档）：
# - 粗体是单星 `*bold*`（Markdown 的 `**bold**`）；
# - 链接是 `<https://x|label>`（Markdown 的 `[label](https://x)`）；
# - 删除线是 `~strike~`（Markdown 的 `~~strike~~`）；
# - 有序/无序列表、行内代码与围栏代码块语义一致（Slack 支持 `<code>`/围栏）。
#
# 原则：只做「等价渲染」的确定性替换，不解析复杂 Markdown（表格/嵌套链接等
# 交给 LLM 输出侧约束）；围栏代码块内不做替换（避免破坏代码字面量）。
module Sebas
  module Channels
    module Slack
      module Markdown
        FENCE = "```"

        def self.to_mrkdwn(text : String) : String
          segments = text.split(FENCE)
          segments.each_with_index.map do |segment, index|
            index.odd? ? segment : convert_inline(segment)
          end.join(FENCE)
        end

        # 行内：链接 → 粗体 → 删除线（顺序：先链接，避免 label 内星号被二次处理）。
        private def self.convert_inline(text : String) : String
          converted = text.gsub(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/) do |_match|
            label = $1
            url = $2
            "<#{url}|#{label}>"
          end
          converted = converted.gsub(/\*\*([^*\n]+)\*\*/) { "*#{$1}*" }
          converted.gsub(/~~([^~\n]+)~~/) { "~#{$1}~" }
        end
      end
    end
  end
end
