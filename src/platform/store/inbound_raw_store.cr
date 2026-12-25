require "digest/sha256"
require "random/secure"
require "file_utils"
require "../../log"

# email 原件留存文件与 inbound_raw 索引仓储（M12.3-WP2 #1039；契约
# email-inbound-normalization.md §5.3/§5.4）。
#
# 文件：<data_dir>/inbound_raw/<sha256(event_id)>.eml（目录 0700/文件 0600，同目录
# temp + fsync + rename 原子写）；附件解出到 <data_dir>/inbound_raw/<hash>/attachments/。
# 索引：inbound_raw 表（v24）只存元数据（bytes/sha256/相对 data_dir 的 path），
# 不存 BLOB。所有路径只由内部 event_id 派生或经 inbound_raw 根目录校验，拒绝
# 绝对路径/盘符/`..`/控制字符。
module Sebas
  module Platform
    module Store
      Log = Sebas::Log.for("platform.store.inbound_raw")

      INBOUND_RAW_SCHEMA_V24 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS inbound_raw (
            event_id     TEXT PRIMARY KEY,
            session_key  TEXT NOT NULL,
            channel_type TEXT NOT NULL,
            account_id   TEXT NOT NULL,
            peer         TEXT NOT NULL,
            bytes        INTEGER NOT NULL,
            sha256       TEXT NOT NULL,
            path         TEXT NOT NULL,
            received_at  TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_inbound_raw_session_received_at " \
        "ON inbound_raw (session_key, received_at)",
      ]

      record InboundRawRow,
        event_id : String,
        session_key : String,
        channel_type : String,
        account_id : String,
        peer : String,
        bytes : Int32,
        sha256 : String,
        path : String,
        received_at : String

      # 受控原件文件存取（Store 与 adapter/tool 共用；不依赖渠道层）。
      class InboundRawFiles
        DIR_NAME   = "inbound_raw"
        HASH_LIMIT = 80

        getter data_dir : Path

        def initialize(data_dir : String | Path)
          @data_dir = Path[data_dir].expand
        end

        def self.event_hash(event_id : String) : String
          ::Digest::SHA256.hexdigest(event_id)
        end

        # 相对 data_dir 的规范路径：inbound_raw/<sha256(event_id)>.eml
        def self.relative_path(event_id : String) : String
          "#{DIR_NAME}/#{event_hash(event_id)}.eml"
        end

        def relative_path(event_id : String) : String
          InboundRawFiles.relative_path(event_id)
        end

        def root : Path
          @data_dir / DIR_NAME
        end

        def path_for(event_id : String) : Path
          root / "#{InboundRawFiles.event_hash(event_id)}.eml"
        end

        def attachments_dir(event_id : String) : Path
          root / InboundRawFiles.event_hash(event_id) / "attachments"
        end

        def exists?(event_id : String) : Bool
          File.file?(path_for(event_id))
        end

        # 写原件：返回相对 data_dir 的路径。目录/文件权限 0700/0600。
        def write(event_id : String, content : String | Bytes) : String
          raise StoreError.new("inbound_raw event_id must not be empty") if event_id.empty?
          bytes = content.is_a?(String) ? content.to_slice : content
          ensure_root!
          relative = relative_path(event_id)
          target = path_for(event_id)
          atomic_write(target, bytes, 0o600)
          relative
        end

        def read(event_id : String) : Bytes?
          read_relative(relative_path(event_id))
        end

        # 读表内相对路径：校验必须位于 <data_dir>/inbound_raw/ 内；越界抛错。
        def read_relative(relative : String) : Bytes?
          path = validate_relative_path!(relative)
          return unless File.file?(path)
          File.open(path, "rb", &.getb_to_end)
        rescue ex : File::Error
          Log.warn { "inbound_raw read failed: #{ex.class}" }
          nil
        end

        # 校验并解析相对路径，限定在 inbound_raw/ 根内（拒绝绝对/盘符/上跳/反斜杠绕过）。
        # ameba:disable Metrics/CyclomaticComplexity — 路径词法/段/根边界逐项 fail-closed 校验
        def validate_relative_path!(relative : String) : Path
          raise StoreError.new("inbound_raw path 非法") if relative.empty? || relative.includes?('\0')
          normalized = relative.tr("\\", "/")
          if normalized.starts_with?("/") || normalized =~ /^[A-Za-z]:/
            raise StoreError.new("inbound_raw path 不得为绝对路径")
          end
          parts = normalized.split('/')
          if parts.empty? || parts.any? { |part| part.empty? || part == "." || part == ".." || part.includes?(':') }
            raise StoreError.new("inbound_raw path 含非法段")
          end
          unless parts.first == DIR_NAME && parts.size >= 2
            raise StoreError.new("inbound_raw path 越出受控目录")
          end
          candidate = (@data_dir / normalized).expand
          base = root.expand
          candidate_text = candidate.to_s.tr("\\", "/")
          base_text = base.to_s.tr("\\", "/").rstrip("/")
          unless candidate_text.starts_with?("#{base_text}/")
            raise StoreError.new("inbound_raw path 越出受控目录")
          end
          candidate
        end

        # 写单个解出附件：<hash>/attachments/<index>-<sanitized>；返回 {绝对路径, sha256}。
        def write_attachment(event_id : String, index : Int32, filename : String?,
                             content : Bytes) : {Path, String}
          raise StoreError.new("inbound_raw event_id must not be empty") if event_id.empty?
          raise StoreError.new("attachment index must be >= 1") if index < 1
          ensure_root!
          dir = attachments_dir(event_id)
          Dir.mkdir_p(dir)
          secure_chmod(root, 0o700)
          secure_chmod(dir.parent, 0o700)
          secure_chmod(dir, 0o700)
          safe = InboundRawFiles.sanitize_attachment_filename(filename, index)
          target = (dir / "#{index}-#{safe}").expand
          target_text = target.to_s.tr("\\", "/")
          dir_text = dir.expand.to_s.tr("\\", "/").rstrip("/")
          unless target_text.starts_with?("#{dir_text}/")
            raise StoreError.new("attachment path 越出受控目录")
          end
          atomic_write(target, content, 0o600)
          {target, ::Digest::SHA256.hexdigest(content)}
        end

        def self.sanitize_attachment_filename(filename : String?, index : Int32) : String
          fallback = "attachment-#{index}.bin"
          return fallback if filename.nil? || filename.strip.empty?
          text = filename.valid_encoding? ? filename : filename.scrub
          base = text.tr("\\", "/").split('/').last? || ""
          base = base.gsub(/[\x00-\x1f\x7f]/, "")
          base = base.gsub(/[<>:"|?*]/, "_")
          base = base.gsub("..", "_")
          base = base.strip.sub(/[. ]+\z/, "")
          base = fallback if base.empty? || base == "." || base == ".."
          truncated = String.build do |io|
            used = 0
            base.each_char do |character|
              size = character.to_s.bytesize
              break if used + size > HASH_LIMIT
              io << character
              used += size
            end
          end
          truncated.empty? ? fallback : truncated
        end

        private def ensure_root! : Nil
          root_path = root
          if File.exists?(root_path) && !Dir.exists?(root_path)
            raise StoreError.new("inbound_raw 路径不是目录")
          end
          Dir.mkdir_p(root_path)
          secure_chmod(root_path, 0o700)
        end

        private def secure_chmod(path : Path, mode : Int32) : Nil
          File.chmod(path, mode)
        rescue ex : File::Error
          Log.warn { "could not set permissions on inbound_raw path: #{ex.message}" }
        end

        private def atomic_write(target : Path, content : Bytes, perm : Int32) : Nil
          dir = target.parent
          Dir.mkdir_p(dir)
          temp = dir / ".#{target.basename}.tmp.#{Process.pid}.#{Random::Secure.hex(4)}"
          begin
            File.open(temp, "wb") do |io|
              io.write(content)
              io.flush
              io.fsync
            end
            secure_chmod(temp, perm)
            File.rename(temp, target)
            secure_chmod(target, perm)
          ensure
            File.delete(temp) if File.exists?(temp)
          end
        end
      end

      # Store include 本 module 获得 inbound_raw 索引与受控文件读写入口。
      module InboundRawStoreMethods
        private INBOUND_RAW_COLUMNS =
          "event_id, session_key, channel_type, account_id, peer, bytes, sha256, path, received_at"

        def inbound_raw_files : InboundRawFiles
          InboundRawFiles.new(@path.parent)
        end

        def inbound_raw_root : Path
          inbound_raw_files.root
        end

        def inbound_raw_relative_path(event_id : String) : String
          InboundRawFiles.relative_path(event_id)
        end

        def inbound_raw_file_path(event_id : String) : Path
          inbound_raw_files.path_for(event_id)
        end

        # 写原件文件，返回相对 data_dir 的路径（目录 0700 / 文件 0600、原子替换）。
        def write_inbound_raw_file(event_id : String, content : String | Bytes) : String
          inbound_raw_files.write(event_id, content)
        end

        # 读表内相对路径（必须位于 inbound_raw/ 内）；越界抛 StoreError。
        def read_inbound_raw_file(relative_path : String) : Bytes?
          inbound_raw_files.read_relative(relative_path)
        end

        def read_inbound_raw_file_for(event_id : String) : Bytes?
          inbound_raw_files.read(event_id)
        end

        def inbound_raw_file_exists?(event_id : String) : Bool
          inbound_raw_files.exists?(event_id)
        end

        # 附件解出写入口（受控目录/文件权限）：返回 {绝对路径, sha256}。
        def write_inbound_raw_attachment(event_id : String, index : Int32,
                                         filename : String?, content : Bytes) : {Path, String}
          inbound_raw_files.write_attachment(event_id, index, filename, content)
        end

        # 由事件上下文记录索引：仅在原件文件存在时建行；同 event_id 幂等
        # （INSERT OR IGNORE，不覆盖首行）；bytes/sha256/path 均从实际文件回读。
        def record_inbound_raw(event_id : String, session_key : String, channel_type : String,
                               account_id : String, peer : String,
                               received_at : String? = nil) : Bool
          relative = inbound_raw_relative_path(event_id)
          bytes = read_inbound_raw_file(relative)
          return false if bytes.nil?
          row = InboundRawRow.new(
            event_id, session_key, channel_type, account_id, peer,
            bytes.size, ::Digest::SHA256.hexdigest(bytes),
            relative, received_at || ::Time.utc.to_rfc3339
          )
          insert_inbound_raw(row)
        end

        # 显式索引行插入（幂等：同 event_id 已存在返回 false 且不改旧行）。
        def insert_inbound_raw(row : InboundRawRow) : Bool
          result = @db.exec(
            "INSERT OR IGNORE INTO inbound_raw (#{INBOUND_RAW_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            row.event_id, row.session_key, row.channel_type, row.account_id, row.peer,
            row.bytes, row.sha256, row.path, row.received_at
          )
          result.rows_affected > 0
        end

        def inbound_raw?(event_id : String) : InboundRawRow?
          @db.query_one?(
            "SELECT #{INBOUND_RAW_COLUMNS} FROM inbound_raw WHERE event_id = ?",
            event_id
          ) { |result_set| read_inbound_raw_row(result_set) }
        end

        def inbound_raw(event_id : String) : InboundRawRow
          row = inbound_raw?(event_id)
          raise StoreError.new("unknown inbound_raw #{event_id}") if row.nil?
          row
        end

        # 当前会话最近留存（received_at 倒序；同刻 event_id 倒序稳定）。
        def inbound_raw_for_session(session_key : String, limit : Int32 = 50) : Array(InboundRawRow)
          raise StoreError.new("inbound_raw limit must be >= 0") if limit < 0
          rows = [] of InboundRawRow
          @db.query(
            "SELECT #{INBOUND_RAW_COLUMNS} FROM inbound_raw WHERE session_key = ? " \
            "ORDER BY received_at DESC, event_id DESC LIMIT ?",
            session_key, limit
          ) do |result_set|
            result_set.each { rows << read_inbound_raw_row(result_set) }
          end
          rows
        end

        def recent_inbound_raw(session_key : String, limit : Int32 = 50) : Array(InboundRawRow)
          inbound_raw_for_session(session_key, limit)
        end

        def inbound_raw_rows(session_key : String, limit : Int32 = 50) : Array(InboundRawRow)
          inbound_raw_for_session(session_key, limit)
        end

        def delete_inbound_raw(event_id : String) : Bool
          @db.exec("DELETE FROM inbound_raw WHERE event_id = ?", event_id).rows_affected > 0
        end

        def inbound_raw_count : Int64
          @db.scalar("SELECT COUNT(*) FROM inbound_raw").as(Int64)
        end

        private def read_inbound_raw_row(result_set : ::DB::ResultSet) : InboundRawRow
          InboundRawRow.new(
            result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String),
            result_set.read(String), result_set.read(Int64).to_i32, result_set.read(String), result_set.read(String),
            result_set.read(String)
          )
        end
      end
    end
  end
end
