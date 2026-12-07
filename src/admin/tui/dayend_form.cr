require "./today_data"

# 日终四操作的模态表单（M7.3-WP4 #432，契约 §3.5）。
#
# 纯状态：按键只改草稿，提交由 app 层发 `today.dayend`。三条硬口径：
# 1. 改期（R）必须由用户输入 RFC3339 时间，客户端先校验，原样传给服务端——
#    不引入「顺延 N 天」之类的自动规则；
# 2. overdue 承诺禁用 R（#72 T25：改期须新开承诺），禁用原因要能看见；
# 3. 墙钟截止（due_wall）不在 `today.view` 回执里，客户端无法预判——提交后由
#    服务端 fail-closed 拒绝，服务端原话留在表单错误行（见契约 §3.5 落地注）。
module Sebas
  module Admin
    module TUI
      # 四操作：键位、中文标签与 IPC 的 op 值
      enum DayEndOp
        Complete
        Reschedule
        Narrow
        ToInbox

        def self.from_char(char : Char) : DayEndOp?
          case char
          when 'c', 'C' then DayEndOp::Complete
          when 'r', 'R' then DayEndOp::Reschedule
          when 'n', 'N' then DayEndOp::Narrow
          when 't', 'T' then DayEndOp::ToInbox
          end
        end

        def key : Char
          case self
          in .complete?   then 'C'
          in .reschedule? then 'R'
          in .narrow?     then 'N'
          in .to_inbox?   then 'T'
          end
        end

        def label : String
          case self
          in .complete?   then "完成"
          in .reschedule? then "改期"
          in .narrow?     then "缩范围"
          in .to_inbox?   then "退 Inbox"
          end
        end

        # `today.dayend` 的 op 文法（后端只认这四个字符串）
        def wire : String
          case self
          in .complete?   then "complete"
          in .reschedule? then "reschedule"
          in .narrow?     then "narrow"
          in .to_inbox?   then "to_inbox"
          end
        end

        def requires_time? : Bool
          reschedule?
        end
      end

      # 表单焦点：操作行 → 计划时间 → 原因（↑↓ 循环）
      enum DayEndField
        Op
        PlannedAt
        Reason

        def self.at(index : Int32) : DayEndField
          values[index % values.size]
        end
      end

      class DayEndForm
        getter target : TodayItem
        getter op : DayEndOp = DayEndOp::Complete
        getter planned_at = ""
        getter reason = ""
        getter focus : DayEndField = DayEndField::Op
        getter error : String?

        def initialize(@target : TodayItem)
        end

        def self.for(target : TodayItem) : DayEndForm
          DayEndForm.new(target)
        end

        # overdue 禁用改期（T25 口径）；其余状态可改期。
        def reschedule_disabled? : Bool
          @target.state == "overdue"
        end

        def disabled_reason : String?
          return unless reschedule_disabled?
          "已逾期（overdue）：改期禁用（#72 T25——如需改期请新开承诺）"
        end

        # 选操作：按 R 且被禁用时只落错误行，不切到 reschedule——避免表单看起来
        # 停了但其实已经停在禁用项上。
        def choose(candidate : DayEndOp) : Nil
          if candidate.reschedule? && reschedule_disabled?
            @error = disabled_reason
            return
          end
          @op = candidate
          @error = nil
        end

        # 点选/键入四操作（c/r/n/t）
        def press(char : Char) : Nil
          candidate = DayEndOp.from_char(char)
          choose(candidate) if candidate
        end

        def move_focus(delta : Int32) : Nil
          @focus = DayEndField.at(@focus.value + delta)
        end

        def focus_field(field : DayEndField) : Nil
          @focus = field
        end

        # 草稿输入只落当前聚焦的文本字段；操作行不接字符。
        def insert(text : String) : Nil
          case @focus
          in .op?         then nil
          in .planned_at? then @planned_at += text
          in .reason?     then @reason += text
          end
        end

        def backspace : Nil
          case @focus
          in .op?         then nil
          in .planned_at? then @planned_at = drop_last(@planned_at)
          in .reason?     then @reason = drop_last(@reason)
          end
        end

        private def drop_last(text : String) : String
          text.empty? ? text : text[0, text.size - 1]
        end

        # 当前编辑的文本（渲染时插光标用）；操作行没有文本。
        def editing_text : String?
          case @focus
          in .op?         then nil
          in .planned_at? then @planned_at
          in .reason?     then @reason
          end
        end

        # 提交前校验：改期缺时间或缺格式都在客户端拒绝（服务端另有 409 兜底）。
        def validate : String?
          return disabled_reason if @op.reschedule? && reschedule_disabled?
          return if !@op.requires_time? && @planned_at.strip.empty?
          if @planned_at.strip.empty?
            return "改期须填写新计划时间（RFC3339，如 2026-12-08T10:00:00+08:00）"
          end
          begin
            Time.parse_rfc3339(@planned_at.strip)
          rescue Time::Format::Error
            return "新计划时间须为 RFC3339（如 2026-12-08T10:00:00+08:00）"
          end
          nil
        end

        def error=(message : String?) : Nil
          @error = message
        end

        # `today.dayend` 参数：C/N/T 不带时间，原因非空才带
        def params : Hash(String, ::JSON::Any)
          fields = {
            "id" => ::JSON::Any.new(@target.id),
            "op" => ::JSON::Any.new(@op.wire),
          } of String => ::JSON::Any
          fields["new_planned_at"] = ::JSON::Any.new(@planned_at.strip) if @op.requires_time?
          reason = @reason.strip
          fields["reason"] = ::JSON::Any.new(reason) unless reason.empty?
          fields
        end
      end
    end
  end
end
