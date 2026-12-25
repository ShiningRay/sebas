require "process"
require "../../log"
require "../../platform/process_tree"
require "../protocol/frame"

# 常驻 stdio MCP server 的进程与管道层（M8.3-WP3 #464；契约 §7.2）。
#
# 只做进程生命周期与字节通道：argv spawn、环境最小化、stdout 逐行读出、
# stderr 有界排空、停止时回收进程树。JSON-RPC 语义、请求派发与重连在
# `src/mcp/client/stdio_client.cr`，本文件不解析帧内容。
#
# 进程树回收复用 `Platform::ProcessTree`（插件 Runner 同一套 kill 逻辑，
# 不复制第二套）：
# - POSIX：spawn 后 `track_call_root` 立进程组，stop 时 `kill_tree` 递归
#   杀后代并清扫进程组；
# - Windows：调用级 Job Object，`terminate_and_close_once?` 覆盖全部后代
#   （含脱离 pgrep 视野的）。
module Sebas
  module Mcp
    module Transport
      Log = Sebas::Log.for("mcp.transport.stdio")

      class StdioError < Exception
      end

      class SpawnError < StdioError
      end

      class ClosedError < StdioError
      end

      class FrameTooLarge < StdioError
      end

      # 常驻子进程 + 三条管道。非线程安全的部分（写、stderr 环形缓冲）各自加锁。
      class StdioTransport
        # 单行上限与协议层一致，另留 1 KiB 给行尾/空白，避免把超大行读进内存。
        READ_LINE_LIMIT   = Protocol::Frame::MAX_FRAME_BYTES + 1024
        STDERR_TAIL_BYTES = 8 * 1024
        STDERR_TAIL_LINES =  64
        STDERR_LINE_LIMIT = 512

        # 最小环境白名单：不继承调用方的凭据/调试变量（契约 §7.2 环境最小化）。
        ENV_WHITELIST = %w[
          PATH HOME USERPROFILE TMPDIR TMP TEMP SystemRoot windir PATHEXT
          COMSPEC LANG LC_ALL LC_CTYPE XDG_CONFIG_HOME
        ]

        getter pid : Int32?

        # Windows Job Object 的不透明引用（登记表只展示，不解释；POSIX 恒 nil）。
        getter job_ref : String?

        @process : Process?
        @stdin : IO?
        @stdout : IO?
        @stderr : IO?
        {% if flag?(:windows) %}
          @job : Platform::ProcessTree::JobObject::JobHandle?
        {% end %}
        @stderr_tail : Deque(String)
        @stderr_bytes : Int32
        @stderr_mutex : Mutex
        @write_mutex : Mutex
        @stopped : Bool

        def initialize(@command : String, @args : Array(String) = [] of String,
                       @env : Hash(String, String)? = nil, @chdir : String? = nil)
          @stderr_tail = Deque(String).new
          @stderr_bytes = 0
          @stderr_mutex = Mutex.new
          @write_mutex = Mutex.new
          @stdin = nil
          @stdout = nil
          @stderr = nil
          @process = nil
          {% if flag?(:windows) %}
            @job = nil
          {% end %}
          @stopped = false
        end

        # spawn 并启动 stderr 排空 fiber。失败抛 SpawnError，不留下半启动状态。
        def start : Nil
          raise SpawnError.new("transport 已启动") if @process
          # 显式 env 只覆盖白名单内平台变量（M12-WP2 #1017，契约 §4.3）：
          # 不整体替换必要平台变量，也不继承宿主 ENV 的其他键。
          env = minimal_env
          if explicit = @env
            explicit.each do |key, value|
              env[key] = value if ENV_WHITELIST.includes?(key)
            end
          end
          process = Process.new(@command, @args,
            env: env,
            chdir: @chdir,
            input: Process::Redirect::Pipe,
            output: Process::Redirect::Pipe,
            error: Process::Redirect::Pipe)
          @process = process
          pid = process.pid.to_i32
          @pid = pid
          @stdin = process.input
          @stdout = process.output
          @stderr = process.error
          # POSIX：立进程组，停止时 kill(-pgid) 覆盖被 init 收养的后代。
          Platform::ProcessTree.track_call_root(pid)
          {% if flag?(:windows) %}
            begin
              handle = Platform::ProcessTree::JobObject::JobHandle.new(
                Platform::ProcessTree::JobObject.create(nil))
            rescue ex
              Platform::ProcessTree.kill_tree(pid)
              raise SpawnError.new("job object create failed (pid=#{pid}): #{ex.message}")
            end
            unless Platform::ProcessTree::JobObject.assign(handle.job, pid.to_u32)
              handle.terminate_and_close_once?
              Platform::ProcessTree.kill_tree(pid)
              raise SpawnError.new("job object assign failed (pid=#{pid})")
            end
            @job = handle
            @job_ref = "job:0x#{handle.job.address.to_s(16)}"
          {% end %}
          spawn stderr_drain
        rescue ex : ::Exception
          raise SpawnError.new("spawn #{@command.inspect} 失败: #{ex.message}")
        end

        def running? : Bool
          process = @process
          return false unless process
          !@stopped && !process.terminated?
        end

        # 写一行 NDJSON。管道已关/进程已退抛 ClosedError（调用方据此降级）。
        def write_line(payload : String) : Nil
          io = @stdin || raise ClosedError.new("stdin 未就绪")
          raise ClosedError.new("进程已退出") if stopped?
          @write_mutex.synchronize do
            io.puts(payload)
            io.flush
          end
        rescue ex : IO::Error
          raise ClosedError.new("写 stdin 失败: #{ex.message}")
        end

        # 阻塞读一行；EOF 返回 nil；超长行抛 FrameTooLarge（不读进内存）。
        def read_line : String?
          io = @stdout || raise ClosedError.new("stdout 未就绪")
          line = io.gets('\n', chomp: true)
          return unless line
          raise FrameTooLarge.new("单行超过 #{READ_LINE_LIMIT} 字节") if line.bytesize > READ_LINE_LIMIT
          line
        rescue ex : IO::Error
          raise ClosedError.new("读 stdout 失败: #{ex.message}")
        end

        # 诊断尾部：最近若干行 stderr，供日志与错误文案使用，不进 Agent 上下文。
        def stderr_tail : Array(String)
          @stderr_mutex.synchronize { @stderr_tail.to_a }
        end

        def stopped? : Bool
          @stopped
        end

        # 停止：先给 graceful 窗口，再回收进程树。幂等。
        def stop(graceful : Time::Span = 2.seconds) : Nil
          return if @stopped
          @stopped = true
          process = @process
          # POSIX：graceful 退出前先快照后代——server 自然退出后 pgrep 已不可达，
          # 且 track_call_root 的 setpgid 若在 exec 后落位会 EACCES，进程组清扫缺席。
          descendants = process.try { |started| Platform::ProcessTree.descendants(@pid || started.pid.to_i32) }
          @stdin.try(&.close) rescue nil
          if process
            deadline = Time.instant + graceful
            while Time.instant < deadline && !process.terminated?
              sleep 10.milliseconds
            end
            # 无论是否自然退出都回收一次进程树：孤儿后代不会因父进程退出而消失。
            pid = @pid || process.pid.to_i32
            descendants.try { |kids| kids.each { |child| Platform::ProcessTree.kill_tree(child) } }
            Platform::ProcessTree.kill_tree(pid)
            {% if flag?(:windows) %}
              @job.try(&.terminate_and_close_once?)
            {% end %}
            begin
              process.wait
            rescue ex
              Log.debug { "wait 失败: #{ex.message}" }
            end
          end
        ensure
          @stdin.try(&.close) rescue nil
          @stdout.try(&.close) rescue nil
          @stderr.try(&.close) rescue nil
        end

        private def minimal_env : Hash(String, String)
          env = {} of String => String
          ENV.each do |key, value|
            env[key] = value if ENV_WHITELIST.includes?(key)
          end
          env
        end

        private def stderr_drain : Nil
          io = @stderr
          return unless io
          while line = io.gets('\n', chomp: true)
            keep(line)
          end
        rescue ex : IO::Error
          Log.debug { "stderr 排空结束: #{ex.message}" }
        end

        private def keep(line : String) : Nil
          text = line.bytesize > STDERR_LINE_LIMIT ? String.new(line.to_slice[0, STDERR_LINE_LIMIT]) : line
          @stderr_mutex.synchronize do
            @stderr_tail << text
            @stderr_bytes += text.bytesize
            while @stderr_tail.size > STDERR_TAIL_LINES || @stderr_bytes > STDERR_TAIL_BYTES
              removed = @stderr_tail.shift
              @stderr_bytes -= removed.bytesize
            end
          end
        end
      end
    end
  end
end
