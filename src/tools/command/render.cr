require "../../platform/process_tree"

module Sebas
  module Tools
    module Command
      # 命令行的可读渲染（契约 command-execution.md §7）：审批卡与台账只看
      # 这一份字符串，因此 shell 形态原样展示脚本正文、argv 形态逐参数引用。
      module Render
        def self.argv_line(command : String, args : Array(String)) : String
          ([command] + args).map { |part| quote(part) }.join(" ")
        end

        def self.shell_line(script : String) : String
          script
        end

        # 只在必要时加单引号；内嵌单引号按 POSIX 惯用式转义（'…'\''…'）。
        def self.quote(part : String) : String
          return "''" if part.empty?
          return part if part.matches?(/\A[A-Za-z0-9_@%+=:,.\/\-]+\z/)
          "'" + part.gsub("'", %q('\'')) + "'"
        end
      end
    end
  end
end
