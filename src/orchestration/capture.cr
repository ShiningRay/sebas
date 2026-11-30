require "json"
require "./capture_grammar"

# 一句话捕获解析器（M5.3-WP1，commitments-calendar-integration.md §3.1 最小捕获）。
#
# 用户一句话表达远期意图，解析出 Outcome/Source/跟进依据三件套，按语义文档
# 创建入口（commitments-calendar-semantics.md §3.2）定初始态：
#
#   远期日期提醒（明年三月提醒我准备搬家）              → dormant（T01）
#   会前准备且事件时间未知（会议前两周帮我检查材料）    → needs_clarification（T02）
#   等回复转跟进（等对方回复后提醒我；三天没回复再跟进）→ waiting_condition（T03）
#   周期检查至成功（每周五检查…，成功就停止）           → dormant + 周期 followup（T01）
#   立即可行动（现在提醒我…）                           → ready（T04）
#
# 纪律（§3.1 + 语义 §2.1）：
# - outcome 始终必填：解析不出行动子句即捕获失败（Rejected），不入库——
#   澄清态只针对跟进依据缺失；
# - 歧义仅在影响执行（事件时间缺失、DST 时刻不存在）、缺可观察条件或无法
#   定时区时澄清；needs_clarification 必带 missing_fields 与 clarify_by
#   （与 commitments 表 DB CHECK 同源）；
# - 补全走 capture_clarification.cr 的 complete_clarification（T07）：
#   字段经 update_commitment、状态经 transition_commitment!，不新建承诺。
#
# 首版为确定性文法（不接 LLM，见 capture_grammar.cr）：只识别枚举的话术族；
# 文法外话术按跟进依据缺失进澄清态或捕获失败，不猜。时间解析复用
# TimeSemantics——DST 缺口拒绝转澄清（不平移）、秋季歧义取 UTC 较早者并标
# ambiguous_local_time。
#
# 首版字符串约定（spec 逐条锁定）：
# - 「提醒我X」「帮我X」→ outcome = X（如 准备搬家 / 检查材料）；
# - 「等W回复」→ outcome = 跟进W回复，followup_policy = {"kind":"wait",
#   "condition":"W已回复","poll_days":N}（N 缺省 3，卡面轮询兜底口径）；
# - 「每周W检查X，成功就停止」→ outcome = X 去「是否」，
#   completion_condition = X已达成，followup_policy = {"kind":"weekly",
#   "weekday":N}（周一=1…周日=7）；
# - 无时刻表达的关注时间锚定当地 09:00（DEFAULT_ANCHOR_HOUR）；
# - 话术不含任何期限时 clarify_by = 捕获时刻 + 7 天（DEFAULT_CLARIFY_DAYS）。
#
# v1 不写 due_wall/due_tz 列（提醒日期是关注时间而非硬截止，避免 T28 逾期
# 语义误挂）；时区只用于换算 next_wake_at，时区缺失以 missing_fields
# "timezone" 进澄清态。
module Sebas
  module Orchestration
    module CommitmentCapture
      # 无时刻表达的关注时间锚：当地 09:00（首版约定）
      DEFAULT_ANCHOR_HOUR = 9
      # clarify_by 缺省窗口：话术不含任何期限时，捕获后 7 天内须澄清（首版约定）
      DEFAULT_CLARIFY_DAYS = 7
      # 等回复话术未带「N天没回复」时的轮询兜底间隔（卡面风险条款：轮询兜底）
      DEFAULT_WAIT_DAYS = 3

      enum Status
        Captured           # 三件套齐备，可入库（T01/T03/T04）
        NeedsClarification # 跟进依据缺失（T02），带 missing_fields + clarify_by
        Rejected           # 捕获失败：outcome 无法给出，不入库（语义 §2.1）
      end

      # 捕获草稿：字段与 commitments 列一一对应，经 Applier 落库。
      # state 只取创建入口四态（dormant / needs_clarification /
      # waiting_condition / ready）；due_wall/due_tz 恒空（模块注 v1 口径）。
      record Draft,
        outcome : String, source : String, owner : String, state : String,
        due_at : String?, prepare_window : String?,
        completion_condition : String?, followup_policy : String?,
        missing_fields : Array(String)?, clarify_by : String?,
        next_wake_at : String?, ambiguous_local_time : Bool

      record Result, status : Status, draft : Draft?, missing_fields : Array(String),
        clarify_by : String?, reason : String

      # ---- 解析入口（纯函数：同输入恒同输出，无 IO 不读时钟）----

      # 话术族按优先级尝试：等回复（T03 条件优先）→ 周期检查 → 会前准备 →
      # 日期提醒 → 立即行动；全不命中走兜底（outcome 可得则转澄清态，
      # 否则捕获失败）。
      def self.parse(text : String, now : Time, tz : Time::Location?,
                     owner : String = "user") : Result
        wait_rule(text, now, owner) ||
          weekly_rule(text, now, tz, owner) ||
          event_prepare_rule(text, now, tz, owner) ||
          date_rule(text, now, tz, owner) ||
          immediate_rule(text, now, owner) ||
          fallback_rule(text, now, owner)
      end

      # ---- T03：等回复转跟进 ----
      #
      # 「等W回复后提醒我；N天没回复再跟进」：W已回复为可观察条件（T03
      # 条件优先于 T01），N 天无回复即到下一检查点（卡面风险条款：轮询兜底，
      # 不做真事件订阅）；N 缺省 DEFAULT_WAIT_DAYS。
      def self.wait_rule(text : String, now : Time, owner : String) : Result?
        m = text.match(/等(.{1,12}?)回复/)
        return unless m
        who = m[1].gsub("的", "")
        days = text.match(/([一二两三四五六七八九十\d]+)\s*天(?=[没未])/).try { |poll| cn_num(poll[1]) }
        days ||= DEFAULT_WAIT_DAYS
        policy = {"kind": "wait", "condition": "#{who}已回复", "poll_days": days}.to_json
        draft = Draft.new(
          outcome: "跟进#{who}回复", source: text, owner: owner, state: "waiting_condition",
          due_at: nil, prepare_window: nil, completion_condition: nil,
          followup_policy: policy, missing_fields: nil, clarify_by: nil,
          next_wake_at: (now + days.days).to_rfc3339, ambiguous_local_time: false
        )
        Result.new(Status::Captured, draft, [] of String, nil,
          "可观察条件「#{who}已回复」：waiting_condition（T03），#{days} 天轮询兜底")
      end

      # ---- T01 + 周期 followup：每周W检查X，成功就停止 ----
      #
      # 周期检查以 completion_condition 承载可观察完成条件（X已达成），达成后
      # 关闭未来唤醒（§5.3 周五续费例）；关注时间 = 下一个周W 当地 09:00。
      def self.weekly_rule(text : String, now : Time, tz : Time::Location?, owner : String) : Result?
        m = text.match(/每周\s*([一二三四五六日天])/)
        return unless m
        goal = text.match(/检查\s*(.{1,20}?)(?=，|,|。|；|成功|\z)/)
        return unless goal
        target = goal[1].gsub(/是否|有没有/, "")
        weekday = WEEKDAY_CH[m[1]]?
        return unless weekday
        stops = !text.match(/成功\s*(就|再)?\s*(停止|停|结束)/).nil?
        completion = stops ? "#{target}已达成" : nil
        policy = {"kind": "weekly", "weekday": weekday}.to_json
        if tz.nil?
          return clarify_result(text, target, ["timezone"], owner, now,
            "周期检查需时区换算下一检查点，无法定时区",
            followup_policy: policy, completion_condition: completion)
        end
        resolved = resolve_wake(next_weekday_wall(now, tz, weekday), tz)
        if resolved.nil?
          return clarify_result(text, target, ["attention_at"], owner, now,
            "下一检查点恰逢 DST 缺口，需用户选择时刻",
            followup_policy: policy, completion_condition: completion)
        end
        draft = Draft.new(
          outcome: target, source: text, owner: owner, state: "dormant",
          due_at: nil, prepare_window: nil, completion_condition: completion,
          followup_policy: policy, missing_fields: nil, clarify_by: nil,
          next_wake_at: resolved.at.to_rfc3339, ambiguous_local_time: resolved.ambiguous
        )
        Result.new(Status::Captured, draft, [] of String, nil,
          "周期检查至#{stops ? "成功（completion_condition 承载）" : "用户确认"}：dormant（T01），下一检查点周#{m[1]}")
      end

      # ---- T02/T01：会前准备 ----
      #
      # 「（日期）的会议前N周/天检查X」：事件时间为准备截止（due_at），
      # prepare_window = N（秒串，评估器同款文法），关注时间 = 事件 − N。
      # 事件时间未知 → 澄清 event_at（影响执行，§3.1 澄清边界）；事件已过
      # → 同样澄清（无法排程过去时刻）。
      def self.event_prepare_rule(text : String, now : Time, tz : Time::Location?, owner : String) : Result?
        m = text.match(/(.{0,14}?)(会议|活动|面试|手术|旅行|约会)\s*前\s*([一二两三四五六七八九十\d]+)\s*(周|天|日)/)
        return unless m
        lead_days = cn_num(m[3])
        return unless lead_days
        lead_days *= 7 if m[4] == "周"
        outcome = outcome_from(text) || "准备#{m[2]}"
        event_wall = scan_date(m[1], now, tz)
        if event_wall.nil?
          return clarify_result(text, outcome, ["event_at"], owner, now,
            "事件时间缺失：无法计算准备检查点（影响执行，转澄清态）")
        end
        if tz.nil?
          return clarify_result(text, outcome, ["timezone"], owner, now, "事件时间需时区换算，无法定时区")
        end
        resolved = resolve_wake(event_wall, tz)
        if resolved.nil?
          return clarify_result(text, outcome, ["attention_at"], owner, now, "事件时刻恰逢 DST 缺口，需用户选择")
        end
        if resolved.at <= now
          return clarify_result(text, outcome, ["event_at"], owner, now, "事件时间已过：无法排程过去时刻")
        end
        wake = resolved.at - lead_days.days
        state = wake <= now ? "ready" : "dormant"
        note = state == "ready" ? "——准备窗已开，立即可行动（T04）" : ""
        draft = Draft.new(
          outcome: outcome, source: text, owner: owner, state: state,
          due_at: resolved.at.to_rfc3339, prepare_window: (lead_days * 86_400).to_s,
          completion_condition: nil, followup_policy: nil, missing_fields: nil, clarify_by: nil,
          next_wake_at: wake.to_rfc3339, ambiguous_local_time: resolved.ambiguous
        )
        Result.new(Status::Captured, draft, [] of String, nil,
          "事件前#{lead_days}天准备：#{state}（T01#{note}）")
      end

      # ---- T01：远期日期提醒 ----
      #
      # 「明年三月提醒我准备搬家」：关注时间入 next_wake_at（UTC），不写
      # due_wall（提醒日期非硬截止，见模块注）；文法覆盖 明年/后年/今年X月X日、
      # X月（年推断：已过则取明年）、下周W、下周、明天/后天/大后天。
      def self.date_rule(text : String, now : Time, tz : Time::Location?, owner : String) : Result?
        # 提醒日期优先取首个行动标记之前的短语——行动子句内的日期
        # （「明天提醒我预约明年三月的体检」中的明年三月）不得覆盖提醒日期；
        # 标记前无日期再全文扫描（「提醒我明天喝水」形态）
        first_marker = MARKERS.compact_map { |marker| text.index(marker) }.min?
        scanned = first_marker ? scan_date_full(text[0, first_marker], now, tz) : nil
        scanned ||= scan_date_full(text, now, tz)
        return unless scanned
        outcome = outcome_from(text[scanned.range.end..])
        return unless outcome
        if tz.nil?
          return clarify_result(text, outcome, ["timezone"], owner, now,
            "日期需时区换算关注时刻，无法定时区")
        end
        resolved = resolve_wake(scanned.wall, tz)
        if resolved.nil?
          return clarify_result(text, outcome, ["attention_at"], owner, now, "关注时刻恰逢 DST 缺口，需用户选择")
        end
        draft = Draft.new(
          outcome: outcome, source: text, owner: owner, state: "dormant",
          due_at: nil, prepare_window: nil, completion_condition: nil,
          followup_policy: nil, missing_fields: nil, clarify_by: nil,
          next_wake_at: resolved.at.to_rfc3339, ambiguous_local_time: resolved.ambiguous
        )
        reason = "未来关注时间：dormant（T01）"
        reason += "（秋季歧义取较早者）" if resolved.ambiguous
        Result.new(Status::Captured, draft, [] of String, nil, reason)
      end

      # ---- T04：立即可行动 ----
      def self.immediate_rule(text : String, now : Time, owner : String) : Result?
        m = text.match(/(?:现在|马上|立即)[^。，；]{0,6}?(提醒我|帮我|开始|执行|行动)/)
        return unless m
        outcome = outcome_from(text)
        unless outcome
          # 标记本身不是 outcome（outcome 是期望结果不是提示词）：从命中
          # 标记之后提取行动子句（「现在开始整理账单」→ 整理账单）；
          # 子句为空（「现在提醒我。」）落兜底 Rejected
          outcome = text[m.end(1)..].split(/[。，,；!！?？]/).first?.to_s.strip.presence
        end
        return unless outcome
        draft = Draft.new(
          outcome: outcome, source: text, owner: owner, state: "ready",
          due_at: nil, prepare_window: nil, completion_condition: nil,
          followup_policy: nil, missing_fields: nil, clarify_by: nil,
          next_wake_at: now.to_rfc3339, ambiguous_local_time: false
        )
        Result.new(Status::Captured, draft, [] of String, nil, "立即可行动：ready（T04）")
      end

      # ---- 兜底：文法外话术 ----
      #
      # outcome 可解析但无跟进依据 → 澄清态（T02：关注时间/可观察条件无法给出
      # 且可给出最晚澄清时间）；outcome 也没有 → 捕获失败（Rejected，不入库）。
      def self.fallback_rule(text : String, now : Time, owner : String) : Result
        outcome = outcome_from(text)
        if outcome.nil?
          return Result.new(Status::Rejected, nil, [] of String, nil,
            "未能解析出行动子句：outcome 必填，缺失即捕获失败不入库（语义 §2.1）")
        end
        clarify_result(text, outcome, ["followup_basis"], owner, now,
          "跟进依据（时间/可观察条件）无法从话术给出：转澄清态（T02）")
      end

      # T02 澄清草稿：state=needs_clarification，missing_fields + clarify_by
      # 必带（DB CHECK 同源）；不排唤醒（补全后经 T07 重判再定）。
      def self.clarify_result(text : String, outcome : String, missing : Array(String),
                              owner : String, now : Time, reason : String,
                              followup_policy : String? = nil,
                              completion_condition : String? = nil) : Result
        clarify_by = (now + DEFAULT_CLARIFY_DAYS.days).to_rfc3339
        draft = Draft.new(
          outcome: outcome, source: text, owner: owner, state: "needs_clarification",
          due_at: nil, prepare_window: nil,
          completion_condition: completion_condition, followup_policy: followup_policy,
          missing_fields: missing, clarify_by: clarify_by,
          next_wake_at: nil, ambiguous_local_time: false
        )
        Result.new(Status::NeedsClarification, draft, missing, clarify_by, reason)
      end
    end
  end
end
