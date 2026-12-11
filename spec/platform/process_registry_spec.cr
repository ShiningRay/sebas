require "spec"
require "../../src/platform/process_registry"

module Sebas
  describe "ProcessRegistry (M8.5-WP1 #587)" do
    it "assigns unique, monotonic, never-reused ids and exposes the minimal field set" do
      registry = Platform::ProcessRegistry.new
      first = registry.register("command.exec", Process.pid, "echo one", cwd: "/tmp", owner_ref: "session:1", timeout_ms: 1000)
      second = registry.register("plugin.action", Process.pid, "echo two")

      first.id.should_not eq(second.id)
      # 单调：后登记的 id 序号更大
      first.id.split(':').last.to_i.should be < second.id.split(':').last.to_i

      first.finish(0, "exited")
      reused = registry.register("command.exec", Process.pid, "echo three")
      reused.id.should_not eq(first.id)
      reused.finish(0, "exited")

      entry = registry.find(second.id).should_not be_nil
      entry.source.should eq("plugin.action")
      entry.pid.should eq(Process.pid)
      entry.command.should eq("echo two")
      entry.cwd.should be_nil
      entry.owner_ref.should be_nil
      entry.timeout_ms.should eq(0)
      entry.state.should eq("running")
      entry.bytes_out.should eq(0)
    end

    it "filters by state, clamps limit and accumulates bytes_out" do
      registry = Platform::ProcessRegistry.new
      running = registry.register("command.exec", Process.pid, "sleep 30", timeout_ms: 500)
      terminating = registry.register("mcp.stdio", Process.pid, "node server.js")
      # 直接构造 terminating 态：terminate 需要真实进程，这里只验证过滤口径
      # 由 add_bytes 与 list 覆盖；state 由 terminate 集成用例覆盖。

      registry.add_bytes(running.id, 120)
      registry.add_bytes(running.id, -5)     # 负数忽略
      registry.add_bytes("proc:missing", 10) # 未登记忽略
      entry_of(registry, running.id).bytes_out.should eq(120)

      registry.list(nil, 100).size.should eq(2)
      registry.list("running", 100).size.should eq(2)
      registry.list("terminating", 100).size.should eq(0)
      registry.list("running", 0).size.should eq(1) # 下限 1

      running.finish(0, "exited")
      terminating.finish(1, "crashed")
    end

    it "keeps only the most recent RING_SIZE finished entries, newest first" do
      registry = Platform::ProcessRegistry.new
      last_id = ""
      55.times do |index|
        handle = registry.register("command.exec", Process.pid, "echo #{index}")
        handle.finish(index, "exited")
        last_id = handle.id
      end

      finished = registry.finished_list(100)
      finished.size.should eq(Platform::ProcessRegistry::RING_SIZE)
      finished.first.id.should eq(last_id)
      finished.first.exit_code.should eq(54)
      finished.first.reason.should eq("exited")
      finished.first.duration_ms.should be >= 0
      registry.finished_for(finished.last.id).should_not be_nil
      registry.finished_for("proc:never").should be_nil
      registry.size.should eq(0)
    end

    it "publishes started/exited events without output content and never twice" do
      registry = Platform::ProcessRegistry.new
      events = [] of {String, Hash(String, JSON::Any)}
      mutex = Mutex.new
      registry.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) {
        mutex.synchronize { events << {kind, payload} }
        nil
      }

      handle = registry.register("command.exec", Process.pid, "echo hi", owner_ref: "session:9")
      handle.finish(3, "timeout")
      handle.finish(3, "timeout").should be_false # 幂等

      events.size.should eq(2)
      events[0][0].should eq("process.started")
      events[0][1]["id"].as_s.should eq(handle.id)
      events[0][1]["owner"].as_s.should eq("session:9")
      events[1][0].should eq("process.exited")
      events[1][1]["exit_code"].as_i64.should eq(3)
      events[1][1]["reason"].as_s.should eq("timeout")
      # 契约（Proposal #511 §1）：只存元数据，事件与列表都不携带输出内容
      %w[stdout stderr output].each do |forbidden|
        events[1][1].has_key?(forbidden).should be_false
      end
    end

    it "terminates a live child only after the registrant confirms exit" do
      registry = Platform::ProcessRegistry.new
      events = [] of String
      registry.on_event = ->(kind : String, _payload : Hash(String, JSON::Any)) {
        events << kind
        nil
      }
      process = spawn_sleeper
      handle = registry.register("command.exec", process.pid, "sleep long")

      # 模拟登记者在 ensure 里的退出确认；terminate 必须等到它才落终态。
      spawn do
        sleep 200.milliseconds
        handle.finish(0, "terminated")
      end
      registry.find(handle.id).try(&.state).should eq("running")

      result = registry.terminate(handle.id, wait_seconds: 10)
      result.status.should eq("exited")
      result.finished.try(&.reason).should eq("terminated")
      registry.find(handle.id).should be_nil
      events.should eq(["process.started", "process.exited"])
      process.wait
    ensure
      cleanup_process(process)
    end

    it "reports already_exited when the process died before the registrant cleaned up" do
      registry = Platform::ProcessRegistry.new
      command = {% if flag?(:win32) %} "cmd" {% else %} "sh" {% end %}
      args = {% if flag?(:win32) %} ["/c", "exit 0"] {% else %} ["-c", "exit 0"] {% end %}
      process = Process.new(command, args,
        input: Process::Redirect::Close, output: Process::Redirect::Close, error: Process::Redirect::Close)
      pid = process.pid
      process.wait
      # 进程已退出但没人登记退出确认
      handle = registry.register("command.exec", pid, "true")
      result = registry.terminate(handle.id, wait_seconds: 1)
      result.status.should eq("already_exited")
      result.finished.try(&.reason).should eq("exited")
      registry.find(handle.id).should be_nil
    end

    it "does not claim instant termination when the registrant never confirms" do
      registry = Platform::ProcessRegistry.new
      process = spawn_sleeper
      handle = registry.register("command.exec", process.pid, "sleep long")

      result = registry.terminate(handle.id, wait_seconds: 0)
      result.status.should eq("terminating")
      result.entry.try(&.state).should eq("terminating")
      entry_of(registry, handle.id).state.should eq("terminating")

      # 事后登记者仍能落终态（terminate 不写终态）
      handle.finish(nil, "terminated")
      registry.find(handle.id).should be_nil
      finished_of(registry, handle.id).reason.should eq("terminated")
    ensure
      cleanup_process(process)
    end

    it "returns not_found for unknown ids and ignores bytes for missing entries" do
      registry = Platform::ProcessRegistry.new
      result = registry.terminate("proc:404")
      result.status.should eq("not_found")
      result.entry.should be_nil
      registry.add_bytes("proc:404", 1)
      registry.size.should eq(0)
    end

    it "keeps concurrent register/finish snapshots consistent" do
      registry = Platform::ProcessRegistry.new
      done = Channel(Nil).new
      20.times do |index|
        spawn do
          handle = registry.register("command.exec", Process.pid, "echo #{index}")
          sleep 2.milliseconds
          handle.finish(0, "exited")
          done.send(nil)
        end
      end
      20.times { done.receive }
      wait_for_registry(registry)
      registry.size.should eq(0)
      registry.finished_list.size.should eq(20)
    end
  end
end

private def entry_of(registry : Sebas::Platform::ProcessRegistry, id : String) : Sebas::Platform::ProcessRegistry::Entry
  registry.find(id) || raise "entry #{id} missing from the registry"
end

private def finished_of(registry : Sebas::Platform::ProcessRegistry, id : String) : Sebas::Platform::ProcessRegistry::Finished
  registry.finished_for(id) || raise "finished record #{id} missing from the registry"
end

private def spawn_sleeper : Process
  command = {% if flag?(:win32) %} "cmd" {% else %} "sh" {% end %}
  args = {% if flag?(:win32) %}
           ["/c", "ping -n 60 127.0.0.1 > NUL"]
         {% else %}
           ["-c", "sleep 60"]
         {% end %}
  Process.new(command, args,
    input: Process::Redirect::Close,
    output: Process::Redirect::Close,
    error: Process::Redirect::Close)
end

private def cleanup_process(process : Process?) : Nil
  return unless process
  process.terminate rescue nil
  process.wait rescue nil
end

private def wait_for_registry(registry : Sebas::Platform::ProcessRegistry) : Bool
  deadline = Time.instant + 5.seconds
  until Time.instant > deadline
    return true if registry.size == 0
    sleep 5.milliseconds
  end
  registry.size == 0
end
