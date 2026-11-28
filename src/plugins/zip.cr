require "compress/zip"

# `.sebas-plugin` 的 ZIP 安全读写层（M3-WP6，#18；§12.6）。解压与打包
# 用 stdlib `Compress::Zip`，本层补齐三件 stdlib 不提供的安全语义：
#
# 1. **中央目录安全扫描**（`Scanner.scan`）：stdlib 的 FileInfo 丢弃了
#    external file attributes，符号链接（unix 高位 S_IFLNK）无法判定；
#    自写紧凑 CEN 遍历拿文件名/符号链接/声明尺寸，供白名单校验在解压前
#    拒绝越界包。
# 2. **流式限额**（`extract_streaming`）：防压缩炸弹的限额必须「随解压
#    流式执行」（§12.6：边解压边累计未压缩字节数与条目数，超限立即中止，
#    不得先完整解压再校验）——stdlib 的 entry IO 本身流式解压，这里逐块
#    搬运并计数，超限即抛（调用方负责清理 staging）。CRC 由 stdlib 的
#    ChecksumReader 在读到 EOF 时校验（verify: crc32）。
# 3. **打包**（`pack`）：白名单三文件的 DEFLATE 产物。
module Sebas
  module Plugins
    class ZipError < ::Exception; end

    module Zip
      extend self

      # unix 模式高 16 位：S_IFLNK（符号链接/重解析点标记）
      private S_IFLNK  =      0o120000
      private CEN_SIG  = 0x02014b50u32
      private EOCD_SIG = 0x06054b50u32

      # 解压限额（§12.6：限额实现时固定并测试）。包根只允许三个白名单
      # 文件，条目/体积上限远小于通用压缩包场景。
      struct Limits
        MAX_ENTRIES            = 8
        MAX_TOTAL_UNCOMPRESSED = 16i64 * 1024 * 1024
        MAX_FILE_UNCOMPRESSED  = 8i64 * 1024 * 1024

        getter max_entries : Int32
        getter max_total_uncompressed : Int64
        getter max_file_uncompressed : Int64

        def initialize(@max_entries : Int32 = MAX_ENTRIES,
                       @max_total_uncompressed : Int64 = MAX_TOTAL_UNCOMPRESSED,
                       @max_file_uncompressed : Int64 = MAX_FILE_UNCOMPRESSED)
        end
      end

      record ScannedEntry,
        name : String,
        symlink : Bool,
        directory : Bool,
        declared_size : Int64

      # 中央目录安全扫描：EOCD 尾部回扫 → CEN 区逐条目取文件名、
      # external attrs（符号链接判定）与声明未压缩尺寸。仅支持常规
      # 单磁盘无 ZIP64 包——`.sebas-plugin` 白名单产物天然满足，
      # 越界字段一律 ZipError（fail-closed）。
      def scan(path : String | Path) : Array(ScannedEntry)
        File.open(path) do |io|
          size = io.size
          raise ZipError.new("zip too small: #{size}B") if size < 22
          eocd = find_eocd(io, size)
          io.seek(eocd + 8)
          io.read_bytes(UInt16, IO::ByteFormat::LittleEndian) # 本磁盘条目数
          count = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian).to_i32
          io.read_bytes(Int32, IO::ByteFormat::LittleEndian) # cen_size（未用）
          cen_offset = io.read_bytes(Int32, IO::ByteFormat::LittleEndian).to_i64
          raise ZipError.new("entry count #{count} exceeds limit") if count > 64
          entries = [] of ScannedEntry
          io.seek(cen_offset)
          count.times do
            raise ZipError.new("bad central signature") unless io.read_bytes(UInt32, IO::ByteFormat::LittleEndian) == CEN_SIG
            # 布局：made(2) needed(2) flags(2) method(2) time(2) date(2)
            # crc(4) csize(4) usize(4) nlen(2) elen(2) clen(2) disk(2)
            # iattr(2) eattr(4) offset(4) name。读完 sig 后 pos=4，
            # +20 落到 usize；clen 之后 +4 跳过 disk+iattr 读 eattr，
            # 再 +4 跳过 offset 读名字。
            io.seek(io.pos + 20)
            usize = io.read_bytes(Int32, IO::ByteFormat::LittleEndian).to_i64
            nlen = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian).to_i32
            elen = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian).to_i32
            clen = io.read_bytes(UInt16, IO::ByteFormat::LittleEndian).to_i32
            io.seek(io.pos + 4) # disk start + internal attrs
            external = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
            io.seek(io.pos + 4) # local header offset
            name = io.read_string(nlen)
            io.seek(io.pos + elen + clen)
            entries << ScannedEntry.new(
              name: name,
              symlink: (external >> 16) & 0o170000 == S_IFLNK,
              directory: name.ends_with?("/"),
              declared_size: usize)
          end
          entries
        end
      end

      # 流式解压并限额。对每个条目：白名单外的名字直接拒；块级搬运累计
      # 实际字节（条目/总量双限额），超限即 ZipError 中止。CRC 与解压由
      # stdlib 承担。块回调按条目先后触发，调用方把字节写入 staging。
      def extract_streaming(path : String | Path, names : Array(String),
                            limits : Limits = Limits.new,
                            & : String, IO -> Nil) : Nil
        scanned = scan(path)
        raise ZipError.new("entry count #{scanned.size} exceeds #{limits.max_entries}") if scanned.size > limits.max_entries
        Compress::Zip::File.open(path) do |zip|
          total = 0i64
          scanned.each do |entry|
            name = entry.name
            # 未请求的条目跳过（整包白名单与安全拒绝由 validate_names 在
            # 解压前把守；这里只对请求条目做流式限额搬运）。
            next unless names.includes?(name)
            raise ZipError.new("symlink entry rejected: #{name}") if entry.symlink
            raise ZipError.new("directory entry rejected: #{name}") if entry.directory
            raise ZipError.new("declared size #{entry.declared_size}B exceeds #{limits.max_file_uncompressed}B: #{name}") if entry.declared_size > limits.max_file_uncompressed
            buf = Bytes.new(64 * 1024)
            file_bytes = 0i64
            zip[name].open do |input|
              loop do
                n = input.read(buf)
                break if n.zero?
                file_bytes += n
                total += n
                raise ZipError.new("zip bomb guard: #{name} exceeds #{limits.max_file_uncompressed}B") if file_bytes > limits.max_file_uncompressed
                raise ZipError.new("zip bomb guard: total exceeds #{limits.max_total_uncompressed}B") if total > limits.max_total_uncompressed
                yield name, LimitedBody.new(buf[0, n])
              end
            end
          end
        end
      end

      # 打包白名单文件（全部 DEFLATE；stdlib Writer）。
      def pack(path : String | Path, files : Array({String, Bytes})) : Nil
        Compress::Zip::Writer.open(path) do |zip|
          files.each do |name, bytes|
            zip.add(name, bytes)
          end
        end
      end

      private def find_eocd(io : IO, size : Int64) : Int64
        scan_end = {size - 22, 65_536 + 22}.min
        buf = Bytes.new(4)
        pos = scan_end
        while pos >= 0
          io.seek(pos)
          io.read_fully(buf)
          return pos.to_i64 if buf == EOCD_SIG_BYTES
          pos -= 1
        end
        raise ZipError.new("end of central directory not found")
      end

      private EOCD_SIG_BYTES = Bytes[0x50, 0x4b, 0x05, 0x06]

      # 只读内存切片 IO：把已解压块交给调用方（staging 写入按块进行，
      # 不在内存攒整个文件——大文件同样流式落盘）。
      private class LimitedBody < IO
        def initialize(@slice : Bytes)
          @pos = 0
        end

        def read(slice : Bytes) : Int32
          return 0 if @pos >= @slice.size
          n = Math.min(slice.size, @slice.size - @pos)
          slice[0, n].copy_from(@slice[@pos, n])
          @pos += n
          n.to_i32
        end

        def write(slice : Bytes) : Nil
          raise IO::Error.new("read-only")
        end
      end
    end
  end
end
