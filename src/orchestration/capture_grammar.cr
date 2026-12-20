require "./capture"
require "../platform/time_semantics"

# 捕获文法与时间底座（capture.cr 的配套实现，M5.3-WP1）：
# 日期短语/中文数字/星期字/行动子句的确定性识别，与墙钟→UTC 换算。
#
# 文法陷阱三则（实测锁定，改动前先跑 spec）：
# - 普通字符串字面量的未知转义会吞掉反斜杠（`"\d"` 求值为 `"d"`），
#   与正则插值无关；字符类数字段用 0-9，或写 `"\\d"` 保留反斜杠；
# - Hash(String,_)#[]? 对 Char 键不报错但静默失配（哈希不同），
#   中文数字查表必须走 Array(String)；
# - `s && f(s)` 的假分支保留左操作数完整类型（String 混入 Nil 收不掉），
#   判空换 is_a? 三元。
module Sebas
  module Orchestration
    module CommitmentCapture
      private WEEKDAY_CH = {"一" => 1, "二" => 2, "三" => 3, "四" => 4,
                            "五" => 5, "六" => 6, "日" => 7, "天" => 7}

      private CN_DIGITS = {"一" => 1, "二" => 2, "两" => 2, "三" => 3, "四" => 4,
                           "五" => 5, "六" => 6, "七" => 7, "八" => 8, "九" => 9}

      # 字符类不用 \d：见文件头陷阱一则
      private MONTH_RE = "[一二三四五六七八九十0-9]{1,3}"
      private DAY_RE   = "[一二三四五六七八九十0-9]{1,3}"

      # 日期短语（按特异性降序尝试，首中即返）
      private DATE_PATTERNS = [
        /明年\s*(#{MONTH_RE})月\s*(#{DAY_RE})[日号]/,
        /明年\s*(#{MONTH_RE})月/,
        /后年\s*(#{MONTH_RE})月(?:\s*(#{DAY_RE})[日号])?/,
        /(\d{4})\s*年\s*(#{MONTH_RE})月\s*(#{DAY_RE})[日号]/,
        /(#{MONTH_RE})月\s*(#{DAY_RE})[日号]/,
        /(#{MONTH_RE})月/,
        /下周\s*([一二三四五六日天])/,
        /下周/,
        /(明天|后天|大后天)/,
      ]

      private RELATIVE_OFFSETS = {"明天" => 1, "后天" => 2, "大后天" => 3}

      record ScannedDate, wall : ::Sebas::Platform::TimeSemantics::LocalWall,
        range : Range(Int32, Int32)

      record ResolvedWake, at : Time, ambiguous : Bool

      # 全文扫描首个日期短语（相对表达以 now 的当地历为准；tz 未定时调用方
      # 先行澄清，此处退用 now 自身历仅做年推断）
      private def self.scan_date_full(text : String, now : Time, tz : Time::Location?) : ScannedDate?
        m = first_date_match(text)
        return unless m
        local = tz ? now.in(tz) : now
        wall = build_wall(m, local)
        raise ArgumentError.new("日历日期不存在：#{m[0]}") unless ::Sebas::Platform::TimeSemantics.valid_wall?(wall)
        ScannedDate.new(wall, Range.new(m.begin(0), m.end(0)))
      rescue ArgumentError
        nil
      end

      # 前缀扫描（事件时间探测）
      private def self.scan_date(text : String, now : Time, tz : Time::Location?) : ::Sebas::Platform::TimeSemantics::LocalWall?
        m = first_date_match(text)
        return unless m
        wall = build_wall(m, tz ? now.in(tz) : now)
        raise ArgumentError.new("日历日期不存在：#{m[0]}") unless ::Sebas::Platform::TimeSemantics.valid_wall?(wall)
        wall
      rescue ArgumentError
        nil
      end

      private def self.first_date_match(text : String) : Regex::MatchData?
        DATE_PATTERNS.each do |pattern|
          if m = pattern.match(text)
            return m
          end
        end
        nil
      end

      # 命中短语 → 墙钟字段（无时刻表达锚当地 09:00；非法日期抛 ArgumentError
      # 由扫描方吞掉转澄清）。日期短语族按特异性直译分派，拆方法会割裂
      # 「匹配→取组→构造」的阅读顺序（同 day_end_operation! 口径）
      # ameba:disable Metrics/CyclomaticComplexity
      private def self.build_wall(m : Regex::MatchData, local : Time) : ::Sebas::Platform::TimeSemantics::LocalWall
        text = m[0]
        if text.starts_with?("明年") || text.starts_with?("后年")
          year = local.year + (text.starts_with?("明年") ? 1 : 2)
          month = cn!(m[1], text)
          day = m[2]? ? cn!(m[2], text) : 1
          wall(year, month, day)
        elsif (y = m[1]?.try(&.to_i?)) && text.includes?("年")
          wall(y, cn!(m[2], text), cn!(m[3], text))
        elsif text.includes?("月") && m[2]?
          month = cn!(m[1], text)
          day = cn!(m[2], text)
          year, month, day = infer_year(local, month, day)
          wall(year, month, day)
        elsif text.includes?("月")
          year, month, day = infer_year(local, cn!(m[1], text), 1)
          wall(year, month, day)
        elsif text.starts_with?("下周") && m[1]?
          shift_wall(next_monday(local), wd!(m[1], text) - 1)
        elsif text.starts_with?("下周")
          shift_wall(next_monday(local), 0)
        else
          off = RELATIVE_OFFSETS[text]? || raise ArgumentError.new("相对日期无法解析：#{text}")
          shift_wall(local, off)
        end
      end

      # 星期字必取形态（解析失败抛 ArgumentError，扫描方转澄清）
      private def self.wd!(s : String?, text : String) : Int32
        v = s.is_a?(String) ? WEEKDAY_CH[s]? : nil
        v || raise ArgumentError.new("星期无法解析：#{text}")
      end

      # 中文数字必取形态（解析失败抛 ArgumentError，扫描方转澄清）
      private def self.cn!(s : String?, text : String) : Int32
        v = s.is_a?(String) ? cn_num(s) : nil
        v || raise ArgumentError.new("日期短语无法解析：#{text}")
      end

      # 年推断：X月X日（含当日）已过 → 取明年（裸月份按当月 1 日比较）
      private def self.infer_year(local : Time, month : Int32, day : Int32) : {Int32, Int32, Int32}
        year = local.year
        year += 1 if {month, day} <= {local.month, local.day}
        {year, month, day}
      end

      # 日历推进：以当地日期字段的 UTC 正午为锚平移整天数——DST 变迁日
      # instant 加 24h 会落到次日 00:30 等错位墙钟（#374 review ⑨）
      private def self.shift_wall(local : Time, days : Int32) : ::Sebas::Platform::TimeSemantics::LocalWall
        t = ::Time.utc(local.year, local.month, local.day, 12) + days.days
        wall(t.year, t.month, t.day)
      end

      # 本地日所在周的下一周一（周一为一周起点）：同样走 UTC 正午锚，
      # 回退到本周一再整周推进，DST 变迁不错日
      private def self.next_monday(local : Time) : Time
        back_to_monday = 1 - local.day_of_week.to_i
        ::Time.utc(local.year, local.month, local.day, 12) + (back_to_monday + 7).days
      end

      private def self.wall(year : Int32, month : Int32, day : Int32) : ::Sebas::Platform::TimeSemantics::LocalWall
        ::Sebas::Platform::TimeSemantics::LocalWall.new(year, month, day, hour: DEFAULT_ANCHOR_HOUR)
      end

      # 下一个周W 墙钟：本周期内尚未过的最近周W；说卡当日恰为周W 时取下周
      # 同日（首版约定，不因锚时刻未到而当日复用）
      private def self.next_weekday_wall(now : Time, tz : Time::Location, weekday : Int32) : ::Sebas::Platform::TimeSemantics::LocalWall
        local = now.in(tz)
        ahead = (weekday - local.day_of_week.to_i) % 7
        ahead = 7 if ahead.zero?
        shift_wall(local, ahead)
      end

      # 墙钟 → UTC（复用 TimeSemantics：缺口 nil、歧义取较早者并标注）
      private def self.resolve_wake(w : ::Sebas::Platform::TimeSemantics::LocalWall,
                                    tz : Time::Location) : ResolvedWake?
        res = ::Sebas::Platform::TimeSemantics.resolve_wall(w, tz)
        at = res.primary
        return if at.nil?
        ResolvedWake.new(at, res.ambiguous?)
      end

      # 中文数字/阿拉伯数字解析（支持 十、十X、X十、X十Y；失败 nil）。
      # 用 Array(String) 而非 Array(Char)：见文件头陷阱二则。
      private def self.cn_num(s : String) : Int32?
        s = s.strip
        return s.to_i32? if !s.empty? && s.matches?(/\A\d+\z/)
        ch = s.chars.map(&.to_s)
        return if ch.empty?
        ten = ch.index("十")
        if ten.nil?
          return ch.size == 1 ? CN_DIGITS[ch[0]]? : nil
        end
        head = ten.zero? ? 1 : (CN_DIGITS[ch[ten - 1]]? || return)
        tail = ten + 1 < ch.size ? (CN_DIGITS[ch[ten + 1]]? || return) : 0
        head * 10 + tail
      end

      # 行动子句提取：标记词后的首段（至首个句读边界）
      private MARKERS = ["提醒我", "帮我", "记得", "检查", "准备", "跟进"]

      def self.outcome_from(text : String) : String?
        MARKERS.each do |marker|
          if idx = text.index(marker)
            tail = text[(idx + marker.size)..].split(/[。，,；!！?？]/).first?.to_s.strip
            return tail.presence
          end
        end
        nil
      end
    end
  end
end
