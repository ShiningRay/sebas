require "spec"
require "file_utils"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/platform/store/store"
require "../../src/orchestration/approvals/approvals"
require "../../src/platform/process_registry"
require "../../src/sessions/scheduling/steer"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/sessions/compaction/compactor" # lifecycle.cr 只引用类型、不 require（全量 spec 由别处载入）
require "../../src/agents/agents"
require "../../src/orchestration/runs_view"

private def await(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

private def process_admin_store : Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
  Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

private def spawn_admin_sleeper : Process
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

# 等到审批中心出现指定工具的首个 pending 请求；不等则抛错（比 not_nil! 更好排查）。
private def await_pending(center : Sebas::Orchestration::Approvals::Center, tool : String) : Sebas::Orchestration::Approvals::Request
  appeared = await do
    center.pending_requests.any? { |request| request.tool == tool }
  end
  appeared.should be_true
  center.pending_requests.find { |request| request.tool == tool } || raise "no pending #{tool} request appeared"
end

module Sebas
  describe "IPC processes.* (M8.5-WP1 #587)" do
    it "gates processes.list behind the hello token (explicit Q2=A exception)" do
      store = process_admin_store
      data_dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.process_registry = Platform::ProcessRegistry.new
      server.listen
      begin
        # 匿名连接：无 token 的 hello 不算认证，list 也必须拒绝。
        raw = TCPSocket.new("127.0.0.1", server.port)
        raw.sync = true
        raw.read_timeout = 3.seconds
        raw.puts(Admin::IPC::Hello.new(Admin::IPC::PROTOCOL, Admin::IPC::VERSION,
          Admin::IPC::CAPABILITIES, nil).to_frame)
        raw.gets.should_not be_nil
        raw.puts({type: "processes.list", id: "1", data: {} of String => JSON::Any}.to_json)
        reply = raw.gets.should_not be_nil
        JSON.parse(reply)["error"].as_s.should contain("requires an authenticated hello handshake")
        raw.close
      ensure
        server.close rescue nil
      end
    end

    it "serves list/finished shapes, filters state and truncates long commands" do
      store = process_admin_store
      data_dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
      registry = Platform::ProcessRegistry.new
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.process_registry = registry
      server.listen
      begin
        long_command = "echo " + "x" * 600
        handle = registry.register("command.exec", Process.pid, long_command,
          cwd: "/tmp/work", owner_ref: "session:abc", timeout_ms: 500, pgid_or_job: "-123")
        done = registry.register("plugin.action", Process.pid, "hook")
        done.finish(0, "exited")

        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil

        listed = client.request("processes.list").should_not be_nil
        listed["ok"].as_bool.should be_true
        processes = listed["payload"]["processes"].as_a
        processes.size.should eq(1)
        item = processes[0]
        item["id"].as_s.should eq(handle.id)
        item["source"].as_s.should eq("command.exec")
        item["cwd"].as_s.should eq("/tmp/work")
        item["owner"].as_s.should eq("session:abc")
        item["timeout_ms"].as_i64.should eq(500)
        item["pgid_or_job"].as_s.should eq("-123")
        item["state"].as_s.should eq("running")
        # 命令行截断：不把 600+ 字符原样透传，但保留前缀
        item["command"].as_s.size.should be <= 512
        item["command"].as_s.should contain("echo ")
        # 列表不透传输出内容（Proposal #511 §1）
        %w[stdout stderr output].each { |key| item.as_h.has_key?(key).should be_false }

        finished = listed["payload"]["finished"].as_a
        finished.size.should eq(1)
        finished[0]["id"].as_s.should eq(done.id)
        finished[0]["exit_code"].as_i64.should eq(0)
        finished[0]["reason"].as_s.should eq("exited")

        filtered = client.request("processes.list", {"state" => JSON::Any.new("running")}).should_not be_nil
        filtered["payload"]["processes"].as_a.size.should eq(1)
        empty = client.request("processes.list", {"state" => JSON::Any.new("terminating")}).should_not be_nil
        empty["payload"]["processes"].as_a.size.should eq(0)

        invalid = client.request("processes.list", {"state" => JSON::Any.new("zombie")}).should_not be_nil
        invalid["ok"].as_bool.should be_false
        invalid["error"].as_s.should contain("invalid state")

        handle.finish(0, "exited")
      ensure
        server.close rescue nil
      end
    end

    it "denies terminate in unattended runs without creating a pending approval" do
      store = process_admin_store
      data_dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
      registry = Platform::ProcessRegistry.new
      center = Orchestration::Approvals::Center.new(store)
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.process_registry = registry
      server.approvals_center = center
      server.listen
      begin
        handle = registry.register("command.exec", Process.pid, "echo hi")
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil

        response = client.request("processes.terminate",
          {"process_id" => JSON::Any.new(handle.id), "unattended" => JSON::Any.new(true)}).should_not be_nil
        response["ok"].as_bool.should be_false
        response["error"].as_s.should contain("unattended")
        center.pending_requests.should be_empty
        registry.find(handle.id).should_not be_nil

        missing = client.request("processes.terminate", {"process_id" => JSON::Any.new("proc:404")}).should_not be_nil
        missing["ok"].as_bool.should be_false
        missing["error"].as_s.should contain("process not found")
        handle.finish(0, "exited")
      ensure
        server.close rescue nil
      end
    end

    it "denies terminate when the operator rejects the approval" do
      store = process_admin_store
      data_dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
      registry = Platform::ProcessRegistry.new
      center = Orchestration::Approvals::Center.new(store)
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.process_registry = registry
      server.approvals_center = center
      server.listen
      begin
        process = spawn_admin_sleeper
        handle = registry.register("command.exec", process.pid, "sleep 60")
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil

        approver_done = Channel(Nil).new
        spawn do
          await do
            center.pending_requests.any? { |request| request.tool == "processes.terminate" }
          end
          pending = await_pending(center, "processes.terminate")
          center.deny(pending.id, "spec")
          approver_done.send(nil)
        end

        response = client.request("processes.terminate", {"process_id" => JSON::Any.new(handle.id)}).should_not be_nil
        approver_done.receive
        response["ok"].as_bool.should be_false
        response["error"].as_s.should contain("denied")
        # 拒绝后进程未动，登记仍在 running
        registry.find(handle.id).try(&.state).should eq("running")
        handle.finish(nil, "exited")
      ensure
        cleanup = process
        if cleanup
          cleanup.terminate rescue nil
          cleanup.wait rescue nil
        end
        server.close rescue nil
      end
    end

    it "terminates through approval, then waits for the registrant's exit confirmation" do
      store = process_admin_store
      data_dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
      registry = Platform::ProcessRegistry.new
      center = Orchestration::Approvals::Center.new(store)
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.process_registry = registry
      server.approvals_center = center
      server.listen
      begin
        process = spawn_admin_sleeper
        handle = registry.register("command.exec", process.pid, "sleep 60")
        # 登记者：进程真正退出后才落终态（模拟工具执行器 ensure 里的 finish）
        spawn do
          status = process.wait
          # POSIX 上被 SIGKILL 的进程没有 exit code，`exit_code` 会抛
          # "Abnormal exit has no exit code"；登记者必须用可空读法。
          handle.finish(status.exit_code?, "terminated")
        end
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil

        approver_done = Channel(Nil).new
        spawn do
          await do
            center.pending_requests.any? { |request| request.tool == "processes.terminate" }
          end
          pending = await_pending(center, "processes.terminate")
          # args_summary 必须是服务端从登记表构造的，不是客户端给的
          pending.args_summary.should contain(handle.id)
          pending.args_summary.should contain("sleep 60")
          center.approve(pending.id, "spec")
          approver_done.send(nil)
        end

        response = client.request("processes.terminate", {"process_id" => JSON::Any.new(handle.id)}).should_not be_nil
        approver_done.receive
        response["ok"].as_bool.should be_true
        payload = response["payload"]
        payload["status"].as_s.should eq("exited")
        payload["finished"]["id"].as_s.should eq(handle.id)
        payload["finished"]["reason"].as_s.should eq("terminated")
        registry.find(handle.id).should be_nil
        registry.finished_for(handle.id).should_not be_nil
      ensure
        cleanup = process
        if cleanup
          cleanup.terminate rescue nil
          cleanup.wait rescue nil
        end
        server.close rescue nil
      end
    end

    it "returns not available when the registry is not wired" do
      store = process_admin_store
      data_dir = Path[Dir.tempdir, "sebas-process-admin-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil
        response = client.request("processes.list").should_not be_nil
        response["ok"].as_bool.should be_false
        response["error"].as_s.should contain("not available")
      ensure
        server.close rescue nil
      end
    end
  end
end
