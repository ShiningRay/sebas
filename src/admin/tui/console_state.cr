require "json"

# TUI 对话界面的状态模型（M6.5-WP5 #268）：
# 与终端解耦的纯逻辑——会话列表/选中项、对话流缓冲与游标对账、输入行编辑。
# 渲染（render.cr）与终端（terminal.cr）只读取这里的状态，spec 可直接断言。
module Sebas
  module Admin
    module TUI
      # 会话列表条目：`session_key` 是五段键（agent:account:channel:peer）。
      record SessionEntry, session_key : String, label : String, kind : String, status : String,
        last_active_at : String

      # 对话流条目：`cursor` 即 `transcripts.id`（#265 起由 sessions.read 返回）。
      record TranscriptEntry, cursor : Int64, role : String, content : String

      # 追加结果：用于区分「正常追加」「游标断档（需对账）」「忽略（重复/非当前会话）」。
      # 审批卡片（M6.5-WP6 #269）：与 `approvals.pending` 单项字段同形
      # （`args` 即 Request#args_summary，见 09-admin-protocol 事件载荷小节）。
      record ApprovalCard, id : String, tool : String, args : String, run_id : String,
        deadline : String

      enum AppendResult
        Applied
        Gap
        Ignored
      end

      class ConsoleState
        MAX_ENTRIES = 2000

        getter sessions = [] of SessionEntry
        getter selected_key : String?
        getter entries = [] of TranscriptEntry
        getter cursor : Int64 = 0_i64
        getter input = ""
        getter caret = 0
        getter status_message = ""
        getter events = [] of String
        getter? show_events = false
        # 视口向上滚动的行数（0 = 贴底跟随最新消息）
        getter scroll = 0
        # 左栏是否隐藏（Tab 切换）
        getter? list_hidden = false
        # 待决策审批卡片（按 deadline 升序）与当前焦点
        getter approvals = [] of ApprovalCard
        getter approval_index = 0
        # 被 Esc 推迟的卡片：`approvals.pending` 周期刷新时不要立刻把它又弹回来
        @approval_dismissed = Set(String).new

        def toggle_list : Nil
          @list_hidden = !@list_hidden
        end

        # 选中项索引（渲染高亮用）；未选中返回 nil
        def selected_index : Int32?
          key = @selected_key
          return if key.nil?
          index = @sessions.index { |entry| entry.session_key == key }
          index
        end

        def selected : SessionEntry?
          key = @selected_key
          return if key.nil?
          @sessions.find { |entry| entry.session_key == key }
        end

        # 会话列表按 last_active_at 倒序（服务端已排序，这里再排一次防止拼接来源顺序漂移；
        # 时间戳相同时按 session_key 升序兜底，保证渲染顺序稳定）。
        # 选中项按 session_key 保持，避免刷新时跳走。
        def sessions=(list : Array(SessionEntry)) : Nil
          sorted = list.sort do |left, right|
            by_time = right.last_active_at <=> left.last_active_at
            by_time.zero? ? left.session_key <=> right.session_key : by_time
          end
          @sessions = sorted
          if @selected_key.nil? || !@sessions.any? { |entry| entry.session_key == @selected_key }
            @selected_key = @sessions.first?.try(&.session_key)
          end
        end

        def select(key : String) : Bool
          return false unless @sessions.any? { |entry| entry.session_key == key }
          @selected_key = key
          true
        end

        def select_index(index : Int32) : Bool
          return false if index < 0 || index >= @sessions.size
          @selected_key = @sessions[index].session_key
          true
        end

        def move_selection(delta : Int32) : Nil
          return if @sessions.empty?
          current = selected_index || 0
          target = (current + delta).clamp(0, @sessions.size - 1)
          @selected_key = @sessions[target].session_key
        end

        # 只有 TUI 本地会话可写：`agent:<agent>:local:tui:<peer>`
        def readonly? : Bool
          entry = selected
          return true if entry.nil?
          !tui_session?(entry)
        end

        def tui_session?(entry : SessionEntry) : Bool
          parts = entry.session_key.split(":")
          parts.size == 5 && parts[2] == "local" && parts[3] == "tui"
        end

        # 选中会话的 peer 段（tui.input 的 peer 参数）
        def selected_peer : String?
          entry = selected
          return if entry.nil?
          entry.session_key.split(":").last? if tui_session?(entry)
        end

        # 载入历史（sessions.read 全量）：替换缓冲，游标取最大 id。
        def load_history(list : Array(TranscriptEntry)) : Nil
          @entries = list.sort_by(&.cursor).last(MAX_ENTRIES)
          @cursor = @entries.last?.try(&.cursor) || 0_i64
        end

        def clear_history : Nil
          @entries = [] of TranscriptEntry
          @cursor = 0_i64
        end

        # transcript.appended 增量：只接受当前会话；`transcripts.id` 是**全局**自增，
        # 因此同一会话相邻两条记录的 id 通常不连续——不能用 `id == cursor + 1` 判「连续」。
        # 规则：id <= cursor 视为重复（Ignored）；id 更大则追加，并顺带报告 Gap
        # （说明中间夹着别的会话的记录，可能有本会话的事件被丢弃，交由 after_cursor 对账兜底）。
        def apply_appended(session_key : String, payload : Hash(String, JSON::Any)) : AppendResult
          return AppendResult::Ignored if @selected_key.nil? || session_key != @selected_key
          id = payload["cursor"]?.try(&.as_i64?) || 0_i64
          return AppendResult::Ignored if id <= @cursor
          entry = TranscriptEntry.new(id, payload["role"]?.try(&.as_s?) || "agent",
            payload["content"]?.try(&.as_s?) || "")
          previous = @cursor
          @entries << entry
          @entries.shift if @entries.size > MAX_ENTRIES
          @cursor = id
          id == previous + 1 ? AppendResult::Applied : AppendResult::Gap
        end

        # 对账结果合并：按 cursor 去重后升序拼接（重拉到的历史可能包含已渲染部分）。
        def apply_reconcile(list : Array(TranscriptEntry)) : Int32
          known = @entries.map(&.cursor).to_set
          fresh = list.reject { |entry| known.includes?(entry.cursor) }
          return 0 if fresh.empty?
          @entries = (@entries + fresh).sort_by(&.cursor).last(MAX_ENTRIES)
          @cursor = @entries.last?.try(&.cursor) || @cursor
          fresh.size
        end

        # ---- 审批卡片（M6.5-WP6 #269）----

        # 用 `approvals.pending` 快照替换本地卡片集：被推迟的卡片在离开 pending 后
        # 解除推迟（下次真出现时照常弹出），已不在 pending 的卡片直接移除。
        def approvals=(list : Array(ApprovalCard)) : Nil
          sorted = list.sort_by { |card| {card.deadline, card.id} }
          @approval_dismissed &= sorted.map(&.id).to_set
          visible = sorted.reject { |card| @approval_dismissed.includes?(card.id) }
          @approvals = visible
          @approval_index = @approval_index.clamp(0, {visible.size - 1, 0}.max)
        end

        # `approval.requested` 事件：新增或按 id 覆盖（同一请求重复推送按幂等处理）。
        def approval_requested(payload : Hash(String, JSON::Any)) : Nil
          id = payload["id"]?.try(&.as_s?)
          return if id.nil?
          @approval_dismissed.delete(id)
          card = ApprovalCard.new(id, payload["tool"]?.try(&.as_s?) || "?",
            payload["args"]?.try(&.as_s?) || "",
            payload["run_id"]?.try(&.as_s?) || "",
            payload["deadline"]?.try(&.as_s?) || "")
          replacements = @approvals.reject { |existing| existing.id == id }
          @approvals = (replacements + [card]).sort_by { |each| {each.deadline, each.id} }
          @approval_index = @approval_index.clamp(0, {@approvals.size - 1, 0}.max)
        end

        # `approval.decided` 事件：无论通过还是拒绝，卡片都不该再等待决策。
        def approval_decided(id : String) : Nil
          @approvals = @approvals.reject { |card| card.id == id }
          @approval_index = @approval_index.clamp(0, {@approvals.size - 1, 0}.max)
        end

        # 模态卡片：审批未决定前输入框不可用（焦点竞争，提案 §6.1）
        def pending_approval : ApprovalCard?
          @approvals[@approval_index]?
        end

        def modal? : Bool
          !pending_approval.nil?
        end

        def select_approval(delta : Int32) : Nil
          return if @approvals.empty?
          @approval_index = (@approval_index + delta).clamp(0, @approvals.size - 1)
        end

        # Esc：推迟当前卡片（稍后决策），焦点顺延到下一张
        def dismiss_approval : Nil
          card = pending_approval
          return if card.nil?
          @approval_dismissed << card.id
          @approvals = @approvals.reject { |each| each.id == card.id }
          @approval_index = @approval_index.clamp(0, {@approvals.size - 1, 0}.max)
        end

        # ---- 输入行编辑 ----

        def insert_text(text : String) : Nil
          return unless input_editable?
          @input = @input[0, @caret] + text + @input[@caret, @input.size - @caret]
          @caret += text.size
        end

        def backspace : Nil
          return if @caret.zero?
          @input = @input[0, @caret - 1] + @input[@caret, @input.size - @caret]
          @caret -= 1
        end

        def delete_forward : Nil
          return if @caret >= @input.size
          @input = @input[0, @caret] + @input[@caret + 1, @input.size - @caret - 1]
        end

        def move_caret(delta : Int32) : Nil
          @caret = (@caret + delta).clamp(0, @input.size)
        end

        def caret_home : Nil
          @caret = 0
        end

        def caret_end : Nil
          @caret = @input.size
        end

        def clear_input : Nil
          @input = ""
          @caret = 0
        end

        # 提交当前行（Enter）：只读会话或有空行时不产生内容。
        def submit : String?
          return if @input.strip.empty?
          line = @input
          clear_input
          line
        end

        def input_editable? : Bool
          !readonly? && !modal?
        end

        def status=(message : String) : Nil
          @status_message = message
        end

        def push_event(line : String) : Nil
          @events << line
          @events.shift if @events.size > 200
        end

        def toggle_events : Nil
          @show_events = !@show_events
        end

        # 视口滚动：向上为增大偏移；越界由渲染层按可用行数收敛。
        def scroll_by(delta : Int32) : Nil
          @scroll = (@scroll + delta).clamp(0, 100_000)
        end

        def scroll_reset : Nil
          @scroll = 0
        end

        # 会话键 → 侧栏标签：`agent:<agent>:<account>:<channel>:<peer>` 显示为 `agent/渠道/peer`，
        # 渠道 tui 用本地账号名表示（提案 §6 的 `main/local/operator` 口径）。
        def self.label_for(session_key : String) : String
          parts = session_key.split(":")
          return session_key unless parts.size == 5
          channel = parts[3] == "tui" ? "local" : parts[3]
          "#{parts[1]}/#{channel}/#{parts[4]}"
        end
      end
    end
  end
end
