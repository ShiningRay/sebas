require "compress/gzip"
require "compress/zip"
require "file_utils"
require "./codes"

module Sebas
  module Platform
    module Update
      # 流式安全解包（self-update.md §6，M13-WP2，E4）：
      # - 条目 ≤ MAX_ENTRIES、展开字节 ≤ MAX_EXPANDED_BYTES（边解压边累计，超限即中止）；
      # - 条目名拒绝：绝对路径、冒号（盘符 / Windows 备用数据流）、反斜杠、任何
      #   `..`/`.`/空段、控制字符、Windows 归一化面（尾随点/空格、保留设备名）；
      # - 大小写重名拒绝（case-folded 唯一）；
      # - 包根＝全部条目共享的首段目录，不要求显式目录项（部分打包工具不写）；
      # - 只创建普通文件与目录，永不创建链接：tar 按 typeflag 显式拒绝
      #   symlink/hardlink/设备/pax 扩展头；zip 的流式 local header 不带 unix
      #   属性位（Crystal `FileInfo` 不暴露 external attrs），无法判定 symlink
      #   条目——此类条目会被落成「内容为目标路径文本」的普通文件，不产生链接、
      #   无逃逸面（文档如实交代，见 spec/10-security.md §10.14）。
      module Archive
        extend self

        MAX_ENTRIES        = 512
        MAX_EXPANDED_BYTES = 384_i64 * 1024 * 1024
        TAR_BLOCK          = 512
        WINDOWS_RESERVED   = %w[con prn aux nul com1 com2 com3 com4 com5 com6 com7 com8 com9
          lpt1 lpt2 lpt3 lpt4 lpt5 lpt6 lpt7 lpt8 lpt9]

        enum Format
          TarGz
          Zip
        end

        record Extracted, files : Array(String), total_bytes : Int64, root : String?

        # 按资产文件名选格式（发布流水线产出两形态：.tar.gz / .zip）。
        def format_for(asset_name : String) : Format
          name = asset_name.downcase
          return Format::Zip if name.ends_with?(".zip")
          return Format::TarGz if name.ends_with?(".tar.gz") || name.ends_with?(".tgz")
          raise UpdateError.new(StageCode::UNSUPPORTED_ARCHIVE, "unsupported archive name #{asset_name.inspect}")
        end

        # 限额可注入（缺省契约值）：spec 用小值验证边界逻辑，避免真写 384 MiB。
        def extract(io : IO, format : Format, into : Path,
                    max_entries : Int32 = MAX_ENTRIES, max_expanded : Int64 = MAX_EXPANDED_BYTES) : Extracted
          FileUtils.mkdir_p(into)
          sink = new_sink(max_entries, max_expanded)
          extracted = case format
                      when .tar_gz?
                        Compress::Gzip::Reader.open(io) { |gzip| extract_tar(sink, gzip, into) }
                      when .zip?
                        Compress::Zip::Reader.open(io) { |reader| extract_zip(sink, reader, into) }
                      end
          extracted || raise UpdateError.new(StageCode::UNSUPPORTED_ARCHIVE, "archive reader yielded no result")
        end

        # ---- 共用安全规则 ----

        # 解包累计器：条目名集合（case-folded 重名检测）、落盘文件清单、展开字节总量。
        private class Sink
          property! seen : Set(String)
          property! files : Array(String)
          property total : Int64 = 0_i64
          getter max_entries : Int32
          getter max_expanded : Int64

          def initialize(@seen : Set(String), @files : Array(String), @total : Int64,
                         @max_entries : Int32, @max_expanded : Int64)
          end
        end

        def new_sink(max_entries : Int32, max_expanded : Int64) : Sink
          Sink.new(Set(String).new, [] of String, 0_i64, max_entries, max_expanded)
        end

        # 规范化条目名为相对路径段数组；任何不安全形态直接拒绝。
        # 冒号一并拒绝：既挡盘符（`C:`），也挡 Windows 备用数据流（`file:stream`）。
        # 尾随点/空格会被 Win32 剥掉（`sebas.` 与 `sebas` 落同一文件，绕过重名检测）；
        # 保留设备名（CON/NUL/COM1…）落到设备而非文件。两类在所有平台一律拒绝：
        # 发布包内容受控，合法文件名不该含这些形态，不为平台分叉放宽。
        private def safe_segments(raw : String) : Array(String)
          raise UpdateError.new(StageCode::UNSAFE_ARCHIVE_PATH, "empty entry name") if raw.empty?
          if forbidden_chars?(raw)
            raise UpdateError.new(StageCode::UNSAFE_ARCHIVE_PATH,
              "entry name has backslash, colon or control characters: #{raw.inspect}")
          end
          raise UpdateError.new(StageCode::UNSAFE_ARCHIVE_PATH, "absolute entry path: #{raw.inspect}") if raw.starts_with?('/')
          segments = raw.split('/')
          segments.each do |segment|
            if structural_unsafe?(segment) || windows_unsafe?(segment)
              raise UpdateError.new(StageCode::UNSAFE_ARCHIVE_PATH, "unsafe path segment in #{raw.inspect}")
            end
          end
          segments
        end

        private def forbidden_chars?(raw : String) : Bool
          raw.includes?('\\') || raw.includes?(':') || raw.includes?('\0') || raw.chars.any?(&.control?)
        end

        private def structural_unsafe?(segment : String) : Bool
          segment.empty? || segment == "." || segment == ".."
        end

        private def windows_unsafe?(segment : String) : Bool
          segment.ends_with?('.') || segment.ends_with?(' ') ||
            WINDOWS_RESERVED.includes?(segment.split('.').first.downcase)
        end

        private def register(sink : Sink, raw : String) : Array(String)
          raise UpdateError.new(StageCode::ARCHIVE_LIMIT, "more than #{sink.max_entries} entries") if sink.seen.size >= sink.max_entries
          segments = safe_segments(raw)
          folded = segments.join('/').downcase
          if sink.seen.includes?(folded)
            raise UpdateError.new(StageCode::ARCHIVE_DUPLICATE, "case-insensitive duplicate entry: #{raw.inspect}")
          end
          sink.seen.add(folded)
          segments
        end

        # 流式落盘：每写一块就累计展开字节，超限即中止（压缩炸弹边解压边累计）；
        # 结束后与声明尺寸对账（声明不可信：偏小即截断，偏大即伪装）。
        private def write_file(sink : Sink, into : Path, segments : Array(String), source : IO, declared : Int64) : Nil
          path = into
          segments.each { |segment| path = path / segment }
          FileUtils.mkdir_p(path.parent)
          buffer = Bytes.new(64 * 1024)
          written = 0_i64
          File.open(path, "wb") do |dst|
            loop do
              chunk = source.read(buffer)
              break if chunk.zero?
              written += chunk
              sink.total += chunk
              if sink.total > sink.max_expanded
                raise UpdateError.new(StageCode::ARCHIVE_LIMIT, "expanded bytes exceed #{sink.max_expanded}")
              end
              dst.write(buffer[0, chunk])
            end
          end
          if declared >= 0 && written != declared
            raise UpdateError.new(StageCode::TRUNCATED_DOWNLOAD,
              "entry #{segments.join('/')} declared #{declared} bytes, got #{written}")
          end
          sink.files << segments.join('/')
        end

        private def make_dir(sink : Sink, into : Path, segments : Array(String)) : Nil
          path = into
          segments.each { |segment| path = path / segment }
          FileUtils.mkdir_p(path)
          sink.files << segments.join('/') + "/"
        end

        private def finish(sink : Sink) : Extracted
          # 包根：非空且所有条目都落在同一首段目录之下（深度 ≥ 2）→ root；不要求
          # 显式目录条目。否则视为条目直接在顶层——包括「单根目录之外还散落顶层
          # 文件」的混合布局与多根布局，一律不当单根处理（stager 在包根检查处拒绝）。
          parts = sink.files.map(&.split('/'))
          roots = parts.map(&.first).to_set
          single_root = !parts.empty? && parts.all? { |segs| segs.size >= 2 } && roots.size == 1
          Extracted.new(sink.files, sink.total, single_root ? parts.first.first : nil)
        end

        # ---- tar（ustar / GNU 基础字段；自解析，stdlib 无 tar）----

        private def extract_tar(sink : Sink, tar : IO, into : Path) : Extracted
          zero_blocks = 0
          loop do
            header = read_exact(tar, TAR_BLOCK)
            return finish(sink) if header.nil?
            if header.all?(&.zero?)
              zero_blocks += 1
              return finish(sink) if zero_blocks == 2
              next
            end
            zero_blocks = 0
            name = tar_string(header[0, 100])
            typeflag = header[156]
            size_field = tar_string(header[124, 12])
            size = size_field.empty? ? 0_i64 : size_field.to_u64(prefix: true).to_i64
            magic = header[257, 6]
            if magic[0, 5] == "ustar".to_slice && typeflag != 'L'.ord && typeflag != 'K'.ord
              prefix = tar_string(header[345, 155])
              name = prefix.empty? ? name : "#{prefix}/#{name}"
            end
            case typeflag
            when '0'.ord, 0_u8
              segments = register(sink, name)
              write_file(sink, into, segments, BoundedIO.new(tar, size), size)
              skip_padding(tar, size)
            when '5'.ord
              name = name.rstrip('/')
              segments = register(sink, name)
              make_dir(sink, into, segments)
              skip_padding(tar, size)
            else
              raise UpdateError.new(StageCode::ARCHIVE_LINK_REJECTED,
                "tar entry #{name.inspect} has unsupported typeflag 0x#{typeflag.to_s(16)} (links/devices/extension headers are rejected)")
            end
          end
        end

        # 限制读取量的包装：tar 数据段定长，禁止越界读到下一头。
        private class BoundedIO < IO
          def initialize(@io : IO, @remaining : Int64)
            super()
          end

          def read(slice : Bytes) : Int32
            return 0 if @remaining <= 0
            want = Math.min(slice.size.to_i64, @remaining).to_i32
            n = @io.read(slice[0, want])
            @remaining -= n
            n
          end

          def write(slice : Bytes) : Nil
            raise IO::Error.new("BoundedIO is read-only")
          end
        end

        private def read_exact(io : IO, size : Int32) : Bytes?
          buffer = Bytes.new(size)
          read = 0
          while read < size
            chunk = io.read(buffer[read, size - read])
            return if chunk.zero? && read.zero?
            raise UpdateError.new(StageCode::TRUNCATED_DOWNLOAD, "archive truncated") if chunk.zero?
            read += chunk
          end
          buffer
        end

        private def skip_padding(tar : IO, size : Int64) : Nil
          pad = ((TAR_BLOCK - (size % TAR_BLOCK)) % TAR_BLOCK)
          return if pad.zero?
          read_exact(tar, pad.to_i32) || raise UpdateError.new(StageCode::TRUNCATED_DOWNLOAD, "archive truncated in padding")
        end

        # tar 字符串字段以 NUL 结尾；非法 UTF-8 字节按 scrub 处理。
        private def tar_string(bytes : Bytes) : String
          idx = bytes.index(&.zero?) || bytes.size
          String.new(bytes[0, idx]).scrub
        end

        # ---- zip ----

        private def extract_zip(sink : Sink, zip : Compress::Zip::Reader, into : Path) : Extracted
          zip.each_entry do |entry|
            name = entry.filename.rstrip('/')
            if entry.dir?
              segments = register(sink, name)
              make_dir(sink, into, segments)
              next
            end
            unless entry.file?
              raise UpdateError.new(StageCode::ARCHIVE_LINK_REJECTED, "zip entry #{name.inspect} is neither file nor directory")
            end
            segments = register(sink, name)
            # 流式 local header 在 data descriptor 模式下尺寸字段为 0（真值在
            # 中央目录，流式读不到）：0 视为「未声明」，不做对账，只靠累计限额。
            declared = entry.uncompressed_size > 0 ? entry.uncompressed_size.to_i64 : -1_i64
            write_file(sink, into, segments, entry.io, declared)
          end
          finish(sink)
        end
      end
    end
  end
end
