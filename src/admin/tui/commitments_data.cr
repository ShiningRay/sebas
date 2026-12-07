require "json"

# Commitments Tab 的数据层（M7.3-WP5 #433，契约 tui-agent-view.md §3.6）。
#
# 数据只来自 #74 的读命令：`commitments.list`（列表）、`commitments.get`（详情
# 头部）、`checkpoints.list`、`deliveries.list`（详情里最近一次检查与投递）。
# 排序与过滤都在客户端做——服务端 `commitments.list` 只支持按单个 state 过滤，
# 而契约的过滤栏是六个**分组**（waiting 对应 waiting_condition），分组映射属于
# 界面语义，不该下沉到后端。
module Sebas
  module Admin
    module TUI
      # 列表项：状态徽标 + outcome 摘要 + due / next_check
      record CommitmentItem,
        id : String,
        outcome : String,
        state : String,
        owner : String,
        source : String,
        due_at : String?,
        next_wake_at : String?,
        paused : Bool,
        followup_policy : String?,
        completion_condition : String?,
        prepare_window : String?,
        plan_version : Int32,
        updated_at : String?

      # 详情里的最近一次检查（checkpoints.list 首条）
      record CheckpointItem,
        id : String,
        reason : String?,
        result : String?,
        next_action : String?,
        evaluated_at : String

      # 详情里的最近一次投递（deliveries.list 首条）
      record DeliveryItem,
        id : String,
        channel : String,
        state : String,
        trigger_reason : String?,
        sent_at : String?

      # 与 WorkSession 的关联（来自 today.view 的同名投影；M7 首版可能恒空）
      record WorkSessionLink,
        commitment_id : String,
        planned_window : String,
        actual : String?

      # 详情视图的完整数据（一次 Enter 抓齐，Esc 返回列表）
      record CommitmentDetail,
        item : CommitmentItem,
        checkpoints : Array(CheckpointItem),
        deliveries : Array(DeliveryItem),
        work_sessions : Array(WorkSessionLink)

      class CommitmentsData
        # 过滤栏六项（契约 §3.6）：显示名 → 匹配的 state
        # key 是过滤栏的键（也是命令行语义），label 是显示名，state 是匹配的
        # 后端状态——waiting 要匹配 waiting_condition，所以三者不能合并成一个。
        FILTERS = [
          {key: "all", label: "全部", state: "all"},
          {key: "active", label: "active", state: "active"},
          {key: "waiting", label: "waiting", state: "waiting_condition"},
          {key: "dormant", label: "dormant", state: "dormant"},
          {key: "at_risk", label: "at_risk", state: "at_risk"},
          {key: "overdue", label: "overdue", state: "overdue"},
        ]

        # 状态严重度排序：越靠前越需要人看。契约只说「排序符合设计」，
        # 这里取「逾期 > 风险 > 立即可做 > 进行中 > 待澄清 > 等条件 > 休眠」，
        # 同级再按 due/next_check 升序——今天能处理的永远在上面。
        STATE_ORDER = {
          "overdue"             => 0,
          "at_risk"             => 1,
          "ready"               => 2,
          "active"              => 3,
          "needs_clarification" => 4,
          "waiting_condition"   => 5,
          "dormant"             => 6,
        }

        getter items : Array(CommitmentItem)
        getter fetched_at : Time?

        def initialize(@items = [] of CommitmentItem, @fetched_at = nil.as(Time?))
        end

        # `commitments.list` 回执解析；payload 缺失（还没取到）给空集合
        def self.parse(payload : ::JSON::Any?, fetched_at : Time = Time.utc) : CommitmentsData
          return CommitmentsData.new(fetched_at: fetched_at) if payload.nil?
          items = payload["commitments"].as_a?.try(&.map { |row| item_from(row) }) || [] of CommitmentItem
          CommitmentsData.new(items.sort_by { |item| sort_key(item) }, fetched_at)
        end

        def self.item_from(row : ::JSON::Any) : CommitmentItem
          CommitmentItem.new(
            id: row["id"].as_s,
            outcome: row["outcome"].as_s,
            state: row["state"].as_s,
            owner: row["owner"]?.try(&.as_s?) || "user",
            source: row["source"]?.try(&.as_s?) || "",
            due_at: row["due_at"]?.try(&.as_s?),
            next_wake_at: row["next_wake_at"]?.try(&.as_s?),
            paused: row["paused"]?.try(&.as_bool?) || false,
            followup_policy: row["followup_policy"]?.try(&.as_s?),
            completion_condition: row["completion_condition"]?.try(&.as_s?),
            prepare_window: row["prepare_window"]?.try(&.as_s?),
            plan_version: row["plan_version"]?.try(&.as_i?) || 1,
            updated_at: row["updated_at"]?.try(&.as_s?),
          )
        end

        DIRECTIONLESS_ORDER = 7

        def self.sort_key(item : CommitmentItem) : Tuple(Int32, String, String)
          {STATE_ORDER[item.state]? || DIRECTIONLESS_ORDER, time_key(item), item.id}
        end

        # 排序用的时间串：due 优先，其次 next_check，都没有排最后
        def self.time_key(item : CommitmentItem) : String
          item.due_at || item.next_wake_at || "~"
        end

        def empty? : Bool
          @items.empty?
        end

        # 30 秒节流用：还没取到数据时永远算「过期」
        def fresh?(now : Time = Time.utc, interval : Time::Span = 30.seconds) : Bool
          fetched = @fetched_at
          return false if fetched.nil?
          now - fetched < interval
        end

        def self.checkpoint_from(row : ::JSON::Any) : CheckpointItem
          CheckpointItem.new(
            id: row["id"].as_s,
            reason: row["reason"]?.try(&.as_s?),
            result: row["result"]?.try(&.as_s?),
            next_action: row["next_action"]?.try(&.as_s?),
            evaluated_at: row["evaluated_at"]?.try(&.as_s?) || "",
          )
        end

        def self.delivery_from(row : ::JSON::Any) : DeliveryItem
          DeliveryItem.new(
            id: row["id"].as_s,
            channel: row["channel"]?.try(&.as_s?) || "",
            state: row["state"]?.try(&.as_s?) || "",
            trigger_reason: row["trigger_reason"]?.try(&.as_s?),
            sent_at: row["sent_at"]?.try(&.as_s?),
          )
        end

        # checkpoint 按时间倒序，详情只取最近几条
        def self.recent_checkpoints(rows : Array(::JSON::Any)) : Array(CheckpointItem)
          items = rows.map { |row| checkpoint_from(row) }
          items.sort_by!(&.evaluated_at).reverse!
        end

        def self.recent_deliveries(rows : Array(::JSON::Any)) : Array(DeliveryItem)
          items = rows.map { |row| delivery_from(row) }
          items.sort_by! { |item| item.sent_at || item.id }.reverse!
        end

        def age_text(now : Time = Time.utc) : String
          fetched = @fetched_at
          return "尚未取到" if fetched.nil?
          seconds = (now - fetched).total_seconds.to_i64
          return "刚刚" if seconds < 5
          return "#{seconds} 秒前" if seconds < 60
          "#{seconds // 60} 分钟前"
        end

        # 过滤栏第 index 项的键（←→ 循环）
        def self.filter_at(index : Int32) : String
          FILTERS[index % FILTERS.size][:key]
        end

        def self.filter_index(key : String) : Int32
          index = FILTERS.index { |entry| entry[:key] == key }
          index || 0
        end

        def self.filter_label(key : String) : String
          FILTERS.find { |entry| entry[:key] == key }.try(&.[:label]) || "全部"
        end

        # 过滤结果（分组映射：waiting → waiting_condition）
        def filtered(filter : String) : Array(CommitmentItem)
          return @items if filter == "all"
          state = FILTERS.find { |entry| entry[:key] == filter }.try(&.[:state])
          return @items if state.nil? || state == "all"
          @items.select { |item| item.state == state }
        end

        # 只显示某状态徽标（详情/列表共用）
        def self.badge(state : String) : String
          case state
          when "waiting_condition"   then "waiting"
          when "needs_clarification" then "clarify"
          else                            state
          end
        end

        # 时间列：due 优先，其次 next_check；都没有给「无时间」而不是空白
        def self.time_label(item : CommitmentItem, now : Time = Time.utc) : String
          if due = item.due_at
            return "due #{format_time(due, now)}"
          end
          if wake = item.next_wake_at
            return "next_check #{format_time(wake, now)}"
          end
          "无时间"
        end

        # RFC3339 → 今日/明日/昨日 HH:MM 或 MM-DD HH:MM；解析失败原样返回
        def self.format_time(text : String, now : Time = Time.utc) : String
          time = parse(text)
          return text if time.nil?
          days = (time.to_local - now.to_local).total_days.to_i
          clock = time.to_local.to_s("%H:%M")
          case days
          when  0 then "今日 #{clock}"
          when  1 then "明日 #{clock}"
          when -1 then "昨日 #{clock}"
          else         time.to_local.to_s("%m-%d %H:%M")
          end
        end

        def self.parse(text : String) : Time?
          Time.parse_rfc3339(text)
        rescue Time::Format::Error
          nil
        end

        # overdue 这类需要醒目提示的条目
        def self.urgent?(item : CommitmentItem) : Bool
          item.state.in?("overdue", "at_risk")
        end
      end
    end
  end
end
