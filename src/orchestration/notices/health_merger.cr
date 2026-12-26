require "json"
require "digest/sha256"
require "../../platform/bus/bus"
require "./errors"

# 账号健康事件合并器（M12.6-WP4 #1068，契约 agent-broadcast-notices.md §5.5）。
#
# 纯状态机（可注入时钟）：只接收 `health.*` 且状态 ∈ CONNECT_OK / CONNECT_FAILED
# 的 Bus::AccountEvent（中间态与非 health 事件忽略）。key=(channel_type, account_id)；
# 窗口自首条合格事件起算 window_ms，窗内多条转换合并为一条广播（首条 previous_kind、
# 末条状态、transitions 计数、末条时间；首条 previous 缺失记 unknown）。窗口到期由
# 调用方（Gateway 后台 fiber）flush；距上次同 key 发射不足 cooldown_ms 时窗口留队
# 顺延。broadcast_id 由 key + 窗口起始毫秒确定性派生，同窗口重放幂等。
module Sebas
  module Orchestration
    module Notices
      class HealthMerger
        CONNECT_OK          = %w[online registered connected]
        CONNECT_FAILED      = %w[offline degraded stopped kicked]
        HEALTH_KIND         = "account.health"
        HEALTH_SOURCE       = "account.health"
        UNKNOWN_OLD         = "unknown"
        HEALTH_PREFIX       = "health."
        DEFAULT_WINDOW_MS   = 30_000
        DEFAULT_COOLDOWN_MS = 60_000

        # 一个待/已收口窗口的不可变快照；flush 返回此对象，Gateway 用其字段构造
        # Broadcast 并经 Broadcaster 持久化/扇出。
        record Window,
          key : Tuple(String, String),
          broadcast_id : String,
          channel_type : String,
          account_id : String,
          old_health : String,
          new_health : String,
          transitions : Int32,
          started_at : Time,
          deadline_at : Time,
          last_time : Time,
          seq : Int64 do
          def started_ms : Int64
            started_at.to_unix_ms
          end

          def deadline_ms : Int64
            deadline_at.to_unix_ms
          end

          def old : String
            old_health
          end

          def new : String
            new_health
          end

          def time : Time
            last_time
          end

          def time_iso : String
            last_time.to_rfc3339
          end

          def created_at : String
            last_time.to_rfc3339
          end

          def severity : String
            HealthMerger.severity_for(new_health)
          end

          def kind : String
            HEALTH_KIND
          end

          def source : String
            HEALTH_SOURCE
          end

          def title : String?
            nil
          end

          def body : String
            HealthMerger.body_for(channel_type, account_id, old_health, new_health,
              transitions, time_iso)
          end
        end

        alias Emission = Window

        property window_ms : Int32
        property cooldown_ms : Int32

        def health_window_ms : Int32
          @window_ms
        end

        def health_window_ms=(value : Int32) : Int32
          @window_ms = value
        end

        def source_cooldown_ms : Int32
          @cooldown_ms
        end

        def source_cooldown_ms=(value : Int32) : Int32
          @cooldown_ms = value
        end

        def initialize(window_ms : Int32 = DEFAULT_WINDOW_MS,
                       cooldown_ms : Int32 = DEFAULT_COOLDOWN_MS,
                       clock : Proc(::Time)? = nil)
          @window_ms = window_ms
          @cooldown_ms = cooldown_ms
          @clock = clock || -> { ::Time.utc }
          @active = {} of Tuple(String, String) => Window
          @ready = [] of Window
          @last_emit_ms = {} of Tuple(String, String) => Int64
          @seq = 0_i64
          @mutex = Mutex.new
        end

        def self.qualifying_health?(kind : String) : String?
          return unless kind.starts_with?(HEALTH_PREFIX)
          status = kind[HEALTH_PREFIX.size..]
          return unless CONNECT_OK.includes?(status) || CONNECT_FAILED.includes?(status)
          status
        end

        def self.severity_for(new_health : String) : String
          CONNECT_OK.includes?(new_health) ? "info" : "warning"
        end

        def self.normalize_previous(previous_kind : String?) : String
          value = previous_kind
          return UNKNOWN_OLD unless value
          text = value.strip
          return UNKNOWN_OLD if text.empty?
          if text.starts_with?(HEALTH_PREFIX)
            stripped = text[HEALTH_PREFIX.size..]
            return stripped.empty? ? UNKNOWN_OLD : stripped
          end
          text
        end

        # 同 key + 窗口起始毫秒确定性派生，长度/字符集符合 broadcast_id 契约；
        # 同窗重放得到同 id（Broadcaster 按内容指纹幂等/冲突处理）。
        def self.broadcast_id_for(channel_type : String, account_id : String,
                                  started_ms : Int64) : String
          payload = [
            channel_type.bytesize.to_s, channel_type,
            account_id.bytesize.to_s, account_id,
            started_ms.to_s,
          ].join(":")
          "bcast:health:#{Digest::SHA256.hexdigest(payload)[0, 32]}"
        end

        def self.body_for(channel : String, account_id : String,
                          old_health : String, new_health : String,
                          transitions : Int32, time_iso : String) : String
          JSON.build do |json|
            json.object do
              json.field "channel", channel
              json.field "account_id", account_id
              json.field "old", old_health
              json.field "new", new_health
              json.field "old_health", old_health
              json.field "new_health", new_health
              json.field "transitions", transitions
              json.field "time", time_iso
            end
          end
        end

        # 观察一条 AccountEvent；非 health/中间态返回 false（不入窗），入窗返回 true。
        def observe(event : ::Sebas::Platform::Bus::AccountEvent,
                    now : ::Time? = nil) : Bool
          at = now || @clock.call
          status = self.class.qualifying_health?(event.kind)
          return false unless status
          observe_qualified(event.channel_type, event.account_id, status,
            event.previous_kind, at)
        end

        # 直接以字段观察（测试/嵌入方免构造事件对象）。
        def observe(channel_type : String, account_id : String, kind : String,
                    previous_kind : String? = nil, now : ::Time? = nil) : Bool
          at = now || @clock.call
          status = self.class.qualifying_health?(kind)
          return false unless status
          observe_qualified(channel_type, account_id, status, previous_kind, at)
        end

        def record(event : ::Sebas::Platform::Bus::AccountEvent,
                   now : ::Time? = nil) : Bool
          observe(event, now)
        end

        def record(channel_type : String, account_id : String, kind : String,
                   previous_kind : String? = nil, now : ::Time? = nil) : Bool
          observe(channel_type, account_id, kind, previous_kind, now)
        end

        # 收口到期的 active 窗口，并按 per-key cooldown 发射可发窗口；冷却中的
        # 窗口保留在 ready 队列等待下一次 flush 顺延。
        def flush_due(now : ::Time? = nil) : Array(Window)
          at = now || @clock.call
          now_ms = at.to_unix_ms
          @mutex.synchronize do
            due = [] of Tuple(Tuple(String, String), Window)
            @active.each do |key, window|
              due << {key, window} if now_ms >= window.deadline_at.to_unix_ms
            end
            due.each do |key, window|
              @active.delete(key)
              @ready << window
            end
            @ready.sort_by! { |window| {window.deadline_at.to_unix_ms, window.seq} }
            emitted = [] of Window
            remaining = [] of Window
            @ready.each do |window|
              last = @last_emit_ms[window.key]?
              if last && now_ms < last + @cooldown_ms.to_i64
                remaining << window
              else
                @last_emit_ms[window.key] = now_ms
                emitted << window
              end
            end
            @ready = remaining
            emitted
          end
        end

        def flush(now : ::Time? = nil) : Array(Window)
          flush_due(now)
        end

        def pending_count : Int32
          @mutex.synchronize { @active.size + @ready.size }
        end

        def active_count : Int32
          @mutex.synchronize { @active.size }
        end

        def ready_count : Int32
          @mutex.synchronize { @ready.size }
        end

        def clear : Nil
          @mutex.synchronize do
            @active.clear
            @ready.clear
          end
        end

        def configure(window_ms : Int32, cooldown_ms : Int32) : Nil
          @window_ms = window_ms
          @cooldown_ms = cooldown_ms
        end

        private def observe_qualified(channel_type : String, account_id : String,
                                      status : String, previous_kind : String?,
                                      now : Time) : Bool
          key = {channel_type, account_id}
          now_ms = now.to_unix_ms
          @mutex.synchronize do
            if current = @active[key]?
              if now_ms < current.deadline_at.to_unix_ms
                @active[key] = Window.new(
                  key, current.broadcast_id, current.channel_type, current.account_id,
                  current.old_health, status, current.transitions + 1, current.started_at,
                  current.deadline_at, now, current.seq
                )
              else
                @active.delete(key)
                @ready << current
                start_window(key, channel_type, account_id, status, previous_kind, now, now_ms)
              end
            else
              start_window(key, channel_type, account_id, status, previous_kind, now, now_ms)
            end
            true
          end
        end

        private def start_window(key : Tuple(String, String), channel_type : String,
                                 account_id : String, status : String,
                                 previous_kind : String?, now : Time, now_ms : Int64) : Nil
          @seq += 1
          @active[key] = Window.new(
            key,
            self.class.broadcast_id_for(channel_type, account_id, now_ms),
            channel_type,
            account_id,
            self.class.normalize_previous(previous_kind),
            status,
            1,
            now,
            now + @window_ms.milliseconds,
            now,
            @seq
          )
        end
      end

      alias AccountHealthMerger = HealthMerger
    end
  end
end
