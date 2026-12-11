require "json"
require "./client"
require "./console_state"
require "./backdrop/screen_factory"
require "./render"
require "./widget/approval_card"
require "./widget/agent_detail"
require "./widget/session_list"
require "../ipc/protocol"

# TUI 输入事件处理（M7.8-WP4 #583）：按键 / 括号粘贴 / SGR 鼠标统一入口。
# 从 `app.cr` 拆出以守住单文件 400 行口径；`App` 模块在这里重新打开，
# 与 `app.cr` 共享 `Frame`、常量和私有方法（Crystal 的模块重开是合并语义）。
module Sebas
  module Admin
    module TUI
      module App
        extend self

        # 输入事件统一入口：按键 / 粘贴 / 鼠标。返回 false 表示退出。
        private def apply_input(event : Backdrop::ScreenEvent, pump : Pump,
                                state : ConsoleState, screen : Backdrop::Screen,
                                viewport : Viewport) : Bool
          case event
          when Backdrop::PasteEvent
            # 多行粘贴整体进输入框，不逐行 Enter（否则每行都是一次发送）
            state.insert_text(sanitize_paste(event.text))
            true
          when Backdrop::MouseEvent
            apply_mouse(event, pump, state, screen, viewport)
          else
            apply_key(event.as(Backdrop::KeyEvent), pump, state)
          end
        end

        # 粘贴内容清洗：把 CRLF/CR 归一成 LF，丢掉其余控制字符；
        # 语义清洗（转义、限制长度）不在本层做。
        def sanitize_paste(text : String) : String
          # 先归一换行（CRLF / CR 都算一次），再丢掉其余控制字符：
          # 粘贴里夹带的 `\u0007`、`\u0000` 进了输入框只会让发送请求带上脏字节。
          normalized = text.gsub("\r\n", "\n").gsub('\r', "\n")
          String.build do |builder|
            normalized.each_char do |char|
              next if char.control? && char != '\n' && char != '\t'
              builder << char
            end
          end
        end

        # 鼠标：滚轮翻对话流；左键点审批卡按钮、点左栏会话。
        # 拖拽选区与自定义键位不在本期范围。
        private def apply_mouse(event : Backdrop::MouseEvent, pump : Pump, state : ConsoleState,
                                screen : Backdrop::Screen, viewport : Viewport) : Bool
          case event.button
          when Backdrop::MouseButton::WheelUp
            state.scroll_by(WHEEL_LINES)
            true
          when Backdrop::MouseButton::WheelDown
            state.scroll_by(-WHEEL_LINES)
            true
          when Backdrop::MouseButton::Left
            return true if event.motion
            click_at(event.column, event.row, pump, state, screen, viewport)
          else
            true
          end
        end

        private def click_at(column : Int32, row : Int32, pump : Pump, state : ConsoleState,
                             screen : Backdrop::Screen, viewport : Viewport) : Bool
          columns, rows = viewport.columns, viewport.rows
          total_width, _total_height, sidebar, main, body_height =
            Render.geometry(columns, rows, state.list_hidden?)
          if card = state.pending_approval
            rect = Widget::ApprovalDialog.rect(state, card, total_width, rows, sidebar, main)
            case Widget::ApprovalDialog.hit(state, card, rect, column, row)
            when :approve
              return true unless card.approve_allowed
              decide_approval(pump, state, true)
              return true
            when :deny
              decide_approval(pump, state, false)
              return true
            end
          end
          return click_detail(row, pump, state, body_height) if column > sidebar
          select_row(column, row, pump, state, sidebar, body_height)
        end

        # Agent Tab 主区点击（#431）：顶部区块里的会话行直接进对话流
        private def click_detail(row : Int32, pump : Pump, state : ConsoleState,
                                 body_height : Int32) : Bool
          return true unless state.tab.agent?
          index = Widget::ContentRect.body_index(row, body_height)
          return true if index.nil?
          detail_height = Widget::AgentDetail.height_for(state, body_height)
          return true if index >= detail_height
          slots = Widget::AgentDetail.build(state, 400, detail_height).last
          slot = slots.find { |each| each.row == index }
          return true if slot.nil?
          return true unless state.select(slot.session_key)
          load_history(pump, state)
          true
        end

        # 左栏命中：行号 → 会话（列表 widget 的 Slot 是唯一布局口径）
        private def select_row(column : Int32, row : Int32, pump : Pump, state : ConsoleState,
                               sidebar : Int32, body_height : Int32) : Bool
          return true if sidebar <= 0 || column >= sidebar
          index = Widget::ContentRect.body_index(row, body_height)
          return true if index.nil?
          # 左栏现在按 Tab 换内容（#430）：Agent Tab 是 Agent 列表，其余是会话列表
          if state.tab.agent?
            return select_agent(index, pump, state, sidebar, body_height)
          end
          slot = Widget::SessionList.slots(state, sidebar, body_height).find { |each| each.row == index }
          entry = slot.try(&.entry)
          return true if entry.nil?
          return true unless state.select(entry.session_key)
          load_history(pump, state)
          true
        end

        # Agent Tab 点击：选中 agent 后加载它当前会话的历史（不切 Tab）
        private def select_agent(index : Int32, pump : Pump, state : ConsoleState,
                                 sidebar : Int32, body_height : Int32) : Bool
          slot = Widget::AgentList.slots(state, sidebar, body_height).find { |each| each.row == index }
          agent = slot.try(&.agent)
          return true if agent.nil?
          return true unless state.select_agent(agent.agent_id)
          adopt_agent_session(state)
          load_history(pump, state)
          true
        end

        # 换 Agent 时把选中会话切到该 Agent 最近的一条（没有就保持原选中）。
        # 否则主区对话流会停在上一个 Agent 的会话上，右侧元数据与对话自相矛盾。
        private def adopt_agent_session(state : ConsoleState) : Bool
          agent = state.selected_agent
          return false if agent.nil?
          current = state.selected
          return false if current && ConsoleState.agent_of(current.session_key) == agent.agent_id
          target = state.selected_agent_sessions.first?
          return false if target.nil?
          state.select(target.session_key)
        end

        private def apply_key(event : Backdrop::KeyEvent, pump : Pump, state : ConsoleState) : Bool
          action = handle_key(event, state)
          return false if action == :quit

          apply_action(action, pump, state)
          true
        end

        private def apply_action(action : Symbol, pump : Pump, state : ConsoleState) : Nil
          case action
          when :submit, :switch_session, :save_agent, :submit_dayend
            apply_turn_action(action, pump, state)
          when :refresh_today, :refresh_commitments, :open_commitment, :apply_filter
            apply_view_action(action, pump, state)
          when :open_wizard, :submit_wizard, :approve, :deny
            apply_modal_action(action, pump, state)
          when :process_terminate
            terminate_process(pump, state)
          end
        end

        private def apply_turn_action(action : Symbol, pump : Pump, state : ConsoleState) : Nil
          case action
          when :submit
            submit(pump, state)
            reconcile(pump, state)
          when :switch_session
            load_history(pump, state)
          when :save_agent
            save_agent(pump, state)
          when :submit_dayend
            submit_dayend(pump, state)
          end
        end

        private def apply_view_action(action : Symbol, pump : Pump, state : ConsoleState) : Nil
          case action
          when :refresh_today
            refresh_today(pump, state, force: true)
          when :refresh_commitments
            refresh_commitments(pump, state, force: true)
          when :open_commitment
            open_commitment(pump, state)
          when :apply_filter
            state.apply_filter
          end
        end

        # 终止进程（M8.5-WP5 #591）：只发不等。服务端在审批链上阻塞等待决策，
        # 审批卡经 `event.approval.requested` 到达，主循环不能被请求超时冻住。
        private def terminate_process(pump : Pump, state : ConsoleState) : Nil
          id = state.take_process_terminate
          return if id.nil?
          pump.fire("processes.terminate", {"process_id" => JSON::Any.new(id)})
          state.status = "已请求终止 #{id}：等待审批（审批卡到达后 y 通过 / n 拒绝）"
        end

        private def apply_modal_action(action : Symbol, pump : Pump, state : ConsoleState) : Nil
          case action
          when :open_wizard
            open_agent_wizard(pump, state)
          when :submit_wizard
            submit_wizard(pump, state)
          when :approve
            return unless state.pending_approval.try(&.approve_allowed)
            decide_approval(pump, state, true)
          when :deny
            decide_approval(pump, state, false)
          end
        end
      end
    end
  end
end
