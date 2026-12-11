require "json"
require "digest"
require "../../platform/process_tree"
require "../../platform/process_registry"
require "./render"

module Sebas
  module Tools
    module Command
      class SpawnError < Exception
      end

      class CwdError < Exception
      end

      # 一次命令执行的结果（契约 §7）：非零退出码是正常结果，不转异常。
      record Result,
        stdout : String,
        stderr : String,
        exit_code : Int32?,
        timed_out : Bool,
        truncated : Bool,
        spawn_error : String?

      # 受控执行器（M8.4-WP2 #497）：argv 直启、shell 经固定 wrapper、cwd 三层
      # 校验、进程树回收、watchdog、POSIX 资源上限。
      #
      # 资源上限是宿主常量 wrapper（ulimit），用户 argv 经位置参数透传，不拼进
      # 脚本正文；Windows 首版不做 CPU 秒数与内存上限（Job Object 只承载回收），
      # 这与契约 §7 的记载一致。
      class CommandRunner
        DEFAULT_OUTPUT_BYTES = 65_536
        DEFAULT_TIMEOUT_MS   = 30_000
        POLL                 = 20.milliseconds
        # POSIX 资源上限：地址空间 2 GiB、CPU 60s。额度按调用固定，不读用户参数
        # ——用户能调的只有超时（仍受 max_timeout_ms 钳制）。
        MEMORY_LIMIT_KB = 2_097_152
        CPU_SECONDS     =        60
        # Windows UTF-8 会话前缀（§12-1）：cmd 的代码页默认跟随系统区域（中文
        # Windows 是 936/GBK），不切 65001 时输出按 UTF-8 解会乱码；PowerShell
        # 用 `[Console]::OutputEncoding` 固定管道编码。
        CMD_UTF8_PREFIX  = "chcp 65001 >NUL & "
        PWSH_UTF8_PREFIX = "[Console]::OutputEncoding=[Text.Encoding]::UTF8; "

        Log = ::Sebas::Log.for("tools.command.runner")

        def initialize(@workspace_root : String,
                       @max_timeout_ms : Int32 = 600_000,
                       @default_timeout_ms : Int32 = DEFAULT_TIMEOUT_MS,
                       @max_output_bytes : Int32 = DEFAULT_OUTPUT_BYTES,
                       # M8.5-WP2 #588：进程登记表。nil = 不登记（既有 spec 与
                       # 独立使用场景保持零副作用）；生产装配传
                       # `Platform::ProcessRegistry.shared`。
                       @registry : Platform::ProcessRegistry? = nil)
        end

        # 解析调用的 cwd（契约 §7 = file.write 的三层校验）：
        # ①语法层拒上跳/绝对/盘符/UNC/~；②expand_path 后仍在 root 内；
        # ③父目录 realpath 仍在 root realpath 内（symlink 逃逸）。
        def resolve_cwd(relative : String?) : String
          raw = normalize_cwd(relative)
          root = workspace_root
          resolved = File.expand_path(raw, root)
          unless inside?(resolved, root)
            raise CwdError.new("cwd escapes the workspace: #{raw}")
          end
          return resolved if resolved == root # 就是 root 本身：不查其父目录
          # 目标本身存在时先 realpath 消解 symlink：link -> 工作区外 必须拒
          # （父目录 realpath 检查发现不了「link 自身就是逃逸」）。
          resolved_real = begin
            File.realpath(resolved)
          rescue
            nil
          end
          if real = resolved_real
            unless inside?(real, root)
              raise CwdError.new("cwd escapes the workspace via a symlink: #{raw}")
            end
            return real
          end
          parent = File.dirname(resolved)
          parent_real = begin
            File.realpath(parent)
          rescue
            raise CwdError.new("cwd does not exist: #{raw}")
          end
          unless inside?(parent_real, root)
            raise CwdError.new("cwd escapes the workspace via a symlink: #{raw}")
          end
          resolved
        end

        # 语法层：拒绝对路径、盘符、~ 与 ..，返回去掉首尾空白的相对路径。
        private def normalize_cwd(relative : String?) : String
          raw = (relative || ".").strip
          return "." if raw.empty?
          if raw.starts_with?("/") || raw.starts_with?("\\") ||
             raw.starts_with?("~") || raw.matches?(/\A[A-Za-z]:/)
            raise CwdError.new("cwd must be relative: #{raw}")
          end
          raise CwdError.new("cwd must not contain '..': #{raw}") if raw.split(%r{[\\/]}).includes?("..")
          raw
        end

        # 校验层的 root：必须存在，realpath 消解 symlink。
        private def workspace_root : String
          File.realpath(@workspace_root)
        rescue
          raise CwdError.new("workspace root does not exist: #{@workspace_root}")
        end

        # argv 形态：command 必须是单个可执行名或路径，不得含空白。
        # owner_ref（#588）：调用方渲染的不透明归属串（如 `session:<key>`），
        # 登记表只存不解释；nil = 未提供。
        def run(command : String, args : Array(String), cwd : String? = nil,
                timeout_ms : Int32? = nil, owner_ref : String? = nil) : Result
          raise SpawnError.new("command must not be empty") if command.empty?
          raise SpawnError.new("command must not contain whitespace in argv mode: #{command}") if command.matches?(/\s/)
          execute(command, args, cwd, timeout_ms, owner_ref)
        end

        # shell 形态：显式二阶能力，仅由 command.shell.enabled 打开后可达。
        #
        # kind 口径（§12-1 裁决）：`auto` 是缺省值——POSIX 落 `/bin/sh -c`，
        # Windows 落 `cmd.exe /c`（系统必带、无 profile、启动最快）；显式
        # `pwsh` / `powershell` 才走 Windows PowerShell，`bash` / `sh` 在
        # POSIX 与 `auto` 同口径。两平台都在脚本前注入 UTF-8 会话前缀，
        # 输出按 UTF-8 解码、非法序列替换（见 `decode`）。
        def run_shell(script : String, cwd : String? = nil, timeout_ms : Int32? = nil,
                      kind : String = "auto", owner_ref : String? = nil) : Result
          raise SpawnError.new("script must not be empty") if script.empty?
          {% if flag?(:windows) %}
            case normalize_shell_kind(kind)
            when "pwsh", "powershell"
              execute("powershell.exe",
                ["-NoProfile", "-NonInteractive", "-Command", PWSH_UTF8_PREFIX + script],
                cwd, timeout_ms, owner_ref, shell: true, display: script)
            else
              execute("cmd.exe", ["/c", CMD_UTF8_PREFIX + script],
                cwd, timeout_ms, owner_ref, shell: true, display: script)
            end
          {% else %}
            # POSIX 一律 `/bin/sh`：`bash` 与 `sh` 都归到这里，不另起 bash 依赖。
            execute("/bin/sh", ["-c", posix_wrapper(script)], cwd, timeout_ms, owner_ref,
              shell: true, display: script)
          {% end %}
        end

        # 配置词表 `auto|bash|sh|cmd|pwsh|powershell` 归一（大小写不敏感）。
        def normalize_shell_kind(kind : String) : String
          kind.strip.downcase
        end

        # stdout/stderr 解码（§12-1）：按 UTF-8 解，非法序列替换为 U+FFFD，
        # 不抛异常——截断或非 UTF-8 子进程输出不应让工具崩。
        def self.decode(bytes : Bytes) : String
          String.new(bytes).scrub
        end

        private def posix_wrapper(script : String) : String
          "ulimit -v #{MEMORY_LIMIT_KB} 2>/dev/null; ulimit -t #{CPU_SECONDS} 2>/dev/null; #{script}"
        end

        private def effective_timeout(timeout_ms : Int32?) : Int32
          requested = timeout_ms || @default_timeout_ms
          limit = @max_timeout_ms
          requested <= 0 ? limit : {requested, limit}.min
        end

        private def execute(command : String, args : Array(String), cwd : String?,
                            timeout_ms : Int32?, owner_ref : String? = nil,
                            shell : Bool = false, display : String? = nil) : Result
          dir = resolve_cwd(cwd)
          limit = effective_timeout(timeout_ms)
          # 登记表的 command 与审批卡同源（#588 契约）：shell 形态展示脚本原文，
          # argv 形态展示 shell-quoted 命令行。
          line = if shell
                   Render.shell_line(display || command)
                 else
                   Render.argv_line(command, args)
                 end
          stdout_io = IO::Memory.new
          stderr_io = IO::Memory.new
          process = begin
            Process.new(command, args, chdir: dir,
              input: Process::Redirect::Close,
              output: Process::Redirect::Pipe,
              error: Process::Redirect::Pipe)
          rescue ex : Exception
            return Result.new("", "", nil, false, false, ex.message)
          end

          pid = process.pid.to_i32
          Platform::ProcessTree.track_call_root(pid)
          handle = register_process(pid, line, dir, limit, owner_ref)
          handle_id = handle.try(&.id)
          # Atomic 是值类型结构体，跨 fiber 传引用无效；用 Channel 回传各自截断位。
          finished = Channel(Bool).new(2)
          spawn(name: "cmd-stdout") { finished.send(drain(process.output, stdout_io, handle_id)) }
          spawn(name: "cmd-stderr") { finished.send(drain(process.error, stderr_io, handle_id)) }

          # 终态原因（#588 契约）：正常 exited、watchdog timeout、经登记表
          # terminate 的 terminated、登记后异常 crashed。
          status : Process::Status? = nil
          reason = "crashed"
          begin
            timed_out = wait_with_timeout(process, pid, limit)
            status = begin
              process.wait
            rescue
              nil
            end
            # 读端在 EOF/被杀后自然收口；guard 防极端情况下挂住。
            truncated = finished.receive || finished.receive
            reason = if terminating?(handle)
                       "terminated"
                     elsif timed_out
                       "timeout"
                     else
                       "exited"
                     end
            Result.new(CommandRunner.decode(stdout_io.to_slice),
              CommandRunner.decode(stderr_io.to_slice), status.try(&.exit_code?), timed_out,
              truncated, nil)
          ensure
            # 注销必须等输出收口之后：add_bytes 在条目删除后是 no-op，先注销会
            # 丢最后一截字节数。finish 幂等，异常路径同样落终态。
            handle.try(&.finish(status.try(&.exit_code?), reason))
            [stdout_io, stderr_io].each { |io| io.try(&.close) }
          end
        end

        # 登记 command.exec 进程：source / command / cwd / owner_ref / 钳制后的
        # 超时；pgid_or_job 在 POSIX 记进程组号（track_call_root 立组后 = pid），
        # Windows 首版无 Job 句柄，留空——终止仍走 pid。
        private def register_process(pid : Int32, line : String, dir : String,
                                     limit : Int32, owner_ref : String?) : Platform::ProcessRegistry::Handle?
          registry = @registry
          return unless registry
          group = {% if flag?(:windows) %}
                    ""
                  {% else %}
                    pid.to_s
                  {% end %}
          registry.register("command.exec", pid, line, dir, owner_ref, limit, group)
        rescue ex : Exception
          # 登记失败不应让命令执行失败（治理面降级，执行面照常）。
          Log.warn(exception: ex) { "process registry: command.exec registration failed (pid=#{pid})" }
          nil
        end

        # terminate 把条目状态先置 terminating；登记者据此把终态原因写成
        # terminated 而非 exited。
        private def terminating?(handle : Platform::ProcessRegistry::Handle?) : Bool
          return false unless handle
          @registry.try(&.find(handle.id)).try(&.state) == "terminating"
        end

        # 到点先杀树再 terminate（直接 terminate 只杀组长，孙进程会逃逸）。
        private def wait_with_timeout(process : Process, pid : Int32, limit_ms : Int32) : Bool
          deadline = Time.instant + limit_ms.milliseconds
          until process.terminated?
            if Time.instant > deadline
              kill_tree_safely(pid)
              process.terminate rescue nil
              return true
            end
            sleep POLL
          end
          false
        end

        # 杀整棵树：POSIX 上 setpgid 可能因 exec 太快而失败，组杀失效；先快照
        # 现有后代（pgrep -P 递归）收掉，再收根——根最后死，后代不会被提前收养。
        # 最多三轮：sh 在收尾阶段可能再 fork，单轮快照会漏新生的。
        private def kill_tree_safely(pid : Int32) : Nil
          3.times do
            snapshot = begin
              {% if flag?(:windows) %}
                [] of Int32
              {% else %}
                Platform::ProcessTree.descendants(pid) || [] of Int32
              {% end %}
            rescue
              [] of Int32
            end
            break if snapshot.empty?
            snapshot.each { |child| Platform::ProcessTree.kill_tree(child) }
            sleep 20.milliseconds
          end
          Platform::ProcessTree.kill_tree(pid)
        end

        # 两路输出各自 64 KiB 上限：超限后继续读空（否则子进程写满管道阻塞），
        # 只丢弃多余字节并置 truncated。
        # bytes_out（#588）：按**实际读取**的字节累加，截断后继续计数——
        # 登记表要回答「这次调用产出了多少」，不是「保留了多少」；只计数不留内容。
        private def drain(io : IO, buffer : IO::Memory, handle_id : String? = nil) : Bool
          truncated = false
          chunk = Bytes.new(8192)
          begin
            loop do
              read = io.read(chunk)
              break if read.zero?
              if id = handle_id
                @registry.try(&.add_bytes(id, read.to_i64))
              end
              remain = @max_output_bytes - buffer.size
              if read <= remain
                buffer.write(chunk[0, read])
              else
                buffer.write(chunk[0, remain]) if remain > 0
                truncated = true
              end
            end
          rescue IO::Error
            # 被杀后管道关闭属正常收口。
          ensure
            io.close rescue nil
          end
          truncated
        end

        # 按路径分量比较（Windows 用 "\"、POSIX 用 "/"）——字符串前缀会被
        # `/ws` 与 `/ws-evil` 这类同级目录误判。
        private def inside?(path : String, root : String) : Bool
          root_parts = Path[root].expand.parts
          return true if root_parts.empty? # 根 "/"（POSIX）下的一切都算在内
          parts = Path[path].expand.parts
          return false if parts.size < root_parts.size
          parts[0, root_parts.size] == root_parts
        end
      end
    end
  end
end
