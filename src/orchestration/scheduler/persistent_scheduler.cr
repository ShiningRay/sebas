require "../../platform/store/store"
require "../../platform/time_semantics"
require "../triggers/cron"
require "../../log"

# 持久调度器（M5.1-WP3）：唤醒不再依赖进程内 @cron_jobs 内存表（重启即丢）。
# 契约：time-semantics-storage.md §4/§5（稳定身份/按窗口生成）+ 卡面验收
# ①原子 claim 恰一胜 ②停机补跑按策略可指认 ③clock 注入不漏不重。
#
# 机制层边界（卡面风险条款）：本模块只做窗口展开 / 稳定身份 / 原子 claim /
# 补跑策略的机制；唤醒的语义消费（提醒纪律）归 M5.2-WP1 评估器。
#
# 展开模型（§4.2 按窗口生成，不把无限重复展开为无限行）：
#   下界 = max(schedule 最近一条 occurrence 的 due_at, created_at, starts_at,
#              now - CATCH_UP_HORIZON)；上界 = now + EXPANSION_AHEAD。
#   窗口重叠由 (schedule_id, slot) 唯一约束去重（INSERT OR IGNORE，§4.4 稳定
#   身份与生成窗口无关）。错过簇按策略成形：catch_up 全量重放；coalesce/skip
#   簇内保证恰一条代表行（高频表达式长停机不产生行风暴）。
#
# clock 注入：全部公开方法显式收 now : Time——生产传 Time.utc，spec 注入固定钟。
module Sebas
  module Orchestration
    module Scheduler
      Log = Sebas::Log.for("orchestration.scheduler")

      # 补跑回看上界：只展开窗口内到期的实例（30 天覆盖「停机数日重启」量级；
      # 更久的欠账按过期不再补跑）
      CATCH_UP_HORIZON = 30.days

      # 前瞻展开窗：给扫描循环留出提前量（分钟级 cron 粒度，2 分钟足够）
      EXPANSION_AHEAD = 2.minutes

      # worker 身份前缀：claim 租约的持有者标记（host:pid 口径循 runs 记录）
      def self.worker_id : String
        "scheduler:#{System.hostname}:#{Process.pid}"
      end

      # 有效实例稳定身份：slot = inst:<utc>——来源无关（once/cron/interval 展开与
      # 窗口重展开共用同一文法，§4.4）；缺口实例 slot = gap:<wall>@<tz>。
      def self.slot_inst(instant : Time) : String
        "inst:#{instant.to_rfc3339}"
      end

      def self.slot_gap(wall : String, tz : String) : String
        "gap:#{wall}@#{tz}"
      end

      # 展开一个 enabled schedule 的到期窗口并落行。返回本次新插入的行数
      # （0 = 全部命中既有行：重叠窗口/重启重展开）。
      def self.expand(store : ::Sebas::Platform::Store::Store, schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                      now : Time) : Int64
        return 0_i64 unless schedule.enabled
        case schedule.kind
        when "once"     then expand_once(store, schedule, now)
        when "cron"     then expand_cron(store, schedule, now)
        when "interval" then expand_interval(store, schedule, now)
        else                 0_i64 # event/poll：实例由 bus/轮询路径产生，无时间窗展开
        end
      end

      # 全量展开（扫描循环每轮调用；幂等，重叠窗口安全）
      def self.expand_all(store : ::Sebas::Platform::Store::Store, now : Time) : Nil
        store.wake_schedules(enabled_only: true).each do |schedule|
          expand(store, schedule, now)
        rescue ex : ::Sebas::Orchestration::Cron::CronError
          # 无效表达式只跳过该 schedule，不中断其余展开（aD5X 同口径）
          Log.error(exception: ex) { "schedule expand failed, skipped: #{schedule.id}" }
        end
      end

      # 认领并产出唤醒事件：按 due_at 序取一条到期 pending，按策略收口兄弟行，
      # 原子认领（恰一胜）；胜出后 yield(schedule, occurrence)——语义消费方决定
      # 触发什么。败者（claim 失败）继续下一行。返回本次实际产出的唤醒数。
      def self.fire_due(store : ::Sebas::Platform::Store::Store, now : Time,
                        worker : String = worker_id, ttl : Time::Span = 60.seconds, &) : Int32
        fired = 0
        store.due_occurrences(now.to_rfc3339).each do |occurrence|
          schedule = store.wake_schedule(occurrence.schedule_id)
          next if schedule.nil?
          fired += 1 if claim_and_yield(store, schedule, occurrence, now, worker, ttl) { |sched, occ| yield(sched, occ) }
        end
        fired
      end

      private def self.claim_and_yield(store : ::Sebas::Platform::Store::Store,
                                       schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                                       occurrence : ::Sebas::Platform::Store::OccurrenceRow,
                                       now : Time, worker : String, ttl : Time::Span, &) : Bool
        # keeper 认领与 coalesce 兄弟合并同事务、认领先行（#348 review）：
        # 非原子的「先合并后认领」在过期候选快照下会把新插入的到期行合并进
        # 一条认领失败的 keeper，唤醒凭空丢失。认领失败即整体回滚，兄弟不动。
        return false unless store.claim_and_merge(schedule.id, occurrence.id, worker, ttl, now,
                              schedule.catch_up_policy == "coalesce")
        yield(schedule, occurrence)
        true
      end

      # ---- once：spec = ISO8601 UTC 时刻；或 wall:<YYYY-MM-DDTHH:MM:SS> + tz 墙钟 ----

      private def self.expand_once(store : ::Sebas::Platform::Store::Store,
                                   schedule : ::Sebas::Platform::Store::WakeScheduleRow, now : Time) : Int64
        lower = expansion_lower(store, schedule, now)
        upper = now + EXPANSION_AHEAD
        inserted = 0_i64
        wall_spec = schedule.spec.starts_with?("wall:") ? schedule.spec[5..] : nil
        if wall_spec
          inserted += expand_wall_point(store, schedule, wall_spec, lower, upper, now)
        else
          instant = ::Time.parse_rfc3339(schedule.spec)
          inserted += insert_windowed(store, schedule, instant, lower, upper, now, finite_instance: true) ? 1 : 0
        end
        inserted.to_i64
      end

      # 墙钟 once：经 TimeSemantics §2 解析——缺口实例持久化 invalid 行
      # （slot=gap:<wall>@<tz> + original_wall/original_tz，不生成 UTC 时刻，
      # §4.5）；歧义取 UTC 较早者（primary）；有效实例按窗口落行。
      private def self.expand_wall_point(store : ::Sebas::Platform::Store::Store,
                                         schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                                         wall_spec : String, lower : Time, upper : Time, now : Time) : Int64
        tz_name = schedule.tz
        raise ::Sebas::Orchestration::Cron::CronError.new(
          "wall schedule #{schedule.id} 缺 tz（墙钟解释时区）") if tz_name.nil?
        location = ::Time::Location.load(tz_name)
        wall = parse_wall(wall_spec)
        resolution = ::Sebas::Platform::TimeSemantics.resolve_wall(wall, location)
        if resolution.gap?
          row = gap_row(schedule, wall_spec, tz_name, now)
          return store.insert_occurrence(row) ? 1_i64 : 0_i64
        end
        instant = resolution.primary || raise ::Sebas::Orchestration::Cron::CronError.new(
          "wall schedule #{schedule.id} 解析无主候选（#{wall_spec}@#{tz_name}）")
        insert_windowed(store, schedule, instant, lower, upper, now, finite_instance: true) ? 1_i64 : 0_i64
      end

      # ---- cron：spec = 5 字段表达式（UTC 语义，循 Cron.parse）；逐分钟匹配窗口 ----

      private def self.expand_cron(store : ::Sebas::Platform::Store::Store,
                                   schedule : ::Sebas::Platform::Store::WakeScheduleRow, now : Time) : Int64
        fields = ::Sebas::Orchestration::Cron.parse(schedule.spec)
        lower = expansion_lower(store, schedule, now)
        upper = now + EXPANSION_AHEAD
        # 逐分钟走窗（判定与 Cron.next_after 同一匹配）；走窗自 lower 所在分钟
        # 边界起步，行过滤下界同样取该边界——边界分钟本身是合法实例（分钟级
        # cron 的 due_at 恒为整分），否则首个匹配永远撞「instant < lower」被拒。
        window_lower = lower.at_beginning_of_minute
        missed = [] of Time
        futures = [] of Time
        through = processed_through(schedule)
        t = window_lower
        while t <= upper
          if ::Sebas::Orchestration::Cron.matches?(fields, t)
            # expanded_to 语义 =「≤ 此刻的实例已处置」：边界内实例完全跳过
            # （不进错过簇也不重落行），否则整簇降级为逐条唤醒
            unless through && t <= through
              (t <= now ? missed : futures) << t
            end
          end
          t += 1.minute
        end
        inserted = full_replay(schedule) ? insert_all(store, schedule, missed, window_lower, upper, now) : ensure_cluster_representative(store, schedule, missed, window_lower, upper, now)
        inserted + insert_all(store, schedule, futures, window_lower, upper, now) + advance_boundary(store, schedule, missed, futures, now)
      end

      # ---- interval：spec = 秒数；锚点 starts_at ?? created_at，算术取窗内点 ----

      private def self.expand_interval(store : ::Sebas::Platform::Store::Store,
                                       schedule : ::Sebas::Platform::Store::WakeScheduleRow, now : Time) : Int64
        interval = schedule.spec.to_i?
        raise ::Sebas::Orchestration::Cron::CronError.new(
          "interval schedule #{schedule.id} spec 不是秒数：#{schedule.spec}") if interval.nil? || interval <= 0
        span = interval.seconds
        anchor_raw = schedule.starts_at || schedule.created_at
        anchor = ::Time.parse_rfc3339(anchor_raw)
        lower = expansion_lower(store, schedule, now)
        upper = now + EXPANSION_AHEAD
        # 锚点相位算术取窗内网格点（不从 lower 平移——锚点相位稳定）
        missed = [] of Time
        futures = [] of Time
        through = processed_through(schedule)
        k = [((lower - anchor) / span).ceil.to_i, 0].max
        while (point = anchor + (span * k)) <= upper
          unless through && point <= through
            (point <= now ? missed : futures) << point
          end
          k += 1
        end
        inserted = full_replay(schedule) ? insert_all(store, schedule, missed, lower, upper, now) : ensure_cluster_representative(store, schedule, missed, lower, upper, now)
        inserted + insert_all(store, schedule, futures, lower, upper, now) + advance_boundary(store, schedule, missed, futures, now)
      end

      private def self.full_replay(schedule : ::Sebas::Platform::Store::WakeScheduleRow) : Bool
        schedule.catch_up_policy == "catch_up"
      end

      # 簇进度锚（expanded_to）：「≤ 此刻的错过实例已处置」；nil = 无进度
      private def self.processed_through(schedule : ::Sebas::Platform::Store::WakeScheduleRow) : Time?
        schedule.expanded_to.try { |raw| ::Time.parse_rfc3339(raw) }
      end

      # catch_up：错过实例逐条落行（逐点重放）
      private def self.insert_all(store : ::Sebas::Platform::Store::Store,
                                  schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                                  instants : Array(Time), lower : Time, upper : Time, now : Time) : Int64
        inserted = 0_i64
        instants.each do |instant|
          inserted += insert_windowed(store, schedule, instant, lower, upper, now) ? 1_i64 : 0_i64
        end
        inserted
      end

      # 错过簇处置（coalesce/skip）：簇内保证恰一条代表行——
      #   全局前置：该 schedule 已有到期 pending 代表行（coalesce 可唤醒代表）
      #   即不再补——代表行的 due_at 与簇尾解耦（expanded_to 承载簇进度），
      #   停机前遗留的未消费代表持续代表后续整段欠账。
      #   逐槽：skipped（skip 的跳过标记）即已处置；槽位被终态行（done 等
      #   不可复用槽位）占用的实例跳过，继续找下一条，直到落成新代表行或簇走完。
      # 高频表达式长停机不产生行风暴；expanded_to 随簇尾前移，旧簇不重访。
      private def self.ensure_cluster_representative(store : ::Sebas::Platform::Store::Store,
                                                     schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                                                     instants : Array(Time), lower : Time, upper : Time,
                                                     now : Time) : Int64
        return 0_i64 if full_replay(schedule)
        return 0_i64 unless store.due_occurrences_for_schedule(schedule.id, now.to_rfc3339).empty?
        instants.each do |instant|
          existing = store.occurrence?("#{schedule.id}:#{slot_inst(instant)}")
          next_insert = true
          if existing && existing.state == "skipped"
            return 0_i64 # 簇已有跳过标记
          elsif existing
            next_insert = false # 槽位被终态行占用：本实例不可复用，看下一条
          end
          if next_insert && insert_windowed(store, schedule, instant, lower, upper, now)
            return 1_i64
          end
        end
        0_i64
      end

      # 推进簇进度锚（#348 review）：错过簇处置完毕后把 expanded_to 推到簇尾
      # （最大错过实例时刻）。簇内未落行的部分（coalesce/skip 只留代表行）由
      # 该锚标记「已处置」，代表行被认领转终态不再导致整簇降级重放。
      private def self.advance_boundary(store : ::Sebas::Platform::Store::Store,
                                        schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                                        missed : Array(Time), futures : Array(Time), now : Time) : Int64
        boundary = (missed + futures).max?
        return 0_i64 if boundary.nil?
        store.set_wake_expanded_to(schedule.id, boundary.to_rfc3339)
        0_i64
      end

      # ---- 窗口判定与落行 ----

      # 窗口内 → 落 pending 行（到期与否按 now 判：已到期且 skip 策略 → skipped，
      # 其余策略 pending 由认领/合并面收口）；窗口外不生成。ends_at 生效上界裁剪。
      # once（finite_instance: true）不受上界裁剪——单点有限实例提前落行等到期，
      # 上界只约束无限重复的展开规模。
      private def self.insert_windowed(store : ::Sebas::Platform::Store::Store,
                                       schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                                       instant : Time, lower : Time, upper : Time, now : Time,
                                       finite_instance : Bool = false) : Bool
        return false if instant < lower
        return false if !finite_instance && instant > upper
        if ends = schedule.ends_at
          return false if instant > ::Time.parse_rfc3339(ends)
        end
        missed = instant <= now
        state = missed && schedule.catch_up_policy == "skip" ? "skipped" : "pending"
        slot = slot_inst(instant)
        row = ::Sebas::Platform::Store::OccurrenceRow.new(
          id: "#{schedule.id}:#{slot}", schedule_id: schedule.id, slot: slot,
          due_at: instant.to_rfc3339, state: state,
          original_wall: nil, original_tz: nil, source_wall: nil, source_tz: nil,
          resolves_slot: nil, claimed_by: nil, claim_expires_at: nil,
          generated_for: "#{lower.to_rfc3339}..#{upper.to_rfc3339}",
          created_at: now.to_rfc3339
        )
        store.insert_occurrence(row)
      end

      # 缺口实例行（§4.5）：invalid 态必带缺口恢复信息且无 due_at——待用户
      # 选择后重解析；id 带 gap slot（同缺口墙钟跨窗口重展开映射同一行）。
      private def self.gap_row(schedule : ::Sebas::Platform::Store::WakeScheduleRow,
                               wall_spec : String, tz_name : String, now : Time) : ::Sebas::Platform::Store::OccurrenceRow
        slot = slot_gap(wall_spec, tz_name)
        ::Sebas::Platform::Store::OccurrenceRow.new(
          id: "#{schedule.id}:#{slot}", schedule_id: schedule.id, slot: slot,
          due_at: nil, state: "invalid",
          original_wall: wall_spec, original_tz: tz_name, source_wall: nil, source_tz: nil,
          resolves_slot: nil, claimed_by: nil, claim_expires_at: nil,
          generated_for: "gap", created_at: now.to_rfc3339
        )
      end

      # 展开下界：回看上界（now - horizon）与诞生锚（created_at）、生效下界
      # （starts_at）、增量锚（最近一条 occurrence 的 due_at）、簇进度锚
      # （expanded_to）取最大者。created_at 参与是「新登记的 schedule 不生成
      # 诞生前的实例」；expanded_to 参与是 coalesce/skip 簇内代表行之外的实例
      # 不落行——进度必须独立于代表行的 due_at 持久化，否则代表行被认领转
      # 终态后整个簇会降级为逐条唤醒（#348 review）。
      private def self.expansion_lower(store : ::Sebas::Platform::Store::Store,
                                       schedule : ::Sebas::Platform::Store::WakeScheduleRow, now : Time) : Time
        anchor = now - CATCH_UP_HORIZON
        {schedule.created_at, schedule.starts_at, schedule.expanded_to}.each do |raw|
          next if raw.nil?
          bound = ::Time.parse_rfc3339(raw)
          anchor = bound if bound > anchor
        end
        if latest = store.latest_occurrence_due_at(schedule.id)
          latest_time = ::Time.parse_rfc3339(latest)
          anchor = latest_time if latest_time > anchor
        end
        anchor
      end

      private def self.parse_wall(spec : String) : ::Sebas::Platform::TimeSemantics::LocalWall
        # wall:<YYYY-MM-DDTHH:MM:SS>——无偏移墙钟（Floating 语义由 tz 列补齐）
        parts = spec.split("T")
        raise ::Sebas::Orchestration::Cron::CronError.new("wall spec 形如 YYYY-MM-DDTHH:MM:SS：#{spec}") if parts.size != 2
        date = parts[0].split("-")
        time = parts[1].split(":")
        raise ::Sebas::Orchestration::Cron::CronError.new("wall spec 字段不完整：#{spec}") if date.size != 3 || time.size != 3
        ::Sebas::Platform::TimeSemantics::LocalWall.new(
          date[0].to_i, date[1].to_i, date[2].to_i, time[0].to_i, time[1].to_i, time[2].to_i
        )
      end
    end
  end
end
