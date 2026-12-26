# frozen_string_literal: true

require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../../src/sebas"

private def cli1056_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1056", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1056_settle : Nil
  Fiber.yield
  GC.collect
  sleep 30.milliseconds
end

private def cli1056_cleanup(path : Path) : Nil
  5.times do
    begin
      FileUtils.rm_rf(path)
      return if !Dir.exists?(path)
    rescue
      nil
    end
    sleep 20.milliseconds
  end
end

private def cli1056_with_env(vars : Hash(String, String?), &) : Nil
  previous = {} of String => String?
  vars.each do |key, value|
    previous[key] = ENV[key]?
    if value
      ENV[key] = value
    else
      ENV.delete(key)
    end
  end
  begin
    yield
  ensure
    previous.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

private def cli1056_run(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def cli1056_ok(args : Array(String), stdin : String = "") : JSON::Any
  code, output, error_text = cli1056_run(args, stdin)
  code.should eq(0)
  error_text.should eq("")
  JSON.parse(output)
end

private def cli1056_error(args : Array(String), expected : Int32, stdin : String = "") : JSON::Any
  code, output, error_text = cli1056_run(args, stdin)
  code.should eq(expected)
  output.should eq("")
  lines = error_text.lines
  lines.size.should eq(1)
  payload = JSON.parse(lines.first)
  payload["exit"].as_i.should eq(expected)
  payload["error"].as_s.should_not be_empty
  payload.as_h.has_key?("command").should be_true
  payload.as_h.has_key?("detail").should be_true
  payload
end

private def cli1056_wait(seconds : Time::Span = 10.seconds, &block : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if block.call
    sleep 10.milliseconds
  end
  block.call
end

private def cli1056_config_yaml : String
  <<-YAML
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
      session:
        steer:
          enabled: true
    agents:
      main: { model: fake/chat, display_name: Main Agent }
      worker: { model: fake/chat, display_name: Worker Agent }
    YAML
end

private def cli1056_with_gateway(name : String, &)
  root = cli1056_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  config_path = home / "config.yaml"
  yaml = cli1056_config_yaml
  File.write(config_path, yaml)
  data_dir = home / "data"
  previous_config = ::Sebas::Platform::Config::CURRENT.get
  previous_home = ENV["SEBAS_HOME"]?
  previous_token = ENV["SEBAS_TOKEN"]?
  previous_discovery = ENV["SEBAS_DISCOVERY"]?
  previous_no_color = ENV["NO_COLOR"]?
  ENV["SEBAS_HOME"] = home.to_s
  ENV.delete("SEBAS_TOKEN")
  ENV.delete("SEBAS_DISCOVERY")
  ENV.delete("NO_COLOR")
  config = ::Sebas::Platform::Config::Loader.from_content(yaml, home)
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir, config_path.to_s) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
  discovery = data_dir / "ipc" / "discovery.json"
  begin
    gateway.run
    cli1056_wait(10.seconds) { File.exists?(discovery) }.should be_true
    meta = JSON.parse(File.read(discovery)).as_h
    token = meta["token"].as_s
    yield({
      gateway:     gateway,
      home:        home,
      root:        root,
      data_dir:    data_dir,
      config_path: config_path,
      yaml:        yaml,
      discovery:   discovery,
      token:       token,
    })
  ensure
    gateway.shutdown rescue nil
    cli1056_cleanup(root)
    if previous_home
      ENV["SEBAS_HOME"] = previous_home
    else
      ENV.delete("SEBAS_HOME")
    end
    if previous_token
      ENV["SEBAS_TOKEN"] = previous_token
    else
      ENV.delete("SEBAS_TOKEN")
    end
    if previous_discovery
      ENV["SEBAS_DISCOVERY"] = previous_discovery
    else
      ENV.delete("SEBAS_DISCOVERY")
    end
    if previous_no_color
      ENV["NO_COLOR"] = previous_no_color
    else
      ENV.delete("NO_COLOR")
    end
    ::Sebas::Platform::Config::CURRENT.set(previous_config)
    cli1056_settle
  end
end

private def cli1056_seed(gateway : ::Sebas::Platform::CLI::Gateway,
                         data_dir : Path) : {String, String}
  template_dir = data_dir / "templates" / "demo-tpl"
  Dir.mkdir_p(template_dir)
  File.write(template_dir / "SOUL.md", "You are the demo template.\n")
  session = "agent:main:test-acc:email:peer@example.com"
  archive = "agent:main:test-acc:email:archive@example.com"
  gateway.store.append_transcript(session, "user", "hello cli")
  gateway.store.append_transcript(session, "agent", "hi cli")
  gateway.lifecycle_store.touch(session, "main", "user")
  gateway.store.append_transcript(archive, "user", "archive me")
  gateway.lifecycle_store.touch(archive, "main", "user")
  gateway.store.record_intent("run:demo:evt1", "workflow_run", %({"session": "#{session}"}))
  {session, archive}
end

private def cli1056_pending_id(center : ::Sebas::Orchestration::Approvals::Center,
                               run_id : String) : String
  deadline = Time.instant + 5.seconds
  while Time.instant < deadline
    pending = center.pending_requests.find { |request| request.run_id == run_id }
    return pending.id if pending
    sleep 20.milliseconds
  end
  raise "approval request not pending for #{run_id}"
end

private def cli1056_receive_decision(channel : Channel(::Sebas::Orchestration::Approvals::Decision)) : ::Sebas::Orchestration::Approvals::Decision
  decision : ::Sebas::Orchestration::Approvals::Decision? = nil
  select
  when value = channel.receive
    decision = value
  when timeout 5.seconds
    raise "approval decision timeout"
  end
  decision || raise "missing decision"
end

module Sebas
  module Platform
    module CLI
      describe "M12.5-WP2 P0 命令树：目录/帮助/真实 IPC 往返（#1056）" do
        it "E5/E6 帮助树列出全部 §4.1 P0 命令；不升格 P1/P2/fork/join；旧入口帮助保留" do
          expected_ipc = %w[
            agents.list templates.list templates.clone
            sessions.list sessions.read sessions.steer sessions.steer.get sessions.lifecycle
            sessions.dormant sessions.archive sessions.gc sessions.queue.get sessions.queue.flush
            runs.list runs.get approvals.pending approvals.approve approvals.deny
            commitments.list commitments.get commitments.create commitments.update
            commitments.pause commitments.snooze commitments.complete commitments.cancel
            today.view today.dayend checkpoints.list deliveries.list system.health
            config.status config.reload config.scheduling.get config.scheduling.validate
            config.scheduling.update config.scheduling.reset metrics.scheduling events.subscribe
          ].sort
          actual_ipc = P0Catalog.commands.map(&.ipc)
          actual_ipc.uniq!
          actual_ipc.sort!
          actual_ipc.should eq(expected_ipc)
          P0Catalog.commands.map(&.ipc).size.should eq(expected_ipc.size)

          code, output, error_text = cli1056_run(["help"])
          code.should eq(0)
          error_text.should eq("")
          %w[agents templates sessions runs approvals commitments today checkpoints deliveries health config metrics events ipc].each do |group|
            output.should contain("sebas #{group}")
          end
          output.should contain("sebas agents import")

          _, group_help, _ = cli1056_run(["help", "sessions"])
          group_help.should contain("sessions.steer.get")
          group_help.should contain("sessions.queue.flush")
          _, template_help, _ = cli1056_run(["help", "templates", "clone"])
          template_help.should contain("--persona-patch")
          _, nested_help, _ = cli1056_run(["sessions", "steer", "get", "--help"])
          nested_help.should contain("sebas sessions steer get <session_key>")

          code, output, error_text = cli1056_run(["agents", "get", "main"])
          code.should eq(2)
          output.should eq("")
          JSON.parse(error_text)["error"].as_s.should contain("unknown agents subcommand")
          code, _, error_text = cli1056_run(["agents", "list", "--bogus"])
          code.should eq(2)
          JSON.parse(error_text)["error"].as_s.should contain("unknown option")

          %w[tools skills providers models plugins workflows recoveries onboarding bindings processes projections fork join messages].each do |name|
            CommandCatalog.known_command?(name).should be_false
            code, output, error_text = cli1056_run([name, "list"])
            code.should eq(2)
            output.should eq("")
            parsed = JSON.parse(error_text)
            parsed["exit"].as_i.should eq(2)
            parsed["error"].as_s.should contain("unknown command")
          end

          _, legacy_help, _ = cli1056_run(["help"])
          legacy_help.should contain("sebas accounts")
          legacy_help.should contain("sebas mcp")
          legacy_help.should contain("sebas gateway")
        end

        it "E5/E6 读/配置/模板/运行/审批命令真实 Gateway IPC 成功与失败路径" do
          cli1056_with_gateway("p0-read") do |env|
            cli1056_seed(env[:gateway], env[:data_dir])
            gateway = env[:gateway]

            health = cli1056_ok(["health"])
            ipc_health = cli1056_ok(["ipc", "system.health"])
            health.should eq(ipc_health)
            health["status"].as_s.should eq("ok")
            cli1056_error(["health", "--bogus"], 2)
            cli1056_error(["health", "extra"], 2)

            agents = cli1056_ok(["agents", "list"])
            cli1056_ok(["--json", "agents", "list"]).should eq(agents)
            agents["agents"].as_a.map(&.["id"].as_s).should eq(["main", "worker"])
            agents["agents"].as_a.first["display_name"].as_s.should eq("Main Agent")
            _, ipc_agents_out, _ = cli1056_run(["ipc", "agents.list"])
            JSON.parse(ipc_agents_out).should eq(agents)
            pretty_code, pretty_out, pretty_err = cli1056_run(["agents", "list", "--pretty"])
            pretty_code.should eq(0)
            pretty_err.should eq("")
            pretty_out.should contain("display_name")
            pretty_out.should contain("Main Agent")
            if Jq.available?
              jq_code, jq_out, jq_err = cli1056_run(["agents", "list", "--jq", ".agents[0].id"])
              jq_code.should eq(0)
              jq_err.should eq("")
              jq_out.strip.should eq("main")
            end

            templates = cli1056_ok(["templates", "list"])
            templates["templates"].as_a.map(&.as_s).should contain("demo-tpl")
            cli1056_error(["templates", "list", "--bogus"], 2)
            cloned = cli1056_ok(["templates", "clone", "demo-tpl", "clone-one", "--persona-patch", "extra persona"])
            cloned["id"].as_s.should eq("clone-one")
            cloned["source"].as_s.should eq("library")
            File.read(env[:data_dir] / "agents" / "clone-one" / "SOUL.md").should contain("extra persona")
            cli1056_error(["templates", "clone", "demo-tpl", "clone-one"], 1)
            cli1056_error(["templates", "clone", "no-such", "new-one"], 1)
            cli1056_error(["templates", "clone", "demo-tpl"], 2)
            import_code, _, _ = cli1056_run(["agents", "import"])
            import_code.should eq(1)

            status = cli1056_ok(["config", "status"])
            status["reload"].as_s.should contain("config.reload")
            cli1056_error(["config", "status", "--bogus"], 2)
            reloaded = cli1056_ok(["config", "reload"])
            reloaded["accepted"].as_bool.should be_true
            File.write(env[:config_path], "agents:\n  main:\n    model: \"\"\n")
            alt_config = env[:root] / "alt-config.yaml"
            File.write(alt_config, env[:yaml])
            cli1056_with_env({"SEBAS_DISCOVERY" => env[:discovery].to_s}) do
              rejected = cli1056_ok(["config", "reload", "--config", alt_config.to_s])
              rejected["accepted"].as_bool.should be_false
              rejected["errors"].as_a.should_not be_empty
            end
            File.write(env[:config_path], env[:yaml])
            cli1056_ok(["config", "reload"])["accepted"].as_bool.should be_true

            sched = cli1056_ok(["config", "scheduling", "get"])
            sched["revision"].as_i.should eq(0)
            sched["effective"]["gateway"]["batch_mode"].as_s.should eq("queue")
            cli1056_error(["config", "scheduling", "get", "--bogus"], 2)
            validated = cli1056_ok(["config", "scheduling", "validate", "--yaml", "batch_mode: debounce\n"])
            validated["valid"].as_bool.should be_true
            cli1056_error(["config", "scheduling", "validate", "--yaml", "unknown_key: broken\n"], 1)
            cli1056_error(["config", "scheduling", "validate"], 2)
            updated = cli1056_ok(["config", "scheduling", "update", "--scope", "gateway",
                                  "--yaml", "batch_mode: debounce\n", "--operator", "cli",
                                  "--expected-revision", "0", "--flush-on-policy-change"])
            updated["revision"].as_i.should eq(1)
            updated["scope"].as_s.should eq("gateway")
            cli1056_error(["config", "scheduling", "update", "--yaml", "batch_mode: queue\n",
                           "--expected-revision", "99"], 1)
            cli1056_error(["config", "scheduling", "update"], 2)
            reset = cli1056_ok(["config", "scheduling", "reset", "--scope", "gateway", "--expected-revision", "1"])
            reset["revision"].as_i.should eq(2)
            cli1056_error(["config", "scheduling", "reset", "--scope", "gateway", "--expected-revision", "99"], 1)

            metrics = cli1056_ok(["metrics", "scheduling"])
            metrics.as_h.has_key?("scheduler_counters").should be_true
            metrics.as_h.has_key?("steer_by_status").should be_true
            metrics.as_h.has_key?("recovery_batches").should be_true
            cli1056_error(["metrics", "scheduling", "--bogus"], 2)

            runs = cli1056_ok(["runs", "list"])
            runs["runs"].as_a.map(&.["run_id"].as_s).should contain("run:demo:evt1")
            run = cli1056_ok(["runs", "get", "run:demo:evt1"])
            run["run_id"].as_s.should eq("run:demo:evt1")
            run["event_count"].as_i.should eq(0)
            cli1056_error(["runs", "get", "nope"], 5)
            cli1056_error(["runs", "list", "--state", "bogus"], 1)
            cli1056_error(["runs", "get"], 2)

            approve_done = Channel(::Sebas::Orchestration::Approvals::Decision).new(1)
            spawn do
              approve_done.send(gateway.approvals.request("command.exec", "echo approve", "run:cli-approve", false, "manual", 30))
            end
            approve_id = cli1056_pending_id(gateway.approvals, "run:cli-approve")
            pending = cli1056_ok(["approvals", "list"])
            pending["pending"].as_a.map(&.["id"].as_s).should contain(approve_id)
            approved = cli1056_ok(["approvals", "approve", approve_id, "--by", "alice"])
            approved["decision"].as_s.should eq("approved")
            approve_decision = cli1056_receive_decision(approve_done)
            approve_decision.approved.should be_true
            approve_decision.reason.should contain("approved by alice")

            deny_done = Channel(::Sebas::Orchestration::Approvals::Decision).new(1)
            spawn do
              deny_done.send(gateway.approvals.request("command.exec", "echo deny", "run:cli-deny", false, "manual", 30))
            end
            deny_id = cli1056_pending_id(gateway.approvals, "run:cli-deny")
            denied = cli1056_ok(["approvals", "deny", deny_id, "--by", "bob"])
            denied["decision"].as_s.should eq("denied")
            deny_decision = cli1056_receive_decision(deny_done)
            deny_decision.approved.should be_false
            deny_decision.reason.should contain("denied by bob")

            cli1056_error(["approvals", "approve", "approval:missing"], 1)
            cli1056_error(["approvals", "deny", "approval:missing"], 1)
            cli1056_error(["approvals", "approve"], 2)
            cli1056_error(["approvals", "deny"], 2)
          end
        end

        it "E5/E6 sessions 子命令真实 IPC：read/steer/steer get/lifecycle/dormant/archive/gc/queue" do
          cli1056_with_gateway("p0-sessions") do |env|
            session, archive = cli1056_seed(env[:gateway], env[:data_dir])

            listed = cli1056_ok(["sessions", "list"])
            listed["sessions"].as_a.map(&.as_s).should contain(session)
            filtered = cli1056_ok(["sessions", "list", "--status", "active", "--kind", "user", "--agent-id", "main"])
            filtered["sessions"].as_a.map(&.as_s).should contain(session)
            cli1056_error(["sessions", "list", "--status", "bogus"], 1)

            read = cli1056_ok(["sessions", "read", session])
            entries = read["entries"].as_a
            entries.size.should eq(2)
            first_entry = JSON.parse(entries.first.as_s)
            first_entry["content"].as_s.should eq("hello cli")
            first_cursor = first_entry["cursor"].as_i64
            tail = cli1056_ok(["sessions", "read", session, "--after-cursor", first_cursor.to_s, "--limit", "1"])
            tail["entries"].as_a.size.should eq(1)
            cli1056_error(["sessions", "read", session, "--limit", "0"], 1)
            cli1056_error(["sessions", "read"], 2)

            steered = cli1056_ok(["sessions", "steer", session, "--payload", "switch language",
                                  "--turn-id", "turn-1", "--generation", "2"])
            steered["status"].as_s.should eq("queued")
            steered["reason"].as_s.should eq("no_active_turn")
            steered["turn_id"].as_s.should eq("turn-1")
            steered["generation"].as_i.should eq(2)
            cli1056_error(["sessions", "steer", session], 2)
            cli1056_error(["sessions", "steer", "--payload", "x"], 2)
            cli1056_error(["sessions", "steer", session, "--payload", "x", "--generation", "nope"], 2)

            steer_read = cli1056_ok(["sessions", "steer", "get", session])
            steer_read["session_key"].as_s.should eq(session)
            steer_read.as_h.has_key?("counts").should be_true
            steer_read.as_h.has_key?("steers").should be_true
            cli1056_error(["sessions", "steer", "get"], 2)

            lifecycle = cli1056_ok(["sessions", "lifecycle", "--status", "active"])
            lifecycle["sessions"].as_a.map(&.["session_key"].as_s).should contain(session)
            cli1056_error(["sessions", "lifecycle", "--bogus"], 2)

            archived = cli1056_ok(["sessions", "archive", archive])
            archived["archived"].as_s.should eq(archive)
            collected = cli1056_ok(["sessions", "gc", "--archive-dir", "archived-cli", "--confirm"])
            collected["collected"].as_i.should eq(1)
            cli1056_error(["sessions", "archive", "agent:main:test-acc:email:missing@example.com"], 1)
            cli1056_error(["sessions", "archive"], 2)
            cli1056_error(["sessions", "gc"], 2)

            dormant = cli1056_ok(["sessions", "dormant", "--older-than-days", "0"])
            dormant["dormant"].as_a.map(&.as_s).should contain(session)
            cli1056_error(["sessions", "dormant", "--older-than-days=-1"], 1)
            cli1056_error(["sessions", "dormant", "--older-than-days"], 2)

            queue = cli1056_ok(["sessions", "queue", "get", session])
            queue["session_key"].as_s.should eq(session)
            queue["batches"].as_a.should be_a(Array(JSON::Any))
            queue.as_h.has_key?("in_flight").should be_true
            queue.as_h.has_key?("pending_load").should be_true
            empty_queue = cli1056_ok(["sessions", "queue", "get", "agent:main:test-acc:email:none@example.com"])
            empty_queue["batches"].as_a.should be_empty
            cli1056_error(["sessions", "queue", "get"], 2)
            flushed = cli1056_ok(["sessions", "queue", "flush", session])
            flushed["session_key"].as_s.should eq(session)
            flushed.as_h.has_key?("sealed_buckets").should be_true
            cli1056_error(["sessions", "queue", "flush"], 2)
            cli1056_error(["sessions", "queue"], 2)
          end
        end

        it "E5/E6 commitments/today/checkpoints/deliveries 真实 IPC 读写与 --input/冲突" do
          cli1056_with_gateway("p0-commitments") do |env|
            gateway = env[:gateway]
            created = cli1056_ok(["commitments", "create", "--outcome", "写周报", "--owner", "alice", "--source", "cli"])
            commitment = created["commitment"]
            id = commitment["id"].as_s
            commitment["state"].as_s.should eq("dormant")
            commitment["outcome"].as_s.should eq("写周报")
            commitment["owner"].as_s.should eq("alice")
            cli1056_error(["commitments", "create"], 2)
            cli1056_error(["commitments", "create", "--outcome", "x", "--state", "bogus"], 1)

            input_file = env[:root] / "create.json"
            File.write(input_file, %({"outcome":"from input","state":"ready"}))
            from_input = cli1056_ok(["commitments", "create", "--input", input_file.to_s])
            from_input["commitment"]["outcome"].as_s.should eq("from input")
            from_input["commitment"]["state"].as_s.should eq("ready")
            case_conflict = cli1056_error(["commitments", "create", "--input", input_file.to_s, "--outcome", "x"], 2)
            case_conflict["error"].as_s.should contain("conflicting")
            stdin_created = cli1056_ok(["commitments", "create", "--input", "-"], %({"outcome":"from stdin"}))
            stdin_created["commitment"]["outcome"].as_s.should eq("from stdin")
            cli1056_error(["commitments", "create", "--input", "-"], 2, "{bad json")
            bad_json_file = env[:root] / "bad.json"
            File.write(bad_json_file, "[1,2]")
            cli1056_error(["commitments", "create", "--input", bad_json_file.to_s], 2)

            listed = cli1056_ok(["commitments", "list"])
            listed["commitments"].as_a.map(&.["id"].as_s).should contain(id)
            filtered = cli1056_ok(["commitments", "list", "--state", "dormant"])
            filtered["commitments"].as_a.map(&.["id"].as_s).should contain(id)
            cli1056_error(["commitments", "list", "--state"], 2)

            fetched = cli1056_ok(["commitments", "get", id])
            fetched["commitment"]["outcome"].as_s.should eq("写周报")
            cli1056_error(["commitments", "get", "cmt:missing"], 1)
            cli1056_error(["commitments", "get"], 2)

            updated = cli1056_ok(["commitments", "update", id, "--outcome", "改周报", "--paused", "true"])
            updated["commitment"]["outcome"].as_s.should eq("改周报")
            updated["commitment"]["paused"].as_bool.should be_true
            cli1056_error(["commitments", "update", id, "--paused", "maybe"], 2)
            cli1056_error(["commitments", "update", "cmt:missing", "--outcome", "x"], 1)
            cli1056_error(["commitments", "update"], 2)

            paused = cli1056_ok(["commitments", "pause", id])
            paused["commitment"]["paused"].as_bool.should be_true
            cli1056_error(["commitments", "pause", "cmt:missing"], 1)
            cli1056_error(["commitments", "pause"], 2)

            snoozed = cli1056_ok(["commitments", "snooze", id, "--condition", "after review"])
            snoozed["commitment"]["followup_policy"].as_s.should contain("after review")
            cli1056_error(["commitments", "snooze", id], 1)
            cli1056_error(["commitments", "snooze", "cmt:missing", "--condition", "x"], 1)
            cli1056_error(["commitments", "snooze"], 2)

            active_id = cli1056_ok(["commitments", "create", "--outcome", "完成测试", "--state", "ready"])["commitment"]["id"].as_s
            gateway.store.transition_commitment!(active_id, "active")
            completed = cli1056_ok(["commitments", "complete", active_id])
            completed["commitment"]["state"].as_s.should eq("completed")
            cli1056_error(["commitments", "complete", "cmt:missing"], 1)
            cli1056_error(["commitments", "complete"], 2)

            cancel_id = cli1056_ok(["commitments", "create", "--outcome", "取消测试"])["commitment"]["id"].as_s
            cancelled = cli1056_ok(["commitments", "cancel", cancel_id])
            cancelled["commitment"]["state"].as_s.should eq("cancelled")
            cli1056_error(["commitments", "cancel", "cmt:missing"], 1)
            cli1056_error(["commitments", "cancel"], 2)

            view = cli1056_ok(["today", "view", "--owner", "alice", "--capacity", "3"])
            view.as_h.has_key?("current").should be_true
            view.as_h.has_key?("tasks").should be_true
            view.as_h.has_key?("inbox").should be_true
            cli1056_error(["today", "view", "--capacity", "nope"], 2)

            narrowed = cli1056_ok(["today", "dayend", "--id", id, "--op", "narrow",
                                   "--completion-condition", "narrowed condition", "--reason", "cli check"])
            narrowed["commitment"]["completion_condition"].as_s.should eq("narrowed condition")
            narrowed["history"].as_a.should_not be_empty
            cli1056_error(["today", "dayend", "--id", id, "--op", "napping"], 1)
            cli1056_error(["today", "dayend", "--id", "cmt:missing", "--op", "complete"], 1)
            cli1056_error(["today", "dayend", "--id", id], 2)
            cli1056_error(["today", "dayend", "--op", "narrow"], 2)

            checkpoints = cli1056_ok(["checkpoints", "list", id])
            checkpoints["checkpoints"].as_a.should be_empty
            checkpoints["channel_notices"].as_a.should_not be_empty
            cli1056_ok(["checkpoints", "list", "--commitment-id", id])["checkpoints"].as_a.should be_empty
            cli1056_error(["checkpoints", "list", "cmt:missing"], 1)
            cli1056_error(["checkpoints", "list", "--commitment-id"], 2)

            deliveries = cli1056_ok(["deliveries", "list"])
            deliveries["deliveries"].as_a.should be_empty
            deliveries["channel_notices"].as_a.should_not be_empty
            cli1056_ok(["deliveries", "list", "--commitment-id", id])["deliveries"].as_a.should be_empty
            cli1056_error(["deliveries", "list", "--commitment-id"], 2)
          end
        end

        it "E6/E7 认证只透传服务端真实口径；无 token 写退 4；verbose 打码；缺 discovery 退 3" do
          cli1056_with_gateway("p0-auth") do |env|
            session, _archive = cli1056_seed(env[:gateway], env[:data_dir])
            seed_commitment = cli1056_ok(["commitments", "create", "--outcome", "auth seed"])
            seed_id = seed_commitment["commitment"]["id"].as_s

            cli1056_with_env({"SEBAS_TOKEN" => ""}) do
              cli1056_ok(["sessions", "list"])
              cli1056_ok(["templates", "list"])
              cli1056_ok(["sessions", "lifecycle"])
              cli1056_ok(["commitments", "list"])
              cli1056_ok(["commitments", "get", seed_id])
              cli1056_ok(["checkpoints", "list", seed_id])
              cli1056_ok(["deliveries", "list"])
              cli1056_ok(["today", "view"])
              cli1056_ok(["runs", "list"])
              cli1056_ok(["runs", "get", "run:demo:evt1"])
              cli1056_ok(["sessions", "steer", "get", session])
              cli1056_ok(["sessions", "queue", "get", session])
              cli1056_ok(["metrics", "scheduling"])
              cli1056_ok(["health"])
              cli1056_ok(["config", "status"])
              cli1056_ok(["config", "reload"])
              cli1056_ok(["config", "scheduling", "get"])

              write_or_registry = [
                ["agents", "list"],
                ["sessions", "read", session],
                ["approvals", "list"],
                ["templates", "clone", "demo-tpl", "clone-noauth"],
                ["sessions", "steer", session, "--payload", "x"],
                ["sessions", "dormant"],
                ["sessions", "archive", session],
                ["sessions", "gc", "--confirm"],
                ["sessions", "queue", "flush", session],
                ["approvals", "approve", "approval:missing"],
                ["approvals", "deny", "approval:missing"],
                ["commitments", "create", "--outcome", "x"],
                ["commitments", "update", seed_id, "--outcome", "x"],
                ["commitments", "pause", seed_id],
                ["commitments", "snooze", seed_id, "--condition", "x"],
                ["commitments", "complete", seed_id],
                ["commitments", "cancel", seed_id],
                ["today", "dayend", "--id", seed_id, "--op", "narrow"],
                ["config", "scheduling", "update", "--yaml", "batch_mode: queue\n"],
                ["config", "scheduling", "reset"],
              ]
              write_or_registry.each do |args|
                denied = cli1056_error(args, 4)
                denied["error"].as_s.should contain("requires an authenticated hello handshake")
              end
            end

            code, output, error_text = cli1056_run(["--verbose", "agents", "list"])
            code.should eq(0)
            output.should_not contain(env[:token])
            error_text.should contain("[verbose]")
            error_text.should contain(Redactor::MASK)
            error_text.should_not contain(env[:token])
            JSON.parse(output)["agents"].as_a.map(&.["id"].as_s).should eq(["main", "worker"])

            missing_discovery = env[:root] / "missing-discovery.json"
            cli1056_with_env({"SEBAS_DISCOVERY" => missing_discovery.to_s}) do
              missing = cli1056_error(["health"], 3)
              missing["error"].as_s.should contain("discovery")
              write_missing = cli1056_error(["commitments", "create", "--outcome", "x"], 3)
              write_missing["exit"].as_i.should eq(3)
            end
          end
        end
      end
    end
  end
end
