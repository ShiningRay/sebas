require "set"
require "file_utils"
require "./inbound_raw_store"

# inbound_raw 保留期与孤儿清理（M12.3-WP3 #1040；契约
# email-inbound-normalization.md §5.5）。
#
# - 到期行：received_at + retain_days 到期后删除对应 .eml、attachments 目录与
#   索引行；文件缺失记 warn 并清行；单文件失败不阻断其它项并计数。
# - 孤儿：无索引行的 .eml/附件目录（mtime 超过 24h）与残留临时文件（.part/.tmp）
#   回收；幂等、失败隔离并记录各项计数。
module Sebas
  module Platform
    module Store
      record InboundRawSweepReport,
        rows_deleted : Int32 = 0,
        files_deleted : Int32 = 0,
        dirs_deleted : Int32 = 0,
        orphan_files_deleted : Int32 = 0,
        orphan_dirs_deleted : Int32 = 0,
        temp_files_deleted : Int32 = 0,
        missing_files : Int32 = 0,
        failures : Int32 = 0 do
        def expired_rows
          rows_deleted
        end

        def expired_files
          files_deleted
        end

        def expired_dirs
          dirs_deleted
        end

        def orphan_files
          orphan_files_deleted
        end

        def orphan_dirs
          orphan_dirs_deleted
        end

        def temp_files
          temp_files_deleted
        end

        def failed
          failures
        end

        def total_deleted
          rows_deleted + files_deleted + dirs_deleted + orphan_files_deleted + orphan_dirs_deleted + temp_files_deleted
        end

        def empty?
          total_deleted.zero? && missing_files.zero? && failures.zero?
        end
      end

      # 已清理 event_id 墓碑（M12.3-WP3 #1040）：inbound_raw 行按契约删除后，
      # message.raw 对「已清理项」返回 raw_unavailable（WP3 验收），同时未知/
      # 跨会话仍维持 WP2 的 not_found；只存 event_id 与清理时间，不存内容。
      INBOUND_RAW_TOMBSTONE_SCHEMA_V25 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS inbound_raw_tombstones (
            event_id TEXT PRIMARY KEY,
            swept_at TEXT NOT NULL
          )
          SQL
      ]

      private class SweepCounts
        property rows_deleted = 0
        property files_deleted = 0
        property dirs_deleted = 0
        property orphan_files_deleted = 0
        property orphan_dirs_deleted = 0
        property temp_files_deleted = 0
        property missing_files = 0
        property failures = 0
      end

      module InboundRawSweepMethods
        DEFAULT_ORPHAN_AGE = 24.hours
        SWEEP_COLUMNS      =
          "event_id, session_key, channel_type, account_id, peer, bytes, sha256, path, received_at"

        # 执行一轮清理。retain_days 缺省 30；Gateway 周期任务传当前配置快照。
        def sweep(now : ::Time = ::Time.utc, retain_days : Int32 = 30,
                  orphan_age : ::Time::Span = DEFAULT_ORPHAN_AGE) : InboundRawSweepReport
          counts = SweepCounts.new
          files = inbound_raw_files
          sweep_index_rows(files, now, retain_days, orphan_age, counts)
          report = InboundRawSweepReport.new(
            counts.rows_deleted, counts.files_deleted, counts.dirs_deleted,
            counts.orphan_files_deleted, counts.orphan_dirs_deleted,
            counts.temp_files_deleted, counts.missing_files, counts.failures
          )
          Log.info do
            "inbound_raw sweep done: rows_deleted=#{report.rows_deleted} " \
            "files_deleted=#{report.files_deleted} dirs_deleted=#{report.dirs_deleted} " \
            "orphan_files=#{report.orphan_files_deleted} orphan_dirs=#{report.orphan_dirs_deleted} " \
            "temp_files=#{report.temp_files_deleted} missing_files=#{report.missing_files} " \
            "failures=#{report.failures}"
          end
          report
        end

        private def sweep_index_rows(files : InboundRawFiles, now : ::Time, retain_days : Int32,
                                     orphan_age : ::Time::Span, counts : SweepCounts) : Nil
          # 先按当前索引处理到期行；删除后重查剩余索引作为孤儿判定基线。
          all_inbound_raw_rows_for_sweep.each do |row|
            sweep_row_safe(row, files, counts, now, retain_days)
          end
          remaining = all_inbound_raw_rows_for_sweep
          sweep_orphans(files, remaining, now, orphan_age, counts)
        rescue ex : ::Exception
          counts.failures += 1
          Log.warn { "inbound_raw sweep aborted: #{ex.class}" }
        end

        private def sweep_row_safe(row : InboundRawRow, files : InboundRawFiles, counts : SweepCounts,
                                   now : ::Time, retain_days : Int32) : Nil
          sweep_expired_row(row, files, counts) if expired_row?(row.received_at, now, retain_days)
        rescue ex : ::Exception
          counts.failures += 1
          Log.warn { "inbound_raw sweep row failed (event=#{row.event_id}): #{ex.class}" }
        end

        def inbound_raw_swept?(event_id : String) : Bool
          @db.scalar("SELECT COUNT(*) FROM inbound_raw_tombstones WHERE event_id = ?", event_id).as(Int64) > 0
        end

        def mark_inbound_raw_swept(event_id : String, now : ::Time = ::Time.utc) : Nil
          @db.exec(
            "INSERT OR REPLACE INTO inbound_raw_tombstones (event_id, swept_at) VALUES (?, ?)",
            event_id, now.to_rfc3339
          )
        end

        private def all_inbound_raw_rows_for_sweep : Array(InboundRawRow)
          rows = [] of InboundRawRow
          @db.query("SELECT #{SWEEP_COLUMNS} FROM inbound_raw") do |result_set|
            result_set.each do
              rows << InboundRawRow.new(
                result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String),
                result_set.read(String), result_set.read(Int64).to_i32, result_set.read(String), result_set.read(String),
                result_set.read(String)
              )
            end
          end
          rows
        end

        private def expired_row?(received_at : String, now : ::Time, retain_days : Int32) : Bool
          received = ::Time.parse_rfc3339(received_at)
          received + retain_days.days <= now
        rescue ex : ::Exception
          Log.warn { "inbound_raw received_at unparsable, treating as expired: #{ex.class}" }
          true
        end

        private def sweep_expired_row(row : InboundRawRow, files : InboundRawFiles, counts : SweepCounts) : Nil
          file_ok = delete_expired_eml(row, files, counts)
          dirs_ok = delete_expired_attachments(row.event_id, files, counts)
          return unless file_ok && dirs_ok
          begin
            @db.exec("DELETE FROM inbound_raw WHERE event_id = ?", row.event_id)
            counts.rows_deleted += 1
            begin
              mark_inbound_raw_swept(row.event_id)
            rescue ex : ::Exception
              Log.warn { "inbound_raw tombstone write failed (event=#{row.event_id}): #{ex.class}" }
            end
          rescue ex : ::Exception
            counts.failures += 1
            Log.warn { "inbound_raw row delete failed (event=#{row.event_id}): #{ex.class}" }
          end
        end

        private def delete_expired_eml(row : InboundRawRow, files : InboundRawFiles, counts : SweepCounts) : Bool
          begin
            path = files.validate_relative_path!(row.path)
          rescue ex : ::Exception
            counts.failures += 1
            Log.warn { "inbound_raw path invalid during sweep (event=#{row.event_id}): #{ex.class}" }
            return false
          end
          unless File.file?(path)
            counts.missing_files += 1
            Log.warn { "inbound_raw file missing during sweep (event=#{row.event_id}, path=#{row.path})" }
            return true
          end
          begin
            File.delete(path)
            counts.files_deleted += 1
            true
          rescue ex : ::Exception
            counts.failures += 1
            Log.warn { "inbound_raw file delete failed (event=#{row.event_id}): #{ex.class}" }
            false
          end
        end

        private def delete_expired_attachments(event_id : String, files : InboundRawFiles, counts : SweepCounts) : Bool
          attachments = files.attachments_dir(event_id)
          hash_dir = attachments.parent
          begin
            if Dir.exists?(attachments)
              FileUtils.rm_rf(attachments)
              counts.dirs_deleted += 1
            end
            if Dir.exists?(hash_dir) && Dir.children(hash_dir).empty?
              Dir.delete(hash_dir)
              counts.dirs_deleted += 1
            end
            true
          rescue ex : ::Exception
            counts.failures += 1
            Log.warn { "inbound_raw attachments delete failed (event=#{event_id}): #{ex.class}" }
            false
          end
        end

        private def sweep_orphans(files : InboundRawFiles, remaining : Array(InboundRawRow),
                                  now : ::Time, orphan_age : ::Time::Span, counts : SweepCounts) : Nil
          root = files.root
          return unless Dir.exists?(root)
          indexed_paths = Set(String).new
          indexed_hashes = Set(String).new
          remaining.each do |row|
            indexed_paths << row.path.tr("\\", "/")
            indexed_hashes << InboundRawFiles.event_hash(row.event_id)
          end
          Dir.children(root).each do |name|
            entry = root / name
            begin
              if File.file?(entry)
                sweep_root_file(entry, name, indexed_paths, now, orphan_age, counts)
              elsif Dir.exists?(entry)
                sweep_root_dir(entry, name, indexed_hashes, now, orphan_age, counts)
              end
            rescue ex : ::Exception
              counts.failures += 1
              Log.warn { "inbound_raw orphan cleanup failed (entry=#{name}): #{ex.class}" }
            end
          end
        end

        private def sweep_root_file(entry : Path, name : String, indexed_paths : Set(String),
                                    now : ::Time, orphan_age : ::Time::Span, counts : SweepCounts) : Nil
          if temp_file_name?(name)
            delete_temp_file(entry, counts)
            return
          end
          return unless name.downcase.ends_with?(".eml")
          relative = "inbound_raw/#{name}"
          return if indexed_paths.includes?(relative)
          return unless old_enough?(entry, now, orphan_age)
          File.delete(entry)
          counts.orphan_files_deleted += 1
        end

        private def sweep_root_dir(entry : Path, name : String, indexed_hashes : Set(String),
                                   now : ::Time, orphan_age : ::Time::Span, counts : SweepCounts) : Nil
          if indexed_hashes.includes?(name)
            sweep_temp_tree(entry, counts)
            return
          end
          return unless dir_old_enough?(entry, now, orphan_age)
          sweep_temp_tree(entry, counts)
          FileUtils.rm_rf(entry)
          counts.orphan_dirs_deleted += 1
        end

        private def dir_old_enough?(entry : Path, now : ::Time, orphan_age : ::Time::Span) : Bool
          return true if old_enough?(entry, now, orphan_age)
          attachments = entry / "attachments"
          return true if Dir.exists?(attachments) && old_enough?(attachments, now, orphan_age)
          files = [] of Path
          collect_files(entry, files)
          !files.empty? && files.all? { |file| old_enough?(file, now, orphan_age) }
        end

        private def collect_files(dir : Path, collected : Array(Path)) : Nil
          Dir.children(dir).each do |name|
            entry = dir / name
            if File.file?(entry)
              collected << entry
            elsif Dir.exists?(entry)
              collect_files(entry, collected)
            end
          end
        end

        private def old_enough?(entry : Path, now : ::Time, orphan_age : ::Time::Span) : Bool
          File.info(entry).modification_time <= now - orphan_age
        end

        private def sweep_temp_tree(dir : Path, counts : SweepCounts) : Nil
          Dir.children(dir).each do |name|
            entry = dir / name
            begin
              if File.file?(entry) && temp_file_name?(name)
                delete_temp_file(entry, counts)
              elsif Dir.exists?(entry)
                sweep_temp_tree(entry, counts)
              end
            rescue ex : ::Exception
              counts.failures += 1
              Log.warn { "inbound_raw temp cleanup failed (#{name}): #{ex.class}" }
            end
          end
        end

        private def temp_file_name?(name : String) : Bool
          lower = name.downcase
          lower.ends_with?(".part") || lower.includes?(".part.") ||
            lower.includes?(".tmp.") || lower.ends_with?(".tmp") ||
            lower.ends_with?(".partial")
        end

        private def delete_temp_file(entry : Path, counts : SweepCounts) : Nil
          File.delete(entry)
          counts.temp_files_deleted += 1
        end
      end
    end
  end
end
