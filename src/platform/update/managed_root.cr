require "json"
require "./codes"
require "./version"
require "./state_store"

module Sebas
  module Platform
    module Update
      # 受管安装根与登记标记（self-update.md §4，E1）：
      # 把「受管安装」变成可判定的运行时事实——根解析、install.json 闭集标记、
      # 逐条资格检查。任一不满足即以明确拒绝码失败；本文件只做判定，不做安装。
      module ManagedRoot
        extend self

        MARKER_SCHEMA_VERSION = 1
        MARKER_PROTOCOL       = 1

        class InstallMarker
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter schema_version : Int32
          getter install_id : String
          getter root_kind : String
          getter protocol : Int32
          getter created_at : String

          def initialize(@schema_version, @install_id, @root_kind, @protocol, @created_at)
          end
        end

        # 根解析（§4.1）：`SEBAS_MANAGED_ROOT` 非空白取其值（须为绝对路径，测试
        # 注入 env）；缺省 `<home>/managed`。home 由调用方传 `HomeResolver` 结果。
        def resolve(env : Hash(String, String)? = nil, home : Path? = nil) : Path
          get = ->(key : String) { env ? env[key]? : ENV[key]? }
          if raw = get.call("SEBAS_MANAGED_ROOT")
            raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
              "SEBAS_MANAGED_ROOT must be an absolute path") unless Path[raw].absolute?
            Path[raw]
          else
            hd = home || raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
              "managed root requires a resolved app home")
            hd / "managed"
          end
        end

        # 读并校验登记标记（字段闭集 + 值闭集）：
        # - 文件缺失 → unmanaged_install（未登记目录 / 源码 checkout）
        # - 非法 JSON / 未知键 / 缺字段 → unmanaged_install（不是可判定的登记）
        # - schema_version / protocol / root_kind 不符 → unsupported_install
        # created_at 只保留原文不解析时间格式（登记事实，不参与调度判定）。
        def load_marker(root : Path) : InstallMarker
          path = root / "install.json"
          raise UpdateError.new(RejectionCode::UNMANAGED_INSTALL,
            "managed install marker not found: #{path}") unless File.file?(path)
          raw = File.read(path)
          marker = begin
            InstallMarker.from_json(raw)
          rescue JSON::ParseException | JSON::SerializableError
            raise UpdateError.new(RejectionCode::UNMANAGED_INSTALL,
              "install.json is not a valid closed-set marker: #{path}")
          end
          unless marker.schema_version == MARKER_SCHEMA_VERSION && marker.protocol == MARKER_PROTOCOL
            raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
              "install.json schema_version/protocol not supported: #{marker.schema_version}/#{marker.protocol}")
          end
          unless marker.root_kind == "user"
            raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
              "install.json root_kind must be \"user\" (got #{marker.root_kind.inspect})")
          end
          raise UpdateError.new(RejectionCode::UNMANAGED_INSTALL,
            "install.json install_id must be non-empty") if marker.install_id.strip.empty?
          marker
        end

        # 资格逐条检查（§4.1 顺序固定，先到先拒）。exec_path 可注入（默认
        # `Process.executable_path`）；current 可注入（缺省读 updates/current.json）。
        # 通过即返回 InstallMarker；失败抛 UpdateError（码为断言口径）。
        def verify_installable(root : Path, exec_path : String? = nil,
                               current : StateStore::CurrentState? = nil) : InstallMarker
          marker = load_marker(root)
          # POSIX 权限：受管根与标记不得 group/world-writable；Windows 不伪造
          # ACL 校验（§4.1 口径原样落地）。
          {% if flag?(:unix) %}
            [root, root / "install.json"].each do |path|
              next unless File.exists?(path)
              mode = File.info(path).permissions
              unless (mode.value & 0o022).zero?
                raise UpdateError.new(RejectionCode::INSECURE_PERMISSIONS,
                  "#{path} must not be group/world-writable (mode #{mode.value.to_s(8)})")
              end
            end
          {% end %}
          # 运行可执行文件必须规范化后位于 <managed-root>/versions/<semver>/：
          # 源码 checkout、未登记目录、手工放置的二进制一律 unsupported_install。
          # 双侧规范化（macOS /var→/private/var 符号链接会让未规范化的根与
          # 可执行文件错配）。比较前把两侧归一为可比形态：Crystal 1.22 的
          # File::SEPARATOR 在 Windows 上也是 '/'，而 Path#to_s / realpath 输出
          # '\'——直接拼前缀会得到混合分隔符永远不匹配（CI windows 实测）。
          exe = exec_path || Process.executable_path ||
                raise(UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
                  "cannot resolve running executable path"))
          raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
            "running executable does not exist: #{exe}") unless File.file?(exe)
          exe = resolve_real(Path[exe])
          raise UpdateError.new(RejectionCode::UNMANAGED_INSTALL,
            "managed root does not exist: #{root}") unless Dir.exists?(root)
          root_real = resolve_real(Path[root])
          versions_dir = comparable(Path[root_real, "versions"].to_s) + "/"
          exe_cmp = comparable(exe)
          raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
            "running executable #{exe} is not under #{versions_dir}<semver>/") unless exe_cmp.starts_with?(versions_dir)
          rel = exe_cmp[versions_dir.size..]
          segments = rel.split('/')
          raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
            "running executable #{exe} must live in versions/<semver>/ (got #{rel.inspect})") unless segments.size >= 2
          begin
            SemVer.parse(segments.first)
          rescue SemVer::BadVersionError
            raise UpdateError.new(RejectionCode::UNSUPPORTED_INSTALL,
              "running executable #{exe} lives in a non-semver version directory: #{segments.first.inspect}")
          end
          # current.json 存在且 install_id 一致：缺 current 由调用方注入或读盘。
          current = current || StateStore.read_current(root)
          unless current
            raise UpdateError.new(RejectionCode::UNMANAGED_INSTALL,
              "updates/current.json missing (install not registered as current)")
          end
          unless current.install_id == marker.install_id
            raise UpdateError.new(RejectionCode::STATE_CORRUPT,
              "updates/current.json install_id does not match install.json")
          end
          marker
        end

        # 规范化单侧：realpath 优先（POSIX 消符号链接；Windows 走
        # GetFullPathNameW，不展开短名、不改大小写）；失败退回 expand（保留
        # 绝对化语义）。调用前已做存在性判定。
        private def self.resolve_real(path : Path) : String
          File.realpath(path)
        rescue File::Error
          Path[path].expand.to_s
        end

        # 跨平台可比形态（内部助手，公开供 spec 与后续包复用；只用于前缀/分段
        # 比较，不用于展示或落盘）：
        # - 仅 Windows 把 '\' 归为 '/'——POSIX 上 '\' 是合法文件名字符，不得改写；
        # - 折叠所有连续 '/'（正则单次扫描，3+ 连续也折净；两平台均视连续分隔符
        #   等价于单个），但保留前导 '//'（Windows UNC 与 POSIX 实现定义前缀）；
        # - Windows 文件系统不区分大小写，另折叠大小写。
        def comparable(path : String) : String
          # 注意：宏分支内声明的局部变量块外不可见，故用内联表达式赋值。
          norm = {% if flag?(:windows) %} path.tr("\\", "/") {% else %} path {% end %}
          lead = norm.starts_with?("//") ? "//" : ""
          result = lead + norm[lead.size..].gsub(%r{/+}, "/")
          {% if flag?(:windows) %}
            result = result.downcase
          {% end %}
          result
        end
      end
    end
  end
end
