require "file_utils"
require "./manifest"
require "./zip"

# `.sebas-plugin` 包格式（M3-WP6，#18；§12.6）：包根白名单、路径安全、
# 体积限额与 manifest 解析。扩展名不是安全边界——身份只来自 manifest。
#
# 白名单（§12.6 首版包根）：manifest.json 与 plugin.rb 必需，README.md
# 可选，其余一律拒绝（额外套件/子目录/绝对路径/`..` 穿越/符号链接/
# 重解析点/大小写冲突/重复条目）。防压缩炸弹的限额校验在 Zip 层随解压
# 流式执行，本层只把白名单与限额传下去。
module Sebas
  module Plugins
    class PackageError < ::Exception; end

    module Package
      extend self

      WHITELIST      = %w[manifest.json plugin.rb README.md]
      REQUIRED       = %w[manifest.json plugin.rb]
      MANIFEST_ENTRY = "manifest.json"

      # 包级安全校验：中央目录扫描（符号链接/重复/大小写冲突/白名单外
      # 名字/路径形态）全部在解压前判定。返回扫描到的合法名字数组。
      # ameba:disable Metrics/CyclomaticComplexity — 包安全校验闭集，每条拒绝规则一个分支
      def validate_names(path : String | Path, limits : Zip::Limits = Zip::Limits.new) : Array(String)
        scanned = Zip.scan(path)
        raise PackageError.new("entry count #{scanned.size} exceeds #{limits.max_entries}") if scanned.size > limits.max_entries
        seen_lower = Set(String).new
        scanned.each do |entry|
          name = entry.name
          raise PackageError.new("symlink/reparse entry rejected: #{name.inspect}") if entry.symlink
          raise PackageError.new("directory entry rejected: #{name.inspect}") if entry.directory
          raise PackageError.new("absolute path rejected: #{name.inspect}") if name.starts_with?('/') || name.starts_with?('\\')
          raise PackageError.new("path traversal rejected: #{name.inspect}") if name.includes?("..")
          raise PackageError.new("path separator rejected: #{name.inspect}") if name.includes?('\\')
          # 白名单大小写变体（PLUGIN.RB 之于 plugin.rb）优先按大小写变体
          # 拒绝——大小写不敏感文件系统上它是同一文件的双重条目。
          if !WHITELIST.includes?(name) && WHITELIST.any? { |whitelisted| whitelisted.downcase == name.downcase }
            raise PackageError.new("case variant of whitelisted entry rejected: #{name.inspect}")
          end
          raise PackageError.new("extra entry rejected (whitelist is #{WHITELIST.join(", ")}): #{name.inspect}") unless WHITELIST.includes?(name)
          lower = name.downcase
          raise PackageError.new("case-conflict/duplicate entry: #{name.inspect}") if seen_lower.includes?(lower)
          seen_lower << lower
        end
        REQUIRED.each do |req|
          raise PackageError.new("missing required entry: #{req}") unless seen_lower.includes?(req)
        end
        scanned.map(&.name)
      end

      # 解析包内 manifest（fail-closed 复用 Manifest.parse 的全部校验）。
      def read_manifest(path : String | Path) : Manifest
        manifest_text = entry_body(path, MANIFEST_ENTRY)
        Manifest.parse(manifest_text)
      rescue ManifestError
        raise PackageError.new("invalid manifest.json")
      end

      # 单条目内容（限 manifest 读取等小文件；读取本身仍走流式限额）。
      def entry_body(path : String | Path, name : String,
                     limits : Zip::Limits = Zip::Limits.new) : String
        buffer = IO::Memory.new
        Zip.extract_streaming(path, [name], limits) do |entry, input|
          IO.copy(input, buffer) if entry == name
        end
        buffer.to_s
      end

      # 解压全部白名单文件到 staging 目录（流式：字节超限即中止抛错，
      # 调用方负责清理 staging——失败不留半成品版本目录）。
      def extract_to(path : String | Path, dir : Path,
                     limits : Zip::Limits = Zip::Limits.new) : Array(String)
        names = validate_names(path, limits)
        FileUtils.mkdir_p(dir)
        extracted = [] of String
        Zip.extract_streaming(path, names, limits) do |entry, input|
          target = dir / entry
          File.open(target, "wb") do |out_io|
            IO.copy(input, out_io)
          end
          extracted << entry
        end
        extracted
      end

      # pack：只收录白名单文件（§12.6：禁止包安装脚本、post-install hook、
      # 包内原生扩展与自动依赖解析）。目录里缺必需文件或混入白名单外文件
      # 都拒绝——pack 是离线开发命令，产物不携带任何执行期逻辑。
      def pack(dir : Path, output_path : String | Path,
               limits : Zip::Limits = Zip::Limits.new) : {String, String}
        raise PackageError.new("source dir not found: #{dir}") unless Dir.exists?(dir)
        present = Dir.children(dir).sort
        REQUIRED.each do |req|
          raise PackageError.new("missing required file: #{req}") unless present.includes?(req)
        end
        extra = present.reject { |file_name| WHITELIST.includes?(file_name) }
        raise PackageError.new("non-whitelist files rejected: #{extra.join(", ").inspect}") unless extra.empty?
        manifest_text = File.read(dir / MANIFEST_ENTRY)
        manifest = Manifest.parse(manifest_text)
        files = present.compact_map do |file_name|
          bytes = File.read(dir / file_name).to_slice
          {file_name, bytes}
        end
        total = files.sum { |(_, bytes)| bytes.size }
        raise PackageError.new("package exceeds #{limits.max_total_uncompressed}B") if total > limits.max_total_uncompressed
        Zip.pack(output_path, files)
        {manifest.id, manifest.version}
      end
    end
  end
end
