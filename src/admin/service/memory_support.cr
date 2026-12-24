# frozen_string_literal: true

require "digest/sha256"
require "json"
require "../../log"
require "../../agents/memory/memory"

module Sebas
  module Admin
    module Service
      # MemoryService 的底层辅助（M11.3-WP5 #960）：文件元数据、原子路径、
      # 摘要、账本 memory.written 与巩固结果投影。与 MemoryService 同属
      # admin 服务层；拆分只为满足单文件 400 行约束。
      module MemorySupport
        Log = Sebas::Log.for("admin.memory")

        SINGLETON_LAYER_NAMES = %w[soul memory user history]

        private record FileMeta, exists : Bool, bytes : Int64, lines : Int64, mtime : Time? do
          def to_json_any : JSON::Any
            JSON::Any.new({
              "exists" => JSON::Any.new(@exists),
              "bytes"  => JSON::Any.new(@bytes),
              "lines"  => JSON::Any.new(@lines),
              "mtime"  => JSON::Any.new(@mtime.try(&.to_utc.to_rfc3339)),
            } of String => JSON::Any)
          end
        end

        private record WriteInput, agent_id : String,
          layer : ::Sebas::Agents::Memory::Layer,
          content : String,
          date : String?,
          expected : String?

        private def memory_store(agent_id : String) : ::Sebas::Agents::Memory::Store
          ::Sebas::Agents::Memory::Store.new(@agents_root / agent_id)
        end

        private def read_file_content(path : Path) : String
          File.file?(path) ? File.read(path) : ""
        end

        private def file_metadata(path : Path) : FileMeta
          return FileMeta.new(false, 0_i64, 0_i64, nil) unless File.file?(path)
          content = File.read(path)
          info = File.info(path)
          FileMeta.new(true, content.bytesize.to_i64, content.lines.size.to_i64, info.modification_time)
        rescue ex : File::Error
          Log.warn(exception: ex) { "memory file metadata unreadable (file=#{path.basename})" }
          FileMeta.new(false, 0_i64, 0_i64, nil)
        end

        private def sha256(content : String) : String
          ::Digest::SHA256.hexdigest(content)
        end

        # 账本 memory.written：只记 agent / 层 / 字节数（note 另记日期），
        # 永不包含正文或过滤前内容；审计失败只告警，不回滚已落盘写入。
        private def append_ledger(agent_id : String, layer : ::Sebas::Agents::Memory::Layer,
                                  bytes : Int64, date : String?) : Nil
          payload = {
            "agent_id" => agent_id,
            "layer"    => layer.key,
            "bytes"    => bytes,
          }
          if layer == ::Sebas::Agents::Memory::Layer::Note && date
            payload["date"] = date
          end
          @store.ledger_append("memory:#{agent_id}", "memory.written", payload.to_json)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "memory admin ledger append failed (agent=#{agent_id} layer=#{layer.key})" }
        end

        private def last_consolidation_result(agent_id : String) : JSON::Any
          rows = @store.ledger_replay("memory:#{agent_id}")
          row = rows.reverse.find do |entry|
            entry.kind == "memory.consolidated" || entry.kind == "memory.consolidation_failed"
          end
          return JSON::Any.new(nil) unless row
          payload = parse_payload(row.payload)
          outcome = row.kind == "memory.consolidated" ? "success" : "failed"
          JSON::Any.new({
            "kind"        => JSON::Any.new(row.kind),
            "outcome"     => JSON::Any.new(outcome),
            "at"          => JSON::Any.new(row.ts),
            "reason"      => payload["reason"]? || JSON::Any.new(nil),
            "from_id"     => payload["from_id"]? || JSON::Any.new(nil),
            "to_id"       => payload["to_id"]? || JSON::Any.new(nil),
            "messages"    => payload["messages"]? || JSON::Any.new(nil),
            "duration_ms" => payload["duration_ms"]? || JSON::Any.new(nil),
          } of String => JSON::Any)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "memory status ledger read failed (agent=#{agent_id})" }
          JSON::Any.new(nil)
        end

        private def parse_payload(raw : String) : Hash(String, JSON::Any)
          return {} of String => JSON::Any if raw.strip.empty?
          parsed = ::JSON.parse(raw)
          parsed.as_h? || {} of String => JSON::Any
        rescue ::JSON::ParseException
          {} of String => JSON::Any
        end
      end
    end
  end
end
