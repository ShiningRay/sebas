require "json"

# Today Tab 的数据面（M7.3-WP4 #432）：把 `today.view` 载荷解析成只读投影。
#
# 取数、排序与容量缺口计算归 #72 的 `TodayView.build`（today.cr），这里**不重算**
# 任何一段：界面只决定怎么画，六段的顺序与内容都以 IPC 回执为准。载荷缺字段
# （老网关、命令被拒）时退化成空视图，画「无进行中事项」而不是让整帧崩掉。
module Sebas
  module Admin
    module TUI
      # 一条承诺在 Today 里的展示字段——`today.view` 的 row_json 子集。
      # `due_wall` / `due_tz` 不在回执里（见契约 §3.5 落地注），故不猜墙钟。
      record TodayItem, id : String, outcome : String, state : String,
        due_at : String?, prepare_window : String?

      # Projection / WorkSession：计划窗口与实际耗时（actual 首版恒 nil）。
      record TodayProjection, commitment_id : String, planned_window : String, actual : String?

      class TodayData
        getter current : Array(TodayItem)
        getter next_fixed : TodayItem?
        getter tasks : Array(TodayItem)
        getter projections : Array(TodayProjection)
        getter work_sessions : Array(TodayProjection)
        getter inbox : Array(TodayItem)
        getter risks : Array(String)
        # 最近一次成功取到载荷的时刻（界面据此显示「最后更新于 X 秒前」）
        getter fetched_at : Time?

        def initialize(@current : Array(TodayItem) = [] of TodayItem,
                       @next_fixed : TodayItem? = nil,
                       @tasks : Array(TodayItem) = [] of TodayItem,
                       @projections : Array(TodayProjection) = [] of TodayProjection,
                       @work_sessions : Array(TodayProjection) = [] of TodayProjection,
                       @inbox : Array(TodayItem) = [] of TodayItem,
                       @risks : Array(String) = [] of String,
                       @fetched_at : Time? = nil)
        end

        # 解析 `today.view` 的 payload；任何形状不符都退化成空视图。
        def self.parse(payload : ::JSON::Any?, fetched_at : Time = Time.utc) : TodayData
          hash = payload.try(&.as_h?)
          return new(fetched_at: fetched_at) if hash.nil?
          new(
            current: items(hash["current"]?),
            next_fixed: item(hash["next_fixed"]?),
            tasks: items(hash["tasks"]?),
            projections: projections(hash["projections"]?),
            work_sessions: projections(hash["work_sessions"]?),
            inbox: items(hash["inbox"]?),
            risks: strings(hash["risks"]?),
            fetched_at: fetched_at
          )
        end

        private def self.items(node : ::JSON::Any?) : Array(TodayItem)
          list = node.try(&.as_a?) || return [] of TodayItem
          list.compact_map { |value| item(value) }
        end

        private def self.item(node : ::JSON::Any?) : TodayItem?
          hash = node.try(&.as_h?)
          return if hash.nil?
          id = hash["id"]?.try(&.as_s?)
          return if id.nil?
          TodayItem.new(id, hash["outcome"]?.try(&.as_s?) || id,
            hash["state"]?.try(&.as_s?) || "", hash["due_at"]?.try(&.as_s?),
            hash["prepare_window"]?.try(&.as_s?))
        end

        private def self.projections(node : ::JSON::Any?) : Array(TodayProjection)
          list = node.try(&.as_a?) || return [] of TodayProjection
          list.compact_map do |value|
            hash = value.as_h?
            next if hash.nil?
            id = hash["commitment_id"]?.try(&.as_s?)
            next if id.nil?
            TodayProjection.new(id, hash["planned_window"]?.try(&.as_s?) || "", hash["actual"]?.try(&.as_s?))
          end
        end

        private def self.strings(node : ::JSON::Any?) : Array(String)
          list = node.try(&.as_a?) || return [] of String
          list.compact_map(&.as_s?)
        end

        # 光标可落在的全部条目（渲染顺序与外层六段一致）：当前事项 → 下一固定
        # 承诺 → 今日任务 → Inbox。容量与风险段只有文字，不进选区。
        def selectable : Array(TodayItem)
          list = @current.dup
          fixed = @next_fixed
          list << fixed if fixed
          list.concat(@tasks)
          list.concat(@inbox)
          list
        end

        def empty? : Bool
          items = selectable
          items.empty? && @projections.empty? && @risks.empty?
        end

        # 「最后更新于 X」：没有取到过就如实说没取到。
        def age_text(now : Time = Time.utc) : String
          fetched = @fetched_at
          return "尚未取到" if fetched.nil?
          seconds = (now - fetched).total_seconds.to_i
          return "刚刚" if seconds <= 1
          return "#{seconds} 秒前" if seconds < 90
          "#{seconds // 60} 分钟前"
        end

        # 轮询节流：距上次成功取数不足 interval 就不重发（契约 §3.5 的 30 秒）。
        def fresh?(now : Time, interval : Time::Span) : Bool
          fetched = @fetched_at
          return false if fetched.nil?
          now - fetched < interval
        end

        # 空段文案（契约 §3.5：当前事项空显示固定文案，Inbox 空整段隐藏）
        NO_CURRENT = "无进行中事项"

        def self.due_label(due_at : String?, now : Time = Time.utc) : String
          return "未定档" if due_at.nil? || due_at.empty?
          time = begin
            Time.parse_rfc3339(due_at)
          rescue Time::Format::Error
            return due_at
          end
          days = (time.at_beginning_of_day - now.at_beginning_of_day).total_days.to_i
          relative = case days
                     when  0 then "今日"
                     when  1 then "明日"
                     when -1 then "昨日"
                     else         time.to_s("%m-%d")
                     end
          "#{relative} #{time.to_s("%H:%M")}"
        end
      end
    end
  end
end
