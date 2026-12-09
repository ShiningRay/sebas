require "./box"
require "./text"
require "../commitments_data"

# Commitments Tab（M7.3-WP5 #433，契约 tui-agent-view.md §3.6）。
#
# 一个模块两种形态：列表（含过滤栏）与详情。详情不走模态——它只是同一主区的
# 另一屏，`Esc` 返回即可，键盘焦点与输入框状态都不受影响。
module Sebas
  module Admin
    module TUI
      module Widget
        module CommitmentsView
          extend self

          # 详情视图里只展示最近几条：详情是「看清楚现在」，不是审计导出
          RECENT_LIMIT = 3

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if width <= 0 || height <= 0
            detail = state.commitment_detail
            return render_detail(state, detail, width, height) if detail
            render_list(state, width, height)
          end

          # ---- 列表屏 ----

          private def render_list(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            grid = Grid.new(width, height)
            data = state.commitments
            filter = state.filter_preview
            items = data.filtered(filter)
            row = put(grid, 0, header(state, filter, items.size, width), Backdrop::Tone::Border, width, height)
            row = put(grid, row, " 最后更新于 #{data.age_text} · Ctrl-R 刷新", Backdrop::Tone::Muted, width, height)
            if label = state.projection_annotation
              row = put(grid, row, Text.truncate(" ⚠ 投影写入：#{label}", width), Backdrop::Tone::Error, width, height)
            end
            row = put(grid, row, filter_line(state, filter, width), filter_editing(state) ? Backdrop::Tone::Selected : Backdrop::Tone::Muted, width, height)
            row = put(grid, row, " " + "─" * [width - 2, 0].max, Backdrop::Tone::Border, width, height)
            row = draw_items(state, grid, items, row, width, height)
            render_footer(state, grid, row, width, height) if height > row
            grid.rich_lines
          end

          private def header(state : ConsoleState, filter : String, count : Int32, width : Int32) : String
            data = state.commitments
            label = CommitmentsData.filter_label(filter)
            # 全量时括号里只有一个数；过滤时同时给命中数与总量（分母是全部承诺）
            inner = filter == "all" ? count.to_s : "#{count}/#{data.items.size}"
            Text.truncate(" Commitments · #{label}（#{inner}）", width)
          end

          # 过滤栏：六项固定顺序；编辑态用 ▸ 标当前项并给出操作提示
          private def filter_line(state : ConsoleState, filter : String, width : Int32) : String
            parts = CommitmentsData::FILTERS.map do |entry|
              entry[:key] == filter ? "▸[#{entry[:label]}]" : "[#{entry[:label]}]"
            end
            hint = filter_editing(state) ? "  ←→ 选择 · Enter 应用 · Esc 取消" : "  [/] 过滤"
            Text.truncate(" Filter: #{parts.join(" ")}#{hint}", width)
          end

          private def filter_editing(state : ConsoleState) : Bool
            state.filter_editing?
          end

          # 列表可见窗口：光标始终在窗口内（不靠滚动条，靠窗口起点）
          private def draw_items(state : ConsoleState, grid : Grid, items : Array(CommitmentItem),
                                 start : Int32, width : Int32, height : Int32) : Int32
            if items.empty?
              empty = if state.commitments.fetched_at.nil?
                        "尚未取到承诺数据（等待首次刷新）"
                      elsif state.commitment_filter == "all"
                        "暂无承诺"
                      else
                        "没有匹配的承诺（[/] 换过滤）"
                      end
              return put(grid, start, "  #{empty}", Backdrop::Tone::Muted, width, height)
            end
            visible = [height - start - 2, 0].max
            return start if visible <= 0
            cursor = state.commitments_cursor.clamp(0, items.size - 1)
            first = window_start(cursor, items.size, visible)
            row = start
            items.each_with_index do |item, index|
              next if index < first
              break if row >= height - 1
              selected = index == cursor
              grid.put(0, row, item_line(item, selected, width), tone_for(item, selected))
              row += 1
            end
            row
          end

          # 光标贴边时窗口才移动，避免列表随光标抖动
          def window_start(cursor : Int32, total : Int32, visible : Int32) : Int32
            return 0 if visible <= 0 || total <= visible
            start = cursor - (visible // 2)
            start.clamp(0, total - visible)
          end

          private def item_line(item : CommitmentItem, selected : Bool, width : Int32) : String
            marker = selected ? Glyph::SELECTED : "•"
            badge = CommitmentsData.badge(item.state)
            paused = item.paused ? " ⏸" : ""
            Text.truncate("  #{marker} [#{badge}] #{item.outcome}#{paused}  #{CommitmentsData.time_label(item)}", width)
          end

          private def tone_for(item : CommitmentItem, selected : Bool) : Backdrop::Tone
            return Backdrop::Tone::Selected if selected
            return Backdrop::Tone::Error if item.state == "overdue"
            return Backdrop::Tone::Accent if item.state == "at_risk"
            item.state.in?("dormant", "waiting_condition") ? Backdrop::Tone::Muted : Backdrop::Tone::Default
          end

          private def render_footer(state : ConsoleState, grid : Grid, row : Int32, width : Int32, height : Int32) : Nil
            hint = filter_editing(state) ? " [←→] 选择过滤 · [Enter] 应用 · [Esc] 取消" : " [Enter] 查看详情 · [/] 过滤 · [Ctrl-R] 刷新"
            put(grid, row, hint, Backdrop::Tone::Muted, width, height)
          end

          # ---- 详情屏 ----

          private def render_detail(state : ConsoleState, detail : CommitmentDetail,
                                    width : Int32, height : Int32) : Array(Backdrop::Line)
            grid = Grid.new(width, height)
            item = detail.item
            row = put(grid, 0, Text.truncate(" 承诺详情 · [#{CommitmentsData.badge(item.state)}] #{item.outcome}", width),
              tone_for(item, false), width, height)
            row = put(grid, row, "  #{item.id} · source #{item.source} · owner #{item.owner} · plan v#{item.plan_version}#{item.paused ? " · 已暂停" : ""}",
              Backdrop::Tone::Muted, width, height)
            row = put(grid, row, "  #{CommitmentsData.time_label(item)} · 准备窗口 #{item.prepare_window || "—"}",
              Backdrop::Tone::Default, width, height)
            row = put(grid, row, " " + "─" * [width - 2, 0].max, Backdrop::Tone::Border, width, height)
            row = field(grid, "跟进依据（followup_policy）", item.followup_policy || "—", row, width, height)
            row = field(grid, "完成条件", item.completion_condition || "—", row, width, height)
            row = checkpoint_block(grid, detail.checkpoints, row, width, height)
            row = delivery_block(grid, detail.deliveries, row, width, height)
            row = work_session_block(grid, detail.work_sessions, row, width, height)
            row = put(grid, row, " 关联 Session：未关联（#74 读命令未暴露 commitment↔session 链接，归后续包）",
              Backdrop::Tone::Muted, width, height)
            put(grid, row, " [Esc] 返回列表", Backdrop::Tone::Muted, width, height) if row < height
            grid.rich_lines
          end

          private def field(grid : Grid, label : String, value : String, row : Int32,
                            width : Int32, height : Int32) : Int32
            row = put(grid, row, " #{label}：", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            Text.wrap("   #{value}", width).each do |line|
              break if row >= height
              row = put(grid, row, line, Backdrop::Tone::Default, width, height)
            end
            row
          end

          private def checkpoint_block(grid : Grid, checkpoints : Array(CheckpointItem), row : Int32,
                                       width : Int32, height : Int32) : Int32
            row = put(grid, row, " 最近 Checkpoint：", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            if checkpoints.empty?
              return put(grid, row, "   无", Backdrop::Tone::Muted, width, height)
            end
            checkpoints.first(RECENT_LIMIT).each do |checkpoint|
              break if row >= height
              text = "   #{checkpoint.evaluated_at} · #{checkpoint.result || "—"}"
              text += " · #{checkpoint.reason}" if checkpoint.reason
              row = put(grid, row, Text.truncate(text, width), Backdrop::Tone::Default, width, height)
            end
            row
          end

          private def delivery_block(grid : Grid, deliveries : Array(DeliveryItem), row : Int32,
                                     width : Int32, height : Int32) : Int32
            row = put(grid, row, " 最近 Delivery：", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            if deliveries.empty?
              return put(grid, row, "   无", Backdrop::Tone::Muted, width, height)
            end
            deliveries.first(RECENT_LIMIT).each do |delivery|
              break if row >= height
              text = "   #{delivery.sent_at || "未送达"} · #{delivery.channel}/#{delivery.state}"
              text += " · #{delivery.trigger_reason}" if delivery.trigger_reason
              row = put(grid, row, Text.truncate(text, width), Backdrop::Tone::Default, width, height)
            end
            row
          end

          private def work_session_block(grid : Grid, sessions : Array(WorkSessionLink), row : Int32,
                                         width : Int32, height : Int32) : Int32
            row = put(grid, row, " 关联 WorkSession：", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            if sessions.empty?
              return put(grid, row, "   无（M7 首版 WorkSession 投影恒空）", Backdrop::Tone::Muted, width, height)
            end
            sessions.first(RECENT_LIMIT).each do |session|
              break if row >= height
              actual = session.actual ? " · 实际 #{session.actual}" : ""
              row = put(grid, row, Text.truncate("   #{session.planned_window}#{actual}", width),
                Backdrop::Tone::Default, width, height)
            end
            row
          end

          private def put(grid : Grid, row : Int32, text : String, tone : Backdrop::Tone,
                          width : Int32, height : Int32) : Int32
            return row if row.negative? || row >= height
            grid.put(0, row, Text.truncate(text, width), tone)
            row + 1
          end
        end
      end
    end
  end
end
