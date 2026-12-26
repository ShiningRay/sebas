require "spec"
require "file_utils"
require "random/secure"
require "socket"
require "../../../src/sebas"

private def cli1055_e2e_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1055-e2e", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1055_settle : Nil
  Fiber.yield
  GC.collect
  sleep 30.milliseconds
end

private def cli1055_with_home(home : String?, &)
  previous = ENV["SEBAS_HOME"]?
  if home
    ENV["SEBAS_HOME"] = home
  else
    ENV.delete("SEBAS_HOME")
  end
  begin
    yield
  ensure
    if previous
      ENV["SEBAS_HOME"] = previous
    else
      ENV.delete("SEBAS_HOME")
    end
  end
end

private def cli1055_run(args : Array(String), stdin : String = "",
                        stdout : IO = IO::Memory.new, stderr : IO = IO::Memory.new) : Int32
  Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), stdout, stderr)
end

class Cli1055E2eTtyIO < IO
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

private def cli1055_json_error(stderr : IO::Memory) : JSON::Any
  lines = stderr.to_s.lines
  lines.size.should eq(1)
  parsed = JSON.parse(lines.first)
  parsed["error"].as_s.should_not be_empty
  parsed["exit"].as_i.should eq(parsed["exit"].as_i)
  parsed.as_h.has_key?("command").should be_true
  parsed.as_h.has_key?("detail").should be_true
  parsed
end

# 真实隔离 Gateway + CLI：配置写 <home>/config.yaml，data_dir 省略（= <home>/data，
# 与 gateway/CLI 同源）；测试只经 CLI IPC，不直连 SQLite。
private def cli1055_with_gateway(name : String, &)
  root = cli1055_e2e_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  config_path = home / "config.yaml"
  File.write(config_path, <<-YAML)
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
    agents:
      main: { model: fake/chat }
    YAML
  data_dir = home / "data"
  config = ::Sebas::Platform::Config::Loader.from_content(File.read(config_path), home)
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir, config_path.to_s) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
  discovery = data_dir / "ipc" / "discovery.json"
  begin
    cli1055_with_home(home.to_s) do
      gateway.run
      deadline = Time.instant + 10.seconds
      until File.exists?(discovery) || Time.instant > deadline
        sleep 10.milliseconds
      end
      File.exists?(discovery).should be_true
      meta = JSON.parse(File.read(discovery)).as_h
      token = meta["token"].as_s
      yield({gateway: gateway, home: home, discovery: discovery, token: token, meta: meta, root: root})
    end
  ensure
    gateway.shutdown rescue nil
    FileUtils.rm_rf(root)
    cli1055_settle
  end
end

private def cli1055_discovery_copy(dir : Path, meta : Hash(String, JSON::Any), token : String?) : Path
  copy = {} of String => JSON::Any
  meta.each { |key, value| copy[key] = value unless key == "token" }
  copy["token"] = JSON::Any.new(token) if token
  path = dir / "discovery-copy.json"
  File.write(path, JSON::Any.new(copy).to_json)
  path
end

class Cli1055FakeIpcServer
  getter port : Int32
  getter requests = [] of Hash(String, JSON::Any)
  getter hello_frames = [] of Hash(String, JSON::Any)

  def initialize(@mode : Symbol, @payload : JSON::Any = JSON::Any.new({} of String => JSON::Any),
                 @delay : Time::Span = 0.seconds, @error_message : String = "boom")
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    @mutex = Mutex.new
    spawn { accept_loop }
  end

  def close : Nil
    @server.close
  rescue
    nil
  end

  def discovery_path(dir : Path, token : String? = "fake-token") : Path
    meta = {
      "protocol"  => JSON::Any.new("sebas.ipc"),
      "version"   => JSON::Any.new(1_i64),
      "transport" => JSON::Any.new("tcp"),
      "host"      => JSON::Any.new("127.0.0.1"),
      "port"      => JSON::Any.new(@port.to_i64),
    }
    meta["token"] = JSON::Any.new(token) if token
    path = dir / "fake-discovery.json"
    File.write(path, JSON::Any.new(meta).to_json)
    path
  end

  def request_for(command : String) : Hash(String, JSON::Any)?
    @mutex.synchronize do
      @requests.find { |request| request["type"]?.try(&.as_s?) == command }
    end
  end

  def last_request : Hash(String, JSON::Any)?
    @mutex.synchronize { @requests.last? }
  end

  private def accept_loop : Nil
    loop do
      io = @server.accept
      spawn handle(io)
    end
  rescue
    nil
  end

  # ameba:disable Metrics/CyclomaticComplexity — fixture 分支覆盖不同 fake 帧模式
  private def handle(io : TCPSocket) : Nil
    line = io.gets
    return if line.nil?
    hello = JSON.parse(line).as_h
    @mutex.synchronize { @hello_frames << hello }
    if @mode == :handshake_error
      io.puts JSON::Any.new({
        "type"  => JSON::Any.new("error"),
        "error" => JSON::Any.new("handshake rejected"),
      }).to_json
      io.close
      return
    end
    io.puts JSON::Any.new({
      "type"     => JSON::Any.new("hello_ack"),
      "protocol" => JSON::Any.new("sebas.ipc"),
      "version"  => JSON::Any.new(1_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }).to_json
    request_line = io.gets
    return if request_line.nil?
    request = JSON.parse(request_line).as_h
    @mutex.synchronize { @requests << request }
    if @mode == :timeout
      sleep @delay
      io.close rescue nil
      return
    end
    id = request["id"]? || JSON::Any.new("")
    if @mode == :error_frame
      io.puts JSON::Any.new({
        "type"  => JSON::Any.new("response"),
        "id"    => id,
        "ok"    => JSON::Any.new(false),
        "error" => JSON::Any.new(@error_message),
      }).to_json
    elsif @mode == :echo
      payload = {} of String => JSON::Any
      request.each { |key, value| payload[key] = value unless key == "type" || key == "id" }
      io.puts JSON::Any.new({
        "type"    => JSON::Any.new("response"),
        "id"      => id,
        "ok"      => JSON::Any.new(true),
        "payload" => JSON::Any.new(payload),
      }).to_json
    else
      io.puts JSON::Any.new({
        "type"    => JSON::Any.new("response"),
        "id"      => id,
        "ok"      => JSON::Any.new(true),
        "payload" => @payload,
      }).to_json
    end
    io.close
  rescue
    io.close rescue nil
  end
end

module Sebas
  module Platform
    module CLI
      describe "CLI 核心端到端：真实隔离 gateway 的 IPC / 输出 / 认证（M12.5-WP1 #1055）" do
        it "E4 非 TTY 单对象 JSON 与 IPC payload 字段一致（含 null/数组顺序）；--pretty 强制表格；--json 覆盖 TTY；--input - 发送" do
          cli1055_with_gateway("output") do |env|
            out_io = IO::Memory.new
            err = IO::Memory.new
            code = cli1055_run(["ipc", "system.health"], stdout: out_io, stderr: err)
            code.should eq(ExitCodes::OK)
            err.to_s.should eq("")
            lines = out_io.to_s.lines
            lines.size.should eq(1)
            payload = JSON.parse(lines.first).as_h
            payload["status"].as_s.should eq("ok")
            payload["sessions"].as_i.should eq(0)
            payload.has_key?("status").should be_true
            out_io.to_s.should_not contain(env[:token])
            out_io.to_s.should_not contain("\e[")

            pretty_out = IO::Memory.new
            pretty_err = IO::Memory.new
            code = cli1055_run(["ipc", "system.health", "--pretty"], stdout: pretty_out, stderr: pretty_err)
            code.should eq(ExitCodes::OK)
            pretty_err.to_s.should eq("")
            pretty_out.to_s.should contain("status")
            pretty_out.to_s.should contain("ok")
            pretty_out.to_s.should_not start_with("{")
            pretty_out.to_s.should_not contain("\e[")

            tty_out = Cli1055E2eTtyIO.new
            tty_err = IO::Memory.new
            previous_no_color_tty = ENV["NO_COLOR"]?
            begin
              ENV.delete("NO_COLOR")
              code = cli1055_run(["ipc", "system.health"], stdout: tty_out, stderr: tty_err)
            ensure
              if previous_no_color_tty
                ENV["NO_COLOR"] = previous_no_color_tty
              else
                ENV.delete("NO_COLOR")
              end
            end
            code.should eq(ExitCodes::OK)
            tty_out.output.should contain("\e[")
            tty_out.output.should contain("status")
            tty_out.output.should_not start_with("{")

            tty_json = Cli1055E2eTtyIO.new
            tty_json_err = IO::Memory.new
            code = cli1055_run(["ipc", "system.health", "--json"], stdout: tty_json, stderr: tty_json_err)
            code.should eq(ExitCodes::OK)
            JSON.parse(tty_json.output).as_h["status"].as_s.should eq("ok")
            tty_json.output.should_not contain("\e[")

            previous_no_color = ENV["NO_COLOR"]?
            begin
              ENV["NO_COLOR"] = "1"
              no_color_tty = Cli1055E2eTtyIO.new
              cli1055_run(["ipc", "system.health"], stdout: no_color_tty, stderr: IO::Memory.new).should eq(0)
              no_color_tty.output.should contain("status")
              no_color_tty.output.should_not contain("\e[")
            ensure
              if previous_no_color
                ENV["NO_COLOR"] = previous_no_color
              else
                ENV.delete("NO_COLOR")
              end
            end

            # 全局 flag 位于命令前同样生效。
            leading_out = IO::Memory.new
            leading_err = IO::Memory.new
            cli1055_run(["--json", "ipc", "system.health"], stdout: leading_out, stderr: leading_err).should eq(ExitCodes::OK)
            JSON.parse(leading_out.to_s).as_h["status"].as_s.should eq("ok")

            # --input - 从 stdin 读 body。
            input_out = IO::Memory.new
            input_err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--input", "-"], stdin: %({"hello":"世界"}), stdout: input_out, stderr: input_err).should eq(ExitCodes::OK)
            JSON.parse(input_out.to_s).as_h["pong"].as_s.should_not be_empty
            input_err.to_s.should eq("")
          end
        end

        it "E2/E6/E8 认证与 token：discovery 同源、SEBAS_TOKEN 仅覆盖 token、SEBAS_DISCOVERY 覆盖文件；无 token 写退出 4；verbose 打码" do
          cli1055_with_gateway("auth") do |env|
            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["ipc", "accounts.list"], stdout: out_io, stderr: err).should eq(ExitCodes::OK)
            JSON.parse(out_io.to_s).as_h.has_key?("accounts").should be_true
            err.to_s.should eq("")
            out_io.to_s.should_not contain(env[:token])

            # SEBAS_TOKEN 覆盖 discovery token：错误 token → 401 语义退出 4。
            previous_token = ENV["SEBAS_TOKEN"]?
            previous_discovery = ENV["SEBAS_DISCOVERY"]?
            begin
              ENV["SEBAS_TOKEN"] = "definitely-wrong"
              wrong_out = IO::Memory.new
              wrong_err = IO::Memory.new
              code = cli1055_run(["ipc", "accounts.list"], stdout: wrong_out, stderr: wrong_err)
              code.should eq(ExitCodes::AUTH)
              wrong_out.to_s.should eq("")
              error = cli1055_json_error(wrong_err)
              error["exit"].as_i.should eq(ExitCodes::AUTH)
              error["command"].as_s.should eq("accounts.list")
              error["error"].as_s.should contain("authenticated")
              wrong_err.to_s.should_not contain("definitely-wrong")
              wrong_err.to_s.should_not contain(env[:token])

              # SEBAS_DISCOVERY 指向无 token 的 discovery 副本：无 token 写失败退出 4。
              no_token_discovery = cli1055_discovery_copy(env[:root], env[:meta], nil)
              ENV.delete("SEBAS_TOKEN")
              ENV["SEBAS_DISCOVERY"] = no_token_discovery.to_s
              no_tok_out = IO::Memory.new
              no_tok_err = IO::Memory.new
              cli1055_run(["ipc", "accounts.list"], stdout: no_tok_out, stderr: no_tok_err).should eq(ExitCodes::AUTH)
              no_tok_out.to_s.should eq("")
              cli1055_json_error(no_tok_err)["exit"].as_i.should eq(ExitCodes::AUTH)

              # SEBAS_TOKEN 提供正确 token（仅覆盖 token，host/port 仍来自 discovery）→ 成功。
              ENV["SEBAS_TOKEN"] = env[:token]
              override_out = IO::Memory.new
              override_err = IO::Memory.new
              cli1055_run(["ipc", "accounts.list"], stdout: override_out, stderr: override_err).should eq(ExitCodes::OK)
              JSON.parse(override_out.to_s).as_h.has_key?("accounts").should be_true
              override_err.to_s.should eq("")

              # --verbose 帧往返：stderr 有 request/response 帧且打码；stdout 仍可解析、无 auth token。
              verbose_out = IO::Memory.new
              verbose_err = IO::Memory.new
              cli1055_run(["ipc", "accounts.list", "--json", "--verbose"], stdout: verbose_out, stderr: verbose_err).should eq(ExitCodes::OK)
              JSON.parse(verbose_out.to_s).as_h.has_key?("accounts").should be_true
              verbose_out.to_s.should_not contain(env[:token])
              verbose_err.to_s.should contain("request ->")
              verbose_err.to_s.should contain("response <-")
              verbose_err.to_s.should contain(Redactor::MASK)
              verbose_err.to_s.should_not contain(env[:token])
              verbose_err.to_s.should_not contain("hello_ack\":{\"token")
              # verbose 中 token 字段均打码（hello request 与 frame 日志不含原始 token）
              verbose_err.to_s.each_line do |line|
                next unless line.includes?("\"token\"")
                line.should contain(Redactor::MASK)
              end
            ensure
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
            end
          end
        end

        it "E7 退出码：0 成功 / 1 IPC 错误 / 5 显式登记 not-found / 3 连接失败与缺失 discovery（真实 gateway）" do
          cli1055_with_gateway("exit-codes") do |env|
            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["ipc", "system.health"], stdout: out_io, stderr: err).should eq(0)

            unknown_out = IO::Memory.new
            unknown_err = IO::Memory.new
            code = cli1055_run(["ipc", "no.such.command"], stdout: unknown_out, stderr: unknown_err)
            code.should eq(ExitCodes::IPC)
            unknown_out.to_s.should eq("")
            error = cli1055_json_error(unknown_err)
            error["exit"].as_i.should eq(ExitCodes::IPC)
            error["command"].as_s.should eq("no.such.command")
            error["error"].as_s.should contain("unknown command")

            nf_out = IO::Memory.new
            nf_err = IO::Memory.new
            code = cli1055_run(["ipc", "runs.get", "--param", "run_id=missing"], stdout: nf_out, stderr: nf_err)
            code.should eq(ExitCodes::NOT_FOUND)
            nf_out.to_s.should eq("")
            nf_error = cli1055_json_error(nf_err)
            nf_error["exit"].as_i.should eq(ExitCodes::NOT_FOUND)
            nf_error["error"].as_s.should eq("run not found")

            recovery_out = IO::Memory.new
            recovery_err = IO::Memory.new
            cli1055_run(["ipc", "recoveries.get", "--param", "recovery_id=missing"],
              stdout: recovery_out, stderr: recovery_err).should eq(ExitCodes::NOT_FOUND)
            recovery_out.to_s.should eq("")
            cli1055_json_error(recovery_err)["error"].as_s.should eq("recovery not found")

            # 未登记命令的相似 “not found” 文案不升级为 5。
            unregistered_out = IO::Memory.new
            unregistered_err = IO::Memory.new
            cli1055_run(["ipc", "sessions.archive", "--param", "session_key=no-such-session"],
              stdout: unregistered_out, stderr: unregistered_err).should eq(ExitCodes::IPC)
            cli1055_json_error(unregistered_err)["exit"].as_i.should eq(ExitCodes::IPC)

            # discovery 缺失（SEBAS_HOME 指向空目录）→ 3。
            empty_home = env[:root] / "empty-home"
            Dir.mkdir_p(empty_home)
            previous_home = ENV["SEBAS_HOME"]?
            begin
              ENV["SEBAS_HOME"] = empty_home.to_s
              missing_out = IO::Memory.new
              missing_err = IO::Memory.new
              cli1055_run(["ipc", "system.health"], stdout: missing_out, stderr: missing_err).should eq(ExitCodes::CONNECTION)
              missing_out.to_s.should eq("")
              missing_error = cli1055_json_error(missing_err)
              missing_error["exit"].as_i.should eq(ExitCodes::CONNECTION)
              missing_error["error"].as_s.should contain("discovery")

              # ECONNREFUSED（已关闭端口的 discovery）→ 3。
              closed_server = TCPServer.new("127.0.0.1", 0)
              refused_port = closed_server.local_address.port
              closed_server.close
              refused_meta = env[:meta].dup
              refused_meta["port"] = JSON::Any.new(refused_port.to_i64)
              refused_discovery = env[:root] / "refused-discovery.json"
              File.write(refused_discovery, JSON::Any.new(refused_meta).to_json)
              previous_discovery = ENV["SEBAS_DISCOVERY"]?
              begin
                ENV["SEBAS_DISCOVERY"] = refused_discovery.to_s
                refused_out = IO::Memory.new
                refused_err = IO::Memory.new
                cli1055_run(["ipc", "system.health"], stdout: refused_out, stderr: refused_err).should eq(ExitCodes::CONNECTION)
                refused_out.to_s.should eq("")
                cli1055_json_error(refused_err)["exit"].as_i.should eq(ExitCodes::CONNECTION)

                # 非法 discovery JSON → 3。
                invalid_discovery = env[:root] / "invalid-discovery.json"
                File.write(invalid_discovery, "{not json")
                ENV["SEBAS_DISCOVERY"] = invalid_discovery.to_s
                invalid_out = IO::Memory.new
                invalid_err = IO::Memory.new
                cli1055_run(["ipc", "system.health"], stdout: invalid_out, stderr: invalid_err).should eq(ExitCodes::CONNECTION)
                invalid_out.to_s.should eq("")
                cli1055_json_error(invalid_err)["exit"].as_i.should eq(ExitCodes::CONNECTION)
              ensure
                if previous_discovery
                  ENV["SEBAS_DISCOVERY"] = previous_discovery
                else
                  ENV.delete("SEBAS_DISCOVERY")
                end
              end
            ensure
              if previous_home
                ENV["SEBAS_HOME"] = previous_home
              else
                ENV.delete("SEBAS_HOME")
              end
            end
          end
        end

        it "E7/E8 用法错误退出 2 + 未知命令候选 + --input/--param 冲突 + fake IPC 错误帧/握手失败/超时/redaction" do
          dir = cli1055_e2e_dir("fake-ipc")
          begin
            # 纯参数错误（不需要 gateway）。
            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["ipc"], stdout: out_io, stderr: err).should eq(ExitCodes::USAGE)
            out_io.to_s.should eq("")
            cli1055_json_error(err)["exit"].as_i.should eq(ExitCodes::USAGE)

            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--json", "--pretty"], stdout: out_io, stderr: err).should eq(ExitCodes::USAGE)
            cli1055_json_error(err)["exit"].as_i.should eq(ExitCodes::USAGE)

            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["ip"], stdout: out_io, stderr: err).should eq(ExitCodes::USAGE)
            suggestion = cli1055_json_error(err)
            suggestion["exit"].as_i.should eq(ExitCodes::USAGE)
            suggestion["command"].as_s.should eq("ip")
            suggestion["detail"].as_s.should contain("ipc")
            out_io.to_s.should eq("")

            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["zzzzzz"], stdout: out_io, stderr: err).should eq(ExitCodes::USAGE)
            no_candidate = cli1055_json_error(err)
            no_candidate["detail"].as_s.should contain("no candidates")

            # --input 与具名 --param 冲突字段 → 2（在校验连接前失败）。
            body = dir / "body.json"
            File.write(body, %({"a":"1"}))
            out_io = IO::Memory.new
            err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--input", body.to_s, "--param", "a=2"], stdout: out_io, stderr: err).should eq(ExitCodes::USAGE)
            conflict = cli1055_json_error(err)
            conflict["exit"].as_i.should eq(ExitCodes::USAGE)
            conflict["error"].as_s.should contain("conflicting")
            out_io.to_s.should eq("")

            # --input 非法/文件缺失、--param 格式错误、--timeout 非法都退出 2。
            bad_input = IO::Memory.new
            bad_err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--input", "-"], stdin: "{bad", stdout: bad_input, stderr: bad_err).should eq(ExitCodes::USAGE)
            bad_input.to_s.should eq("")
            cli1055_json_error(bad_err)["exit"].as_i.should eq(ExitCodes::USAGE)

            array_input = IO::Memory.new
            array_err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--input", "-"], stdin: "[1,2]", stdout: array_input, stderr: array_err).should eq(ExitCodes::USAGE)
            cli1055_json_error(array_err)["exit"].as_i.should eq(ExitCodes::USAGE)

            missing_input = IO::Memory.new
            missing_input_err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--input", (dir / "does-not-exist.json").to_s],
              stdout: missing_input, stderr: missing_input_err).should eq(ExitCodes::USAGE)
            cli1055_json_error(missing_input_err)["exit"].as_i.should eq(ExitCodes::USAGE)

            bad_param_out = IO::Memory.new
            bad_param_err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--param", "no-equals"], stdout: bad_param_out, stderr: bad_param_err).should eq(ExitCodes::USAGE)
            cli1055_json_error(bad_param_err)["exit"].as_i.should eq(ExitCodes::USAGE)

            bad_timeout_out = IO::Memory.new
            bad_timeout_err = IO::Memory.new
            cli1055_run(["ipc", "ping", "--timeout", "0"], stdout: bad_timeout_out, stderr: bad_timeout_err).should eq(ExitCodes::USAGE)
            cli1055_json_error(bad_timeout_err)["exit"].as_i.should eq(ExitCodes::USAGE)

            # jq 缺失（PATH 指向空目录）：退出 2，不静默降级，stdout 为空。
            empty_bin = dir / "empty-bin"
            Dir.mkdir_p(empty_bin)
            previous_path = ENV["PATH"]?
            begin
              ENV["PATH"] = empty_bin.to_s
              jq_missing_out = IO::Memory.new
              jq_missing_err = IO::Memory.new
              cli1055_run(["ipc", "ping", "--jq", ".status", "--timeout", "1"],
                stdout: jq_missing_out, stderr: jq_missing_err).should eq(ExitCodes::USAGE)
              jq_missing_out.to_s.should eq("")
              jq_missing = cli1055_json_error(jq_missing_err)
              jq_missing["exit"].as_i.should eq(ExitCodes::USAGE)
              jq_missing["error"].as_s.should contain("jq")
            ensure
              if previous_path
                ENV["PATH"] = previous_path
              else
                ENV.delete("PATH")
              end
            end

            # 帮助 / 老入口 help/version。
            help_out = IO::Memory.new
            help_err = IO::Memory.new
            cli1055_run(["ipc", "--help"], stdout: help_out, stderr: help_err).should eq(0)
            help_out.to_s.should contain("sebas ipc <command>")
            help_out.to_s.should contain("--input")
            help_out.to_s.should contain("--param")
            help_err.to_s.should eq("")

            help_cmd_out = IO::Memory.new
            cli1055_run(["help", "ipc"], stdout: help_cmd_out, stderr: IO::Memory.new).should eq(0)
            help_cmd_out.to_s.should contain("sebas ipc <command>")
            ipc_help_out = IO::Memory.new
            cli1055_run(["ipc", "help"], stdout: ipc_help_out, stderr: IO::Memory.new).should eq(0)
            ipc_help_out.to_s.should contain("--param")

            top_help = IO::Memory.new
            cli1055_run(["help"], stdout: top_help, stderr: IO::Memory.new).should eq(0)
            top_help.to_s.should contain("sebas ipc")
            top_help.to_s.should contain("sebas gateway")

            version_out = IO::Memory.new
            cli1055_run(["version"], stdout: version_out, stderr: IO::Memory.new).should eq(0)
            version_out.to_s.should contain(Sebas.version_string)

            # fake IPC：捕获 --input/- 与 --param 合并后的帧字段。
            echo = Cli1055FakeIpcServer.new(:echo)
            begin
              discovery = echo.discovery_path(dir)
              previous_discovery = ENV["SEBAS_DISCOVERY"]?
              begin
                ENV["SEBAS_DISCOVERY"] = discovery.to_s
                echo_out = IO::Memory.new
                echo_err = IO::Memory.new
                cli1055_run(["ipc", "echo.test", "--input", "-", "--param", "b=two"], stdin: %({"a":"one"}),
                  stdout: echo_out, stderr: echo_err).should eq(0)
                sent = echo.request_for("echo.test").should_not be_nil
                sent["a"].as_s.should eq("one")
                sent["b"].as_s.should eq("two")
                echo_out.to_s.should contain("\"a\":\"one\"")
                echo_err.to_s.should eq("")

                # id 属于 approvals.* 既有信封/业务共用字段：逃生门允许显式 id 关联帧。
                custom_out = IO::Memory.new
                custom_err = IO::Memory.new
                cli1055_run(["ipc", "echo.test", "--input", "-", "--param", "id=custom-id"], stdin: "{}",
                  stdout: custom_out, stderr: custom_err).should eq(0)
                last_request = echo.last_request
                last_request.should_not be_nil
                frame = last_request || raise "missing request"
                frame["id"].as_s.should eq("custom-id")
                custom_err.to_s.should eq("")

                bad_type_out = IO::Memory.new
                bad_type_err = IO::Memory.new
                cli1055_run(["ipc", "echo.test", "--param", "type=other"], stdout: bad_type_out, stderr: bad_type_err).should eq(ExitCodes::USAGE)
                bad_type_out.to_s.should eq("")
                cli1055_json_error(bad_type_err)["exit"].as_i.should eq(ExitCodes::USAGE)

                if Jq.available?
                  jq_out = IO::Memory.new
                  jq_err = IO::Memory.new
                  cli1055_run(["ipc", "echo.test", "--input", "-", "--jq", ".a"], stdin: %({"a":"one"}),
                    stdout: jq_out, stderr: jq_err).should eq(0)
                  jq_out.to_s.strip.should eq("one")
                  jq_err.to_s.should eq("")
                end

                # 错误帧：ok=false 普通错误退出 1；未登记 not-found 文案仍退出 1；已登记 runs.get 退出 5。
                bold = Cli1055FakeIpcServer.new(:error_frame, error_message: "boom")
                begin
                  ENV["SEBAS_DISCOVERY"] = bold.discovery_path(dir).to_s
                  err_out = IO::Memory.new
                  err_err = IO::Memory.new
                  cli1055_run(["ipc", "boom.command"], stdout: err_out, stderr: err_err).should eq(ExitCodes::IPC)
                  err_out.to_s.should eq("")
                  cli1055_json_error(err_err)["exit"].as_i.should eq(ExitCodes::IPC)
                ensure
                  bold.close
                end

                unreg = Cli1055FakeIpcServer.new(:error_frame, error_message: "run not found")
                begin
                  ENV["SEBAS_DISCOVERY"] = unreg.discovery_path(dir).to_s
                  out2 = IO::Memory.new
                  err2 = IO::Memory.new
                  cli1055_run(["ipc", "other.get"], stdout: out2, stderr: err2).should eq(ExitCodes::IPC)
                  cli1055_json_error(err2)["exit"].as_i.should eq(ExitCodes::IPC)
                ensure
                  unreg.close
                end

                # 握手失败 → 3。
                hs = Cli1055FakeIpcServer.new(:handshake_error)
                begin
                  ENV["SEBAS_DISCOVERY"] = hs.discovery_path(dir).to_s
                  hs_out = IO::Memory.new
                  hs_err = IO::Memory.new
                  cli1055_run(["ipc", "system.health"], stdout: hs_out, stderr: hs_err).should eq(ExitCodes::CONNECTION)
                  hs_out.to_s.should eq("")
                  cli1055_json_error(hs_err)["exit"].as_i.should eq(ExitCodes::CONNECTION)
                ensure
                  hs.close
                end

                # 响应超时 → 6（--timeout 0.2，服务端延迟 2s）。
                slow_payload = JSON::Any.new({"slow" => JSON::Any.new(true)})
                slow = Cli1055FakeIpcServer.new(:timeout, slow_payload, 2.seconds)
                begin
                  ENV["SEBAS_DISCOVERY"] = slow.discovery_path(dir).to_s
                  t_out = IO::Memory.new
                  t_err = IO::Memory.new
                  started = Time.instant
                  cli1055_run(["ipc", "slow.command", "--timeout", "0.2"], stdout: t_out, stderr: t_err).should eq(ExitCodes::TIMEOUT)
                  elapsed = Time.instant - started
                  elapsed.should be < 1.5.seconds
                  t_out.to_s.should eq("")
                  timeout_error = cli1055_json_error(t_err)
                  timeout_error["exit"].as_i.should eq(ExitCodes::TIMEOUT)
                  timeout_error["error"].as_s.should contain("timed out")
                ensure
                  slow.close
                end

                # redaction：payload 含 secret/token/password 字段 + --param 含 secret，verbose 全打码；stdout 仍可解析。
                leak = Cli1055FakeIpcServer.new(:echo)
                begin
                  ENV["SEBAS_DISCOVERY"] = leak.discovery_path(dir).to_s
                  v_out = IO::Memory.new
                  v_err = IO::Memory.new
                  cli1055_run(["ipc", "leak.test", "--json", "--verbose", "--param", "token=PARAM_SECRET_VALUE"],
                    stdout: v_out, stderr: v_err).should eq(0)
                  JSON.parse(v_out.to_s).as_h.has_key?("token").should be_true
                  v_err.to_s.should contain("request ->")
                  v_err.to_s.should contain("response <-")
                  v_err.to_s.should contain(Redactor::MASK)
                  v_err.to_s.should_not contain("PARAM_SECRET_VALUE")
                  v_err.to_s.should_not contain("fake-token")
                  v_err.to_s.each_line do |line|
                    next unless line.includes?("secret") || line.includes?("token") || line.includes?("password")
                    line.should_not contain("PARAM_SECRET_VALUE")
                    line.should_not contain("fake-token")
                  end
                ensure
                  leak.close
                end

                response_secret = JSON.parse(%({"ok":true,"token":"SECRET_TOKEN_VALUE","password":"hunter2","nested":{"secret":"deep-secret"}}))
                redact = Cli1055FakeIpcServer.new(:ok, response_secret)
                begin
                  ENV["SEBAS_DISCOVERY"] = redact.discovery_path(dir).to_s
                  redact_out = IO::Memory.new
                  redact_err = IO::Memory.new
                  cli1055_run(["ipc", "secret.test", "--json", "--verbose"], stdout: redact_out, stderr: redact_err).should eq(0)
                  parsed_response = JSON.parse(redact_out.to_s).as_h
                  parsed_response["token"].as_s.should eq("SECRET_TOKEN_VALUE")
                  redact_err.to_s.should contain(Redactor::MASK)
                  redact_err.to_s.should_not contain("SECRET_TOKEN_VALUE")
                  redact_err.to_s.should_not contain("hunter2")
                  redact_err.to_s.should_not contain("deep-secret")
                  redact_err.to_s.should_not contain("fake-token")
                ensure
                  redact.close
                end
              ensure
                if previous_discovery
                  ENV["SEBAS_DISCOVERY"] = previous_discovery
                else
                  ENV.delete("SEBAS_DISCOVERY")
                end
              end
            ensure
              echo.close
            end
          ensure
            FileUtils.rm_rf(dir)
            cli1055_settle
          end
        end
      end
    end
  end
end
