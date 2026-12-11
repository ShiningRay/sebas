require "json"
require "../log"
require "./process_tree"

module Sebas
  module Platform
    # 统一活跃子进程登记表（M8.5-WP1 #587，Proposal #511 §1/§2）。
    #
    # 设计约束（逐条对应 Proposal #511）：
    # - 三类来源（`command.exec`、插件 action/hook、MCP stdio server）共用同一张表；
    # - 只存元数据，不存 stdout/stderr 内容，`command` 由登记者给出（展示前由 IPC 截断）；
    # - `owner_ref` 是**不透明字符串**：platform 层不得引用 sessions/tools 类型，
    #   否则 require 闭包会撞上循环依赖；语义由装配方解释；
    # - `id` 进程内单调自增且永不复用（`proc:<n>`），跨重启复用无害（表本身不落库）；
    # - 退出确认（硬约束 1）：终态只能由登记者的 `Handle#finish`（通常在其 ensure 里）
    #   写入；`terminate` 只发信号，收到退出确认才落终态，**禁止用 sleep 猜退出**；
    # - 终止复用 `ProcessTree.kill_tree`，不新建杀进程路径；
    # - 事件（`process.started` / `process.exited`）经 `on_event` 回调交给装配方
    #   （admin IPC 侧接 `EventTap#publish`），本层不 require admin。
    class ProcessRegistry
      Log = Sebas::Log.for("platform.process_registry")

      # 终态环形缓冲容量：最近 50 条，不 unbounded 增长，也不落库。
      RING_SIZE = 50

      STATES     = {"running", "terminating"}
      ACTIVITIES = {"idle", "busy"}
      REASONS    = {"exited", "timeout", "terminated", "crashed"}

      # 字段最小集（Proposal #511 §1）：不含 stdout/stderr 内容。
      record Entry,
        id : String,
        source : String,
        pid : Int32,
        pgid_or_job : String,
        command : String,
        cwd : String?,
        owner_ref : String?,
        started_at : Time,
        timeout_ms : Int32,
        state : String,
        bytes_out : Int64,
        activity : String do
        def with_state(new_state : String) : Entry
          Entry.new(id, source, pid, pgid_or_job, command, cwd, owner_ref,
            started_at, timeout_ms, new_state, bytes_out, activity)
        end

        def with_bytes(delta : Int64) : Entry
          Entry.new(id, source, pid, pgid_or_job, command, cwd, owner_ref,
            started_at, timeout_ms, state, bytes_out + delta, activity)
        end

        def with_activity(new_activity : String) : Entry
          Entry.new(id, source, pid, pgid_or_job, command, cwd, owner_ref,
            started_at, timeout_ms, state, bytes_out, new_activity)
        end
      end

      record ExitStatus, exit_code : Int32?, reason : String, finished_at : Time

      record Finished,
        id : String,
        source : String,
        pid : Int32,
        command : String,
        exit_code : Int32?,
        duration_ms : Int64,
        reason : String,
        finished_at : Time,
        bytes_out : Int64

      # terminate 返回：`status` ∈ already_exited / exited / terminating / not_found。
      # 只有 `exited` 代表退出确认已到达（终态已落环形缓冲）。
      record TerminateResult, status : String, entry : Entry?, finished : Finished?

      # 登记者持有的句柄：唯一的终态写入入口。
      class Handle
        getter id : String
        getter pid : Int32
        # 容量 1：terminate 侧只消费一次；无人消费时也不阻塞登记者。
        getter exit_channel = Channel(ExitStatus).new(1)

        @mutex = Mutex.new
        @outcome : ExitStatus?

        def initialize(@registry : ProcessRegistry, @id : String, @pid : Int32)
        end

        def outcome : ExitStatus?
          @mutex.synchronize { @outcome }
        end

        # 登记者在 ensure 中调用（正常退出、超时、崩溃共用）；幂等：
        # 重复调用返回 false，且不会二次广播。
        def finish(exit_code : Int32?, reason : String) : Bool
          status = @mutex.synchronize do
            return false if @outcome
            value = ExitStatus.new(exit_code, reason, Time.utc)
            @outcome = value
            value
          end
          @registry.handle_finished(self, status)
          select
          when exit_channel.send(status)
          when timeout 5.seconds
          end
          true
        end
      end

      @@shared : ProcessRegistry?
      @@sequence = Atomic(Int64).new(0_i64)

      # 进程序列号全局单调（跨实例也是），保证 id 不复用。
      def self.next_id : String
        "proc:#{@@sequence.add(1)}"
      end

      # 进程内单例（命令执行器/插件宿主/MCP 装配共用）；单测可自行 new。
      def self.shared : ProcessRegistry
        @@shared ||= new
      end

      @mutex = Mutex.new
      @entries = Hash(String, Entry).new
      @handles = Hash(String, Handle).new
      @finished = Deque(Finished).new

      # 装配方注入的事件回调；payload 为 JSON 可序列化 hash。
      property on_event : Proc(String, Hash(String, JSON::Any), Nil)?

      # Windows 的 `Process.pid` 是 Int64（ULONG），POSIX 是 Int32；统一收口到 Int32。
      def register(source : String, pid : Int64, command : String,
                   cwd : String? = nil, owner_ref : String? = nil,
                   timeout_ms : Int32 = 0, pgid_or_job : String = "") : Handle
        register(source, pid.to_i32, command, cwd, owner_ref, timeout_ms, pgid_or_job)
      end

      def register(source : String, pid : Int32, command : String,
                   cwd : String? = nil, owner_ref : String? = nil,
                   timeout_ms : Int32 = 0, pgid_or_job : String = "") : Handle
        raise ArgumentError.new("source 不能为空") if source.strip.empty?
        raise ArgumentError.new("pid 必须为正") unless pid.positive?

        id = self.class.next_id
        entry = Entry.new(id, source, pid, pgid_or_job, command, cwd, owner_ref,
          Time.utc, timeout_ms, "running", 0_i64, "busy")
        handle = Handle.new(self, id, pid)
        @mutex.synchronize do
          @entries[id] = entry
          @handles[id] = handle
        end
        owner = owner_ref
        emit("process.started", {
          "id"         => JSON::Any.new(id),
          "source"     => JSON::Any.new(source),
          "pid"        => JSON::Any.new(pid.to_i64),
          "command"    => JSON::Any.new(command),
          "owner"      => owner ? JSON::Any.new(owner) : JSON::Any.new(nil),
          "started_at" => JSON::Any.new(Time.utc.to_rfc3339),
        })
        handle
      end

      # 当前活跃条目（running + terminating），按启动时间升序。
      def list(state : String? = nil, limit : Int32 = 100) : Array(Entry)
        entries = @mutex.synchronize do
          values = @entries.values.select { |entry| state.nil? || entry.state == state }
          values.sort_by! { |entry| {entry.started_at, entry.id} }
          values
        end
        entries.first(limit.clamp(1, 1000))
      end

      def find(id : String) : Entry?
        @mutex.synchronize { @entries[id]? }
      end

      def size : Int32
        @mutex.synchronize { @entries.size }
      end

      # 最近终态，最新在前。
      def finished_list(limit : Int32 = RING_SIZE) : Array(Finished)
        items = @mutex.synchronize { @finished.to_a }
        items.last(limit.clamp(1, RING_SIZE)).reverse
      end

      def finished_for(id : String) : Finished?
        @mutex.synchronize { @finished.find { |item| item.id == id } }
      end

      # bytes_out 由输出上层（工具/桥接）在截断前累加；负数忽略。
      def add_bytes(id : String, delta : Int64) : Nil
        return unless delta.positive?
        @mutex.synchronize do
          if entry = @entries[id]?
            @entries[id] = entry.with_bytes(delta)
          end
        end
      end

      # 活动级状态：与进程级 `state` 正交（Proposal #511 §Risks 5）。
      # 常驻来源（MCP stdio server）空闲时记 `idle`，处理调用期间记 `busy`；
      # 一次性来源（command.exec / 插件调用）全程 `busy`，只在退出路径落终态。
      # 只改活动态，不改进程级 `state`，也不参与 `terminate` 判定。
      def set_activity(id : String, activity : String) : Nil
        raise ArgumentError.new("未知 activity: #{activity}") unless ACTIVITIES.includes?(activity)
        @mutex.synchronize do
          if entry = @entries[id]?
            @entries[id] = entry.with_activity(activity) unless entry.activity == activity
          end
        end
      end

      # 请求终止：先转 `terminating`，发 kill_tree，再等登记者给的退出确认。
      # - 未登记 → not_found；登记者已落终态 → already_exited；
      # - 进程已死但登记者尚未清理 → 代为落终态（原因 exited），返 already_exited；
      # - 等不到确认 → 返回 terminating（不谎报即时结束）。
      def terminate(id : String, wait_seconds : Int32 = 5) : TerminateResult
        handle = @mutex.synchronize { @handles[id]? }
        return TerminateResult.new("not_found", nil, nil) unless handle

        if handle.outcome
          return TerminateResult.new("already_exited", nil, finished_for(id))
        end

        unless Process.exists?(handle.pid)
          handle.finish(nil, "exited")
          return TerminateResult.new("already_exited", nil, finished_for(id))
        end

        @mutex.synchronize do
          if entry = @entries[id]?
            @entries[id] = entry.with_state("terminating") if entry.state == "running"
          end
        end

        # 信号发出后登记者的 ensure 会调 finish —— 我们等的是那条确认，
        # 不是 kill_tree 的返回值（它只返回个数，不持有 Process 对象，不能 wait）。
        ProcessTree.kill_tree(handle.pid)

        select
        when handle.exit_channel.receive
          TerminateResult.new("exited", nil, finished_for(id))
        when timeout wait_seconds.seconds
          # 进程未确认退出：保持 terminating，不落终态、不重复上报。
          TerminateResult.new("terminating", find(id), nil)
        end
      end

      # 供 Handle#finish 调用（public 仅因跨类型调用；外部请勿直呼）。
      def handle_finished(handle : Handle, status : ExitStatus) : Nil
        finished = @mutex.synchronize do
          entry = @entries.delete(handle.id)
          @handles.delete(handle.id)
          next unless entry
          duration_ms = (status.finished_at - entry.started_at).total_milliseconds.to_i64
          record = Finished.new(entry.id, entry.source, entry.pid, entry.command,
            status.exit_code, duration_ms, status.reason, status.finished_at, entry.bytes_out)
          @finished << record
          while @finished.size > RING_SIZE
            @finished.shift
          end
          record
        end
        return unless finished
        code = finished.exit_code
        emit("process.exited", {
          "id"          => JSON::Any.new(finished.id),
          "source"      => JSON::Any.new(finished.source),
          "command"     => JSON::Any.new(finished.command),
          "exit_code"   => code ? JSON::Any.new(code.to_i64) : JSON::Any.new(nil),
          "duration_ms" => JSON::Any.new(finished.duration_ms),
          "reason"      => JSON::Any.new(finished.reason),
          "bytes_out"   => JSON::Any.new(finished.bytes_out),
        })
      end

      private def emit(kind : String, payload : Hash(String, JSON::Any)) : Nil
        @on_event.try(&.call(kind, payload))
      rescue ex : Exception
        Log.warn(exception: ex) { "process registry event publish failed: #{kind}" }
      end
    end
  end
end
