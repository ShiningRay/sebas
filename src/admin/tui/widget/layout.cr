require "./text"

# 布局与尺寸规范（M7.8-WP2 #581）。
#
# 旧实现把左栏写死 24 列、`MIN_WIDTH` 写死 40 且没有任何依据。本卡把三者
# 拆开并写进口径：
#
# - `ABSOLUTE_MIN_WIDTH`：再小就放不下「主区一列 + 目录一列 + 分栏竖线」，
#   低于此值整帧只画一行可读提示，不做假装正常的残缺布局。
# - `SIDEBAR_MIN`：左栏在**最窄可用宽度**下必须仍能显示选中标与至少 8 个
#   标签列；`SIDEBAR_MAX` 上限避免宽屏上左栏喧宾夺主。
# - 左栏宽度随终端宽度按比例自适应（约 28%），夹在 [SIDEBAR_MIN, SIDEBAR_MAX]。
#
# 三 Tab + 指标栏 + 进程分区同屏的**最小可用宽度**见 `MIN_USABLE_WIDTH`：
# 左栏最窄 + 主区至少 `MAIN_MIN` 列（会话键 + 一列正文）。
module Sebas
  module Admin
    module TUI
      module Widget
        module Layout
          extend self

          INPUT_HEIGHT = 3
          # 最窄可用宽度：左栏 SIDEBAR_MIN + 分栏线 1 + 主区 MAIN_MIN
          SIDEBAR_MIN        =   18
          SIDEBAR_MAX        =   36
          SIDEBAR_RATIO      = 0.28
          MAIN_MIN           =   22
          MIN_USABLE_WIDTH   = SIDEBAR_MIN + 1 + MAIN_MIN
          ABSOLUTE_MIN_WIDTH =  40
          MIN_HEIGHT         =   8
          MAX_WIDTH          = 400
          MAX_HEIGHT         = 200
          # 帧首固定占两行（M7.3-WP2 #430）：标题行 + 三 Tab 栏
          HEADER_HEIGHT = 2

          # 夹取后的视口尺寸
          def viewport(width : Int32, height : Int32) : {Int32, Int32}
            {width.clamp(ABSOLUTE_MIN_WIDTH, MAX_WIDTH), height.clamp(MIN_HEIGHT, MAX_HEIGHT)}
          end

          # 是否窄到无法做分栏（此时只画提示行）
          def cramped?(width : Int32) : Bool
            width < MIN_USABLE_WIDTH
          end

          # 左栏占宽：隐藏时为 0；否则按比例自适应并夹在上下限内。
          # 窄终端优先保主区——左栏取 SIDEBAR_MIN，剩下的归主区。
          def sidebar_width(total : Int32, hidden : Bool) : Int32
            return 0 if hidden
            return SIDEBAR_MIN if total <= MIN_USABLE_WIDTH
            wanted = (total * SIDEBAR_RATIO).to_i
            room = total - 1 - MAIN_MIN
            wanted.clamp(SIDEBAR_MIN, SIDEBAR_MAX).clamp(0, room)
          end

          # 主区占宽（含与左栏之间的分栏线另一侧的整段）
          def main_width(total : Int32, sidebar : Int32) : Int32
            sidebar.zero? ? total : total - sidebar - 1
          end

          # 正文区高度（扣掉标题行+Tab 栏、输入框、状态行）
          def body_height(total : Int32) : Int32
            [total - INPUT_HEIGHT - 1 - HEADER_HEIGHT, 1].max
          end
        end
      end
    end
  end
end
