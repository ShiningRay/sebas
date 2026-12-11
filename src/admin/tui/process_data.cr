require "json"
require "time"

# 进程面板的数据模型（M8.5-WP5 #591）。
#
# 只解析 `processes.list` 回执与 `event.process.started/exited` 载荷，不接触
# 登记表本身、不发终止命令。字段口径来自 Proposal #511 §1：登记表只存元数据，
# 不含 stdout/stderr 内容；`bytes_out` 是已产生字节数（stdout+stderr 合计）。
module Sebas
  module Admin
    module TUI
      module ProcessData
        # 来源图标（契约「每行字段」第一项）：未知来源不臆造，用中性圆点。
        ICONS = {
          "tool"   => "⚙",
          "plugin" => "◈",
          "mcp"    => "⇄",
        }
        DEFAULT_ICON = "•"

        # owner_ref 为 null 时的明确占位（契约要求「不是空白」）
        UNKNOWN_OWNER = "（无归属会话）"
        UNKNOWN_CWD   = "（未提供 cwd）"

        record Entry,
          id : String,
          source : String,
          command : String,
          cwd : String?,
          owner : String?,
          pid : Int64,
          pgid_or_job : String,
          started_at : Time,
          timeout_ms : Int64,
          state : String,
          activity : String,
          bytes_out : Int64 do
          def icon : String
            ICONS[source]? || DEFAULT_ICON
          end

          # 可执行名：命令行第一个 token 的 basename（argv 可能是绝对路径）
          def name : String
            token = command.split(' ').first?
            basename = token.try { |value| File.basename(value) }
            basename.nil? || basename.empty? ? "?" : basename
          end

          def owner_label : String
            owner || UNKNOWN_OWNER
          end

          def cwd_label : String
            cwd || UNKNOWN_CWD
          end

          def elapsed(now : Time) : String
            Duration.short((now - started_at).total_seconds.to_i64)
          end

          def status_label : String
            "#{state}/#{activity}"
          end
        end

        record Finished,
          id : String,
          source : String,
          command : String,
          exit_code : Int32?,
          duration_ms : Int64,
          reason : String,
          finished_at : Time

        module Duration
          extend self

          # 秒数 → 紧凑可读时长（小时级不显示分钟细节，避免窄栏爆宽）
          def short(seconds : Int64) : String
            seconds = 0_i64 if seconds.negative?
            hours = seconds // 3600
            minutes = (seconds % 3600) // 60
            return "#{hours}h#{minutes}m" if hours.positive?
            return "#{minutes}m#{seconds % 60}s" if minutes.positive?
            "#{seconds}s"
          end

          # 毫秒 → 紧凑可读时长（终态记录的 duration_ms 用这个口径）
          def short_ms(milliseconds : Int64) : String
            short(milliseconds // 1000)
          end
        end

        extend self

        # `processes.list` 回执 → {活跃, 终态}；结构不符或没有 processes 键时返回 nil，
        # 调用方保留旧数据（列表突然清空比显示旧数据更误导人）。
        def parse_list(payload : JSON::Any?) : {Array(Entry), Array(Finished)}?
          hash = payload.try(&.as_h?)
          return unless hash
          active = hash["processes"]?.try(&.as_a?)
          finished = hash["finished"]?.try(&.as_a?)
          return unless active
          entries = active.compact_map { |item| parse_entry(item.as_h?) }
          ended = (finished || [] of JSON::Any).compact_map { |item| parse_finished(item.as_h?) }
          {entries, ended}
        end

        # `process.started` 载荷 → 单条；字段不全时返回 nil（宁缺勿造）
        def parse_entry(hash : Hash(String, JSON::Any)?) : Entry?
          return unless hash
          id = hash["id"]?.try(&.as_s?)
          source = hash["source"]?.try(&.as_s?)
          command = hash["command"]?.try(&.as_s?)
          started = parse_time(hash["started_at"]?)
          return unless id && source && command && started
          Entry.new(
            id: id,
            source: source,
            command: command,
            cwd: hash["cwd"]?.try(&.as_s?),
            owner: hash["owner"]?.try(&.as_s?),
            pid: hash["pid"]?.try(&.as_i64?) || 0_i64,
            pgid_or_job: hash["pgid_or_job"]?.try(&.as_s?) || "—",
            started_at: started,
            timeout_ms: hash["timeout_ms"]?.try(&.as_i64?) || 0_i64,
            state: hash["state"]?.try(&.as_s?) || "running",
            activity: hash["activity"]?.try(&.as_s?) || "busy",
            bytes_out: hash["bytes_out"]?.try(&.as_i64?) || 0_i64,
          )
        end

        # 终态记录：`processes.list` 带 finished_at；事件载荷不带，此时用
        # 收到事件的本机时刻（观察时刻，不冒充服务端时间）。
        def parse_finished(hash : Hash(String, JSON::Any)?, observed_at : Time? = nil) : Finished?
          return unless hash
          id = hash["id"]?.try(&.as_s?)
          source = hash["source"]?.try(&.as_s?)
          command = hash["command"]?.try(&.as_s?)
          finished_at = parse_time(hash["finished_at"]?) || observed_at
          return unless id && source && command && finished_at
          Finished.new(
            id: id,
            source: source,
            command: command,
            exit_code: hash["exit_code"]?.try(&.as_i?),
            duration_ms: hash["duration_ms"]?.try(&.as_i64?) || 0_i64,
            reason: hash["reason"]?.try(&.as_s?) || "exited",
            finished_at: finished_at,
          )
        end

        private def parse_time(value : JSON::Any?) : Time?
          text = value.try(&.as_s?)
          return unless text
          Time.parse_rfc3339(text)
        rescue Time::Format::Error
          nil
        end
      end
    end
  end
end
