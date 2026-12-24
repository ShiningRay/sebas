# frozen_string_literal: true

require "atomic"
require "digest/sha256"
require "json"
require "set"
require "time"
require "../../log"
require "../../platform/store/store"
require "../../providers/providers"
require "../../sessions/lifecycle/lifecycle"
require "./sensitive"
require "./settings"
require "./store"

module Sebas
  module Agents
    module Memory
      # 记忆巩固后台作业（M11.3-WP4 #959，契约 §4.5 / §4.6 / E11-E16）。
      # 独立 supervisor 子树（自带 start/stop 与周期扫描）；按 Agent 用其绑定的
      # Provider 把新增 user/agent 转写消化进 MEMORY.md 与 USER.md，失败保留旧文件。
      class MemoryConsolidator
        Log = Sebas::Log.for("agents.memory.consolidator")

        SCAN_INTERVAL         = 30.seconds
        INPUT_CHAR_LIMIT      = 48_000
        MAX_MEMORY_CHARS      = 32_000
        MAX_USER_CHARS        = 16_000
        CURSOR_PREFIX         = "memory:consolidate"
        DEFAULT_SYSTEM_PROMPT = <<-TEXT
          你是 Sebas 的记忆巩固器。请根据当前 MEMORY.md、USER.md 与新增会话消息，
          产出两份新的完整全文：MEMORY.md 保留长期事实，USER.md 保留用户稳定偏好。
          不编造未出现的事实；不要输出任何解释或代码围栏。
          只输出一个 JSON 对象，键为 "memory" 与 "user"，值为两份完整的新全文。
          TEXT

        private record ParsedOutput, memory : String, user : String
        private record PreparedInput, text : String, included : Int32, truncated : Bool

        # 进程内最近创建的实例（M11.3-WP5 #960）：管理面 memory.status 未显式
        # 注入实例时经类入口读取在途状态（gateway 每进程单实例，reload 复用）。
        @@current : MemoryConsolidator? = nil

        def self.current : MemoryConsolidator?
          @@current
        end

        def self.inflight?(agent_id : String) : Bool
          instance = @@current
          instance ? instance.inflight?(agent_id) : false
        end

        getter agents_root : Path
        property provider_for : String -> ::Sebas::Providers::Provider

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @lifecycle : ::Sebas::Sessions::Lifecycle::Store,
                       agents_root : Path | String,
                       @provider_for : String -> ::Sebas::Providers::Provider,
                       @scan_interval : ::Time::Span = SCAN_INTERVAL,
                       @clock : Proc(::Time) = -> { ::Time.utc },
                       @config_provider : Proc(::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get },
                       @input_char_limit : Int32 = INPUT_CHAR_LIMIT,
                       @max_memory_chars : Int32 = MAX_MEMORY_CHARS,
                       @max_user_chars : Int32 = MAX_USER_CHARS)
          @agents_root = Path[agents_root]
          @running = Atomic(Bool).new(false)
          @generation = Atomic(Int32).new(0)
          @inflight = Set(String).new
          @inflight_mutex = Mutex.new
          @@current = self
        end

        # 参数顺序容错：provider_for 在前、agents_root 在后。
        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @lifecycle : ::Sebas::Sessions::Lifecycle::Store,
                       @provider_for : String -> ::Sebas::Providers::Provider,
                       agents_root : Path | String,
                       @scan_interval : ::Time::Span = SCAN_INTERVAL,
                       @clock : Proc(::Time) = -> { ::Time.utc },
                       @config_provider : Proc(::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get },
                       @input_char_limit : Int32 = INPUT_CHAR_LIMIT,
                       @max_memory_chars : Int32 = MAX_MEMORY_CHARS,
                       @max_user_chars : Int32 = MAX_USER_CHARS)
          @agents_root = Path[agents_root]
          @running = Atomic(Bool).new(false)
          @generation = Atomic(Int32).new(0)
          @inflight = Set(String).new
          @inflight_mutex = Mutex.new
          @@current = self
        end

        def running? : Bool
          @running.get
        end

        def start : Nil
          return if @running.swap(true)
          generation = @generation.add(1) + 1
          Log.info { "memory consolidation supervisor started (interval=#{@scan_interval})" }
          spawn do
            while @running.get && @generation.get == generation
              begin
                scan_once
              rescue ex : ::Exception
                Log.error(exception: ex) { "memory consolidation scan crashed; next tick retries" }
              end
              sleep @scan_interval
            end
          end
        end

        def stop : Nil
          @running.set(false)
        end

        # 管理面 memory.status 查询在途状态（M11.3-WP5 #960）：内存态不落库，
        # 仅在 consolidator 实例存在时可观察。
        def inflight?(agent_id : String) : Bool
          @inflight_mutex.synchronize { @inflight.includes?(agent_id) }
        end

        # 单轮扫描（可测试）：返回本轮成功巩固的 Agent 数。
        def scan_once : Int32
          config = @config_provider.call
          now = @clock.call
          done = 0
          config.agents.each_key do |agent_id|
            settings = Settings.resolve(config, agent_id).consolidate
            next unless settings.enabled
            begin
              done += 1 if consolidate_agent(agent_id, settings, now)
            rescue ex : ::Exception
              Log.error(exception: ex) { "memory consolidation crashed (agent=#{agent_id})" }
            end
          end
          done
        end

        # 单 Agent 巩固（可测试）。首次启用只初始化游标、不回填历史。
        def consolidate_agent(agent_id : String,
                              settings : Settings::ConsolidateSettings,
                              now : ::Time = @clock.call) : Bool
          return false unless settings.enabled
          return false unless claim_inflight(agent_id)
          begin
            cursor = ensure_cursor(agent_id, now)
            return false if cursor.nil?
            sessions = eligible_sessions(agent_id)
            pending = pending_rows(sessions, cursor)
            return false if pending.empty?
            max_id = pending.last.id
            return false if suppressed?(agent_id, max_id)
            return false unless trigger?(settings, pending.size, sessions, now)
            consolidate_batch(agent_id, cursor, pending, now)
          ensure
            release_inflight(agent_id)
          end
        end

        # 便捷入口：按当前配置解析该 Agent 的 consolidate 设置。
        def consolidate_agent(agent_id : String, now : ::Time = @clock.call) : Bool
          settings = Settings.resolve(@config_provider.call, agent_id).consolidate
          consolidate_agent(agent_id, settings, now)
        end

        # memo 键单点（M11.3-WP5 #960）：consolidator 与 memory.status 共用。
        def self.cursor_key(agent_id : String) : String
          "#{CURSOR_PREFIX}:#{agent_id}:cursor"
        end

        def self.last_at_key(agent_id : String) : String
          "#{CURSOR_PREFIX}:#{agent_id}:at"
        end

        def self.blocked_key(agent_id : String) : String
          "#{CURSOR_PREFIX}:#{agent_id}:blocked_after"
        end

        def cursor_key(agent_id : String) : String
          self.class.cursor_key(agent_id)
        end

        def last_at_key(agent_id : String) : String
          self.class.last_at_key(agent_id)
        end

        def blocked_key(agent_id : String) : String
          self.class.blocked_key(agent_id)
        end

        private def claim_inflight(agent_id : String) : Bool
          @inflight_mutex.synchronize do
            return false if @inflight.includes?(agent_id)
            @inflight << agent_id
            true
          end
        end

        private def release_inflight(agent_id : String) : Nil
          @inflight_mutex.synchronize { @inflight.delete(agent_id) }
        end

        # nil = 本次刚初始化游标（按契约不回填历史）。
        private def ensure_cursor(agent_id : String, now : ::Time) : Int64?
          raw = @store.memo_get(cursor_key(agent_id))
          if raw
            parsed = raw.to_i64?
            return parsed if parsed
            Log.warn { "memory consolidation cursor unparsable; resetting (agent=#{agent_id})" }
          end
          max_id = @store.max_transcript_id || 0_i64
          @store.memo_replace(cursor_key(agent_id), max_id.to_s)
          @store.memo_replace(last_at_key(agent_id), now.to_rfc3339)
          nil
        end

        private def eligible_sessions(agent_id : String) : Array(::Sebas::Sessions::Lifecycle::SessionRow)
          @lifecycle.list.select do |row|
            row.agent_id == agent_id && row.status != "archived" && row.kind != "fork_child"
          end
        end

        private def pending_rows(sessions : Array(::Sebas::Sessions::Lifecycle::SessionRow),
                                 cursor : Int64) : Array(::Sebas::Platform::Store::TranscriptRow)
          rows = [] of ::Sebas::Platform::Store::TranscriptRow
          sessions.each do |session|
            @store.transcripts(session.session_key, cursor).each do |row|
              rows << row if row.role == "user" || row.role == "agent"
            end
          end
          rows.sort_by!(&.id)
          rows
        end

        private def suppressed?(agent_id : String, max_id : Int64) : Bool
          raw = @store.memo_get(blocked_key(agent_id)) || return false
          blocked = raw.to_i64? || return false
          max_id <= blocked
        end

        private def trigger?(settings : Settings::ConsolidateSettings, count : Int32,
                             sessions : Array(::Sebas::Sessions::Lifecycle::SessionRow),
                             now : ::Time) : Bool
          return true if settings.window > 0 && count >= settings.window
          return false if sessions.empty?
          deadline = now - settings.idle_after
          sessions.all? do |session|
            last = parse_time(session.last_active_at)
            if last.nil?
              Log.warn { "memory consolidation skipped idle check: unparsable last_active_at (session=#{session.session_key})" }
              false
            else
              last <= deadline
            end
          end
        end

        private def parse_time(raw : String) : ::Time?
          ::Time.parse_rfc3339(raw)
        rescue ::Time::Format::Error
          nil
        end

        private def consolidate_batch(agent_id : String, cursor : Int64,
                                      pending : Array(::Sebas::Platform::Store::TranscriptRow),
                                      now : ::Time) : Bool
          started = ::Time.instant
          max_id = pending.last.id
          prepared = prepare_input(pending)
          memory_store = Store.new(@agents_root / agent_id)
          memory_before = memory_store.read?(Layer::Memory)
          user_before = memory_store.read?(Layer::User)
          output, failure = request_output(agent_id, memory_before, user_before, pending.size, prepared)
          return fail_batch(agent_id, failure, cursor, max_id, pending.size, prepared.truncated, started, now) if failure
          parsed = output || return fail_batch(agent_id, "invalid_output", cursor, max_id, pending.size, prepared.truncated, started, now)
          if fingerprint(memory_store.read?(Layer::Memory)) != fingerprint(memory_before) ||
             fingerprint(memory_store.read?(Layer::User)) != fingerprint(user_before)
            return fail_batch(agent_id, "fingerprint_changed", cursor, max_id, pending.size, prepared.truncated, started, now)
          end
          filtered = write_outputs(memory_store, parsed, memory_before, user_before)
          return fail_batch(agent_id, "write_failed", cursor, max_id, pending.size, prepared.truncated, started, now) unless filtered
          advance_cursor(agent_id, max_id, now)
          duration_ms = (::Time.instant - started).total_milliseconds.to_i64
          if filtered.removed > 0
            Log.info { "memory consolidation USER filtered: #{filtered.removed} line(s), categories=#{filtered.category_keys.join(",")} (agent=#{agent_id})" }
          end
          ledger_success(agent_id, cursor, max_id, pending.size, prepared, filtered, duration_ms, parsed)
          true
        end

        private def request_output(agent_id : String, memory_before : String?, user_before : String?,
                                   count : Int32, prepared : PreparedInput) : Tuple(ParsedOutput?, String?)
          completion = begin
            @provider_for.call(agent_id).complete([
              ::Sebas::Providers::Message.new("system", DEFAULT_SYSTEM_PROMPT),
              ::Sebas::Providers::Message.new("user", user_prompt(memory_before || "", user_before || "", count, prepared)),
            ])
          rescue ex : ::Exception
            Log.warn(exception: ex) { "memory consolidation provider raised (agent=#{agent_id})" }
            return {nil, "provider_failed"}
          end
          return {nil, "provider_failed"} unless completion.ok?
          return {nil, "empty_output"} if completion.text.strip.empty?
          output = parse_output(completion.text)
          return {nil, "invalid_output"} unless output
          return {nil, "empty_output"} if output.memory.strip.empty? || output.user.strip.empty?
          if output.memory.size > @max_memory_chars || output.user.size > @max_user_chars
            return {nil, "output_too_large"}
          end
          {output, nil}
        end

        private def write_outputs(memory_store : Store, output : ParsedOutput,
                                  memory_before : String?, user_before : String?) : Sensitive::Result?
          memory_store.write_memory(output.memory)
          memory_store.write_user(output.user)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "memory consolidation write failed" }
          restore_files(memory_store, memory_before, user_before)
          nil
        end

        private def advance_cursor(agent_id : String, max_id : Int64, now : ::Time) : Nil
          @store.memo_replace(cursor_key(agent_id), max_id.to_s)
          @store.memo_replace(last_at_key(agent_id), now.to_rfc3339)
          @store.memo_delete(blocked_key(agent_id))
        end

        private def prepare_input(rows : Array(::Sebas::Platform::Store::TranscriptRow)) : PreparedInput
          total = rows.sum(&.content.size)
          truncated = total > @input_char_limit
          kept = rows.dup
          while kept.size > 1 && kept.sum(&.content.size) > @input_char_limit
            kept.shift
          end
          text = String.build do |io|
            kept.each do |row|
              content = row.content
              if kept.size == 1 && content.size > @input_char_limit
                content = content[content.size - @input_char_limit, @input_char_limit]
              end
              io << "[#{row.role} ##{row.id}] " << content << "\n"
            end
          end
          if truncated
            Log.info { "memory consolidation input truncated: #{total} chars → #{kept.size}/#{rows.size} messages" }
          end
          PreparedInput.new(text, kept.size, truncated)
        end

        private def user_prompt(memory : String, user : String, count : Int32,
                                prepared : PreparedInput) : String
          String.build do |io|
            io << "## 当前 MEMORY.md\n" << (memory.empty? ? "(empty)" : memory) << "\n\n"
            io << "## 当前 USER.md\n" << (user.empty? ? "(empty)" : user) << "\n\n"
            io << "## 新增会话消息（" << count << " 条"
            io << "，已截尾保最近" if prepared.truncated
            io << "）\n" << prepared.text << "\n"
            io << "请输出 JSON 对象：{\"memory\": \"...\", \"user\": \"...\"}，值为两份完整新全文。\n"
            io << "MEMORY.md 不超过 " << @max_memory_chars << " 字符，USER.md 不超过 " << @max_user_chars << " 字符。"
          end
        end

        private def parse_output(raw : String) : ParsedOutput?
          text = raw.strip
          return if text.empty?
          text = strip_fence(text)
          if parsed = parse_json_output(text)
            return parsed
          end
          parse_section_output(text)
        end

        private def strip_fence(text : String) : String
          return text unless text.starts_with?("```")
          body = text.sub(/\A```[^\n]*\n?/, "")
          body = body.sub(/\n?```\z/, "")
          body.strip
        end

        private def parse_json_output(text : String) : ParsedOutput?
          return unless text.starts_with?("{")
          json = ::JSON.parse(text)
          hash = json.as_h?
          return unless hash
          memory = first_string(hash, ["memory", "memory_md", "MEMORY", "MEMORY.md"])
          user = first_string(hash, ["user", "user_md", "USER", "USER.md"])
          return unless memory && user
          ParsedOutput.new(memory, user)
        rescue ::JSON::ParseException
          nil
        end

        private def first_string(hash : Hash(String, ::JSON::Any), keys : Array(String)) : String?
          keys.each do |key|
            if value = hash[key]?.try(&.as_s?)
              return value
            end
          end
          nil
        end

        private def parse_section_output(text : String) : ParsedOutput?
          sections = {} of String => Array(String)
          current : String? = nil
          text.each_line do |raw_line|
            line = raw_line.chomp
            if labeled = section_line(line)
              label, rest = labeled
              current = label
              sections[current] ||= [] of String
              sections[current] << rest unless rest.empty?
            elsif current
              sections[current] << line
            end
          end
          memory = sections["memory"]?.try(&.join("\n").strip)
          user = sections["user"]?.try(&.join("\n").strip)
          return unless memory && user
          ParsedOutput.new(memory, user)
        end

        private def section_line(line : String) : Tuple(String, String)?
          if label = section_label(line)
            return {label, ""}
          end
          if match = line.match(/\A(.*?)[:：]\s*(.+)\z/)
            if label = section_label(match[1])
              return {label, match[2].strip}
            end
          end
          nil
        end

        private def section_label(line : String) : String?
          value = line.strip
          value = value.sub(/\A#+\s*/, "")
          value = value.sub(/\A=+\s*/, "")
          value = value.sub(/\s*=+\z/, "")
          value = value.rstrip
          value = value[0...-1] if value.ends_with?(":")
          value = value.strip.downcase
          return "memory" if value == "memory" || value == "memory.md"
          return "user" if value == "user" || value == "user.md"
          nil
        end

        private def fingerprint(content : String?) : String
          ::Digest::SHA256.hexdigest(content.nil? ? "<missing>" : content)
        end

        private def restore_files(memory_store : Store, memory_before : String?,
                                  user_before : String?) : Nil
          restore_file(memory_store.path(Layer::Memory), memory_before)
          restore_file(memory_store.path(Layer::User), user_before)
        end

        private def restore_file(path : Path, content : String?) : Nil
          if content.nil?
            File.delete(path) if File.exists?(path)
          else
            Store.new(path.parent).write_file(path.basename, content)
          end
        rescue ex : ::Exception
          Log.warn(exception: ex) { "memory consolidation rollback failed (file=#{path.basename})" }
        end

        private def fail_batch(agent_id : String, reason : String, cursor : Int64,
                               max_id : Int64, count : Int32, truncated : Bool,
                               started : ::Time::Instant, now : ::Time) : Bool
          @store.memo_replace(blocked_key(agent_id), max_id.to_s)
          duration_ms = (::Time.instant - started).total_milliseconds.to_i64
          payload = {
            "agent_id"    => agent_id,
            "reason"      => reason,
            "from_id"     => cursor,
            "to_id"       => max_id,
            "cursor_from" => cursor,
            "cursor_to"   => max_id,
            "messages"    => count,
            "truncated"   => truncated,
            "duration_ms" => duration_ms,
          }.to_json
          append_ledger(agent_id, "memory.consolidation_failed", payload)
          Log.warn { "memory consolidation failed (agent=#{agent_id} reason=#{reason} messages=#{count})" }
          false
        end

        private def ledger_success(agent_id : String, cursor : Int64, max_id : Int64,
                                   count : Int32, prepared : PreparedInput,
                                   filtered : Sensitive::Result, duration_ms : Int64,
                                   output : ParsedOutput) : Nil
          payload = {
            "agent_id"                 => agent_id,
            "from_id"                  => cursor,
            "to_id"                    => max_id,
            "cursor_from"              => cursor,
            "cursor_to"                => max_id,
            "messages"                 => count,
            "messages_included"        => prepared.included,
            "truncated"                => prepared.truncated,
            "duration_ms"              => duration_ms,
            "output_bytes"             => output.memory.bytesize + output.user.bytesize,
            "memory_bytes"             => output.memory.bytesize,
            "user_bytes"               => output.user.bytesize,
            "user_filtered"            => filtered.removed,
            "user_filtered_categories" => filtered.category_keys,
          }.to_json
          append_ledger(agent_id, "memory.consolidated", payload)
          Log.info { "memory consolidated (agent=#{agent_id} messages=#{count} bytes=#{output.memory.bytesize + output.user.bytesize})" }
        end

        private def append_ledger(agent_id : String, kind : String, payload : String) : Nil
          @store.ledger_append("memory:#{agent_id}", kind, payload)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "memory consolidation ledger append failed (agent=#{agent_id} kind=#{kind})" }
        end
      end
    end
  end
end
