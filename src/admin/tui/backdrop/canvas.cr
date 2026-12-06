require "termisu"

# 宽度口径（M7.8-WP1 #580）：逐字素簇取 termisu 的 grapheme_width。
#
# 整串传入会被饱和成 2 列，所以任何宽度计算都必须一簇一簇来。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 行 → 单元格的公共写入口：按字素簇切分，宽度取 termisu 的
        # `UnicodeWidth.grapheme_width`（一次一个簇，绝不整串传入——整串会被
        # 饱和成 2 列）。这是卡片要求的宽度迁移唯一口径。
        module Canvas
          extend self

          # 逐字素回调 `(column, grapheme)`；宽 2 的簇占两列，后继列由调用方
          # 的渲染后端自行处理（`Buffer#set_cell` 会写 continuation cell）。
          def each_grapheme(row : String, &) : Nil
            column = 0
            row.each_grapheme do |grapheme|
              yield column, grapheme
              column += width_of(grapheme.to_s)
            end
          end

          # 单簇显示宽度。ambiguous 宽度按 termisu 的 `AMBIGUOUS_WIDTH = 1` 计，
          # 不做终端探测（写进 docs/design/proposals/tui-agent-view.md）。
          def width_of(grapheme : String) : Int32
            Termisu::UnicodeWidth.grapheme_width(grapheme).to_i
          end

          # 显示宽度：逐字素累加（旧实现是逐 Char + 手写 WIDE_RANGES，
          # 对 emoji 变体选择符、组合附加符、区域旗帜都会算错）。
          def display_width(text : String) : Int32
            width = 0
            text.each_grapheme { |grapheme| width += width_of(grapheme.to_s) }
            width
          end
        end
      end
    end
  end
end
