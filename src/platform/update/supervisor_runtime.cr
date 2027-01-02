require "process"
require "../../log"
require "./codes"
require "./supervisor_contract"
require "./supervisor_state"

module Sebas
  module Platform
    module Update
      # 常驻监督器运行时（self-update.md §7–§8，M13-WP3 #1143）：
      # 按 pending/current 决策启动 `versions/<version>/sebas[.exe] gateway <白名单参数>`；
      # 仅当子进程退出码 75（且 pending 为 staged/draining）切目标版本；非 75 的非零退出
      # 原样上报；目标尝试失败走有界重试（次数存 pending.attempts，跨重启生效）、
      # 未触碰数据置 failed 回旧版、已进入 verifying 按 rollback_ok_to 回退或停机告警。
      class SupervisorRuntime
        Log = ::Sebas::Log.for("update.supervisor")

        # 子进程句柄抽象：生产包 Process；spec 用假句柄驱动退出码与信号断言。
        abstract class ChildHandle
          abstract def wait : Int32
          abstract def signal(sig : ::Signal) : Nil
        end

        class ProcessHandle < ChildHandle
          def initialize(@process : ::Process)
          end

          def wait : Int32
            status = @process.wait
            if code = status.exit_code?
              code
            else
              sig = status.exit_signal?
              128 + (sig ? sig.value : 0)
            end
          end

          def signal(sig : ::Signal) : Nil
            @process.signal(sig)
          rescue ex : ::Exception
            Log.warn(exception: ex) { "forward signal failed" }
          end
        end

        getter root : Path
        getter host : String
        getter cwd : String
        getter args : Array(String)
        getter exe_for : Proc(String, String)
        getter spawn : Proc(String, Array(String), String, Hash(String, String), ChildHandle)
        property alert : Proc(String, Nil)?

        @child : ChildHandle? = nil
        @mutex = Mutex.new

        def initialize(@root : Path, @host : String, @cwd : String, @args : Array(String),
                       @exe_for : Proc(String, String),
                       @spawn : Proc(String, Array(String), String, Hash(String, String), ChildHandle))
        end

        # 生产 spawn：继承环境 + 唯一追加标记 SEBAS_SUPERVISED=1；cwd 为 launch.json 记录的绝对路径。
        def self.default_spawn : Proc(String, Array(String), String, Hash(String, String), ChildHandle)
          ->(exe : String, args : Array(String), cwd : String, env : Hash(String, String)) do
            process = ::Process.new(exe, args, chdir: cwd, env: env, clear_env: false,
              input: ::Process::Redirect::Close,
              output: ::Process::Redirect::Inherit,
              error: ::Process::Redirect::Inherit)
            ProcessHandle.new(process).as(ChildHandle)
          end
        end

        # 信号转发（§7.1）：监督器收到 INT/TERM 时转给当前子进程，退出码仍由子进程决定
        # （gateway 的 Process.on_terminate 走 shutdown 后 exit(0)）。
        def forward_signal(sig : ::Signal) : Nil
          child = @mutex.synchronize { @child }
          child.try(&.signal(sig))
        end

        # 主循环：返回监督器自身退出码。
        def run : Int32
          plan : SupervisorState::StartPlan? = nil
          loop do
            plan ||= SupervisorState.plan_start(@root, @host)
            if plan.stop
              message = plan.alert || "update blocked: schema incompatible"
              Log.error { message }
              @alert.try(&.call(message))
              return 1
            end
            version = plan.version || return 1
            exe = @exe_for.call(version)
            child = begin
              @spawn.call(exe, ["gateway"] + @args, @cwd,
                {SupervisorContract::SUPERVISED_ENV => SupervisorContract::SUPERVISED_VALUE})
            rescue ex
              next_plan = plan.target ? SupervisorState.record_attempt_failure(
                @root, @host, "spawn failed: #{ex.class.name}") : nil
              if next_plan
                plan = next_plan
                next
              end
              Log.error(exception: ex) { "supervisor failed to start #{exe}" }
              return 1
            end
            @mutex.synchronize { @child = child }
            code = child.wait
            @mutex.synchronize { @child = nil }
            if code == SupervisorContract::EXIT_RESTART
              if next_plan = SupervisorState.accept_exit_restart(@root, @host)
                plan = next_plan
                next
              end
              return code # 75 但无 staged/draining pending：原样上报
            end
            return 0 if code == 0
            if plan.target
              if next_plan = SupervisorState.record_attempt_failure(
                   @root, @host, "target exited with code #{code}")
                plan = next_plan
                next
              end
            end
            return code
          end
        end
      end
    end
  end
end
