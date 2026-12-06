require "termisu"
require "./key"
require "./line"
require "./io_renderer"

# 屏幕后端抽象（M7.8-WP1 #580）。
#
# 上层（`App`）只认三件事：问尺寸、画一组文本行 + 光标、取输入事件。
# 谁在底下扛终端由工厂决定：
#
# - `TerminalScreen`：真实 TTY，termisu 接管 raw / alt-screen / resize /
#   bracketed paste / mouse；
# - `HeadlessScreen`：注入 IO（spec 的 `IO::Memory`、`sebas tui | cat`、
#   systemd/cron 无终端），自写 `Renderer` 直接写字节，不碰 `/dev/tty`。
#
# 这正是 R1 的落点：`Terminfo.new` 在 POSIX 上 TERM 未设会抛 `Termisu::Error`，
# 所以**在构造 termisu 之前**先判断环境，不满足就走无头后端。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 尺寸变化事件（termisu 的 `Event::Resize` 归一化；无头后端由调用方按视口推）
        record ResizeEvent, columns : Int32, rows : Int32

        alias ScreenEvent = KeyEvent | ResizeEvent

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

        abstract class Screen
          abstract def size : {Int32, Int32}

          # 画一整屏：`rows` 是已按宽度对齐的**富行**（文本 + 语义色区间），
          # `cursor` 为 1 基行列（nil 隐藏光标）。是否上色由后端自己按
          # `Theme.colors?` 决定（非 TTY / TERM=dumb → 纯文本）。
          abstract def draw(rows : Array(Backdrop::Line), cursor : Tuple(Int32, Int32)?) : Nil

          # 阻塞取一个事件；返回 nil 表示流结束（stdin EOF）
          abstract def read_event : ScreenEvent?

          abstract def close : Nil

          # 是否接管了真实终端（决定退出时要不要还原 alt-screen）
          abstract def terminal? : Bool

          # 是否上色：默认跟随「真终端 且 TERM 不是 dumb」（#581）
          def colors? : Bool
            Theme.colors?(terminal?, ENV["TERM"]?)
          end

          # 打开/关闭语义色（非 TTY 与 TERM=dumb 下调用方会显式关闭）
          def colorize(colors : Bool) : Nil
          end
        end

        # 无头后端：`IO` 之上自建 `Buffer` + 自写渲染器。
        class HeadlessScreen < Screen
          DEFAULT_WIDTH  = 100
          DEFAULT_HEIGHT =  30
          MIN_WIDTH      =  40
          MIN_HEIGHT     =   8
          MAX_WIDTH      = 400
          MAX_HEIGHT     = 200

          @buffer : Termisu::Buffer
          @renderer : IORenderer
          @decoder = KeyDecoder.new
          @columns : Int32
          @rows : Int32

          def initialize(@stdin : IO, @stdout : IO, width : Int32? = nil, height : Int32? = nil)
            @columns = clamp_width(width || DEFAULT_WIDTH)
            @rows = clamp_height(height || DEFAULT_HEIGHT)
            @renderer = IORenderer.new(@stdout, @columns, @rows)
            @buffer = Termisu::Buffer.new(@columns, @rows)
          end

          def size : {Int32, Int32}
            {@columns, @rows}
          end

          def terminal? : Bool
            false
          end

          # R3：termisu 之外也可能拿到 0 尺寸，任何 0 宽/0 高都不许进渲染。
          def resize(columns : Int32, rows : Int32) : Nil
            width = clamp_width(columns)
            height = clamp_height(rows)
            return if width == @columns && height == @rows
            @columns = width
            @rows = height
            @renderer.resize(width, height)
            @buffer.resize(width, height)
            @buffer.invalidate
          end

          def draw(rows : Array(Backdrop::Line), cursor : Tuple(Int32, Int32)?) : Nil
            @buffer.clear
            rows.each_with_index do |row, index|
              break if index >= @rows
              Canvas.each_grapheme(row.text) do |column, grapheme|
                break if column >= @columns
                @buffer.set_cell(column, index, grapheme.to_s, fg: cell_color(row, column))
              end
            end
            @buffer.render_to(@renderer)
            if cursor
              @renderer.move_cursor((cursor[1] - 1).clamp(0, @columns - 1),
                (cursor[0] - 1).clamp(0, @rows - 1))
              @renderer.show_cursor
            else
              @renderer.hide_cursor
            end
            @renderer.flush
          end

          def read_event : ScreenEvent?
            # 先把上一次解码剩下的键发完，否则会阻塞在 read 上（一次 read 常
            # 同时带来多个字符/键）
            pending = @pending.shift?
            return pending unless pending.nil?
            buffer = Bytes.new(256)
            count = @stdin.read(buffer)
            if count.zero?
              events = @decoder.flush
              @pending = events unless events.empty?
            else
              @pending = @decoder.feed(buffer[0, count])
            end
            @pending.shift?
          end

          @pending = [] of KeyEvent

          @colors = false

          # 语义色 → termisu 颜色；后端自己决定上不上色（#581）
          def colorize(colors : Bool) : Nil
            @colors = colors
          end

          # 关色时给终端默认色——连 `\e[37m` 这样的 SGR 都不发，输出是纯文本
          private def cell_color(row : Backdrop::Line, column : Int32) : Termisu::Color
            return Termisu::Color.default unless @colors
            Palette.color(row.tone_at(column), true) || Termisu::Color.default
          end

          def close : Nil
            @renderer.close
          end

          private def clamp_width(value : Int32) : Int32
            value.clamp(MIN_WIDTH, MAX_WIDTH)
          end

          private def clamp_height(value : Int32) : Int32
            value.clamp(MIN_HEIGHT, MAX_HEIGHT)
          end
        end
      end
    end
  end
end
