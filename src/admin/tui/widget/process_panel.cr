require "./text"
require "./box"
require "../console_state"
require "../process_data"

# 进程分区的呈现（M8.5-WP5 #591）。
#
# 两个位置：
# - 左栏顶层（与 Agents 同级、跨 agent 全局）：折叠时只有一行计数，展开后
#   每行六项字段（来源图标/可执行名/归属/cwd/时长/状态）；
# - 主区详情：选中进程的七项明细与最近终态。
#
# 窄终端折叠优先级（Proposal #511 §Risks 7，契约要求写死）：总宽 < 80 列时
# 进程分区**只保留计数行**，展开态也不列行、不占主区；80–99 列最多列 3 行；
# ≥100 列最多列 6 行。主区详情不受窄终端限制——它是显式选择后的整屏信息。
module Sebas
  module Admin
    module TUI
      module Widget
        module ProcessPanel
          extend self

          NARROW_WIDTH = 80
          COMPACT_ROWS =  3
          WIDE_ROWS    =  6

          # 窄终端下进程分区保留的行数（0 = 只留计数行）
          def row_limit(total_width : Int32) : Int32
            return 0 if total_width < NARROW_WIDTH
            total_width < 100 ? COMPACT_ROWS : WIDE_ROWS
          end

          # 左栏分区：返回行数不超过 max_rows；折叠时恰好 1 行（计数）。
          def section(state : ConsoleState, sidebar : Int32, total_width : Int32,
                      max_rows : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if max_rows <= 0 || sidebar <= 0
            marker = state.processes_expanded? ? Glyph::EXPANDED : Glyph::COLLAPSED
            header = " #{marker} Processes (#{state.process_count})"
            lines = [Text.fit(header, sidebar)]
            return lines unless state.processes_expanded?
            limit = row_limit(total_width)
            return lines if limit <= 0 || max_rows <= 1
            now = Time.utc
            state.processes.first(limit).each do |entry|
              break if lines.size >= max_rows
              lines << row_line(entry, state, sidebar, now)
            end
            lines
          end

          # 单行六项字段；选中项用 `›` 前缀，与左栏其他分区的选中标一致。
          private def row_line(entry : ProcessData::Entry, state : ConsoleState,
                               width : Int32, now : Time) : Backdrop::Line
            cursor = entry.id == state.selected_process_id ? "›" : " "
            text = " #{cursor}#{entry.icon} #{entry.name} #{entry.owner_label} #{entry.cwd_label} #{entry.elapsed(now)} #{entry.status_label}"
            Text.fit(text, width)
          end

          # 主区详情：七项明细 + 最近终态（最多 5 条，不落库）
          def detail(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            entry = state.selected_process
            return Array(Backdrop::Line).new if entry.nil? || width <= 0 || height <= 0
            grid = Grid.new(width, height)
            rows = [
              " 进程 #{entry.id}",
              "  命令行：#{entry.command}",
              "  PID：#{entry.pid}",
              "  进程组 / Job：#{entry.pgid_or_job}",
              "  启动时间：#{entry.started_at.to_rfc3339}",
              "  已产生字节数（stdout+stderr）：#{entry.bytes_out}",
              "  超时预算：#{ProcessData::Duration.short_ms(entry.timeout_ms)}",
              "  状态：#{entry.status_label}",
              "  来源：#{entry.source} · 归属：#{entry.owner_label} · cwd：#{entry.cwd_label}",
            ]
            if state.process_confirm?
              rows << "  终止确认：y 确认 / n 取消（经 processes.terminate 审批链）"
            end
            rows.each_with_index do |text, index|
              break if index >= height
              tone = index.zero? ? Backdrop::Tone::Border : Backdrop::Tone::Muted
              grid.put(0, index, Text.truncate(text, width), tone)
            end
            append_finished(grid, state, rows.size, height)
            grid.rich_lines
          end

          private def append_finished(grid : Grid, state : ConsoleState, top : Int32,
                                      height : Int32) : Nil
            return if state.finished_processes.empty? || top >= height
            row = top + 1
            return if row >= height
            grid.put(0, row, Text.truncate("  最近终态：", grid.width), Backdrop::Tone::Border)
            row += 1
            state.finished_processes.reverse_each do |item|
              break if row >= height
              code = item.exit_code
              text = "   #{item.reason} exit=#{code.nil? ? "?" : code} #{ProcessData::Duration.short_ms(item.duration_ms)} #{item.command}"
              grid.put(0, row, Text.truncate(text, grid.width), Backdrop::Tone::Muted)
              row += 1
            end
          end
        end
      end
    end
  end
end
