# frozen_string_literal: true

require "json"
require "../../log"
require "../../agents/memory/memory"
require "../../platform/config/reload"
require "../../platform/store/store"
require "./command_params"
require "./memory_support"
require "./result"

module Sebas
  module Admin
    module Service
      # 管理面 memory.* 四命令的唯一语义实现（M11.3-WP5 #960，契约
      # agent-memory-layers.md §4.8 / E17）：memory.list / read / write / status。
      # IPC 与 HTTP 复用同一服务层与 Commands 执行体，传输层只做编解码。
      #
      # 写保护：只接受 memory / user / note 三层；soul 归 agents.* 发布原语、
      # history 只由宿主追加，二者拒写（403）且不触碰文件。写 user 经
      # Agents::Memory::Sensitive 过滤；写 note 落盘即索引（kind=note、
      # key=<agent_id>:<date>）；expected_sha256 与磁盘当前内容不符回 409。
      # 写命令认证由 CommandHandler 默认 anonymous?=false 经 registry 承载，
      # 审计记账本 memory.written（agent_id / layer / bytes，不含正文）。
      class MemoryService
        include CommandParams
        include MemorySupport

        AGENT_ID_RE     = /\A[a-z0-9][a-z0-9_-]*\z/
        AGENT_ID_MAX    = 64
        WRITABLE_LAYERS = %w[memory user note]
        SHA256_RE       = /\A[0-9a-f]{64}\z/

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       agents_root : Path | String,
                       @config_provider : Proc(::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get },
                       @consolidator : ::Sebas::Agents::Memory::MemoryConsolidator? = nil)
          @agents_root = Path[agents_root]
        end

        # GET memory.list {agent_id}：五层文件的存在 / 字节 / 行数 / 修改时间，
        # 每日笔记按日期倒序列出（note 层给出汇总与 count）。
        def list(params : Params) : Result
          agent_id = resolve_agent(params)
          return agent_id if agent_id.is_a?(Result)
          store = memory_store(agent_id)

          layers = {} of String => JSON::Any
          SINGLETON_LAYER_NAMES.each do |layer_name|
            layers[layer_name] = file_metadata(store.path(layer_name)).to_json_any
          end

          note_bytes = 0_i64
          note_lines = 0_i64
          latest_mtime : Time? = nil
          note_entries = [] of JSON::Any
          dates = store.notes
          dates.each do |date|
            meta = file_metadata(store.path(::Sebas::Agents::Memory::Layer::Note, date))
            note_bytes += meta.bytes
            note_lines += meta.lines
            if mtime = meta.mtime
              if current_latest = latest_mtime
                latest_mtime = mtime if mtime > current_latest
              else
                latest_mtime = mtime
              end
            end
            note_entries << JSON::Any.new({
              "date"   => JSON::Any.new(date),
              "exists" => JSON::Any.new(meta.exists),
              "bytes"  => JSON::Any.new(meta.bytes),
              "lines"  => JSON::Any.new(meta.lines),
              "mtime"  => JSON::Any.new(meta.mtime.try(&.to_utc.to_rfc3339)),
            } of String => JSON::Any)
          end
          layers["note"] = JSON::Any.new({
            "exists" => JSON::Any.new(!dates.empty?),
            "bytes"  => JSON::Any.new(note_bytes),
            "lines"  => JSON::Any.new(note_lines),
            "mtime"  => JSON::Any.new(latest_mtime.try(&.to_utc.to_rfc3339)),
            "count"  => JSON::Any.new(dates.size.to_i64),
          } of String => JSON::Any)

          Result.ok({
            "agent_id" => JSON::Any.new(agent_id),
            "layers"   => JSON::Any.new(layers),
            "notes"    => JSON::Any.new(note_entries),
          })
        end

        # GET memory.read {agent_id, layer, date?}：返回全文（缺失层返回空串，
        # 不报错、不建文件）；sha256 便于写命令携带 expected_sha256。
        def read(params : Params) : Result
          agent_id = resolve_agent(params)
          return agent_id if agent_id.is_a?(Result)
          layer = resolve_layer(params)
          return layer if layer.is_a?(Result)
          layer = layer.as(::Sebas::Agents::Memory::Layer)
          date = resolve_date(params, layer)
          return date if date.is_a?(Result)
          date = date.as(String?)

          store = memory_store(agent_id)
          path = store.path(layer, date)
          exists = File.file?(path)
          content = exists ? File.read(path) : ""
          Result.ok({
            "agent_id" => JSON::Any.new(agent_id),
            "layer"    => JSON::Any.new(layer.key),
            "date"     => JSON::Any.new(date),
            "exists"   => JSON::Any.new(exists),
            "bytes"    => JSON::Any.new(content.bytesize.to_i64),
            "sha256"   => JSON::Any.new(sha256(content)),
            "content"  => JSON::Any.new(content),
          })
        rescue ex : File::Error
          Result.failure("memory read failed: #{ex.message}", 500)
        end

        # POST memory.write {agent_id, layer, content, date?, expected_sha256?}：
        # 只接受 memory / user / note；回执为写回后的字节与 sha256。
        def write(params : Params) : Result
          input = resolve_write_input(params)
          return input if input.is_a?(Result)
          input = input.as(WriteInput)
          store = memory_store(input.agent_id)
          begin
            current = read_file_content(store.path(input.layer, input.date))
            if input.expected && input.expected != sha256(current)
              return Result.failure("expected_sha256 mismatch: disk content changed", 409)
            end

            written, filtered, categories, indexed = apply_write(store, input)

            bytes = written.bytesize.to_i64
            digest = sha256(written)
            append_ledger(input.agent_id, input.layer, bytes, input.date)
            Result.ok({
              "agent_id"            => JSON::Any.new(input.agent_id),
              "layer"               => JSON::Any.new(input.layer.key),
              "date"                => JSON::Any.new(input.date),
              "bytes"               => JSON::Any.new(bytes),
              "sha256"              => JSON::Any.new(digest),
              "filtered"            => JSON::Any.new(filtered.to_i64),
              "filtered_categories" => JSON::Any.new(categories.map { |category| JSON::Any.new(category) }),
              "indexed"             => JSON::Any.new(indexed),
            })
          rescue ex : ::Sebas::Agents::Memory::MemoryError | File::Error
            Result.failure("memory write failed: #{ex.message}", 500)
          end
        end

        # GET memory.status {agent_id}：注入生效预算与开关、巩固设置、上次巩固
        # 时间 / 游标 / 结果（memo 键 + 账本最近一条）、在途状态、已索引笔记数。
        def status(params : Params) : Result
          agent_id = resolve_agent(params)
          return agent_id if agent_id.is_a?(Result)
          config = @config_provider.call
          settings = ::Sebas::Agents::Memory::Settings.resolve(config, agent_id)
          inject = settings.inject
          consolidate = settings.consolidate
          history = settings.history
          cursor_raw = @store.memo_get(::Sebas::Agents::Memory::MemoryConsolidator.cursor_key(agent_id))
          at_raw = @store.memo_get(::Sebas::Agents::Memory::MemoryConsolidator.last_at_key(agent_id))
          blocked_raw = @store.memo_get(::Sebas::Agents::Memory::MemoryConsolidator.blocked_key(agent_id))
          inflight = if consolidator = @consolidator
                       consolidator.inflight?(agent_id)
                     else
                       ::Sebas::Agents::Memory::MemoryConsolidator.inflight?(agent_id)
                     end
          indexed_notes = @store.memory_keys("note", "#{agent_id}:").size.to_i64

          Result.ok({
            "agent_id" => JSON::Any.new(agent_id),
            "inject"   => JSON::Any.new({
              "enabled" => JSON::Any.new(inject.enabled),
              "soul"    => JSON::Any.new(inject.soul.to_i64),
              "memory"  => JSON::Any.new(inject.memory.to_i64),
              "user"    => JSON::Any.new(inject.user.to_i64),
            } of String => JSON::Any),
            "consolidate" => JSON::Any.new({
              "enabled"            => JSON::Any.new(consolidate.enabled),
              "window"             => JSON::Any.new(consolidate.window.to_i64),
              "idle_after_seconds" => JSON::Any.new(consolidate.idle_after.total_seconds.to_i64),
            } of String => JSON::Any),
            "history" => JSON::Any.new({
              "max_lines"   => JSON::Any.new(history.max_lines.to_i64),
              "entry_chars" => JSON::Any.new(history.entry_chars.to_i64),
            } of String => JSON::Any),
            "consolidation" => JSON::Any.new({
              "cursor"        => JSON::Any.new(cursor_raw.try(&.to_i64?)),
              "last_at"       => JSON::Any.new(at_raw),
              "blocked_after" => JSON::Any.new(blocked_raw.try(&.to_i64?)),
              "inflight"      => JSON::Any.new(inflight),
              "last_result"   => last_consolidation_result(agent_id),
            } of String => JSON::Any),
            "indexed_notes" => JSON::Any.new(indexed_notes),
          })
        end

        private def resolve_agent(params : Params) : String | Result
          raw = params["agent_id"]?
          return Result.invalid("agent_id is required") if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("agent_id must be a string") if value.nil?
          agent_id = value.strip
          return Result.invalid("agent_id is required") if agent_id.empty?
          unless agent_id.size <= AGENT_ID_MAX && AGENT_ID_RE.matches?(agent_id)
            return Result.invalid(
              "invalid agent_id: #{agent_id.inspect} (expected #{AGENT_ID_RE.source}, max #{AGENT_ID_MAX} chars)")
          end
          config = @config_provider.call
          return Result.failure("not_found: agent '#{agent_id}'", 404) unless config.agents.has_key?(agent_id)
          agent_id
        end

        private def resolve_write_input(params : Params) : WriteInput | Result
          agent_id = resolve_agent(params)
          return agent_id if agent_id.is_a?(Result)
          layer = resolve_layer(params)
          return layer if layer.is_a?(Result)
          layer = layer.as(::Sebas::Agents::Memory::Layer)
          return refuse_layer(layer) unless WRITABLE_LAYERS.includes?(layer.key)
          content = content_param(params)
          return content if content.is_a?(Result)
          date = resolve_date(params, layer)
          return date if date.is_a?(Result)
          expected = expected_sha256_param(params)
          return expected if expected.is_a?(Result)
          WriteInput.new(agent_id.as(String), layer, content.as(String), date.as(String?), expected.as(String?))
        end

        private def apply_write(store : ::Sebas::Agents::Memory::Store,
                                input : WriteInput) : Tuple(String, Int32, Array(String), Bool)
          case input.layer
          when ::Sebas::Agents::Memory::Layer::Memory
            store.write_memory(input.content)
            {input.content, 0, [] of String, false}
          when ::Sebas::Agents::Memory::Layer::User
            result = store.write_user(input.content)
            {result.content, result.removed, result.category_keys, false}
          when ::Sebas::Agents::Memory::Layer::Note
            day = input.date || raise ::Sebas::Agents::Memory::InvalidNoteDateError.new("note layer requires date")
            store.write_note(day, input.content)
            indexed = ::Sebas::Agents::Memory::Notes.index_file(
              @store, input.agent_id, day,
              store.path(::Sebas::Agents::Memory::Layer::Note, day))
            {input.content, 0, [] of String, indexed}
          else
            raise ::Sebas::Agents::Memory::InvalidLayerError.new(
              "layer '#{input.layer.key}' is not writable via memory.write")
          end
        end

        private def resolve_layer(params : Params) : ::Sebas::Agents::Memory::Layer | Result
          raw = params["layer"]?
          return Result.invalid("layer is required") if raw.nil? || raw.raw.nil?
          name = raw.as_s?
          return Result.invalid("layer must be a string") if name.nil?
          name = name.strip
          return Result.invalid("layer is required") if name.empty?
          layer = ::Sebas::Agents::Memory.layer(name)
          return layer if layer
          Result.invalid(
            "unknown memory layer: #{name.inspect} (expected one of #{::Sebas::Agents::Memory::LAYERS.join(", ")})")
        end

        private def resolve_date(params : Params, layer : ::Sebas::Agents::Memory::Layer) : String? | Result
          raw = params["date"]?
          date = if raw.nil? || raw.raw.nil?
                   nil
                 else
                   value = raw.as_s?
                   return Result.invalid("date must be a string") if value.nil?
                   value.strip
                 end
          date = nil if date && date.empty?
          if layer == ::Sebas::Agents::Memory::Layer::Note
            return Result.invalid("date is required for note layer") if date.nil?
            unless ::Sebas::Agents::Memory.valid_note_date?(date)
              return Result.invalid("invalid note date: #{date.inspect} (expected YYYY-MM-DD)")
            end
            return date
          end
          return Result.invalid("date is only valid for the note layer") if date
          nil
        end

        private def content_param(params : Params) : String | Result
          raw = params["content"]?
          return Result.invalid("content is required") if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("content must be a string") if value.nil?
          value
        end

        private def expected_sha256_param(params : Params) : String? | Result
          raw = params["expected_sha256"]?
          return if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("expected_sha256 must be a string") if value.nil?
          value = value.strip.downcase
          unless SHA256_RE.matches?(value)
            return Result.invalid("expected_sha256 must be a 64-character hex sha256 digest")
          end
          value
        end

        private def refuse_layer(layer : ::Sebas::Agents::Memory::Layer) : Result
          case layer
          when ::Sebas::Agents::Memory::Layer::Soul
            Result.failure("memory.write refuses layer 'soul': SOUL.md is published via agents.* primitives", 403)
          when ::Sebas::Agents::Memory::Layer::History
            Result.failure("memory.write refuses layer 'history': HISTORY.md is append-only by the host", 403)
          else
            Result.invalid("layer '#{layer.key}' is not writable via memory.write")
          end
        end
      end
    end
  end
end
