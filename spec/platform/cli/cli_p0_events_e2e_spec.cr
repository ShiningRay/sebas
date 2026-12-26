# frozen_string_literal: true

require "spec"
require "file_utils"
require "json"
require "random/secure"
require "socket"
require "../../../src/sebas"

private def cli1056_ev_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1056-events", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1056_ev_cleanup(path : Path) : Nil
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

private def cli1056_ev_settle : Nil
  Fiber.yield
  GC.collect
  sleep 30.milliseconds
end

private def cli1056_ev_wait(seconds : Time::Span = 10.seconds, &block : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if block.call
    sleep 10.milliseconds
  end
  block.call
end

private def cli1056_ev_receive(channel : Channel(Int32), timeout : Time::Span = 10.seconds) : Int32
  value : Int32? = nil
  select
  when code = channel.receive
    value = code
  when timeout timeout
    raise "events CLI timeout"
  end
  value || raise "missing exit code"
end

private def cli1056_ev_with_env(vars : Hash(String, String?), &) : Nil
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

private def cli1056_ev_run(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def cli1056_ev_error(args : Array(String), expected : Int32) : JSON::Any
  code, output, error_text = cli1056_ev_run(args)
  code.should eq(expected)
  output.should eq("")
  lines = error_text.lines
  lines.size.should eq(1)
  payload = JSON.parse(lines.first)
  payload["exit"].as_i.should eq(expected)
  payload["error"].as_s.should_not be_empty
  payload
end

private def cli1056_ev_with_gateway(name : String, &)
  root = cli1056_ev_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  config_path = home / "config.yaml"
  yaml = <<-YAML
    gateway:
      http: { port: 0 }
      ipc: { port: 0 }
    agents:
      main: { model: fake/chat }
    YAML
  File.write(config_path, yaml)
  data_dir = home / "data"
  previous_config = ::Sebas::Platform::Config::CURRENT.get
  previous_home = ENV["SEBAS_HOME"]?
  previous_token = ENV["SEBAS_TOKEN"]?
  previous_discovery = ENV["SEBAS_DISCOVERY"]?
  ENV["SEBAS_HOME"] = home.to_s
  ENV.delete("SEBAS_TOKEN")
  ENV.delete("SEBAS_DISCOVERY")
  config = ::Sebas::Platform::Config::Loader.from_content(yaml, home)
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir, config_path.to_s) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
  discovery = data_dir / "ipc" / "discovery.json"
  begin
    gateway.run
    cli1056_ev_wait(10.seconds) { File.exists?(discovery) }.should be_true
    token = JSON.parse(File.read(discovery))["token"].as_s
    yield({gateway: gateway, home: home, root: root, data_dir: data_dir,
           config_path: config_path, discovery: discovery, token: token})
  ensure
    gateway.shutdown rescue nil
    cli1056_ev_cleanup(root)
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
    ::Sebas::Platform::Config::CURRENT.set(previous_config)
    cli1056_ev_settle
  end
end

private def cli1056_ev_spawn(args : Array(String)) : {Channel(Int32), IO::Memory, IO::Memory}
  output = IO::Memory.new
  error_text = IO::Memory.new
  done = Channel(Int32).new(1)
  spawn do
    done.send(Sebas::Platform::CLI.run(args, IO::Memory.new, output, error_text))
  end
  {done, output, error_text}
end

private def cli1056_ev_start(gateway : ::Sebas::Platform::CLI::Gateway,
                             args : Array(String)) : {Channel(Int32), IO::Memory, IO::Memory}
  cli1056_ev_wait(5.seconds) { gateway.ipc.tap.subscriber_count == 0 }.should be_true
  done, output, error_text = cli1056_ev_spawn(args)
  cli1056_ev_wait(10.seconds) { gateway.ipc.tap.subscriber_count >= 1 }.should be_true
  {done, output, error_text}
end

private class Cli1056EventsDropServer
  getter port : Int32

  def initialize(@event_line : String)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { accept_loop }
  end

  def close : Nil
    @server.close
  rescue
    nil
  end

  private def accept_loop : Nil
    loop do
      io = @server.accept
      handle(io)
    rescue
      break
    end
  end

  private def handle(io : TCPSocket) : Nil
    io.sync = true
    hello = io.gets
    return if hello.nil?
    io.puts JSON::Any.new({
      "type"     => JSON::Any.new("hello_ack"),
      "protocol" => JSON::Any.new("sebas.ipc"),
      "version"  => JSON::Any.new(1_i64),
      "caps"     => JSON::Any.new(["events.subscribe"].map { |cap| JSON::Any.new(cap) }),
    }).to_json
    request_line = io.gets
    return if request_line.nil?
    request = JSON.parse(request_line)
    io.puts JSON::Any.new({
      "type"    => JSON::Any.new("response"),
      "id"      => request["id"]? || JSON::Any.new(""),
      "ok"      => JSON::Any.new(true),
      "payload" => JSON::Any.new({"subscribed" => JSON::Any.new(true)}),
    }).to_json
    io.puts @event_line
    io.close
  rescue
    io.close rescue nil
  end
end

module Sebas
  module Platform
    module CLI
      describe "M12.5-WP2 events.subscribe 有界事件流（#1056）" do
        it "E9 边界解析/默认 30s/非法参数退 2；无 discovery 退 3" do
          P0Events.resolve_window(nil, nil).should eq({nil, 30.seconds})
          P0Events.resolve_window("3", nil).should eq({3, nil})
          P0Events.resolve_window(nil, "0.5").should eq({nil, 0.5.seconds})
          P0Events.resolve_window("2", "1.5").should eq({2, 1.5.seconds})

          ["0", "-1", "abc", "1.5"].each do |bad|
            code, _, error_text = cli1056_ev_run(["events", "subscribe", "--limit", bad])
            code.should eq(2)
            JSON.parse(error_text)["error"].as_s.should contain("--limit")
          end
          ["0", "0.0", "-1", "abc"].each do |bad|
            code, _, error_text = cli1056_ev_run(["events", "subscribe", "--duration", bad])
            code.should eq(2)
            JSON.parse(error_text)["error"].as_s.should contain("--duration")
          end
          cli1056_ev_error(["events"], 2)["error"].as_s.should contain("missing events subcommand")
          cli1056_ev_error(["events", "bogus"], 2)["error"].as_s.should contain("unknown events subcommand")
          cli1056_ev_error(["events", "subscribe", "--bogus"], 2)["error"].as_s.should contain("unknown option")
          cli1056_ev_error(["events", "subscribe", "--limit", "1", "--input", "-"], 2)["error"].as_s.should contain("--input")
          cli1056_ev_error(["events", "subscribe", "extra"], 2)["error"].as_s.should contain("unexpected argument")

          root = cli1056_ev_dir("no-discovery")
          begin
            cli1056_ev_with_env({"SEBAS_HOME" => (root / "empty-home").to_s}) do
              Dir.mkdir_p(root / "empty-home")
              missing = cli1056_ev_error(["events", "subscribe", "--limit", "1"], 3)
              missing["error"].as_s.should contain("discovery")
            end
          ensure
            cli1056_ev_cleanup(root)
          end
        end

        it "E9 真实 Gateway：limit 先到收口/NDJSON 原样不缓存不重排；duration 收口并输出条数；同用先到；pretty/jq/脱敏" do
          cli1056_ev_with_gateway("events-real") do |env|
            gateway = env[:gateway]
            line1 = ::Sebas::Admin::IPC.event_line("cli.one", {"n" => JSON::Any.new(1_i64)})
            line2 = ::Sebas::Admin::IPC.event_line("cli.two", {"n" => JSON::Any.new(2_i64)})
            line3 = ::Sebas::Admin::IPC.event_line("cli.three", {"n" => JSON::Any.new(3_i64)})

            done, output, error_text = cli1056_ev_start(gateway, ["events", "subscribe", "--limit", "2"])
            gateway.ipc.tap.publish(line1)
            cli1056_ev_wait(5.seconds) { output.to_s.includes?(line1) }.should be_true
            gateway.ipc.tap.publish(line2)
            gateway.ipc.tap.publish(line3)
            code = cli1056_ev_receive(done)
            code.should eq(0)
            error_text.to_s.should eq("")
            output.to_s.lines.should eq([line1, line2])

            done2, output2, error_text2 = cli1056_ev_start(gateway, ["events", "subscribe", "--duration", "0.4"])
            started = Time.instant
            gateway.ipc.tap.publish(line1)
            code2 = cli1056_ev_receive(done2, 5.seconds)
            elapsed = Time.instant - started
            code2.should eq(0)
            elapsed.should be >= 0.35.seconds
            elapsed.should be < 2.seconds
            output2.to_s.lines.should eq([line1])
            error_text2.to_s.should contain("received 1 events")

            done3, output3, error_text3 = cli1056_ev_start(gateway, ["events", "subscribe", "--limit", "2", "--duration", "5"])
            started3 = Time.instant
            gateway.ipc.tap.publish(line1)
            gateway.ipc.tap.publish(line2)
            code3 = cli1056_ev_receive(done3, 5.seconds)
            (Time.instant - started3).should be < 2.seconds
            code3.should eq(0)
            output3.to_s.lines.should eq([line1, line2])
            error_text3.to_s.should eq("")

            done4, output4, error_text4 = cli1056_ev_start(gateway, ["events", "subscribe", "--limit", "5", "--duration", "0.35"])
            started4 = Time.instant
            gateway.ipc.tap.publish(line1)
            code4 = cli1056_ev_receive(done4, 5.seconds)
            (Time.instant - started4).should be >= 0.3.seconds
            code4.should eq(0)
            output4.to_s.lines.should eq([line1])
            error_text4.to_s.should contain("received 1 events")

            pretty_done, pretty_output, pretty_error = cli1056_ev_start(gateway, ["events", "subscribe", "--limit", "1", "--pretty"])
            pretty_line = ::Sebas::Admin::IPC.event_line("cli.pretty", {"ok" => JSON::Any.new(true)})
            gateway.ipc.tap.publish(pretty_line)
            cli1056_ev_receive(pretty_done).should eq(0)
            pretty_output.to_s.lines.size.should be > 1
            pretty_output.to_s.scan(/event\.cli\.pretty/).size.should eq(1)
            pretty_output.to_s.should contain("\n")
            pretty_error.to_s.should eq("")

            if Jq.available?
              jq_done, jq_output, jq_error = cli1056_ev_start(gateway, ["events", "subscribe", "--limit", "1", "--jq", ".type"])
              gateway.ipc.tap.publish(::Sebas::Admin::IPC.event_line("cli.jq", {"n" => JSON::Any.new(1_i64)}))
              cli1056_ev_receive(jq_done).should eq(0)
              jq_output.to_s.strip.should eq("event.cli.jq")
              jq_error.to_s.should eq("")
            end

            verbose_done, verbose_output, verbose_error = cli1056_ev_start(
              gateway, ["events", "subscribe", "--limit", "1", "--verbose"])
            verbose_line = ::Sebas::Admin::IPC.event_line("cli.verbose", {"n" => JSON::Any.new(1_i64)})
            gateway.ipc.tap.publish(verbose_line)
            cli1056_ev_receive(verbose_done).should eq(0)
            verbose_output.to_s.lines.should eq([verbose_line])
            verbose_error.to_s.should contain("[verbose]")
            verbose_error.to_s.should contain(Redactor::MASK)
            verbose_error.to_s.should_not contain(env[:token])
            verbose_output.to_s.should_not contain(env[:token])

            cli1056_ev_with_env({"SEBAS_TOKEN" => "wrong-token"}) do
              anon_done, anon_output, anon_error = cli1056_ev_start(gateway, ["events", "subscribe", "--limit", "1"])
              gateway.ipc.tap.publish(line1)
              cli1056_ev_receive(anon_done).should eq(0)
              anon_output.to_s.lines.should eq([line1])
              anon_error.to_s.should eq("")
            end
          end
        end

        it "E9 断连退出 3 且保留已输出" do
          root = cli1056_ev_dir("disconnect")
          home = root / "home"
          Dir.mkdir_p(home)
          event_line = ::Sebas::Admin::IPC.event_line("cli.partial", {"n" => JSON::Any.new(1_i64)})
          server = Cli1056EventsDropServer.new(event_line)
          discovery = root / "discovery.json"
          File.write(discovery, JSON::Any.new({
            "protocol"  => JSON::Any.new("sebas.ipc"),
            "version"   => JSON::Any.new(1_i64),
            "transport" => JSON::Any.new("tcp"),
            "host"      => JSON::Any.new("127.0.0.1"),
            "port"      => JSON::Any.new(server.port.to_i64),
            "token"     => JSON::Any.new("drop-token"),
          }).to_json)
          begin
            cli1056_ev_with_env({"SEBAS_HOME" => home.to_s, "SEBAS_DISCOVERY" => discovery.to_s}) do
              code, output, error_text = cli1056_ev_run(["events", "subscribe", "--duration", "5"])
              code.should eq(3)
              output.lines.should eq([event_line])
              payload = JSON.parse(error_text.lines.first)
              payload["exit"].as_i.should eq(3)
              payload["command"].as_s.should eq("events.subscribe")
              payload["error"].as_s.should contain("connection closed")
            end
          ensure
            server.close
            cli1056_ev_cleanup(root)
            cli1056_ev_settle
          end
        end

        it "E9 都缺省按 30s 收口退出 0 并输出条数" do
          cli1056_ev_with_gateway("events-default") do |env|
            gateway = env[:gateway]
            done, output, error_text = cli1056_ev_start(gateway, ["events", "subscribe"])
            started = Time.instant
            code = cli1056_ev_receive(done, 40.seconds)
            elapsed = Time.instant - started
            code.should eq(0)
            elapsed.should be >= 29.seconds
            elapsed.should be <= 36.seconds
            output.to_s.should eq("")
            error_text.to_s.should contain("received 0 events")
          end
        end
      end
    end
  end
end
