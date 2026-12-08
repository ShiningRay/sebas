require "file_utils"
require "./win_reparse"

# 技能库路径守卫（M7.4-WP2，#445）：把「模型给的路径」收敛成「库内绝对路径」。
#
# 单独成文件的两个理由：
# 1. 这是本卡唯一的安全边界，需要能被单独读、单独复审——混在 500 行的 Manager
#    里，复审时最容易被跳过；
# 2. 单文件体量纪律（≤400 行）。
#
# 由 Manager include，方法内用 @root。
module Sebas
  module Agents
    module Skills
      module ManagePaths
        # 技能目录：名称已过 name_error（不含分隔符/上跳），再解析层复核一次。
        private def skill_dir(name : String) : Path
          ensure_name(name)
          dir = @root / name
          assert_within_root(dir)
          dir
        end

        # `references/` 下的目标文件：必须相对、不带 `..`、只允许 references/ 前缀，
        # 且解析后仍在技能目录内。
        private def reference_path(dir : Path, relative : String) : Path
          raise ManageError.new("reference path must be relative") if relative.starts_with?("/") || relative.starts_with?("\\")
          raise ManageError.new("reference path must not contain '..'") if relative.split(%r{[/\\]}).includes?("..")
          raise ManageError.new("reference path must be a Windows drive path") if relative =~ /^[a-zA-Z]:/
          normalized = relative.lstrip('/')
          unless normalized.starts_with?("references/")
            raise ManageError.new("reference path must live under references/ (got '#{relative}')")
          end
          target = dir / normalized
          assert_within(dir, target)
          target
        end

        private def assert_within_root(path : Path) : Nil
          assert_within(@root, path)
        end

        # 解析层校验：目标必须落在 base 内。
        #
        # **不能只对父目录取 realpath**：Crystal 1.22 在 Windows 上 `File.realpath`
        # 只解析末组件的 `IO_REPARSE_TAG_SYMLINK`，**不解析 junction**
        # （`MOUNT_POINT`，恰恰是不需要管理员特权就能创建的那种），也不解析路径
        # 中间的链接。实测：`mklink /J <root>/triage/references <库外>` 之后
        # `File.realpath` 原样返回词法路径，写进去就落到库外了。
        #
        # 改用仓库里已有的两层法（`lifecycle.cr` / `session_query.cr` 同款）：
        # 词法 `expand_path` 拦 `../`（CWE-22）；再取**最深已存在祖先**的
        # realpath、把不存在的尾部词法段回拼后比较（CWE-59）。不存在的段没有
        # 链接可指，回拼不会引入新的逃逸面；而每一个真实存在的中间组件都过了
        # realpath。
        private def assert_within(base : Path, target : Path) : Nil
          base_abs = canonical(File.expand_path(base.to_s))
          target_abs = canonical(File.expand_path(target.to_s))
          unless target_abs == base_abs || target_abs.starts_with?(base_abs + "/")
            raise ManageError.new("path escapes the skills library (#{target})")
          end

          # base 可能还不存在（同一批里刚 create 的技能目录，或库根本身待建）。
          # 这时没有链接可指，退回最深已存在祖先的 realpath——仍能拦住
          # 库根/中间组件是链接的情形。
          real_base = begin
            canonical(File.realpath(base_abs))
          rescue
            deepest_real_path(base_abs)
          end
          resolved = deepest_real_path(target_abs)
          unless resolved == real_base || resolved.starts_with?(real_base + "/")
            raise ManageError.new("path escapes the skills library through symlinks (#{target})")
          end

          # Windows 上 realpath 不认识 junction（见 win_reparse.cr）：这里再用
          # 属性位主动查一遍每个已存在组件，命中即 fail-closed 拒绝。
          {% if flag?(:windows) %}
            if component = WinReparse.first_reparse_component(target_abs)
              raise ManageError.new("path escapes the skills library through a reparse point (#{component})")
            end
          {% end %}
        end

        # 取「最深已存在祖先」的 realpath，尾部不存在的词法段按原样回拼。
        # 回溯到根都不存在时返回词法路径（调用方的 base 比较会拒掉它）。
        private def deepest_real_path(path : String) : String
          suffix = [] of String
          probe = path
          until Dir.exists?(probe) || File.exists?(probe) || File.dirname(probe) == probe
            suffix.unshift(File.basename(probe))
            probe = File.dirname(probe)
          end
          resolved = begin
            canonical(File.realpath(probe))
          rescue
            # 祖先解析不出来（权限/竞态删除）按 fail-closed 处理：把词法路径当结果，
            # 它与 real_base 的比较照样生效，不让「读不到」变成「放行」。
            canonical(probe)
          end
          suffix.each { |segment| resolved = "#{resolved}/#{segment}" }
          resolved
        end

        # 原子写：写临时文件再 rename 覆盖。
        #
        # 直接 `File.write` 有两个问题：
        # 1. **硬链接穿透**：目标若是指向库外的硬链接（`mklink /H`），写入会顺着
        #    它改写**库外**那份原文件。实测确认过。硬链接不是 reparse point，
        #    属性位看不出来，Crystal 也不暴露链接数（`File::Info` 无 `nlink`）。
        #    而 rename 只替换目录项，链接关系被断开、库外文件保持原样——用行为
        #    消除问题，比去拿一个拿不到的元数据更可靠。
        # 2. **半写可见**：写到一半崩溃会留下截断文件。rename 在 POSIX 与 NTFS
        #    上对同目录内的替换是原子的。
        #
        # 临时文件名带随机后缀且同目录，保证 rename 不跨卷。
        private def atomic_write(path : Path, content : String) : Nil
          dir = File.dirname(path)
          tmp = File.join(dir, ".#{File.basename(path)}.tmp-#{Random::Secure.hex(6)}")
          begin
            File.write(tmp, content)
            File.rename(tmp, path)
          rescue ex : ::Exception
            begin
              File.delete(tmp) if File.file?(tmp)
            rescue
              # 清理失败不能盖住原始错误
            end
            raise ex
          end
        end

        # 归一分隔符并去掉多余尾斜杠，供前缀比较（Windows 上 `/` 与 `\` 混用）。
        private def canonical(path : String) : String
          normalized = path.gsub('\\', '/')
          normalized.rstrip('/')
        end
      end
    end
  end
end
