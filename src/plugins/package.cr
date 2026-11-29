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
      # 名字/路径形态）全部在解压前判定。multi_file=true（manifest 声明
      # multi-file-v1，演进 P1 #25）时白名单扩展为 lib/**/*.rb——仅 .rb，
      # 其余扩展名/位置仍拒绝。返回扫描到的合法名字数组。
      # ameba:disable Metrics/CyclomaticComplexity — 包安全校验闭集，每条拒绝规则一个分支
      def validate_names(path : String | Path, limits : Zip::Limits = Zip::Limits.new,
                         multi_file : Bool = false) : Array(String)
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
          raise PackageError.new("dot segment rejected: #{name.inspect}") if name.split("/").includes?(".")
          # 白名单大小写变体（PLUGIN.RB 之于 plugin.rb）优先按大小写变体
          # 拒绝——大小写不敏感文件系统上它是同一文件的双重条目。
          if !WHITELIST.includes?(name) && WHITELIST.any? { |whitelisted| whitelisted.downcase == name.downcase }
            raise PackageError.new("case variant of whitelisted entry rejected: #{name.inspect}")
          end
          allowed = WHITELIST.includes?(name) ||
                    (multi_file && lib_rb?(name))
          raise PackageError.new("extra entry rejected (whitelist is manifest.json, plugin.rb, README.md#{", lib/**/*.rb" if multi_file}): #{name.inspect}") unless allowed
          lower = name.downcase
          raise PackageError.new("case-conflict/duplicate entry: #{name.inspect}") if seen_lower.includes?(lower)
          seen_lower << lower
        end
        REQUIRED.each do |req|
          raise PackageError.new("missing required entry: #{req}") unless seen_lower.includes?(req)
        end
        scanned.map(&.name)
      end

      # lib/**/*.rb 判定：必须 lib/ 前缀、.rb 结尾（lib/x.txt、lib/x.rb.bak
      # 拒绝；嵌套子目录 lib/a/b.rb 允许；无前导点文件）。
      def lib_rb?(name : String) : Bool
        return false unless name.starts_with?("lib/")
        return false unless name.ends_with?(".rb")
        Path[name].parts.size >= 2
      end

      # 解析包内 manifest（fail-closed 复用 Manifest.parse 的全部校验）。
      def read_manifest(path : String | Path) : Manifest
        manifest_text = entry_body(path, MANIFEST_ENTRY)
        Manifest.parse(manifest_text)
      rescue ManifestError
        raise PackageError.new("invalid manifest.json")
      end

      # 单条目内容（限 manifest 读取等小文件；读取本身仍走流式限额）。
      # 开发目录的可打包文件清单（含 lib/ 递归；排除点开头目录/文件）。
      private def collect_packable(dir : Path) : Array(String)
        acc = [] of String
        walk_packable(dir, dir, acc)
        acc.sort
      end

      private def walk_packable(root : Path, dir : Path, acc : Array(String)) : Nil
        Dir.each_child(dir.to_s) do |child|
          p = dir / child
          # 符号链接拒绝（CWE-59，#324 九轮）：Dir.exists?/File.file? 均跟随
          # 链接，指向包外的内容会以普通条目进包（打包输出无链接元数据，
          # 安装期 entry.symlink 检查覆盖不到）——遍历时即拒
          raise PackageError.new("symlink rejected: #{p.relative_to(root).to_s.inspect}") if File.symlink?(p)
          if Dir.exists?(p)
            next if child.starts_with?(".")
            walk_packable(root, p, acc)
          elsif File.file?(p) && !child.starts_with?(".")
            # 键 posix 化：Windows relative_to 输出反斜杠会错位白名单判定
            acc << p.relative_to(root).to_s.gsub('\\', "/")
          end
        end
      end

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
                     limits : Zip::Limits = Zip::Limits.new,
                     multi_file : Bool = false) : Array(String)
        names = validate_names(path, limits, multi_file: multi_file)
        FileUtils.mkdir_p(dir)
        extracted = [] of String
        Zip.extract_streaming(path, names, limits) do |entry, input|
          target = dir / entry
          FileUtils.mkdir_p(target.parent)
          File.open(target, "wb") do |out_io|
            IO.copy(input, out_io)
          end
          extracted << entry
        end
        extracted
      end

      # pack：只收录白名单文件（§12.6/演进 P1 §2.3：开发仓库的 spec/、
      # examples/ 不进包；禁止包安装脚本、post-install hook、包内原生
      # 扩展与自动依赖解析）。目录里缺必需文件或混入白名单外文件都拒绝
      # ——pack 是离线开发命令，产物不携带任何执行期逻辑。
      # ameba:disable Metrics/CyclomaticComplexity — 打包闸闭集，分支即语义
      def pack(dir : Path, output_path : String | Path,
               limits : Zip::Limits = Zip::Limits.new) : {String, String}
        raise PackageError.new("source dir not found: #{dir}") unless Dir.exists?(dir)
        present = collect_packable(dir)
        REQUIRED.each do |req|
          raise PackageError.new("missing required file: #{req}") unless present.includes?(req)
        end
        manifest_text = File.read(dir / MANIFEST_ENTRY)
        manifest = Manifest.parse(manifest_text)
        multi_file = (manifest.features || [] of String).includes?(MultiFile::MULTI_FILE_FEATURE)
        # 未知特性在 pack 期即拒绝（否则产物对所有宿主都不可用，开发者
        # 要到安装期才发现错误）
        unknown_features = (manifest.features || [] of String) - MultiFile::SUPPORTED_FEATURES
        raise PackageError.new("unsupported package features: #{unknown_features.join(", ")}") if unknown_features.present?
        # §2.4：开发目录出现 lib/ 但 manifest 未声明多文件特性 → 拒绝打包
        # （静默丢弃 lib 后只执行入口 = 旧宿主忽略 lib 的禁止语义）
        if !multi_file && present.any? { |candidate| lib_rb?(candidate) }
          raise PackageError.new("lib/ present but manifest.features does not declare #{MultiFile::MULTI_FILE_FEATURE.inspect}; bump features (§2.4)")
        end
        # 开发目录合法存在（§2.3）：spec/、examples/ 留在仓库、不进包；
        # 除白名单/lib(rb)/开发目录之外的内容才拒绝
        dev_only = ->(file_name : String) { file_name.starts_with?("spec/") || file_name.starts_with?("examples/") }
        unknown = present.reject do |file_name|
          WHITELIST.includes?(file_name) || dev_only.call(file_name) ||
            (multi_file && lib_rb?(file_name))
        end
        raise PackageError.new("non-whitelist files rejected: #{unknown.join(", ").inspect}") unless unknown.empty?
        packable = present.select do |file_name|
          next true if WHITELIST.includes?(file_name)
          next false unless multi_file
          lib_rb?(file_name)
        end
        # 条目数限额在打包侧同样强制：生成的包不会因超限而无法通过校验
        raise PackageError.new("entry count #{packable.size} exceeds #{limits.max_entries}") if packable.size > limits.max_entries
        files = packable.sort.map do |file_name|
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
