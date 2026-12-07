require "./layout"

# 正文区几何（M7.3-WP2 #430）：鼠标命中、输入光标、列表 widget 三处都读这里，
# 不再各自推算行号。帧首固定 `Layout::HEADER_HEIGHT` 行（标题 + 三 Tab 栏）。
module Sebas
  module Admin
    module TUI
      module Widget
        module ContentRect
          extend self

          # 左栏与主区的正文区左上角行号（0 基）
          def top : Int32
            Layout::HEADER_HEIGHT
          end

          # 点击/光标所在的帧内行号 → 正文区内行号（0 基）；不在正文区返回 nil
          def body_index(row : Int32, body_height : Int32) : Int32?
            index = row - top
            return if index.negative? || index >= body_height
            index
          end
        end
      end
    end
  end
end
