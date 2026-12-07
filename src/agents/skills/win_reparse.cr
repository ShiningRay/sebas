# Windows 专用：检测路径上的 reparse point（junction / symlink）。

# 为什么需要它：Crystal 1.22 的 `File.realpath` 在 Windows 只解析末组件的
# `IO_REPARSE_TAG_SYMLINK`，**不解析 junction**（`MOUNT_POINT`，恰恰是不需要
# 管理员特权就能创建的那类），`File.info(...).symlink?` 对 junction 也返回 false。
# 实测：`mklink /J <库内>/references <库外>` 之后 realpath 原样返回词法路径，
# 写进去就落到了技能库之外。
#
# 策略：**fail-closed 拒绝**任何含 reparse point 的已存在组件，而不是尝试解析
# 后放行。理由：
# - 正确解析需要 `CreateFileW(FILE_FLAG_BACKUP_SEMANTICS)` + `GetFinalPathNameByHandleW`
#   一整套句柄生命周期管理，任何一步失败都得回落到「拒绝」，代码量与失败面都更大；
# - 技能库是用户手写内容的扁平目录，正常配置里**不需要**链接；库里出现链接基本
#   只有两种来由——用户手工组织，或攻击者布置。前者会被明确报错告知，可改为直接
#   放置目录；后者被挡住。
# - 明确拒绝比「解析成功就放行」更容易审计：日志里一眼能看出是链接被拒。
{% if flag?(:windows) %}
  module Sebas
    module Agents
      module Skills
        # 路径任一组件的 reparse point 检查（Windows）。
        module WinReparse
          extend self

          FILE_ATTRIBUTE_REPARSE_POINT =      0x400_u32
          INVALID_FILE_ATTRIBUTES      = 0xFFFFFFFF_u32

          lib LibReparse
            fun GetFileAttributesW(lp_file_name : LibC::WCHAR*) : UInt32
          end

          # 返回第一个含 reparse point 的组件路径；全干净则 nil。
          # 只看**已存在**的组件——不存在的段没有链接可指。
          def first_reparse_component(path : String) : String?
            current = ""
            Path[path].parts.each do |part|
              current = current.empty? ? part : File.join(current, part)
              next unless File.exists?(current) || Dir.exists?(current)
              return current if reparse_point?(current)
            end
            nil
          end

          private def reparse_point?(path : String) : Bool
            wide = path.to_utf16
            attributes = LibReparse.GetFileAttributesW(wide.to_unsafe)
            return false if attributes == INVALID_FILE_ATTRIBUTES # 读不到按非链接处理，交由调用方的存在性判断
            (attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
          end
        end
      end
    end
  end
{% end %}
