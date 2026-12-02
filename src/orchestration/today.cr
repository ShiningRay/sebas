require "../platform/store/store"
require "./calendar/privacy_view"

# Today 视图与 Projection/WorkSession 投影（M5.2-WP4，commitments-calendar-
# integration.md §3.4「Today 与计划—执行—复盘」）：
#
# Today 是**有限承诺场**，不是逾期堆积场——六段视图 + 容量缺口显式化（卡面
# 验收：容量不足时显示缺口与选项，不静默超载、不擅自延后硬期限）。
#
# 归属裁断（卡面）：本模块独占六段取数口径、排序、容量缺口计算与日终四操作
# 语义；M5.3-WP2（#74）只做 today.view/today.dayend 命令与渲染接线，不得再
# 实现一套取数或排序。
#
# 边界（卡面风险条款）：本卡交付纯函数投影计算与四操作语义（含延期历史读取，
# store 层 day_end_operation!/commitment_history），**不交付 UI**；Projection
# 不落外部日历（纯计算值）；计划与实际耗时分列（actual 首版为 nil——实际执行
# 记录接线归后续包，字段结构先冻结）；WorkSession 首版恒空集（用户 Pin 批准
# 后由管理面写入，本卡无 Pin 写路径），与 Projection 分别查询（接口分离）。
module Sebas
  module Orchestration
    module TodayView
      # Projection（临时预计时间）：计划窗口与实际耗时**分列**（§3.4「计划与
      # 实际耗时分开保存」——actual 首版 nil，接线归后续包）
      record Projection, commitment_id : String, planned_window : String,
        actual : String? = nil

      # 六段视图（§3.4 建议视图最小实现）：
      #   current   当前事项（active 执行中）
      #   next_fixed  下一固定承诺（due_at 最近的非 active 未完成项）
      #   tasks     今日任务（due_at 落今日的待办）
      #   projections 临时预计时间（不落外部日历）
      #   work_sessions 计划执行时间（WorkSession；与 Projection 分别查询，
      #                 首版恒空——Pin 批准写路径归管理面后续包）
      #   inbox     暂候收件箱（dormant/needs_clarification）
      #   risks     容量缺口与风险项（overdue/at_risk + 超容量缺口清单）
      record View, current : Array(::Sebas::Platform::Store::CommitmentRow),
        next_fixed : ::Sebas::Platform::Store::CommitmentRow?,
        tasks : Array(::Sebas::Platform::Store::CommitmentRow),
        projections : Array(Projection),
        work_sessions : Array(Projection),
        inbox : Array(::Sebas::Platform::Store::CommitmentRow),
        risks : Array(String)

      # 冻结口径的产品面标注（#77 条件②）：提醒走独立通道，未与用户消息共用
      # 批次与字节预算。文案常驻风险段首位，不随数据变化。
      ADMISSION_NOTICE = "提醒通道：未并入统一 admission（不与用户消息共用批次与字节预算；接线归 #4/#5）"

      # 六段取数（纯函数；行集与 now 由调用方注入，store 查询面见 commitments_due/
      # commitments_by_owner）。capacity 缺省 1（超出的今日任务计入风险段缺口
      # 清单，附四操作选项提示——不静默超载、不自动改期）；可选 external_failures
      # 注入外部日历/TODO 四失败态与撤权可见位（M6.3-WP2，#85）。
      def self.build(rows : Array(::Sebas::Platform::Store::CommitmentRow),
                     now : Time, capacity : Int32 = 1,
                     external_failures : ::Sebas::Orchestration::Calendar::FailureSummaryView? = nil) : View
        live = rows.reject { |row| {"completed", "cancelled"}.includes?(row.state) }
        current = live.select(&.state.==("active"))
        rest = live.reject(&.state.==("active"))
        day_start = now.at_beginning_of_day
        day_end = day_start + 1.day
        tasks = rest.select do |row|
          # Inbox 态（dormant/needs_clarification）不进今日任务候选：to_inbox
          # 保留 due_at，退回后不得继续占容量/出 Projection（CodeRabbit #363）
          !{"dormant", "needs_clarification"}.includes?(row.state) &&
            (due = row.due_at) && (day_start..day_end).covers?(::Time.parse_rfc3339(due))
        end
        task_ids = tasks.map(&.id)
        # 下一固定承诺：due_at 最近的非 active 且**不在今日任务段**的项
        # （今日任务已由 tasks 段承载，避免同项两段重复出现）
        next_fixed = rest.reject { |row| task_ids.includes?(row.id) }
          .select(&.due_at)
          # ameba:disable Performance/ChainedCallWithNoBang — 纯函数投影：sort_by! 会变异调用方传入的行集
          .sort_by { |row| ::Time.parse_rfc3339(row.due_at.to_s) }
          .first?
        inbox = live.select { |row| {"dormant", "needs_clarification"}.includes?(row.state) }
        overdue = live.select(&.state.==("overdue")).map(&.id)
        at_risk = live.select(&.state.==("at_risk")).map(&.id)
        risks = [] of String
        # 产品面显式标注（#77 冻结口径条件②）：M5.2-WP2 只交付接口冻结断言，
        # 提醒投递尚未并入统一 admission（生产路径无 inject_reminder/inject_work
        # 调用方，主循环接线归 #4/#5）。此处常驻一行，避免产品面被误读成
        # 「已与用户消息统一调度」——详见 design.md §15.1 第 14 条与
        # review/m5-gate.md 的「冻结口径三条件」节。
        risks << ADMISSION_NOTICE
        overdue.each { |id| risks << "逾期：#{id}（处理、改期、降低承诺或取消，不静默超载）" }
        at_risk.each { |id| risks << "风险：#{id} 按当前条件或容量可能无法按时完成" }
        if tasks.size > capacity
          overflow = tasks.sort_by(&.due_at.to_s)[capacity..]
          risks << "容量缺口：今日任务 #{tasks.size} 项超出容量 #{capacity}，" \
                   "超出项 #{overflow.map(&.id).join("、")}——选项：改期（reschedule）、" \
                   "缩范围（narrow）、退回 Inbox（to_inbox）；硬期限项不得擅自延后"
        end
        if failures = external_failures
          risks.concat(failures.risk_lines)
        end
        projections = tasks.map do |row|
          Projection.new(row.id, "due_at=#{row.due_at} prepare=#{row.prepare_window || "none"}")
        end
        View.new(current, next_fixed, tasks, projections, [] of Projection, inbox, risks)
      end
    end
  end
end
