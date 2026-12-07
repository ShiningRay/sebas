require "./console_state"
require "./backdrop/screen"
require "./widget/composer"
require "./widget/text"

# TUI 渲染门面（M6.5-WP5 #268；M7.8-WP2 #581 拆成 widget 层之后只留门面）。
#
# 布局与描边在 `Widget::*` 里，本文件只负责：把 ConsoleState 交给合成器、
# 给出定宽文本行（供 spec 直接断言）与富行（带语义色），并保留既有的
# 宽度/折行工具函数作为唯一口径入口。
module Sebas
  module Admin
    module TUI
      module Render
        extend self

        INPUT_HEIGHT = Widget::Layout::INPUT_HEIGHT
        MIN_WIDTH    = Widget::Layout::ABSOLUTE_MIN_WIDTH
        MAX_WIDTH    = Widget::Layout::MAX_WIDTH
        MAX_HEIGHT   = Widget::Layout::MAX_HEIGHT
        # 左栏宽度自适应（#581），此处保留旧常量名指向新的自适应口径
        SIDEBAR_MIN = Widget::Layout::SIDEBAR_MIN
        SIDEBAR_MAX = Widget::Layout::SIDEBAR_MAX

        # 生成一帧的行数组（不含 ANSI）；每行恰好 width 个显示列。
        def lines(state : ConsoleState, width : Int32, height : Int32) : Array(String)
          rich(state, width, height).map(&.text)
        end

        # 富行：文本 + 语义色区间（供 Screen 决定是否上色）
        def rich(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
          Widget::Composer.compose(state, width, height)
        end

        # 帧几何（鼠标命中用）：{总宽, 总高, 左栏宽, 主区宽, 正文高}
        def geometry(width : Int32, height : Int32, list_hidden : Bool) : {Int32, Int32, Int32, Int32, Int32}
          Widget::Composer.geometry(width, height, list_hidden)
        end

        # 输入行在整帧中的位置（1 基行列）：行 = 高度 - 2，列 = 提示符宽度 + caret 显示宽度
        # 审批弹层期间输入框禁用，光标收在左上角（不闪在只读提示上）。
        def cursor_position(state : ConsoleState, width : Int32, height : Int32) : Tuple(Int32, Int32)
          total_width, total_height = Widget::Layout.viewport(width, height)
          return {1, 1} if state.modal?
          return {1, 1} if state.dayend_open?        # 日终模态期间输入框禁用
          return {1, 1} if state.wizard_open?        # New Agent 向导期间同理
          return {1, 1} unless state.input_editable? # 只读没有光标，收在左上角
          row = total_height - 2
          # 可编辑时输入行前缀恒为 "> "（两列），只读分支前缀是「  只读：」且从不显示光标
          caret = state.caret.clamp(0, state.input.size)
          typing = state.input[0, caret]? || ""
          column = (2 + display_width(typing)).clamp(1, total_width)
          {row, column}
        end

        # ---- 文本宽度与折行 ----
        #
        # 宽度口径唯一来源是 `Termisu::UnicodeWidth.grapheme_width`，且必须
        # **逐字素簇**调用：整串传入会被饱和成 2 列，emoji 变体选择符、组合
        # 附加符、区域旗帜都会算错（M7.8-WP1 #580）。

        def char_width(grapheme : String) : Int32
          Widget::Text.width_of(grapheme)
        end

        def display_width(text : String) : Int32
          Widget::Text.display_width(text)
        end

        def truncate(text : String, width : Int32) : String
          Widget::Text.truncate(text, width)
        end

        def pad(text : String, width : Int32) : String
          Widget::Text.pad(text, width)
        end

        def wrap(text : String, width : Int32) : Array(String)
          Widget::Text.wrap(text, width)
        end
      end
    end
  end
end
