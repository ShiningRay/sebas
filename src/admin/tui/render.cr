require "./console_state"

# TUI 渲染层（M6.5-WP5 #268）：把 ConsoleState 折成一组定宽文本行（纯函数，便于 spec 断言），
# 再由 frame 包上 ANSI 光标定位序列写回终端。布局见提案 §6.1：
# 左栏会话列表（24 列，Tab 隐藏）+ 主区对话流 + 底部输入框（3 行）。
module Sebas
  module Admin
    module TUI
      module Render
        extend self

        LIST_WIDTH   = 24
        INPUT_HEIGHT =  3
        MIN_WIDTH    = 40

        # 生成一帧的行数组（不含 ANSI）；每行恰好 width 个显示列。
        def lines(state : ConsoleState, width : Int32, height : Int32) : Array(String)
          width = width.clamp(MIN_WIDTH, 400)
          height = height.clamp(8, 200)
          list_width = state.list_hidden? ? 0 : LIST_WIDTH
          main_width = width - list_width
          body_height = height - INPUT_HEIGHT - 2

          rows = Array(String).new
          rows << header(state, width)
          body = body_rows(state, list_width, main_width, body_height)
          rows.concat(body)
          rows.concat(input_rows(state, width))
          rows << status_row(state, width)
          rows = rows.map { |row| pad(truncate(row, width), width) }
          overlay_modal(rows, state, width)
        end

        # 带 ANSI 的整帧：清屏 + 光标归位 + 逐行定位，最后把光标放回输入行的 caret 处。
        def frame(state : ConsoleState, width : Int32, height : Int32) : String
          rendered = lines(state, width, height)
          row, column = cursor_position(state, width, height)
          String.build do |io|
            io << "\e[H\e[2J"
            rendered.each_with_index do |text, index|
              io << "\e[" << (index + 1) << ";1H" << text
            end
            io << "\e[" << row << ';' << column << 'H'
          end
        end

        # 输入行在整帧中的位置（1 基行列）：行 = 高度 - 2，列 = 提示符宽度 + caret 显示宽度
        # 审批弹层期间输入框禁用，光标收在左上角（不闪在只读提示上）。
        def cursor_position(state : ConsoleState, width : Int32, height : Int32) : Tuple(Int32, Int32)
          height = height.clamp(8, 200)
          width = width.clamp(MIN_WIDTH, 400)
          return {1, 1} if state.modal?
          return {1, 1} unless state.input_editable? # 只读没有光标，收在左上角
          row = height - 2
          # 可编辑时输入行前缀恒为 "> "（两列），只读分支前缀是「  只读：」且从不显示光标
          caret = state.caret.clamp(0, state.input.size)
          typing = state.input[0, caret]? || ""
          column = (2 + display_width(typing)).clamp(1, width)
          {row, column}
        end

        private def header(state : ConsoleState, width : Int32) : String
          key = state.selected_key || "(no session)"
          list_flag = state.list_hidden? ? "Tab 显示列表" : "Tab 隐藏列表"
          truncate(" Sebas TUI │ #{key} │ #{list_flag}", width)
        end

        private def body_rows(state : ConsoleState, list_width : Int32,
                              main_width : Int32, height : Int32) : Array(String)
          session_rows = session_column(state, list_width, height)
          transcript_rows = transcript_column(state, main_width, height)
          rows = Array(String).new
          height.times do |index|
            left = list_width > 0 ? (session_rows[index]? || "") : ""
            right = transcript_rows[index]? || ""
            rows << (list_width > 0 ? "#{left}│#{right}" : right)
          end
          rows
        end

        # 左栏三分区（M6.7-WP4 #413）：Active / Fork (running) / Archived。
        # 无条目的分区不占行；Archived 折叠时只显示计数（Ctrl-A 展开）。
        private def session_column(state : ConsoleState, list_width : Int32, height : Int32) : Array(String)
          return Array(String).new if list_width <= 0
          inner = list_width - 1
          rows = Array(String).new
          rows << truncate(" Sessions", inner)
          selected = state.selected
          SessionSection.each do |section|
            break if rows.size >= height
            count = state.section_count(section)
            next if count.zero?
            header = section.archived? && state.archived_collapsed? ? "#{section.title} (#{count} · Ctrl-A)" : "#{section.title} (#{count})"
            rows << truncate(" ─#{header}", inner)
            next if section.archived? && state.archived_collapsed?
            state.sessions.each do |entry|
              break if rows.size >= height
              next unless entry.section == section
              marker = entry.session_key == selected.try(&.session_key) ? "▸" : " "
              rows << truncate(" #{marker}#{entry.label}#{session_suffix(entry)}", inner)
            end
          end
          rows << truncate("  (no sessions)", inner) if state.sessions.empty?
          rows
        end

        # 条目后缀：分身标成员序号，dormant 标状态，其余留空
        private def session_suffix(entry : SessionEntry) : String
          return " · member #{entry.member}" if entry.section.fork? && entry.member
          return " (dormant)" if entry.status == "dormant"
          ""
        end

        private def transcript_column(state : ConsoleState, width : Int32, height : Int32) : Array(String)
          rows = Array(String).new
          entry = state.selected
          rows << truncate(" #{entry.try(&.session_key) || "-"}", width)
          banner_lines(state, entry, width).each { |line| rows << truncate(line, width) }
          body_height = [height - rows.size, 1].max
          wrapped = wrapped_transcript(state, width - 1)
          # 视口：scroll = 0 贴底；> 0 向上滚动
          max_offset = [wrapped.size - body_height, 0].max
          offset = (max_offset - state.scroll).clamp(0, max_offset)
          visible = wrapped[offset, body_height]? || [] of String
          visible.each { |line| rows << " #{line}" }
          while rows.size < height
            rows << ""
          end
          rows.first(height)
        end

        # 主区横幅（#413）：归档 / 分身 / 休眠三种只读与半只读状态必须一眼可辨，
        # 并且不编造服务端没有的字段（归档时刻与父会话键都可缺）。
        private def banner_lines(state : ConsoleState, entry : SessionEntry?, width : Int32) : Array(String)
          return [] of String if entry.nil?
          key = entry.session_key
          if entry.section.archived?
            return [
              " [ARCHIVED] 归档会话 · 只读",
              " 会话：#{key}",
              " 归档时刻：#{state.archived_observed(key)}",
              " 来源：#{state.archived_source(key)}",
            ]
          end
          if entry.section.fork?
            parts = ConsoleState.fork_parts(key)
            fork_id = entry.fork_id || parts.try(&.[0]) || "?"
            member = entry.member || parts.try(&.[1]) || "?"
            return [
              " [FORK] 运行中的分身 · 输入禁用",
              " fork_id：#{fork_id} · member：#{member}",
              " 父会话：服务端未向客户端暴露（Ctrl-P 回到上一次的非分身上游会话）",
            ]
          end
          if entry.status == "dormant"
            lines = [" [DORMANT] 休眠会话 · 仍可发送（发送会刷新 last_active_at）"]
            lines << " #{state.readonly_reason}" if state.readonly?
            return lines
          end
          reason = state.readonly_reason
          return [] of String if reason.nil?
          [" #{reason}"]
        end

        private def wrapped_transcript(state : ConsoleState, width : Int32) : Array(String)
          lines = Array(String).new
          state.entries.each do |entry|
            prefix = "[#{entry.role}] "
            wrap(prefix + entry.content, width).each_with_index do |chunk, index|
              lines << (index.zero? ? chunk : " " * prefix.size + chunk)
            end
          end
          lines << "（暂无对话历史）" if lines.empty?
          lines
        end

        private def input_rows(state : ConsoleState, width : Int32) : Array(String)
          rows = Array(String).new
          rows << "─" * width
          prompt = state.readonly? ? "  只读：" : "> "
          rows << truncate("#{prompt}#{state.input}", width)
          rows << truncate(hint_row(state), width)
          rows
        end

        # Ctrl-E 打开事件尾栏时把最近一条事件显示在提示行，否则显示键位提示
        private def hint_row(state : ConsoleState) : String
          if state.show_events?
            latest = state.events.last?
            return " 事件尾栏：暂无事件（Ctrl-E 收起）" if latest.nil?
            return " 事件尾栏：#{latest}（Ctrl-E 收起）"
          end
          if state.readonly?
            " 只读：↑↓ 选会话 · Ctrl-A 归档分区 · q 退出"
          else
            " Enter 发送 · Ctrl-C 清空 · q 退出 · ↑↓ 选会话 · PgUp/PgDn 翻页"
          end
        end

        private def status_row(state : ConsoleState, width : Int32) : String
          message = state.status_message
          message = "就绪" if message.empty?
          truncate(" #{message}", width)
        end

        # ---- 审批弹层（M6.5-WP6 #269）----

        # 模态期间把卡片叠在对话流之上（左栏可见时只压在对话流区域）；输入框同时被
        # ConsoleState#input_editable? 禁用。
        private def overlay_modal(rows : Array(String), state : ConsoleState, width : Int32) : Array(String)
          card = state.pending_approval
          return rows if card.nil?
          list_width = state.list_hidden? ? 0 : LIST_WIDTH
          area = width - list_width
          box_width = {((area - 6).clamp(32, 76)), area}.min
          inner = box_width - 4
          body = approval_rows(state, card)
          box_height = body.size + 2
          top = ((rows.size - box_height) // 2).clamp(1, {rows.size - 2, 1}.max)
          left = list_width + ((area - box_width) // 2).clamp(0, {area - box_width, 0}.max)
          overlay_text(rows, top, left, "┌" + "─" * (box_width - 2) + "┐", width)
          body.each_with_index do |text, offset|
            overlay_text(rows, top + 1 + offset, left,
              "│ " + pad(truncate(text, inner), inner) + " │", width)
          end
          overlay_text(rows, top + box_height - 1, left, "└" + "─" * (box_width - 2) + "┘", width)
          rows
        end

        private def approval_rows(state : ConsoleState, card : ApprovalCard) : Array(String)
          [
            "审批请求 #{state.approval_index + 1}/#{state.approvals.size}",
            "工具：#{card.tool}",
            "参数：#{card.args}",
            "时限：#{card.deadline}",
            "y 批准 · n 拒绝 · Esc 稍后 · ↑↓ 切换",
          ]
        end

        # 把 text 覆盖到指定行的显示列区间，两侧保留原背景
        private def overlay_text(rows : Array(String), index : Int32, left : Int32,
                                 text : String, width : Int32) : Nil
          return if index.negative? || index >= rows.size
          rows[index] = overlay_row(rows[index], left, display_width(text), text, width)
        end

        private def overlay_row(row : String, left : Int32, text_width : Int32,
                                text : String, width : Int32) : String
          right = left + text_width
          before = String.build do |io|
            used = 0
            row.each_char do |char|
              size = char_width(char)
              break if used + size > left
              io << char
              used += size
            end
          end
          after = String.build do |io|
            used = 0
            row.each_char do |char|
              used += char_width(char)
              io << char if used > right
            end
          end
          pad(truncate(before + text + after, width), width)
        end

        # ---- 文本宽度与折行（CJK 记 2 列，与仓库文档口径一致）----

        def display_width(text : String) : Int32
          width = 0
          text.each_char { |char| width += char_width(char) }
          width
        end

        # 双宽（CJK / 全角）码点区间，按 [低, 高] 列出（wcwidth 的常用子集）
        WIDE_RANGES = [
          {0x1100, 0x115F}, {0x2E80, 0xA4CF}, {0xAC00, 0xD7A3}, {0xF900, 0xFAFF},
          {0xFE30, 0xFE6F}, {0xFF00, 0xFF60}, {0xFFE0, 0xFFE6}, {0x20000, 0x3FFFD},
        ]

        def char_width(char : Char) : Int32
          code = char.ord
          WIDE_RANGES.any? { |(low, high)| code >= low && code <= high } ? 2 : 1
        end

        def truncate(text : String, width : Int32) : String
          return "" if width <= 0
          return text if display_width(text) <= width
          limit = width - 1 # 留一列给省略号
          builder = String.build do |io|
            used = 0
            text.each_char do |char|
              size = char_width(char)
              break if used + size > limit
              io << char
              used += size
            end
          end
          "#{builder}…"
        end

        def pad(text : String, width : Int32) : String
          missing = width - display_width(text)
          missing > 0 ? text + (" " * missing) : text
        end

        # 按显示宽度折行（String::Builder 单遍拼接，避免长对话流的平方开销）
        def wrap(text : String, width : Int32) : Array(String)
          return [text] if width <= 1
          rows = Array(String).new
          builder = String::Builder.new
          used = 0
          text.each_char do |char|
            size = char_width(char)
            if used + size > width
              rows << builder.to_s
              builder = String::Builder.new
              used = 0
            end
            builder << char
            used += size
          end
          rows << builder.to_s
          rows
        end
      end
    end
  end
end
