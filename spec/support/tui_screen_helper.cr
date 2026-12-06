require "termisu/testing"

# TUI e2e 的屏幕还原助手（M7.8-WP1 #580）。
#
# 无头后端写的是**差分**字节流：只有变化的单元格才带 `\e[r;cH` 定位，
# 一段连续文本可能被光标移动打散。断言 must 基于「渲染后的屏幕」而不是
# 字节流拼接，所以这里把输出喂给 `Termisu::Testing::Screen`，再按行取回。
#
# 另外，瞬态状态（如「已批准 x」被随后的权威事件覆盖）在「当前屏」里留不住。
# `TuiScreenRecorder` 在每次 flush 时抓一帧屏面文本，既能断言当前屏，也能断言
# 「曾经出现过」。
module TuiScreenHelper
  extend self

  DEFAULT_COLUMNS = 100
  DEFAULT_ROWS    =  30

  # 把一段字节流回放到虚拟屏幕上，返回按行拼接的文本（保留右侧补白，
  # 断言 "> " 这类带尾空格的输入行提示才成立）
  def screen_text(bytes : String,
                  columns : Int32 = DEFAULT_COLUMNS,
                  rows : Int32 = DEFAULT_ROWS) : String
    screen = Termisu::Testing::Screen.new(columns, rows)
    screen.feed(bytes)
    String.build do |io|
      rows.times do |y|
        io << screen.row_text(y) << '\n'
      end
    end
  end
end

# 记录每次 flush 后的屏面文本；`to_s` 仍返回累计字节，兼容既有断言。
class TuiScreenRecorder < IO
  getter frames = [] of String

  def initialize(@columns : Int32 = TuiScreenHelper::DEFAULT_COLUMNS,
                 @rows : Int32 = TuiScreenHelper::DEFAULT_ROWS)
    @buffer = IO::Memory.new
  end

  def read(slice : Bytes) : Int32
    raise IO::Error.new("屏幕记录器不支持读取")
  end

  def write(slice : Bytes) : Nil
    @buffer.write(slice)
  end

  def flush : Nil
    @buffer.flush
    frames << TuiScreenHelper.screen_text(@buffer.to_s, @columns, @rows)
  end

  def to_s(io : IO) : Nil
    io << @buffer.to_s
  end

  def to_s : String
    @buffer.to_s
  end

  # 曾经出现过的屏面（瞬态状态断言用）
  def seen?(text : String) : Bool
    frames.any?(&.includes?(text))
  end

  # 当前屏面
  def current : String
    TuiScreenHelper.screen_text(@buffer.to_s, @columns, @rows)
  end
end
