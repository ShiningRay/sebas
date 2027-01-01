require "spec"
require "file_utils"
require "log/spec"
require "random/secure"
require "../../../src/sebas"

class Cli1055TtyIO < IO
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

private def cli1055_with_env(vars : Hash(String, String?), &)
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

private def cli1055_tmp(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1055-unit", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1055_error(&) : Sebas::Platform::CLI::Error
  begin
    yield
  rescue ex : Sebas::Platform::CLI::Error
    return ex
  end
  raise "expected CLI::Error"
end

module Sebas
  module Platform
    module CLI
      describe "CLI 核心：配置/路径发现（M12.5-WP1 #1055）" do
        it "与 gateway 同源：SEBAS_HOME/config/data_dir/discovery；SEBAS_DISCOVERY/TOKEN/NO_COLOR；忽略 SEBAS_CONFIG/HTTP env" do
          dir = cli1055_tmp("context")
          home = dir / "home"
          Dir.mkdir_p(home)
          File.write(home / "config.yaml", "gateway:\n  data_dir: var/data\nagents:\n  main: { model: fake/chat }\n")
          begin
            env = {
              "SEBAS_HOME"       => home.to_s,
              "SEBAS_DISCOVERY"  => "alt/discovery.json",
              "SEBAS_TOKEN"      => "override-token",
              "NO_COLOR"         => "1",
              "SEBAS_CONFIG"     => (dir / "ignored.yaml").to_s,
              "SEBAS_HTTP_TOKEN" => "must-be-ignored",
            }
            ctx = Context.resolve(env: env, cwd: dir, load_env: false)
            ctx.home.should eq(home.expand)
            ctx.config_path.should eq((home / "config.yaml").expand)
            ctx.data_dir.should eq((home / "var/data").expand(base: home))
            ctx.discovery_overridden?.should be_true
            ctx.discovery_path.should eq((dir / "alt/discovery.json").expand)
            ctx.token_overridden?.should be_true
            ctx.token_override.should eq("override-token")
            ctx.no_color?.should be_true
            ctx.config.try(&.gateway.data_dir).should eq("var/data")

            # 未设置 SEBAS_DISCOVERY：discovery = <data_dir>/ipc/discovery.json；
            # SEBAS_CONFIG/HTTP env 不改变 config/discovery。
            plain_env = {
              "SEBAS_HOME"       => home.to_s,
              "SEBAS_CONFIG"     => (dir / "ignored.yaml").to_s,
              "SEBAS_HTTP_TOKEN" => "ignored",
              "NO_COLOR"         => "",
            }
            plain = Context.resolve(env: plain_env, cwd: dir, load_env: false)
            plain.discovery_overridden?.should be_false
            plain.discovery_path.should eq((home / "var/data/ipc/discovery.json").expand)
            plain.config_path.should eq((home / "config.yaml").expand)
            plain.token_overridden?.should be_false
            plain.no_color?.should be_false

            # 缺省 data_dir = <home>/data；空配置目录不因无 config 失败（discovery 由后续连接判定）。
            empty_home = dir / "empty-home"
            Dir.mkdir_p(empty_home)
            empty = Context.resolve(env: {"SEBAS_HOME" => empty_home.to_s}, cwd: dir, load_env: false)
            empty.config.should be_nil
            empty.data_dir.should eq((empty_home / "data").expand(base: empty_home))
            empty.discovery_path.should eq((empty_home / "data/ipc/discovery.json").expand)
            empty.config_path.should eq((empty_home / "config.yaml").expand)

            # 未设置 SEBAS_HOME：默认 <home_dir>/.sebas（HomeResolver 同源）。
            no_home = Context.resolve(env: {} of String => String, cwd: dir, home_dir: dir.to_s, load_env: false)
            no_home.home.should eq((dir / ".sebas").expand)
            no_home.data_dir.should eq((dir / ".sebas/data").expand)
          ensure
            FileUtils.rm_rf(dir)
          end
        end

        it "空白 SEBAS_HOME / 显式 config 缺失按连接/发现失败（退出码 3）" do
          dir = cli1055_tmp("context-errors")
          begin
            blank = cli1055_error { Context.resolve(env: {"SEBAS_HOME" => "   "}, cwd: dir, home_dir: dir.to_s, load_env: false) }
            blank.exit_code.should eq(ExitCodes::CONNECTION)
            missing = cli1055_error do
              Context.resolve(explicit_config: (dir / "nope.yaml").to_s,
                env: {"SEBAS_HOME" => dir.to_s}, cwd: dir, home_dir: dir.to_s, load_env: false)
            end
            missing.exit_code.should eq(ExitCodes::CONNECTION)
            missing.error.should contain("config not found")
          ensure
            FileUtils.rm_rf(dir)
          end
        end

        it "LogSuppress 只静默 initial_level、不写回 Log#level，异常与嵌套后捕获仍可见（#1321）" do
          log = ::Log.for("sebas.config.loader")
          previous_initial = log.initial_level
          previous_changed = log.changed_level
          begin
            # crystal spec runner 默认 initial_level=:none；Log.capture 只改 binding，
            # 若 with_silenced 把 effective level 写回 @level，capture 将永远看不到条目。
            log.initial_level = :none
            LogSuppress.with_silenced do
              log.level.should eq(::Log::Severity::None)
            end
            log.changed_level.should eq(previous_changed)
            ::Log.capture("*", :info) do |logs|
              log.info { "logsuppress-capture-after-silence" }
              logs.check(:info, /logsuppress-capture-after-silence/)
            end

            # 生产默认 info：嵌套退出后恢复，异常退出也恢复。
            log.initial_level = :info
            LogSuppress.with_silenced do
              LogSuppress.with_silenced { log.level.should eq(::Log::Severity::None) }
              log.level.should eq(::Log::Severity::None)
            end
            log.level.should eq(::Log::Severity::Info)
            expect_raises(Exception, "boom") do
              LogSuppress.with_silenced { raise "boom" }
            end
            log.level.should eq(::Log::Severity::Info)
          ensure
            log.initial_level = previous_initial
          end
        end
      end

      describe "CLI 核心：redaction / 退出码映射 / 参数解析 / 输出" do
        it "Redactor 递归打码 token/secret/password/api_key 等，非敏感字段保留" do
          frame = JSON.parse(%({"type":"response","id":"x","token":"TOPSECRET","password":"pw","nested":{"secret":"deep","api_key":"k","keep":"visible"},"items":[{"authorization":"Bearer abc","name":"ok"}]})).as_h
          red = Redactor.redact(frame)
          line = red.to_json
          line.should_not contain("TOPSECRET")
          line.should_not contain("pw")
          line.should_not contain("deep")
          line.should_not contain("Bearer abc")
          line.should contain(Redactor::MASK)
          line.should contain("visible")
          line.should contain("ok")
          Redactor.redact_line(%({"type":"event.test","payload":{"token":"zzz","safe":1}})).should_not contain("zzz")
          Redactor.redact_line("not json").should eq("[unparseable frame]")
        end

        it "退出码 5 只认显式登记精确映射；未认证由结构化/精确认证文案判定；其余一律 1" do
          NotFoundRegistry.register("custom.get", "exact missing")
          frame = ->(error : String, extra : String) do
            JSON.parse(%({"ok":false,"error":"#{error}"#{extra}})).as_h
          end
          ExitMapper.classify_error("custom.get", frame.call("exact missing", ""))[0].should eq(ExitCodes::NOT_FOUND)
          ExitMapper.classify_error("other.get", frame.call("exact missing", ""))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("custom.get", frame.call("exact missing!", ""))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("custom.get", frame.call("something not found", ""))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("accounts.update", frame.call("accounts.update requires an authenticated hello handshake", ""))[0].should eq(ExitCodes::AUTH)
          ExitMapper.classify_error("accounts.update", frame.call("boom", %(,"status":401)))[0].should eq(ExitCodes::AUTH)
          ExitMapper.classify_error("accounts.update", frame.call("boom", %(,"code":"unauthorized")))[0].should eq(ExitCodes::AUTH)
          ExitMapper.classify_error("accounts.update", frame.call("requires an authenticated hello handshake", ""))[0].should eq(ExitCodes::IPC)
          ExitMapper.classify_error("runs.get", frame.call("run not found", ""))[0].should eq(ExitCodes::NOT_FOUND)
        end

        it "参数解析：公共 flag、--timeout 默认 30s/解析、重复/缺值/未知/冲突、--input 合并与冲突规则" do
          flags = Args.flags([FlagSpec.new("--param", [] of String, true, true, "param", "K=V")])
          parsed = ArgParser.new(flags, "ipc").parse(["--json", "--jq", ".a", "--timeout=0.5", "--param", "a=1", "--param", "b=2", "cmd"])
          opts = Args.global_options(parsed, "ipc")
          opts.json?.should be_true
          opts.jq.should eq(".a")
          opts.timeout.should eq(0.5.seconds)
          parsed.positionals.should eq(["cmd"])
          parsed.values_of("--param").should eq(["a=1", "b=2"])

          default = Args.global_options(ArgParser.new(flags, "ipc").parse(["cmd"]), "ipc")
          default.timeout.should eq(30.seconds)
          Args.parse_timeout("2s").should eq(2.seconds)
          Args.parse_timeout("500ms").should eq(500.milliseconds)
          cli1055_error { Args.parse_timeout("0") }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { Args.parse_timeout("-1") }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { Args.parse_timeout("abc") }.exit_code.should eq(ExitCodes::USAGE)

          cli1055_error { ArgParser.new(flags, "ipc").parse(["--bogus"]) }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { ArgParser.new(flags, "ipc").parse(["--jq"]) }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { ArgParser.new(flags, "ipc").parse(["--json=yes"]) }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { ArgParser.new(flags, "ipc").parse(["--jq", ".a", "--jq", ".b"]) }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { Args.global_options(ArgParser.new(flags, "ipc").parse(["--json", "--pretty"]), "ipc") }.exit_code.should eq(ExitCodes::USAGE)
          cli1055_error { Args.global_options(ArgParser.new(flags, "ipc").parse(["--jq", ".a", "--pretty"]), "ipc") }.exit_code.should eq(ExitCodes::USAGE)

          # --input 与具名 flag：不相交合并；同字段冲突退出 2（不静默覆盖）。
          input_dir = cli1055_tmp("input")
          begin
            file = input_dir / "body.json"
            File.write(file, %({"a":"from-file","b":2}))
            input = Input.read_json_object(file.to_s, IO::Memory.new)
            merged = Input.merge_flag_values(input, {"c" => "from-flag", "d" => nil} of String => String?, command: "ipc")
            merged["a"].as_s.should eq("from-file")
            merged["b"].as_i.should eq(2)
            merged["c"].as_s.should eq("from-flag")
            merged.has_key?("d").should be_false
            conflict = cli1055_error do
              Input.merge_flag_values(input, {"a" => "from-flag"} of String => String?, command: "ipc")
            end
            conflict.exit_code.should eq(ExitCodes::USAGE)
            conflict.error.should contain("conflicting")
            conflict.error.should contain("a")
            stdin_obj = Input.read_json_object("-", IO::Memory.new(%({"x":1})), command: "ipc")
            stdin_obj["x"].as_i.should eq(1)
            bad_json = cli1055_error { Input.read_json_object("-", IO::Memory.new("{bad"), command: "ipc") }
            bad_json.exit_code.should eq(ExitCodes::USAGE)
            array_json = cli1055_error { Input.read_json_object("-", IO::Memory.new("[1,2]"), command: "ipc") }
            array_json.exit_code.should eq(ExitCodes::USAGE)
            missing_file = cli1055_error { Input.read_json_object((input_dir / "missing.json").to_s, IO::Memory.new, command: "ipc") }
            missing_file.exit_code.should eq(ExitCodes::USAGE)
          ensure
            FileUtils.rm_rf(input_dir)
          end
        end

        it "输出模式/表格/颜色/事件流/jq 缺失：TTY 默认表格、非 TTY JSON、--json/--pretty 覆盖；jq 缺失退出 2 不降级" do
          payload = JSON.parse(%({"status":"ok","sessions":2,"nullable":null,"agents":[{"id":"a","name":"Alpha"},{"id":"b","name":"Beta"}]}))
          payload.to_json.should_not be_empty

          json_opt = OutputOptions.new(json: false, pretty: false, jq: nil, tty: false, no_color: false, verbose: false)
          json_opt.json_output?.should be_true
          json_opt.color?.should be_false
          table_opt = OutputOptions.new(json: false, pretty: false, jq: nil, tty: true, no_color: false, verbose: false)
          table_opt.table_output?.should be_true
          table_opt.color?.should be_true
          no_color_opt = OutputOptions.new(json: false, pretty: false, jq: nil, tty: true, no_color: true, verbose: false)
          no_color_opt.color?.should be_false
          forced_json = OutputOptions.new(json: true, pretty: false, jq: nil, tty: true, no_color: false, verbose: false)
          forced_json.json_output?.should be_true
          forced_table = OutputOptions.new(json: false, pretty: true, jq: nil, tty: false, no_color: false, verbose: false)
          forced_table.table_output?.should be_true
          forced_table.color?.should be_false

          out_io = IO::Memory.new
          Output.write_single(payload, json_opt, out_io)
          JSON.parse(out_io.to_s).should eq(payload)

          table_out = IO::Memory.new
          Output.write_single(payload, table_opt, table_out)
          table_text = table_out.to_s
          table_text.should contain("status")
          table_text.should contain("ok")
          table_text.should contain("agents")
          table_text.should contain("Alpha")
          table_text.should contain("\e[")
          plain_out = IO::Memory.new
          Output.write_single(payload, no_color_opt, plain_out)
          plain_out.to_s.should_not contain("\e[")

          events = IO::Memory.new
          event_opt = OutputOptions.new(json: false, pretty: false, jq: nil, tty: false, no_color: false, verbose: false)
          line1 = {type: "event.a", payload: {n: 1}}.to_json
          line2 = {type: "event.b", payload: {n: 2}}.to_json
          Output.write_event_line(line1, event_opt, events)
          Output.write_event_line(line2, event_opt, events)
          events.to_s.lines.should eq([line1, line2])

          pretty_events = IO::Memory.new
          pretty_opt = OutputOptions.new(json: false, pretty: true, jq: nil, tty: false, no_color: false, verbose: false)
          Output.write_event_line(line1, pretty_opt, pretty_events)
          pretty_events.to_s.should contain("\n")
          pretty_events.to_s.lines.count(&.includes?("event.a")).should eq(1)

          if Jq.available?
            jq_out = IO::Memory.new
            jq_opt = OutputOptions.new(json: false, pretty: false, jq: ".status", tty: true, no_color: false, verbose: false)
            Output.write_single(payload, jq_opt, jq_out)
            jq_out.to_s.strip.should eq("ok")
            Jq.filter(%({"a":1}), ".a").strip.should eq("1")
          end

          # jq 缺失（PATH 指向空目录）：退出 2，stdout 无输出、不静默降级。
          empty_bin = cli1055_tmp("no-jq")
          saved_path = ENV["PATH"]?
          begin
            ENV["PATH"] = empty_bin.to_s
            Jq.available?.should be_false
            missing = cli1055_error { Jq.ensure_available!("ipc") }
            missing.exit_code.should eq(ExitCodes::USAGE)
            missing.error.should contain("jq")
            no_fallback_out = IO::Memory.new
            no_fallback = cli1055_error do
              options = OutputOptions.new(json: false, pretty: false, jq: ".status", tty: false, no_color: false, verbose: false)
              Output.write_single(payload, options, no_fallback_out)
            end
            no_fallback.exit_code.should eq(ExitCodes::USAGE)
            no_fallback_out.to_s.should eq("")
          ensure
            if saved_path
              ENV["PATH"] = saved_path
            else
              ENV.delete("PATH")
            end
            FileUtils.rm_rf(empty_bin)
          end
        end

        it "帮助树与未知命令候选：ipc 已登记；ip 建议 ipc、gatway 建议 gateway、无候选明确" do
          CommandCatalog.known_command?("ipc").should be_true
          text = CommandCatalog.help_text(["ipc"]).should_not be_nil
          text.should contain("sebas ipc")
          text.should contain("--input")
          text.should contain("--param")
          CommandCatalog.top_help_lines.join("\n").should contain("ipc")
          CommandCatalog.suggestions("ip").should contain("ipc")
          CommandCatalog.suggestions("gatway").should contain("gateway")
          CommandCatalog.suggestions("zzzzzz").should be_empty
        end
      end
    end
  end
end
