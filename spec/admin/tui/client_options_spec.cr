require "spec"
require "file_utils"
require "random/secure"
require "socket"
require "../../../src/sebas"

class Cli1055ClientSpecServer
  getter port : Int32
  getter hellos = [] of Hash(String, JSON::Any)

  def initialize(@mode : Symbol = :ok, @reply_payload : JSON::Any = JSON::Any.new({} of String => JSON::Any),
                 @ack_protocol : String = "sebas.ipc")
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

  def discovery(dir : Path, token : String? = "discovery-token") : Path
    meta = {
      "protocol"  => JSON::Any.new("sebas.ipc"),
      "version"   => JSON::Any.new(1_i64),
      "transport" => JSON::Any.new("tcp"),
      "host"      => JSON::Any.new("127.0.0.1"),
      "port"      => JSON::Any.new(@port.to_i64),
    }
    meta["token"] = JSON::Any.new(token) if token
    path = dir / "discovery.json"
    File.write(path, JSON::Any.new(meta).to_json)
    path
  end

  private def accept_loop : Nil
    loop do
      io = @server.accept
      spawn handle(io)
    end
  rescue
    nil
  end

  private def handle(io : TCPSocket) : Nil
    hello_line = io.gets
    return if hello_line.nil?
    hello = JSON.parse(hello_line).as_h
    @mutex.synchronize { @hellos << hello }
    io.puts JSON::Any.new({
      "type"     => JSON::Any.new("hello_ack"),
      "protocol" => JSON::Any.new(@ack_protocol),
      "version"  => JSON::Any.new(1_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }).to_json
    request_line = io.gets
    return if request_line.nil?
    request = JSON.parse(request_line).as_h
    id = request["id"]? || JSON::Any.new("")
    case @mode
    when :timeout
      sleep 1.second
      io.close rescue nil
    when :closed
      io.close
    when :protocol
      io.puts "not-json"
      io.close
    when :echo
      io.puts JSON::Any.new({
        "type"    => JSON::Any.new("response"),
        "id"      => id,
        "ok"      => JSON::Any.new(true),
        "payload" => @reply_payload,
      }).to_json
      io.close
    else
      io.puts JSON::Any.new({
        "type"    => JSON::Any.new("response"),
        "id"      => id,
        "ok"      => JSON::Any.new(true),
        "payload" => @reply_payload,
      }).to_json
      io.close
    end
  rescue
    io.close rescue nil
  end
end

module Sebas
  module Admin
    module TUI
      describe "TUI::Client 可选参数与 request_outcome（M12.5-WP1 #1055 兼容）" do
        it "保持旧位置参数调用；token 覆盖/缺省 discovery；discovery_reader 可注入" do
          dir = Path[Dir.tempdir, "sebas-cli1055-client", Random::Secure.hex(4)]
          Dir.mkdir_p(dir)
          begin
            payload = JSON.parse(%({"pong":"ok"}))
            server = Cli1055ClientSpecServer.new(:echo, payload)
            begin
              discovery = server.discovery(dir)
              # 旧位置参数：Client.new(path, read_timeout) + handshake + request
              client = Client.new(discovery, 500.milliseconds)
              client.handshake.should_not be_nil
              client.protocol_ok?.should be_true
              response = client.request("ping")
              response.should_not be_nil
              frame = response || raise "missing response"
              frame["payload"]["pong"].as_s.should eq("ok")
              client.close
              server.hellos.last["token"].as_s.should eq("discovery-token")

              # token 关键字覆盖 discovery token；nil 仍读 discovery。
              override = Client.new(discovery, 500.milliseconds, token: "override-token")
              override.handshake.should_not be_nil
              override.close
              server.hellos.last["token"].as_s.should eq("override-token")

              # discovery_reader 注入：文件不存在也能构造（读取逻辑可替换）。
              injected = Client.new(dir / "missing-discovery.json", 500.milliseconds,
                discovery_reader: ->(_path : String) { JSON::Any.new({
                  "protocol"  => JSON::Any.new("sebas.ipc"),
                  "version"   => JSON::Any.new(1_i64),
                  "transport" => JSON::Any.new("tcp"),
                  "host"      => JSON::Any.new("127.0.0.1"),
                  "port"      => JSON::Any.new(server.port.to_i64),
                  "token"     => JSON::Any.new("reader-token"),
                }).to_json })
              injected.handshake.should_not be_nil
              injected.close
              server.hellos.last["token"].as_s.should eq("reader-token")
            ensure
              server.close
            end

            # 错误握手 ack（protocol 不匹配）→ handshake nil，protocol_ok? false。
            bad_ack = Cli1055ClientSpecServer.new(:ok, JSON::Any.new({} of String => JSON::Any), "other.protocol")
            begin
              bad_client = Client.new(bad_ack.discovery(dir), 500.milliseconds)
              bad_client.handshake.should be_nil
              bad_client.protocol_ok?.should be_false
              bad_client.close
            ensure
              bad_ack.close
            end

            # request_outcome 分类：timeout / closed / protocol。
            timeout_server = Cli1055ClientSpecServer.new(:timeout)
            begin
              timeout_client = Client.new(timeout_server.discovery(dir), 150.milliseconds)
              timeout_client.handshake.should_not be_nil
              started = Time.instant
              outcome = timeout_client.request_outcome("slow", timeout: 150.milliseconds)
              outcome.status.should eq(:timeout)
              (Time.instant - started).should be < 1.second
              timeout_client.close
            ensure
              timeout_server.close
            end

            closed_server = Cli1055ClientSpecServer.new(:closed)
            begin
              closed_client = Client.new(closed_server.discovery(dir), 500.milliseconds)
              closed_client.handshake.should_not be_nil
              closed_client.request_outcome("closed", timeout: 500.milliseconds).status.should eq(:closed)
              closed_client.close
            ensure
              closed_server.close
            end

            protocol_server = Cli1055ClientSpecServer.new(:protocol)
            begin
              protocol_client = Client.new(protocol_server.discovery(dir), 500.milliseconds)
              protocol_client.handshake.should_not be_nil
              protocol_client.request_outcome("bad", timeout: 500.milliseconds).status.should eq(:protocol)
              protocol_client.close
            ensure
              protocol_server.close
            end
          ensure
            Fiber.yield
            GC.collect
            FileUtils.rm_rf(dir)
            sleep 30.milliseconds
          end
        end
      end
    end
  end
end
