require "json"

# 左栏 Agent 主数据（M7.3-WP2 #430）。
#
# 左栏从「Session 平铺」改成「Agent 列表」后，需要一份**独立于选中会话**的
# agent 事实：`agents.list` 给出配置里的全部 agent，`sessions.list` 的 entries
# 只用来算每个 agent 的聚合状态与最近活跃时间。渲染层只读这里的结果，
# 不自己从会话键反推 agent，也不编造 `agents.list` 没有的字段。
module Sebas
  module Admin
    module TUI
      # 左栏状态徽标，优先级 active > idle > dormant > empty（契约 §3.2）。
      #
      # - `active`：存在 `status=active` 且 `last_active_at` 在 5 分钟内；
      # - `idle`：有 active 会话但都早于 5 分钟；
      # - `dormant`：没有 active 会话，但有 dormant/archived 会话；
      # - `empty`：sessions 表里没有这个 agent 的记录（派生显示，不是会话状态）。
      enum AgentStatus
        Active
        Idle
        Dormant
        Empty

        def label : String
          case self
          in .active?  then "active"
          in .idle?    then "idle"
          in .dormant? then "dormant"
          in .empty?   then "empty"
          end
        end

        # 排序权重（升序：活跃的排前面）
        def rank : Int32
          case self
          in .active?  then 0
          in .idle?    then 1
          in .dormant? then 2
          in .empty?   then 3
          end
        end
      end

      # `sessions.list` 的一行里左栏要用的三列（#429 起 entries 带 agent_id）
      record AgentSessionRow, agent_id : String, status : String, last_active_at : String

      # 左栏条目：agent 身份 + 聚合状态 + 最近活跃时间（无会话时为空串）。
      # `model` 供 Agent Tab 顶部元数据区使用（#431）：`agents.list` 一直有这一列，
      # #430 只是左栏没用到；放在这里而不是再发一条查询——同一份回执不重复取。
      record AgentEntry, agent_id : String, display_name : String, category : String,
        tags : Array(String), status : AgentStatus, last_active_at : String,
        model : String = ""

      # 纯函数式聚合器：输入两条 IPC 的 payload，输出已排序的左栏条目。
      # 排序口径只在这里定义一次（契约 §3.2）。
      module AgentRoster
        extend self

        # 状态聚合阈值（契约 §3.2）：5 分钟内算 active
        ACTIVE_WINDOW = 5 * 60

        # `agents.list` 的 agents 数组 + 会话行 → 左栏条目
        def entries(agents : Array(JSON::Any), sessions : Array(AgentSessionRow),
                    now : ::Time = ::Time.utc) : Array(AgentEntry)
          grouped = {} of String => Array(AgentSessionRow)
          sessions.each do |row|
            grouped[row.agent_id] ||= [] of AgentSessionRow
            grouped[row.agent_id] << row
          end
          entries = agents.compact_map do |raw|
            agent_id = raw["id"]?.try(&.as_s?)
            next if agent_id.nil?
            rows = grouped[agent_id]?
            AgentEntry.new(agent_id, display_name(raw, agent_id), raw["category"]?.try(&.as_s?) || "",
              tags_of(raw), status_for(rows, now), latest_active(rows),
              model: raw["model"]?.try(&.as_s?) || "")
          end
          sort(entries)
        end

        # 排序：状态优先级 → 最近活跃倒序 → agent_id 升序（契约 §3.2）
        def sort(entries : Array(AgentEntry)) : Array(AgentEntry)
          entries.sort do |left, right|
            by_status = left.status.rank <=> right.status.rank
            if by_status.zero?
              by_time = compare_time(right.last_active_at, left.last_active_at)
              by_time.zero? ? left.agent_id <=> right.agent_id : by_time
            else
              by_status
            end
          end
        end

        # 四档聚合（契约 §3.2）。rows 为 nil/空 → empty。
        def status_for(rows : Array(AgentSessionRow)?, now : ::Time) : AgentStatus
          return AgentStatus::Empty if rows.nil? || rows.empty?
          active = rows.select { |row| row.status == "active" }
          return AgentStatus::Dormant if active.empty?
          return AgentStatus::Active if active.any? { |row| within_window?(row.last_active_at, now) }
          AgentStatus::Idle
        end

        # 5 分钟窗口：时间戳解析不出来按「不活跃」处理，不猜
        def within_window?(stamp : String, now : ::Time) : Bool
          time = parse_time(stamp)
          return false if time.nil?
          # 未来时间也不算活跃：时钟漂移时保守处理，不把陌生时间当新鲜
          (now - time).total_seconds.abs <= ACTIVE_WINDOW
        end

        def latest_active(rows : Array(AgentSessionRow)?) : String
          return "" if rows.nil?
          rows.map(&.last_active_at).reject(&.empty?).max? || ""
        end

        private def display_name(raw : JSON::Any, agent_id : String) : String
          name = raw["display_name"]?.try(&.as_s?)
          name.nil? || name.empty? ? agent_id : name
        end

        private def tags_of(raw : JSON::Any) : Array(String)
          raw["tags"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        end

        private def parse_time(stamp : String) : ::Time?
          return if stamp.empty?
          ::Time.parse_rfc3339(stamp)
        rescue ::Time::Format::Error
          nil
        end

        # 空串（无会话）永远排在最后
        private def compare_time(left : String, right : String) : Int32
          left_time = parse_time(left)
          right_time = parse_time(right)
          return 0 if left_time.nil? && right_time.nil?
          return 1 if left_time.nil?
          return -1 if right_time.nil?
          left_time <=> right_time
        end
      end
    end
  end
end
