require "../../platform/time_semantics"
require "./adapter"

# iCalendar（RFC 5545）只读无损解析器（M6.2-WP1，#81）。
#
# 契约：calendar-adapter-contract.md §2.1（RawSnapshot 保留底线）、§5.1（CalDAV
# 主重复组件与例外同资源处理）、§5.2（四类时间保真与 DST 边界）。
#
# 关键保证：
# 1. 不修改原始 .ics 文本：unfold 仅产出逻辑行视图，RawSnapshot 逐字节原样留存；
# 2. 子组件嵌套隔离：进入 BEGIN:VALARM 等子组件后深度 > 0，内部属性（SUMMARY/
#    DESCRIPTION/DURATION/TRIGGER/UID）绝不污染外层 VEVENT/VTODO 属性表；
# 3. 未知 IANA / X- 属性完整记录于 ParsedComponent#unknown_properties，供回放校验无损；
# 4. 时间解析复用 Sebas::Platform::TimeSemantics：
#    - VALUE=DATE / 8 位 YYYYMMDD → all_day=true，wall_tz 强制为 nil（全天不绑时区）；
#    - 带 Z → 精确 UTC instant；
#    - 带 TZID → TimeSemantics.resolve_wall 解析精确 UTC，秋季重复标 ambiguous_local_time=true，
#      春季缺口标 ambiguous_local_time=true 且不伪造平移；
#    - Floating（无 Z 无 TZID）→ 保留 wall_start，wall_tz=nil，start_at=nil。
module Sebas
  module Orchestration
    module Calendar
      module IcsParser
        # 单条属性：名称（大写）、参数表（键大写）、原文值
        record Property, name : String, params : Hash(String, String), value : String

        # 解析后的单个 VEVENT / VTODO 组件（保留重复规则、未知属性与 VALARM 观测）
        record ParsedComponent,
          kind : String,
          uid : String?,
          recurrence_id : String?,
          rrule : String?,
          rdates : Array(String),
          exdates : Array(String),
          sequence : Int64?,
          last_modified : String?,
          summary : String?,
          transp : String?,
          status : String?,
          dtstart : Property?,
          dtend : Property?,
          due : Property?,
          duration : String?,
          alarms : Array(Array(Property)),
          unknown_properties : Array(Property),
          location : String? = nil,
          description : String? = nil

        # RFC 5545 §3.1 折行复原：CRLF/LF 后紧跟单个空格或水平制表符视为续行合并。
        def self.unfold(source : String) : Array(String)
          lines = [] of String
          source.each_line(chomp: true) do |raw|
            line = raw.ends_with?('\r') ? raw[0...-1] : raw
            if (line.starts_with?(' ') || line.starts_with?('\t')) && !lines.empty?
              lines[-1] = "#{lines[-1]}#{line[1..]}"
            else
              lines << line
            end
          end
          lines
        end

        # 单逻辑行 → Property（引号感知：参数值双引号内的 `:` 与 `;` 不作分隔符）
        def self.parse_line(line : String) : Property?
          colon_idx = find_unquoted_colon(line)
          return if colon_idx.nil? || colon_idx <= 0
          head = line[0...colon_idx]
          value = line[(colon_idx + 1)..]
          name, _, param_segment = head.partition(';')
          prop_name = name.strip.upcase
          return if prop_name.empty?

          params = Hash(String, String).new
          split_unquoted_semicolons(param_segment).each do |pair|
            eq_idx = pair.index('=')
            next if eq_idx.nil? || eq_idx <= 0
            key = pair[0...eq_idx].strip.upcase
            val = pair[(eq_idx + 1)..].strip
            val = val[1...-1] if val.size >= 2 && val.starts_with?('"') && val.ends_with?('"')
            params[key] = val
          end
          Property.new(prop_name, params, value)
        end

        # 解析完整 .ics 文本中的全部 VEVENT / VTODO 组件（严格隔离嵌套 VALARM 子组件）
        def self.parse_components(ics : String) : Array(ParsedComponent)
          scanner = ComponentScanner.new
          unfold(ics).each do |line|
            next if line.empty?
            if prop = parse_line(line)
              scanner.feed(prop)
            end
          end
          scanner.components
        end

        private class ComponentScanner
          getter components = [] of ParsedComponent

          @active_kind : String? = nil
          @active_props = [] of Property
          @active_alarms = [] of Array(Property)
          @current_alarm : Array(Property)? = nil
          @nested_depth = 0

          def feed(prop : Property) : Nil
            case prop.name
            when "BEGIN" then handle_begin(prop.value.strip.upcase)
            when "END"   then handle_end(prop.value.strip.upcase)
            else              handle_property(prop)
            end
          end

          private def handle_begin(comp : String) : Nil
            if @active_kind.nil?
              return unless comp == "VEVENT" || comp == "VTODO"
              @active_kind = comp
              @active_props = [] of Property
              @active_alarms = [] of Array(Property)
              @current_alarm = nil
              @nested_depth = 0
            else
              @nested_depth += 1
              @current_alarm = [] of Property if comp == "VALARM" && @nested_depth == 1
            end
          end

          private def handle_end(comp : String) : Nil
            kind = @active_kind
            return if kind.nil?
            if @nested_depth > 0
              close_nested(comp)
            elsif comp == kind
              @components << IcsParser.build_component(kind, @active_props, @active_alarms)
              @active_kind = nil
            end
          end

          private def close_nested(comp : String) : Nil
            if comp == "VALARM" && @nested_depth == 1
              if alarm = @current_alarm
                @active_alarms << alarm
              end
              @current_alarm = nil
            end
            @nested_depth -= 1
          end

          private def handle_property(prop : Property) : Nil
            return if @active_kind.nil?
            if @nested_depth == 0
              @active_props << prop
            elsif alarm = @current_alarm
              alarm << prop
            end
          end
        end

        # 将单个 .ics 资源的全部 VEVENT/VTODO 组件转为 MirrorInstanceDraft 列表：
        # - 主重复组件（无 RECURRENCE-ID）：original_recurrence_key = ""，series_id = nil；
        # - 例外组件（有 RECURRENCE-ID）：original_recurrence_key = 规范化原开始键，series_id = resource_id；
        # - allow_todo = false 时跳过 VTODO（§4.1 能力探测未含 VTODO 时跳过任务拉取）。
        def self.expand_instances(ics : String, resource_id : String,
                                  allow_todo : Bool = true) : Array(MirrorInstanceDraft)
          expand_instances(parse_components(ics), resource_id, allow_todo: allow_todo)
        end

        # 复用调用方已解析的组件列表展开实例（避免同一 .ics 重复解析两次，#437 review）
        def self.expand_instances(components : Array(ParsedComponent), resource_id : String,
                                  allow_todo : Bool = true) : Array(MirrorInstanceDraft)
          drafts = [] of MirrorInstanceDraft
          components.each do |comp|
            next if comp.kind == "VTODO" && !allow_todo
            drafts << component_to_draft(comp, resource_id)
          end
          drafts
        end

        # 提取资源级元数据（最大 sequence 与最新 last_modified，供 MirrorResourceDraft 携带）
        def self.extract_resource_version(components : Array(ParsedComponent)) : Tuple(Int64?, String?)
          max_seq : Int64? = nil
          latest_mod : String? = nil
          components.each do |comp|
            if seq = comp.sequence
              max_seq = max_seq.nil? ? seq : (seq > max_seq ? seq : max_seq)
            end
            if mod = comp.last_modified
              latest_mod = latest_mod.nil? ? mod : (mod > latest_mod ? mod : latest_mod)
            end
          end
          {max_seq, latest_mod}
        end

        # ---- 内部构建与时间解析（复用 TimeSemantics）----

        private STANDARD_KNOWN_PROPS = Set{
          "UID", "RECURRENCE-ID", "RRULE", "RDATE", "EXDATE", "SEQUENCE", "LAST-MODIFIED",
          "DTSTAMP", "CREATED", "DTSTART", "DTEND", "DUE", "DURATION", "SUMMARY",
          "DESCRIPTION", "LOCATION", "TRANSP", "STATUS", "CATEGORIES", "PRIORITY",
          "CLASS", "ORGANIZER", "ATTENDEE", "URL", "PERCENT-COMPLETE", "COMPLETED",
          "GEO", "COMMENT", "CONTACT", "RELATED-TO", "RESOURCES", "REQUEST-STATUS",
        }

        protected def self.build_component(kind : String, props : Array(Property),
                                           alarms : Array(Array(Property))) : ParsedComponent
          by_name = Hash(String, Array(Property)).new
          unknown = [] of Property
          props.each do |prop|
            (by_name[prop.name] ||= [] of Property) << prop
            unknown << prop unless STANDARD_KNOWN_PROPS.includes?(prop.name)
          end

          ParsedComponent.new(
            kind: kind,
            uid: first_prop(by_name, "UID").try(&.value.strip),
            recurrence_id: first_prop(by_name, "RECURRENCE-ID").try { |prop| normalize_recurrence_key(prop) },
            rrule: first_prop(by_name, "RRULE").try(&.value.strip),
            rdates: values_for(by_name, "RDATE"),
            exdates: values_for(by_name, "EXDATE"),
            sequence: first_prop(by_name, "SEQUENCE").try(&.value.strip.to_i64?),
            last_modified: first_prop(by_name, "LAST-MODIFIED").try { |prop| parse_rfc3339_utc(prop) },
            summary: first_prop(by_name, "SUMMARY").try(&.value),
            transp: first_prop(by_name, "TRANSP").try(&.value.strip.upcase),
            status: first_prop(by_name, "STATUS").try(&.value.strip.downcase),
            dtstart: first_prop(by_name, "DTSTART"),
            dtend: first_prop(by_name, "DTEND"),
            due: first_prop(by_name, "DUE"),
            duration: first_prop(by_name, "DURATION").try(&.value.strip),
            alarms: alarms,
            unknown_properties: unknown,
            location: first_prop(by_name, "LOCATION").try(&.value),
            description: first_prop(by_name, "DESCRIPTION").try(&.value)
          )
        end

        private def self.first_prop(by_name : Hash(String, Array(Property)), name : String) : Property?
          by_name[name]?.try(&.first?)
        end

        private def self.values_for(by_name : Hash(String, Array(Property)), name : String) : Array(String)
          list = by_name[name]?
          return [] of String if list.nil?
          list.map(&.value.strip)
        end

        private def self.component_to_draft(comp : ParsedComponent, resource_id : String) : MirrorInstanceDraft
          is_todo = comp.kind == "VTODO"
          start_info = resolve_time_property(comp.dtstart || (is_todo ? comp.due : nil))
          end_info = resolve_time_property(is_todo ? comp.due : comp.dtend)
          computed_end = end_info[:utc] || compute_end_from_duration(start_info[:utc], comp.duration)
          rec_key = comp.recurrence_id || ""
          all_day = start_info[:all_day]
          wall_end = compute_wall_end(all_day, start_info[:utc].nil?, start_info, end_info, comp.duration)

          MirrorInstanceDraft.new(
            original_recurrence_key: rec_key,
            uid: comp.uid,
            series_id: rec_key.empty? ? nil : resource_id,
            kind: draft_kind(is_todo),
            busy: draft_busy(comp, is_todo),
            all_day: all_day,
            start_at: start_info[:utc].try(&.to_rfc3339),
            end_at: computed_end.try(&.to_rfc3339),
            wall_start: start_info[:wall_start],
            wall_end: wall_end,
            wall_tz: all_day ? nil : start_info[:wall_tz],
            todo_state: draft_todo_state(comp, is_todo),
            ambiguous_local_time: start_info[:ambiguous] || end_info[:ambiguous]
          )
        end

        # 全天/浮动实例的结束墙上时间（#437 review：观测窗交集判定需要结束边界）：
        # - 全天（RFC 5545 §3.6.1 排他 DTEND）：有 DTEND 用 DTEND，否则按 DURATION
        #   推算排他结束日，均无时缺省占 1 天（start + 1 day）；
        # - 浮动（无精确 UTC）：有 DTEND/DUE 用其墙上时间，否则按 DURATION 推算，
        #   均无时回退开始墙上时间；
        # - 精确 UTC 可确定的实例已由 start_at/end_at 承载边界，wall_end 置 nil。
        private def self.compute_wall_end(all_day : Bool, no_precise_utc : Bool,
                                          start_info, end_info, duration : String?) : String?
          return unless all_day || no_precise_utc
          if all_day
            return end_info[:wall_start] if end_info[:all_day] && end_info[:wall_start]
            return compute_date_end_from_duration(start_info[:wall_start], duration)
          end
          return end_info[:wall_start] if end_info[:wall_start]
          compute_wall_end_from_duration(start_info[:wall_start], duration) || start_info[:wall_start]
        end

        private def self.compute_date_end_from_duration(start_date_str : String?, duration : String?) : String?
          return if start_date_str.nil?
          start_t = parse_iso_date_utc(start_date_str)
          return start_date_str if start_t.nil?
          span = parse_positive_duration_seconds(duration)
          days = span ? ((span + 86_399) // 86_400) : 1_i64
          days = 1_i64 if days < 1_i64
          (start_t + days.days).to_s("%Y-%m-%d")
        rescue OverflowError | ArgumentError
          nil
        end

        private def self.compute_wall_end_from_duration(start_wall_str : String?, duration : String?) : String?
          return if start_wall_str.nil?
          span = parse_positive_duration_seconds(duration)
          return if span.nil?
          start_t = parse_iso_wall_utc(start_wall_str)
          return if start_t.nil?
          (start_t + span.seconds).to_s("%Y-%m-%dT%H:%M:%S")
        rescue OverflowError | ArgumentError
          nil
        end

        private def self.parse_iso_date_utc(text : String) : Time?
          return unless text.size == 10 && text[4] == '-' && text[7] == '-'
          y = text[0, 4].to_i?
          mo = text[5, 2].to_i?
          d = text[8, 2].to_i?
          return unless y && mo && d
          Time.utc(y, mo, d)
        rescue ArgumentError
          nil
        end

        private def self.parse_iso_wall_utc(text : String) : Time?
          return unless text.size == 19 && text[10] == 'T' && text[4] == '-' && text[7] == '-'
          y = text[0, 4].to_i?
          mo = text[5, 2].to_i?
          d = text[8, 2].to_i?
          h = text[11, 2].to_i?
          mi = text[14, 2].to_i?
          s = text[17, 2].to_i?
          return unless y && mo && d && h && mi && s
          Time.utc(y, mo, d, h, mi, s)
        rescue ArgumentError
          nil
        end

        private def self.draft_kind(is_todo : Bool) : String
          is_todo ? "todo" : "event"
        end

        private def self.draft_busy(comp : ParsedComponent, is_todo : Bool) : Bool?
          return if is_todo
          comp.transp != "TRANSPARENT"
        end

        private def self.draft_todo_state(comp : ParsedComponent, is_todo : Bool) : String?
          return unless is_todo
          comp.status || "needs-action"
        end

        private def self.normalize_recurrence_key(prop : Property) : String
          raw = prop.value.strip
          if tzid = prop.params["TZID"]?
            "#{tzid}:#{raw}"
          else
            raw
          end
        end

        private def self.parse_rfc3339_utc(prop : Property) : String?
          resolve_time_property(prop)[:utc].try(&.to_rfc3339)
        end

        private def self.resolve_time_property(prop : Property?) : NamedTuple(utc: Time?, all_day: Bool, wall_start: String?, wall_tz: String?, ambiguous: Bool)
          return empty_time_info if prop.nil?
          text = prop.value.strip
          return resolve_date_property(text) if date_property?(prop, text)
          if utc = resolve_utc_property(text)
            return utc
          end
          if wall = resolve_local_property(prop, text)
            return wall
          end
          {utc: nil, all_day: false, wall_start: text, wall_tz: nil, ambiguous: false}
        end

        private def self.empty_time_info
          {utc: nil, all_day: false, wall_start: nil, wall_tz: nil, ambiguous: false}
        end

        private def self.date_property?(prop : Property, text : String) : Bool
          prop.params["VALUE"]?.try(&.upcase) == "DATE" || (text.size == 8 && text.chars.all?(&.ascii_number?))
        end

        private def self.resolve_date_property(text : String)
          if date = parse_date_only(text)
            {utc: nil, all_day: true, wall_start: date, wall_tz: nil, ambiguous: false}
          else
            {utc: nil, all_day: false, wall_start: text, wall_tz: nil, ambiguous: false}
          end
        end

        private def self.resolve_utc_property(text : String)
          return unless text.size == 16 && text[8] == 'T' && text.ends_with?('Z')
          return unless utc = parse_ymd_hms_utc(text)
          {utc: utc, all_day: false, wall_start: nil, wall_tz: nil, ambiguous: false}
        end

        private def self.resolve_local_property(prop : Property, text : String)
          return unless text.size == 15 && text[8] == 'T'
          return unless wall = parse_local_wall(text)
          wall_iso = "%04d-%02d-%02dT%02d:%02d:%02d" % {
            wall.year, wall.month, wall.day, wall.hour, wall.minute, wall.second,
          }
          if tzid = prop.params["TZID"]?
            return resolve_wall_with_tzid(wall, wall_iso, tzid)
          end
          {utc: nil, all_day: false, wall_start: wall_iso, wall_tz: nil, ambiguous: false}
        end

        private def self.resolve_wall_with_tzid(wall : ::Sebas::Platform::TimeSemantics::LocalWall,
                                                wall_iso : String, tzid : String)
          loc = Time::Location.load(tzid)
          res = ::Sebas::Platform::TimeSemantics.resolve_wall(wall, loc)
          case res.status
          when .unique?
            {utc: res.primary, all_day: false, wall_start: wall_iso, wall_tz: tzid, ambiguous: false}
          when .ambiguous?
            # 秋季重复：取 UTC 较早者并标 ambiguous_local_time=true（§5.2）
            {utc: res.primary, all_day: false, wall_start: wall_iso, wall_tz: tzid, ambiguous: true}
          else
            # 春季缺口：不静默平移，保持 utc=nil 并标 ambiguous_local_time=true（§5.2）
            {utc: nil, all_day: false, wall_start: wall_iso, wall_tz: tzid, ambiguous: true}
          end
        rescue Time::Location::InvalidLocationNameError | Time::Location::InvalidTZDataError
          {utc: nil, all_day: false, wall_start: wall_iso, wall_tz: tzid, ambiguous: false}
        end

        private def self.parse_date_only(text : String) : String?
          return unless text.size == 8 && text.chars.all?(&.ascii_number?)
          year = text[0, 4].to_i?
          month = text[4, 2].to_i?
          day = text[6, 2].to_i?
          return unless year && month && day
          Time.utc(year, month, day) # 校验合法日历日
          "%04d-%02d-%02d" % {year, month, day}
        rescue ArgumentError
          nil
        end

        private def self.parse_ymd_hms_utc(text : String) : Time?
          wall = parse_local_wall(text[0, 15])
          return if wall.nil?
          Time.utc(wall.year, wall.month, wall.day, wall.hour, wall.minute, wall.second)
        rescue ArgumentError
          nil
        end

        private def self.parse_local_wall(text : String) : ::Sebas::Platform::TimeSemantics::LocalWall?
          return unless text.size == 15 && text[8] == 'T'
          year = text[0, 4].to_i?
          month = text[4, 2].to_i?
          day = text[6, 2].to_i?
          hour = text[9, 2].to_i?
          minute = text[11, 2].to_i?
          second = text[13, 2].to_i?
          return unless year && month && day && hour && minute && second
          Time.utc(year, month, day, hour, minute, second) # 校验日期与时分秒范围
          ::Sebas::Platform::TimeSemantics::LocalWall.new(year, month, day, hour, minute, second)
        rescue ArgumentError
          nil
        end

        # 解析简单 RFC 5545 正向 DURATION（P[nW][nD][T[nH][nM][nS]]）推导结束时刻。
        # 全程防溢出（溢出 Int64 或 Time 边界返回 nil 而非抛异常），
        # 保证单条畸形资源不拖垮整页或阻塞游标（#437 review must-fix）。
        private def self.compute_end_from_duration(start_utc : Time?, duration : String?) : Time?
          return if start_utc.nil?
          total = parse_positive_duration_seconds(duration)
          return if total.nil?
          start_utc + total.seconds
        rescue OverflowError | ArgumentError
          nil
        end

        private def self.parse_positive_duration_seconds(duration : String?) : Int64?
          return if duration.nil?
          match = duration.match(/\A\+?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?\z/)
          return if match.nil?
          weeks = parse_duration_part(match[1]?)
          days = parse_duration_part(match[2]?)
          hours = parse_duration_part(match[3]?)
          minutes = parse_duration_part(match[4]?)
          seconds = parse_duration_part(match[5]?)
          return if weeks.nil? || days.nil? || hours.nil? || minutes.nil? || seconds.nil?
          total = (weeks * 7_i64 + days) * 86_400_i64 + hours * 3_600_i64 + minutes * 60_i64 + seconds
          total > 0 ? total : nil
        rescue OverflowError
          nil
        end

        private def self.parse_duration_part(raw : String?) : Int64?
          return 0_i64 if raw.nil?
          raw.to_i64?
        end

        private def self.find_unquoted_colon(line : String) : Int32?
          in_quotes = false
          line.each_char_with_index do |char, idx|
            if char == '"'
              in_quotes = !in_quotes
            elsif !in_quotes && char == ':'
              return idx
            end
          end
          nil
        end

        private def self.split_unquoted_semicolons(text : String) : Array(String)
          parts = [] of String
          buf = IO::Memory.new
          in_quotes = false
          text.each_char do |char|
            if char == '"'
              in_quotes = !in_quotes
              buf << char
            elsif char == ';' && !in_quotes
              parts << buf.to_s
              buf.clear
            else
              buf << char
            end
          end
          parts << buf.to_s
          parts.reject(&.empty?)
        end
      end
    end
  end
end
