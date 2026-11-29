require "json"
require "semantic_version"

# 受控多文件包（M4x 演进 P1，#25；plugin-evolution.md §二）。
#
# `plugin.rb` 仍是唯一注册入口；`lib/**/*.rb` 承担纯业务逻辑。安全模型：
# - 加载白名单：包根仅 manifest.json/plugin.rb/README.md/lib/**/*.rb，
#   且必须由 manifest.features 显式声明 "multi-file-v1"（§2.4：不能由
#   安装器按是否出现 lib/ 静默猜测）。
# - require_relative 只允许字面量静态可解析；规范化后必须留在包根内。
# - 拒绝绝对路径、.. 穿越、动态参数（非字面量）、裸 require、load、
#   eval——插件代码不得自行加载/求值任何东西。
# - 安装期静态依赖闭包可见（§2.5）：从 plugin.rb 出发 BFS，缺失/成环
#   即拒绝；运行时由宿主按闭包序内联，插件代码无运行时文件读取。
module Sebas
  module Plugins
    class MultiFileError < ::Exception; end

    module MultiFile
      extend self

      # 相对键统一 posix 化：闭包/白名单的键空间是逻辑相对路径（zip CEN
      # 名与 spec Hash 均为正斜杠），Windows Path#normalize 输出的反斜杠
      # 会与键空间错位（#324 windows CI 实证）。
      def posix_key(path : String) : String
        path.gsub('\\', '/')
      end

      SUPPORTED_FEATURES = ["multi-file-v1"]
      MULTI_FILE_FEATURE = "multi-file-v1"
      LIB_DIR            = "lib"
      ENTRY              = "plugin.rb"

      record Violation, file : String, line : Int32, message : String do
        def to_s : String
          "#{file}:#{line}: #{message}"
        end
      end

      record Requires,
        relative : Array(String),
        violations : Array(Violation) do
        def ok? : Bool
          violations.empty?
        end
      end

      # manifest.features 校验（§2.4）：出现 lib/ 必须显式声明多文件特性；
      # 声明了宿主不支持的特性即 fail-closed（旧宿主不得忽略 lib/）。
      def validate_features(manifest_features : Array(String)?, has_lib : Bool) : Nil
        unknown = (manifest_features || [] of String) - SUPPORTED_FEATURES
        raise MultiFileError.new("unsupported package features: #{unknown.join(", ")}") if unknown.present?
        if has_lib && !(manifest_features || [] of String).includes?(MULTI_FILE_FEATURE)
          raise MultiFileError.new("lib/ present but manifest.features does not declare #{MULTI_FILE_FEATURE.inspect}; silent multi-file guessing is forbidden (§2.4)")
        end
      end

      # 静态解析单个文件的 require_relative：只认字面量字符串参数；
      # 非字面量（变量/拼接/插值）与裸 require / load / eval 一律记违规。
      # 逐行扫描（不做语法树）——本模块只处理「受控白名单」级别，语法级
      # 裁决交给 mruby 解析冒烟。
      def parse_requires(source : String, file_name : String) : Requires
        relative = [] of String
        violations = [] of Violation
        source.each_line.with_index(1) do |line_text, line_number|
          stripped = line_text.strip
          stripped = stripped.sub(/\A#/, "#") # 整行注释保留原样但下方正则不会命中注释行首 require？会命中——显式跳过纯注释行
          next if stripped.starts_with?("#")
          if match = stripped.match(/\Arequire_relative\s+(["'])(.+?)\1\s*\z/)
            relative << match[2]
            next
          end
          if stripped.match(/\Arequire_relative\b/)
            violations << Violation.new(file_name, line_number, "require_relative with non-literal argument is forbidden")
            next
          end
          if stripped.match(/\Arequire\b/)
            violations << Violation.new(file_name, line_number, "bare require is forbidden (stdlib access is enumerated by the runner, §2.2)")
          end
          if stripped.match(/\Aload\b/)
            violations << Violation.new(file_name, line_number, "load is forbidden (§2.2)")
          end
          if stripped.match(/\Aeval\b/) || stripped.match(/\bKernel\.eval\b/)
            violations << Violation.new(file_name, line_number, "eval is forbidden (§2.2)")
          end
        end
        Requires.new(relative: relative, violations: violations)
      end

      # require_relative 目标解析：相对「引用文件所在目录」解析并规范化，
      # 必须留在包根内（相对引用自己 lib/ 之外即拒绝）。返回包内相对路径
      # （如 lib/ranking.rb）；解析失败（越界/绝对路径）抛 MultiFileError。
      def resolve_require(requiring_file : String, target : String,
                          root : Path) : String
        raise MultiFileError.new("#{requiring_file}: absolute require path forbidden: #{target.inspect}") if target.starts_with?("/")
        combined = Path[posix_key(requiring_file)].parent / target
        # Ruby require_relative 语义：无扩展名时补 .rb
        normalized = if combined.normalize.to_s.ends_with?(".rb")
                       combined.normalize
                     else
                       Path[combined.normalize.to_s + ".rb"]
                     end
        # 键 posix 化：Windows Path#normalize 输出反斜杠，会与闭包/白名单
        # 的正斜杠键空间错位（#324 windows CI 实证）
        root_s = posix_key(root.to_s)
        norm_s = posix_key(normalized.to_s)
        # 根为 "."（包根相对键空间）时不做前缀限定，只禁越界与绝对
        ok = if root_s == "." || root_s.empty?
               !norm_s.starts_with?("..") && !norm_s.starts_with?("/")
             else
               norm_s.starts_with?(root_s + "/") || norm_s == root_s
             end
        raise MultiFileError.new("#{requiring_file}: require escapes package root: #{target.inspect}") unless ok
        norm_s
      end

      # 静态依赖闭包（§2.5）：从入口出发按 require_relative BFS，返回
      # 拓扑序文件列表（被依赖者在前；顺序不稳定时按名称稳定排序兜底）。
      # 缺失文件 / 成环 / 违规即抛 MultiFileError（fail-closed）。
      def closure(files : Hash(String, String), entry : String,
                  root : Path) : Array(String)
        raise MultiFileError.new("entry #{entry.inspect} missing from package") unless files[entry]?
        order = [] of String
        visited = Set(String).new
        visiting = Set(String).new
        visit(entry, files, root, order, visited, visiting)
        order
      end

      private def visit(file_name : String, files : Hash(String, String), root : Path,
                        order : Array(String), visited : Set(String), visiting : Set(String)) : Nil
        return if visited.includes?(file_name)
        raise MultiFileError.new("require cycle detected at #{file_name.inspect}") if visiting.includes?(file_name)
        visiting << file_name
        reqs = parse_requires(files[file_name], file_name)
        raise MultiFileError.new(reqs.violations.map(&.to_s).join("; ")) unless reqs.ok?
        reqs.relative.each do |target|
          resolved = resolve_require(file_name, target, root)
          raise MultiFileError.new("#{file_name}: require target missing from package: #{resolved.inspect}") unless files[resolved]?
          visit(resolved, files, root, order, visited, visiting)
        end
        visiting.delete(file_name)
        visited << file_name
        order << file_name
      end

      # 合成前剥离入口的 require_relative 行：依赖已由宿主按闭包序内联，
      # mruby 侧无 require_relative 语义。
      def strip_requires(source : String) : String
        # 只剥「字面量加载语句」（与 parse_requires 同口径）：同前缀的
        # 变量赋值（require_relative_options = 1）不是加载语句，必须保留
        source.lines.reject(&.strip.match(/\Arequire_relative\s+["']/)).join("\n") + "\n"
      end
    end
  end
end
