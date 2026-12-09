require "io/file_descriptor"
require "./hidden_input"

# 行式问答的输入输出抽象（M4x-Setup-WP2，#558）。
#
# 业务层（`Wizard`）只依赖这里的几个动作：读一行、读秘密、确认、选择。
# 平台差异与「秘密不回显」都收敛在 `HiddenInput`，因此向导本身没有任何
# `{% if flag?(:windows) %}` 分支（proposal §2 的要求）。
class Sebas::Platform::Setup::Ui
  getter input : IO
  getter output : IO

  # 控制词：与 `Wizard` 共用，避免两边各写一份字符串。
  BACK   = ":back"
  CANCEL = ":cancel"
  EDIT   = ":edit"

  def initialize(@input : IO = STDIN, @output : IO = STDOUT)
  end

  # TTY 判定只用于「拒绝伪装成交互」（proposal §2：无 TTY 明确失败）。
  def tty? : Bool
    io = @input
    io.is_a?(::IO::FileDescriptor) && io.tty?
  end

  def puts(line : String = "") : Nil
    output.puts(line)
  end

  def section(title : String) : Nil
    output.puts
    output.puts "—— #{title} ——"
  end

  # 读一行：EOF → nil。TTY 会自己回显回车，管道不会，故由调用方决定是否补空行。
  def read_line(prompt : String) : String?
    output.print(prompt)
    output.flush
    input.gets(chomp: true)
  end

  # 带默认值的问答：空行取默认值，EOF 返回 nil。
  def ask(question : String, default : String? = nil) : String?
    suffix = default ? " [#{default}]" : ""
    line = read_line("#{question}#{suffix}: ")
    return if line.nil?

    stripped = line.strip
    return default if stripped.empty? && default
    stripped
  end

  # 秘密读取：不回显、不回显长度、也不进日志（proposal §2）。
  def ask_secret(question : String) : String?
    output.print("#{question}（输入不回显）: ")
    output.flush
    value = Sebas::Platform::Setup::HiddenInput.read(input)
    output.puts
    value.try(&.strip)
  end

  def confirm(question : String, default : Bool = true) : Bool?
    hint = default ? "[Y/n]" : "[y/N]"
    line = read_line("#{question} #{hint} ")
    return if line.nil?

    answer = line.strip.downcase
    return default if answer.empty?
    return true if answer == "y" || answer == "yes"
    return false if answer == "n" || answer == "no"

    puts "  请输入 y 或 n。"
    confirm(question, default)
  end
end
