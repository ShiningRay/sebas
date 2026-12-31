# frozen_string_literal: true

# spec-external-ok: M12.5-WP6 E1–E12 验收复跑（#1060；契约 sebas-cli-agent-facing.md
# §9、WBS m12-sebas-cli.md §6）。隔离真实 gateway + FakeProvider + 真实 CLI.run，
# 汇总复跑 No-Go 敏感面：帮助/未知命令、双模输出、退出码矩阵 0–6、认证、脱敏、
# 事件有界、P1 messages.send/agents.get、P2 doctor；无 Link 注解依赖。
# E11/SKILL 细目由 spec/platform/cli/skill_md_spec.cr 与 doctor_command_spec.cr
# 承载，此处复跑其网关在线断言。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/sebas"
require "../../src/platform/cli/cli_p1_catalog"

private class Wp6AccTtyIO < IO
  getter buffer = IO::Memory.new

  def tty? : Bool
    true
  end

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @buffer.write(slice)
  end

  def output : String
    @buffer.to_s
  end
end

private def wp6acc_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-m12-5-wp6-acc", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def wp6acc_config : String
  <<-YAML
    gateway:
      http: { port: 0, token: wp6-http-token }
      ipc: { port: 0 }
    providers:
      fake:
        protocol: openai-compatible
        base_url: http://127.0.0.1:1/v1
        api_key: wp6-provider-secret
    agents:
      main: { model: chat, provider: fake, display_name: Main Agent }
      worker: { model: chat, provider: fake }
    YAML
end

private def wp6acc_secrets : Array(String)
  ["wp6-http-token", "wp6-provider-secret"]
end

private def wp6acc_with_gateway(name : String, &)
  root = wp6acc_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  config_path = home / "config.yaml"
  yaml = wp6acc_config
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
    ::Sebas::Providers::FakeProvider.new(agent.model, ["wp6 ack"])
  end
  discovery = data_dir / "ipc" / "discovery.json"
  begin
    gateway.run
    deadline = Time.instant + 10.seconds
    until File.exists?(discovery)
      raise "gateway discovery timeout" if Time.instant > deadline
      sleep 10.milliseconds
    end
    meta = JSON.parse(File.read(discovery)).as_h
    yield({gateway: gateway, home: home, root: root, data_dir: data_dir,
           config_path: config_path, discovery: discovery, token: meta["token"].as_s})
  ensure
    gateway.shutdown rescue nil
    ::Sebas::Platform::Config::CURRENT.set(previous_config)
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
    wp6acc_cleanup(root)
  end
end

private def wp6acc_cleanup(path : Path) : Nil
  5.times do
    begin
      FileUtils.rm_rf(path)
      return unless Dir.exists?(path)
    rescue
      nil
    end
    sleep 20.milliseconds
  end
end

private def wp6acc_run(args : Array(String), stdin : String = "", stdout_io : IO? = nil) : {Int32, String, String}
  output = stdout_io || IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  out_text = output.is_a?(Wp6AccTtyIO) ? output.as(Wp6AccTtyIO).output : output.to_s
  {code, out_text, error_text.to_s}
end

private def wp6acc_no_leak(text : String) : Nil
  wp6acc_secrets.each do |secret|
    text.should_not contain(secret), "泄露秘密: #{secret}"
  end
end

module Sebas
  describe "M12.5-WP6 E1–E12 验收复跑（#1060）" do
    it "E1/E5 帮助全集与未知命令候选；P0 命令 IPC 映射全部存在于 REGISTRY（不伪造成功）" do
      wp6acc_with_gateway("e1") do
        code, output, _ = wp6acc_run(["help"])
        code.should eq(0)
        %w[agents sessions runs approvals events message doctor accounts ipc].each do |group|
          output.should contain(group)
        end
        code, output, error_text = wp6acc_run(["agenst"])
        code.should eq(2)
        output.should eq("")
        detail = JSON.parse(error_text)
        detail["exit"].as_i.should eq(2)
        detail["error"].as_s.should contain("agenst")

        # E5：映射真实存在——REGISTRY 单源命令，或 IPC server legacy_dispatch
        # 帧表（templates/commitments/scheduling/events 等，src/admin/ipc/server.cr）。
        legacy_frames = %w[
          templates.list templates.clone sessions.lifecycle sessions.dormant
          sessions.archive sessions.gc sessions.steer sessions.steer.get
          sessions.queue.get sessions.queue.flush config.scheduling.get
          config.scheduling.validate config.scheduling.update config.scheduling.reset
          config.status config.reload metrics.scheduling events.subscribe system.health
          commitments.list commitments.get commitments.create commitments.update
          commitments.pause commitments.snooze commitments.complete commitments.cancel
          today.view today.dayend checkpoints.list deliveries.list reminders.list
          runs.list runs.get runs.replay runs.cancel recoveries.list recoveries.get
        ]
        ::Sebas::Platform::CLI::P0Catalog.commands.each do |command|
          known = ::Sebas::Admin::Service::Commands.known?(command.ipc) ||
                  legacy_frames.includes?(command.ipc)
          known.should be_true,
            "P0 命令 #{command.words.join(" ")} 映射的 #{command.ipc} 无真实路由（REGISTRY/legacy 皆无）"
        end
        wp6acc_no_leak(output)
      end
    end

    it "E4 双模输出：TTY 表格 vs 管道 JSON 单对象、--pretty、--jq、--input - 与冲突退 2" do
      wp6acc_with_gateway("e4") do
        # TTY 无 --json → 人读表格（非 JSON 单对象）；显式 --json 在 TTY 仍强制 JSON
        tty = Wp6AccTtyIO.new
        code, _, error_text = wp6acc_run(["agents", "list"], stdout_io: tty)
        code.should eq(0)
        error_text.should eq("")
        tty.output.strip.should_not start_with("{")
        tty.output.should contain("main")

        tty_json = Wp6AccTtyIO.new
        code, _, _ = wp6acc_run(["--json", "agents", "list"], stdout_io: tty_json)
        code.should eq(0)
        JSON.parse(tty_json.output).as_h["agents"].as_a.size.should eq(2)

        # 管道（非 TTY）默认 JSON 单对象
        code, output, _ = wp6acc_run(["agents", "list"])
        code.should eq(0)
        parsed = JSON.parse(output)
        parsed.as_h?.should_not be_nil
        parsed["agents"].as_a.size.should eq(2)

        pretty = wp6acc_run(["agents", "list", "--pretty"])[1]
        pretty.should contain("\n")

        code, output, _ = wp6acc_run(["agents", "list", "--jq", ".agents | length"])
        code.should eq(0)
        output.strip.should eq("2")

        stdin_req = wp6acc_run(["ipc", "system.health", "--input", "-"], %({"verbose": false}))
        stdin_req[0].should eq(0)

        body = File.tempname("wp6acc", ".json")
        File.write(body, %({"agent_id":"from-input","text":"x"}))
        code, _, error_text = wp6acc_run(["message", "send", "main", "--text", "hi", "--input", body])
        code.should eq(2)
        JSON.parse(error_text)["exit"].as_i.should eq(2)
        File.delete(body)
      end
    end

    it "E7 退出码矩阵：0/1/2/3/4/5/6 各可复现且 stderr 单行 JSON" do
      wp6acc_with_gateway("e7") do
        wp6acc_run(["health"])[0].should eq(0)                                        # 0
        wp6acc_run(["ipc", "nope.command"])[0].should eq(1)                           # 1 unknown server command
        wp6acc_run(["nope_command"])[0].should eq(2)                                  # 2 usage
        wp6acc_run(["--config", "/nonexistent/probe.yaml", "health"])[0].should eq(3) # 3 config/discovery 域

        # 4 无 token 写命令：discovery 副本去掉 token 字段 + SEBAS_DISCOVERY 指向副本
        dir = wp6acc_dir("notoken")
        Dir.mkdir_p(dir / "data" / "ipc")
        raw = File.read(Path[ENV["SEBAS_HOME"], "data", "ipc", "discovery.json"])
        tokenless = JSON.parse(raw).as_h
        tokenless.delete("token")
        File.write(dir / "data" / "ipc" / "discovery.json", tokenless.to_json)
        previous = ENV["SEBAS_DISCOVERY"]?
        ENV["SEBAS_DISCOVERY"] = (dir / "data" / "ipc" / "discovery.json").to_s
        code, output, error_text = wp6acc_run(["approvals", "approve", "x", "--by", "probe"])
        ENV["SEBAS_DISCOVERY"] = previous
        code.should eq(4)
        output.should eq("")
        JSON.parse(error_text)["exit"].as_i.should eq(4)

        wp6acc_run(["agents", "get", "ghost"])[0].should eq(5) # 5 not_found
        # 6 timeout：ack-then-stall 服务器（握手成功、命令永不响应）→ 客户端超时
        stall = TCPServer.new("127.0.0.1", 0)
        stall_port = stall.local_address.port
        spawn do
          loop do
            begin
              io = stall.accept
            rescue
              break
            end
            spawn do
              begin
                io.gets
                io.puts(%({"type":"hello_ack","protocol":"sebas.ipc","version":1,"caps":[]}))
                sleep 30.seconds # 命令应答永不到达
              rescue
              end
              io.close rescue nil
            end
          end
        end
        stall_discovery = Path[ENV["SEBAS_HOME"], "data", "ipc", "discovery-stall.json"]
        meta = JSON.parse(File.read(Path[ENV["SEBAS_HOME"], "data", "ipc", "discovery.json"])).as_h
        meta["port"] = JSON::Any.new(stall_port.to_i64)
        File.write(stall_discovery, meta.to_json)
        previous_discovery = ENV["SEBAS_DISCOVERY"]?
        ENV["SEBAS_DISCOVERY"] = stall_discovery.to_s
        code, _, error_text = wp6acc_run(["health", "--timeout", "1s"])
        ENV["SEBAS_DISCOVERY"] = previous_discovery
        stall.close
        code.should eq(6)
        JSON.parse(error_text)["exit"].as_i.should eq(6)
      end
    end

    it "E8 --verbose 帧打码与 sebas ipc 逃生门（system.health 与 health 等价）" do
      wp6acc_with_gateway("e8") do
        code, _, error_text = wp6acc_run(["--verbose", "health"])
        code.should eq(0)
        error_text.should_not eq("")
        wp6acc_no_leak(error_text)

        ipc_result = wp6acc_run(["ipc", "system.health", "--json"])[1]
        direct = wp6acc_run(["health", "--json"])[1]
        JSON.parse(ipc_result).as_h.should eq(JSON.parse(direct).as_h)
      end
    end

    it "E9 事件有界：--duration 到时退 0；--limit/--duration 同用先到先收口" do
      wp6acc_with_gateway("e9") do
        started = Time.instant
        code, _, _ = wp6acc_run(["events", "subscribe", "--duration", "1"])
        elapsed = (Time.instant - started).total_seconds
        code.should eq(0)
        elapsed.should be < 10

        code, _, _ = wp6acc_run(["events", "subscribe", "--limit", "99", "--duration", "1"])
        code.should eq(0)
      end
    end

    it "E10 P1 messages.send：异步 ACK/幂等同键同 intent/异 payload 冲突；agents.get 无凭据" do
      wp6acc_with_gateway("e10") do
        first = wp6acc_run(["message", "send", "worker", "--text", "wp6 probe",
                            "--idempotency-key", "wp6-k1"])
        first[0].should eq(0)
        payload = JSON.parse(first[1])
        intent_id = payload["intent_id"].as_s
        intent_id.should start_with("cli:worker:")
        payload["status"].as_s.should eq("accepted")

        duplicate = wp6acc_run(["message", "send", "worker", "--text", "wp6 probe",
                                "--idempotency-key", "wp6-k1"])
        duplicate[0].should eq(0)
        dup_payload = JSON.parse(duplicate[1])
        dup_payload["intent_id"].as_s.should eq(intent_id)
        dup_payload["status"].as_s.should eq("duplicate")

        conflict = wp6acc_run(["message", "send", "worker", "--text", "changed",
                               "--idempotency-key", "wp6-k1"])
        conflict[0].should_not eq(0)
        JSON.parse(conflict[2])["exit"].as_i.should_not eq(6)

        single = wp6acc_run(["agents", "get", "main", "--json"])
        single[0].should eq(0)
        entry = JSON.parse(single[1]).as_h
        entry["id"].as_s.should eq("main")
        entry.has_key?("credentials").should be_false
        single[1].should_not contain("wp6-provider-secret")

        # 异步不等待：send 立即返回后 turn 由后台执行，结果经 sessions.read 可读
        deadline = Time.instant + 10.seconds
        session_key = "agent:worker:internal:cli:local"
        rows = 0
        until Time.instant > deadline
          read = wp6acc_run(["sessions", "read", session_key, "--json"])
          rows = read[1].empty? ? 0 : JSON.parse(read[1]).as_h["entries"].as_a.size
          break if rows >= 2 # 用户行 + agent 回复
          sleep 100.milliseconds
        end
        rows.should be >= 2
      end
    end

    it "E2/E11 doctor 网关在线全过；SKILL.md 与帮助一致抽查（细目见专项 spec）" do
      wp6acc_with_gateway("e11") do
        code, output, _ = wp6acc_run(["doctor", "--json"])
        code.should eq(0)
        payload = JSON.parse(output).as_h
        payload["ok"].as_bool.should be_true
        payload["checks"].as_a.all?(&.as_h.["ok"].as_bool).should be_true

        code, _, _ = wp6acc_run(["help"])
        code.should eq(0)
        File.exists?(Path[__DIR__, "../../docs/skills/sebas-cli/SKILL.md"]).should be_true
        skill = File.read(Path[__DIR__, "../../docs/skills/sebas-cli/SKILL.md"])
        %w[message send doctor events subscribe].each do |word|
          skill.should contain(word)
        end
        # P2 方向（logs/usage/secrets/cron/memory）不得写成 sebas 命令
        ["logs", "usage", "cron", "memory"].each do |word|
          skill.should_not contain("sebas #{word}")
        end
        skill.should_not contain("sebas secrets")
      end
    end

    it "E2/E3 无 gateway：discovery 缺失退 3 且 stderr 单行 JSON；不崩不挂" do
      dir = wp6acc_dir("nogw")
      Dir.mkdir_p(dir / "home")
      File.write(dir / "home" / "config.yaml", "gateway:\n  http: { port: 0 }\n  ipc: { port: 0 }\nagents:\n  main: { model: fake/chat }\n")
      previous_home = ENV["SEBAS_HOME"]?
      previous_discovery = ENV["SEBAS_DISCOVERY"]?
      ENV["SEBAS_HOME"] = dir.to_s
      ENV.delete("SEBAS_DISCOVERY")
      begin
        code, output, error_text = wp6acc_run(["health", "--timeout", "2s"])
        code.should eq(3)
        output.should eq("")
        JSON.parse(error_text)["exit"].as_i.should eq(3)
      ensure
        if previous_home
          ENV["SEBAS_HOME"] = previous_home
        else
          ENV.delete("SEBAS_HOME")
        end
        if previous_discovery
          ENV["SEBAS_DISCOVERY"] = previous_discovery
        else
          ENV.delete("SEBAS_DISCOVERY")
        end
        FileUtils.rm_rf(dir)
      end
    end
  end
end
