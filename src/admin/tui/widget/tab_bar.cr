require "./text"

# Tab 栏 widget 位（M7.8-WP2 #581）。
#
# 本卡只给 M7.3 三 Tab（Agent / Today / Commitments）、M7.5 指标栏与
# `Processes` 折叠分区**留位**：结构在这里，业务内容由 #430–#433、
# #454、#511 填。默认不渲染任何 Tab（`items` 为空），因此现状帧不变。
module Sebas
  module Admin
    module TUI
      module Widget
        module TabBar
          extend self

          record Item, label : String, badge : String? = nil, active : Bool = false

          HEIGHT = 1

          # 预留的分区顺序（渲染时按此顺序排列，未实现的直接跳过）
          SECTIONS = %w[agent today commitments processes metrics]

          # 渲染一行 Tab 栏；`items` 为空时返回空数组（调用方不占行高）
          def render(items : Array(Item), width : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if items.empty? || width <= 0
            pieces = items.map do |item|
              label = item.badge.nil? ? item.label : "#{item.label}(#{item.badge})"
              item.active ? "▸#{label} " : " #{label} "
            end
            [Backdrop::Line.tone(Text.fit(pieces.join("│"), width).text, Backdrop::Tone::Muted)]
          end
        end
      end
    end
  end
end
